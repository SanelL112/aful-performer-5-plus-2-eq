#!/usr/bin/env python3
"""Generate CamillaDSP YAML presets from EasyEffects JSON using exact LSP RLC (BT) biquads."""

import argparse
import json
import math
import os
import shutil
import subprocess
import sys

FS = 48000.0
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
EE_DIR = os.path.join(os.path.dirname(SCRIPT_DIR), "easyeffects")
OUT_DIR = os.path.expanduser("~/.config/camilladsp/presets")

MAPPING = {
    "harman": "AFUL Performer 5+2.json",
    "bass": "AFUL Performer 5+2 - Bass.json",
    "warm": "AFUL Performer 5+2 - Warm.json",
    "neutral": "AFUL Performer 5+2 - Neutral.json",
    "sub": "AFUL Performer 5+2 - Stock Sub.json",
    "full": "AFUL Performer 5+2 - Full.json",
    "jpop": "AFUL Performer 5+2 - J-Pop.json",
}


def lsp_bt_bilinear(f0, t, b):
    kf = 1.0 / math.tan(f0 * math.pi / FS)
    kf2 = kf * kf
    T = [t[0], t[1] * kf, t[2] * kf2]
    B = [b[0], b[1] * kf, b[2] * kf2]
    norm = 1.0 / (B[0] + B[1] + B[2])
    b0 = (T[0] + T[1] + T[2]) * norm
    b1 = 2.0 * (T[0] - T[2]) * norm
    b2 = (T[0] - T[1] + T[2]) * norm
    a1 = 2.0 * (B[0] - B[2]) * norm
    a2 = (B[0] - B[1] + B[2]) * norm
    return (b0, b1, b2, a1, a2)


def lsp_rlc_bt_bell(f0, gain_db, q):
    fg = 10 ** (gain_db / 20.0)
    angle = math.atan(fg)
    k = 2.0 * (1.0 / fg + fg) / (1.0 + 2.0 * q)
    return lsp_bt_bilinear(f0, [1.0, k * math.sin(angle), 1.0], [1.0, k * math.cos(angle), 1.0])


def lsp_rlc_bt_shelf(kind, f0, gain_db, q):
    fgain = 10 ** (gain_db / 20.0)
    gain = math.sqrt(fgain)
    fg = math.exp(math.log(gain) / 2.0)
    k = 2.0 / (1.0 + q)
    if kind == "Low Shelf":
        t = [fg * gain, k * gain, (1.0 / fg) * gain]
        b = [1.0 / fg, k, fg]
    else:
        b = [fg, k, 1.0 / fg]
        t = [(1.0 / fg) * gain, k * gain, fg * gain]
    return lsp_bt_bilinear(f0, t, b)


def detect_playback_device():
    """Pick 'External Headphones' on native Macs or 'Built-in Output' on Hackintosh/unified AppleHDA."""
    candidates = [
        shutil.which("SwitchAudioSource"),
        "/opt/homebrew/bin/SwitchAudioSource",
        "/usr/local/bin/SwitchAudioSource",
    ]
    switch_bin = next((p for p in candidates if p and os.path.exists(p)), None)
    if switch_bin:
        res = subprocess.run([switch_bin, "-a", "-t", "output"], capture_output=True, text=True)
        if res.returncode == 0:
            devs = {line.strip() for line in res.stdout.splitlines() if line.strip()}
            if "External Headphones" in devs or "MacBook Pro Speakers" in devs:
                return "External Headphones"
            if "Built-in Output" in devs:
                return "Built-in Output"
    return "External Headphones"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", help="Override CamillaDSP CoreAudio playback device name")
    args = parser.parse_args()

    playback_device = args.device or detect_playback_device()
    os.makedirs(OUT_DIR, exist_ok=True)
    camilla = os.path.expanduser("~/.local/bin/camilladsp")
    if not os.path.exists(camilla):
        camilla = "camilladsp"

    for key, fname in MAPPING.items():
        with open(os.path.join(EE_DIR, fname), encoding="utf-8") as f:
            data = json.load(f)

        eq = data["output"]["equalizer#0"]
        preamp = float(eq["input-gain"])
        num_bands = int(eq["num-bands"])
        left = eq["left"]

        lines = [
            f"# {fname} (exact EasyEffects LSP RLC BT coefficients)",
            "devices:",
            "  samplerate: 48000",
            "  chunksize: 512",
            "  enable_rate_adjust: true",
            "  capture:",
            "    type: CoreAudio",
            "    channels: 2",
            '    device: "BlackHole 2ch"',
            "  playback:",
            "    type: CoreAudio",
            "    channels: 2",
            f'    device: "{playback_device}"',
            "",
            "filters:",
            "  preamp:",
            "    type: Gain",
            "    parameters:",
            f"      gain: {preamp}",
        ]
        names = ["preamp"]
        for i in range(num_bands):
            band = left[f"band{i}"]
            if band.get("mute", False):
                continue
            ftype = band["type"]
            freq = float(band["frequency"])
            gain = float(band["gain"])
            q = float(band["q"])
            if ftype == "Bell":
                b0, b1, b2, a1, a2 = lsp_rlc_bt_bell(freq, gain, q)
            elif ftype in ("Low Shelf", "High Shelf"):
                b0, b1, b2, a1, a2 = lsp_rlc_bt_shelf(ftype, freq, gain, q)
            else:
                raise ValueError(f"Unsupported filter type: {ftype}")
            name = f"band{i}"
            names.append(name)
            lines.extend([
                f"  {name}:",
                "    type: Biquad",
                "    parameters:",
                "      type: Free",
                f"      a1: {a1:.12g}",
                f"      a2: {a2:.12g}",
                f"      b0: {b0:.12g}",
                f"      b1: {b1:.12g}",
                f"      b2: {b2:.12g}",
            ])

        lines.extend([
            "",
            "pipeline:",
            "  - type: Filter",
            "    channels: [0, 1]",
            "    names:",
        ])
        for n in names:
            lines.append(f"      - {n}")

        out_path = os.path.join(OUT_DIR, f"{key}.yml")
        with open(out_path, "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")

        res = subprocess.run([camilla, "-c", out_path], capture_output=True, text=True)
        if res.returncode != 0:
            print(res.stderr, file=sys.stderr)
            raise SystemExit(1)
        print(f"Generated {key}.yml ({res.stdout.strip()})")


if __name__ == "__main__":
    main()
