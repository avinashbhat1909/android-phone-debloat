#!/usr/bin/env python3
"""
Read-only bulk media backup from a connected iPhone (/DCIM) over USB using pymobiledevice3.

Copies all videos and photos across DCIM/100APPLE, 101APPLE, ... into separate
Videos\\ and Photos\\ folders at the destination. Never deletes anything from the iPhone.
Existing files with matching byte sizes are skipped so interrupted runs can resume safely.
"""

from __future__ import annotations

import argparse
import asyncio
import os
import posixpath
import re
import shutil
import sqlite3
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.services.afc import AfcService

VIDEO_EXTS = {".mov", ".mp4", ".m4v", ".3gp", ".avi", ".mkv"}
PHOTO_EXTS = {".heic", ".heif", ".jpg", ".jpeg", ".png", ".dng", ".raw", ".gif", ".webp", ".tif", ".tiff"}


@dataclass
class MediaItem:
    remote_path: str
    folder_name: str
    file_name: str
    category: str  # "Videos" or "Photos"
    size: int


def format_bytes(num_bytes: int) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if num_bytes < 1024 or unit == "TB":
            return f"{num_bytes:.2f} {unit}" if unit != "B" else f"{num_bytes} B"
        num_bytes /= 1024
    return f"{num_bytes:.2f} TB"


def classify_file(file_name: str) -> str | None:
    ext = Path(file_name).suffix.lower()
    if ext in VIDEO_EXTS:
        return "Videos"
    if ext in PHOTO_EXTS:
        return "Photos"
    return None


def resolve_dest_path(base_dir: Path, item: MediaItem) -> tuple[Path, bool]:
    """Return (destination_path, already_backed_up)."""
    cat_dir = base_dir / item.category
    candidate = cat_dir / item.file_name
    if candidate.exists():
        if candidate.stat().st_size == item.size:
            return candidate, True
        stem = Path(item.file_name).stem
        suffix = Path(item.file_name).suffix
        alt = cat_dir / f"{stem}_{item.folder_name}{suffix}"
        if alt.exists() and alt.stat().st_size == item.size:
            return alt, True
        return alt, False
    return candidate, False


def sanitize_album_name(name: str) -> str:
    cleaned = re.sub(r'[<>:"/\\|?*]', "_", name).strip().rstrip(".")
    return cleaned or "Untitled"


def find_album_join_table(conn: sqlite3.Connection) -> tuple[str, str, str] | None:
    """Discover the Z_<N>ASSETS join table and its album/asset FK columns."""
    tables = [
        r[0]
        for r in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name GLOB 'Z_[0-9]*ASSETS'"
        )
    ]
    for table in tables:
        cols = [r[1] for r in conn.execute(f"PRAGMA table_info({table})")]
        album_col = next((c for c in cols if re.fullmatch(r"Z_\d+ALBUMS", c)), None)
        asset_col = next((c for c in cols if re.fullmatch(r"Z_\d+ASSETS", c)), None)
        if album_col and asset_col:
            return table, album_col, asset_col
    return None


async def sync_albums(
    afc: AfcService,
    dest_root: Path,
    backed_up_map: dict[str, Path],
    copy_mode: bool = False,
) -> None:
    """Pull /PhotoData/Photos.sqlite to a temp dir and populate Albums/<AlbumName>/."""
    if not await afc.exists("/PhotoData/Photos.sqlite"):
        print("[WARN] /PhotoData/Photos.sqlite not found; skipping albums.", flush=True)
        return

    with tempfile.TemporaryDirectory(prefix="iphone_photos_db_") as tmpdir:
        tmp_path = Path(tmpdir)
        for name in ("Photos.sqlite", "Photos.sqlite-wal", "Photos.sqlite-shm"):
            remote = f"/PhotoData/{name}"
            if await afc.exists(remote):
                await afc.pull(remote, str(tmp_path / name), progress_bar=False)

        conn = sqlite3.connect(str(tmp_path / "Photos.sqlite"))
        try:
            join_info = find_album_join_table(conn)
            if not join_info:
                print("[WARN] Could not locate album-asset join table in Photos.sqlite.", flush=True)
                return
            join_table, album_col, asset_col = join_info
            rows = conn.execute(
                f"""
                SELECT g.ZTITLE, a.ZDIRECTORY, a.ZFILENAME
                FROM {join_table} j
                JOIN ZGENERICALBUM g ON g.Z_PK = j.{album_col}
                JOIN ZASSET a ON a.Z_PK = j.{asset_col}
                WHERE g.ZKIND = 2
                  AND COALESCE(g.ZTRASHEDSTATE, 0) = 0
                  AND g.ZTITLE IS NOT NULL
                  AND TRIM(g.ZTITLE) != ''
                ORDER BY g.ZTITLE, a.ZFILENAME
                """
            ).fetchall()
        finally:
            conn.close()

    albums_dir = dest_root / "Albums"
    album_counts: dict[str, int] = {}
    linked_new = 0
    missing_src = 0

    for title, zdir, zfile in rows:
        if not zdir or not zfile:
            continue
        remote_key = "/" + posixpath.join(zdir.strip("/"), zfile)
        src_local = backed_up_map.get(remote_key)
        if src_local is None or not src_local.exists():
            missing_src += 1
            continue

        album_name = sanitize_album_name(title)
        target_dir = albums_dir / album_name
        target_dir.mkdir(parents=True, exist_ok=True)
        target_file = target_dir / src_local.name

        album_counts[album_name] = album_counts.get(album_name, 0) + 1
        if target_file.exists() and target_file.stat().st_size == src_local.stat().st_size:
            continue

        if target_file.exists():
            target_file.unlink()
        if copy_mode:
            shutil.copy2(src_local, target_file)
        else:
            try:
                os.link(src_local, target_file)
            except OSError:
                shutil.copy2(src_local, target_file)
        linked_new += 1

    print("\nAlbums synced:", flush=True)
    for album_name in sorted(album_counts):
        print(f"  Albums/{album_name}: {album_counts[album_name]} files", flush=True)
    print(f"New album entries created: {linked_new} (missing/unmatched: {missing_src})", flush=True)


async def scan_dcim(afc: AfcService, media_type: str) -> tuple[list[MediaItem], int]:
    items: list[MediaItem] = []
    skipped_other = 0

    dcim_entries = sorted(await afc.listdir("/DCIM"))
    for folder in dcim_entries:
        if folder in (".", "..") or folder.startswith("."):
            continue
        folder_path = posixpath.join("/DCIM", folder)
        try:
            if not await afc.isdir(folder_path):
                continue
            files = sorted(await afc.listdir(folder_path))
        except Exception as exc:
            print(f"[WARN] Could not list {folder_path}: {exc}", flush=True)
            continue

        for fname in files:
            if fname in (".", "..") or fname.startswith("."):
                continue
            category = classify_file(fname)
            if category is None:
                skipped_other += 1
                continue
            if media_type == "videos" and category != "Videos":
                continue
            if media_type == "photos" and category != "Photos":
                continue

            remote_path = posixpath.join(folder_path, fname)
            try:
                st = await afc.stat(remote_path)
            except Exception as exc:
                print(f"[WARN] Could not stat {remote_path}: {exc}", flush=True)
                continue
            if st.get("st_ifmt") != "S_IFREG":
                continue

            items.append(
                MediaItem(
                    remote_path=remote_path,
                    folder_name=folder,
                    file_name=fname,
                    category=category,
                    size=int(st.get("st_size", 0)),
                )
            )

    return items, skipped_other


async def run_backup(args: argparse.Namespace) -> int:
    dest_root = Path(args.dest)
    lockdown = await create_using_usbmux(serial=args.udid)
    device_name = lockdown.all_values.get("DeviceName", "iPhone")
    product_type = lockdown.all_values.get("ProductType", "")
    ios_version = lockdown.all_values.get("ProductVersion", "")
    print(f"Connected: {device_name} ({product_type}, iOS {ios_version})", flush=True)

    afc = AfcService(lockdown)
    print("Scanning /DCIM ...", flush=True)
    items, skipped_other = await scan_dcim(afc, args.type)

    videos = [i for i in items if i.category == "Videos"]
    photos = [i for i in items if i.category == "Photos"]
    print(
        f"Found {len(videos)} videos ({format_bytes(sum(i.size for i in videos))}) "
        f"and {len(photos)} photos ({format_bytes(sum(i.size for i in photos))}). "
        f"({skipped_other} non-media/sidecar files ignored)",
        flush=True,
    )

    to_copy: list[tuple[MediaItem, Path]] = []
    backed_up_map: dict[str, Path] = {}
    already_done = 0
    for item in items:
        dst, exists_ok = resolve_dest_path(dest_root, item)
        backed_up_map[item.remote_path] = dst
        if exists_ok:
            already_done += 1
        else:
            to_copy.append((item, dst))

    total_copy_bytes = sum(item.size for item, _ in to_copy)
    print(
        f"Already backed up: {already_done} | To copy: {len(to_copy)} ({format_bytes(total_copy_bytes)})",
        flush=True,
    )

    if args.dry_run:
        return 0

    (dest_root / "Videos").mkdir(parents=True, exist_ok=True)
    (dest_root / "Photos").mkdir(parents=True, exist_ok=True)

    copied_count = 0
    copied_bytes = 0
    failed: list[tuple[str, str]] = []
    start_time = time.monotonic()

    if to_copy:
        for idx, (item, dst) in enumerate(to_copy, start=1):
            part_path = dst.with_name(dst.name + ".part")
            if part_path.exists():
                part_path.unlink()

            try:
                await afc.pull(item.remote_path, str(part_path), progress_bar=False)
                os.replace(part_path, dst)
                copied_count += 1
                copied_bytes += item.size

                if idx % 25 == 0 or idx == len(to_copy) or item.size >= 50 * 1024 * 1024:
                    elapsed = max(time.monotonic() - start_time, 0.001)
                    speed = copied_bytes / elapsed
                    pct = (copied_bytes / total_copy_bytes * 100) if total_copy_bytes else 100.0
                    print(
                        f"[{idx}/{len(to_copy)}] {pct:5.1f}% | "
                        f"{format_bytes(copied_bytes)} / {format_bytes(total_copy_bytes)} "
                        f"({format_bytes(int(speed))}/s) | {item.category}/{dst.name}",
                        flush=True,
                    )
            except Exception as exc:
                if part_path.exists():
                    try:
                        part_path.unlink()
                    except OSError:
                        pass
                failed.append((item.remote_path, str(exc)))
                print(f"[ERROR] {item.remote_path}: {exc}", flush=True)

        elapsed = max(time.monotonic() - start_time, 0.001)
        print(
            f"\nDone in {elapsed:.1f}s. Copied {copied_count}/{len(to_copy)} files "
            f"({format_bytes(copied_bytes)}). Failed: {len(failed)}. "
            f"Nothing was deleted from the iPhone.",
            flush=True,
        )

    if not args.no_albums:
        await sync_albums(afc, dest_root, backed_up_map, copy_mode=args.copy_albums)

    if failed:
        for path, err in failed[:20]:
            print(f"  FAILED: {path} -> {err}", flush=True)
        return 1
    return 0


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Read-only bulk iPhone /DCIM backup via pymobiledevice3.")
    parser.add_argument("--dest", default=r"E:\Iphone_backup", help="Destination backup directory (default: E:\\Iphone_backup)")
    parser.add_argument("--type", choices=("all", "videos", "photos"), default="all", help="Media types to copy (default: all)")
    parser.add_argument("--udid", default=None, help="Optional iPhone UDID if multiple devices are connected")
    parser.add_argument("--no-albums", action="store_true", help="Skip syncing Photos.sqlite albums into Albums\\")
    parser.add_argument("--copy-albums", action="store_true", help="Copy files into Albums\\ instead of hardlinking (uses extra space)")
    parser.add_argument("--dry-run", action="store_true", help="Scan and report without copying files")
    return parser.parse_args()


if __name__ == "__main__":
    raise SystemExit(asyncio.run(run_backup(parse_args())))
