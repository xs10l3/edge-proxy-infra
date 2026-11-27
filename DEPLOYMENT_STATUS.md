# 部署验收记录

记录日期：2026-11-26；时区：Asia/Shanghai。证据来自用户实际提供的 Ubuntu 命令输出、Caddy 日志和 Mac 公网请求结果，本记录不表示代理可直接登录服务器。

## 已通过的部署与公网检查

- 应用 A：`classroom-inbox-app-1` healthy；`0.0.0.0:8080 → 3000/tcp`；公网 `/api/health` 返回 `{"status":"ok"}`，不经过 Caddy。
- 独立 Caddy：`edge-proxy-caddy-1`，实际二进制 2.11.9，复用原已安装镜像摘要；宿主机 TCP 80、443 正常监听。
- 旧 Caddy：`classroom-inbox-caddy-1` 已停止并保留用于回滚。
- HTTP：公网 `http://113.44.1.240/healthz` 返回 `ok`，服务器 verify 确认状态 200。
- HTTPS：公网 `https://113.44.1.240/` 在未关闭证书校验的 curl 请求中返回 HTTP 503。这是应用 B 尚未部署时的 Caddy 预留响应。
- 证书验证：本机信任链、IP SAN 和无 SNI 握手均通过；不是 internal 或 staging 证书。
- 管理 API 仍为容器 `127.0.0.1:2019`，未发布至宿主机。UDP 443 尚未发布；docker ps 中单独的 `443/udp`、`2019/tcp` 不代表公网映射。

## 首张生产证书

| 字段 | 实际值 |
| --- | --- |
| 签发机构 | Let's Encrypt，YE2 |
| IP SAN | 113.44.1.240 |
| ACME profile | shortlived |
| 总有效期 | 160 小时（verify 四舍五入输出） |
| notBefore（北京时间） | 2026-11-26 22:48:41 |
| notAfter（北京时间） | 2026-12-03 14:48:40 |
| Caddy 确认获取成功时间（北京时间） | 2026-11-26 23:49:56 |
| 实际成功验证方式 | HTTP-01，经公网 TCP 80 |

有效期起点与取回时间不同；到期日期以实际证书为准。后续换发后这些字段属于首张证书历史记录，应以服务器实时证书为准。

TLS-ALPN-01 已按原要求优先尝试，但 production/staging 验证均出现 Connection reset by peer，根因未确认。随后保留 TLS-ALPN-01 并启用 HTTP-01，来自多个验证节点的 HTTP 验证成功。证书链下载期间曾出现出站超时，Caddy 自动重试后成功，未改用镜像站、其他 CA 或出站代理。

## 持久化与备份

- 应用数据卷：`classroom-inbox_classroom_data`，挂载仍为 `/app/.data`。
- Caddy 数据卷：`classroom-inbox_caddy_data`，挂载 `/data`。
- Caddy 配置卷：`classroom-inbox_caddy_config`，挂载 `/config`。
- 本次服务器迁移备份目录：`/var/backups/edge-proxy-infra/20261126T153131Z-1503752`。
- 独立项目实际目录：`/opt/edge-proxy-infra`；应用 A 目录：`/opt/classroom-inbox`。
- 应用 A 生效的两项授权变更：`APP_URL=http://113.44.1.240:8080`、`TRUST_PROXY=false`；其余业务环境在 prepare 时比对通过。

本项目只记录备份位置，不包含备份文件、账户私钥、业务数据或服务器密钥。

## 尚待实际验证

1. 在浏览器通过 8080 检查登录、原有数据、提交、上传及新分享链接。健康接口成功不能代替业务验收。
2. Caddy 已开启自动证书管理并取得 ARI 续期信息；首次自动换发尚未发生。保持服务运行、持久卷可写、80/443 入站和 ACME 出站可用，后续对比实际证书序列号及有效期。
3. 应用 B 尚未开发，本次仅完成 HTTPS 入口与模板；未来上线后再验收其真实业务响应。

无需为本次成功部署再次执行 prepare 或 deploy。后续只读复核命令：

```bash
cd /opt/edge-proxy-infra
sudo bash scripts/migrate.sh verify
```

不删除旧代理容器或任何卷，不恢复旧数据库，不通过清理证书状态强制重签。
