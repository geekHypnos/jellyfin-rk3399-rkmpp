# Jellyfin RK3399 RKMPP

Source-only reference implementation for H.264 HLS transcoding on the TN3399 V3
(RK3399, Linux ARM64, audited vendor kernel `4.4.213-rk3399`).
The pipeline is **RKVDEC decode → RGA2 scale → VEPU2 H.264 encode**.
This is not an official Jellyfin project or an installer.

The deployed progenitor was exercised on one board at 960×540 and 1280×720,
including segment delivery, seeking and a software fallback control. This public
source snapshot does not include its exact deployment bundle, test media or logs.
It has not been validated on other boards or kernel builds.

## What routes to hardware

Opt-in HLS/fMP4 transcoding of a single 8-bit progressive H.264 video input.
The router checks the selected stream with ffprobe and constrains the command
shape, dimensions and filters. The defaults bound output width to 480–1280
pixels and height to 120–720 pixels. Direct Play does not invoke the router.
Unrecognized requests, unsupported streams, or an unavailable hardware lock
use stock FFmpeg unchanged. Failures *after* hardware starts are not retried.
This does not promise HEVC encoding, subtitle burn-in or concurrent hardware jobs.

## Build and test

Use a disposable, unprivileged Linux ARM64 environment. On Debian-like systems
the build and test dependencies are `git build-essential pkg-config cmake meson
ninja-build yasm nasm libdrm-dev zlib1g-dev libass-dev libx264-dev libx265-dev
libvpx-dev ca-certificates python3`. The script fetches the exact source revisions in
`pins.env`, applies the compatibility patches and installs into a new local
prefix. Match the target container libc/ABI before transferring any build.

```sh
./build/build-arm64.sh "$HOME/rkmpp-build"
python3 -m unittest discover -s tests -v
```

### Build with verified upstream archives

If the build environment has no network, first download the public source
archives on a networked machine (run from the repository root):

```sh
. ./pins.env
mkdir -p source-archives
curl -fL "https://codeload.github.com/rockchip-linux/mpp/tar.gz/$MPP_COMMIT" -o source-archives/mpp.tar.gz
curl -fL "https://codeload.github.com/nyanmisaka/rk-mirrors/tar.gz/$RGA_COMMIT" -o source-archives/rga.tar.gz
curl -fL "https://codeload.github.com/nyanmisaka/ffmpeg-rockchip/tar.gz/$FFMPEG_COMMIT" -o source-archives/ffmpeg.tar.gz
```

Copy only those three archives into the build environment. The build checks
each SHA-256 against `pins.env` before extraction and fails on a mismatch.
It applies the same patches and compiles into the same new prefix as the
default Git-fetch path:

```sh
SOURCE_ARCHIVE_DIR="$PWD/source-archives" ./build/build-arm64.sh "$HOME/rkmpp-build"
python3 -m unittest discover -s tests -v
```

The tests use synthetic arguments and stub FFmpeg/ffprobe binaries; they do not
require devices, media, Jellyfin or a network. The standalone build helper is
not a claim of byte-for-byte reproducibility or production compatibility.

### ARM64 build verification (2026-11-27)

A clean checkout of the public source, with the archive-input instructions
above, completed a full build in a fresh, non-root Linux ARM64 container on
Apple Silicon. Environment: Debian 13, GCC 14.2.0, CMake 3.31.6, and Meson 1.7.0.
The container had no Rockchip device mappings and no network during the build.

| Check | Result |
| --- | --- |
| Pinned sources and compatibility patches | All three archive SHA-256 checks and all eight patch applications passed. |
| Full build and install | MPP, librga, FFmpeg and ffprobe built and installed into a fresh prefix; both executables report FFmpeg 6.0.2 and are AArch64 ELF. |
| RKMPP/RGA components | FFmpeg lists the `h264_rkmpp` decoder and encoder and the `scale_rkrga` filter. |
| Software smoke test | Encoded two synthetic H.264 frames with libx264; ffprobe reported H.264, 160×120, two frames. |
| Router unit tests | 7 passed. |

This run verifies the **archive-based build path**, not the default direct
Git-fetch path end to end. Registering the Rockchip components does not test
hardware transcoding. No binaries, media or raw logs are published.

## Integration and rollback

Validate in an isolated Jellyfin instance first. Point `RKMPP_SOFTWARE_FFMPEG`
and `RKMPP_FFPROBE` at the original Jellyfin executables, and
`RKMPP_HARDWARE_FFMPEG` at the separate candidate. Scope the candidate's shared
library path to that executable only; do not inject it into the stock process.
Provide the existing media/cache roots and an instance-specific lock directory,
writable only by the service account. Hardware routing is disabled unless
`TN3399_H264_HW_HLS=1`; do not replace the stock executable in-place.
Use only audited device mappings and never run the container as privileged.
To revert, disable the flag, restore the original FFmpeg entry point and remove
your test instance's hardware device mappings. No project script writes to
a Jellyfin service or host configuration.

See [third-party notices](THIRD_PARTY.md) for source, attribution and licensing.
