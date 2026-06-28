#!/bin/bash
# ============================================================
# 5分ごとのヘルスチェック・自動修復
#   - n8nコンテナ稼働
#   - HTTP応答 (/healthz)
#   - メモリ使用率
#   - ディスク使用率
#   - SSH攻撃急増
# 異常検知時はLINE通知＋条件を満たせば自動修復
#
# 実行  : bash /opt/n8n-maintenance/02-health-check.sh
# cron  : */5 * * * * /opt/n8n-maintenance/02-health-check.sh
# 環境  : Ubuntu 24.04 / root実行想定
# ============================================================

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# .env 読み込み
if [ ! -f "$SCRIPT_DIR/.env" ]; then
  echo "[ERROR] $SCRIPT_DIR/.env が見つからない" >&2
  exit 1
fi
set -a
# shellcheck disable=SC1091
source "$SCRIPT_DIR/.env"
set +a

LOG_FILE="${LOG_FILE:-/var/log/n8n-maintenance.log}"
STATE_DIR="/var/lib/n8n-maintenance"
mkdir -p "$STATE_DIR"

# 必須変数チェック
: "${LINE_CHANNEL_ACCESS_TOKEN:?LINE_CHANNEL_ACCESS_TOKEN が未設定}"
: "${LINE_USER_ID:?LINE_USER_ID が未設定}"

# n8n設定
N8N_CONTAINER="${N8N_CONTAINER:-n8n}"
N8N_HEALTH_URL="${N8N_HEALTH_URL:-https://n8n.example.com/healthz}"

# しきい値・タイミング
MEM_CRIT=90
DISK_CRIT=90
SSH_WARN=50
HTTP_TIMEOUT=5
CONSECUTIVE=2          # 連続検知N回で修復発動
REPAIR_COOLDOWN=3600   # 修復は1時間に1回まで
REPAIR_FAIL_MAX=3      # 連続失敗3回で自動修復停止
ALERT_COOLDOWN=3600    # 同一alertは1時間以内再送しない
WAIT_EXEC_MAX=30       # 修復前のworkflow待機 最大秒

# ライブラリ
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/notify.sh"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [health-check] $*" | tee -a "$LOG_FILE"
}

# ============================================================
# 状態管理（/var/lib/n8n-maintenance/ 配下のファイル）
# ============================================================
state_file()  { echo "$STATE_DIR/$1"; }
state_get()   { local f; f=$(state_file "$1"); [ -f "$f" ] && cat "$f" || echo "0"; }
state_set()   { echo "$2" > "$(state_file "$1")"; }
state_inc()   { local c; c=$(state_get "$1"); state_set "$1" $((c + 1)); }
state_clear() { rm -f "$(state_file "$1")"; }
state_touch() { touch "$(state_file "$1")"; }
state_age() {
  local f
  f=$(state_file "$1")
  if [ -f "$f" ]; then echo $(( $(date +%s) - $(stat -c %Y "$f") ))
  else echo 999999
  fi
}

# ============================================================
# 通知
# ============================================================
# alert <key> <message> : 同一keyは ALERT_COOLDOWN 秒以内なら抑制
alert() {
  local key=$1 msg=$2
  local age
  age=$(state_age "alert-${key}.last")
  if [ "$age" -lt "$ALERT_COOLDOWN" ]; then
    log "alert抑制 (${key} / ${age}秒前に送信済み)"
    return 0
  fi
  if line_push "$msg"; then
    state_touch "alert-${key}.last"
    state_set "alert-${key}.active" "1"
    log "✅ アラート送信: $key"
  else
    log "❌ アラート送信失敗: $key"
  fi
}

# recovery <key> <message> : 直前にalertが発火していた場合のみ復旧通知
recovery() {
  local key=$1 msg=$2
  if [ "$(state_get "alert-${key}.active")" != "1" ]; then
    return 0
  fi
  if line_push "$msg"; then
    state_clear "alert-${key}.active"
    state_clear "alert-${key}.last"
    log "✅ 復旧通知送信: $key"
  fi
}

# ============================================================
# 修復ガード（cooldown / fail-max）
# ============================================================
repair_guard() {
  local key=$1
  local fails
  fails=$(state_get "repair-${key}.fail")
  if [ "$fails" -ge "$REPAIR_FAIL_MAX" ]; then
    alert "repair-${key}-stop" "🚨 自動修復停止
[${key}] の修復が ${fails}回連続失敗しました。
これ以上の自動修復を停止します。

▼手動対応
ssh n8n.example.com
docker ps
docker logs n8n --tail 100

▼修復再開（手動でOK確認後）
rm /var/lib/n8n-maintenance/repair-${key}.fail"
    return 1
  fi
  local age
  age=$(state_age "repair-${key}.last")
  if [ "$age" -lt "$REPAIR_COOLDOWN" ]; then
    log "repair抑制 (${key} / ${age}秒前に修復実施済み・cooldown中)"
    return 1
  fi
  return 0
}

repair_success() {
  state_touch "repair-$1.last"
  state_clear "repair-$1.fail"
}
repair_failure() {
  state_touch "repair-$1.last"
  state_inc "repair-$1.fail"
}

# ============================================================
# 修復前: 実行中ワークフロー終了待ち（最大30秒）
# ============================================================
wait_for_executions() {
  if [ -z "${N8N_API_KEY:-}" ] || [ -z "${N8N_BASE_URL:-}" ]; then
    log "N8N API設定なし → workflow待機スキップ"
    return 0
  fi
  local waited=0 running
  while [ "$waited" -lt "$WAIT_EXEC_MAX" ]; do
    running=$(curl -fsS --max-time 3 \
      -H "X-N8N-API-KEY: $N8N_API_KEY" \
      "$N8N_BASE_URL/api/v1/executions?status=running&limit=1" 2>/dev/null \
      | jq -r '.data | length' 2>/dev/null || echo "")
    if [ -z "$running" ] || [ "$running" = "0" ]; then
      [ "$waited" -gt 0 ] && log "実行中workflow完了 (${waited}秒待機)"
      return 0
    fi
    log "実行中workflow ${running}件 → 待機 (${waited}/${WAIT_EXEC_MAX}秒)"
    sleep 5
    waited=$((waited + 5))
  done
  log "${WAIT_EXEC_MAX}秒経過 → 強制修復実行"
  return 0
}

# ============================================================
# チェック1: コンテナ稼働
#   完全停止は業務影響大 → 即時修復（連続2回ルール適用しない）
# ============================================================
check_container() {
  local key="container"
  local status
  status=$(docker inspect -f '{{.State.Status}}' "$N8N_CONTAINER" 2>/dev/null || echo "missing")

  if [ "$status" = "running" ]; then
    state_clear "alert-${key}.cnt"
    recovery "$key" "✅ 復旧: n8nコンテナ
状態: running
時刻: $(date '+%Y-%m-%d %H:%M')"
    return 0
  fi

  log "🚨 コンテナ異常 status=${status}"
  alert "$key" "🚨 n8nコンテナ停止
状態: ${status}
原因: docker inspect で running 以外
時刻: $(date '+%Y-%m-%d %H:%M')

これから自動修復を試みます。"

  if ! repair_guard "$key"; then return 1; fi

  log "→ docker start $N8N_CONTAINER"
  if docker start "$N8N_CONTAINER" >/dev/null 2>&1; then
    sleep 10
    local new
    new=$(docker inspect -f '{{.State.Status}}' "$N8N_CONTAINER" 2>/dev/null || echo "missing")
    if [ "$new" = "running" ]; then
      repair_success "$key"
      line_push "🔧 自動修復成功
n8nコンテナを起動しました。
状態: ${new}
時刻: $(date '+%Y-%m-%d %H:%M')"
    else
      repair_failure "$key"
      line_push "❌ 自動修復失敗
docker start 後も状態: ${new}
ssh n8n.example.com → docker logs n8n --tail 100"
    fi
  else
    repair_failure "$key"
    line_push "❌ 自動修復失敗
docker start コマンドが失敗しました。"
  fi
  return 1
}

# ============================================================
# チェック2: HTTP応答 (/healthz)
# ============================================================
check_http() {
  local key="http"
  if curl -fsS --max-time "$HTTP_TIMEOUT" "$N8N_HEALTH_URL" >/dev/null 2>&1; then
    state_clear "alert-${key}.cnt"
    recovery "$key" "✅ 復旧: n8n HTTP応答
URL: ${N8N_HEALTH_URL}
時刻: $(date '+%Y-%m-%d %H:%M')"
    return 0
  fi

  state_inc "alert-${key}.cnt"
  local cnt; cnt=$(state_get "alert-${key}.cnt")
  log "🚨 HTTP応答なし cnt=${cnt}"

  alert "$key" "🚨 n8n HTTP応答なし
URL: ${N8N_HEALTH_URL}
連続検知: ${cnt}回
原因候補:
・n8nプロセスがハング
・メモリ不足でリクエスト処理不能
・nginx/Cloudflare側の問題
時刻: $(date '+%Y-%m-%d %H:%M')"

  [ "$cnt" -lt "$CONSECUTIVE" ] && return 1
  if ! repair_guard "$key"; then return 1; fi

  wait_for_executions
  log "→ docker restart $N8N_CONTAINER"
  if docker restart "$N8N_CONTAINER" >/dev/null 2>&1; then
    sleep 15
    if curl -fsS --max-time "$HTTP_TIMEOUT" "$N8N_HEALTH_URL" >/dev/null 2>&1; then
      repair_success "$key"
      state_clear "alert-${key}.cnt"
      line_push "🔧 自動修復成功
n8n再起動でHTTP応答が回復しました。
時刻: $(date '+%Y-%m-%d %H:%M')"
    else
      repair_failure "$key"
      line_push "❌ 自動修復失敗
再起動後もHTTP応答なし。
ssh n8n.example.com → docker logs n8n --tail 100"
    fi
  else
    repair_failure "$key"
    line_push "❌ 自動修復失敗
docker restart コマンドが失敗しました。"
  fi
  return 1
}

# ============================================================
# チェック3: メモリ使用率
# ============================================================
check_memory() {
  local key="memory"
  local total avail used pct
  total=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
  avail=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
  used=$((total - avail))
  pct=$((used * 100 / total))

  if [ "$pct" -lt "$MEM_CRIT" ]; then
    state_clear "alert-${key}.cnt"
    recovery "$key" "✅ 復旧: メモリ使用率
現在: ${pct}%
時刻: $(date '+%Y-%m-%d %H:%M')"
    return 0
  fi

  state_inc "alert-${key}.cnt"
  local cnt; cnt=$(state_get "alert-${key}.cnt")
  log "🚨 メモリ ${pct}% cnt=${cnt}"

  alert "$key" "🚨 メモリ使用率高
現在: ${pct}%
しきい値: ${MEM_CRIT}%
連続検知: ${cnt}回
原因候補:
・n8nワークフローがメモリリーク
・他プロセスの暴走
時刻: $(date '+%Y-%m-%d %H:%M')"

  [ "$cnt" -lt "$CONSECUTIVE" ] && return 1
  if ! repair_guard "$key"; then return 1; fi

  wait_for_executions
  log "→ docker restart $N8N_CONTAINER (メモリ解放目的)"
  if docker restart "$N8N_CONTAINER" >/dev/null 2>&1; then
    sleep 15
    local new_avail new_used new_pct
    new_avail=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
    new_used=$((total - new_avail))
    new_pct=$((new_used * 100 / total))
    if [ "$new_pct" -lt "$MEM_CRIT" ]; then
      repair_success "$key"
      state_clear "alert-${key}.cnt"
      line_push "🔧 自動修復成功
n8n再起動でメモリ解放: ${pct}% → ${new_pct}%
時刻: $(date '+%Y-%m-%d %H:%M')"
    else
      repair_failure "$key"
      line_push "❌ 自動修復失敗
再起動後もメモリ高: ${new_pct}%
ssh n8n.example.com → top"
    fi
  else
    repair_failure "$key"
  fi
  return 1
}

# ============================================================
# チェック4: ディスク使用率
# ============================================================
check_disk() {
  local key="disk"
  local pct
  pct=$(df / | awk 'NR==2 {gsub("%",""); print $5}')

  if [ "$pct" -lt "$DISK_CRIT" ]; then
    state_clear "alert-${key}.cnt"
    recovery "$key" "✅ 復旧: ディスク使用率
現在: ${pct}%
時刻: $(date '+%Y-%m-%d %H:%M')"
    return 0
  fi

  state_inc "alert-${key}.cnt"
  local cnt; cnt=$(state_get "alert-${key}.cnt")
  log "🚨 ディスク ${pct}% cnt=${cnt}"

  alert "$key" "🚨 ディスク使用率高
現在: ${pct}%
しきい値: ${DISK_CRIT}%
連続検知: ${cnt}回
原因候補:
・dockerログ肥大
・journalログ肥大
時刻: $(date '+%Y-%m-%d %H:%M')"

  [ "$cnt" -lt "$CONSECUTIVE" ] && return 1
  if ! repair_guard "$key"; then return 1; fi

  log "→ ディスク掃除 (docker logs切詰 + journal vacuum)"
  local logfile
  logfile=$(docker inspect -f '{{.LogPath}}' "$N8N_CONTAINER" 2>/dev/null || echo "")
  if [ -n "$logfile" ] && [ -f "$logfile" ]; then
    : > "$logfile"
    log "  - docker log truncated: $logfile"
  fi
  journalctl --vacuum-time=7d >/dev/null 2>&1 || true
  log "  - journalctl --vacuum-time=7d 実行"
  sleep 5
  local new_pct
  new_pct=$(df / | awk 'NR==2 {gsub("%",""); print $5}')
  if [ "$new_pct" -lt "$DISK_CRIT" ]; then
    repair_success "$key"
    state_clear "alert-${key}.cnt"
    line_push "🔧 自動修復成功
ディスク掃除完了: ${pct}% → ${new_pct}%
時刻: $(date '+%Y-%m-%d %H:%M')"
  else
    repair_failure "$key"
    line_push "❌ 自動修復失敗
掃除後もディスク高: ${new_pct}%
ssh n8n.example.com → df -h && du -sh /var/* | sort -h"
  fi
  return 1
}

# ============================================================
# チェック5: SSH攻撃急増（自動修復なし／fail2banに任せる）
# ============================================================
check_ssh_attack() {
  local key="ssh-attack"
  local fail
  fail=$(journalctl --since "1 hour ago" --no-pager _SYSTEMD_UNIT=ssh.service _SYSTEMD_UNIT=sshd.service 2>/dev/null | grep -c "Failed password" || true)
  fail=${fail:-0}

  if [ "$fail" -lt "$SSH_WARN" ]; then
    return 0
  fi

  log "⚠️ SSH攻撃 ${fail}件/h"
  local f2b="停止中"
  systemctl is-active --quiet fail2ban 2>/dev/null && f2b="稼働中"
  local banned=0
  if [ "$f2b" = "稼働中" ]; then
    banned=$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/{gsub(/[^0-9]/,"",$2); print $2}')
    banned=${banned:-0}
  fi

  alert "$key" "⚠️ SSH攻撃急増
過去1時間: ${fail}件
fail2ban: ${f2b} (BAN中: ${banned}件)
※ 自動修復はせず、fail2banに任せます。
時刻: $(date '+%Y-%m-%d %H:%M')"
  return 1
}

# ============================================================
# main
# ============================================================
log "=== ヘルスチェック開始 ==="
check_container  || true
check_http       || true
check_memory     || true
check_disk       || true
check_ssh_attack || true
log "=== ヘルスチェック終了 ==="
exit 0
