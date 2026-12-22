#!/bin/sh
# Install d8ctl from a GitHub Release.
#
#   curl -fsSL https://raw.githubusercontent.com/camunda/d8ctl/main/scripts/install.sh | sh
#   curl -fsSL .../install.sh | sh -s -- --version v0.14.0 --prefix ~/bin
#
# Flags:
#   --version vX.Y.Z  install this release (default: the newest, pre-releases included)
#   --prefix DIR      install into DIR (default: /usr/local/bin if writable, else ~/.local/bin)
#   --dry-run         print what would happen, download nothing
#
# Env: D8CTL_REPO (default camunda/d8ctl), GITHUB_TOKEN (optional, for API rate limits).
set -eu

REPO="${D8CTL_REPO:-camunda/d8ctl}"
VERSION=""
PREFIX=""
DRY_RUN=0

say() { printf '%s\n' "$*" >&2; }
die() { say "d8ctl install: $*"; exit 1; }

usage() {
  say "usage: install.sh [--version vX.Y.Z] [--prefix DIR] [--dry-run]"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version) [ $# -ge 2 ] || die "--version needs a value"; VERSION="$2"; shift 2 ;;
    --version=*) VERSION="${1#*=}"; shift ;;
    --prefix) [ $# -ge 2 ] || die "--prefix needs a value"; PREFIX="$2"; shift 2 ;;
    --prefix=*) PREFIX="${1#*=}"; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

case "$VERSION" in
  "") ;;
  v*) ;;
  *) VERSION="v$VERSION" ;;
esac

# --- platform ---------------------------------------------------------------
os="$(uname -s)"
case "$os" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  *) die "unsupported OS: $os (download from https://github.com/$REPO/releases)" ;;
esac
arch="$(uname -m)"
case "$arch" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) die "unsupported architecture: $arch" ;;
esac
ASSET="d8ctl-$os-$arch"

# --- tools ------------------------------------------------------------------
if command -v curl >/dev/null 2>&1; then
  fetch() { # url [outfile]
    if [ -n "${2:-}" ]; then curl -fsSL --retry 3 -o "$2" "$1"; else curl -fsSL --retry 3 "$1"; fi
  }
  fetch_api() {
    if [ -n "${GITHUB_TOKEN:-}" ]; then
      curl -fsSL --retry 3 -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" "$1"
    else
      curl -fsSL --retry 3 -H "Accept: application/vnd.github+json" "$1"
    fi
  }
elif command -v wget >/dev/null 2>&1; then
  fetch() {
    if [ -n "${2:-}" ]; then wget -q -O "$2" "$1"; else wget -q -O - "$1"; fi
  }
  fetch_api() {
    if [ -n "${GITHUB_TOKEN:-}" ]; then
      wget -q -O - --header "Authorization: Bearer $GITHUB_TOKEN" "$1"
    else
      wget -q -O - "$1"
    fi
  }
else
  die "need curl or wget"
fi

if command -v sha256sum >/dev/null 2>&1; then
  sha256() { sha256sum < "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
  sha256() { shasum -a 256 < "$1" | awk '{print $1}'; }
else
  die "need sha256sum or shasum to verify the download"
fi

# --- version ----------------------------------------------------------------
# /releases/latest skips pre-releases (all d8ctl releases so far are marked
# pre-release), so take the newest non-draft entry from the releases list.
if [ -z "$VERSION" ]; then
  json="$(fetch_api "https://api.github.com/repos/$REPO/releases?per_page=20")" \
    || die "could not list releases of $REPO"
  # One release object per "tag_name"; drafts are only visible with push access.
  VERSION="$(printf '%s\n' "$json" | tr ',' '\n' \
    | awk -F'"' '/"tag_name"[ ]*:/ {tag=$4} /"draft"[ ]*:[ ]*false/ && tag != "" {print tag; exit}')"
  [ -n "$VERSION" ] || die "no release found for $REPO"
fi

# --- destination ------------------------------------------------------------
if [ -z "$PREFIX" ]; then
  if [ -d /usr/local/bin ] && [ -w /usr/local/bin ]; then
    PREFIX=/usr/local/bin
  else
    PREFIX="$HOME/.local/bin"
  fi
fi

URL="https://github.com/$REPO/releases/download/$VERSION/$ASSET"

if [ "$DRY_RUN" -eq 1 ]; then
  say "would download $URL"
  say "would verify it against $URL.sha256"
  say "would install to $PREFIX/d8ctl"
  exit 0
fi

[ -d "$PREFIX/d8ctl" ] && die "$PREFIX/d8ctl is a directory; remove it or choose another --prefix"

tmp="$(mktemp -d 2>/dev/null || mktemp -d -t d8ctl)"
trap 'rm -rf "$tmp"' EXIT INT TERM

say "Downloading d8ctl $VERSION ($os/$arch)"
fetch "$URL" "$tmp/$ASSET" || die "download failed: $URL"
fetch "$URL.sha256" "$tmp/$ASSET.sha256" || die "download failed: $URL.sha256"

want="$(awk '{print $1; exit}' "$tmp/$ASSET.sha256")"
got="$(sha256 "$tmp/$ASSET")"
[ -n "$want" ] && [ "$want" = "$got" ] || die "checksum mismatch for $ASSET (want $want, got $got)"

mkdir -p "$PREFIX" || die "cannot create $PREFIX"
[ -d "$PREFIX" ] || die "$PREFIX is not a directory"
# mv onto a directory (or a symlink to one) would put the binary inside it.
[ -d "$PREFIX/d8ctl" ] && die "$PREFIX/d8ctl is a directory; remove it or choose another --prefix"
chmod 0755 "$tmp/$ASSET"
mv -f "$tmp/$ASSET" "$PREFIX/d8ctl" || die "cannot write $PREFIX/d8ctl (try --prefix \"\$HOME/.local/bin\")"
say "Installed $PREFIX/d8ctl ($VERSION)"
# d8: the short alias (d8ctl#5). Never clobber a d8 that is not ours.
# A symlink to a directory would make ln follow it, so skip directory targets.
if [ -d "$PREFIX/d8" ]; then
  say "Note: $PREFIX/d8 is (or points to) a directory; skipped the d8 alias"
elif [ -L "$PREFIX/d8" ] || [ ! -e "$PREFIX/d8" ]; then
  ln -sf d8ctl "$PREFIX/d8" 2>/dev/null && say "Linked $PREFIX/d8 -> d8ctl" \
    || say "Note: could not create the d8 alias in $PREFIX"
else
  say "Note: $PREFIX/d8 exists and is not a symlink; skipped the d8 alias"
fi

case ":$PATH:" in
  *":$PREFIX:"*) ;;
  *) say "Note: $PREFIX is not on your PATH. Add it, e.g.: export PATH=\"$PREFIX:\$PATH\"" ;;
esac
