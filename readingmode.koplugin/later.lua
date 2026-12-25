--[[
Gets the articles to read later, for articles.lua. One at a time, each in a process of
its own with the lowest priority, so reading goes on undisturbed. What could not be
fetched stays in the index and is tried again; nothing here ever asks for Wi-Fi.

A process can live on when KOReader is killed. So each has a folder of its own in memory
and writes a file of its own next to the articles. Only KOReader puts that in place, when
it still belongs there.

M.start gets the To Be Read list and the parts of articles.lua that this needs:
    index, path(entry)
    write(stage, address, text, html, folder)  in the process: writes the article as the file `stage`
    publish(stage, address, entry, file)  puts it in place; false when it is not there or does not belong there
    ready(entry)          its text is there already
    reconcile()          applies explicit collection edits before picking a download
    done(address, entry)  it is there now; false when it could not be filed
    failed(address, entry)  it did not work; `why` is set when that was the last try
    host.later, the folder for those folders, host.connected(), host.loading(),
    host.explain(why), and host.fetch(address, folder), which runs in the new process
An index entry says what is left to do:
    wanted   to be downloaded
    pending  there is no text yet
    why      why it will not be tried again by itself
    tries    how often it failed for a reason that nobody knows
]]
local UIManager = require("ui/uimanager")
local ffi = require("ffi")
local ffiutil = require("ffi/util")
local logger = require("logger")

local LOOK = 30 -- seconds between looks for Wi-Fi, only while something is wanted
local FIRST_PAUSE, LONGEST_PAUSE = 120, 7200 -- after a failure; doubled each time
local LIMIT = 300 -- seconds for one article
local TRIES = 5 -- when it cannot be known whether trying again helps

pcall(ffi.cdef, "int nice(int);")
pcall(ffi.cdef, "int setpgid(int, int);")

local M = {}
local articles
local job -- { pid, address, entry, file, stage, folder, polls }
local serial = 0
local pauses = setmetatable({}, { __mode = "k" }) -- by entry: a new share after removal starts fresh
local awake, offline = true, false
local check, poll

local function look(seconds)
    UIManager:unschedule(check)
    if awake then UIManager:scheduleIn(seconds, check) end
end

--- What a process leaves behind.
local function clean(this)
    os.remove(this.stage)
    os.remove(this.stage .. ".part")
    pcall(ffiutil.purgeDir, this.folder)
end

--- With `keep`, an article that is complete by now is not thrown away: `check` finds it.
local function stop_job(keep)
    if not job then return end
    local this = job
    job = nil
    UIManager:unschedule(poll)
    ffiutil.terminateSubProcess(this.pid) -- with curl and the helper, they share a process group
    ffiutil.isSubProcessDone(this.pid, true)
    if keep then
        articles.reconcile()
        if this.entry.wanted then articles.publish(this.stage, this.address, this.entry, this.file) end
    end
    clean(this)
end

--- The next link to get, and whether others have to wait.
local function next_one()
    local address, waiting
    articles.reconcile()
    local all = articles.index.data
    for url, entry in pairs(all) do
        if entry.wanted then
            local pause = pauses[entry]
            local passed = pause and os.time() - pause.from
            if passed and passed >= 0 and passed < pause.length then
                waiting = true
            elseif not address or entry.time < all[address].time then
                address = url
            end
        end
    end
    return address, waiting
end

--- Not again at once.
local function wait_longer(entry)
    local old = pauses[entry]
    pauses[entry] = { from = os.time(), length = old and math.min(old.length * 2, LONGEST_PAUSE) or FIRST_PAUSE }
end

--- An error in what runs later by itself would end KOReader.
local function safely(f)
    return function()
        local this = job
        local ok, err = pcall(f)
        if ok then return end
        logger.warn("readingmode: to read later:", err)
        -- Until the child is reaped, check() would just return and the queue would stop.
        if job then return UIManager:scheduleIn(1, poll) end
        if this then clean(this) wait_longer(this.entry) end
        look(LOOK)
    end
end

--- `result` is "ok" or why it failed.
local function ended(address, entry, result)
    logger.info("readingmode: to read later:", address, result)
    if articles.index.data[address] == entry then
        if result == "ok" and not articles.done(address, entry) then result = "not saved" end
        if result == "ok" then
            pauses[entry], entry.tries = nil, nil
        else
            local __, again = articles.host.explain(result)
            if again == "perhaps" then
                entry.tries = (entry.tries or 0) + 1
                again = entry.tries < TRIES
            end
            if again then
                wait_longer(entry)
            else
                entry.wanted, entry.why, entry.tries = nil, result, nil
            end
            articles.index:flush()
            articles.failed(address, entry)
        end
    end
    look(1)
end

poll = safely(function()
    if not job then return end
    local this, result = job, nil
    if ffiutil.isSubProcessDone(this.pid) then
        local f = io.open(this.folder .. "/result", "r")
        result = f and f:read("*a")
        if f then f:close() end
    else
        this.polls = this.polls + 1 -- the clock can be set meanwhile, for example because there is Wi-Fi again
        if this.polls <= LIMIT then return UIManager:scheduleIn(1, poll) end
        ffiutil.terminateSubProcess(this.pid)
        ffiutil.isSubProcessDone(this.pid, true)
    end
    job = nil
    articles.reconcile()
    if not this.entry.wanted then
        clean(this)
        return look(1)
    end
    -- The file counts, not the result: that may not have fitted in memory any more.
    if articles.publish(this.stage, this.address, this.entry, this.file) then
        result = "ok"
    elseif result == "ok" then
        result = "not saved"
    end
    clean(this)
    ended(this.address, this.entry, result and result ~= "" and result or "no connection or timeout")
end)

local function start_job(address, entry)
    local host, file = articles.host, articles.path(entry)
    serial = serial + 1
    local id = ffi.C.getpid() .. "-" .. os.time() .. "-" .. serial
    local this = { address = address, entry = entry, file = file, polls = 0,
        stage = file:match("^.*/") .. "later-" .. id .. ".part", folder = host.later .. "/" .. id }
    os.execute("mkdir -p " .. this.folder)
    this.pid = ffiutil.runInSubProcess(function()
        pcall(function() ffi.C.nice(19) end)
        local ok, result = pcall(function()
            local text, more, html = host.fetch(address, this.folder)
            if not text then return table.concat(more, "\n") end
            return articles.write(this.stage, entry.pending and more or address, text, html, this.folder) and "ok" or "not saved"
        end)
        if not ok then logger.warn("readingmode: to read later:", result) end
        local f = io.open(this.folder .. "/result", "w")
        if f then
            f:write(tostring(result))
            f:close()
        end
    end)
    if not this.pid then
        clean(this)
        return look(LOOK)
    end
    pcall(function() ffi.C.setpgid(this.pid, this.pid) end) -- also here, in case we stop it before it gets to that
    job = this
    UIManager:scheduleIn(1, poll)
end

check = safely(function()
    if not awake or job then return end
    local host, address, waiting = articles.host, next_one()
    if not address and not waiting then return end -- nothing left, no more looking
    local entry = address and articles.index.data[address]
    if entry and articles.ready(entry) then -- it came just before the device went to sleep
        if host.loading() then return look(3) end
        return ended(address, entry, "ok")
    end
    if not host.connected() then
        offline = true
        return look(LOOK)
    end
    if offline then -- another network, another chance
        offline = false
        for entry in pairs(pauses) do pauses[entry] = nil end
        return check()
    end
    if not address then return look(LOOK) end
    if host.loading() then return look(3) end -- the open page comes first
    start_job(address, entry)
end)

--- Something new is wanted.
function M.wake(seconds) if articles and not job then look(seconds or 0.5) end end

--- A scheduled wake-up can connect to Wi-Fi while the reader is still asleep.
function M.connected()
    if not awake then return end
    for entry in pairs(pauses) do pauses[entry] = nil end
    M.wake(3)
end

function M.resume()
    awake = true
    M.connected()
end

--- Leaves this file alone from now on. It stays wanted if it was.
function M.stop(file)
    if not job or job.file ~= file then return end
    stop_job()
    look(LOOK)
end

--- A page is being loaded, or its pictures: that comes first, and there is not room in memory
--- for both. Goes on when `host.loading` says that it is done.
function M.pause()
    if not job then return end
    stop_job(true)
    look(3)
end

--- Whether the process that runs is writing this file.
function M.writes(file) return job ~= nil and (file == job.stage or file == job.stage .. ".part") end

--- The device sleeps or KOReader closes.
function M.sleep()
    awake = false
    UIManager:unschedule(check)
    stop_job(true)
end

function M.start(parts)
    articles = parts
    pcall(ffiutil.purgeDir, parts.host.later) -- of a process that was not ours
    M.wake(10) -- KOReader is still busy with starting
end

return M
