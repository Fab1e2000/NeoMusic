#!/bin/bash
# Usage: bash scripts/deploy-device.sh [Release|Debug] [--no-launch]
# Builds NeoMusic (and NeoMusicWidget) signed with the 1-year Apple Developer
# identity configured in Config/Signing.local.xcconfig (com.elsterlee.NeoMusic +
# group.com.elsterlee.NeoMusic) and overwrites the existing app in-place on the
# connected iPhone without losing user data.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CONFIG=${1:-Release}
LAUNCH=1
if [[ "$CONFIG" == --no-launch ]]; then
  CONFIG=Release
  LAUNCH=0
fi
[[ "${2:-}" == --no-launch ]] && LAUNCH=0

case "$CONFIG" in
  Debug|Release) ;;
  *) echo "Expected Release or Debug (got: $CONFIG)" >&2; exit 2 ;;
esac

TEAM_ID=${NEOMUSIC_TEAM_ID:-}
if [[ -z "$TEAM_ID" && -f "$ROOT/Config/Signing.local.xcconfig" ]]; then
  TEAM_ID=$(awk -F'=' '/^[[:space:]]*DEVELOPMENT_TEAM/ {val=$NF; sub(/\/\/.*/, "", val); gsub(/[[:space:]]/, "", val); print val; exit}' "$ROOT/Config/Signing.local.xcconfig")
fi
if [[ -z "$TEAM_ID" ]]; then
  echo "未找到 DEVELOPMENT_TEAM，请在 Config/Signing.local.xcconfig 配置一年期开发者团队 ID 或设置 NEOMUSIC_TEAM_ID。" >&2
  exit 1
fi

DEVICE=${NEOMUSIC_DEVICE:-}
if [[ -z "$DEVICE" ]]; then
  DEVICES_JSON=$(mktemp -t neomusic-devices)
  trap 'rm -f "$DEVICES_JSON"' EXIT
  xcrun devicectl list devices --json-output "$DEVICES_JSON" >/dev/null
  DEVICE=$(python3 - "$DEVICES_JSON" <<'DEVICE_PY'
import json, sys
found = []
for device in json.load(open(sys.argv[1])).get("result", {}).get("devices", []):
    properties = device.get("properties", {})
    hardware = properties.get("hardware", device.get("hardwareProperties", {}))
    connection = properties.get("connection", device.get("connectionProperties", {}))
    if (hardware.get("platform") == "iOS" and hardware.get("reality") == "physical"
            and connection.get("pairingState") == "paired"
            and connection.get("state") != "unavailable"):
        found.append(hardware.get("udid") or device.get("identifier", ""))
print(found[0] if len(found) == 1 else "")
DEVICE_PY
)
fi

if [[ -z "$DEVICE" ]]; then
  echo "请连接并解锁唯一一台已配对的 iPhone，或设置 NEOMUSIC_DEVICE=<UDID>。" >&2
  exit 1
fi

DERIVED_DATA=${NEOMUSIC_DERIVED_DATA:-$ROOT/DerivedData/Device}
if [[ -d "$ROOT/../FrontAM" && -d "$ROOT/NeoMusic-Development.xcworkspace" ]]; then
  CONTAINER_ARGS=(-workspace "$ROOT/NeoMusic-Development.xcworkspace")
else
  CONTAINER_ARGS=(-project "$ROOT/NeoMusic.xcodeproj")
fi

echo "正在使用一年期开发者团队 ($TEAM_ID) 构建 $CONFIG 版 NeoMusic 并准备覆盖安装到设备 $DEVICE ..."
xcodebuild "${CONTAINER_ARGS[@]}" \
  -scheme NeoMusic \
  -configuration "$CONFIG" \
  -destination "id=$DEVICE" \
  -derivedDataPath "$DERIVED_DATA" \
  -allowProvisioningUpdates \
  build -quiet

APP="$DERIVED_DATA/Build/Products/$CONFIG-iphoneos/NeoMusic.app"
WIDGET="$APP/PlugIns/NeoMusicWidget.appex"

codesign --verify --deep --strict "$APP"
codesign --verify --strict "$WIDGET"

BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")
SIGNED_TEAM=$(codesign -dv "$APP" 2>&1 | awk -F'=' '/^TeamIdentifier=/ {print $2; exit}')
if [[ "$BUNDLE_ID" != "com.elsterlee.NeoMusic" ]]; then
  echo "Bundle ID 异常 ($BUNDLE_ID != com.elsterlee.NeoMusic)，已中止以防误覆盖其他应用。" >&2
  exit 1
fi
if [[ "$SIGNED_TEAM" != "$TEAM_ID" ]]; then
  echo "签名团队不匹配 ($SIGNED_TEAM != $TEAM_ID)，已中止安装。" >&2
  exit 1
fi

echo "签名校验通过 ($BUNDLE_ID · Team $SIGNED_TEAM)，正在原位覆盖安装..."
xcrun devicectl device install app --device "$DEVICE" "$APP"
if (( LAUNCH )); then
  xcrun devicectl device process launch --device "$DEVICE" --terminate-existing "$BUNDLE_ID"
fi
echo "已完成原位覆盖安装并启动 ${BUNDLE_ID}（本地音乐、歌单、登录态与桌面小组件共享组完整保留）。"
