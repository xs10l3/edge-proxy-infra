#!/usr/bin/env bash
# Read-only: check the direct outbound connection used by this Caddy deployment.
set -euo pipefail
TASK_SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TASK_CA=${1:-https://acme-v02.api.letsencrypt.org/directory}

# Check transfer success before parsing. A timeout must not become a JSON error.
# Ignore curlrc and proxy variables: Caddy has no proxy configured in Compose.
if TASK_RESPONSE=$(curl -q --noproxy '*' --fail --silent --show-error \
  --connect-timeout 10 --max-time 20 "$TASK_CA"); then
  python3 "$TASK_SCRIPT_DIR/check-config.py" acme <<< "$TASK_RESPONSE"
else
  TASK_STATUS=$?
  printf 'ACME 出站 HTTPS 请求失败（curl 退出码 %s）：%s\n' "$TASK_STATUS" "$TASK_CA" >&2
  printf '未解析失败响应。请运行 sudo bash scripts/diagnose-acme.sh，排查 DNS、IPv4/IPv6、TLS 和容器出站连接。\n' >&2
  exit "$TASK_STATUS"
fi
