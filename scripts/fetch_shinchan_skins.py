#!/usr/bin/env python3
"""
Fetch and normalize public transparent PNG sprite sequences for Crayon Shin-chan
(蜡笔小新) and Shiro (小白) into dist_mac/skins/ for CatCursor-Native macOS.

Asset sources (public GitHub repositories):
  - Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet (MIT)
  - alhcrways/lbxn (MIT)
  - MzKyle/MascotMate (Apache-2.0, resource_hd/xiaobai)

Note: Crayon Shin-chan characters are trademarks/copyrights of Yoshito Usui /
Futabasha / Shin-Ei Animation. Downloaded assets go into gitignored dist_mac/skins/
for personal local use only and are never committed to the MIT source repository.
"""

import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.parse
import urllib.request


ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_BASE = os.path.join(ROOT, "dist_mac", "skins")


def natural_key(path: str):
    parts = re.split(r"(\d+)", os.path.basename(path))
    return [int(p) if p.isdigit() else p.lower() for p in parts]


def gh_tree(repo: str):
    raw = subprocess.check_output(
        ["gh", "api", f"repos/{repo}/git/trees/HEAD?recursive=1"]
    ).decode("utf-8")
    return json.loads(raw)["tree"]


def download_one(args):
    repo, remote_path, dst_path = args
    url = f"https://raw.githubusercontent.com/{repo}/main/{urllib.parse.quote(remote_path)}"
    req = urllib.request.Request(url, headers={"User-Agent": "CatCursor-SkinFetcher/1.0"})
    with urllib.request.urlopen(req, timeout=25) as resp:
        data = resp.read()
    os.makedirs(os.path.dirname(dst_path), exist_ok=True)
    with open(dst_path, "wb") as f:
        f.write(data)
    return dst_path, len(data)


def fetch_clip(tree, repo: str, prefix: str, dst_dir: str, max_frames: int = 0):
    files = [
        t["path"]
        for t in tree
        if t.get("type") == "blob"
        and t["path"].startswith(prefix)
        and t["path"].lower().endswith(".png")
    ]
    files.sort(key=natural_key)
    if max_frames > 0 and len(files) > max_frames:
        # Uniform stride sampling to keep smooth motion while keeping bundle compact
        idxs = [int(round(i * (len(files) - 1) / (max_frames - 1))) for i in range(max_frames)]
        seen = []
        for idx in idxs:
            if idx not in seen:
                seen.append(idx)
        files = [files[i] for i in seen]

    if os.path.exists(dst_dir):
        shutil.rmtree(dst_dir)
    os.makedirs(dst_dir, exist_ok=True)

    tasks = []
    for i, rpath in enumerate(files):
        dst = os.path.join(dst_dir, f"{i:03d}.png")
        tasks.append((repo, rpath, dst))

    total_bytes = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
        for dst, sz in ex.map(download_one, tasks):
            total_bytes += sz
    print(f"  [{os.path.relpath(dst_dir, OUT_BASE)}] {len(tasks)} frames ({total_bytes / 1024:.0f} KB)")
    return len(tasks)


def downscale_oversized_pngs(skin_dir: str, max_dim: int = 360):
    """Resize >max_dim PNGs cleanly with macOS built-in sips so 2x Retina stays razor-sharp & fast."""
    count = 0
    for dirpath, _, filenames in os.walk(skin_dir):
        for fn in filenames:
            if not fn.lower().endswith(".png"):
                continue
            p = os.path.join(dirpath, fn)
            info = subprocess.check_output(["sips", "-g", "pixelWidth", "-g", "pixelHeight", p]).decode()
            mw = re.search(r"pixelWidth:\s*(\d+)", info)
            mh = re.search(r"pixelHeight:\s*(\d+)", info)
            if mw and mh:
                w, h = int(mw.group(1)), int(mh.group(1))
                if max(w, h) > max_dim:
                    subprocess.check_call(
                        ["sips", "-Z", str(max_dim), p],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
                    count += 1
    if count:
        print(f"  Resized {count} high-res PNGs to <= {max_dim}px via sips")


def main():
    print("==> Reading public GitHub asset trees...")
    xm_tree = gh_tree("Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet")
    lbxn_tree = gh_tree("alhcrways/lbxn")
    mm_tree = gh_tree("MzKyle/MascotMate")

    # 1) Crayon Shin-chan (蜡笔小新)
    shin_dir = os.path.join(OUT_BASE, "shinchan")
    print("==> Building skin: shinchan (蜡笔小新)...")
    fetch_clip(xm_tree,   "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/02 招手/",                 os.path.join(shin_dir, "idle"))
    fetch_clip(xm_tree,   "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/12 抱着小白/",              os.path.join(shin_dir, "idle_alt"))
    fetch_clip(lbxn_tree, "alhcrways/lbxn",                           "src/renderer/public/character/default/walk-right/", os.path.join(shin_dir, "walk"))
    fetch_clip(xm_tree,   "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/★ 脚踏车/",                os.path.join(shin_dir, "run"))
    fetch_clip(xm_tree,   "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/★ 跑步/",                  os.path.join(shin_dir, "run_alt"))
    fetch_clip(xm_tree,   "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/13 动感光波 biu~ biu~/",    os.path.join(shin_dir, "click"))
    fetch_clip(xm_tree,   "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/04 欢呼雀跃/",              os.path.join(shin_dir, "click_alt"))
    fetch_clip(xm_tree,   "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/06 屁屁舞1/",               os.path.join(shin_dir, "fun"))
    fetch_clip(xm_tree,   "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/10 诶嘿嘿~害羞/",           os.path.join(shin_dir, "sit"))
    fetch_clip(xm_tree,   "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/18 两个神的睡觉/",          os.path.join(shin_dir, "sleep"))
    fetch_clip(xm_tree,   "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/★ 火箭飞天/",               os.path.join(shin_dir, "drag"))
    downscale_oversized_pngs(shin_dir, max_dim=360)

    shin_manifest = {
        "id": "shinchan",
        "nameZh": "蜡笔小新",
        "nameEn": "Crayon Shin-chan",
        "scaleMul": 1.02,
        "anchorY": 0.90,
        "shadow": True,
        "clips": {
            "idle":      {"dir": "idle",      "fps": 10.0, "faceRight": True,  "flip": False},
            "idle_alt":  {"dir": "idle_alt",  "fps":  6.0, "faceRight": True,  "flip": False},
            "walk":      {"dir": "walk",      "fps": 10.0, "faceRight": True,  "flip": True},
            "run":       {"dir": "run",       "fps": 14.0, "faceRight": True,  "flip": True},
            "run_alt":   {"dir": "run_alt",   "fps": 16.0, "faceRight": False, "flip": True},
            "click":     {"dir": "click",     "fps": 10.0, "faceRight": True,  "flip": False},
            "click_alt": {"dir": "click_alt", "fps": 11.0, "faceRight": True,  "flip": False},
            "fun":       {"dir": "fun",       "fps": 12.0, "faceRight": True,  "flip": False},
            "sit":       {"dir": "sit",       "fps": 10.0, "faceRight": True,  "flip": False},
            "sleep":     {"dir": "sleep",     "fps":  9.0, "faceRight": True,  "flip": False},
            "drag":      {"dir": "drag",      "fps": 14.0, "faceRight": True,  "flip": False},
        },
    }
    with open(os.path.join(shin_dir, "skin.json"), "w", encoding="utf-8") as f:
        json.dump(shin_manifest, f, ensure_ascii=False, indent=2)

    # 2) Shiro (小白)
    shiro_dir = os.path.join(OUT_BASE, "shiro")
    print("==> Building skin: shiro (小白)...")
    fetch_clip(mm_tree, "MzKyle/MascotMate",                        "resource_hd/xiaobai/",             os.path.join(shiro_dir, "idle"), max_frames=20)
    fetch_clip(xm_tree, "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/12 抱着小白/",    os.path.join(shiro_dir, "walk"))
    fetch_clip(xm_tree, "Xiao-MengFu/Crayon_Shin-chan_Desktop_Pet", "项目文件/桌宠素材/24 小白要热死了哦~/", os.path.join(shiro_dir, "sleep"))
    downscale_oversized_pngs(shiro_dir, max_dim=340)

    shiro_manifest = {
        "id": "shiro",
        "nameZh": "小白（蜡笔小新）",
        "nameEn": "Shiro (Shin-chan)",
        "scaleMul": 0.94,
        "anchorY": 0.90,
        "shadow": True,
        "clips": {
            "idle":  {"dir": "idle",  "fps":  9.0, "faceRight": True, "flip": False},
            "walk":  {"dir": "walk",  "fps":  8.0, "faceRight": True, "flip": True,  "hop": True},
            "run":   {"dir": "walk",  "fps": 12.0, "faceRight": True, "flip": True,  "hop": True},
            "click": {"dir": "walk",  "fps": 10.0, "faceRight": True, "flip": False, "hop": True},
            "fun":   {"dir": "sleep", "fps": 10.0, "faceRight": True, "flip": False},
            "sit":   {"dir": "idle",  "fps":  8.0, "faceRight": True, "flip": False},
            "sleep": {"dir": "sleep", "fps": 10.0, "faceRight": True, "flip": False},
            "drag":  {"dir": "walk",  "fps": 12.0, "faceRight": True, "flip": True,  "hop": True},
        },
    }
    with open(os.path.join(shiro_dir, "skin.json"), "w", encoding="utf-8") as f:
        json.dump(shiro_manifest, f, ensure_ascii=False, indent=2)

    print("==> Done! Skins installed into:", OUT_BASE)


if __name__ == "__main__":
    main()
