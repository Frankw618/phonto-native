"""Regenerate tiny, wholly synthetic precision/color fixtures with existing ffmpeg.

No dependency installation, private media or wallpaper-state access. Tests read
the committed outputs and do not require ffmpeg. Generated with ffmpeg 9.0.2 and
its software libx265/libx264 encoders. The four 96x64 frames contain a horizontal
10-bit luma ramp; each following frame changes every Y/U/V code by one. QP 0
preserves the asserted sample codes while remaining decodable by AVFoundation
(x265 lossless transquant-bypass is deliberately not used).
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
with tempfile.TemporaryDirectory(prefix="phonto-source-quality-") as temporary:
    raw = pathlib.Path(temporary) / "gradient.yuv"
    with raw.open("wb") as output:
        for frame in range(4):
            for _ in range(64):
                for x in range(96):
                    output.write(struct.pack("<H", 64 + x * 9 + frame))
            for value in [448 + frame, 576 + frame]:
                output.write(struct.pack("<H", value) * (48 * 32))
    ten = destination / "source-quality-10bit-pq.mp4"
    subprocess.run([encoder, "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
        "-f", "rawvideo", "-pixel_format", "yuv420p10le", "-video_size", "96x64",
        "-framerate", "4", "-i", str(raw), "-frames:v", "4", "-c:v", "libx265",
        "-x265-params", "qp=0:log-level=error:pools=1:frame-threads=1:keyint=4:bframes=0:colorprim=9:transfer=16:colormatrix=9:range=limited:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(100000000,1):max-cll=10000,4000",
        "-tag:v", "hvc1", str(ten)], check=True)
    raw_eight = pathlib.Path(temporary) / "gradient-8bit.yuv"
    with raw_eight.open("wb") as output:
        for frame in range(4):
            for _ in range(64):
                output.write(bytes((64 + x * 9 + frame) // 4 for x in range(96)))
            for value in [448 + frame, 576 + frame]:
                output.write(bytes([value // 4]) * (48 * 32))
    subprocess.run([encoder, "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
        "-f", "rawvideo", "-pixel_format", "yuv420p", "-video_size", "96x64", "-framerate", "4",
        "-i", str(raw_eight), "-frames:v", "4", "-c:v", "libx264", "-crf", "10",
        "-preset", "medium", "-x264-params", "colorprim=bt709:transfer=bt709:colormatrix=bt709:range=limited:bframes=0",
        "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-color_range", "tv",
        str(destination / "source-quality-8bit-709.mp4")], check=True)
