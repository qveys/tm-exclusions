# VHS tape for the tm-exclusions demo. Run through generate.sh (it builds the
# sandbox first and moves the GIF to docs/assets/demo.gif).
Output demo.gif

Set Shell "bash"
Set FontFamily "DejaVu Sans Mono"
Set FontSize 15
Set Width 1000
Set Height 640
Set Padding 16
Set Theme "Catppuccin Mocha"
Set TypingSpeed 55ms
Set Framerate 15
Set WindowBar Colorful
Set WindowBarSize 36
Set BorderRadius 8

# --- hidden setup: fake macOS sandbox env, clean prompt -------------------
Hide
Type "source ./demo-env.sh"
Enter
Sleep 800ms
Show

Sleep 700ms
Type "tm-exclusions --version"
Sleep 400ms
Enter
Sleep 1500ms

Type "tm-exclusions --dry-run"
Sleep 400ms
Enter
Sleep 4s
Screenshot still-dry-run.png
Sleep 3s

Type "clear"
Enter
Sleep 300ms
Type "tm-exclusions"
Sleep 400ms
Enter
Sleep 5s

Type "tmutil isexcluded ~/dev/web-dashboard/node_modules"
Sleep 300ms
Enter
Sleep 2500ms
