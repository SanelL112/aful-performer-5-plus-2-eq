# AFUL Performer 5+2 (Performer 7) EQ Presets

Parametric EQ presets and a Linux EasyEffects CLI switcher for the **AFUL Performer 5+2 / Performer 7** (2DD + 4BA + 1 Micro-Planar) IEMs.

Includes both **EasyEffects JSON** presets (Linux) and **Equalizer APO / AutoEQ `.txt`** files (macOS: SoundSource, eqMac, CamillaDSP, etc.).

## Presets

| Preset | Profile | Description |
| --- | --- | --- |
| **AFUL Performer 5+2** | Harman IE 2019 | Balanced reference tuning (derived from Super Review's measurement via AutoEq). |
| **AFUL Performer 5+2 - Bass** | Harman + Bass Boost | Harman mids/treble with an added sub-bass & mid-bass shelf for EDM/hip-hop. |
| **AFUL Performer 5+2 - Warm** | Warm / Anti-Fatigue | Preserves stock character while gently taming `3–10 kHz` micro-planar brightness. |
| **AFUL Performer 5+2 - Neutral** | JM-1 / Neutral-leaning | More natural lower-mids and a gentler `3 kHz` ear-gain boost than Harman. |
| **AFUL Performer 5+2 - Stock Sub** | Stock + Sub-Bass Shelf | Pure stock Performer 5+2 tuning with a `+2.5 dB` `55 Hz` low shelf. |
| **AFUL Performer 5+2 - Full** | Full / Instrumental | Sub-bass + `180 Hz` body with `3.2 / 5.8 / 9.5 kHz` smoothing for less vocal harshness. |
| **AFUL Performer 5+2 - J-Pop** | J-Pop / Fast & Clear | Clears `175 Hz` mid-bass mud and restores `2.85 kHz` articulation for dense tracks without harshness. |

## Linux (EasyEffects + `iem-eq`)

Copy the presets and CLI switcher:

```bash
mkdir -p ~/.local/share/easyeffects/output ~/.local/share/easyeffects/autoload/output ~/.local/bin
cp easyeffects/*.json ~/.local/share/easyeffects/output/
cp easyeffects/autoload/*.json ~/.local/share/easyeffects/autoload/output/
cp bin/iem-eq ~/.local/bin/ && chmod +x ~/.local/bin/iem-eq
```

Switch presets from the terminal:

```bash
iem-eq harman    # Harman IE 2019
iem-eq bass      # Harman + Bass Boost
iem-eq warm      # Warm & relaxed
iem-eq neutral   # JM-1 / Neutral-leaning
iem-eq sub       # Stock + 55 Hz sub-bass shelf
iem-eq full      # Full / Instrumental (smooth vocals)
iem-eq jpop      # J-Pop / Fast & Clear (dense tracks)
iem-eq toggle    # Toggle EasyEffects bypass
```

## macOS (`macos/` & `peq-txt/`)

### Automated setup (CamillaDSP + ProxyAudioDevice + `IEM EQ.app` menu bar switcher)

Free, system-wide EQ with native macOS keyboard volume control, auto-pause when switching to AirPods/Speakers, and instant WebSocket preset hot-reloading:

```bash
chmod +x macos/install.sh && ./macos/install.sh
```

Includes:
- **`IEM EQ.app`** menu bar switcher (`🎧` icon) with auto-enable on headphone plug-in and safe hardware volume handoff.
- **`iem-eq`** CLI (`iem-eq harman|bass|warm|neutral|sub|full|on|off|toggle|status`).
- Exact EasyEffects `LSP RLC (BT)` biquad conversion via `macos/generate-camilladsp-presets.py`.

### Manual import (`peq-txt/`)

The files in `peq-txt/` use standard Parametric EQ (`Preamp` + `Filter` `LSC`/`PK`/`HSC`) format:

- **SoundSource (Rogue Amoeba):** Add **AUNBandEQ** or **Headphone EQ** → Import from `.txt` (or enter the bands from `peq-txt/*.txt`).
- **eqMac:** Open Equalizer → **Advanced / Parametric** → Import AutoEq / APO `.txt` file.
