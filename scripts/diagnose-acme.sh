#!/usr/bin/env bash
# Read-only diagnostics. Does not change DNS, routes, firewall, containers, or files.
set -uo pipefail
TASK_FAILURES=0
TASK_CA=https://acme-v02.api.letsencrypt.org/directory

probe() {
  local task_label=$1 task_url=$2
  shift 2
  printf '\n[%s]\n' "$task_label"
  if curl -q --noproxy '*' "$@" --silent --show-error \
    --connect-timeout 8 --max-time 15 --output /dev/null \
    --write-out 'HTTP=%{http_code} remote=%{remote_ip} DNS=%{time_namelookup}s TCP=%{time_connect}s TLS=%{time_appconnect}s total=%{time_total}s\n' \
    "$task_url"; then
    printf '传输成功（HTTP 状态另见上一行）。\n'
  else
    local task_status=$?
    printf '传输失败：curl 退出码 %s。\n' "$task_status"
    TASK_FAILURES=$((TASK_FAILURES + 1))
  fi
}

printf '只读 ACME 出站诊断；不会申请证书或切换服务。\n'
printf '\n[时间与工具]\n'
date -u
curl --version | head -n 1
printf '\n[代理环境变量：仅显示是否存在，不输出地址或凭据]\n'
for TASK_KEY in HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy; do
  if [[ -n ${!TASK_KEY-} ]]; then
    printf '%s=set\n' "$TASK_KEY"
  fi
done
printf '本脚本测试直连，不使用代理或 curlrc。\n'
printf '\n[DNS：ACME IPv4]\n'
getent ahostsv4 acme-v02.api.letsencrypt.org || true
printf '\n[DNS：ACME IPv6；当前服务器无公网 IPv6 时不要求 IPv6 成功]\n'
getent ahostsv6 acme-v02.api.letsencrypt.org || true
printf '\n[默认路由]\n'
ip -4 route show default
ip -6 route show default

probe 'ACME production 默认地址族' "$TASK_CA"
probe 'ACME production IPv4' "$TASK_CA" -4
probe 'ACME production IPv4 / TLS 1.2 对比' "$TASK_CA" -4 --tlsv1.2 --tls-max 1.2
probe 'ACME production IPv4 / TLS 1.3 对比' "$TASK_CA" -4 --tlsv1.3 --tls-max 1.3
probe 'ACME production IPv6（无公网 IPv6 时失败可预期）' "$TASK_CA" -6
probe 'ACME staging IPv4，仅连通性对比' https://acme-staging-v02.api.letsencrypt.org/directory -4
probe 'Ubuntu 网站 IPv4，普通 HTTPS 对比' https://ubuntu.com/ -4

printf '\n[现有 Caddy 容器出站 HTTPS]\n'
if command -v docker >/dev/null && \
   docker inspect classroom-inbox-caddy-1 >/dev/null 2>&1; then
  if docker exec classroom-inbox-caddy-1 \
    wget -q -T 12 -O /dev/null "$TASK_CA"; then
    printf 'Caddy 容器可获取 ACME directory。\n'
  else
    TASK_STATUS=$?
    printf 'Caddy 容器获取失败，退出码 %s。\n' "$TASK_STATUS"
    TASK_FAILURES=$((TASK_FAILURES + 1))
  fi
else
  printf '无法读取现有 Caddy 容器；需要 Docker 权限时用 sudo 运行本脚本。\n'
fi
printf '\n诊断结束，失败探测数=%s（其中 IPv6 可因无路由而失败）。请贴回输出。\n' "$TASK_FAILURES"
printf '请勿仅凭失败计数判断根因；要结合 DNS、TCP、TLS 阶段及宿主机/容器差异。\n'
printf 'TLS 协议对比仅用于定位，不会修改 Caddy 的 TLS 配置。\n'
