#!/usr/bin/env python3
"""
Back up ALL WhatsApp data (sent + received photos, videos, voice notes, documents, and chats)
from a connected iPhone using pymobiledevice3 backup2 (--only-regex "(?i)whatsapp"),
patch Manifest.db, unpack into a browsable tree, and organize media into Videos/, Photos/, Audio/, Documents/.

Note: iOS MobileBackup2 still runs the backup daemon on the iPhone, while --only-regex "(?i)whatsapp"
discards non-WhatsApp payloads on the PC side so only WhatsApp data (~12 GB) is written to disk.
Nothing is deleted from the iPhone.
"""

from __future__ import annotations

import argparse
import os
import posixpath
import shutil
import sqlite3
import subprocess
import sys
import tarfile
from pathlib import Path

VIDEO_EXTS = {".mov", ".mp4", ".m4v", ".3gp", ".avi", ".mkv"}
PHOTO_EXTS = {".heic", ".heif", ".jpg", ".jpeg", ".png", ".dng", ".raw", ".gif", ".webp", ".tif", ".tiff"}
AUDIO_EXTS = {".opus", ".ogg", ".m4a", ".aac", ".mp3", ".wav", ".amr"}
DOC_EXTS = {".pdf", ".doc", ".docx", ".xls", ".xlsx", ".ppt", ".pptx", ".txt", ".csv", ".zip", ".rar", ".7z"}


def classify_ext(ext: str) -> str | None:
    ext = ext.lower()
    if ext in VIDEO_EXTS:
        return "Videos"
    if ext in PHOTO_EXTS:
        return "Photos"
    if ext in AUDIO_EXTS:
        return "Audio"
    if ext in DOC_EXTS:
        return "Documents"
    return None


def run_cmd(cmd: list[str]) -> None:
    print(">", " ".join(cmd), flush=True)
    proc = subprocess.run(cmd)
    if proc.returncode != 0:
        raise SystemExit(proc.returncode)


def organize_from_manifest(raw_dir: Path, media_dir: Path, copy_mode: bool = False) -> bool:
    """
    Organize WhatsApp media directly from Manifest.db for unencrypted backups.
    Returns True if at least one Manifest.db was processed.
    """
    manifest_dbs = list(raw_dir.glob("*/Manifest.db"))
    if not manifest_dbs:
        return False

    counts: dict[str, int] = {"Videos": 0, "Photos": 0, "Audio": 0, "Documents": 0}
    total_bytes = 0
    missing_on_disk = 0

    for db_path in manifest_dbs:
        udid_dir = db_path.parent
        conn = sqlite3.connect(f"{db_path.as_uri()}?mode=ro", uri=True)
        try:
            rows = conn.execute("SELECT fileID, domain, relativePath FROM Files WHERE flags = 1").fetchall()
        finally:
            conn.close()

        for file_id, _domain, rel_path in rows:
            if not file_id or not rel_path:
                continue
            rel_lower = rel_path.lower()
            if rel_lower.startswith(("library/caches/", "library/webkit/", "library/splashboard/")):
                continue

            src = udid_dir / file_id[:2] / file_id
            if not src.is_file():
                missing_on_disk += 1
                continue

            fname = posixpath.basename(rel_path)
            ext = Path(fname).suffix
            cat = classify_ext(ext)
            if not cat:
                continue

            cat_dir = media_dir / cat
            cat_dir.mkdir(parents=True, exist_ok=True)
            dst = cat_dir / fname
            src_size = src.stat().st_size

            if dst.exists() and dst.stat().st_size != src_size:
                dst = cat_dir / f"{Path(fname).stem}_{file_id[:8]}{ext}"

            if dst.exists() and dst.stat().st_size == src_size:
                counts[cat] += 1
                total_bytes += src_size
                continue

            if dst.exists():
                dst.unlink()

            if copy_mode:
                shutil.copy2(src, dst)
            else:
                try:
                    os.link(src, dst)
                except OSError:
                    shutil.copy2(src, dst)

            counts[cat] += 1
            total_bytes += src_size

        # Extract WhatsApp backup staging archives (Video.tar, Media*.tar, Document*.tar)
        tar_rows = [
            (fid, rp)
            for fid, _dom, rp in rows
            if rp and rp.lower().endswith(".tar")
            and not posixpath.basename(rp).lower().startswith(("thumbnail", "sticker", "gif"))
        ]
        for fid, rp in tar_rows:
            tar_path = udid_dir / fid[:2] / fid
            if not tar_path.is_file() or not tarfile.is_tarfile(tar_path):
                continue
            print(f"Extracting archive {posixpath.basename(rp)} ...", flush=True)
            with tarfile.open(tar_path, "r:*") as tf:
                for member in tf:
                    if not member.isfile():
                        continue
                    fname = posixpath.basename(member.name)
                    ext = Path(fname).suffix
                    cat = classify_ext(ext)
                    if not cat:
                        continue
                    cat_dir = media_dir / cat
                    cat_dir.mkdir(parents=True, exist_ok=True)
                    dst = cat_dir / fname
                    if dst.exists() and dst.stat().st_size != member.size:
                        stem = Path(fname).stem
                        parent_tag = posixpath.basename(posixpath.dirname(member.name)) or "tar"
                        dst = cat_dir / f"{stem}_{parent_tag}{ext}"
                    if dst.exists() and dst.stat().st_size == member.size:
                        counts[cat] += 1
                        total_bytes += member.size
                        continue
                    src_f = tf.extractfile(member)
                    if src_f is None:
                        continue
                    with src_f, open(dst, "wb") as out_f:
                        shutil.copyfileobj(src_f, out_f, length=1024 * 1024)
                    if member.mtime:
                        os.utime(dst, (member.mtime, member.mtime))
                    counts[cat] += 1
                    total_bytes += member.size

    print(f"\nOrganized WhatsApp media in {media_dir} ({total_bytes / 1024**3:.2f} GB):", flush=True)
    for cat, cnt in counts.items():
        print(f"  {cat}: {cnt} files", flush=True)
    if missing_on_disk:
        print(f"  (Skipped {missing_on_disk} placeholder/missing entries not present on disk)", flush=True)
    return True


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Back up and unpack iPhone WhatsApp data via pymobiledevice3.")
    parser.add_argument("--dest", default=r"G:\iPhone_WhatsApp_Backup", help="Destination folder (default: G:\\iPhone_WhatsApp_Backup)")
    parser.add_argument("--password", "-p", default=None, help="iPhone backup password (if encrypted backup is enabled)")
    parser.add_argument("--udid", default=None, help="Optional iPhone UDID")
    parser.add_argument("--full", action="store_true", help="Force a full backup instead of incremental")
    parser.add_argument("--skip-backup", action="store_true", help="Skip backup2 backup step and only unpack/organize existing raw backup")
    parser.add_argument("--copy-media", action="store_true", help="Copy files into Media\\ instead of hardlinking from _unback_")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    dest = Path(args.dest)
    raw_dir = dest / "raw"
    media_dir = dest / "Media"
    raw_dir.mkdir(parents=True, exist_ok=True)

    py = sys.executable
    udid_args = ["--udid", args.udid] if args.udid else []

    if not args.skip_backup:
        backup_cmd = [
            py,
            "-m",
            "pymobiledevice3",
            "backup2",
            "backup",
            "--only-regex",
            "(?i)whatsapp",
            "--patch-manifest",
        ]
        if args.password:
            backup_cmd.extend(["--password", args.password])
        if args.full:
            backup_cmd.append("--full")
        backup_cmd.extend(udid_args)
        backup_cmd.append(str(raw_dir))
        run_cmd(backup_cmd)

    if args.password:
        unback_cmd = [py, "-m", "pymobiledevice3", "backup2", "unback", "--password", args.password]
        unback_cmd.extend(udid_args)
        unback_cmd.append(str(raw_dir))
        run_cmd(unback_cmd)

    if not organize_from_manifest(raw_dir, media_dir, copy_mode=args.copy_media):
        print(f"[WARN] No Manifest.db found under {raw_dir}", flush=True)
        return 1
    print("\nDone! Nothing was deleted from the iPhone.", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
