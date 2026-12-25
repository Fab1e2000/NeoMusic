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
VERSION_PATTERN = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
TIMESTAMP_PATTERN = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$")
SHA256_PATTERN = re.compile(r"^[0-9a-f]{64}$")
INFOPLIST_PRIVACY_KEY_PATTERN = re.compile(
    r"(?m)^\s*INFOPLIST_KEY_(NS[A-Za-z0-9_]+UsageDescription):\s*(.+?)\s*$"
)
LEGACY_PERMISSION_TYPES = (
    ("NSBluetoothAlwaysUsageDescription", "bluetooth"),
    ("NSBluetoothPeripheralUsageDescription", "bluetooth"),
    ("NSCameraUsageDescription", "camera"),
    ("NSMicrophoneUsageDescription", "microphone"),
    ("NSPhotoLibraryUsageDescription", "photos"),
    ("NSPhotoLibraryAddUsageDescription", "photos"),
    ("NSAppleMusicUsageDescription", "music"),
    ("NSLocalNetworkUsageDescription", "network"),
)
IMPLICIT_ENTITLEMENTS = frozenset({
    "application-identifier",
    "com.apple.developer.team-identifier",
    "get-task-allow",
    "keychain-access-groups",
})


def _git_show_bytes(tag, rel_path):
    result = subprocess.run(
        ["git", "show", f"refs/tags/{tag}:{rel_path}"],
        cwd=ROOT,
        capture_output=True,
    )
    return result.stdout if result.returncode == 0 else None


def _strip_yaml_quotes(raw):
    value = raw.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
        return value[1:-1]
    return value


def release_permission_bundle(tag):
    raw_info = _git_show_bytes(tag, "NeoMusic/Info.plist")
    if raw_info is None:
        raise ValueError(f"无法读取发布标签 {tag} 的 Info.plist")
    info = plistlib.loads(raw_info)

    privacy = {}
    for key, value in info.items():
        if key.startswith("NS") and key.endswith("UsageDescription") and isinstance(value, str) and value.strip():
            privacy[key] = value.strip()

    raw_project = _git_show_bytes(tag, "project.yml")
    if raw_project is not None:
        project_text = raw_project.decode("utf-8", errors="replace")
        for match in INFOPLIST_PRIVACY_KEY_PATTERN.finditer(project_text):
            key, raw_val = match.group(1), _strip_yaml_quotes(match.group(2))
            if raw_val and key not in privacy:
                privacy[key] = raw_val

    permissions = []
    if "audio" in info.get("UIBackgroundModes", []):
        permissions.append(
            {"type": "background-audio", "usageDescription": "在后台和锁屏时继续播放音乐。"}
        )
    seen_legacy = set()
    for plist_key, perm_type in LEGACY_PERMISSION_TYPES:
        if perm_type not in seen_legacy and (desc := privacy.get(plist_key)):
            permissions.append({"type": perm_type, "usageDescription": desc})
            seen_legacy.add(perm_type)

    entitlements = set()
    for ent_path in ("NeoMusic/NeoMusic.entitlements", "NeoMusicWidget/NeoMusicWidget.entitlements"):
        raw_ent = _git_show_bytes(tag, ent_path)
        if raw_ent is not None:
            try:
                ent_dict = plistlib.loads(raw_ent)
                for key in ent_dict:
                    if key not in IMPLICIT_ENTITLEMENTS:
                        entitlements.add(key)
            except Exception:
                pass

    app_permissions = {
        "entitlements": sorted(entitlements),
        "privacy": dict(sorted(privacy.items())),
    }
    return permissions, app_permissions


def release_permissions(tag):
    permissions, _ = release_permission_bundle(tag)
    return permissions


def release_min_os_version(tag):
    raw_project = _git_show_bytes(tag, "project.yml")
    if raw_project is not None:
        text = raw_project.decode("utf-8", errors="replace")
        match = re.search(r'(?m)^\s*iOS:\s*"?(\d+\.\d+(?:\.\d+)?)"?\s*$', text)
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


def _version_sort_key(entry):
    ver = entry.get("version", "")
    match = VERSION_PATTERN.fullmatch(str(ver))
    if match:
        return (1, int(match.group(1)), int(match.group(2)), int(match.group(3)), entry.get("date", ""))
    return (0, 0, 0, 0, str(ver))


def _merge_versions(version_entry, existing_versions):
    by_version = {}
    for item in existing_versions or []:
        if isinstance(item, dict) and isinstance(item.get("version"), str) and item["version"]:
            by_version[item["version"]] = item
    by_version[version_entry["version"]] = version_entry
    return sorted(by_version.values(), key=_version_sort_key, reverse=True)


def load_existing_versions(output_path):
    if output_path is None or not output_path.is_file():
        return []
    payload = json.loads(output_path.read_text(encoding="utf-8"))
    for app in payload.get("apps", []):
        if isinstance(app, dict) and app.get("bundleIdentifier") == BUNDLE_IDENTIFIER:
            versions = app.get("versions")
            if isinstance(versions, list):
                return versions
    return []


def build_source(tag, size, published_at, notes, sha256=None, min_os_version=None, existing_versions=None):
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

    merged_versions = _merge_versions(version_entry, existing_versions)
    latest = merged_versions[0]
    latest_tag = f"v{latest['version']}"
    try:
        permissions, app_permissions = release_permission_bundle(latest_tag)
    except ValueError:
        permissions, app_permissions = release_permission_bundle(tag)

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
                "version": latest["version"],
                "versionDate": latest["date"],
                "versionDescription": latest["localizedDescription"],
                "downloadURL": latest["downloadURL"],
                "localizedDescription": APP_DESCRIPTION,
                "iconURL": ICON_URL,
                "tintColor": TINT_COLOR,
                "size": latest["size"],
                "screenshotURLs": [],
                "permissions": permissions,
                "appPermissions": app_permissions,
                "versions": merged_versions,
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
    existing_versions = load_existing_versions(output)
    payload = build_source(
        tag,
        size,
        published_at,
        resolved_notes,
        sha256=sha256,
        existing_versions=existing_versions,
    )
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
