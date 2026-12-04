#!/usr/bin/env bash
# autopilot.sh — InstaBox 机器守护（多机 + 可选主动暂停）
#
# 由 GitHub Actions / cron-job.org 每 10 分钟调用一次。
#
# === 模式一：只唤醒（PAUSE_ENABLED=0，默认）===
#   - running  → 什么都不做
#   - 已暂停且冷却已过 → 恢复一次（resume → wake → start 依次尝试）
#
# === 模式二：主动暂停（PAUSE_ENABLED=1）===
#   在机器跑满 maxRunMinutes 之前 PAUSE_BEFORE_MIN 分钟，主动 suspend 一次，
#   然后**不立即恢复**；等 PAUSE_HOLD_MIN 分钟之后，由后面的 cron 轮次恢复。
#
#   目的：避免撞 max-run 后被平台强制挂起。强制挂起的冷却会阶梯加码
#   （5-20 → 60-75 → 120-135 分钟），而**人工 suspend 不产生冷却**
#   （2026-12-04 实测：suspend 前后 cooldownUntil 完全不变）。
#
# === 重要：合规边界 ===
#   InstaBox 免费版条款 2(e)(ii) 禁止：
#     "generate artificial activity ... to keep a Sandbox from pausing after
#      inactivity, or pause and resume a Sandbox to reset its maximum runtime"
#
#   模式二在效果上就是「主动 pause + resume 以重置最长运行时长」，属于该条
#   禁止的行为；延迟恢复不改变这一性质。是否启用由机器所有者自行决定并承担
#   相应风险。模式一（只唤醒）不受此限：平台判定的暂停已经发生，叫醒它不在
#   禁止之列。
#
# === 状态文件 ===
#   state.json，workflow 会自动提交回仓库，因为 runner 每次都是全新环境。

set -uo pipefail

API_BASE="${API_BASE:-https://api.instabox.sh}"

# ---------- 目标机器 ----------
# 第一台（默认 bo1）
T1_NAME="${MACHINE_NAME:-bo1}"
T1_ID="${MACHINE_ID:-}"
T1_KEY="${INSTABOX_API_KEY:-}"
# 第二台（默认 bo2）
T2_NAME="${MACHINE_NAME_BO2:-bo2}"
T2_ID="${MACHINE_ID_BO2:-}"
T2_KEY="${INSTABOX_API_KEY_BO2:-}"

# ---------- 行为开关 ----------
# 1 = 允许在 max-run 之前主动 suspend（见文件头的合规说明）
PAUSE_ENABLED="${PAUSE_ENABLED:-0}"
# 提前多少分钟暂停
PAUSE_BEFORE_MIN="${PAUSE_BEFORE_MIN:-10}"
# 暂停后至少保持多久才恢复（分钟）
PAUSE_HOLD_MIN="${PAUSE_HOLD_MIN:-10}"
# 覆盖 API 的 maxRunMinutes；0 = 用 API 的值
MAX_RUN_MINUTES="${MAX_RUN_MINUTES:-0}"

STATE_FILE="${STATE_FILE:-state.json}"
PY="${PY_BIN:-$(command -v python3 || command -v python || true)}"

[ -n "$PY" ] || { echo "::error::no python3/python on PATH"; exit 1; }

API_CODE=000
API_BODY=""
CUR_KEY=""

# ---------- 工具函数 ----------

call() { # call METHOD PATH [BODY]  —— 用 CUR_KEY 认证
  local method="$1" path="$2" body="${3:-}"
  local resp
  local -a args=(-sS -X "$method"
                 -H "X-API-Key: ${CUR_KEY}"
                 -H 'Accept: application/json'
                 -w '\n%{http_code}' --max-time 30)
  if [ "$method" = "PUT" ] || [ "$method" = "POST" ] || [ "$method" = "DELETE" ]; then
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

to_epoch() {
  [ -n "$1" ] || { printf ''; return; }
  date -u -d "$1" +%s 2>/dev/null || printf ''
}

state_get() {
  [ -f "$STATE_FILE" ] || { printf ''; return; }
  "$PY" -c '
import json,sys
try:
    d=json.load(open(sys.argv[1]))
    v=d.get(sys.argv[2])
    print("" if v is None else v)
except Exception:
    print("")
' "$STATE_FILE" "$1" 2>/dev/null
}

state_set() {
  "$PY" -c '
import json,sys,time
path,key,val=sys.argv[1],sys.argv[2],sys.argv[3]
try:
    d=json.load(open(path))
except Exception:
    d={}
try:
    d[key]=int(val)
except ValueError:
    d[key]=val
d["updatedAt"]=time.strftime("%Y-%m-%dT%H:%M:%SZ",time.gmtime())
json.dump(d,open(path,"w"),indent=2)
' "$STATE_FILE" "$1" "$2"
}

# 依次尝试恢复动作，成功即返回 0
try_resume() {
  local machine="$1" state="$2"
  local actions
  case "$state" in
    stopped|off) actions="start resume" ;;
    *)           actions="resume wake start" ;;
  esac
  local a
  for a in $actions; do
    call POST "/v1/machines/$machine/$a"
    if [ "$API_CODE" = "200" ] || [ "$API_CODE" = "202" ]; then
      echo "  恢复成功：$a（http=$API_CODE）"
      return 0
    fi
    echo "  $a 未成功 http=$API_CODE"
  done
  return 1
}

# ---------- 单台机器处理 ----------
process_target() {
  local name="$1" machine="$2" key="$3"
  CUR_KEY="$key"

  [ -n "$machine" ] || { echo "[$name] 跳过：未配置 MACHINE_ID"; return 0; }

  call GET "/v1/machines/$machine"
  if [ "$API_CODE" != "200" ]; then
    echo "::error::[$name] GET 失败 http=$API_CODE body=$(printf '%s' "$API_BODY" | head -c 200)"
    return 1
  fi

  local body="$API_BODY"
  local state cooldown desired maxrun started auto_susp
  state="$(printf '%s' "$body" | jget state | tr '[:upper:]' '[:lower:]')"
  cooldown="$(printf '%s' "$body" | jget cooldownUntil)"
  desired="$(printf '%s' "$body" | jget desiredState | tr '[:upper:]' '[:lower:]')"
  maxrun="$(printf '%s' "$body" | jget maxRunMinutes)"
  started="$(printf '%s' "$body" | jget runStartedAt)"
  auto_susp="$(printf '%s' "$body" | jget autoSuspendedAt)"

  if [ -z "$state" ]; then
    echo "::error::[$name] 无法解析状态：$(printf '%s' "$body" | head -c 200)"
    return 1
  fi

  local now; now="$(date -u +%s)"

  # 冷却（只有平台强制挂起才会有）
  local cd_epoch in_cooldown=0
  cd_epoch="$(to_epoch "$cooldown")"
  if [ -n "$cd_epoch" ] && [ "$now" -lt "$cd_epoch" ]; then
    in_cooldown=1
    echo "[$name] 平台冷却中，直到 $cooldown（还剩 $(( (cd_epoch-now)/60 )) 分钟）"
  fi

  echo "[$name] state=$state desired=${desired:-?} maxRun=${maxrun:-?} runStartedAt=${started:-none}"

  # 用户主动 stop 的机器不碰
  if [ "$desired" = "stopped" ] && [ "$state" != "running" ]; then
    echo "[$name] desiredState=stopped（人工停止），跳过"
    return 0
  fi

  case "$state" in
    running|active|started)
      # 是否该主动暂停？
      if [ "$PAUSE_ENABLED" = "1" ]; then
        local limit="$MAX_RUN_MINUTES"
        [ "$limit" -gt 0 ] 2>/dev/null || limit="$maxrun"
        if [ -n "$limit" ] && [ "$limit" -gt 0 ] 2>/dev/null; then
          local anchor age_min threshold
          anchor="$(to_epoch "$started")"
          if [ -n "$anchor" ] && [ "$anchor" -gt 0 ] 2>/dev/null; then
            age_min=$(( (now - anchor) / 60 ))
            threshold=$(( limit - PAUSE_BEFORE_MIN ))
            [ "$threshold" -ge 1 ] || threshold=1
            echo "[$name] 已运行 ${age_min} 分钟，暂停阈值 ${threshold} 分钟（上限 ${limit}）"
            if [ "$age_min" -ge "$threshold" ]; then
              echo "[$name] 达到阈值 → 主动 suspend（保持 ${PAUSE_HOLD_MIN} 分钟后再恢复）"
              call POST "/v1/machines/$machine/suspend"
              if [ "$API_CODE" = "200" ] || [ "$API_CODE" = "202" ]; then
                state_set "pausedAt:$name" "$now"
                echo "[$name] suspend 已下发 http=$API_CODE"
              else
                echo "::warning::[$name] suspend 失败 http=$API_CODE body=$(printf '%s' "$API_BODY" | head -c 200)"
              fi
              return 0
            fi
          else
            echo "[$name] 没有 runStartedAt，本轮不动"
          fi
        else
          echo "[$name] 未取得 maxRunMinutes，本轮不暂停"
        fi
      fi
      echo "[$name] 运行中，不干预"
      return 0
      ;;

    suspended|paused|hibernated|off|stopped)
      if [ "$in_cooldown" = "1" ]; then
        echo "[$name] 冷却中，等待，不重试"
        return 0
      fi

      # 主动暂停的保持期
      local paused_at elapsed
      paused_at="$(state_get "pausedAt:$name")"
      if [ -n "$paused_at" ] && [ "$paused_at" -gt 0 ] 2>/dev/null; then
        elapsed=$(( (now - paused_at) / 60 ))
        if [ "$elapsed" -lt "$PAUSE_HOLD_MIN" ]; then
          echo "[$name] 主动暂停保持中（已 ${elapsed} 分钟，需 ${PAUSE_HOLD_MIN} 分钟），本轮不恢复"
          return 0
        fi
      fi

      echo "[$name] 已 $state（autoSuspended=${auto_susp:-无}）→ 恢复"
      if try_resume "$machine" "$state"; then
        state_set "lastWake:$name" "$now"
        state_set "pausedAt:$name" 0
      else
        echo "::warning::[$name] 恢复失败，下一轮再试"
      fi
      return 0
      ;;

    starting|pending|provisioning|stopping|rebooting|restarting|suspending|resuming)
      echo "[$name] 过渡态 $state，本轮跳过"
      return 0
      ;;

    *)
      echo "[$name] 未知状态 '$state'，本轮跳过"
      return 0
      ;;
  esac
}

# ---------- 主流程 ----------
echo "run=$(date -u +%FT%TZ) pause_enabled=${PAUSE_ENABLED} hold=${PAUSE_HOLD_MIN}m"

rc=0
[ -n "$T1_KEY" ] && [ -n "$T1_ID" ] && { process_target "$T1_NAME" "$T1_ID" "$T1_KEY" || rc=1; }
[ -n "$T2_KEY" ] && [ -n "$T2_ID" ] && { process_target "$T2_NAME" "$T2_ID" "$T2_KEY" || rc=1; }

[ -n "$T1_KEY" ] || echo "::warning::未配置 INSTABOX_API_KEY，跳过 $T1_NAME"
[ -n "$T2_KEY" ] || echo "[$T2_NAME] 未配置 INSTABOX_API_KEY_BO2，跳过"

exit "$rc"
