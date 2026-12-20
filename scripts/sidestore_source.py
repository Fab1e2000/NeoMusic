#!/usr/bin/env python3
"""Write sidestore/apps.json for one published NeoMusic release.

SideStore and AltStore read this file from a stable URL. The download address
only works after the GitHub Release is public, so drafts must not be recorded.
"""

from pathlib import Path
import argparse
import hashlib
import json
import plistlib
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
REPOSITORY = "Fab1e2000/NeoMusic"
SOURCE_URL = "https://n015.top/neomusic/apps.json"
BUNDLE_IDENTIFIER = "com.elsterlee.NeoMusic"
ICON_URL = "https://n015.top/neomusic/icon.png"
TINT_COLOR = "E53757"
SUBTITLE = "第三方云音乐客户端"
APP_DESCRIPTION = (
    "为 iPhone 与 iPad 打造的第三方云音乐客户端，采用 Apple 原生交互，"
    "支持本地与在线混合歌单、逐行歌词与桌面小组件。"
)
TAG_PATTERN = re.compile(r"^v(\d+\.\d+\.\d+)$")
TIMESTAMP_PATTERN = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$")
SHA256_PATTERN = re.compile(r"^[0-9a-f]{64}$")


def release_permissions(tag):
    result = subprocess.run(
        ["git", "show", f"refs/tags/{tag}:NeoMusic/Info.plist"],
        cwd=ROOT,
        capture_output=True,
    )
    if result.returncode:
        raise ValueError(f"无法读取发布标签 {tag} 的 Info.plist")
    info = plistlib.loads(result.stdout)
    permissions = []
    if "audio" in info.get("UIBackgroundModes", []):
        permissions.append(
            {"type": "background-audio", "usageDescription": "在后台和锁屏时继续播放音乐。"}
        )
    if bluetooth_usage := info.get("NSBluetoothAlwaysUsageDescription"):
        permissions.append({"type": "bluetooth", "usageDescription": bluetooth_usage})
    return permissions


def release_min_os_version(tag):
    result = subprocess.run(
        ["git", "show", f"refs/tags/{tag}:project.yml"],
        cwd=ROOT,
        capture_output=True,
        text=True,
    )
    if result.returncode == 0:
        match = re.search(r'(?m)^\s*iOS:\s*"?(\d+\.\d+(?:\.\d+)?)"?\s*$', result.stdout)
        if match:
            return match.group(1)
    return None


def changelog(notes):
    """Release notes shown by SideStore, without the title or manual-install section."""
    lines = notes.splitlines()
    if lines and lines[0].startswith("# "):
        lines = lines[1:]
    text = "\n".join(lines).strip()
    install = re.search(r"(?m)^## 安装\s*$", text)
    if install:
        text = text[:install.start()].strip()
    if not text:
        raise ValueError("更新说明去掉标题和安装节后是空的")
    return text


def build_source(tag, size, published_at, notes, sha256=None, min_os_version=None):
    match = TAG_PATTERN.fullmatch(tag)
    if not match:
        raise ValueError(f"标签须为 vX.Y.Z，收到 {tag}")
    if isinstance(published_at, str) and published_at.endswith("+00:00"):
        published_at = published_at[:-6] + "Z"
    if not isinstance(published_at, str) or not TIMESTAMP_PATTERN.fullmatch(published_at):
        raise ValueError(f"发布时间须为 UTC 时间，收到 {published_at}")
    if isinstance(size, bool) or not isinstance(size, int) or size <= 0:
        raise ValueError(f"IPA 字节数须为正整数，收到 {size}")
    if sha256 is not None:
        sha256 = sha256.lower()
        if not SHA256_PATTERN.fullmatch(sha256):
            raise ValueError(f"SHA-256 须为 64 位十六进制字符串，收到 {sha256}")

    version = match.group(1)
    download_url = f"https://n015.top/neomusic/NeoMusic-{tag}-unsigned.ipa"
    description = changelog(notes)
    if min_os_version is None:
        min_os_version = release_min_os_version(tag)

    version_entry = {
        "version": version,
        "date": published_at,
        "localizedDescription": description,
        "downloadURL": download_url,
        "size": size,
    }
    if min_os_version:
        version_entry["minOSVersion"] = min_os_version
    if sha256:
        version_entry["sha256"] = sha256

    return {
        "name": "NeoMusic",
        "identifier": "com.elsterlee.NeoMusic.source",
        "sourceURL": SOURCE_URL,
        "apps": [
            {
                "name": "NeoMusic",
                "bundleIdentifier": BUNDLE_IDENTIFIER,
                "developerName": "Elster Lee",
                "subtitle": SUBTITLE,
                "version": version,
                "versionDate": published_at,
                "versionDescription": description,
                "downloadURL": download_url,
                "localizedDescription": APP_DESCRIPTION,
                "iconURL": ICON_URL,
                "tintColor": TINT_COLOR,
                "size": size,
                "screenshotURLs": [],
                "permissions": release_permissions(tag),
                "versions": [version_entry],
            }
        ],
    }


def dumps(payload):
    return json.dumps(payload, ensure_ascii=False, indent=2) + "\n"


def github_release(tag):
    result = subprocess.run(
        ["gh", "release", "view", tag, "--json", "isDraft,publishedAt,body,assets"],
        cwd=ROOT,
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        message = result.stderr.strip() or "无法读取 GitHub Release"
        raise ValueError(message)
    payload = json.loads(result.stdout)
    if payload["isDraft"]:
        raise ValueError(f"{tag} 仍是草稿，安装包还不能公开下载")
    name = f"NeoMusic-{tag}-unsigned.ipa"
    matches = [item for item in payload["assets"] if item.get("name") == name]
    if len(matches) != 1:
        raise ValueError(f"找不到唯一的 {name}")
    asset = matches[0]
    digest = asset.get("digest") or ""
    sha256 = digest.removeprefix("sha256:") if digest.startswith("sha256:") else None
    return asset["size"], payload["publishedAt"], payload.get("body") or "", sha256


def dist_ipa_info(tag):
    ipa_path = ROOT / "dist" / f"NeoMusic-{tag}-unsigned.ipa"
    if not ipa_path.is_file():
        raise ValueError(f"找不到本地构建包 {ipa_path.relative_to(ROOT)}")
    size = ipa_path.stat().st_size
    digest = hashlib.sha256()
    with ipa_path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return size, digest.hexdigest()


def resolve_notes(tag, notes=None, notes_file=None):
    if notes_file is not None:
        if not notes_file.is_file():
            raise ValueError(f"找不到更新说明文件 {notes_file}")
        return notes_file.read_text(encoding="utf-8")
    docs_path = ROOT / "docs" / "releases" / f"{tag}.md"
    if docs_path.is_file():
        return docs_path.read_text(encoding="utf-8")
    if notes:
        return notes
    raise ValueError(
        f"缺少更新说明：请使用 --from-github、--notes-file 或提供 {docs_path.relative_to(ROOT)}"
    )


def write_source(tag, size, published_at, output, notes=None, notes_file=None, sha256=None):
    resolved_notes = resolve_notes(tag, notes=notes, notes_file=notes_file)
    payload = build_source(tag, size, published_at, resolved_notes, sha256=sha256)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(dumps(payload), encoding="utf-8")
    return payload


def main(argv=None):
    parser = argparse.ArgumentParser(description="写入 NeoMusic SideStore 软件源")
    parser.add_argument("--tag", required=True, help="已公开的版本标签，例如 v0.3.1")
    parser.add_argument(
        "--from-github",
        action="store_true",
        help="从 GitHub Release 读取大小、SHA-256、发布时间和更新说明",
    )
    parser.add_argument(
        "--from-dist",
        action="store_true",
        help="从本地 dist/NeoMusic-<tag>-unsigned.ipa 读取大小和 SHA-256",
    )
    parser.add_argument("--size", type=int, help="IPA 的字节数")
    parser.add_argument("--published-at", help="Release 的 UTC 发布时间")
    parser.add_argument("--sha256", help="IPA 的 SHA-256 校验值")
    parser.add_argument("--notes-file", type=Path, help="更新说明 Markdown 文件路径")
    parser.add_argument("--output", type=Path, default=ROOT / "sidestore" / "apps.json")
    args = parser.parse_args(argv)
    try:
        notes = None
        size = args.size
        published_at = args.published_at
        sha256 = args.sha256
        if args.from_github:
            gh_size, gh_published_at, gh_notes, gh_sha256 = github_release(args.tag)
            size = size if size is not None else gh_size
            published_at = published_at or gh_published_at
            notes = gh_notes
            sha256 = sha256 or gh_sha256
        if args.from_dist:
            dist_size, dist_sha256 = dist_ipa_info(args.tag)
            size = size if size is not None else dist_size
            sha256 = sha256 or dist_sha256
        if size is None or published_at is None:
            raise ValueError("需要 --size 和 --published-at，或改用 --from-github")
        payload = write_source(
            args.tag,
            size,
            published_at,
            args.output,
            notes=notes,
            notes_file=args.notes_file,
            sha256=sha256,
        )
    except (ValueError, json.JSONDecodeError) as error:
        print(error, file=sys.stderr)
        return 1
    app = payload["apps"][0]
    print(f"Wrote {args.output} for {app['version']} ({app['size']} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
