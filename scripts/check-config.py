#!/usr/bin/env python3
"""Check migration invariants without printing environment values or secrets."""
import copy
import json
import sys
from pathlib import Path


def read(path):
    return json.loads(Path(path).read_text())


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def check_app(backup):
    old = read(backup / 'original-compose.json')
    new = read(backup / 'candidate-compose.json')
    runtime = read(backup / 'app-inspect.json')[0]
    image = read(backup / 'app-image.json')[0]
    a = new['services']['app']
    require(set(new['services']) == {'app'}, '候选配置必须只包含应用 A')
    require(a['environment']['APP_URL'] == 'http://113.44.1.240:8080', 'APP_URL 不正确')
    require(a['environment']['TRUST_PROXY'] == 'false', 'TRUST_PROXY 不正确')
    ports = a['ports']
    require(len(ports) == 1, '应用 A 只能发布一个业务端口')
    p = ports[0]
    require(str(p['published']) == '8080' and p['target'] == 3000
            and p['host_ip'] == '0.0.0.0' and p['protocol'] == 'tcp', '端口映射不正确')
    # All other service settings must match the server's actual original file.
    normalized = copy.deepcopy(a)
    normalized.pop('ports')
    for key in ('APP_URL', 'TRUST_PROXY'):
        if key in old['services']['app']['environment']:
            normalized['environment'][key] = old['services']['app']['environment'][key]
        else:
            normalized['environment'].pop(key, None)
    require(normalized == old['services']['app'], '候选配置存在未授权的应用服务差异')
    volume = new['volumes']['classroom_data']
    require(volume.get('external') is True and volume['name'] == 'classroom-inbox_classroom_data',
            '未强制复用原有业务卷')
    mounts = runtime['Mounts']
    require(len(mounts) == 1 and mounts[0]['Name'] == volume['name']
            and mounts[0]['Destination'] == '/app/.data' and mounts[0]['RW'], '现有挂载与预期不同')
    def env_map(items):
        return dict(s.split('=', 1) for s in items)
    expected = env_map(image['Config'].get('Env') or [])
    expected.update({k: str(v) for k, v in a['environment'].items() if v is not None})
    current = env_map(runtime['Config'].get('Env') or [])
    changed = {k for k in current.keys() | expected.keys() if current.get(k) != expected.get(k)}
    require(changed <= {'APP_URL', 'TRUST_PROXY'},
            '检测到其他环境变量漂移；停止迁移。变量名：' + ', '.join(sorted(changed - {'APP_URL', 'TRUST_PROXY'})))
    print('通过：应用配置仅改变端口、APP_URL、TRUST_PROXY；业务卷及其余环境变量保持一致。')


def check_acme():
    try:
        directory = json.load(sys.stdin)
    except (ValueError, UnicodeError):
        raise SystemExit('ACME directory 响应不是有效 JSON；尚未通过证书申请前置检查。') from None
    require(isinstance(directory, dict), 'ACME directory 响应结构不正确。')
    meta = directory.get('meta', {})
    require(isinstance(meta, dict), 'ACME directory 的 meta 结构不正确。')
    profiles = meta.get('profiles', {})
    require(isinstance(profiles, dict) and 'shortlived' in profiles,
            'ACME directory 未公布 shortlived profile；不能按目标申请 IP 证书。')
    print('ACME 出站 HTTPS、directory JSON 及 shortlived profile 检查通过。')


def check_caddy(path):
    c = read(path)
    require(c['admin']['listen'] == '127.0.0.1:2019', '管理 API 不是容器回环地址')
    servers = c['apps']['http']['servers']
    listeners = {p for s in servers.values() for p in s['listen']}
    require(':80' in listeners and ':443' in listeners, '缺少 80 或 443 监听')
    policies = c['apps']['tls']['automation']['policies']
    require(any('113.44.1.240' in p.get('subjects', []) for p in policies),
            '缺少公网 IP 的显式证书管理策略')
    require(any(p.get('default_sni') == '113.44.1.240'
                for s in servers.values() for p in s.get('tls_connection_policies', [])),
            '未配置公网 IP 的 default_sni')
    issuers = [i for p in policies for i in p.get('issuers', [])]
    require(len(issuers) == 1 and issuers[0]['module'] == 'acme', '必须只使用显式 ACME issuer')
    issuer = issuers[0]
    require(issuer['ca'] == 'https://acme-v02.api.letsencrypt.org/directory'
            and issuer['profile'] == 'shortlived', 'CA 或证书 profile 不正确')
    challenges = issuer.get('challenges', {})
    require(not challenges.get('http', {}).get('disabled', False), 'HTTP-01 备选验证被关闭')
    require(not challenges.get('tls-alpn', {}).get('disabled', False), 'TLS-ALPN-01 验证被关闭')
    def walk(x):
        if isinstance(x, dict):
            require(x.get('handler') != 'reverse_proxy', '预留入口不应包含任何上游代理')
            for v in x.values():
                walk(v)
        elif isinstance(x, list):
            for v in x:
                walk(v)
    walk(c)
    print('通过：80/443、回环管理 API、Let’s Encrypt shortlived、TLS-ALPN-01/HTTP-01 和无应用上游配置。')


if __name__ == '__main__':
    if sys.argv[1] == 'app':
        check_app(Path(sys.argv[2]))
    elif sys.argv[1] == 'caddy':
        check_caddy(Path(sys.argv[2]))
    elif sys.argv[1] == 'acme':
        check_acme()
    else:
        raise SystemExit('Usage: check-config.py app BACKUP_DIR | caddy JSON_FILE | acme < DIRECTORY_JSON')
