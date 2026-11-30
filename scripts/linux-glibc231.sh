#!/usr/bin/env bash
# Link the Linux release binary so it runs on glibc 2.31 (Ubuntu 20.04) and
# every newer glibc. LDC 1.43 itself needs a newer glibc, so the compiler stays
# on the runner; only the link target changes.
#
#   scripts/linux-glibc231.sh prepare   # zig + Ubuntu 20.04 libcurl and zlib
#   scripts/linux-glibc231.sh build     # dub build -b release through that link
#   scripts/linux-glibc231.sh check BIN # PIE, GLIBC_ <= 2.31, libcurl, zlib
#   scripts/linux-glibc231.sh smoke BIN # --version inside ubuntu:20.04
#
# The link uses zig's glibc 2.31 and Ubuntu 20.04's libcurl4/zlib1g. Host -L
# paths are dropped so the runner's libc cannot satisfy -lc and stamp a newer
# GLIBC_ version. -pie and full RELRO match the binary the 24.04 link used to
# ship. libcurl stays dynamic, so the target's certificate store is used.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LINK="$ROOT/build/linux-link"
ZIG_VERSION=0.17.1
# Ubuntu 20.04 (focal-updates). libcurl 7.68 is the symbol ceiling: a direct
# call to a newer curl function fails this link instead of breaking 20.04.
CURL_DEB=libcurl4_7.68.0-1ubuntu2.25
ZLIB_DEB=zlib1g_1.2.11.dfsg-2ubuntu1.5

usage() {
  echo "usage: linux-glibc231.sh prepare|build|check|smoke [binary]" >&2
  exit 2
}

arch_vars() {
  case "$(uname -m)" in
    x86_64)
      ZIG_ARCH=x86_64
      DEB_ARCH=amd64
      TARGET=x86_64-linux-gnu.2.31
      MIRROR=http://archive.ubuntu.com/ubuntu
      ;;
    aarch64|arm64)
      ZIG_ARCH=aarch64
      DEB_ARCH=arm64
      TARGET=aarch64-linux-gnu.2.31
      MIRROR=http://ports.ubuntu.com/ubuntu-ports
      ;;
    *)
      echo "linux-glibc231: unsupported arch $(uname -m)" >&2
      exit 1
      ;;
  esac
}

fetch() {
  url="$1"
  dest="$2"
  if [ -f "$dest" ]; then
    return 0
  fi
  echo "fetch $url"
  curl -fsSL "$url" -o "$dest.partial"
  mv "$dest.partial" "$dest"
}

prepare() {
  arch_vars
  mkdir -p "$LINK/debs" "$LINK/focal"
  real_ldc="$(command -v ldc2)"
  [ -n "$real_ldc" ] || { echo "linux-glibc231: ldc2 not on PATH" >&2; exit 1; }

  zig_tar="$LINK/debs/zig-${ZIG_ARCH}-linux-${ZIG_VERSION}.tar.xz"
  fetch "https://ziglang.org/download/${ZIG_VERSION}/zig-${ZIG_ARCH}-linux-${ZIG_VERSION}.tar.xz" "$zig_tar"
  if [ ! -x "$LINK/zig/zig" ]; then
    rm -rf "$LINK/zig"
    mkdir -p "$LINK/zig-src"
    tar -xJf "$zig_tar" -C "$LINK/zig-src"
    mv "$LINK/zig-src/zig-${ZIG_ARCH}-linux-${ZIG_VERSION}" "$LINK/zig"
    rm -rf "$LINK/zig-src"
  fi

  fetch "$MIRROR/pool/main/c/curl/${CURL_DEB}_${DEB_ARCH}.deb" "$LINK/debs/${CURL_DEB}_${DEB_ARCH}.deb"
  fetch "$MIRROR/pool/main/z/zlib/${ZLIB_DEB}_${DEB_ARCH}.deb" "$LINK/debs/${ZLIB_DEB}_${DEB_ARCH}.deb"
  extract_so "$LINK/debs/${CURL_DEB}_${DEB_ARCH}.deb" libcurl.so.4 "$LINK/focal/libcurl.so.4"
  extract_so "$LINK/debs/${ZLIB_DEB}_${DEB_ARCH}.deb" libz.so.1 "$LINK/focal/libz.so.1"
  ln -sfn libcurl.so.4 "$LINK/focal/libcurl.so"
  ln -sfn libz.so.1 "$LINK/focal/libz.so"

  # bash, not sh: the wrapper filters arguments. dash has no arrays, and
  # printf %q is not POSIX.
  cat > "$LINK/zigcc" << EOF
#!/usr/bin/env bash
set -euo pipefail
# Host libc search paths would let -lc bind the runner's glibc.
args=()
for a in "\$@"; do
  case "\$a" in
    -L/usr|-L/usr/*|-L/lib|-L/lib/*|-L/lib64|-L/lib64/*) ;;
    -lgcc|-lgcc_s|-lgcc_eh) ;;
    *) args+=("\$a") ;;
  esac
done
exec $(printf '%q' "$LINK/zig/zig") cc -target $TARGET -pie -Wl,-z,relro -Wl,-z,now -L$(printf '%q' "$LINK/focal") "\${args[@]}"
EOF
  cat > "$LINK/ldc2" << EOF
#!/bin/sh
exec $(printf '%q' "$real_ldc") -relocation-model=pic -gcc=$(printf '%q' "$LINK/zigcc") -L-L$(printf '%q' "$LINK/focal") -L-lunwind "\$@"
EOF
  chmod 0755 "$LINK/zigcc" "$LINK/ldc2"
  echo "linux-glibc231: linker ready ($TARGET)"
}

# Pull one shared object out of a .deb and copy the file the SONAME points at.
extract_so() {
  deb="$1"
  name="$2"
  dest="$3"
  stage="$(mktemp -d)"
  dpkg-deb -x "$deb" "$stage"
  found="$(find "$stage" -name "$name" -print -quit)"
  [ -n "$found" ] || { echo "linux-glibc231: $name not in $deb" >&2; rm -rf "$stage"; exit 1; }
  cp -L "$found" "$dest"
  rm -rf "$stage"
}

build() {
  prepare
  (cd "$ROOT" && dub build -b release --compiler="$LINK/ldc2")
  if command -v llvm-strip > /dev/null; then
    llvm-strip --strip-unneeded "$ROOT/d8ctl"
  else
    strip --strip-unneeded "$ROOT/d8ctl"
  fi
}

check() {
  bin="${1:?usage: linux-glibc231.sh check <binary>}"
  python3 "$ROOT/scripts/check-linux-binary.py" "$bin"
}

smoke() {
  bin="${1:?usage: linux-glibc231.sh smoke <binary>}"
  [ -f "$bin" ] || { echo "linux-glibc231: no $bin" >&2; exit 1; }
  stage="$(mktemp -d)"
  cp "$bin" "$stage/d8ctl"
  chmod 0755 "$stage/d8ctl"
  # libcurl4 is not in the base image. Installing it is the point: the binary
  # must load Ubuntu 20.04's libcurl and glibc, then start.
  docker run --rm -v "$stage:/work:ro" ubuntu:20.04 bash -c '
    set -euo pipefail
    apt-get update -qq
    apt-get install -y -qq libcurl4
    ldd /work/d8ctl
    /work/d8ctl --version
  '
  rm -rf "$stage"
}

cmd="${1:-}"
shift || true
case "$cmd" in
  prepare) prepare ;;
  build) build ;;
  check) check "$@" ;;
  smoke) smoke "$@" ;;
  *) usage ;;
esac
