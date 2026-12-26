# A quieter look for Tinta

[Tinta for KOReader](https://github.com/henriquefps/tinta-koreader) is a dashboard with small
apps, such as weather, a timer and notes. This folder holds our changes to it, not Tinta itself:
`build.sh` downloads the version they were written for and applies them.

![Left: Tinta as it comes. Right: with these changes.](before-after.png)

| File | What it does |
| --- | --- |
| `font-scale.patch` | Text gets the size Tinta asked for. On a 300 ppi screen it came out too large |
| `restyle.py` | The look: thin lines, round corners and buttons, smooth icons, a two-column dashboard, a Close entry in the menu |
| `icons.lua` | The icons, drawn as lines and arcs |
| `sleepfix.py` | The power button and the cover work while Tinta is open |

## Build and install

Needs `git` and `python3`, and an internet connection.

```sh
sh tinta/build.sh
scp -O -P 2222 -r tinta/build/tinta.koplugin root@KINDLE:/mnt/us/koreader/plugins/
```

Restart KOReader. Tinta is then in the menu under **More tools**. Its settings and
your own apps are stored outside the plugin and stay when you replace it.

The font is Inter. It is taken from [SimpleUI](https://github.com/doctorhetfield-cmd/simpleui.koplugin)
if that is installed; without it KOReader's own font is used.

Tried on a Kindle Paperwhite 4 with KOReader v2026.07.2. For a newer Tinta, change `COMMIT` in
`build.sh`. If Tinta changed one of the places these files edit, the build stops and names it.

## Licence

Tinta is under the [GNU AGPL-3.0](LICENSE), and so is everything in this folder.
