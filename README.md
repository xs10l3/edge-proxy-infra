# 独立 Caddy 公网入口与双应用部署

这是一个独立的基础设施 Git 项目，不包含 Classroom Inbox 源码、密钥、数据库或证书。服务器部署目录为 `/opt/edge-proxy-infra`。应用 A 直接通过 HTTP 8080 对外服务；本项目的 Caddy 为未来应用 B 提供 HTTPS 入口。

## 已核实的现状与边界

2026-11-26 根据服务器实际命令输出核实：

| 项目 | 当前状态 |
| --- | --- |
| Docker / Compose | 29.9.3 / v5.7.0 |
| Caddy | 实际二进制 v2.11.9；原镜像标签为 `caddy:2-alpine` |
| 实际 Caddy 配置 | 仅监听 `:80`，反代 `app:3000`；管理 API 可从容器回环读取 |
| 宿主机发布端口 | TCP 80；TCP 443、8080 空闲 |
| 原网络 | `classroom-inbox_default`，普通 bridge，连接 app 和旧 Caddy |
| 应用卷 | `classroom-inbox_classroom_data` → `/app/.data` |
| 证书与配置卷 | `classroom-inbox_caddy_data` → `/data`；`classroom-inbox_caddy_config` → `/config` |
| 应用状态 | healthy |
| 原应用环境 | `APP_URL=http://113.44.1.240`；`TRUST_PROXY=true`；`COOKIE_SECURE=false` |
| 防火墙 | UFW inactive；Docker 已建立 iptables/nft NAT 与转发规则 |
| 时间 | NTP active；System clock synchronized: yes |
| 网卡 | 私网 IPv4 `192.168.0.224`；公网地址不在服务器网卡上 |
| 云侧 | 用户确认公网 IP 绑定、安全组和映射正确；尚待外网探测验证 |

原 `docker ps` 中的 `443/tcp`、`2019/tcp` 是镜像声明的容器端口，**不代表发布到公网或存在实际监听**。现有 443 未发布，80 才有宿主机映射。

已取得授权的两项应用环境例外：`APP_URL` 改为 `http://113.44.1.240:8080`；`TRUST_PROXY` 改为 `false`。前者避免提交被同源校验拒绝及分享链接仍指向旧地址；后者避免直接访问时信任客户端伪造的 `X-Forwarded-For`。通过应用 Compose 的 environment 覆盖这两项，原 `.env` 文件不改，其余环境变量逐项比对。

本地完成文件和静态检查不等于服务器部署成功。证书签发、外网可达、浏览器业务流程和后续自动续期必须在服务器及外网验收。

## 最终架构

```mermaid
flowchart LR
    U[公网用户] -->|HTTP TCP 8080| P[宿主机 0.0.0.0:8080]
    P -->|直接映射 3000| A[Classroom Inbox]
    A --- DA[原有业务数据卷]
    U -->|HTTP TCP 80| C[独立 Caddy]
    U -->|HTTPS TCP 443| C
    C --- DC[原有 /data 和 /config 卷]
    C --> N[external 网络 public_proxy]
    N -.未来真实内部端口.-> B[未来应用 B]
```

- 应用 A 保留原项目名、镜像和业务卷；发布 `0.0.0.0:8080:3000`；完全不经过反向代理。保留原 default 网络，不连接代理网络。
- Caddy 不依赖应用 A，不接入其 default 网络，不再配置任何指向 A 的上游。
- B 未开发，不启动任何 B 容器。HTTPS 预留入口由 Caddy 自身返回 HTTP **503**，这是当前阶段的预期业务响应。
- 同一 IP 的默认 443 入口预留给 B；A 使用独立的 HTTP 8080。
- 原 Caddy 容器仅停止保留，用于立即回滚；其 `unless-stopped` 策略在手工停止后不会随 Docker 重启自行启动。A 的新 Compose 已移除 caddy 服务。

## 文件

| 路径 | 用途 |
| --- | --- |
| `compose.yaml` | 独立 Caddy 完整部署配置，复用原证书卷 |
| `.env.example` | 本项目非业务环境配置示例 |
| `conf/Caddyfile` | 当前可启用的 HTTPS 预留入口，完整配置 |
| `conf/Caddyfile.app-b.template` | B 真正上线时使用的完整 Caddyfile 模板 |
| `templates/classroom-inbox/compose.http.yaml` | A 的完整目标 Compose：直连 8080，无代理服务 |
| `templates/second-app/compose.template.yaml` | B 的独立 Compose 模板，不发布业务端口 |
| `templates/second-app/.env.example` | B 的真实部署参数占位符 |
| `scripts/migrate.sh` | prepare / deploy / verify / rollback 四阶段迁移 |
| `scripts/check-config.py` | 配置差异、环境漂移、卷及 ACME 配置检查 |
| `scripts/check-acme.sh` | 先检查 HTTPS 传输，再解析 ACME directory，失败保留 curl 退出码 |
| `scripts/diagnose-acme.sh` | 只读检查 DNS、地址族、TLS 阶段和容器出站 |

原 Classroom Inbox 项目的 `compose.yaml` 和 `compose.http.yaml` 现已同步修改为只运行 app、直接发布 8080；本独立项目根目录的 `compose.yaml` 只运行 Caddy。

`templates/classroom-inbox/compose.http.yaml` 只是首次迁移用的输入文件，不能在独立项目目录直接启动。它的 `build: .` 和 `.env` 必须在 `/opt/classroom-inbox` 解析，那里才有原应用的 Dockerfile 和业务环境文件。脚本会将候选文件放在原应用目录并指定原项目名。应用卷声明为 external，名称和挂载不变，卷缺失时直接失败，不会悄悄创建空数据库卷。

## IP 证书配置

Caddy 2.11.9 的 ACME issuer 支持 `profile shortlived`。IP 站点必须显式选择支持 IP 的 ACME issuer，不能只写 IP 地址后就假定会获得公开信任证书。此项目显式使用 Let’s Encrypt production directory，避免隐式使用内部 CA。

```caddyfile
tls {
    issuer acme {
        dir {$ACME_CA}
        profile shortlived
        # Both TLS-ALPN-01 and HTTP-01 are enabled.
    }
}
```

本次已优先尝试 **TLS-ALPN-01**；实际日志显示一个验证节点曾取得挑战证书，但 production 和 staging 均报告 `Connection reset by peer`。2026-11-26 从 Mac 验证公网 HTTP 80 可达，因此现配置保留 TLS-ALPN-01，同时开放 **HTTP-01 作为备选**。具体选择与重试顺序由 Caddy 自动决定，以日志中的 challenge_type 为准，不宣称能固定优先级。HTTP-01 的公网入口必须是 TCP 80，不能是 8080；正式访问仍使用公网 TCP 443。HTTP 挑战由 Caddy 自行处理，不手工创建 challenge 文件。

Let’s Encrypt 的 `shortlived` IP 证书当前有效期为 160 小时。Caddy 持续运行时自动申请、加载、安排续期、重试并参考 CA 的 ARI 提示；保留默认续期机制，不使用固定“90 天证书”的续期脚本、不另装 Certbot、不添加强制重签定时任务。首次签发成功不等于已经观测到续期，后续仍须检查证书序列号和日期变化。

`default_sni {$PUBLIC_IP}` 用于按 IP 访问时不携带 SNI 的客户端，避免 NAT/Docker 下只看到容器私网地址导致无法选取公网 IP 证书。验收时使用无 SNI 握手和 IP SAN 校验。

两个原 Caddy 卷通过 external + 精确 name 引用，迁移前停止旧写入者并备份；不清空证书，不移除 ACME 账户或锁文件。管理 API 绑定容器 `127.0.0.1:2019`，Compose 不发布 2019。

官方依据：

- [Caddy 2.11.9 ACME issuer：profile 和 challenge 配置](https://github.com/caddyserver/caddy/blob/v2.11.9/modules/caddytls/acmeissuer.go)
- [Caddy 2.11.9：IP 证书应显式配置 issuer](https://github.com/caddyserver/caddy/blob/v2.11.9/caddyconfig/httpcaddyfile/tlsapp.go)
- [Let’s Encrypt 短期与 IP 证书正式可用](https://letsencrypt.org/2026/01/15/6day-and-ip-general-availability)
- [Let’s Encrypt challenge 端口与 IP 支持](https://letsencrypt.org/docs/challenge-types/)
- [Caddy default_sni](https://caddyserver.com/docs/caddyfile/options#default_sni)
- [Caddy 自动 HTTPS、持久存储与续期](https://caddyserver.com/docs/automatic-https)

## 云侧、防火墙与 Docker 网络

| 公网入站 | 映射到服务器 | 用途 |
| --- | --- | --- |
| TCP 80 | `192.168.0.224:80` | Caddy HTTP；需要时可用于 HTTP-01 |
| TCP 443 | `192.168.0.224:443` | Caddy HTTPS 和 TLS-ALPN-01，必须开放 |
| TCP 8080 | `192.168.0.224:8080` | 应用 A 直接 HTTP |
| UDP 443，可选 | `192.168.0.224:443/udp` | HTTP/3；默认 Compose 未发布 |
| SSH 实际管理端口 | 按原配置 | 保留原规则，限制管理员来源 |

云平台若使用弹性公网 IP 的整机一对一 NAT，只需确认绑定关系和安全组；若使用显式 DNAT，则逐项建立上述映射。证书验证需允许全球 CA 验证节点访问 443，不适合只允许管理员单个 IP。只在使用 IPv6 时增加对应 IPv6 放行；当前方案仅发布 IPv4。

允许服务器及 Caddy 容器向 ACME 服务发起出站 TCP 443，保留可用的 DNS 与 NTP 出站。UFW 当前 inactive，不需要为了本方案贸然启用或重置。Docker 发布端口可能绕过 UFW 的常规 INPUT 规则，应结合云安全组和 Docker 转发链验收；不要手工清空 Docker 的 iptables/nftables 规则，也不要关闭 Docker 的规则管理。

不开放 3000、2019、数据库端口或应用 B 的内部端口。见 [Docker 与 UFW](https://docs.docker.com/engine/network/packet-filtering-firewalls/#docker-and-ufw)。

代理网络的独立创建命令如下，迁移脚本 deploy 阶段会负责创建，不必重复执行：

```bash
sudo docker network create --driver bridge public_proxy
```

此网络不设 `--internal`，以便 Caddy访问外部 ACME 服务；“应用 B 只在内部网络提供业务服务”通过不配置 ports 实现。B 如有数据库，可另外建立其私有 internal 网络，仅将 Web 服务接到 public_proxy。跨 Compose 网络连接由两边相同的 `external: true / name: public_proxy` 持久声明完成。

临时诊断连接命令如下，容器名和别名必须替换成未来真实值；正式部署采用模板中的 networks 声明，不依赖手工连接：

```bash
sudo docker network connect --alias APP_B_NETWORK_ALIAS_PLACEHOLDER \
  public_proxy APP_B_CONTAINER_NAME_PLACEHOLDER
```

## 上传 Git 与部署项目

本地仓库只保存本项目文件。不要把服务器原 `.env`、Docker 卷、`/var/backups` 或检查输出复制进来。忽略规则不是保密措施的替代品，提交前检查暂存文件。

```bash
git status --short
git add .
git diff --cached --stat
git commit -m "Add independent Caddy ingress deployment"
git remote add origin YOUR_GIT_REPOSITORY_URL
git push -u origin HEAD
```

以上 Git 命令在本独立项目根目录执行。`YOUR_GIT_REPOSITORY_URL` 替换为自己的空仓库 URL。没有创建远端仓库，也没有执行推送。

服务器可将此 Git 项目克隆到 `/opt/edge-proxy-infra`。目录已有内容时先检查，不覆盖。也可将不含 `.git` 的交付压缩包上传后解压到该目录；不要上传整个 Classroom Inbox 仓库。

```bash
# 服务器，填写自己的 Git 仓库 URL；目录应尚不存在
sudo git clone YOUR_GIT_REPOSITORY_URL /opt/edge-proxy-infra
cd /opt/edge-proxy-infra
```

## 第一步：备份与准备，不切换服务

脚本专门针对上文已经检查的现有服务器，原业务路径固定为 `/opt/classroom-inbox`，公网 IP 固定为 `113.44.1.240`。若目标环境变了，先重新检查并调整脚本和模板，不要直接执行。

```bash
cd /opt/edge-proxy-infra
sudo bash scripts/migrate.sh prepare
```

此阶段校验 Caddy 版本、时间、端口、ACME 出站与 shortlived profile。将原 Compose、旧 Caddyfile、应用 `.env`、镜像 ID、inspect 和解析配置备份到 root 专用的 `/var/backups/edge-proxy-infra/时间戳-PID/`（目录 0700），生成候选配置及本项目 `.env`。不会替换在线 Compose、重建应用、停止代理、创建网络或申请证书。

备份包含密钥等敏感数据，不要贴回其文件内容或提交 Git。贴回普通终端输出即可。候选配置仅允许端口、APP_URL 和 TRUST_PROXY 变化；其他环境变量有漂移就停止。现有 Caddy 镜像优先用 repository digest 固定，无 digest 时仅为同一镜像 ID 添加本地别名，不下载或升级镜像。现有 Caddy 2.11.9 二进制执行 `adapt`，验证真实解析结果。

首次迁移的 prepare 必须读取服务器原来的 Compose 文件；不要提前用新版 Classroom Inbox 源码覆盖服务器 Compose，deploy 会在备份后负责替换。

prepare 会拒绝覆盖已有 `.env`、候选文件或迁移状态。失败时保留现场，不自动删文件；先检查报错。如果要重新准备，先将上次文件移到受控备份目录，再明确重做，不盲目重复执行。

## prepare 出现 SSL connection timeout

`curl: (28) SSL connection timeout` 表示向 ACME 服务发起 HTTPS 连接时超时。它检查的是服务器的**出站**网络，与让外部访问本机 443 的入站规则是两个方向。仅凭这条错误，尚不能确定是 IPv6、目标路由、TLS 流量过滤还是其他网络故障。

旧版脚本将 curl 失败后的空响应继续传给 Python，因而产生 JSONDecodeError；Ubuntu apport 随后的 `.../-c` 错误是异常报告的二次错误，不代表项目文件夹名称错误。新版先检查请求退出状态，只有成功响应才进入 JSON/profile 校验，不跳过 ACME 检查。预检采用这台服务器已验证可用的 IPv4 路径，每次连接时限 15 秒、总时限 30 秒；仅对传输类错误最多尝试 3 次，间隔 2 秒，最坏约 94 秒。每次输出进度并单独保存响应；证书信任错误、HTTP 错误、非法 JSON 或缺少 profile 不重试。IPv4 选择是匹配现有服务器拓扑，并不代表已证明上次超时由 IPv6 引起。重试成功只表明本次 directory 检查通过，证书签发与后续自动续期仍须验收。

若输出为“备份：尚未创建”，此阶段尚未生成迁移配置或切换服务，无需回滚。保持原应用和旧 Caddy 运行，先更新本独立项目的脚本，再运行：

```bash
cd /opt/edge-proxy-infra
sudo bash scripts/diagnose-acme.sh
```

诊断不会修改 DNS、路由、防火墙、容器或部署文件，也不申请证书。输出包含 DNS、默认/IPv4/IPv6 对比、TCP 与 TLS 耗时、TLS 1.2/1.3 对比、staging/普通 HTTPS 对比及现有 Caddy 容器的请求结果。只输出代理变量是否存在，不输出代理地址或凭据；探测绕过 curlrc 和代理，匹配当前没有配置出站代理的 Caddy。

- DNS 查询失败或 curl 退出码 6：检查服务器解析配置及 DNS 出站。
- IPv4 成功、IPv6 失败：结合当前仅有 IPv4 的拓扑判断；没有公网 IPv6 时，单独的 IPv6 失败不影响 IPv4 方案，不能据此认定就是根因。
- TCP 耗时非零、TLS 耗时为零且超时：TCP 阶段已完成，继续检查 TLS 握手路径、云出口或中间设备；不关闭证书校验来掩盖问题。
- 普通 HTTPS 可用而 ACME 不可用：进一步检查目的服务的解析和出口路径，不固定 ACME 的 CDN IP 到 hosts 文件。
- 宿主机成功、容器失败：检查 Docker DNS、bridge 出口 NAT 和转发规则；最终需要 Caddy 容器也能访问 ACME。

确认 IPv4 直连检查和容器均可获取 directory 后，重新运行 `sudo bash scripts/migrate.sh prepare`，成功后再进入 deploy。若本次失败发生在创建备份前，不需要清理状态文件。

依据：[curl 错误码](https://curl.se/libcurl/c/libcurl-errors.html)、[curl 连接计时与选项](https://curl.se/docs/manpage.html)。离线错误处理回归检查：`python3 -m unittest discover -s tests -v`。

## 第二步：正式切换

prepare 成功后执行。应用 A 的端口映射必须通过 Compose 重建其服务容器生效，会有一次短暂重启；使用相同镜像和相同业务卷，不构建新版本、不升级数据库、不执行数据恢复。Compose 提示旧 caddy 为 orphan 是预期现象，不添加 `--remove-orphans`。

```bash
cd /opt/edge-proxy-infra
sudo bash scripts/migrate.sh deploy
```

脚本重新检查配置校验和及环境漂移，创建代理网络，调用应用已有在线 SQLite 备份脚本，并将一致性快照复制到受控备份目录。随后替换 A 的 Compose，只重建 app，确认 8080 健康；再停止旧 Caddy，确认其两个卷没有其他运行写入者，完整打包保存 /data 和 /config，最后启动独立 Caddy。数据库备份不使用直接复制活动 SQLite 文件的方式。

应用 A 原 `.env` 和 `deploy/Caddyfile.http` 均不改。新 Compose 中的 environment 优先级高于 env_file，因此有效 APP_URL 是带 8080 的新值。以后维护 A 应继续使用此目标 Compose，避免原仓库中的其他 Compose 配置重新启用旧代理。

新 Caddy 初次申请可能需要一些时间；启动成功、日志出现 obtain 开始或端口已映射均不等于证书已签发。失败时贴回日志，不能以 `curl -k` 成功代替有效证书验收。

## 已迁移后的 Caddy 配置修复

已部署的服务器只更新 Caddy 配置，不再执行 prepare 或 deploy。更新前备份当前 Caddyfile，再同步本独立项目的最新 Git 提交。下面以这次启用 HTTP-01 备选为例：

```bash
cd /opt/edge-proxy-infra
sudo cp -p conf/Caddyfile /var/backups/edge-proxy-infra/Caddyfile-before-http01-$(date -u +%Y%m%dT%H%M%SZ)
git pull --ff-only
sudo docker compose --env-file .env -p edge-proxy -f compose.yaml exec -T caddy \
  caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
```

只有 validate 成功后才 reload，应用 A 不需要重启，两个 Caddy 卷不变：

```bash
sudo docker compose --env-file .env -p edge-proxy -f compose.yaml exec -T caddy \
  caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
sudo docker logs --since=2m --timestamps --tail=150 edge-proxy-caddy-1
sudo bash scripts/migrate.sh verify
```

当前 HTTP 健康路径用互斥 handle 单独响应，避免 Caddy 默认将 redir 排在 respond 之前，导致 `/healthz` 被重定向。旧脚本只判断 curl 成功，308 也会被误认为通过；新脚本要求 200 和 ok。参见 [Caddy 指令执行顺序](https://caddyserver.com/docs/caddyfile/directives#directive-order)。

TLS 日志中的 `served key authentication certificate` 只表示响应了挑战，不代表签发成功。必须看到 production 证书获取成功并通过 verify。日志里的 staging 是 Caddy 失败重试时使用的测试 CA，不能将它的测试证书作为有效生产证书验收。若启用 HTTP-01 后仍失败，保留错误日志并检查对应验证路径，不通过反复 reload 或删除 ACME 数据来强制重试。

## 第三步：验证

```bash
cd /opt/edge-proxy-infra
sudo bash scripts/migrate.sh verify
```

verify 会检查本机端口、应用健康、HTTP healthz 的状态 200 和响应 ok、HTTPS 信任链、IP SAN、无 SNI 握手、证书 issuer 及不超过 7 天的证书总有效期。握手暂时失败时有限重试并自动打印签发日志；不会因此重建服务或自动回滚。由于应用 B 未上线，HTTPS 返回 503 才是当前预留配置的预期结果。证书尚未签发时 verify 会失败；先检查日志和公网 443，再等待并重试 verify，不反复 deploy。

在 **Mac 或另一台公网机器**执行，不在服务器本机绕回公网 IP：

```bash
curl --noproxy '*' --connect-timeout 10 --max-time 20 \
  -fsS http://113.44.1.240:8080/api/health
curl --noproxy '*' --connect-timeout 10 --max-time 20 \
  -fsS http://113.44.1.240/healthz
curl --noproxy '*' --connect-timeout 10 --max-time 20 \
  -sS -o /dev/null -w 'HTTPS status=%{http_code}\n' https://113.44.1.240/
```

第三条保留完整 TLS 校验，预期 HTTP 503。前两条预期正常响应。在浏览器打开 `http://113.44.1.240:8080`，检查登录、提交、上传、分享链接和原数据；旧地址生成的链接需使用新端口重新分享，不通过 80 代理兼容旧链接。

证书错误的具体排查：

```bash
cd /opt/edge-proxy-infra
sudo docker compose --env-file .env -p edge-proxy -f compose.yaml logs --tail=200 caddy
sudo docker compose --env-file .env -p edge-proxy -f compose.yaml ps
sudo docker network inspect public_proxy
sudo docker volume inspect classroom-inbox_caddy_data classroom-inbox_caddy_config
timedatectl status
```

常见阻断条件：公网 443 未 DNAT 到本机 443、安全组或云防火墙拦截、前置设备终止 TLS/过滤 `acme-tls/1`、容器 DNS 或出站 443 不通、PUBLIC_IP 填错或地址不可公开验证、CA 限流/拒绝 profile、持久卷不可写、系统时间错误。以实际日志定位原因；条件未满足就保留“未签发”的状态，不换成 internal 证书冒充成功。

后续证书检查可重复运行 verify，并比较 issuer、序列号和有效期；首次签发后需在后续续期窗口确认已自动换发。无需通过删除证书、重建卷或强制重启触发续期。

## 回滚

该回滚用于本次迁移后立即恢复原 HTTP 80 路由；应用 B 正式上线或业务配置后来变更后，应重新审视回滚范围。

```bash
cd /opt/edge-proxy-infra
sudo bash scripts/migrate.sh rollback
```

顺序为停止独立 Caddy、恢复备份中的 A Compose、用相同镜像重建 app、启动原 `classroom-inbox-caddy-1`，然后检查原 HTTP health。原 `.env` 和旧 Caddyfile 没改过，不需覆盖。不会恢复旧数据库，不会覆盖续期后的 ACME 状态，也不删除新网络或任何容器、卷、镜像。

回滚后独立 Caddy 容器仍然保留但处于停止状态，代理网络也保留。不要直接再次执行 deploy：脚本会拒绝重复切换，先保留日志并重新检查。

## 应用 B 将来上线

目前不要运行这个模板；其中没有真实 B 镜像、名称或内部端口。未来步骤：

1. 在 B 自己的项目目录复制 `templates/second-app/compose.template.yaml` 为 `compose.yaml`，填写其 `.env`，替换服务键占位符，补齐真实健康检查、业务环境和持久化配置。
2. 确认进程监听容器 `0.0.0.0:实际内部端口`；Compose `expose` 只是声明，不会让进程自动监听。不给 B 添加 `ports`。
3. 用 B 自己的项目名启动它，检查它确实加入 `public_proxy`，其 network alias 唯一。
4. 在 `/opt/edge-proxy-infra` 备份当前 Caddyfile，再将 `conf/Caddyfile.app-b.template` 中两个上游占位符替换为真实 network alias 和内部端口，生成候选文件。不要填 Classroom Inbox。
5. 在运行中的 Caddy 内 validate 候选配置，验证成功后写入正式文件并 reload。不改变证书卷和 issuer。

示例操作（服务名、镜像和端口均仍需真实应用资料）：

```bash
# B 的项目目录，真实参数和业务配置填好后才运行
sudo docker compose --env-file .env -f compose.yaml config --quiet
sudo docker compose --env-file .env -f compose.yaml up -d
```

以下在 Caddy 项目目录执行；先复制模板为 `conf/Caddyfile.next`，编辑并替换上游两个占位符。校验和更新操作为：

```bash
cd /opt/edge-proxy-infra
# 先在受控目录备份，文件名应使用本次实际时间，避免覆盖已有备份
sudo cp -p conf/Caddyfile /var/backups/edge-proxy-infra/Caddyfile-before-app-b-$(date -u +%Y%m%dT%H%M%SZ)
sudo cp conf/Caddyfile.app-b.template conf/Caddyfile.next
sudo nano conf/Caddyfile.next
sudo docker compose --env-file .env -p edge-proxy -f compose.yaml exec -T caddy \
  caddy validate --config /etc/caddy/Caddyfile.next --adapter caddyfile
# 上条成功后再执行；目录挂载支持替换配置文件并 reload
sudo cp conf/Caddyfile.next conf/Caddyfile
sudo docker compose --env-file .env -p edge-proxy -f compose.yaml exec -T caddy \
  caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
```

reload 成功后再从公网验收 B 的真实业务响应。回滚 B 的代理规则时，用此次备份生成候选、validate 后覆盖并 reload，无需回滚数据库或证书。

## 验收状态记录

2026-11-26，依据用户提供的服务器 verify 输出和 Mac 公网请求结果记录；详见 [部署验收记录](DEPLOYMENT_STATUS.md)。

| 检查项 | 本次执行后的目标 | 已观测结果 |
| --- | --- | --- |
| `http://113.44.1.240:8080` | A 正常访问、提交和上传 | 公网 health 返回 ok；浏览器业务操作待确认 |
| `https://113.44.1.240` | 有效 LE IP TLS；当前 503，未来 B 的真实响应 | 公网正常 TLS 校验后返回预期 503 |
| TCP 80 / 443 / 8080 | Caddy / Caddy / A 分别发布 | 宿主机监听及公网访问通过 |
| 证书 | shortlived，IP SAN、公开信任、issuer 为 LE | verify 通过；LE YE2，正确 IP SAN，总有效期 160 小时 |
| 续期 | Caddy 持续自动管理 | 自动管理和 ARI 已启用；实际首次换发待观察 |
| 持久化 | 原业务、证书和 ACME 状态保留 | 复用原卷，备份路径已记录；原业务数据待浏览器核对 |
| 隔离 | A 不经过代理；B 只加入内部代理网络 | A 直连 8080；旧代理已停止；B 仅模板，无虚假容器 |

不执行 `docker compose down -v`、prune、删除卷/镜像/网络或手工删除容器，不安装其他代理，不使用 Cloudflare，不发布 Caddy 管理 API。
