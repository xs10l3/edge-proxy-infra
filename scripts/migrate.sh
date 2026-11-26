#!/usr/bin/env bash
# Run on the inspected Ubuntu server. No builds, pulls, removals, or volume resets.
set -Eeuo pipefail
umask 077

TASK_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TASK_APP=/opt/classroom-inbox
TASK_CANDIDATE=$TASK_APP/compose.http.edge-candidate.yaml
TASK_STATE=$TASK_ROOT/.migration-state
TASK_PUBLIC_IP=113.44.1.240
TASK_CA=https://acme-v02.api.letsencrypt.org/directory
TASK_BACKUP=
TASK_MODE=${1:-}

die() { printf '%s\n' "$*" >&2; exit 1; }
on_error() {
  local task_status=$?
  trap - ERR
  printf '步骤失败（退出码 %s）。备份：%s。\n' "$task_status" "${TASK_BACKUP:-尚未创建}" >&2
  if [[ $TASK_MODE == verify ]]; then
    printf '本次只读验证未通过，服务保持运行；请根据 Caddy 日志定位，不因验证失败自动回滚。\n' >&2
  elif [[ -n $TASK_BACKUP && -f $TASK_BACKUP/DEPLOY_STARTED ]]; then
    printf '已进入服务切换阶段；请保留报错，核查运行状态并按 README 决定回滚。\n' >&2
  else
    printf '尚未进入服务切换阶段，无需回滚服务。修复失败项后再继续。\n' >&2
  fi
  exit "$task_status"
}
trap on_error ERR
[[ $EUID -eq 0 ]] || die '请用 sudo bash scripts/migrate.sh 执行。'
[[ $(uname -s) == Linux ]] || die '此脚本只用于目标 Ubuntu 服务器。'
for task_command in docker python3 curl tar ss timedatectl; do
  command -v "$task_command" >/dev/null || die "缺少命令：${task_command}；脚本不会安装软件。"
done
docker compose version >/dev/null

app_compose() {
  env COMPOSE_PROFILES= docker compose --project-directory "$TASK_APP" \
    --env-file "$TASK_APP/.env" -p classroom-inbox -f "$TASK_APP/compose.http.yaml" "$@"
}
edge_compose() {
  env COMPOSE_PROFILES= docker compose --project-directory "$TASK_ROOT" \
    --env-file "$TASK_ROOT/.env" -p edge-proxy -f "$TASK_ROOT/compose.yaml" "$@"
}
load_state() {
  [[ -f $TASK_STATE ]] || die '尚未完成 prepare。'
  TASK_BACKUP=$(cat "$TASK_STATE")
  [[ $TASK_BACKUP == /var/backups/edge-proxy-infra/* && -d $TASK_BACKUP ]] || die '备份路径不正确。'
  [[ -f $TASK_BACKUP/READY ]] || die 'prepare 未完成，请先检查错误。'
}
check_tags() {
  [[ $(docker image inspect classroom-inbox-app --format '{{.Id}}') == "$(cat "$TASK_BACKUP/app-image-id")" ]] \
    || die '本地应用镜像标签已变化；停止操作以避免部署其他应用版本。'
}
check_free_ports() {
  [[ -z $(ss -H -lnt '( sport = :443 or sport = :8080 )') ]] || die '443 或 8080 已被占用。'
}
database_backup() {
  local task_phase=$1 task_db
  task_db=$(docker exec classroom-inbox-app-1 bun scripts/backup.ts)
  [[ $task_db == /app/.data/backups/*.sqlite && $task_db != *$'\n'* ]] || die '数据库备份脚本返回了非预期路径。'
  docker cp "classroom-inbox-app-1:$task_db" "$TASK_BACKUP/database-$task_phase.sqlite"
}
snapshot_caddy_volumes() {
  local task_volume task_mount
  for task_volume in classroom-inbox_caddy_data classroom-inbox_caddy_config; do
    [[ $(docker volume inspect "$task_volume" --format '{{.Driver}}') == local ]] || die 'Caddy 卷不是 local 驱动。'
    task_mount=$(docker volume inspect "$task_volume" --format '{{.Mountpoint}}')
    tar -C "$task_mount" -cpf "$TASK_BACKUP/$task_volume.tar" .
  done
}

case ${1:-} in
  prepare)
    [[ ! -e $TASK_STATE && ! -e $TASK_CANDIDATE ]] || die '已存在迁移状态或候选文件；不覆盖，请先检查。'
    [[ ! -e $TASK_ROOT/.env ]] || die '项目已有 .env；为避免覆盖，请先核对，勿重复准备。'
    [[ -f $TASK_APP/.env && -f $TASK_APP/compose.http.yaml && -f $TASK_APP/deploy/Caddyfile.http ]] \
      || die '缺少原部署文件。'
    check_free_ports
    [[ $(timedatectl show -p NTPSynchronized --value) == yes ]] || die '系统时间尚未同步。'
    [[ $(docker exec classroom-inbox-caddy-1 caddy version) == v2.11.9\ * ]] || die '实际 Caddy 不是 2.11.9。'
    [[ $(docker inspect classroom-inbox-app-1 --format '{{.State.Health.Status}}') == healthy ]] || die '现有应用不健康。'
    [[ $(docker inspect classroom-inbox-caddy-1 --format '{{index .Config.Labels "com.docker.compose.project"}}') == classroom-inbox ]] \
      || die '原 Caddy 所属项目不符。'
    if docker ps -a --filter label=com.docker.compose.project=edge-proxy --format '{{.ID}}' | grep -q .; then
      die '已有 edge-proxy 项目容器，停止以避免覆盖。'
    fi
    bash "$TASK_ROOT/scripts/check-acme.sh" "$TASK_CA"

    TASK_BACKUP=/var/backups/edge-proxy-infra/$(date -u +%Y%m%dT%H%M%SZ)-$$
    install -d -m 0700 "$TASK_BACKUP"
    cp -p "$TASK_APP/compose.http.yaml" "$TASK_BACKUP/compose.http.yaml"
    cp -p "$TASK_APP/deploy/Caddyfile.http" "$TASK_BACKUP/Caddyfile.http"
    cp -p "$TASK_APP/.env" "$TASK_BACKUP/app.env"
    docker inspect classroom-inbox-app-1 > "$TASK_BACKUP/app-inspect.json"
    docker inspect classroom-inbox-caddy-1 > "$TASK_BACKUP/caddy-inspect.json"
    docker inspect classroom-inbox-app-1 --format '{{.Image}}' > "$TASK_BACKUP/app-image-id"
    docker inspect classroom-inbox-caddy-1 --format '{{.Image}}' > "$TASK_BACKUP/caddy-image-id"
    docker image inspect "$(cat "$TASK_BACKUP/app-image-id")" > "$TASK_BACKUP/app-image.json"
    check_tags
    app_compose config --format json > "$TASK_BACKUP/original-compose.json"
    cp "$TASK_ROOT/templates/classroom-inbox/compose.http.yaml" "$TASK_CANDIDATE"
    chown --reference="$TASK_APP/compose.http.yaml" "$TASK_CANDIDATE"
    chmod --reference="$TASK_APP/compose.http.yaml" "$TASK_CANDIDATE"
    env COMPOSE_PROFILES= docker compose --project-directory "$TASK_APP" \
      --env-file "$TASK_APP/.env" -p classroom-inbox -f "$TASK_CANDIDATE" \
      config --format json > "$TASK_BACKUP/candidate-compose.json"
    python3 "$TASK_ROOT/scripts/check-config.py" app "$TASK_BACKUP"

    # Reuse the exact installed Caddy image; do not pull a floating tag.
    TASK_CADDY_ID=$(cat "$TASK_BACKUP/caddy-image-id")
    TASK_CADDY_REF=$(docker image inspect "$TASK_CADDY_ID" --format '{{json .RepoDigests}}' | \
      python3 -c 'import json,sys; refs=json.load(sys.stdin) or []; print(next((r for r in refs if r.split("@")[0].split("/")[-1]=="caddy"), ""))')
    if [[ -z $TASK_CADDY_REF ]]; then
      TASK_CADDY_REF=local/edge-caddy:2.11.9-${TASK_CADDY_ID:7:12}
      docker image tag "$TASK_CADDY_ID" "$TASK_CADDY_REF"
      printf '原镜像无 RepoDigest，已添加本地镜像标签：%s\n' "$TASK_CADDY_REF"
    fi
    [[ $(docker image inspect "$TASK_CADDY_REF" --format '{{.Id}}') == "$TASK_CADDY_ID" ]] || die 'Caddy 镜像校验失败。'
    printf 'PUBLIC_IP=%s\nCADDY_IMAGE=%s\nACME_CA=%s\n' \
      "$TASK_PUBLIC_IP" "$TASK_CADDY_REF" "$TASK_CA" > "$TASK_ROOT/.env"
    edge_compose config --quiet
    docker exec -i -e PUBLIC_IP="$TASK_PUBLIC_IP" -e ACME_CA="$TASK_CA" \
      classroom-inbox-caddy-1 caddy adapt --config - --adapter caddyfile \
      < "$TASK_ROOT/conf/Caddyfile" > "$TASK_BACKUP/caddy-adapted.json"
    python3 "$TASK_ROOT/scripts/check-config.py" caddy "$TASK_BACKUP/caddy-adapted.json"
    sha256sum "$TASK_CANDIDATE" "$TASK_ROOT/compose.yaml" "$TASK_ROOT/conf/Caddyfile" "$TASK_ROOT/.env" \
      > "$TASK_BACKUP/prepared.sha256"
    printf '%s\n' "$TASK_BACKUP" > "$TASK_STATE"
    touch "$TASK_BACKUP/READY"
    printf '准备完成，服务尚未切换。备份目录：%s\n' "$TASK_BACKUP"
    printf '请贴回本次终端输出。不要贴回 .env、inspect JSON 或备份内容。\n'
    ;;

  deploy)
    load_state
    [[ ! -f $TASK_BACKUP/DEPLOY_STARTED ]] || die '已开始过切换；请先 verify 或按 README 回滚，不重复执行。'
    sha256sum --check --status "$TASK_BACKUP/prepared.sha256" || die '准备后的配置已变化。'
    cmp -s "$TASK_APP/compose.http.yaml" "$TASK_BACKUP/compose.http.yaml" || die '原 Compose 已变化。'
    cmp -s "$TASK_APP/.env" "$TASK_BACKUP/app.env" || die '原 .env 已变化。'
    [[ $(docker inspect classroom-inbox-app-1 --format '{{.Image}}') == "$(cat "$TASK_BACKUP/app-image-id")" ]] || die '应用镜像发生变化。'
    [[ $(docker inspect classroom-inbox-caddy-1 --format '{{.State.Running}}') == true ]] || die '原 Caddy 未运行。'
    check_tags
    check_free_ports
    TASK_CADDY_REF=$(edge_compose config --images)
    [[ $(docker image inspect "$TASK_CADDY_REF" --format '{{.Id}}') == "$(cat "$TASK_BACKUP/caddy-image-id")" ]] || die 'Caddy 镜像发生变化。'
    # Refuse config or environment drift between prepare and deployment.
    docker inspect classroom-inbox-app-1 > "$TASK_BACKUP/app-inspect.json"
    env COMPOSE_PROFILES= docker compose --project-directory "$TASK_APP" \
      --env-file "$TASK_APP/.env" -p classroom-inbox -f "$TASK_CANDIDATE" \
      config --format json > "$TASK_BACKUP/candidate-compose.json"
    python3 "$TASK_ROOT/scripts/check-config.py" app "$TASK_BACKUP"
    if docker network inspect public_proxy >/dev/null 2>&1; then
      [[ $(docker network inspect public_proxy --format '{{.Driver}}/{{.Internal}}') == bridge/false ]] || die '代理网络属性不符。'
      [[ $(docker network inspect public_proxy --format '{{len .Containers}}') == 0 ]] || die '代理网络已有其他容器；停止以避免干扰。'
    else
      docker network create --driver bridge public_proxy
    fi
    database_backup before-deploy
    touch "$TASK_BACKUP/DEPLOY_STARTED"
    cp -p "$TASK_CANDIDATE" "$TASK_APP/compose.http.yaml"
    app_compose up -d --no-deps --no-build --pull never --wait --wait-timeout 120 app
    [[ $(docker inspect classroom-inbox-app-1 --format '{{.Image}}') == "$(cat "$TASK_BACKUP/app-image-id")" ]] || die '切换后应用镜像不符。'
    curl -fsS --noproxy '*' --max-time 10 http://127.0.0.1:8080/api/health
    printf '\n应用 A 已直连 8080；现在停止旧代理并备份证书状态。\n'
    docker stop classroom-inbox-caddy-1
    # No other writer may use these volumes while taking the snapshot.
    for TASK_VOL in classroom-inbox_caddy_data classroom-inbox_caddy_config; do
      [[ -z $(docker ps --filter "volume=$TASK_VOL" --format '{{.ID}}') ]] || die 'Caddy 卷仍被其他运行容器使用。'
    done
    snapshot_caddy_volumes
    edge_compose up -d --no-build --pull never
    touch "$TASK_BACKUP/DEPLOYED"
    printf '服务切换完成；证书签发仍须验证。请执行 verify 并贴回输出。\n'
    edge_compose logs --tail=100 caddy
    ;;

  verify)
    load_state
    app_compose ps
    edge_compose ps
    docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
    ss -lntp '( sport = :80 or sport = :443 or sport = :8080 )'
    curl -fsS --noproxy '*' --max-time 10 http://127.0.0.1:8080/api/health
    printf '\n'
    if TASK_HTTP_HEALTH=$(trap - ERR; curl --noproxy '*' --max-time 10 -fsS \
      -w '\n%{http_code}' http://127.0.0.1/healthz); then
      [[ $TASK_HTTP_HEALTH == $'ok\n200' ]] || die 'HTTP /healthz 必须返回 200 和 ok；当前可能被重定向，请检查已加载的 Caddy 配置。'
      printf 'HTTP /healthz: 200 ok\n'
    else
      die '无法获取 Caddy HTTP 健康检查；服务保持运行，请检查日志。'
    fi
    printf '\n'
    # Preserve the IP URL for SAN verification, but connect via host loopback.
    TASK_TLS_READY=false
    TASK_TLS_CURL_STATUS=0
    for TASK_TLS_ATTEMPT in 1 2 3; do
      if TASK_STATUS=$(trap - ERR; curl --noproxy '*' --connect-to "$TASK_PUBLIC_IP:443:127.0.0.1:443" \
        --connect-timeout 10 --max-time 20 -sS -o /dev/null -w '%{http_code}' "https://$TASK_PUBLIC_IP/"); then
        TASK_TLS_READY=true
        break
      else
        TASK_TLS_CURL_STATUS=$?
        printf '本机 HTTPS 检查第 %s/3 次失败（curl %s）。\n' "$TASK_TLS_ATTEMPT" "$TASK_TLS_CURL_STATUS" >&2
      fi
      case "$TASK_TLS_CURL_STATUS" in
        7|28|35|52|56)
          if ((TASK_TLS_ATTEMPT < 3)); then sleep 5; continue; fi
          ;;
      esac
      break
    done
    if [[ $TASK_TLS_READY != true ]]; then
      edge_compose logs --since=15m --timestamps --tail=120 caddy >&2 || true
      die "HTTPS 握手未通过（curl ${TASK_TLS_CURL_STATUS}）。请检查上方签发日志；服务保持运行，未自动回滚。"
    fi
    [[ $TASK_STATUS == 503 ]] || die "HTTPS 返回 ${TASK_STATUS}；预留入口应为 503。"
    printf '本机 HTTPS 信任链和 IP SAN 校验通过；HTTP 503 为应用 B 尚未部署的预期响应。\n'
    command -v openssl >/dev/null || die '缺少 openssl，无法打印证书详情。'
    if ! openssl s_client -connect 127.0.0.1:443 -noservername -verify_ip "$TASK_PUBLIC_IP" \
      -verify_return_error </dev/null 2> "$TASK_BACKUP/tls-verify.log" | \
      openssl x509 -out "$TASK_BACKUP/served-certificate.pem"; then
      cat "$TASK_BACKUP/tls-verify.log" >&2
      edge_compose logs --since=15m --timestamps --tail=120 caddy >&2 || true
      die '无 SNI 的 IP 证书握手未通过；服务保持运行，请检查日志。'
    fi
    openssl x509 -in "$TASK_BACKUP/served-certificate.pem" -noout -issuer -dates -ext subjectAltName
    openssl x509 -in "$TASK_BACKUP/served-certificate.pem" -noout -issuer | grep -F "Let's Encrypt" >/dev/null \
      || die '当前提供的证书不是 Let’s Encrypt；不能按目标验收。'
    python3 - "$TASK_BACKUP/served-certificate.pem" "$TASK_PUBLIC_IP" <<'PY'
import ssl, sys
cert = ssl._ssl._test_decode_cert(sys.argv[1])
start = ssl.cert_time_to_seconds(cert['notBefore'])
end = ssl.cert_time_to_seconds(cert['notAfter'])
hours = (end - start) / 3600
assert ('IP Address', sys.argv[2]) in cert['subjectAltName'], '证书 IP SAN 不符'
assert 0 < hours <= 168, '证书不是不超过 7 天的短期证书'
print(f'实际证书总有效期：{hours:.2f} 小时；请另外从公网验证。')
PY
    edge_compose logs --tail=100 caddy
    printf '仍需从 Mac 验证公网 80、443、8080，并在浏览器验证应用 A 登录、提交、分享和上传。\n'
    ;;

  rollback)
    load_state
    [[ -f $TASK_BACKUP/DEPLOY_STARTED ]] || die '尚未切换，无需恢复在线服务。'
    cmp -s "$TASK_APP/.env" "$TASK_BACKUP/app.env" || die '应用 .env 后来已变更，请先人工审视回滚范围。'
    if ! cmp -s "$TASK_APP/compose.http.yaml" "$TASK_CANDIDATE" && \
       ! cmp -s "$TASK_APP/compose.http.yaml" "$TASK_BACKUP/compose.http.yaml"; then
      die '应用 Compose 后来已变更，不自动覆盖。'
    fi
    check_tags
    # Restore routing only. Never restore an older database or overwrite ACME state.
    edge_compose stop caddy
    cp -p "$TASK_BACKUP/compose.http.yaml" "$TASK_APP/compose.http.yaml"
    app_compose up -d --no-deps --no-build --pull never --wait --wait-timeout 120 app
    docker start classroom-inbox-caddy-1
    curl -fsS --noproxy '*' --max-time 10 http://127.0.0.1/api/health
    touch "$TASK_BACKUP/ROLLED_BACK"
    printf '\n已恢复旧 HTTP 路由。数据库、证书卷、网络及停止的独立 Caddy 均保留。\n'
    ;;
  *) die '用法：sudo bash scripts/migrate.sh prepare|deploy|verify|rollback' ;;
esac
