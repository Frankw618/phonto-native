"""Regenerate tiny, synthetic 10-bit video/full-range neutral-patch fixtures.

Uses the existing ffmpeg software libx265 encoder; installs nothing. Tests read
the committed MP4 files and do not require ffmpeg. Generated with ffmpeg 9.0.2,
QP 0 (not lossless transquant-bypass), one CPU pool and one frame thread.

Each 192x64 frame has three 64-pixel-wide gray patches. Video-range Y codes are
64/502/940; full-range Y codes are 0/512/1023. U and V are 512 throughout. These
encode black, approximately half code value, and white without HDR or gamut
conversion. All 24 frames are identical so motion estimation cannot explain
range differences. Start from raw pixels, never an already tagged HDR video.
"""

import pathlib
import shutil
import struct
import subprocess
import tempfile


encoder = shutil.which("ffmpeg")
if encoder is None:
    raise SystemExit("Existing ffmpeg is required only to regenerate these fixtures")
destination = pathlib.Path(__file__).resolve().parent

with tempfile.TemporaryDirectory(prefix="phonto-color-range-") as temporary:
    for name, codes, av_range, hevc_range in [
        ("video", [64, 502, 940], "tv", "limited"),
        ("full", [0, 512, 1023], "pc", "full"),
    ]:
        raw = pathlib.Path(temporary) / f"{name}.yuv"
        luma_row = b"".join(struct.pack("<H", code) * 64 for code in codes)
        chroma = struct.pack("<H", 512) * (96 * 32)
        raw.write_bytes((luma_row * 64 + chroma + chroma) * 24)
        output = destination / f"color-range-10bit-{name}.mp4"
        subprocess.run([
            encoder, "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
            "-f", "rawvideo", "-pixel_format", "yuv420p10le", "-video_size", "192x64",
            "-framerate", "24", "-color_range", av_range, "-i", str(raw),
            "-frames:v", "24", "-an", "-c:v", "libx265",
            "-x265-params", "qp=0:log-level=error:pools=1:frame-threads=1:keyint=24:"
            f"bframes=0:colorprim=1:transfer=1:colormatrix=1:range={hevc_range}",
            "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709",
            "-color_range", av_range, "-tag:v", "hvc1", str(output),
        ], check=True)

        # Verify the reproducible source meaning with an independent software
        # decoder. This does not substitute for the AVFoundation range test.
        decoded = subprocess.run([
            encoder, "-hide_banner", "-loglevel", "error", "-nostdin",
            "-hwaccel", "none", "-i", str(output), "-map", "0:v:0",
            "-f", "rawvideo", "-pix_fmt", "yuv420p10le", "-",
        ], check=True, stdout=subprocess.PIPE).stdout
        original = raw.read_bytes()
        if len(decoded) != len(original):
            raise SystemExit(f"{output.name}: software-decoded frame count changed")
        # QP 0 is still lossy: x265 may round full-range gray/chroma by up to
        # two 10-bit codes. Check this bound instead of claiming losslessness.
        differences = (
            abs(left[0] - right[0])
            for left, right in zip(struct.iter_unpack("<H", decoded), struct.iter_unpack("<H", original))
        )
        maximum_error = max(differences)
        if maximum_error > 2:
            raise SystemExit(f"{output.name}: unexpected source sample error {maximum_error}")
        print(f"{output.name}: 24 frames, software-decoded max code error {maximum_error}, {output.stat().st_size} bytes")
