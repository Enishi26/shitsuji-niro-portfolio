#!/bin/bash
# LINE Messaging API 通知ヘルパ
# 使い方: source lib/notify.sh && line_push "メッセージ"
# 必要: LINE_CHANNEL_ACCESS_TOKEN, LINE_USER_ID（呼び出し側で export 済み）, jq, curl

line_push() {
  local message="${1:-}"

  if [ -z "${LINE_CHANNEL_ACCESS_TOKEN:-}" ] || [ -z "${LINE_USER_ID:-}" ]; then
    echo "[notify] ERROR: LINE_CHANNEL_ACCESS_TOKEN / LINE_USER_ID が未設定" >&2
    return 1
  fi

  if [ -z "$message" ]; then
    echo "[notify] ERROR: メッセージが空" >&2
    return 1
  fi

  # LINEメッセージ上限5000文字
  if [ ${#message} -gt 5000 ]; then
    message="${message:0:4990}…(略)"
  fi

  if ! command -v jq &>/dev/null; then
    echo "[notify] ERROR: jq が未インストール (apt install -y jq)" >&2
    return 1
  fi

  local payload
  payload=$(jq -n --arg uid "$LINE_USER_ID" --arg text "$message" \
    '{to: $uid, messages: [{type: "text", text: $text}]}')

  local response status body
  response=$(curl -sS -w "\n__STATUS__:%{http_code}" \
    -X POST https://api.line.me/v2/bot/message/push \
    -H "Authorization: Bearer ${LINE_CHANNEL_ACCESS_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "$payload" 2>&1)

  status=$(echo "$response" | grep "__STATUS__:" | cut -d: -f2)
  body=$(echo "$response" | grep -v "__STATUS__:")

  if [ "$status" = "200" ]; then
    return 0
  else
    echo "[notify] ERROR: HTTP ${status:-NO_RESPONSE}" >&2
    echo "[notify] Body: $body" >&2
    return 1
  fi
}
