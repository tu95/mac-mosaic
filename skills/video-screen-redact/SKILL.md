---
name: video-screen-redact
description: >-
  Frame-accurate, zero-leak video redaction (mosaic/blur/solid) for screen recordings and handheld videos filming computer or phone screens on macOS.
  Use when the user asks to mosaic, blur, hide, or redact sensitive text, table columns, vulnerability details, IDs, usernames, balances, URLs, or private info in a video (打码、马赛克、隐藏漏洞详情/编号/隐私/敏感信息) while keeping specific columns or regions (such as dates, amounts, or totals) visible — especially when there is camera shake, pan/zoom, hand occlusion, or page scrolling.
---

# Video Screen Redaction (Native macOS Vision + Metal GPU)

Redacts planar screen regions across every frame of a video (up to 4K 60fps) using **local Apple Silicon Vision + Metal GPU** — zero frame-by-frame LLM token burn, immune to hand occlusion, zero drift, and verifiable zero-leak coverage.

## Core Architecture

Never rely on raw frame-by-frame OCR boxes alone (they drop out during motion blur, edge clipping, or hand occlusion) and never rely on pure optical chaining alone (it drifts over hundreds of frames and gets pulled by moving hands).

Instead, fuse two native macOS Vision signals:
1. **OCR-Anchor Planar Homography (Zero Drift, Hand-Immune)**: Text on the screen defines rigid planar landmarks; hands have no text, so RANSAC homography from screen landmarks to each frame is 100% immune to hand occlusion.
2. **Consecutive Optical Homography (`VNHomographicImageRegistrationRequest`)**: Bridges unanchored frames (between OCR strides, motion-blurred fast pans, or zoomed-out shots) **bidirectionally** (forward from left anchor + backward from right anchor) so endpoints match with zero jump.

## Workflow (5 Steps)

Put all intermediate files (contact sheets, compiled binaries, `tracks.json`, `masks.json`, `video_only.mov`, audit frames) in a scratch directory — never pollute the user's video folder with temp files.

### Step 1: Probe Video, Timeline & Audio Intent

1. Inspect metadata:
   `ffprobe -v quiet -print_format json -show_format -show_streams <input_video>`
2. Generate a 4fps contact sheet (avoid `drawtext` in case Homebrew ffmpeg lacks it):
   `ffmpeg -y -i <input_video> -vf "fps=4,scale=270:480,tile=8x8" -frames:v 1 <scratch>/sheet.jpg`
   (Adjust `scale` for landscape videos, e.g. `480:270`.)
3. **If the video has audio, extract and listen to it** (`ffmpeg -y -i <input> -vn -acodec libmp3lame -q:a 5 <scratch>/audio.mp3`, then `read_file`). Spoken narration clarifies exactly what the user is pointing at and wants kept visible vs hidden.
4. Identify:
   - Exact columns/regions to **hide** (including subtle indirect leaks like target product/project names or partially scrolled-off lines at the top/bottom of a table viewport).
   - Exact regions to **keep visible** (dates, totals, badges, etc.).
   - Any **page scroll** or **fast pan/zoom** timestamps so you can request dense OCR there.

### Step 2: Extract Frame Homographies & OCR Tracks

Compile and run [extract_tracks.swift](./scripts/extract_tracks.swift):

```bash
swiftc -O <skill_dir>/scripts/extract_tracks.swift -o <scratch>/extract_tracks
<scratch>/extract_tracks <input_video> <scratch>/tracks.json \
  --ocr-stride 3 \
  --dense <scroll_start_frame>:<scroll_end_frame>
```

Notes:
- Auto-detects upright display orientation from `track.preferredTransform` (handles portrait `-90°`, `+90°`, `180°`, landscape `0°`).
- Runs 4 concurrent Vision OCR workers (`zh-Hans`, `en-US`, `.accurate`) + all consecutive `VNHomographicImageRegistrationRequest` pairs.
- Note Swift `Codable` omits `nil` optionals in JSON (`frame.get("ocr")`, `frame.get("homography")`).

### Step 3: Solve Per-Frame Mask Quads & Run Automated Zero-Leak Audit

Write a short Python solver script in `<scratch>/solve_masks.py` using the battle-tested pure-Python primitives in [references/homography_solver.md](./references/homography_solver.md):

1. **Split into local segment maps** whenever the camera pans between disjoint halves of the screen or the page scrolls (e.g., `StateA-Left`, `StateA-Right`, `StateB-Right`, `StateB-Left`):
   - Avoid stitching two views across a narrow 1D column of shared text (causes projective tilt distortion).
   - Avoid extrapolating mask corners far off-screen (`x < -0.5`) from a distant view — define a local base frame for each major viewport region instead.
2. **Watch out for edge-clipped OCR boxes**:
   - Skip boxes clipped at frame edges (`x <= 0.002` or `x+w >= 0.999`) when building landmark centers, since clipping shifts the box center.
   - For repeated column values (e.g. `已打款`, `2026-09-05`), sort by `y` only when the expected row count is visible (or account for a clipped top/bottom row).
3. **Handle page scrolls**:
   - Measure the exact scroll start/end frames from the dense OCR window (track a scrolling header or row timestamp `y`).
   - During the scroll frames, glide the mask's top/bottom boundary in lockstep with the scrolling viewport (leading by ~1 frame so scrolling sensitive text never peeks out).
4. **Reject single-frame anchor outliers & bridge gaps bidirectionally**:
   - Reject any anchor whose in-frame corners jump `> 0.015` relative to adjacent same-segment anchors.
   - Bridge every gap forward + backward with smoothstep blending, then apply a gentle 3-tap `[0.2, 0.6, 0.2]` smoothing pass.
5. **Mandatory Pre-Render Audit** (before touching video rendering!):
   - Audit EVERY sensitive OCR box across ALL OCR frames: require **0 corners outside the mask quad**.
   - Audit EVERY keep-visible OCR box (dates, totals, status, etc.): require **0 centers inside the mask quad**.
   - Iterate on quad margins / outlier thresholds until both counts hit **0**.
6. Write `<scratch>/masks.json`:
   - Single region per frame: `{"width": W, "height": H, "quads": [[{"x":..,"y":..}, ...], ...]}`
   - Multiple disjoint regions per frame: `{"width": W, "height": H, "multiQuads": [[quad1, quad2], ...]}`

### Step 4: Render Full-Resolution Video (Metal GPU) & Mux Original Audio

Compile and run [render_mosaic.swift](./scripts/render_mosaic.swift) (~80–100 fps at 4K on Apple Silicon):

```bash
swiftc -O <skill_dir>/scripts/render_mosaic.swift -o <scratch>/render_mosaic
<scratch>/render_mosaic <input_video> <scratch>/masks.json <scratch>/video_only.mov \
  --style mosaic --bitrate 42000000
```

Supported `--style` values:
- `mosaic` (default): `CIGaussianBlur` pre-blur + adaptive `CIPixellate` (scales with quad width so characters are cryptographically unrecoverable even at 4K close-up or zoomed-out views).
- `blur`: heavy frosted Gaussian blur.
- `solid`: solid dark redaction bar.

Mux rendered video with original audio stream (bit-for-bit copy, universal Apple/WeChat compatibility via `-tag:v hvc1` and `+faststart`):

```bash
ffmpeg -y -i <scratch>/video_only.mov -i <input_video> \
  -map 0:v:0 -map 1:a:0 -c:v copy -tag:v hvc1 -c:a copy -movflags +faststart \
  <output_masked.mp4>
```

(If the input video has no audio stream, omit `-map 1:a:0 -c:a copy`.)

### Step 5: Mandatory Visual & Post-Render OCR Verification

Never deliver the video without inspecting the actual rendered output:

1. Extract a 4fps contact sheet of `<output_masked.mp4>` AND individual high-res frames at every tricky moment (gap midpoints, hand occlusions, scroll transition, fast pans, zoomed-out shots, start/end) and inspect them with `read_file`.
2. Compile and run [ocr_image.swift](./scripts/ocr_image.swift) on the rendered high-res audit frames and assert:
   - **0 sensitive keyword hits** in post-render OCR (proving the redaction is truly unreadable).
   - Keep-visible items (dates, amounts, etc.) remain cleanly readable.
3. Verify output specs (`codec`, `width x height`, `fps`, `duration`, `audio`) with `ffprobe`.
