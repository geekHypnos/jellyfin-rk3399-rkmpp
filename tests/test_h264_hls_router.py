import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
ROUTER = ROOT / "wrapper" / "h264_hls_router.sh"
STEM = "0123456789abcdef0123456789abcdef"

ENDPOINT_STUB = """#!/bin/bash
printf '%s\\0' "$0" "$@" > "$CAPTURE_FILE"
printf 'legacy=%s:%s headroom=%s\\n' "${RKMPP_RGA2_VERIFIED_LEGACY:-0}" "${RKMPP_VEPU2_VERIFIED_LEGACY:-0}" "${rkmpp_rc_recovery_headroom:-0}" > "$ENV_FILE"
exit 0
"""

FLOCK_SHIM = """#!/usr/bin/env python3
import fcntl, os, sys, time
assert sys.argv[1] == "-w"
wait = float(sys.argv[2])
fd = int(sys.argv[3])
deadline = time.monotonic() + wait
while True:
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        sys.exit(0)
    except BlockingIOError:
        if time.monotonic() >= deadline:
            sys.exit(1)
        time.sleep(0.05)
"""


def base_jellyfin_argv(
    media_path,
    *,
    width_expr="setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709,scale=trunc(min(max(iw\\,ih*a)\\,960)/2)*2:trunc(ow/a/2)*2,format=yuv420p",
    maxrate="528000",
    bufsize="1056000",
    audio_map="0:1",
    audio_opts=("-codec:a:0", "copy"),
    pre_input=(),
    force_kf="expr:gte(t,n_forced*3)",
    start_number="0",
    profile_opts=("-profile:v:0", "baseline", "-level", "31"),
    out_root="/cache/transcodes",
):
    return [
        "-analyzeduration", "200M",
        "-probesize", "1G",
        *pre_input,
        "-i", f"file:{media_path}",
        "-map_metadata", "-1",
        "-map_chapters", "-1",
        "-threads", "0",
        "-map", "0:0",
        "-map", audio_map,
        "-map", "-0:s",
        "-codec:v:0", "libx264",
        "-preset", "veryfast",
        "-crf", "23",
        "-maxrate", maxrate,
        "-bufsize", bufsize,
        *profile_opts,
        "-x264opts:0", "subme=0:me_range=16:rc_lookahead=10:me=hex:open_gop=0",
        "-force_key_frames:0", force_kf,
        "-sc_threshold:v:0", "0",
        "-vf", width_expr,
        *audio_opts,
        "-copyts",
        "-avoid_negative_ts", "disabled",
        "-max_muxing_queue_size", "2048",
        "-f", "hls",
        "-max_delay", "5000000",
        "-hls_time", "3",
        "-hls_segment_type", "fmp4",
        "-hls_fmp4_init_filename", f"{STEM}-1.mp4",
        "-start_number", start_number,
        "-hls_segment_filename", f"{out_root}/{STEM}%d.mp4",
        "-hls_playlist_type", "vod",
        "-hls_list_size", "0",
        "-hls_segment_options", "movflags=+frag_discont+skip_sidx",
        "-y",
        f"{out_root}/{STEM}.m3u8",
    ]


class H264HlsRouterTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.media_dir = self.tmp / "media" / "Movies"
        self.media_dir.mkdir(parents=True)
        self.out_dir = self.tmp / "cache" / "transcodes"
        self.out_dir.mkdir(parents=True)
        self.lock_dir = self.tmp / "lock"
        self.lock_dir.mkdir()
        self.sw_bin = self.tmp / "software-ffmpeg"
        self.hw_bin = self.tmp / "hardware-ffmpeg"
        self.probe_bin = self.tmp / "ffprobe-stub"
        self.flock_bin = self.tmp / "flock-shim"
        self.capture = self.tmp / "capture.bin"
        self.env_capture = self.tmp / "env.txt"
        self.log_file = self.tmp / "router.log"

        for p, text in ((self.sw_bin, ENDPOINT_STUB), (self.hw_bin, ENDPOINT_STUB), (self.flock_bin, FLOCK_SHIM)):
            p.write_text(text, encoding="utf-8")
            p.chmod(0o755)
        self.set_probe_Info()

    def tearDown(self):
        self._tmp.cleanup()

    def set_probe_Info(
        self,
        *,
        codec_type="video",
        codec_name="h264",
        pix_fmt="yuv420p",
        width=1920,
        height=1080,
        sar="1:1",
        r_fps="24/1",
        avg_fps="24/1",
        field_order="progressive",
    ):
        body = "\n".join([
            "#!/bin/bash",
            f"cat <<'OUT'",
            f"codec_type={codec_type}",
            f"codec_name={codec_name}",
            f"pix_fmt={pix_fmt}",
            f"width={width}",
            f"height={height}",
            f"sample_aspect_ratio={sar}",
            f"r_frame_rate={r_fps}",
            f"avg_frame_rate={avg_fps}",
            f"field_order={field_order}",
            "OUT",
        ]) + "\n"
        self.probe_bin.write_text(body, encoding="utf-8")
        self.probe_bin.chmod(0o755)

    def make_movie(self, name="Synthetic Fixture.mp4"):
        p = self.media_dir / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(b"fake-media-header")
        return p

    def run_router(self, argv, extra_env=None):
        if self.capture.exists():
            self.capture.unlink()
        if self.env_capture.exists():
            self.env_capture.unlink()
        env = os.environ.copy()
        env.update({
            "TN3399_H264_HW_HLS": "1",
            "RKMPP_SOFTWARE_FFMPEG": str(self.sw_bin),
            "RKMPP_HARDWARE_FFMPEG": str(self.hw_bin),
            "RKMPP_FFPROBE": str(self.probe_bin),
            "RKMPP_TIMEOUT_BIN": "/nonexistent-timeout",
            "RKMPP_FLOCK_BIN": str(self.flock_bin),
            "RKMPP_OUTPUT_ROOT": str(self.out_dir),
            "RKMPP_ALLOWED_MEDIA_PREFIX": str(self.tmp / "media") + "/",
            "RKMPP_LOCK_DIR": str(self.lock_dir),
            "RKMPP_LOCK_WAIT_SEC": "0.2",
            "RKMPP_ROUTER_LOG": str(self.log_file),
            "CAPTURE_FILE": str(self.capture),
            "ENV_FILE": str(self.env_capture),
        })
        if extra_env:
            env.update(extra_env)
        proc = subprocess.run(["/bin/bash", str(ROUTER), *argv], env=env, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        raw = self.capture.read_bytes()
        self.assertTrue(raw.endswith(b"\0"))
        parts = raw[:-1].decode("utf-8").split("\0")
        return parts[0], parts[1:], self.env_capture.read_text(encoding="utf-8").strip()

    def test_bash_syntax_valid(self):
        proc = subprocess.run(["/bin/bash", "-n", str(ROUTER)], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)

    def test_h264_request_uses_the_hardware_pipeline(self):
        movie = self.make_movie()
        sw = base_jellyfin_argv(movie, out_root=str(self.out_dir))
        exe, args, env = self.run_router(sw)
        self.assertEqual(exe, str(self.hw_bin))
        self.assertEqual(env, "legacy=1:1 headroom=1")
        self.assertEqual(args.count("h264_rkmpp"), 2)
        self.assertTrue(any("scale_rkrga" in value for value in args))

    def test_client_seek_with_ss_offset_keyframes_and_start_number_hits_hardware(self):
        movie = self.make_movie("Daily Movie (2024).mp4")
        self.set_probe_Info(width=1920, height=1080, avg_fps="30000/1001", r_fps="30000/1001")
        sw = base_jellyfin_argv(
            movie,
            pre_input=("-ss", "00:15:30.000"),
            force_kf="expr:gte(t,930+n_forced*3)",
            start_number="310",
            maxrate="2500000",
            bufsize="5000000",
            audio_opts=("-codec:a:0", "copy", "-bsf:a", r"setts=dts=if(lt(DTS\,0)\,0\,DTS)"),
            out_root=str(self.out_dir),
        )
        exe, out_argv, env_line = self.run_router(sw)
        self.assertEqual(exe, str(self.hw_bin))
        self.assertIn("-bsf:a", out_argv)
        self.assertEqual(out_argv[out_argv.index("-bsf:a") + 1], r"setts=dts=if(lt(DTS\,0)\,0\,DTS)")
        # Not 528kbps, so 440k-specific headroom env should remain 0
        self.assertEqual(env_line, "legacy=1:1 headroom=0")
        self.assertIn("-ss", out_argv)
        ss_idx = out_argv.index("-ss")
        i_idx = out_argv.index("-i")
        self.assertLess(ss_idx, i_idx)
        self.assertEqual(out_argv[ss_idx + 1], "00:15:30.000")
        self.assertEqual(out_argv[out_argv.index("-start_number") + 1], "310")
        self.assertEqual(out_argv[out_argv.index("-force_key_frames:0") + 1], "expr:gte(t,930+n_forced*3)")
        # 29.97fps * 3s -> GOP 90
        self.assertEqual(out_argv[out_argv.index("-g:v:0") + 1], "90")

    def test_mkv_with_genpts_5_1_audio_downmix_and_cinema_aspect_720p(self):
        movie = self.make_movie("Action Film [1080p BluRay ' Director's Cut].mkv")
        self.set_probe_Info(width=1920, height=800, avg_fps="24000/1001")
        vf_both = (
            "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709,"
            "scale=trunc(min(max(iw\\,ih*a)\\,min(1280\\,720*a))/2)*2:"
            "trunc(min(max(iw/a\\,ih)\\,min(1280/a\\,720))/2)*2,format=yuv420p"
        )
        sw = base_jellyfin_argv(
            movie,
            pre_input=("-fflags", "+genpts", "-f", "matroska,webm"),
            width_expr=vf_both,
            maxrate="3000000",
            bufsize="6000000",
            audio_opts=("-codec:a:0", "libfdk_aac", "-ac", "2", "-ab", "256000", "-ar", "48000", "-af", "volume=2"),
            profile_opts=("-profile:v:0", "high", "-level", "41"),
            out_root=str(self.out_dir),
        )
        exe, out_argv, _ = self.run_router(sw)
        self.assertEqual(exe, str(self.hw_bin))
        # MKV does not set -strict_editlist
        self.assertNotIn("-strict_editlist", out_argv)
        # 1920x800 (2.4:1) scaled into 1280x720 -> 1280x532
        self.assertEqual(out_argv[out_argv.index("-vf") + 1], "scale_rkrga=w=1280:h=532:format=nv12,hwdownload,format=nv12")
        # libfdk_aac rewritten to native aac, preserving downmix boost & channels
        ac_idx = out_argv.index("-codec:a:0")
        self.assertEqual(out_argv[ac_idx + 1], "aac")
        self.assertEqual(out_argv[out_argv.index("-af") + 1], "volume=2")
        # Router log must never leak filename
        log_text = self.log_file.read_text(encoding="utf-8")
        self.assertNotIn("Director", log_text)
        self.assertIn("out=1280x532", log_text)

    def test_1080p_falls_back_with_default_bounds(self):
        movie = self.make_movie("FullHD.mp4")
        self.set_probe_Info(width=1920, height=1080, avg_fps="24/1")
        vf_1080 = "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709,scale=trunc(min(max(iw\\,ih*a)\\,1920)/2)*2:trunc(ow/a/2)*2,format=yuv420p"
        sw = base_jellyfin_argv(
            movie,
            width_expr=vf_1080,
            maxrate="6000000",
            bufsize="12000000",
            profile_opts=("-level", "31"),
            out_root=str(self.out_dir),
        )
        exe, out_argv, _ = self.run_router(sw)
        self.assertEqual(exe, str(self.sw_bin))
        self.assertEqual(out_argv, sw)

    def test_negative_cases_fall_back_untouched_to_stock_software(self):
        movie = self.make_movie("Sample.mp4")

        # 1. 320p below RKMPP_MIN_WIDTH=480 -> untouched software
        vf_320 = "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709,scale=trunc(min(max(iw\\,ih*a)\\,320)/2)*2:trunc(ow/a/2)*2,format=yuv420p"
        sw_320 = base_jellyfin_argv(movie, width_expr=vf_320, out_root=str(self.out_dir))
        exe, out_argv, _ = self.run_router(sw_320)
        self.assertEqual(exe, str(self.sw_bin))
        self.assertEqual(out_argv, sw_320)

        # 2. VC-1 selected video stream -> untouched software
        self.set_probe_Info(codec_name="vc1")
        sw_norm = base_jellyfin_argv(movie, out_root=str(self.out_dir))
        exe, out_argv, _ = self.run_router(sw_norm)
        self.assertEqual(exe, str(self.sw_bin))
        self.assertEqual(out_argv, sw_norm)

        # 3. 10-bit H.264 (Hi10P) -> untouched software
        self.set_probe_Info(codec_name="h264", pix_fmt="yuv420p10le")
        exe, out_argv, _ = self.run_router(sw_norm)
        self.assertEqual(exe, str(self.sw_bin))
        self.assertEqual(out_argv, sw_norm)

        # 4. Interlaced H.264 -> untouched software
        self.set_probe_Info(codec_name="h264", pix_fmt="yuv420p", field_order="tt")
        exe, out_argv, _ = self.run_router(sw_norm)
        self.assertEqual(exe, str(self.sw_bin))
        self.assertEqual(out_argv, sw_norm)

        # 5. Subtitle burn-in in -vf -> untouched software
        self.set_probe_Info(codec_name="h264", pix_fmt="yuv420p", field_order="progressive")
        vf_sub = vf_320.replace("320", "960") + ",subtitles='/media/Movies/Sample.srt'"
        sw_sub = base_jellyfin_argv(movie, width_expr=vf_sub, out_root=str(self.out_dir))
        exe, out_argv, _ = self.run_router(sw_sub)
        self.assertEqual(exe, str(self.sw_bin))
        self.assertEqual(out_argv, sw_sub)

        # 6. 1080p @ 60fps exceeds RK3399 VEPU2 1080p@30fps ceiling -> untouched software
        self.set_probe_Info(width=1920, height=1080, avg_fps="60/1", r_fps="60/1")
        vf_1080 = vf_320.replace("320", "1920")
        sw_1080_60 = base_jellyfin_argv(movie, width_expr=vf_1080, maxrate="8000000", bufsize="16000000", out_root=str(self.out_dir))
        exe, out_argv, _ = self.run_router(sw_1080_60)
        self.assertEqual(exe, str(self.sw_bin))
        self.assertEqual(out_argv, sw_1080_60)
        # Whereas 720p @ 60fps fits VEPU2 macroblock rate!
        vf_720 = vf_320.replace("320", "1280")
        sw_720_60 = base_jellyfin_argv(movie, width_expr=vf_720, maxrate="4000000", bufsize="8000000", out_root=str(self.out_dir))
        exe, _, _ = self.run_router(sw_720_60)
        self.assertEqual(exe, str(self.hw_bin))

        # 7. Gate disabled -> untouched software (including metadata query)
        exe, out_argv, _ = self.run_router(["-version"], extra_env={"TN3399_H264_HW_HLS": "0"})
        self.assertEqual(exe, str(self.sw_bin))
        self.assertEqual(out_argv, ["-version"])

    def test_flock_releases_across_sequential_seeks_and_falls_back_when_busy(self):
        movie = self.make_movie("Seekable.mp4")
        sw1 = base_jellyfin_argv(movie, out_root=str(self.out_dir))
        sw2 = base_jellyfin_argv(
            movie,
            pre_input=("-ss", "00:01:00.000"),
            force_kf="expr:gte(t,60+n_forced*3)",
            start_number="20",
            out_root=str(self.out_dir),
        )
        # Sequential seek invocations both get hardware (no one-shot fuse!)
        exe1, _, _ = self.run_router(sw1)
        exe2, _, _ = self.run_router(sw2)
        self.assertEqual(exe1, str(self.hw_bin))
        self.assertEqual(exe2, str(self.hw_bin))

        # Hold lock externally to simulate an active concurrent hardware session
        lock_path = self.lock_dir / "vepu.lock"
        with lock_path.open("w") as fp:
            fcntl.flock(fp.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            exe_busy, out_busy, _ = self.run_router(sw2, extra_env={"RKMPP_LOCK_WAIT_SEC": "0.1"})
            self.assertEqual(exe_busy, str(self.sw_bin))
            self.assertEqual(out_busy, sw2)


if __name__ == "__main__":
    unittest.main()
