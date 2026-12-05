# Regenerating the terminal demo

`docs/assets/demo.gif` is the animated capture shown in the README and on the
website. Rebuild it with:

```bash
# From the repository root (or pass another checkout as the first argument)
docs/demo/generate.sh
```

The script builds a fake macOS-looking `$HOME` under `/Users/quentin`, puts a
harmless `tmutil` (and `uname`, `sudo`, `hostname`, `id`) first on `PATH`, then
records `docs/demo/demo.tape` with [vhs](https://github.com/charmbracelet/vhs).
The stub setup is hidden in the recording. The GIF is written to
`docs/assets/demo.gif`.

Requirements (typically a Linux machine: the project tests already run there,
and there is no real `tmutil`):

- [vhs](https://github.com/charmbracelet/vhs) (`go install github.com/charmbracelet/vhs@latest`)
- [ttyd](https://github.com/tsl0922/ttyd) on `PATH`, or as `docs/demo/bin/ttyd`
- ffmpeg, and a Chrome or Chromium browser (vhs drives a headless window)
- passwordless `sudo` (only to create and delete the fake `/Users/quentin`)
- a font such as DejaVu Sans Mono

The script refuses to run on macOS, and it will not delete `/Users/quentin`
unless that directory contains a marker file written by this setup. `/Users`
itself is never chowned. A relative checkout argument to `generate.sh` is
resolved to an absolute path before the `tm-exclusions` symlink is created.
The fake home is removed even if `vhs` fails. If `fallocate` is missing, files
are filled with zeroes so `du` still reports the advertised sizes.

`vhs` is started with a clean environment so host variables such as `NO_COLOR`
cannot leak into the recording. The sandbox is deleted afterwards. A still
frame of the dry-run summary is written to `docs/assets/still-dry-run.png`
(used on the site when the visitor prefers reduced motion).

The sizes in the demo (about 4.4G excluded) come from allocated files in the
sandbox, measured by the tool itself. The final `tmutil isexcluded` line is
answered by the stub.

## Regenerating the social preview

`docs/assets/social-preview.png` is the 1280×640 image used as the GitHub
social preview and as the Open Graph / Twitter image on the website. Rebuild
it with:

```bash
# From the repository root (or pass another checkout as the first argument)
docs/demo/generate-social-preview.sh
```

The script opens `docs/demo/social-preview.html` in a headless Chrome or
Chromium window and writes a PNG of exactly 1280×640 pixels, smaller than
1 MiB, to `docs/assets/social-preview.png`. Set `CHROME_BIN` if the browser
is not on `PATH`.

The card uses the website's dark palette (`site/styles.css`). Inter and IBM
Plex Mono match the committed file; without them, the HTML falls back to
system-ui and DejaVu Sans Mono, so the pixels may differ slightly.

The figures on the card (16 paths excluded, 4.4G kept out of backups, 101
paths checked, 0 already excluded, 0K already excluded on disk) come from a
recorded `--dry-run` of the tool. If those results change, update the HTML
to match the new run; do not invent numbers.

The PNG is also the file to upload in the GitHub repository settings under
Social preview (there is no public API for that step).
