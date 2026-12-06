"""Composes two showcase recordings into a side by side clip (and a split screen variant) with live FPS from the frame logs.

Sync: each recording holds the camera straight up for 2 s, then cuts to the path start (the recorded pass, t = 0 in the frame
log). The cut is found from frame differences, so both clips start on the same camera pose whatever each renderer's frame rate.
The clip is path time 0.5 s to 20.5 s (the first half second lets temporal effects settle after the cut).
FPS shown: frames presented in the last 0.5 s of game time, from the frame log (not from the video), updated 4 times a second.
"""
import csv
import os
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

CAPTURE_W, CAPTURE_H = 2940, 1912      # avfoundation capture of the built-in display
GAME_W, GAME_H = 2940, 1846            # the game's fullscreen area (below the notch band)
FPS_OUT = 60
CLIP_START, CLIP_END = 0.5, 20.5       # path seconds
HOLD = 2.0
WINDOW = 0.5                           # FPS window, seconds
UPDATE = 0.25                          # FPS label refresh, seconds
FONT = "/System/Library/Fonts/SFNS.ttf"
LEFT = os.environ.get("SHOWCASE_LEFT", "Metal Shaders 2.0.1-alpha")
RIGHT = os.environ.get("SHOWCASE_RIGHT", "Pure Metal 1.0.0")
PRESET = os.environ.get("SHOWCASE_PRESET", "Ultra")


def chip() -> str:
    try:
        return subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip()
    except OSError:
        return "Apple silicon"


def frame_diffs(video: Path) -> list[float]:
    """Mean absolute difference between consecutive frames, on a small grey copy of the game area."""
    w, h = 96, 60
    cmd = ["ffmpeg", "-v", "error", "-i", str(video), "-vf",
           f"crop={GAME_W}:{GAME_H}:0:{CAPTURE_H - GAME_H},scale={w}:{h},format=gray", "-f", "rawvideo", "-"]
    raw = subprocess.run(cmd, capture_output=True, check=True).stdout
    frames = np.frombuffer(raw, dtype=np.uint8)[: len(raw) // (w * h) * w * h].reshape(-1, w * h).astype(np.int16)
    d = np.abs(np.diff(frames, axis=0)).mean(axis=1)
    return [0.0, *d.tolist()]


def find_start(video: Path) -> float:
    """Seconds into the video of the first frame of the recorded pass (the cut after the 2 s hold)."""
    d = frame_diffs(video)
    cuts = [i for i, v in enumerate(d) if v > 12.0]
    best = None
    for a, b in zip(cuts, cuts[1:]):
        gap = (b - a) / FPS_OUT
        quiet = max(d[a + 2:b - 1], default=0.0) < 6.0
        if 1.6 <= gap <= 2.4 and quiet:
            best = b
    if best is None:
        raise SystemExit(f"No hold-then-cut found in {video.name}: was F9 used and the recording running?")
    return best / FPS_OUT


def load_log(path: Path) -> list[float]:
    with open(path, newline="") as f:
        return [int(r["ns"]) / 1e9 for r in csv.DictReader(f)]


def fps_at(times: list[float], t: float) -> float:
    inside = [x for x in times if t - WINDOW < x <= t]
    if len(inside) < 2:
        return 0.0
    return (len(inside) - 1) / (inside[-1] - inside[0])


def summary(times: list[float]) -> tuple[float, float]:
    seg = [x for x in times if CLIP_START <= x <= CLIP_END]
    gaps = sorted((b - a for a, b in zip(seg, seg[1:])), reverse=True)
    avg = (len(seg) - 1) / (seg[-1] - seg[0])
    worst = gaps[:max(1, len(gaps) // 100)]
    low = len(worst) / sum(worst)
    return avg, low


def font(size: int, weight: str) -> ImageFont.FreeTypeFont:
    f = ImageFont.truetype(FONT, size)
    f.set_variation_by_name(weight)
    return f


def badge(draw: ImageDraw.ImageDraw, x: int, y: int, name: str, live: float, avg: float, low: float, s: float) -> None:
    title, small, big = font(int(30 * s), "Semibold"), font(int(22 * s), "Medium"), font(int(64 * s), "Bold")
    pad = int(22 * s)
    fps_text = f"{live:.0f}"
    lines_w = max(draw.textlength(name, font=title), draw.textlength("888", font=big) + draw.textlength("  FPS", font=small),
                  draw.textlength(f"avg {avg:.0f}   1% low {low:.0f}   {PRESET}", font=small))
    w, h = int(lines_w + 2 * pad), int(170 * s)
    draw.rounded_rectangle((x, y, x + w, y + h), radius=int(18 * s), fill=(12, 14, 18, 168))
    draw.text((x + pad, y + int(16 * s)), name, font=title, fill=(255, 255, 255, 255))
    by = y + int(52 * s)
    draw.text((x + pad, by), fps_text, font=big, fill=(255, 255, 255, 255))
    fx = x + pad + draw.textlength(fps_text, font=big) + int(8 * s)
    draw.text((fx, by + int(36 * s)), "FPS", font=small, fill=(200, 205, 215, 255))
    draw.text((x + pad, y + int(132 * s)), f"avg {avg:.0f}   1% low {low:.0f}   {PRESET}", font=small, fill=(170, 178, 190, 255))


def overlays(tmp: Path, size: tuple[int, int], half: int, lt: list[float], rt: list[float], s: float) -> None:
    la, ll = summary(lt)
    ra, rl = summary(rt)
    foot = font(int(20 * s), "Medium")
    caption = f"Same world, same camera path, same time of day  ·  {GAME_W}x{GAME_H} native, VSync off  ·  {chip()}"
    steps = int(round((CLIP_END - CLIP_START) / UPDATE))
    for i in range(steps):
        t = CLIP_START + i * UPDATE
        img = Image.new("RGBA", size, (0, 0, 0, 0))
        d = ImageDraw.Draw(img)
        m = int(28 * s)
        badge(d, m, m, LEFT, fps_at(lt, t), la, ll, s)
        badge(d, half + m, m, RIGHT, fps_at(rt, t), ra, rl, s)
        cw = d.textlength(caption, font=foot)
        cx, cy = (size[0] - cw) / 2, size[1] - int(48 * s)
        p = int(14 * s)
        d.rounded_rectangle((cx - p, cy - int(8 * s), cx + cw + p, cy + int(30 * s)), radius=int(14 * s), fill=(12, 14, 18, 190))
        d.text((cx, cy), caption, font=foot, fill=(235, 238, 245, 225))
        img.save(tmp / f"ov_{i:04d}.png")


def encode(inputs: list[str], graph: str, tmp: Path, out: Path) -> None:
    cmd = ["ffmpeg", "-v", "error", "-y", *inputs, "-framerate", str(1 / UPDATE), "-i", str(tmp / "ov_%04d.png"),
           "-filter_complex", graph, "-map", "[v]", "-c:v", "libx264", "-preset", "slow", "-crf", "16", "-pix_fmt", "yuv420p",
           "-r", str(FPS_OUT), "-movflags", "+faststart", str(out)]
    subprocess.run(cmd, check=True)


def compose(left_video: Path, left_log: Path, right_video: Path, right_log: Path, out: Path) -> None:
    ls, rs = find_start(left_video), find_start(right_video)
    lt, rt = load_log(left_log), load_log(right_log)
    dur = CLIP_END - CLIP_START
    game = f"crop={GAME_W}:{GAME_H}:0:{CAPTURE_H - GAME_H}"
    # 16:9 crop of each game frame (center), scaled to 1920x1080, side by side at 3840x1080
    wide_h = GAME_W * 9 // 16 // 2 * 2
    wide = f"{game},crop={GAME_W}:{wide_h}:0:{(GAME_H - wide_h) // 2},scale=1920:1080:flags=lanczos,setsar=1"
    inputs = ["-ss", f"{ls + CLIP_START:.4f}", "-t", f"{dur:.4f}", "-i", str(left_video),
              "-ss", f"{rs + CLIP_START:.4f}", "-t", f"{dur:.4f}", "-i", str(right_video)]
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        overlays(tmp, (3840, 1080), 1920, lt, rt, 1.0)
        encode(inputs, f"[0]{wide}[a];[1]{wide}[b];[a][b]hstack=2[s];[2]fps={FPS_OUT}[o];[s][o]overlay=0:0:format=auto[v]", tmp, out)
        # split screen: left half of the left renderer, right half of the right renderer, one 1920x1080 frame
        for f in tmp.glob("ov_*.png"):
            f.unlink()
        overlays(tmp, (1920, 1080), 960, lt, rt, 0.62)
        split = out.with_name(out.stem + "-split" + out.suffix)
        half = f"{game},crop={GAME_W}:{wide_h}:0:{(GAME_H - wide_h) // 2},scale=1920:1080:flags=lanczos,setsar=1"
        encode(inputs, f"[0]{half},crop=960:1080:0:0[a];[1]{half},crop=960:1080:960:0[b];[a][b]hstack=2[h];"
                       f"[h]drawbox=x=958:y=0:w=4:h=1080:color=white@0.85:t=fill[s];[2]fps={FPS_OUT}[o];[s][o]overlay=0:0:format=auto[v]",
               tmp, split)
    print(f"{out}\n{split}")
