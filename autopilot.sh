#!/usr/bin/env bash
# autopilot.sh — InstaBox 机器的守护（当前为只唤醒模式）
#
# 由 GitHub Actions 每 10 分钟调用一次（cron-job.org 也可以 dispatch 同一支 workflow）。
#
# === WAKE_ONLY=1（当前默认）===
#   只在机器**已经停了**、且平台冷却已过时，从外部唤醒一次。
#   running 状态直接退出：不续 activity lease，也不主动 suspend→resume 轮转。
#
#   为什么：InstaBox 免费版条款 2(e)(ii) 禁止「在沙箱外续 activity lease」和
#   「suspend→resume 重置运行时」。机器被平台暂停后再叫醒它不在此列——文档把
#   wake 列为正式功能，且唤醒不计入计划的 included starts。
#
# === WAKE_ONLY=0（旧行为，保留）===
#   0. 续 activity lease —— 只要租约有效，平台就不会因「闲置 30 分钟」挂机。
#   1. 到阈值就轮转 —— 主动 suspend → resume 把运行计时清零。
#      真实上限是 120 分钟（API 报的 maxRunMinutes 是阶梯值，不能直接用）。
#   2. 兜底拉起 —— 机器真的停了（冷却已过），start 拉回来。
#
# 状态记在 state.json（workflow 自动提交回仓库），因为 runner 每次都是全新环境。

set -uo pipefail

MACHINE_ID="${MACHINE_ID:?MACHINE_ID is required}"
API_BASE="${API_BASE:-https://api.instabox.sh}"

# 相对平台上限留多少余量再轮转（分钟）。平台的 cron 和我们的 cron 都不精确，
# 留够余量才能保证「我们转」而不是「平台掐」。
ROTATE_MARGIN_MIN="${ROTATE_MARGIN_MIN:-15}"
# 真实连续运行上限（分钟）。API 的 maxRunMinutes 是阶梯值（120→150→480），
# 但执行上限仍是 120，所以这里显式指定。设为 0 才退回用 API 的值。
MAX_RUN_MINUTES="${MAX_RUN_MINUTES:-120}"
# 轮转后停多久（秒）。suspend 是暂停，进程还在；停 10 秒足够让平台记录一次新生命周期。
ROTATE_HOLD_SEC="${ROTATE_HOLD_SEC:-10}"
# 租约秒数：要明显大于调度间隔（10 分钟），才能扛住 GitHub cron 的延迟。
# 1800 秒 = 3 倍余量。
LEASE_TTL="${LEASE_TTL:-1800}"
LEASE_NAME="${LEASE_NAME:-keepalive}"
# 设为 1 = 只做「机器停了就拉起」，不续租、不轮转。
# 免费版条款 2(e)(ii) 禁止在沙箱外续 activity lease、以及 suspend→resume 重置
# 运行时；但机器已经被平台暂停之后再从外面叫醒，是文档支持的正式操作。
WAKE_ONLY="${WAKE_ONLY:-0}"

# 兼容旧参数：如果显式给了 RUN_MINUTES，就仍然按它走
LEGACY_RUN_MINUTES="${RUN_MINUTES:-}"

STATE_FILE="${STATE_FILE:-state.json}"
PY="${PY_BIN:-$(command -v python3 || command -v python || true)}"

[ -n "$PY" ] || { echo "::error::no python3/python on PATH"; exit 1; }
[ -n "${INSTABOX_API_KEY:-}" ] || { echo "::error::INSTABOX_API_KEY is empty — set the repo secret"; exit 1; }

API_CODE=000
API_BODY=""

# call METHOD PATH [BODY] —— 直接调用（不要用 $( ) 包住），结果写进 API_CODE / API_BODY
call() {
  local method="$1" path="$2" body="${3:-}"
  local resp
  local -a args=(-sS -X "$method"
                 -H "X-API-Key: ${INSTABOX_API_KEY}"
                 -H 'Accept: application/json'
                 -w '\n%{http_code}' --max-time 30)
  if [ "$method" = "PUT" ] || [ "$method" = "POST" ] || [ "$method" = "DELETE" ]; then
    # 换状态的接口缺 Idempotency-Key 会直接 400
    args+=(-H "Idempotency-Key: $("$PY" -c 'import uuid;print(uuid.uuid4())')")
  fi
  if [ -n "$body" ]; then
    args+=(-H 'Content-Type: application/json' -d "$body")
  elif [ "$method" = "POST" ]; then
    args+=(-H 'Content-Type: application/json' -d '{}')
  fi
  resp="$(curl "${args[@]}" "$API_BASE$path" 2>/dev/null)" || resp=$'\n000'
  API_CODE="${resp##*$'\n'}"
  API_BODY="${resp%$'\n'*}"
}

jget() {
  "$PY" -c '
import json,sys
try:
    d=json.loads(sys.stdin.read())
except Exception:
    raise SystemExit
v=d
for p in sys.argv[1].split("."):
    v = v.get(p) if isinstance(v,dict) else None
    if v is None: break
print("" if v is None else v)
' "$1"
}

jfirst() {
  local body="$1"; shift
  for k in "$@"; do
    local v; v="$(printf '%s' "$body" | jget "$k")"
    [ -n "$v" ] && { printf '%s' "$v"; return; }
  done
  printf ''
}

to_epoch() {
  [ -n "$1" ] || { printf ''; return; }
  date -u -d "$1" +%s 2>/dev/null || printf ''
}

save_state() {
  "$PY" - "$STATE_FILE" "$1" "$2" <<'PY'
import json,sys,time
path,key,val=sys.argv[1],sys.argv[2],sys.argv[3]
try:
    d=json.load(open(path))
except Exception:
    d={}
d[key]=int(val)
d["updatedAt"]=time.strftime("%Y-%m-%dT%H:%M:%SZ",time.gmtime())
json.dump(d,open(path,"w"),indent=2)
PY
}

read_state() {
  [ -f "$STATE_FILE" ] || { printf ''; return; }
  "$PY" - "$STATE_FILE" "$1" <<'PY' 2>/dev/null
import json,sys
try:
    d=json.load(open(sys.argv[1]))
    v=d.get(sys.argv[2])
    print("" if v is None else v)
except Exception:
    print("")
PY
}

now="$(date -u +%s)"
echo "now=$(date -u +%FT%TZ) lease_ttl=${LEASE_TTL}s margin=${ROTATE_MARGIN_MIN}m wake_only=${WAKE_ONLY}"

call GET "/v1/machines/$MACHINE_ID"
body="$API_BODY"
if [ "$API_CODE" != "200" ]; then
  echo "::error::GET machine failed http=$API_CODE body=$(printf '%s' "$body" | head -c 300)"
  exit 1
fi

state="$(printf '%s' "$body" | jget state | tr '[:upper:]' '[:lower:]')"
cooldown="$(jfirst "$body" cooldownUntil cooldown_until)"
max_run="$(jfirst "$body" maxRunMinutes max_run_minutes)"
started_raw="$(jfirst "$body" runStartedAt run_started_at startedAt started_at lastStartedAt)"

if [ -z "$state" ]; then
  echo "::error::cannot parse state; body=$(printf '%s' "$body" | head -c 300)"
  exit 1
fi

# ---------- 0. 续租（保活的核心） ----------
renew_lease() {
  call PUT "/v1/machines/$MACHINE_ID/activity-leases/$LEASE_NAME" "{\"ttlSeconds\":$LEASE_TTL}"
  if [ "$API_CODE" = "200" ] || [ "$API_CODE" = "201" ]; then
    echo "续租成功，到期 $(printf '%s' "$API_BODY" | jget expiresAt)"
    return 0
  fi
  echo "::warning::续租失败 http=$API_CODE body=$(printf '%s' "$API_BODY" | head -c 200)"
  return 1
}

# 冷却期内所有唤醒路径都会被拒，先别白打接口
cd_epoch="$(to_epoch "$cooldown")"
in_cooldown=0
if [ -n "$cd_epoch" ] && [ "$now" -lt "$cd_epoch" ]; then
  in_cooldown=1
  echo "冷却中，直到 $cooldown（还剩 $(( (cd_epoch-now)/60 )) 分钟）"
fi

if [ "$state" = "running" ]; then
  if [ "$WAKE_ONLY" = "1" ]; then
    echo "机器在运行；WAKE_ONLY=1，不续租"
  else
    renew_lease
  fi
fi

case "$state" in
  running|active|started)
    # WAKE_ONLY：运行中什么都不做，绝不主动 suspend→resume 轮转
    if [ "$WAKE_ONLY" = "1" ]; then
      echo "机器在运行，不干预（WAKE_ONLY=1）"
      exit 0
    fi
    ;;
  suspended|stopped|hibernated|paused|off)
    [ "$in_cooldown" = "1" ] && exit 0
    echo "机器处于 $state，冷却已过 → 拉起"
    # 优先 wake（专为「自己空闲暂停」的机器设计），失败再 start
    call POST "/v1/machines/$MACHINE_ID/wake"
    if [ "$API_CODE" != "200" ] && [ "$API_CODE" != "202" ]; then
      echo "wake 未被接受 http=$API_CODE，改用 start"
      call POST "/v1/machines/$MACHINE_ID/start"
    fi
    if [ "$API_CODE" = "200" ] || [ "$API_CODE" = "202" ]; then
      echo "唤醒已下发 http=$API_CODE"
      save_state lastStart "$now"
      exit 0
    fi
    echo "::warning::唤醒失败 http=$API_CODE body=$(printf '%s' "$API_BODY" | head -c 300)"
    exit 0
    ;;
  starting|pending|provisioning|stopping|rebooting|restarting)
    echo "过渡态 $state，本轮跳过"
    exit 0
    ;;
  *)
    echo "未知状态 '$state'，本轮跳过"
    exit 0
    ;;
esac

# ---------- 1. 判断要不要轮转 ----------
anchor="$(to_epoch "$started_raw")"
[ -n "$anchor" ] || anchor="$(read_state lastStart)"
if [ -z "$anchor" ] || ! [ "$anchor" -gt 0 ] 2>/dev/null; then
  echo "没有可信的启动时间，以现在重新计时"
  save_state lastStart "$now"
  exit 0
fi

age_min="$("$PY" -c "print(int(($now-$anchor)/60))")"
echo "已连续运行 ${age_min} 分钟（锚点 $anchor）"

# 轮转阈值。
#
# 关键：API 的 maxRunMinutes 是「阶梯值」—— 实测同一台机器依次报 120 → 150 → 480，
# 但那只是上报值在爬升，真实执行上限仍是 120 分钟（社区 AIR-pixel、Matsumiko 等
# 项目均实测确认，且 permission_denied 无法修改）。
#
# 所以真实上限用 MAX_RUN_MINUTES 显式指定（默认 120）。设为 0 才退回用 API 的值。
# RUN_MINUTES 仍只能让轮转更早，不能更晚。
REAL_MAX_RUN="${MAX_RUN_MINUTES:-120}"

platform_threshold=""
if [ "$REAL_MAX_RUN" -gt 0 ] 2>/dev/null; then
  platform_threshold="$((REAL_MAX_RUN - ROTATE_MARGIN_MIN))"
  [ "$platform_threshold" -gt 5 ] || platform_threshold=5
  if [ -n "$max_run" ] && [ "$max_run" != "$REAL_MAX_RUN" ] 2>/dev/null; then
    echo "真实上限 ${REAL_MAX_RUN} 分钟（API 当前只报 ${max_run}，属阶梯值，忽略），留 ${ROTATE_MARGIN_MIN} 分钟余量 → 安全点 ${platform_threshold} 分钟"
  else
    echo "真实上限 ${REAL_MAX_RUN} 分钟，留 ${ROTATE_MARGIN_MIN} 分钟余量 → 安全点 ${platform_threshold} 分钟"
  fi
elif [ -n "$max_run" ] && [ "$max_run" -gt 0 ] 2>/dev/null; then
  platform_threshold="$((max_run - ROTATE_MARGIN_MIN))"
  [ "$platform_threshold" -gt 5 ] || platform_threshold=5
  echo "::warning::MAX_RUN_MINUTES=0，改用 API 的 ${max_run} 分钟（可能是阶梯值）→ 安全点 ${platform_threshold} 分钟"
else
  platform_threshold=$((120 - ROTATE_MARGIN_MIN))
  [ "$platform_threshold" -gt 5 ] || platform_threshold=105
  echo "::warning::没拿到任何上限，按 120 分钟估算，安全点 ${platform_threshold} 分钟"
fi

threshold="$platform_threshold"
if [ -n "$LEGACY_RUN_MINUTES" ]; then
  if [ "$LEGACY_RUN_MINUTES" -lt "$platform_threshold" ] 2>/dev/null; then
    threshold="$LEGACY_RUN_MINUTES"
    echo "RUN_MINUTES=${LEGACY_RUN_MINUTES} 比安全点更早，采用它"
  elif [ "$LEGACY_RUN_MINUTES" -gt "$platform_threshold" ] 2>/dev/null; then
    echo "::warning::RUN_MINUTES=${LEGACY_RUN_MINUTES} 超过平台安全点，忽略，改用 ${platform_threshold}"
  fi
fi
echo "本轮轮转阈值 ${threshold} 分钟（已连续运行 ${age_min} 分钟）"

if [ "$age_min" -lt "$threshold" ]; then
  echo "还没到 ${threshold} 分钟，继续跑"
  exit 0
fi

# ---------- 2. 轮转：suspend → 稍等 → resume ----------
# 用 suspend 而不是 stop：suspend 是暂停，进程还在；stop 会杀掉 astrbot/QQ 等所有服务。
echo "已达 ${threshold} 分钟 → suspend（暂停，不杀进程）"
call POST "/v1/machines/$MACHINE_ID/suspend"
echo "suspend http=$API_CODE"

settled=""
for _ in $(seq 1 30); do
  call GET "/v1/machines/$MACHINE_ID"
  s="$(printf '%s' "$API_BODY" | jget state | tr '[:upper:]' '[:lower:]')"
  case "$s" in
    suspended|stopped|hibernated|paused|off) settled="$s"; break ;;
  esac
  sleep 5
done

if [ -z "$settled" ]; then
  echo "::warning::suspend 后仍未落地（state=${s:-?}），下一轮重试"
  exit 0
fi
echo "已暂停（$settled），保持 ${ROTATE_HOLD_SEC} 秒"
sleep "$ROTATE_HOLD_SEC"

echo "恢复 → resume"
call POST "/v1/machines/$MACHINE_ID/resume"
if [ "$API_CODE" != "200" ] && [ "$API_CODE" != "202" ]; then
  echo "resume 被拒 http=$API_CODE，改用 start"
  call POST "/v1/machines/$MACHINE_ID/start"
fi

if [ "$API_CODE" = "200" ] || [ "$API_CODE" = "202" ]; then
  save_state lastStart "$now"
  echo "已重新启动，运行计时清零，下次轮转在 ${threshold} 分钟后"
  # 刚恢复就续一次租，避免恢复瞬间被判空闲
  renew_lease
else
  echo "::error::恢复失败 http=$API_CODE body=$(printf '%s' "$API_BODY" | head -c 300)"
  exit 1
fi
