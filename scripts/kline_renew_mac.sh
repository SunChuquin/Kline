#!/usr/bin/env bash
# Kline 续签：拉取远端 main 最新代码 → Xcode 自动签名构建 → 覆盖安装到已连接的 iPhone
#
# 为什么需要它：
#   AltStore 的「续签」只是用当前证书重签当初那个 IPA，二进制永远不变。
#   免费开发者证书 / 描述文件 7 天到期，而每次「重新构建 + 覆盖安装」都会向 Apple
#   拉一份新的描述文件，等价于续签，且装进去的必然是最新代码。
#
# 用法：
#   bash scripts/kline_renew_mac.sh                # 拉最新 main → 构建 → 安装 → 启动
#   bash scripts/kline_renew_mac.sh --check        # 只体检：设备在线 / 描述文件剩余天数
#   bash scripts/kline_renew_mac.sh --no-pull      # 跳过 git pull（用当前工作区构建）
#   bash scripts/kline_renew_mac.sh --device <id>  # 指定设备（devicectl identifier / UDID / 名称）
#   bash scripts/kline_renew_mac.sh --skip-engine  # 不准备内嵌引擎缓存（仅排障用）
#
# 退出码：0 成功；10 无可用设备；11 工作区脏或快进失败；12 构建失败（含回退失败）；13 安装失败
#
# 说明：
#   · 脚本构建 Release，显示名默认覆盖为 Kline-X（与设备上旧 Xcode 版 com.sunck.Kline.4G3V8W86TN
#     的 Kline 区分），可用 KLINE_DISPLAY_NAME 环境变量改名。
#   · 最新 main 编译失败时，自动用 git worktree 回到「上次成功安装的 commit」重建，
#     保证 7 天内不会断签；不会改动你当前工作区。
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

PROJECT="Kline.xcodeproj"
SCHEME="Kline"
BUNDLE_ID="com.sunck.Kline"
TEAM_ID="4G3V8W86TN"
CONFIG="Release"
DISPLAY_NAME="${KLINE_DISPLAY_NAME:-Kline-X}"

STATE_DIR="$HOME/Library/Application Support/KlineRenew"
LOG_DIR="$HOME/Library/Logs/KlineRenew"
STATE_FILE="$STATE_DIR/last_success.json"
LOCK_DIR="$STATE_DIR/renew.lock"
DERIVED="$STATE_DIR/DerivedData"
DERIVED_FALLBACK="$STATE_DIR/DerivedData-fallback"
FALLBACK_WT="$STATE_DIR/fallback-worktree"

DEVICE_ARG=""
CHECK_ONLY=0
NO_PULL=0
SKIP_ENGINE=0

usage() {
  sed -n '/^# 用法：/,/^# 退出码/p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --check)       CHECK_ONLY=1 ;;
    --no-pull)     NO_PULL=1 ;;
    --skip-engine) SKIP_ENGINE=1 ;;
    --device)      shift; DEVICE_ARG="${1:-}" ;;
    -h|--help)     usage ;;
    *) echo "未知参数: $1"; usage ;;
  esac
  shift
done

mkdir -p "$STATE_DIR" "$LOG_DIR"
LOG_FILE="$LOG_DIR/renew-$(date +%Y%m%d-%H%M%S).log"
# 全部输出同时落日志（launchd 定时运行时唯一可回溯的证据）
exec > >(tee -a "$LOG_FILE") 2>&1

notify() {
  osascript -e "display notification \"$2\" with title \"$1\"" >/dev/null 2>&1 || true
}

die() {
  echo "❌ $1"
  notify "Kline 续签失败" "$1"
  exit "${2:-1}"
}

# ---- 设备探测 ---------------------------------------------------------------
# 从 devicectl 的 JSON 里挑一台「已配对 + 已启动 + USB 或无线可达」的 iOS 真机；
# 同时连多台时优先 USB（无线安装偶发需要重连，先保证成功率）。
pick_device() {
  local json
  json="$(mktemp "${TMPDIR:-/tmp}/kline-devices.XXXXXX")"
  if ! xcrun devicectl list devices --json-output "$json" >/dev/null 2>&1; then
    echo ""
    return 0
  fi
  python3 - "$json" "$DEVICE_ARG" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    print("")
    sys.exit(0)
want = sys.argv[2]
best = None
for d in data.get("result", {}).get("devices", []):
    hw = d.get("hardwareProperties") or {}
    conn = d.get("connectionProperties") or {}
    prop = d.get("deviceProperties") or {}
    if hw.get("platform") != "iOS":
        continue
    if conn.get("pairingState") != "paired" or prop.get("bootState") != "booted":
        continue
    transport = conn.get("transportType") or ""
    if transport not in ("wired", "network"):
        continue
    ident = d.get("identifier") or hw.get("udid")
    if not ident:
        continue
    name = (d.get("name") or prop.get("deviceName")
            or hw.get("marketingName") or hw.get("productType") or "iOS 设备")
    if want and want not in (ident, hw.get("udid"), hw.get("ecid"), name):
        continue
    score = 2 if transport == "wired" else 1
    if best is None or score > best[0]:
        best = (score, ident, name, transport)
# 用 ASCII Unit Separator，避免设备名为空时连续 tab 被 bash 合并字段
print("\x1f".join((best[1], best[2], best[3])) if best else "")
PY
}

# 读本机描述文件目录，找本团队 + 本 bundle id 的 profile 到期时间（仅 --check 用）
# 注意：老版本 Xcode 放 ~/Library/MobileDevice，新版 Xcode 放 ~/Library/Developer/Xcode/UserData，两处都要扫
profile_remaining() {
  python3 - "$TEAM_ID" "$BUNDLE_ID" <<'PY'
import datetime, glob, os, plistlib, subprocess, sys
team, bid = sys.argv[1], sys.argv[2]
dirs = [
    "~/Library/MobileDevice/Provisioning Profiles",
    "~/Library/Developer/Xcode/UserData/Provisioning Profiles",
]
best = None
for d in dirs:
    for p in glob.glob(os.path.expanduser(os.path.join(d, "*.mobileprovision"))):
        try:
            raw = subprocess.run(["security", "cms", "-D", "-i", p],
                                 capture_output=True, check=True).stdout
            pl = plistlib.loads(raw)
        except Exception:
            continue
        appid = (pl.get("Entitlements") or {}).get("application-identifier", "")
        if appid != team + "." + bid:
            continue
        exp = pl.get("ExpirationDate")
        if not isinstance(exp, datetime.datetime):
            continue
        if best is None or exp > best[0]:
            best = (exp, pl.get("UUID", ""), os.path.basename(p))
if best:
    days = (best[0] - datetime.datetime.now(best[0].tzinfo)).total_seconds() / 86400
    print(f"{best[0].isoformat(timespec='minutes')}\t{days:.1f}\t{best[1]}")
PY
}

# ---- 0. 设备体检 -----------------------------------------------------------

DEV_INFO="$(pick_device)"
if [ -z "$DEV_INFO" ]; then
  die "没有在线的 iPhone：请 USB 连接并解锁，或确认设备已开启「通过网络连接」（devicectl list devices 可见）" 10
fi
IFS=$'\x1f' read -r DEV_ID DEV_NAME DEV_TRANSPORT <<<"$DEV_INFO"
TRANSPORT_CN="$([ "$DEV_TRANSPORT" = "wired" ] && echo USB || echo 无线)"
echo "==> 目标设备：${DEV_NAME}（${TRANSPORT_CN}，${DEV_ID}）"

PROFILE_INFO="$(profile_remaining)"
if [ "$CHECK_ONLY" = "1" ]; then
  echo "==> 描述文件检查（team ${TEAM_ID} / ${BUNDLE_ID}）"
  if [ -n "$PROFILE_INFO" ]; then
    IFS=$'\t' read -r EXP_AT DAYS_LEFT PUUID <<<"$PROFILE_INFO"
    echo "    到期时间：${EXP_AT}    剩余：${DAYS_LEFT} 天    UUID：${PUUID}"
    echo "    建议：剩余 ≤ 2 天时执行 bash scripts/kline_renew_mac.sh"
  else
    echo "    本机未找到该 bundle id 的描述文件（首次构建会自动创建）"
  fi
  if [ -f "$STATE_FILE" ]; then
    echo "==> 上次成功安装："
    python3 -c "import json;d=json.load(open('$STATE_FILE'));print('    %s  %s' % (d.get('commit',''), d.get('commit_subject','')));print('    时间：%s' % d.get('time',''))" 2>/dev/null || true
  fi
  echo "==> 日志：$LOG_FILE"
  exit 0
fi

# ---- 并发锁：避免定时任务与手工执行互相打架 --------------------------------

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  die "已有续签进程在运行（锁目录：$LOCK_DIR）；确认无进程后可手工删除该目录" 9
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

# ---- 1. 同步远端 main ------------------------------------------------------

echo "==> [1/5] 同步远端 main"
if [ "$NO_PULL" = "1" ]; then
  echo "    跳过 pull（--no-pull）"
else
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    die "工作区有未提交改动，已中止（提交后再续签，或用 --no-pull 用当前代码构建）" 11
  fi
  git fetch --quiet origin main || die "git fetch 失败（检查网络/代理）" 11
  if ! git merge --ff-only origin/main >/dev/null 2>&1; then
    die "无法快进到 origin/main（本地有分叉提交），已中止" 11
  fi
fi
HEAD_COMMIT="$(git rev-parse --short=8 HEAD)"
HEAD_SUBJECT="$(git log -1 --pretty=%s)"
echo "    代码：${HEAD_COMMIT}  ${HEAD_SUBJECT}"

# ---- 2. 内嵌 Python 引擎缓存（幂等，失败降级不阻断） -----------------------

echo "==> [2/5] 准备内嵌 Python 引擎缓存"
if [ "$SKIP_ENGINE" = "1" ]; then
  echo "    跳过（--skip-engine）"
elif ! bash scripts/prepare_engine_cache.sh; then
  echo "    ⚠️ 引擎缓存准备失败：本次构建不内嵌引擎（App 其余功能可用）"
fi

# ---- 3. 构建 ---------------------------------------------------------------

# $1 = 源码根目录；$2 = derivedData 目录
build_app() {
  xcodebuild -project "$1/$PROJECT" -scheme "$SCHEME" -configuration "$CONFIG" \
    -destination "generic/platform=iOS" -allowProvisioningUpdates \
    -derivedDataPath "$2" \
    INFOPLIST_KEY_CFBundleDisplayName="$DISPLAY_NAME" \
    build
}

echo "==> [3/5] 构建 ${CONFIG}（自动签名，显示名：${DISPLAY_NAME}）"
BUILD_DD="$DERIVED"
BUILD_SRC="$REPO_ROOT"
INSTALLED_COMMIT="$HEAD_COMMIT"

if ! build_app "$BUILD_SRC" "$BUILD_DD"; then
  LAST_COMMIT=""
  if [ -f "$STATE_FILE" ]; then
    LAST_COMMIT="$(python3 -c "import json;print(json.load(open('$STATE_FILE')).get('commit',''))" 2>/dev/null || true)"
  fi
  [ -n "$LAST_COMMIT" ] || die "最新 main 构建失败，且没有历史成功 commit 可回退" 12
  echo "⚠️ 最新 main（${HEAD_COMMIT}）构建失败，回退到上次成功 commit：${LAST_COMMIT}"
  # 用独立 worktree 构建历史版本，绝不改动当前工作区
  if [ ! -d "$FALLBACK_WT/.git" ] && [ ! -f "$FALLBACK_WT/.git" ]; then
    git worktree add --detach "$FALLBACK_WT" "$LAST_COMMIT" >/dev/null 2>&1 \
      || die "无法创建回退 worktree：$FALLBACK_WT" 12
  else
    git -C "$FALLBACK_WT" fetch --quiet origin main >/dev/null 2>&1 || true
    git -C "$FALLBACK_WT" merge --ff-only "$LAST_COMMIT" >/dev/null 2>&1 || true
  fi
  # 引擎缓存体积大，不重复构建：软链回主仓库缓存（构建期 Run Script 只读拷贝）
  if [ -d "$REPO_ROOT/EngineCache" ] && [ ! -e "$FALLBACK_WT/EngineCache" ]; then
    ln -s "$REPO_ROOT/EngineCache" "$FALLBACK_WT/EngineCache"
  fi
  build_app "$FALLBACK_WT" "$DERIVED_FALLBACK" || die "回退 commit ${LAST_COMMIT} 也构建失败，请人工介入" 12
  BUILD_DD="$DERIVED_FALLBACK"
  INSTALLED_COMMIT="$LAST_COMMIT"
  notify "Kline 续签降级" "最新 main 编译失败，已用上次成功 commit ${LAST_COMMIT} 续签"
fi

APP_PATH="$BUILD_DD/Build/Products/${CONFIG}-iphoneos/Kline.app"
[ -d "$APP_PATH" ] || die "未找到构建产物：$APP_PATH" 12
echo "    产物：$APP_PATH"

# ---- 4. 安装并启动 ---------------------------------------------------------

echo "==> [4/5] 安装到 ${DEV_NAME}"
if ! xcrun devicectl device install app --device "$DEV_ID" "$APP_PATH"; then
  die "安装失败：确认设备已解锁；若提示证书不受信任，去「设置 → 通用 → VPN与设备管理」信任开发者" 13
fi

echo "==> [5/5] 启动 ${BUNDLE_ID}"
xcrun devicectl device process launch --device "$DEV_ID" "$BUNDLE_ID" \
  || echo "    ⚠️ 启动失败（可能需解锁或首次信任开发者证书），App 已安装完成"

# ---- 状态落盘 --------------------------------------------------------------

python3 - "$STATE_FILE" "$INSTALLED_COMMIT" "$HEAD_SUBJECT" "$APP_PATH" "$LOG_FILE" <<'PY'
import datetime, json, sys
path, commit, subject, app, log = sys.argv[1:6]
json.dump({
    "commit": commit,
    "commit_subject": subject,
    "time": datetime.datetime.now().isoformat(timespec="seconds"),
    "app": app,
    "log": log,
}, open(path, "w"), ensure_ascii=False, indent=2)
PY

echo "==> 完成：已安装 ${INSTALLED_COMMIT}（${HEAD_SUBJECT}）到 ${DEV_NAME}"
echo "    日志：$LOG_FILE"
notify "Kline 续签完成" "${INSTALLED_COMMIT} 已安装到 ${DEV_NAME}（有效期 7 天）"
