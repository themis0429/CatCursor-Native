#!/usr/bin/env python3
"""
Fetches CC0 (Public Domain) animated 3D .glb starter characters into dist_mac/models/
for CatCursor-Native's pure Metal 3.2 GLB/VRM skeletal animation engine.

Sources (all CC0 Public Domain):
  - Quaternius (via trebeljahr/quaternius-showcase): ShibaInu.glb, Fox.glb, Husky.glb, Trex.glb
  - Three.js examples (CC0 by Tomas Laulhe): RobotExpressive.glb
"""
import json
import os
import struct
import sys
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(ROOT, "dist_mac", "models")

MODELS = [
    {
        "id": "shiba",
        "filename": "shiba.glb",
        "url": "https://raw.githubusercontent.com/trebeljahr/quaternius-showcase/main/public/glb/animals_pack/ShibaInu.glb",
        "nameZh": "3D 柴犬",
        "nameEn": "3D Shiba Inu",
        "scaleMul": 1.05,
        "yawOffsetDeg": 0.0,
        "outline": True,
    },
    {
        "id": "fox",
        "filename": "fox.glb",
        "url": "https://raw.githubusercontent.com/trebeljahr/quaternius-showcase/main/public/glb/animals_pack/Fox.glb",
        "nameZh": "3D 小狐狸",
        "nameEn": "3D Fox",
        "scaleMul": 1.05,
        "yawOffsetDeg": 0.0,
        "outline": True,
    },
    {
        "id": "robot",
        "filename": "robot.glb",
        "url": "https://raw.githubusercontent.com/mrdoob/three.js/dev/examples/models/gltf/RobotExpressive/RobotExpressive.glb",
        "nameZh": "3D 表情机器人",
        "nameEn": "3D Expressive Robot",
        "scaleMul": 1.0,
        "yawOffsetDeg": 0.0,
        "outline": True,
    },
    {
        "id": "trex",
        "filename": "trex.glb",
        "url": "https://raw.githubusercontent.com/trebeljahr/quaternius-showcase/main/public/glb/dinosaurs_pack/Trex.glb",
        "nameZh": "3D 小霸王龙",
        "nameEn": "3D T-Rex",
        "scaleMul": 1.12,
        "yawOffsetDeg": 0.0,
        "outline": True,
    },
]


def inspect_glb(path):
    with open(path, "rb") as f:
        hdr = f.read(20)
        magic, ver, total_len, clen, ctype = struct.unpack("<4sIIII", hdr)
        if magic != b"glTF":
            raise ValueError(f"Not a valid GLB file: {path}")
        j = json.loads(f.read(clen).decode("utf-8"))
    anims = [a.get("name", f"anim_{i}") for i, a in enumerate(j.get("animations", []))]
    skins = len(j.get("skins", []))
    texs = len(j.get("textures", []))
    meshes = len(j.get("meshes", []))
    return total_len, meshes, skins, texs, anims


def download(url, dest):
    req = urllib.request.Request(url, headers={"User-Agent": "CatCursor-Fetcher/1.0"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = resp.read()
    with open(dest, "wb") as f:
        f.write(data)


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    for m in MODELS:
        mdir = os.path.join(OUT_DIR, m["id"])
        os.makedirs(mdir, exist_ok=True)
        glb_path = os.path.join(mdir, m["filename"])
        if not os.path.exists(glb_path) or os.path.getsize(glb_path) < 1024:
            print(f"Downloading {m['id']} -> {glb_path} ...")
            download(m["url"], glb_path)
        size, meshes, skins, texs, anims = inspect_glb(glb_path)
        meta = {
            "id": m["id"],
            "file": m["filename"],
            "nameZh": m["nameZh"],
            "nameEn": m["nameEn"],
            "scaleMul": m["scaleMul"],
            "yawOffsetDeg": m["yawOffsetDeg"],
            "outline": m["outline"],
        }
        with open(os.path.join(mdir, "model.json"), "w", encoding="utf-8") as f:
            json.dump(meta, f, ensure_ascii=False, indent=2)
        print(f"  [OK] {m['id']}: {size/1024:.1f} KB | meshes={meshes} skins={skins} texs={texs} | anims({len(anims)}): {anims[:8]}")


if __name__ == "__main__":
    main()
