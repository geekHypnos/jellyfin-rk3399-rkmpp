#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Run as an unprivileged user inside a disposable Linux ARM64 build environment.
set -euo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$root/pins.env"
[[ $# == 1 ]] || { echo "Usage: $0 /absolute/new/install-prefix" >&2; exit 2; }
prefix=$1
[[ $(uname -s) == Linux && $(uname -m) == aarch64 && $EUID != 0 ]] || {
  echo "A non-root Linux ARM64 build environment is required." >&2; exit 2;
}
[[ $prefix == /* && ! -e $prefix && ! -L $prefix && $prefix != *[[:space:]]* ]] || {
  echo "Choose a new absolute prefix without whitespace." >&2; exit 2;
}
jobs=${BUILD_JOBS:-2}
[[ $jobs =~ ^[1-9][0-9]*$ ]] || exit 2
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fetch() {
  local dest=$1 url=$2 commit=$3
  git init -q "$dest"
  git -C "$dest" fetch -q --depth 1 "$url" "$commit"
  [[ $(git -C "$dest" rev-parse FETCH_HEAD) == "$commit" ]]
  git -C "$dest" checkout -q --detach "$commit"
}
apply() {
  local dest=$1 name
  shift
  for name in "$@"; do
    git -C "$dest" apply --check "$root/patches/$name.patch"
    git -C "$dest" apply "$root/patches/$name.patch"
  done
}
unpack_pinned_archive() {
  local name=$1 hash=$2 archive
  archive="$work/$name.tar.gz"
  cp -- "$SOURCE_ARCHIVE_DIR/$name.tar.gz" "$archive"
  printf '%s  %s\n' "$hash" "$archive" | sha256sum -c -
  mkdir -- "$work/$name"
  tar --extract --gzip --file "$archive" --directory "$work/$name" --strip-components=1
}
if [[ -n ${SOURCE_ARCHIVE_DIR:-} ]]; then
  unpack_pinned_archive mpp "$MPP_ARCHIVE_SHA256"
  unpack_pinned_archive rga "$RGA_ARCHIVE_SHA256"
  unpack_pinned_archive ffmpeg "$FFMPEG_ARCHIVE_SHA256"
else
  fetch "$work/mpp" "$MPP_URL" "$MPP_COMMIT"
  fetch "$work/rga" "$RGA_URL" "$RGA_COMMIT"
  fetch "$work/ffmpeg" "$FFMPEG_URL" "$FFMPEG_COMMIT"
fi
apply "$work/mpp" mpp-compatible-fallback mpp-legacy-set-client mpp-vepu2-verified-set-client mpp-rc-recovery-headroom
apply "$work/rga" librga-verified-legacy-open
apply "$work/ffmpeg" legacy-rga2-sync ffmpeg-h264-frame-bound-idr ffmpeg-rkmpp-h264-editlist-experiment
mkdir -- "$prefix"
export PKG_CONFIG_PATH="$prefix/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export LD_LIBRARY_PATH="$prefix/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
cmake -S "$work/mpp" -B "$work/mpp-build" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib -DBUILD_TEST=OFF
cmake --build "$work/mpp-build" -j "$jobs"
cmake --install "$work/mpp-build"
meson setup "$work/rga-build" "$work/rga" --prefix="$prefix" --libdir=lib \
  --buildtype=release --default-library=shared -Dlibdrm=false -Dlibrga_demo=false
ninja -C "$work/rga-build" -j "$jobs"
ninja -C "$work/rga-build" install
mkdir "$work/ffmpeg-build"
cd "$work/ffmpeg-build"
"$work/ffmpeg/configure" --prefix="$prefix" --disable-autodetect \
  --enable-pthreads --enable-zlib --enable-gpl --enable-version3 --enable-libdrm \
  --enable-rkmpp --enable-rkrga --enable-libass --enable-libx264 --enable-libx265 \
  --enable-libvpx --enable-shared --disable-static --disable-doc --disable-debug \
  --disable-opencl --disable-ffplay \
  --extra-cflags="-DFF_RKRGA_LEGACY_RGA2=1 -I$prefix/include" \
  --extra-ldflags="-L$prefix/lib"
make -j "$jobs"
make install
printf 'Built into %s; use its lib directory for the candidate only.\n' "$prefix"
