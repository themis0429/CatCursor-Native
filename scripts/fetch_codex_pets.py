#!/usr/bin/env python3
"""
Download animated Codex Pet v1/v2 character packs from GitHub directly into
CatCursor-Native's live hot-load directory:
    ~/Library/Application Support/CatCursor/skins/

Default curated set (Anya Forger & Capybara Lulu):
  - anya-big-eyes       (RalphFH/anya-codex-pet, v2 + 16-dir cursor look)
  - anya-smirk          (RalphFH/anya-codex-pet smirk variant, v2 + 16-dir look)
  - anya-pixel          (legeling/awesome-codex-pet: anya--chenxin-dlut, v1)
  - capybara-lulu-3d    (czy666chen/lulu, MIT, v2 + 16-dir cursor look)
  - capybara-lulu-green (legeling/awesome-codex-pet: capybara-lulu--jiushu, v1)

You can also hot-install ANY of the 400+ community pets from
legeling/awesome-codex-pet by slug, e.g.:
    python3 scripts/fetch_codex_pets.py --slug gojo--lilokhalikfa bond-forger--legeling
"""

import argparse
import json
import os
import sys
import urllib.request

DEFAULT_SKINS_DIR = os.path.expanduser(
    "~/Library/Application Support/CatCursor/skins"
)

CURATED_PACKS = [
    {
        "id": "anya-big-eyes",
        "nameZh": "阿尼亚 · 大眼萌",
        "nameEn": "Anya (Big Eyes)",
        "version": 2,
        "sheet_name": "spritesheet.png",
        "pet_json_url": "https://raw.githubusercontent.com/RalphFH/anya-codex-pet/main/pet.json",
        "sheet_url": "https://raw.githubusercontent.com/RalphFH/anya-codex-pet/main/spritesheet.png",
        "scaleMul": 1.08,
    },
    {
        "id": "anya-smirk",
        "nameZh": "阿尼亚 · 邪魅一笑",
        "nameEn": "Anya (Smirk)",
        "version": 2,
        "sheet_name": "spritesheet.png",
        "pet_json_url": "https://raw.githubusercontent.com/RalphFH/anya-codex-pet/main/variants/smirk/pet.json",
        "sheet_url": "https://raw.githubusercontent.com/RalphFH/anya-codex-pet/main/variants/smirk/spritesheet.png",
        "scaleMul": 1.08,
    },
    {
        "id": "anya-pixel",
        "nameZh": "阿尼亚 · 像素萌版",
        "nameEn": "Anya (Pixel)",
        "version": 1,
        "sheet_name": "spritesheet.webp",
        "pet_json_url": "https://raw.githubusercontent.com/legeling/awesome-codex-pet/main/pets/anya--chenxin-dlut/pet.json",
        "sheet_url": "https://raw.githubusercontent.com/legeling/awesome-codex-pet/main/pets/anya--chenxin-dlut/spritesheet.webp",
        "scaleMul": 1.02,
    },
    {
        "id": "capybara-lulu-3d",
        "nameZh": "水豚噜噜 · 小橘子帽",
        "nameEn": "Capybara Lulu (3D)",
        "version": 2,
        "sheet_name": "spritesheet.webp",
        "pet_json_url": "https://raw.githubusercontent.com/czy666chen/lulu/main/pet.json",
        "sheet_url": "https://raw.githubusercontent.com/czy666chen/lulu/main/spritesheet.webp",
        "scaleMul": 1.05,
    },
    {
        "id": "capybara-lulu-green",
        "nameZh": "水豚噜噜 · 绿帽版",
        "nameEn": "Capybara Lulu (Green Hat)",
        "version": 1,
        "sheet_name": "spritesheet.webp",
        "pet_json_url": "https://raw.githubusercontent.com/legeling/awesome-codex-pet/main/pets/capybara-lulu--jiushu/pet.json",
        "sheet_url": "https://raw.githubusercontent.com/legeling/awesome-codex-pet/main/pets/capybara-lulu--jiushu/spritesheet.webp",
        "scaleMul": 1.05,
    },
]


def fetch_bytes(url: str) -> bytes:
    req = urllib.request.Request(
        url,
        headers={"User-Agent": "CatCursor-Native-CodexPetFetcher/1.0"},
    )
    with urllib.request.urlopen(req, timeout=45) as resp:
        return resp.read()


def install_pack(out_root: str, pack: dict) -> None:
    dst_dir = os.path.join(out_root, pack["id"])
    os.makedirs(dst_dir, exist_ok=True)

    print(f"==> Downloading {pack['id']} ({pack['nameZh']})...")
    raw_json = fetch_bytes(pack["pet_json_url"])
    meta = json.loads(raw_json.decode("utf-8"))
    meta["id"] = pack["id"]
    meta["nameZh"] = pack["nameZh"]
    meta["nameEn"] = pack["nameEn"]
    if not meta.get("displayName"):
        meta["displayName"] = pack["nameZh"]
    meta["spriteVersionNumber"] = pack.get("version", meta.get("spriteVersionNumber", 1))
    meta["spritesheetPath"] = pack["sheet_name"]
    if "scaleMul" in pack:
        meta["scaleMul"] = pack["scaleMul"]

    sheet_bytes = fetch_bytes(pack["sheet_url"])
    sheet_path = os.path.join(dst_dir, pack["sheet_name"])
    # Write sheet first, then atomically replace pet.json so VNODE watcher sees complete files
    tmp_sheet = sheet_path + ".tmp"
    with open(tmp_sheet, "wb") as f:
        f.write(sheet_bytes)
    os.replace(tmp_sheet, sheet_path)

    pet_json_path = os.path.join(dst_dir, "pet.json")
    tmp_json = pet_json_path + ".tmp"
    with open(tmp_json, "w", encoding="utf-8") as f:
        json.dump(meta, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp_json, pet_json_path)

    print(
        f"    Installed -> {dst_dir} ({len(sheet_bytes)/1024:.1f} KB, v{meta['spriteVersionNumber']})"
    )


def install_awesome_slug(out_root: str, slug: str) -> None:
    base = f"https://raw.githubusercontent.com/legeling/awesome-codex-pet/main/pets/{slug}"
    raw_json = fetch_bytes(f"{base}/pet.json")
    meta = json.loads(raw_json.decode("utf-8"))
    sheet_name = meta.get("spritesheetPath", "spritesheet.webp")
    name = meta.get("displayName") or slug
    pack = {
        "id": slug,
        "nameZh": name,
        "nameEn": name,
        "version": meta.get("spriteVersionNumber", 1),
        "sheet_name": sheet_name,
        "pet_json_url": f"{base}/pet.json",
        "sheet_url": f"{base}/{sheet_name}",
        "scaleMul": 1.05,
    }
    install_pack(out_root, pack)


def main() -> int:
    ap = argparse.ArgumentParser(description="Fetch Codex Pet packs for CatCursor-Native")
    ap.add_argument(
        "--out",
        default=DEFAULT_SKINS_DIR,
        help="Target skins directory (default: ~/Library/Application Support/CatCursor/skins)",
    )
    ap.add_argument(
        "--slug",
        nargs="+",
        help="Download specific awesome-codex-pet slug(s) instead of default Anya+Capybara set",
    )
    args = ap.parse_args()

    os.makedirs(args.out, exist_ok=True)
    if args.slug:
        for s in args.slug:
            install_awesome_slug(args.out, s)
    else:
        for p in CURATED_PACKS:
            install_pack(args.out, p)

    print(f"\nDone! Hot-loaded into: {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
