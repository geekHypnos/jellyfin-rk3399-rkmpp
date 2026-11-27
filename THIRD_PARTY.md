# Third-party source and licenses

The original standalone router, build helper and synthetic tests are offered
under [Apache-2.0](LICENSE). Patch hunks include upstream context; patched
upstream files retain their original copyright and license notices. This
repository does not relicense upstream projects or distribute binaries.

| Patch targets | Upstream pinned in `pins.env` | License references |
| --- | --- | --- |
| Rockchip MPP | [rockchip-linux/mpp](https://github.com/rockchip-linux/mpp) | Modified files carry Rockchip notices and `Apache-2.0 OR MIT`; see [Apache-2.0](LICENSE) and [MPP MIT text](licenses/MPP-MIT). |
| librga | [nyanmisaka/rk-mirrors](https://github.com/nyanmisaka/rk-mirrors) | The modified `core/NormalRga.cpp` carries the Rockchip Electronics copyright and Apache-2.0 header; see [librga COPYING](licenses/librga-COPYING). |
| FFmpeg-Rockchip | [nyanmisaka/ffmpeg-rockchip](https://github.com/nyanmisaka/ffmpeg-rockchip) | See [upstream license notes](licenses/FFmpeg-LICENSE.md) and the accompanying license texts in `licenses/`. The example build explicitly enables GPL and version 3 options. |
