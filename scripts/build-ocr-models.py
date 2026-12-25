#!/usr/bin/env python3
"""Download PP-OCRv5 ONNX models listed in scripts/ocr-models-source.json."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

MIN_MODEL_BYTES = 100 * 1024
USER_AGENT = "PressTrans-Builder/1.0"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def download_with_retries(url: str, dest: Path, max_attempts: int = 3) -> None:
    tmp = dest.with_name(dest.name + ".tmp")
    last_err: Exception | None = None
    for attempt in range(1, max_attempts + 1):
        try:
            if tmp.exists():
                tmp.unlink()
            req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
            with urllib.request.urlopen(req, timeout=60) as resp:
                with tmp.open("wb") as out:
                    while True:
                        chunk = resp.read(256 * 1024)
                        if not chunk:
                            break
                        out.write(chunk)
            size = tmp.stat().st_size
            if size < MIN_MODEL_BYTES:
                raise RuntimeError(
                    f"Downloaded file {dest.name} is unexpectedly small ({size} bytes)"
                )
            os.replace(tmp, dest)
            return
        except (urllib.error.URLError, TimeoutError, OSError, RuntimeError) as exc:
            last_err = exc
            if tmp.exists():
                try:
                    tmp.unlink()
                except OSError:
                    pass
            if attempt < max_attempts:
                time.sleep(2.0 * attempt)
    raise RuntimeError(f"Failed to download {url}: {last_err}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Download PP-OCRv5 ONNX models.")
    parser.add_argument(
        "--output",
        default="windows/assets/ocr",
        help="Output directory for ONNX models (default: windows/assets/ocr)",
    )
    parser.add_argument(
        "--force",
        action="store_true",
        help="Re-download models even if non-empty files already exist",
    )
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    manifest_path = repo_root / "scripts" / "ocr-models-source.json"
    if not manifest_path.is_file():
        print(f"Manifest not found: {manifest_path}", file=sys.stderr)
        return 1

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    out_dir = Path(args.output)
    if not out_dir.is_absolute():
        out_dir = repo_root / out_dir
    out_dir.mkdir(parents=True, exist_ok=True)

    records = []
    for entry in manifest.get("models", []):
        name = entry["name"]
        role = entry.get("role", "")
        url = entry["url"]
        expected_sha = entry.get("sha256")
        dest = out_dir / name

        if dest.is_file() and dest.stat().st_size > MIN_MODEL_BYTES and not args.force:
            print(f"[skip] {name} already exists ({dest.stat().st_size} bytes)")
        else:
            print(f"[download] {name} <- {url}")
            download_with_retries(url, dest)
            print(f"[done] {name} ({dest.stat().st_size} bytes)")

        digest = sha256_file(dest)
        if expected_sha and digest.lower() != str(expected_sha).lower():
            raise RuntimeError(
                f"SHA-256 mismatch for {name}: expected {expected_sha}, got {digest}"
            )

        records.append(
            {
                "name": name,
                "role": role,
                "url": url,
                "bytes": dest.stat().st_size,
                "sha256": digest,
            }
        )

    info_path = out_dir / "ocr-models-info.json"
    info_path.write_text(
        json.dumps({"schema": manifest.get("schema", 1), "models": records}, indent=2)
        + "\n",
        encoding="utf-8",
    )
    print(f"Wrote {info_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
