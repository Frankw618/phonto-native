#!/usr/bin/env python3
"""Resample the pinned Stellarium atmosphere mesh using only Python's stdlib.

This offline build aid performs no network access. The application reads the
generated immutable lookup only. See upstream-source.json and README.md.
"""

from __future__ import annotations

import argparse
import bisect
import hashlib
import json
import math
from pathlib import Path
import random
import struct


SOURCE_SHA256 = "64eb2df7e6382a3c60b05098368789b52d07b82bb03193793bf36a6182c065e9"
MAGIC = b"PSKYXY1\0"
AZIMUTHS = [0, .5, 1, 2, 3, 5, 7.5, 10, 12.5, 15, 20, 25, 30, 35, 40,
            45, 50, 55, 60, 65, 70, 75, 80, 90, 100, 110, 120, 130, 140,
            150, 160, 170, 180]
VIEW_COORDINATES = [i / 20 for i in range(21)]


def f32(value):
    return struct.unpack("<f", struct.pack("<f", value))[0]


class Triangle:
    def __init__(self, a, b, c):
        self.a, self.b, self.c = a, b, c
        self.det = (b[1] - c[1]) * (a[0] - c[0]) + (c[0] - b[0]) * (a[1] - c[1])
        if abs(self.det) < 1e-16:
            raise ValueError("Degenerate source triangle")

    def sample(self, u, v):
        a, b, c = self.a, self.b, self.c
        p = ((b[1] - c[1]) * (u - c[0]) + (c[0] - b[0]) * (v - c[1])) / self.det
        q = ((c[1] - a[1]) * (u - c[0]) + (a[0] - c[0]) * (v - c[1])) / self.det
        r = 1 - p - q
        if min(p, q, r) < -1e-8:
            return None
        return tuple(p * a[k] + q * b[k] + r * c[k] for k in (2, 3, 4))

    def hemisphere_mean_contribution(self):
        # Seven-point triangle quadrature. u=relative azimuth/pi and
        # v=sqrt(view elevation/(pi/2)); hemisphere symmetry gives the
        # solid-angle mean Jacobian pi*v*cos(pi*v*v/2).
        points = [((1/3, 1/3, 1/3), .225)]
        for a, b, weight in [(.059715871789770, .470142064105115, .132394152788506),
                             (.797426985353087, .101286507323456, .125939180544827)]:
            points.extend([((a, b, b), weight), ((b, a, b), weight), ((b, b, a), weight)])
        total = 0
        for (p, q, r), weight in points:
            v = p * self.a[1] + q * self.b[1] + r * self.c[1]
            y = p * self.a[4] + q * self.b[4] + r * self.c[4]
            total += weight * y * math.pi * v * math.cos(math.pi * v * v / 2)
        return abs(self.det) * .5 * total


class Layer:
    def __init__(self, elevation, norm, vertices, indices):
        self.elevation = f32(elevation)
        self.norm = norm
        self.triangles = []
        self.degenerate_count = 0
        for j in range(0, len(indices), 3):
            try:
                self.triangles.append(Triangle(*(vertices[i] for i in indices[j:j+3])))
            except ValueError:
                # Quantized source vertices can coincide. Zero-area triangles
                # do not cover any pixels or contribute to the solid angle.
                self.degenerate_count += 1
        self.bins = [[] for _ in range(16 * 16)]
        for triangle in self.triangles:
            corners = (triangle.a, triangle.b, triangle.c)
            x0, x1 = (min(15, max(0, int(f(p[0] for p in corners) * 16))) for f in (min, max))
            y0, y1 = (min(15, max(0, int(f(p[1] for p in corners) * 16))) for f in (min, max))
            for y in range(y0, y1 + 1):
                for x in range(x0, x1 + 1):
                    self.bins[y * 16 + x].append(triangle)
        self.mean = sum(t.hemisphere_mean_contribution() for t in self.triangles)

    def sample(self, azimuth, view_coordinate):
        u, v = azimuth / 180, view_coordinate
        cell = min(15, max(0, int(v * 16))) * 16 + min(15, max(0, int(u * 16)))
        for triangle in self.bins[cell]:
            sample = triangle.sample(u, v)
            if sample is not None:
                return sample
        raise ValueError(f"Mesh does not cover {self.elevation=}, {u=}, {v=}")


def load_source(path):
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != SOURCE_SHA256:
        raise ValueError("Pinned source SHA-256 mismatch")
    if data[:8] != b"AtmoMesh" or data[8] != 1:
        raise ValueError("Unsupported source format")
    count = struct.unpack_from("<H", data, 10)[0]
    elevations = struct.unpack_from(f"<{count}f", data, 12)
    norms = struct.unpack_from(f"<{count}f", data, 12 + 4 * count)
    offset, layers = 12 + 8 * count, []
    for elevation, norm in zip(elevations, norms):
        vertex_count, triangle_count = struct.unpack_from("<HH", data, offset)
        offset += 4
        vertices = [(u / 65535, v / 65535, x / 255, y / 255, Y / 65535 * norm)
                    for u, v, x, y, Y in struct.iter_unpack("<HHBBH", data[offset:offset + vertex_count * 8])]
        offset += vertex_count * 8
        indices = struct.unpack_from(f"<{triangle_count * 3}H", data, offset)
        offset += triangle_count * 6
        if max(indices) >= vertex_count or not math.isfinite(norm) or norm <= 0:
            raise ValueError("Invalid source layer")
        layers.append(Layer(elevation * 180 / math.pi, norm, vertices, indices))
    if offset != len(data):
        raise ValueError("Trailing or missing source data")
    layers.reverse()
    if len(layers) != 91 or layers[0].elevation != -18 or layers[-1].elevation != 90:
        raise ValueError("Unexpected source domain")
    return layers


def bracket(axis, value):
    value = min(axis[-1], max(axis[0], value))
    upper = min(len(axis) - 1, max(1, bisect.bisect_left(axis, value)))
    lower = upper - 1
    return lower, upper, (value - axis[lower]) / (axis[upper] - axis[lower])


def mix(a, b, t):
    return a + (b - a) * t


def source_sample(layers, solar, view, azimuth, upstream=False):
    a, b, t = bracket([layer.elevation for layer in layers], solar)
    va, vb = (layers[i].sample(azimuth, math.sqrt(view / 90)) for i in (a, b))
    if upstream:
        # The Stellarium renderer blends sqrt(normalized Y) and interpolates
        # the normalization separately. This comparison isolates that choice.
        Y = mix(math.sqrt(va[2] / layers[a].norm), math.sqrt(vb[2] / layers[b].norm), t) ** 2
        Y *= mix(layers[a].norm, layers[b].norm, t)
    else:
        Y = 2 ** mix(math.log2(va[2]), math.log2(vb[2]), t)
    return (mix(va[0], vb[0], t), mix(va[1], vb[1], t), Y)


def generate(layers):
    cells = []
    for layer in layers:
        for view in VIEW_COORDINATES:
            for azimuth in AZIMUTHS:
                x, y, Y = layer.sample(azimuth, view)
                if not (0 < x < 1 and 0 < y < 1 and Y > 0 and math.isfinite(Y)):
                    raise ValueError("Invalid reference sample")
                cells.append((round(x * 65535), round(y * 65535), f32(math.log2(Y))))
    data = bytearray(struct.pack("<8sIHHHH", MAGIC, 1, len(layers), len(AZIMUTHS), len(VIEW_COORDINATES), 0))
    for values in ([layer.elevation for layer in layers], AZIMUTHS, VIEW_COORDINATES,
                   [layer.mean for layer in layers]):
        data.extend(struct.pack(f"<{len(values)}f", *values))
    for cell in cells:
        data.extend(struct.pack("<HHf", *cell))
    if len(data) > 500 * 1024:
        raise ValueError("Lookup exceeds 500 KiB budget")
    return bytes(data), cells


def compact_sample(layers, cells, solar, view, azimuth):
    sa, sb, st = bracket([layer.elevation for layer in layers], solar)
    va, vb, vt = bracket([f32(v) for v in VIEW_COORDINATES], math.sqrt(view / 90))
    aa, ab, at = bracket(AZIMUTHS, azimuth)
    def cell(s, v, a, channel):
        value = cells[(s * len(VIEW_COORDINATES) + v) * len(AZIMUTHS) + a][channel]
        return value / 65535 if channel < 2 else value
    values = []
    for channel in range(3):
        def layer(s):
            return mix(mix(cell(s, va, aa, channel), cell(s, va, ab, channel), at),
                       mix(cell(s, vb, aa, channel), cell(s, vb, ab, channel), at), vt)
        values.append(mix(layer(sa), layer(sb), st))
    values[2] = 2 ** values[2]
    return tuple(values)


def summarize(errors):
    ordered = sorted(errors)
    return {"median": ordered[len(ordered)//2], "p95": ordered[int(.95 * (len(ordered)-1))],
            "maximum": ordered[-1]}


def validate(layers, cells, data):
    rng = random.Random(20261019)
    chroma, log_y, relative, absolute, upstream_log_y = [], [], [], [], []
    worst = []
    for i in range(4096):
        # Half the independently selected points emphasize the twilight range.
        solar = rng.uniform(-18, 0 if i % 2 == 0 else 90)
        view, azimuth = 90 * rng.random() ** 2, 180 * rng.random()
        source = source_sample(layers, solar, view, azimuth)
        upstream = source_sample(layers, solar, view, azimuth, upstream=True)
        compact = compact_sample(layers, cells, solar, view, azimuth)
        ce = math.hypot(compact[0] - source[0], compact[1] - source[1])
        le = abs(math.log2(compact[2] / source[2]))
        chroma.append(ce); log_y.append(le)
        relative.append(abs(compact[2] - source[2]) / max(source[2], 1e-4))
        absolute.append(abs(compact[2] - source[2]))
        upstream_log_y.append(abs(math.log2(source[2] / upstream[2])))
        worst.append((le, solar, view, azimuth, source[2], compact[2]))
    fixtures = []
    for solar in [45, 0, -6, -12, -18]:
        for view, azimuth in [(90, 90), (0, 0), (0, 90), (0, 180), (45, 0)]:
            fixtures.append({"solarAltitudeDegrees": solar, "viewElevationDegrees": view,
                             "relativeAzimuthDegrees": azimuth,
                             "sourceXYLuminance": source_sample(layers, solar, view, azimuth),
                             "lookupXYLuminance": compact_sample(layers, cells, solar, view, azimuth)})
    held_out_fixtures = []
    for solar, view, azimuth in [(-7.238, 8.65, 67.875), (-11.375, 2.83, 12.3), (-3.875, 15.7, 153.2),
                                (33.3, 47.3, 42.7), (-16.7, .075, 5.3)]:
        held_out_fixtures.append({"solarAltitudeDegrees": solar, "viewElevationDegrees": view,
                                  "relativeAzimuthDegrees": azimuth,
                                  "sourceXYLuminance": source_sample(layers, solar, view, azimuth),
                                  "lookupXYLuminance": compact_sample(layers, cells, solar, view, azimuth)})
    return {"method": "Original triangle barycentric sampler versus quantized regular-grid lookup; no physical-atmosphere ground truth claim",
            "sampleCount": len(chroma), "randomSeed": 20261019,
            "domainSolarDegrees": [-18, 90], "viewElevationDegrees": [0, 90], "relativeAzimuthDegrees": [0, 180],
            "sourceSHA256": SOURCE_SHA256, "lookupSHA256": hashlib.sha256(data).hexdigest(),
            "sourceZeroAreaTrianglesSkipped": sum(layer.degenerate_count for layer in layers),
            "lookupBytes": len(data), "dimensions": [len(layers), len(VIEW_COORDINATES), len(AZIMUTHS)],
            "chromaticityDistance": summarize(chroma), "absoluteLog2LuminanceRatio": summarize(log_y),
            "relativeLuminanceErrorDenominatorFloor1eMinus4": summarize(relative),
            "absoluteLuminanceError": summarize(absolute),
            "logSolarVersusUpstreamInterpolationAbsoluteLog2Ratio": summarize(upstream_log_y),
            "largestLogLuminanceErrors": [{"log2Error": row[0], "solar": row[1], "view": row[2], "azimuth": row[3],
                                           "sourceLuminance": row[4], "lookupLuminance": row[5]}
                                          for row in sorted(worst, reverse=True)[:5]],
            "layerMeanLuminance": [{"solarAltitudeDegrees": layer.elevation, "luminance": layer.mean} for layer in layers],
            "fixtures": fixtures, "heldOutFixtures": held_out_fixtures}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=Path(__file__).with_name("lightweight.amsh"))
    parser.add_argument("--output", type=Path, default=Path(__file__).parents[2] / "Sources/PhontoManager/Resources/solar-sky-reference.bin")
    parser.add_argument("--report", type=Path, default=Path(__file__).with_name("reference-validation.json"))
    parser.add_argument("--check", action="store_true", help="Verify current output/report without modifying files")
    args = parser.parse_args()
    layers = load_source(args.source)
    data, cells = generate(layers)
    report = validate(layers, cells, data)
    report_text = json.dumps(report, indent=2) + "\n"
    if args.check:
        if args.output.read_bytes() != data or args.report.read_text() != report_text:
            raise ValueError("Generated lookup or validation report differs from checked-in files")
    else:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_bytes(data)
        args.report.write_text(report_text)
    print(json.dumps({key: report[key] for key in ["lookupBytes", "lookupSHA256", "dimensions", "chromaticityDistance",
                                                  "absoluteLog2LuminanceRatio", "relativeLuminanceErrorDenominatorFloor1eMinus4",
                                                  "logSolarVersusUpstreamInterpolationAbsoluteLog2Ratio"]}, indent=2))


if __name__ == "__main__":
    main()
