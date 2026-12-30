#!/bin/bash
set -euo pipefail

# 从本机将已公开的 GitHub Release 同步到 SideStore 软件源（n015.top）并更新本地 sidestore/apps.json。
# 不自动执行 git commit / git push；完成后按提示在 main 提交并同步 develop。

usage() {
  cat <<'EOF'
用法:
  bash scripts/publish-sidestore.sh <tag> [--dry-run] [--verify-download]

参数:
  <tag>              已公开的发布标签，例如 v0.4.0
  --dry-run          只拉取 GitHub Release 并生成/校验软件源，不上传服务器，不改写 sidestore/apps.json
  --verify-download  上传完成后再从公开 HTTPS 链接完整回下 IPA 校验 SHA-256（默认校验服务器 SHA-256 与公开链接头信息）

环境变量:
  BLOG_SSH_HOST      SSH 别名（默认 blog）
EOF
}

if [[ $# -lt 1 ]]; then
  usage >&2
  exit 1
fi

TAG=""
DRY_RUN=0
VERIFY_DOWNLOAD=0

for arg in "$@"; do
  case "$arg" in
    -h|--help)
      usage
      exit 0
      ;;
    --dry-run)
      DRY_RUN=1
      ;;
    --verify-download)
      VERIFY_DOWNLOAD=1
      ;;
    -*)
      echo "未知参数：$arg" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [[ -n "$TAG" ]]; then
        echo "只接受一个版本标签，多余参数：$arg" >&2
        exit 1
      fi
      TAG=$arg
      ;;
  esac
done

if [[ ! "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "版本标签须为 vX.Y.Z 格式，收到：${TAG:-<empty>}" >&2
  exit 1
fi

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

BLOG_HOST=${BLOG_SSH_HOST:-blog}
ICON_PATH="$ROOT/NeoMusic/Resources/AccountAssets.xcassets/NeoMusicAppIcon.imageset/icon-light.png"
IPA_NAME="NeoMusic-${TAG}-unsigned.ipa"
SOURCE_URL="https://n015.top/neomusic/apps.json"
DOWNLOAD_URL="https://n015.top/neomusic/${IPA_NAME}"

for tool in gh python3 ssh curl shasum git; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "缺少必要命令：$tool" >&2
    exit 1
  fi
done

if [[ ! -f "$ICON_PATH" ]]; then
  echo "找不到应用图标：$ICON_PATH" >&2
  exit 1
fi

if ! git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
  echo "本地缺少标签 ${TAG}，正在从 origin 拉取..."
  git fetch --depth=1 origin "refs/tags/${TAG}:refs/tags/${TAG}"
fi

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/neomusic-sidestore.XXXXXX")
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "==> 1. 生成并核对 ${TAG} 软件源信息"
TARGET_JSON="$ROOT/sidestore/apps.json"
if [[ "$DRY_RUN" -eq 1 ]]; then
  cp "$ROOT/sidestore/apps.json" "$TMP_DIR/apps.json"
  TARGET_JSON="$TMP_DIR/apps.json"
fi

python3 "$ROOT/scripts/sidestore_source.py" \
  --from-github \
  --tag "$TAG" \
  --output "$TARGET_JSON"

read -r EXPECTED_VERSION EXPECTED_SIZE EXPECTED_SHA256 EXPECTED_MIN_OS < <(
  python3 - "$TARGET_JSON" "$TAG" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
tag = sys.argv[2]
want_ver = tag.removeprefix("v")
app = data["apps"][0]
match = [v for v in app.get("versions", []) if v.get("version") == want_ver]
if len(match) != 1:
    raise SystemExit(f"在 apps.json 中找不到唯一版本 {want_ver}")
entry = match[0]
sha = entry.get("sha256") or ""
if len(sha) != 64:
    raise SystemExit(f"版本 {want_ver} 缺少 64 位 SHA-256")
print(entry["version"], entry["size"], sha, entry.get("minOSVersion", ""))
PY
)

echo "    版本: ${EXPECTED_VERSION} (iOS ${EXPECTED_MIN_OS}+) | 大小: ${EXPECTED_SIZE} 字节"
echo "    SHA-256: ${EXPECTED_SHA256}"

echo "==> 2. 下载 GitHub Release 正式安装包并校验摘要"
gh release download "$TAG" \
  --pattern "$IPA_NAME" \
  --pattern "SHA256SUMS.txt" \
  --dir "$TMP_DIR" \
  --clobber

IPA_FILE="$TMP_DIR/$IPA_NAME"
ACTUAL_SIZE=$(stat -f%z "$IPA_FILE")
ACTUAL_SHA256=$(shasum -a 256 "$IPA_FILE" | awk '{print $1}')

if [[ "$ACTUAL_SIZE" != "$EXPECTED_SIZE" ]]; then
  echo "下载的 IPA 大小与 GitHub Release 元数据不一致：期望 ${EXPECTED_SIZE}，实际 ${ACTUAL_SIZE}" >&2
  exit 1
fi

if [[ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]]; then
  echo "下载的 IPA 摘要与 GitHub Release 元数据不一致：期望 ${EXPECTED_SHA256}，实际 ${ACTUAL_SHA256}" >&2
  exit 1
fi

if [[ -f "$TMP_DIR/SHA256SUMS.txt" ]]; then
  (cd "$TMP_DIR" && shasum -a 256 -c SHA256SUMS.txt)
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "==> --dry-run 模式：已完成下载、生成与校验，未上传服务器，未修改 sidestore/apps.json。"
  exit 0
fi

echo "==> 3. 上传安装包、图标与软件源配置到 ${BLOG_HOST} (n015.top)"
SSH_OPTS=(-T -o ConnectTimeout=10 -o BatchMode=yes -o ServerAliveInterval=15)

ssh "${SSH_OPTS[@]}" "$BLOG_HOST" \
  "SSH_ORIGINAL_COMMAND=\"put-ipa ${TAG} ${EXPECTED_SHA256}\" /usr/local/bin/neomusic-sidestore-receive" \
  < "$IPA_FILE"

ssh "${SSH_OPTS[@]}" "$BLOG_HOST" \
  'SSH_ORIGINAL_COMMAND="put-icon" /usr/local/bin/neomusic-sidestore-receive' \
  < "$ICON_PATH"

ssh "${SSH_OPTS[@]}" "$BLOG_HOST" \
  'SSH_ORIGINAL_COMMAND="put-json" /usr/local/bin/neomusic-sidestore-receive' \
  < "$TARGET_JSON"

echo "==> 4. 回查公开软件源与服务器文件完整性"
REMOTE_SHA256=$(ssh "${SSH_OPTS[@]}" "$BLOG_HOST" "sha256sum '/var/www/neomusic/${IPA_NAME}'" | awk '{print $1}')
if [[ "$REMOTE_SHA256" != "$EXPECTED_SHA256" ]]; then
  echo "服务器上的 IPA 摘要不一致：期望 ${EXPECTED_SHA256}，实际 ${REMOTE_SHA256}" >&2
  exit 1
fi

curl -fsSL "$SOURCE_URL" -o "$TMP_DIR/live-apps.json"
python3 - "$TMP_DIR/live-apps.json" "$EXPECTED_VERSION" "$EXPECTED_SIZE" "$EXPECTED_SHA256" "$DOWNLOAD_URL" <<'PY'
import json, sys
json_path, want_ver, want_size, want_sha, want_url = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
data = json.load(open(json_path, encoding="utf-8"))
app = data["apps"][0]
v0 = app["versions"][0]
assert app["version"] == want_ver, f"top version mismatch: {app['version']}"
assert app["size"] == want_size, f"top size mismatch: {app['size']}"
assert app["downloadURL"] == want_url, f"top downloadURL mismatch: {app['downloadURL']}"
assert v0["version"] == want_ver, f"versions[0] version mismatch: {v0['version']}"
assert v0["size"] == want_size, f"versions[0] size mismatch: {v0['size']}"
assert v0["sha256"] == want_sha, f"versions[0] sha256 mismatch: {v0['sha256']}"
print(f"    公开 apps.json 校验通过：{app['version']} ({app['size']} bytes)")
PY

PUBLIC_LENGTH=$(curl -fsSI "$DOWNLOAD_URL" | awk 'BEGIN{IGNORECASE=1} /^content-length:/ {gsub("\r",""); print $2}' | tail -n 1)
if [[ "$PUBLIC_LENGTH" != "$EXPECTED_SIZE" ]]; then
  echo "公开链接 ${DOWNLOAD_URL} 返回的大小不一致：期望 ${EXPECTED_SIZE}，实际 ${PUBLIC_LENGTH:-<empty>}" >&2
  exit 1
fi
echo "    公开下载链接响应正常（Content-Length: ${PUBLIC_LENGTH}）"

if [[ "$VERIFY_DOWNLOAD" -eq 1 ]]; then
  echo "==> 5. 完整回下公开链接 IPA 校验 SHA-256"
  curl -fsSL "$DOWNLOAD_URL" -o "$TMP_DIR/public.ipa"
  PUBLIC_SHA256=$(shasum -a 256 "$TMP_DIR/public.ipa" | awk '{print $1}')
  if [[ "$PUBLIC_SHA256" != "$EXPECTED_SHA256" ]]; then
    echo "公开链接回下包摘要不一致：期望 ${EXPECTED_SHA256}，实际 ${PUBLIC_SHA256}" >&2
    exit 1
  fi
  echo "    公开链接完整回下校验通过：${PUBLIC_SHA256}"
fi

echo ""
echo "已完成 SideStore 软件源同步（${TAG}）。"
echo "下一步请按发版约定在 main 提交并推送 sidestore/apps.json，再同步回 develop。"
