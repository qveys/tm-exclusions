#!/usr/bin/env bash
# Builds the fake macOS-looking sandbox used by the demo recording.
# Usage: setup-sandbox.sh <demo-root>      (creates /Users/quentin via sudo)
# TM_REPO must point at the tm-exclusions checkout (used for the tm-exclusions
# symlink). Linux-only: it needs a way to allocate real file bytes, and
# passwordless sudo to create /Users/quentin. It refuses to run on macOS and
# refuses to touch a /Users/quentin that this script did not create.
set -euo pipefail
DEMO="${1:?demo root}"
FAKEHOME=/Users/quentin
MARKER=".tm-exclusions-demo-sandbox"

if [[ "$(uname -s 2>/dev/null)" == Darwin ]]; then
    printf 'setup-sandbox.sh: error: refusing to create %s on macOS\n' "$FAKEHOME" >&2
    exit 1
fi

# Only replace a leftover from a previous run of this script. A real account
# or any other directory at this path is left untouched.
if [[ -e "$FAKEHOME" ]]; then
    if [[ ! -f "${FAKEHOME}/${MARKER}" ]]; then
        printf 'setup-sandbox.sh: error: %s already exists and was not created by this script; refusing to touch it\n' "$FAKEHOME" >&2
        exit 1
    fi
    sudo -n rm -rf "$FAKEHOME"
fi

# Create /Users if needed, but never change its owner.
if [[ ! -d /Users ]]; then
    sudo -n mkdir -p /Users
fi
sudo -n mkdir -p "$FAKEHOME"
sudo -n chown "$(id -u):$(id -g)" "$FAKEHOME"
: > "${FAKEHOME}/${MARKER}"

# blob <path> <size>: real allocated bytes so `du` reports honest sizes.
# Prefer fallocate; otherwise write zeroes (truncate would make a sparse file
# and `du -sk` would under-report the demo sizes).
blob() {
    mkdir -p "$(dirname "$1")"
    if command -v fallocate >/dev/null 2>&1; then
        fallocate -l "$2" "$1"
    else
        dd if=/dev/zero of="$1" bs="$2" count=1 2>/dev/null
    fi
}
# pkgs <dir> <count> <size>: many small package folders
pkgs() {
    local i
    i=1
    while [[ "$i" -le "$2" ]]; do
        mkdir -p "$1/pkg-$i"
        blob "$1/pkg-$i/index.js" "$3"
        i=$((i + 1))
    done
}

cd "$FAKEHOME"
mkdir -p dev .config/tm_exclusions Desktop
: > .config/tm_exclusions/custom.conf

# --- projects ---------------------------------------------------------
mkdir -p dev/web-dashboard dev/api-gateway dev/ml-notebooks dev/rust-cli dev/ios-app
echo '{"name":"web-dashboard"}' > dev/web-dashboard/package.json
pkgs dev/web-dashboard/node_modules 40 9M
blob dev/web-dashboard/.next/cache/webpack.pack 180M
echo '{"name":"api-gateway"}' > dev/api-gateway/package.json
pkgs dev/api-gateway/node_modules 30 6M
echo 'requests' > dev/ml-notebooks/requirements.txt
blob dev/ml-notebooks/.venv/lib/python3.12/site-packages/torch/lib/libtorch.so 620M
blob dev/ml-notebooks/.venv/lib/python3.12/site-packages/numpy/core/_multiarray.so 60M
mkdir -p dev/ml-notebooks/__pycache__
blob dev/ml-notebooks/__pycache__/train.cpython-312.pyc 2M
printf '[package]\nname="rust-cli"\n' > dev/rust-cli/Cargo.toml
blob dev/rust-cli/target/debug/deps/librust_cli.rlib 450M
blob dev/rust-cli/target/release/rust-cli 35M
printf 'platform :ios\n' > dev/ios-app/Podfile
pkgs dev/ios-app/Pods 12 12M
echo 'print("hello")' > dev/ml-notebooks/train.py
echo 'fn main(){}' > dev/rust-cli/main.rs

# --- user-level caches ------------------------------------------------
blob .npm/_cacache/content-v2/sha512/ab/blob 320M
blob .cache/pip/http/blob 140M
blob .cache/uv/archive-v0/blob 210M
blob .cargo/registry/cache/index.crates.io/crates 380M
blob .gradle/caches/modules-2/files-2.1/blob 260M
blob go/pkg/mod/cache/download/blob 190M
blob Library/pnpm/store/v3/files/blob 270M
blob .pyenv/versions/3.12.4/lib/blob 150M
blob Library/Developer/Xcode/DerivedData/App-abc/Build/Products/blob 520M

# --- fake commands first on PATH --------------------------------------
BIN="${DEMO}/sandbox-bin"
rm -rf "$BIN" "${DEMO}/state"
mkdir -p "$BIN" "${DEMO}/state"
: > "${DEMO}/state/excluded"
cat > "${BIN}/uname" <<'STUB'
#!/bin/sh
# Pretend to be macOS so the tool runs on the Linux recording box.
case "$1" in
  -s|"") echo Darwin ;;
  -m) echo arm64 ;;
  -r) echo 24.1.0 ;;
  *)
    if [ -x /usr/bin/uname ]; then
      exec /usr/bin/uname "$@"
    fi
    exec /bin/uname "$@"
    ;;
esac
STUB
cat > "${BIN}/tmutil" <<'STUB'
#!/bin/sh
# Minimal fake Time Machine CLI: remembers exclusions in a file.
S="$DEMO_STATE/excluded"
case "$1" in
  isexcluded)
    p="$2"
    while :; do
      if grep -qxF -- "$p" "$S"; then printf '[Excluded]    %s\n' "$2"; exit 0; fi
      [ "$p" != / ] || break
      p="$(dirname "$p")"
    done
    printf '[Included]    %s\n' "$2" ;;
  addexclusion) shift; [ "$1" = -p ] && shift; printf '%s\n' "$1" >> "$S" ;;
  removeexclusion) shift; [ "$1" = -p ] && shift
    grep -vxF -- "$1" "$S" > "$S.tmp"
    mv "$S.tmp" "$S" ;;
esac
exit 0
STUB
cat > "${BIN}/hostname" <<'STUB'
#!/bin/sh
echo quentins-macbook-pro.local
STUB
cat > "${BIN}/id" <<'STUB'
#!/bin/sh
# Only `id -un` is faked (report header); everything else is the real id.
[ "$1" = -un ] && { echo quentin; exit 0; }
if [ -x /usr/bin/id ]; then
  exec /usr/bin/id "$@"
fi
exec /bin/id "$@"
STUB
cat > "${BIN}/sudo" <<'STUB'
#!/bin/sh
case "$1" in -n|-v) exit 0 ;; tmutil) shift; exec tmutil "$@" ;; *) exit 1 ;; esac
STUB
chmod +x "${BIN}/uname" "${BIN}/tmutil" "${BIN}/hostname" "${BIN}/id" "${BIN}/sudo"
ln -s "${TM_REPO:?}/tm_exclusions.sh" "${BIN}/tm-exclusions"
echo "sandbox ready: $(du -sh "$FAKEHOME" | cut -f1) under $FAKEHOME"
