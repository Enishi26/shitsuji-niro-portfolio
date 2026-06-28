#!/bin/bash
# ============================================================
# 月次セキュリティチェック（read-only / 副作用なし）
#   - fail2ban BAN状況
#   - UFWルール
#   - SSHログイン失敗数（24時間）
#   - ディスク・メモリ使用率
# 結果を整形して LINE Messaging API で送信
#
# 実行  : bash /opt/n8n-maintenance/01-security-check.sh
# cron  : 0 7 1 * * /opt/n8n-maintenance/01-security-check.sh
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

# 必須変数チェック
: "${LINE_CHANNEL_ACCESS_TOKEN:?LINE_CHANNEL_ACCESS_TOKEN が未設定}"
: "${LINE_USER_ID:?LINE_USER_ID が未設定}"

# ライブラリ
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/notify.sh"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [security-check] $*" | tee -a "$LOG_FILE"
}

log "=== セキュリティチェック開始 ==="

# ---------- 1. fail2ban ----------
f2b_status=""
f2b_total=0
f2b_lines=""

if command -v fail2ban-client &>/dev/null && systemctl is-active --quiet fail2ban 2>/dev/null; then
  f2b_status="✅ 稼働中"
  jails_raw=$(fail2ban-client status 2>/dev/null | awk -F: '/Jail list/{gsub(/,/," ",$2); print $2}')
  for jail in $jails_raw; do
    jail=$(echo "$jail" | xargs)
    [ -z "$jail" ] && continue
    banned=$(fail2ban-client status "$jail" 2>/dev/null | awk -F: '/Currently banned/{gsub(/[^0-9]/,"",$2); print $2}')
    banned=${banned:-0}
    f2b_total=$((f2b_total + banned))
    f2b_lines="${f2b_lines}  ・${jail}: 現在BAN中 ${banned}件"$'\n'
  done
  [ -z "$f2b_lines" ] && f2b_lines="  ・jail未設定"$'\n'
else
  f2b_status="❌ 停止中 or 未導入"
  f2b_lines="  ・fail2banが動いていません（要対応）"$'\n'
fi
log "fail2ban: $f2b_status / total banned: $f2b_total"

# ---------- 2. UFW ----------
ufw_state=""
ufw_allow="未設定"

if command -v ufw &>/dev/null; then
  if ufw status 2>/dev/null | head -1 | grep -qi "active"; then
    ufw_state="✅ 有効"
    ufw_allow=$(ufw status 2>/dev/null | awk '/ALLOW/ {print $1}' | sort -u | paste -sd "/" -)
    ufw_allow="${ufw_allow:-なし}"
  else
    ufw_state="⚠️ 無効"
  fi
else
  ufw_state="❌ 未インストール"
fi
log "UFW: $ufw_state / allow: $ufw_allow"

# ---------- 3. SSHログイン失敗 (24h) ----------
ssh_fail=0
if command -v journalctl &>/dev/null; then
  ssh_fail=$(journalctl --since "24 hours ago" --no-pager _SYSTEMD_UNIT=ssh.service _SYSTEMD_UNIT=sshd.service 2>/dev/null | grep -c "Failed password" || true)
fi
if [ "$ssh_fail" = "0" ] && [ -r /var/log/auth.log ]; then
  ssh_fail=$(awk -v cutoff="$(date -d '24 hours ago' '+%s' 2>/dev/null)" '
    /Failed password/ {
      cmd = "date -d \""$1" "$2" "$3"\" +%s 2>/dev/null"
      cmd | getline ts
      close(cmd)
      if (ts >= cutoff) c++
    } END { print c+0 }
  ' /var/log/auth.log 2>/dev/null || echo 0)
fi
ssh_fail=${ssh_fail:-0}
log "SSH failed logins (24h): $ssh_fail"

# ---------- 4. ディスク・メモリ ----------
disk_pct=$(df / | awk 'NR==2 {gsub("%",""); print $5}')
disk_used=$(df -h / | awk 'NR==2 {print $3}')
disk_total=$(df -h / | awk 'NR==2 {print $2}')

mem_total_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
mem_avail_kb=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
mem_used_kb=$((mem_total_kb - mem_avail_kb))
mem_pct=$((mem_used_kb * 100 / mem_total_kb))
mem_used_h=$(awk -v k="$mem_used_kb" 'BEGIN {printf "%.1fG", k/1024/1024}')
mem_total_h=$(awk -v k="$mem_total_kb" 'BEGIN {printf "%.1fG", k/1024/1024}')
log "Disk: ${disk_pct}% / Memory: ${mem_pct}%"

# ---------- しきい値判定 ----------
emoji_for() {
  local val=$1 warn=$2 crit=$3
  if [ "$val" -ge "$crit" ]; then echo "🚨"
  elif [ "$val" -ge "$warn" ]; then echo "⚠️"
  else echo "✅"
  fi
}

disk_emoji=$(emoji_for "$disk_pct" 80 90)
mem_emoji=$(emoji_for "$mem_pct" 80 90)
ssh_emoji=$(emoji_for "$ssh_fail" 50 200)

# ---------- 総合判定 ----------
overall="✅ 全体OK"
if [ "$disk_pct" -ge 90 ] || [ "$mem_pct" -ge 90 ] || [ "$ssh_fail" -ge 200 ] \
   || [[ "$f2b_status" == "❌"* ]] || [[ "$ufw_state" == "⚠️"* ]] || [[ "$ufw_state" == "❌"* ]]; then
  overall="🚨 要対応の項目あり"
elif [ "$disk_pct" -ge 80 ] || [ "$mem_pct" -ge 80 ] || [ "$ssh_fail" -ge 50 ]; then
  overall="⚠️ 注意項目あり"
fi

# ---------- レポート ----------
REPORT="🛡️ 月次セキュリティレポート
📅 $(date '+%Y年%m月%d日 %H:%M')
━━━━━━━━━━━━━━━━

【🚫 不正アクセス防止 (fail2ban)】
${f2b_status}
これまでBANしたIP合計: ${f2b_total}件
${f2b_lines}
【🔥 ファイアウォール (UFW)】
${ufw_state}
許可ポート: ${ufw_allow}

【🔐 SSHログイン失敗 (24時間)】
${ssh_emoji} ${ssh_fail}件

【💾 ディスク使用率】
${disk_emoji} ${disk_pct}% (${disk_used}/${disk_total})

【🧠 メモリ使用率】
${mem_emoji} ${mem_pct}% (${mem_used_h}/${mem_total_h})

━━━━━━━━━━━━━━━━
${overall}"

echo "$REPORT"
log "レポート生成完了"

# ---------- LINE送信 ----------
if line_push "$REPORT"; then
  log "✅ LINE通知送信成功"
  exit 0
else
  log "❌ LINE通知送信失敗"
  exit 1
fi
