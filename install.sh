#!/bin/sh
# One-command installer for avm (Araba Version Manager) + toolchain shims.
#
#   curl -fsSL https://github.com/ROU-Technology/avm/releases/latest/download/install.sh | sh
#   sh install.sh --version 0.1.0 --no-modify-path
#
# Downloads avm-<host>.tar.gz from a ROU-Technology/avm release, verifies its
# SHA-256 against avm-<host>-SHA256SUMS, installs `avm` plus the
# `araba`/`araba-lsp`/`araba-dap` shims into ${AVM_HOME:-$HOME/.avm}/bin,
# and (unless --no-modify-path) adds that directory to PATH via your shell
# rc file. The shims resolve the pinned toolchain per project
# (.araba-toolchain / .araba/toolchain) or the avm default version.
#
# Environment:
#   AVM_HOME                 install root (default: $HOME/.avm)
#   AVM_REPO                 GitHub owner/name (default: ROU-Technology/avm)
#   AVM_DOWNLOAD_BASE_URL    directory URL holding release assets (https://
#                            or file://); overrides --version.
set -eu

REPO=${AVM_REPO:-ROU-Technology/avm}
AVM_HOME=${AVM_HOME:-${HOME:?HOME is not set}/.avm}
VERSION=latest
MODIFY_PATH=1

usage() {
  cat <<'EOF'
Usage: install.sh [--version <X.Y.Z|latest>] [--no-modify-path] [--help]

Installs avm + araba/araba-lsp/araba-dap shims into ${AVM_HOME:-$HOME/.avm}/bin.
EOF
}

say() { printf 'avm-install: %s\n' "$*"; }
die() { printf 'avm-install: error: %s\n' "$*" >&2; exit 1; }

while [ "$#" -gt 0 ]; do
  case $1 in
    --version)
      [ "$#" -ge 2 ] || die "--version needs a value"
      VERSION=$2
      shift 2
      ;;
    --version=*)
      VERSION=${1#--version=}
      shift
      ;;
    --no-modify-path)
      MODIFY_PATH=0
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "unknown argument: $1"
      ;;
  esac
done

case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=macos ;;
  *) die "unsupported operating system: $(uname -s) (use install.ps1 on Windows)" ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64 ;;
  aarch64 | arm64) arch=arm64 ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac
case "$os-$arch" in
  linux-x86_64 | linux-arm64 | macos-arm64 | macos-x86_64) host=$os-$arch ;;
  *) die "no avm release binary is published for $os-$arch yet; build from source (zig build in the avm repo)" ;;
esac

if [ -n "${AVM_DOWNLOAD_BASE_URL:-}" ]; then
  BASE=${AVM_DOWNLOAD_BASE_URL%/}
elif [ "$VERSION" = latest ]; then
  BASE=https://github.com/$REPO/releases/latest/download
else
  BASE=https://github.com/$REPO/releases/download/v${VERSION#v}
fi

fetch() {
  case $1 in
    file://*) cp -- "${1#file://}" "$2" ;;
    *)
      if command -v curl >/dev/null 2>&1; then
        curl --proto '=https,file' --tlsv1.2 -fsSL -o "$2" "$1"
      elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$2" "$1"
      else
        die "curl or wget is required to download avm"
      fi
      ;;
  esac
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    die "sha256sum or shasum is required to verify the avm download"
  fi
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM

ARCHIVE="avm-$host.tar.gz"
say "downloading $ARCHIVE"
fetch "$BASE/$ARCHIVE" "$WORK/$ARCHIVE" || die "download failed: $BASE/$ARCHIVE"

if fetch "$BASE/avm-$host-SHA256SUMS" "$WORK/sums" 2>/dev/null; then
  expected=$(awk -v f="$ARCHIVE" '$2 == f {print $1}' "$WORK/sums" | head -n 1)
  if [ -n "$expected" ]; then
    actual=$(sha256_file "$WORK/$ARCHIVE")
    [ "$actual" = "$expected" ] || die "SHA-256 mismatch for $ARCHIVE (expected $expected, got $actual); refusing to install"
    say "SHA-256 verified"
  fi
else
  say "warning: no published SHA256SUMS found; skipping checksum verification"
fi

mkdir -p "$WORK/unpack"
tar -xzf "$WORK/$ARCHIVE" -C "$WORK/unpack"
[ -f "$WORK/unpack/avm" ] || die "archive did not contain an avm binary"

BIN=$AVM_HOME/bin
mkdir -p "$BIN"
install -m 0755 "$WORK/unpack/avm" "$BIN/avm"
for tool in araba araba-lsp araba-dap; do
  cp "$BIN/avm" "$BIN/$tool"
  chmod 0755 "$BIN/$tool"
done
say "installed avm and shims into $BIN"

if [ "$MODIFY_PATH" = 1 ]; then
  case ":$PATH:" in
    *":$BIN:"*) ;;
    *)
      SNIPPET="export PATH=\"$BIN:\$PATH\""
      case "${SHELL:-}" in
        */zsh) rc=$HOME/.zshrc ;;
        */fish) rc=$HOME/.config/fish/config.fish ;;
        *) rc=$HOME/.bashrc ;;
      esac
      mkdir -p "$(dirname "$rc")"
      touch "$rc"
      if grep -qxF "$SNIPPET" "$rc" 2>/dev/null; then
        say "PATH snippet already present in $rc"
      elif [ "${SHELL:-}" != "${SHELL%/fish}" ] && [ "${SHELL##*/}" = fish ]; then
        # shellcheck disable=SC2016 # $PATH must expand in fish at rc-source time, not now
        printf 'set -gx PATH "%s" $PATH\n' "$BIN" >>"$rc"
        say "added $BIN to PATH in $rc (restart your shell)"
      else
        printf '%s\n' "$SNIPPET" >>"$rc"
        say "added $BIN to PATH in $rc (restart your shell)"
      fi
      ;;
  esac
fi

say "done. Next steps:"
say "  export PATH=\"$BIN:\$PATH\"   # or restart your shell"
say "  avm install <version>        # fetch a toolchain (see ROU-Technology/araba-dist)"
say "  avm env                      # print the PATH snippet for your shell"
"$BIN/avm" --help >/dev/null 2>&1 || true
