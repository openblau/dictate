#!/usr/bin/env python3
"""Install and verify the reviewed TinyASR runtime model directory using only stdlib."""
import argparse
import concurrent.futures
import gzip
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parent.parent
CANONICAL_MANIFEST = ROOT / "Dictate/Sources/Dictate/Resources/tinyasr-model.json"


def _validate_relative_path(raw_path, field_name):
    name = PurePosixPath(raw_path)
    if name.is_absolute() or ".." in name.parts or str(name) != raw_path or "\\" in raw_path:
        raise ValueError(f"unsafe model file {field_name}")


def load_manifest(path):
    manifest = json.loads(Path(path).read_text())
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", manifest["repository"]):
        raise ValueError("invalid model repository")
    if not re.fullmatch(r"[0-9a-f]{40}", manifest["revision"]):
        raise ValueError("model revision must be an immutable commit")
    directory = manifest["directory"]
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", directory):
        raise ValueError("invalid model directory")
    files = manifest["files"]
    if not files or len({item["path"] for item in files}) != len(files):
        raise ValueError("empty or duplicate model file list")
    for item in files:
        _validate_relative_path(item["path"], "path")
        if not isinstance(item["size"], int) or item["size"] <= 0:
            raise ValueError("invalid model file size")
        if not re.fullmatch(r"[0-9a-f]{64}", item["sha256"]):
            raise ValueError("invalid model file digest")
        if "sourcePath" in item:
            _validate_relative_path(item["sourcePath"], "sourcePath")
        if "compressedSize" in item:
            if not isinstance(item["compressedSize"], int) or item["compressedSize"] <= 0:
                raise ValueError("invalid compressed model file size")
        if "compressedSha256" in item:
            if not re.fullmatch(r"[0-9a-f]{64}", item["compressedSha256"]):
                raise ValueError("invalid compressed model file digest")
    return manifest


def verify_file(root, item):
    root = Path(root)
    path = root / item["path"]
    if not path.resolve().is_relative_to(root.resolve()) or path.is_symlink() or not path.is_file():
        raise ValueError(f"missing or unsafe model file: {item['path']}")
    if path.stat().st_size != item["size"]:
        raise ValueError(f"model file size mismatch: {item['path']}")
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != item["sha256"]:
        raise ValueError(f"model file digest mismatch: {item['path']}")


def verify(root, manifest):
    if not Path(root).is_dir():
        raise ValueError(f"model directory is missing: {root}")
    for item in manifest["files"]:
        verify_file(root, item)


def _decompress_gzip(gz_path, destination_path, max_size):
    total = 0
    with gzip.open(gz_path, "rb") as source, destination_path.open("wb") as destination:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            total += len(block)
            if total > max_size:
                raise ValueError(f"decompressed file exceeds pinned size: {destination_path.name}")
            destination.write(block)


def download_file(staging, manifest, item):
    staging = Path(staging)
    path = staging / item["path"]
    path.parent.mkdir(parents=True, exist_ok=True)
    source_path = item.get("sourcePath", item["path"])
    is_gzip = source_path.endswith(".gz") and not item["path"].endswith(".gz")
    expected_download_size = item.get("compressedSize", item["size"]) if is_gzip else item["size"]
    expected_download_sha256 = item.get("compressedSha256", item["sha256"]) if is_gzip else item["sha256"]

    name = urllib.parse.quote(source_path, safe="/")
    url = f"https://huggingface.co/{manifest['repository']}/resolve/{manifest['revision']}/{name}"
    for attempt in range(3):
        download_target = path.with_name(path.name + ".download.gz") if is_gzip else path
        try:
            request = urllib.request.Request(url, headers={"User-Agent": "Dictate-model-setup/3"})
            digest = hashlib.sha256()
            with urllib.request.urlopen(request, timeout=180) as response, download_target.open("wb") as destination:
                total = 0
                for block in iter(lambda: response.read(1024 * 1024), b""):
                    total += len(block)
                    if total > expected_download_size:
                        raise ValueError(f"download exceeds pinned size: {source_path}")
                    digest.update(block)
                    destination.write(block)
            if total != expected_download_size:
                raise ValueError(f"downloaded size mismatch: {source_path}")
            if digest.hexdigest() != expected_download_sha256:
                raise ValueError(f"downloaded digest mismatch: {source_path}")
            if is_gzip:
                _decompress_gzip(download_target, path, item["size"])
                download_target.unlink()
            verify_file(staging, item)
            return
        except Exception:
            if is_gzip and download_target.exists():
                download_target.unlink()
            if attempt == 2:
                raise
            time.sleep(attempt + 1)


def install(destination, manifest, downloader=download_file):
    destination = Path(destination)
    try:
        verify(destination, manifest)
        print(f"Verified cached TinyASR model: {destination}")
        return
    except (OSError, ValueError):
        pass
    destination.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=".tinyasr-download-", dir=destination.parent))
    backup = None
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as executor:
            jobs = [executor.submit(downloader, staging, manifest, item) for item in manifest["files"]]
            for job in concurrent.futures.as_completed(jobs):
                job.result()
        verify(staging, manifest)
        if destination.exists():
            backup = destination.with_name(destination.name + ".invalid." + uuid.uuid4().hex)
            destination.rename(backup)
        try:
            staging.rename(destination)
        except OSError:
            if backup is not None:
                backup.rename(destination)
            raise
        print(f"Installed verified TinyASR model: {destination}")
    finally:
        if staging.exists():
            shutil.rmtree(staging)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["install-model", "verify-model", "model-name"])
    parser.add_argument("path", nargs="?")
    arguments = parser.parse_args()
    manifest = load_manifest(os.environ.get("DICTATE_MODEL_MANIFEST", str(CANONICAL_MANIFEST)))
    if arguments.command == "model-name":
        print(manifest["directory"])
        return
    destination = Path(arguments.path) if arguments.path else ROOT / "models" / manifest["directory"]
    if arguments.command == "install-model":
        install(destination, manifest)
    else:
        verify(destination, manifest)
        print(f"Verified TinyASR model: {destination}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, urllib.error.URLError) as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(1)
