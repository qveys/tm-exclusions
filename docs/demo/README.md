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

`vhs` is started with a clean environment so host variables such as `NO_COLOR`
cannot leak into the recording. The sandbox is deleted afterwards.

The sizes in the demo (about 4.4G excluded) come from allocated files in the
sandbox, measured by the tool itself. The final `tmutil isexcluded` line is
answered by the stub.
