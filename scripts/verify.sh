#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
mode=${1:-all}
case "$mode" in
  all|app|ui|ipad|front|audio|locked) ;;
  *) echo "用法: bash scripts/verify.sh [all|app|ui|ipad|front|audio|locked]" >&2; exit 2 ;;
esac
if (( $# > 1 )); then echo "一次只接受一个验证范围" >&2; exit 2; fi

mkdir -p build/verify
out=$(mktemp -d "$root/build/verify/$(date +%Y%m%d-%H%M%S).XXXXXX")
echo "验证记录 $out"
trap 'echo "验证失败，请查看 $out" >&2' ERR

run_check() {
    local name=$1 log="$out/$1.log" start=$SECONDS
    shift
    echo "▶ $name"
    if ! "$@" >"$log" 2>&1; then
        grep -E 'error:|recorded an issue|Test Case .*failed' "$log" | tail -12 >&2 || true
        tail -12 "$log" >&2
        echo "$name 未通过，完整日志 $log" >&2
        return 1
    fi
    echo "  耗时 $((SECONDS - start)) 秒"
}

run_ios() {
    local suite=$1
    shift
    run_check "$suite" xcodebuild "$@" -destination "platform=iOS Simulator,id=$sim" \
        -parallel-testing-enabled NO -resultBundlePath "$out/$suite.xcresult" test
    grep -m1 '  FrontAM: ' "$out/$suite.log" || true
    xcrun xcresulttool get test-results summary --path "$out/$suite.xcresult" >"$out/$suite.json"
    python3 - "$out/$suite.json" "$out/$suite.xcresult" "$mode" "$suite" <<'PY'
import json, subprocess, sys
result = json.load(open(sys.argv[1]))
print(f"  通过 {result['passedTests']}，失败 {result['failedTests']}，跳过 {result['skippedTests']}")
if result['result'] != 'Passed' or not result['passedTests']:
    sys.exit("没有有效的通过结果")
if sys.argv[4] == "NeoMusic" and sys.argv[3] in ("all", "locked"):
    tree = json.loads(subprocess.check_output(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", sys.argv[2]]))
    bundles = {b["name"] for p in tree["testNodes"] for b in p["children"] if b.get("children")}
    missing = {"NeoMusicTests", "NeoMusicUITests"} - bundles
    if missing:
        sys.exit("缺少测试结果 " + ", ".join(sorted(missing)))
PY
}

python3 scripts/check-module-boundaries.py
python3 scripts/check-vendor-notices.py
if [[ "$mode" != audio ]]; then
    family=iPhone
    if [[ "$mode" == ipad ]]; then family=iPad; fi
    sim=$(xcrun simctl list devices available -j | python3 -c '
import json, os, sys
requested = os.environ.get("SIMULATOR_UDID")
family = sys.argv[1]
candidates = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    if ".iOS-" not in runtime: continue
    version = tuple(map(int, runtime.split(".iOS-")[-1].split("-")))
    if version < (26, 0): continue
    for d in devices:
        if f"SimDeviceType.{family}-" in d["deviceTypeIdentifier"] and (not requested or requested == d["udid"]):
            candidates.append((d["state"] == "Booted", version, d["udid"]))
if not candidates: sys.exit(f"未找到可用的 iOS 26+ {family} 模拟器，请检查 SIMULATOR_UDID")
print(max(candidates)[-1])' "$family")
    echo "$family 模拟器 $sim"
fi
if [[ "$mode" == all || "$mode" == audio ]]; then
    run_check FFmpegAudio swift test --package-path Packages/FFmpegAudio --disable-automatic-resolution
    grep -E 'Executed [1-9][0-9]* tests?, with 0 failures' "$out/FFmpegAudio.log" | tail -1
fi
if [[ "$mode" != locked && "$mode" != audio ]]; then
    front=$(cd ../FrontAM && pwd -P)
    echo "联调 $front @ $(git -C "$front" rev-parse --short HEAD)"
    (cd "$front" && python3 scripts/check-boundaries.py)
fi
if [[ "$mode" == all || "$mode" == front ]]; then
    (cd "$front" && run_ios FrontAM -scheme FrontAM-Package \
        -derivedDataPath "$front/build/ci/PackageDerivedData" CODE_SIGNING_ALLOWED=NO)
fi
case "$mode" in
  all|app|ui|ipad)
    selection=(-only-testing:NeoMusicTests -only-testing:NeoMusicUITests)
    if [[ "$mode" == app ]]; then selection=(-only-testing:NeoMusicTests); fi
    if [[ "$mode" == ui ]]; then selection=(-only-testing:NeoMusicUITests); fi
    if [[ "$mode" == ipad ]]; then
        selection=(-only-testing:NeoMusicUITests/IPadNavigationTests)
    else
        selection+=(-skip-testing:NeoMusicUITests/IPadNavigationTests)
    fi
    run_ios NeoMusic -workspace NeoMusic-Development.xcworkspace -scheme NeoMusic "${selection[@]}"
    grep -Fxq "  FrontAM: $front" "$out/NeoMusic.log" || { echo "未确认使用本地 FrontAM" >&2; exit 1; }
    ;;
  locked)
    pin=$(python3 -c 'import json
pins=json.load(open("NeoMusic.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"))["pins"]
print(next(p["state"]["version"] for p in pins if p["identity"] == "frontam"))')
    echo "独立工程锁定 FrontAM $pin"
    run_ios NeoMusic -project NeoMusic.xcodeproj -scheme NeoMusic -onlyUsePackageVersionsFromResolvedFile -skip-testing:NeoMusicUITests/IPadNavigationTests
    awk -v pin="$pin" '$1 == "FrontAM:" && $NF == pin { found=1 } END { exit !found }' "$out/NeoMusic.log" || { echo "未确认使用锁定版 FrontAM" >&2; exit 1; }
    ;;
esac
echo "验证通过（${mode}），总耗时 ${SECONDS} 秒"
