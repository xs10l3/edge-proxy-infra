#!/usr/bin/env bash
# Read-only: check the direct outbound connection used by this Caddy deployment.
set -euo pipefail
TASK_SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TASK_CA=${1:-https://acme-v02.api.letsencrypt.org/directory}
TASK_MAX_ATTEMPTS=3

# Check transfer success before parsing. A timeout must not become a JSON error.
# Use the IPv4 path already verified on this IPv4-only server. Ignore curlrc
# and proxy variables: Caddy has no proxy configured in Compose. Fetch a fresh
# response on each attempt so a failed partial body cannot corrupt later JSON.
for ((TASK_ATTEMPT = 1; TASK_ATTEMPT <= TASK_MAX_ATTEMPTS; TASK_ATTEMPT++)); do
  printf 'ACME 出站检查：第 %s/%s 次（IPv4；连接超时 15 秒；单次总时限 30 秒）。\n' \
    "$TASK_ATTEMPT" "$TASK_MAX_ATTEMPTS" >&2
  if TASK_RESPONSE=$(curl -q --noproxy '*' --ipv4 --fail --silent --show-error \
    --connect-timeout 15 --max-time 30 "$TASK_CA"); then
    python3 "$TASK_SCRIPT_DIR/check-config.py" acme <<< "$TASK_RESPONSE"
    if ((TASK_ATTEMPT > 1)); then
      printf '第 %s 次连接通过；前面的失败说明存在间歇性故障，证书签发及后续续期仍需实际验证。\n' \
        "$TASK_ATTEMPT" >&2
    fi
    exit 0
  else
    TASK_STATUS=$?
  fi
  printf 'ACME 出站 HTTPS 请求失败（curl 退出码 %s）：%s\n' "$TASK_STATUS" "$TASK_CA" >&2
  # Retry only transport errors. Do not retry certificate trust errors, HTTP
  # errors, malformed JSON or a missing profile, and never weaken TLS checks.
  case "$TASK_STATUS" in
    6|7|18|28|35|52|55|56)
      if ((TASK_ATTEMPT < TASK_MAX_ATTEMPTS)); then
        printf '2 秒后重试；本次失败响应不会送入 JSON 解析。\n' >&2
        sleep 2
        continue
      fi
      ;;
  esac
  printf '本轮检查未通过，停止迁移。请运行 sudo bash scripts/diagnose-acme.sh 并保留输出；不会跳过检查。\n' >&2
  exit "$TASK_STATUS"
done
