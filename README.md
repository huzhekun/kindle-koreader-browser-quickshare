# Quick Share and reading mode for KOReader on Kindle

Send a link or a file from an Android phone to a jailbroken Kindle with the normal
**Share → Quick Share** button, and read the web page in KOReader as a clean article.
Nothing has to be installed on the phone.

## What is in here

| Folder | What it is |
| --- | --- |
| `quickshare.koplugin/` | KOReader plugin: turns Quick Share on and off, asks before opening things, keeps a list of received items, adds a button to SimpleUI |
| `src/` | The receiver, in Rust. Speaks Quick Share over Bluetooth LE through the Kindle's own Bluetooth library |
| `readingmode.koplugin/` | KOReader plugin: makes the Web Browser plugin show articles in reading mode, with pictures, and keeps recent articles for offline reading |
| `reader/` | The page converter, in Rust. Finds the article in a page, turns it into simple HTML and shrinks the pictures |
| `home-screen/` | Two starters for the Kindle's Home: KOReader without the Kindle's own interface, and KOReader with Quick Share open |
| `tinta/` | Optional: a quieter look for the [Tinta](https://github.com/henriquefps/tinta-koreader) dashboard, and a power button that works while it is open. Has its own [README](tinta/README.md) |
| `scripts/` | Tests and tools, see below |

## What it needs

- A jailbroken Kindle Paperwhite 4. This is the only model it was tried on, with
  firmware 5.18.1 and 5.18.1.1.1. The receiver relies on details of that firmware's
  Bluetooth library (`src/bsa.rs`), so expect other models and versions to fail.
- [KOReader](https://github.com/koreader/koreader), tested with v2026.07.2
- [webbrowser.koplugin](https://github.com/omer-faruq/webbrowser.koplugin) for links and reading mode
- Optional: [SimpleUI](https://github.com/doctorhetfield-cmd/simpleui.koplugin) for the
  Share and Browser buttons in the bottom bar

None of these projects are changed by the plugins here. The exception is Tinta, which is
not needed for the rest: `tinta/` downloads it and builds a changed copy.

## Build

The two programs are not in the repository. Both need Rust.

```sh
# Receiver. Needs cargo-zigbuild, and ziglang from pip.
rustup target add armv7-unknown-linux-gnueabihf armv7-unknown-linux-musleabihf
cargo zigbuild --release --target armv7-unknown-linux-gnueabihf.2.20
cp target/armv7-unknown-linux-gnueabihf/release/kindle-quickshare quickshare.koplugin/

# Page converter
cd reader
cargo build --release --target armv7-unknown-linux-musleabihf
cp target/armv7-unknown-linux-musleabihf/release/reader ../readingmode.koplugin/
```

## Install

Build first, then copy `quickshare.koplugin` and `readingmode.koplugin` to
`koreader/plugins/` on the Kindle and restart KOReader.

- **Tools → Quick Share** starts it. On the phone, tap Share → Quick Share and pick the Kindle.
- **Settings (gear) → Quick Share** has the name shown on phones, "Always available",
  and whether to ask before opening links and receiving files.
- **Settings (gear) → Reading mode** has the default mode (on the Kindle, or the online service Jina),
  the fallback, pictures, font, margins and the number of articles to keep.

Received files go to `/mnt/us/received`.

## Links from the phone

For each link the Kindle asks: **Open**, **Read later** or **Decline**. A tap outside the question declines.

- **Read later** downloads the article in the background and puts it in the To Be Read collection, which
  is also a row on SimpleUI's Home. It never turns Wi-Fi on: without it, the link waits.
- A card without its article says **Waiting** (tried again by itself), **Blocked** (the website refuses)
  or **Failed**. Open the last two to try again.
- Articles you have not opened yet don't count towards the number to keep and are not removed by themselves.
- **Finished**, after the last page, takes an article off Home. It stays in History while its
  saved copy is kept: normally the last 30 articles you opened, and always those in favorites or another
  collection. **Bookmark** keeps only the link.

## Good to know

- With "Always available" on, anyone nearby can see the Kindle and offer it something.
  Keep the question on: without it, links open and files arrive by themselves.
- If Jina is chosen as the default or the fallback, the address of a page is sent to that service.
- AirDrop and iPhones are not supported.

## Tests

```sh
cargo test                   # receiver
(cd reader && cargo test)    # page converter

# Plugins, with stand-ins for KOReader. Run from the folder of a KOReader for Linux.
./luajit /path/to/this/repo/scripts/plugin_test.lua /path/to/this/repo
./luajit /path/to/this/repo/scripts/articleview_test.lua /path/to/this/repo
```

`scripts/fake_phone.py` plays the phone's side of a transfer, and `scripts/check_ble.py`
checks from a computer that the Kindle can be seen. Their usage is at the top of each file.

## Thanks

The Quick Share protocol was worked out with the help of
[NearDrop](https://github.com/grishka/NearDrop) and
[mtch3n/quickshare](https://github.com/mtch3n/quickshare).

`tinta/` builds on [Tinta for KOReader](https://github.com/henriquefps/tinta-koreader) and is under
its licence, the [GNU AGPL-3.0](tinta/LICENSE).

This is an unofficial project, not connected to Amazon, Google or KOReader.
