# mac-mosaic

**Frame-accurate, zero-leak video redaction (mosaic / blur / solid) for screen recordings and handheld phone videos filming screens — powered by native macOS Vision + Metal GPU.**

专为 macOS / Apple Silicon 打造的**逐帧零漏码屏幕视频打码工具集与 AI Agent Skill**：支持录屏与手机手持拍电脑/手机屏幕，天然免疫手指遮挡、剧烈晃动、左右运镜、拉远变焦与页面滚动，4K 60fps Metal GPU 渲染 ~95 fps，零第三方 Python/OpenCV 依赖。

---

## Why mac-mosaic? / 为什么做这套方案？

Redacting sensitive text/columns in handheld videos filming a screen (e.g. hiding vulnerability IDs, bug details, usernames, account balances, or URLs while keeping dates and totals visible) usually breaks naive approaches:

| Approach | Failure Mode |
| :--- | :--- |
| Frame-by-frame OCR boxes | Drops out during motion blur, edge clipping, or hand occlusion → **leaks** |
| Pure optical flow / registration chaining | Drifts over hundreds of frames & gets pulled by a moving hand → **misaligned** |
| Feeding every frame to a Vision LLM | Huge token burn + slow + still jitters |

**mac-mosaic** fuses two native Apple Vision signals on-device:
1. **OCR-Anchor Planar Homography (Zero Drift, Hand-Immune)**: Text on the rigid screen plane gives global RANSAC homographies. Hands have no text, so hand occlusion never pulls the mask.
2. **Bidirectional Optical Homography Bridging (`VNHomographicImageRegistrationRequest`)**: Bridges unanchored gaps (between OCR strides, fast motion-blurred pans, or zoomed-out frames) forward + backward with smoothstep blending.
3. **Two-Stage Zero-Leak Audit**: Pre-render geometric verification against every sensitive OCR box + post-render Vision OCR scan on the final MP4 to guarantee **0 readable leaks**.
4. **Adaptive Metal GPU Rendering**: Pre-blur (`CIGaussianBlur`) + width-adaptive `CIPixellate` so text is unrecoverable at any zoom level, rendered at ~95 fps in 4K 60fps HEVC (`hvc1`) with lossless audio passthrough.

---

## Benchmarks (Apple Silicon, 4K 60fps Portrait `2160×3840`, 917 Frames)

- **Consecutive Optical Homography (`VNHomographicImageRegistrationRequest`)**: ~110 fps (~8.3s for 917 frames)
- **Combined Track + 400-Frame Accurate Chinese/English Vision OCR**: ~110s total (4 concurrent workers)
- **Metal GPU 4K HEVC Rendering (`CIGaussianBlur` + `CIPixellate` + `CIBlendWithMask`)**: **~95 fps (~9.7s for 917 frames)**
- **Zero-Leak Audit**: 0 leaked corners across 5,660 sensitive boxes; 0 post-render Vision OCR hits; 0 overlaps on keep-visible columns

---

## Requirements

- **macOS** (Apple Silicon recommended, macOS 13+)
- **Xcode Command Line Tools** (`swiftc`)
- **FFmpeg** (`brew install ffmpeg`)
- **Python 3** (stock macOS `python3` stdlib only — no `numpy`, no `opencv` needed!)

---

## Quick Start 1: Use as an AI Agent Skill (Recommended)

Works with **Antigravity (`agy`)**, **Claude Code**, **Codex**, **OpenCode**, **Cursor**, and any Agent Skills-compatible client.

Install directly into your global skills directory:

```bash
# Option A: Copy the skill folder
mkdir -p ~/.agents/skills
git clone https://github.com/tu95/mac-mosaic.git /tmp/mac-mosaic
cp -R /tmp/mac-mosaic/skills/video-screen-redact ~/.agents/skills/

# Option B: Via skills CLI (if installed)
npx skills add tu95/mac-mosaic
```

Then simply drop a video in your workspace and ask your agent:

> "帮我把这个视频里的敏感列和编号全部打码，只保留日期和金额。"
> "Redact the vulnerability IDs and details in this video, keeping only the dates and amounts visible."

The agent will inspect a contact sheet + audio intent, extract Vision tracks locally, solve & audit zero-leak frame masks, render via Metal GPU, and visually + OCR verify the output.

---

## Quick Start 2: Standalone CLI Usage

### 1. Build Native Swift Tools

```bash
git clone https://github.com/tu95/mac-mosaic.git
cd mac-mosaic
./build.sh
```

This compiles three zero-dependency binaries into `bin/`:
- `bin/extract_tracks` — Extracts per-frame `VNHomographicImageRegistrationRequest` + concurrent Apple Vision OCR (`zh-Hans` + `en-US`) to `tracks.json`
- `bin/render_mosaic` — Renders per-frame single-quad or multi-quad redaction (`--style mosaic|blur|solid`) via Metal GPU CoreImage to HEVC `.mov`
- `bin/ocr_image` — Fast Apple Vision OCR dump for keyframe inspection & post-render leak auditing

### 2. Extract Motion & OCR Tracks

```bash
./bin/extract_tracks input.mov tracks.json --ocr-stride 3 --dense 595:640
```

- Auto-handles portrait (`-90°`, `+90°`), `180°`, and landscape videos via `preferredTransform`.
- Use `--dense start:end` (repeatable) around page scrolls or fast transitions.

### 3. Solve & Audit Per-Frame Mask Quads

Use the pure-Python library in [`python/homography.py`](./python/homography.py) (see [`skills/video-screen-redact/references/homography_solver.md`](./skills/video-screen-redact/references/homography_solver.md) for the exact workflow) to produce `masks.json`:

```json
{
  "width": 2160,
  "height": 3840,
  "quads": [
    [
      {"x": 0.35, "y": 0.51},
      {"x": 0.98, "y": 0.52},
      {"x": 0.95, "y": 0.81},
      {"x": 0.34, "y": 0.79}
    ]
  ]
}
```

For multiple disjoint regions per frame, use `"multiQuads"` instead of `"quads"`:

```json
{
  "width": 2160,
  "height": 3840,
  "multiQuads": [
    [
      [{"x": 0.1, "y": 0.1}, {"x": 0.4, "y": 0.1}, {"x": 0.4, "y": 0.2}, {"x": 0.1, "y": 0.2}],
      [{"x": 0.3, "y": 0.5}, {"x": 0.9, "y": 0.5}, {"x": 0.9, "y": 0.8}, {"x": 0.3, "y": 0.8}]
    ]
  ]
}
```

### 4. Render Full-Resolution Redacted Video & Mux Audio

```bash
# Render video track on Metal GPU (--style mosaic | blur | solid)
./bin/render_mosaic input.mov masks.json video_only.mov --style mosaic --bitrate 42000000

# Mux original audio bit-for-bit with universal Apple/WeChat hvc1 tag
ffmpeg -y -i video_only.mov -i input.mov \
  -map 0:v:0 -map 1:a:0 -c:v copy -tag:v hvc1 -c:a copy -movflags +faststart \
  output_masked.mp4
```

### 5. Post-Render Zero-Leak OCR Audit

```bash
ffmpeg -y -i output_masked.mp4 -vf "fps=1" audit_%02d.jpg
./bin/ocr_image audit_*.jpg
```

---

## Repository Structure

```text
mac-mosaic/
├── README.md
├── LICENSE
├── build.sh                          # Compiles all 3 native Swift CLI tools into bin/
├── scripts/
│   ├── extract_tracks.swift          # AVFoundation + Vision homography & concurrent OCR extractor
│   ├── render_mosaic.swift           # Metal GPU CoreImage renderer (mosaic / blur / solid, multi-quad)
│   └── ocr_image.swift               # Standalone Apple Vision OCR utility
├── python/
│   └── homography.py                 # Pure-Python DLT/RANSAC, Vision warp conversion, bridging & audit lib
└── skills/
    └── video-screen-redact/          # Plug-and-play AI Agent Skill
        ├── SKILL.md
        ├── references/
        │   └── homography_solver.md
        └── scripts/
            ├── extract_tracks.swift
            ├── render_mosaic.swift
            └── ocr_image.swift
```

---

## Technical Gotchas Solved

- **Apple Vision `VNHomographicImageRegistrationRequest` direction**: Performing `VNHomographicImageRegistrationRequest(targetedCGImage: curr)` on `prev` returns a column-major 3×3 `warpTransform` mapping **`curr → prev`** in **bottom-left pixel coordinates**. `convert_vision_step_homography()` in `python/homography.py` inverts and converts it to top-left normalized `[0..1, 0..1]` `prev → curr`.
- **Collinear landmark guard**: `has_2d_spread()` checks the minor covariance eigenvalue so 1D single-column text matches never produce distorted perspective tilts.
- **Anti-depixelation mosaic**: Always applies `CIGaussianBlur` *before* `CIPixellate` with block size scaled to the projected quad width, preventing stroke-average reconstruction on 4K frames.

## License

[MIT](./LICENSE)
