#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
export LC_ALL=C

base=/opt/xhttp-origin
conf_dir=/etc/xhttp-origin
state=/var/lib/xhttp-origin
caddyfile=/etc/caddy/Caddyfile
unit=/etc/systemd/system/xhttp-origin.service
marker='# managed by install-xhttp-origin.sh'
account=xhttp-origin
work=''
rollback=0

usage() {
    cat <<'EOF'
用法：sudo bash install-xhttp-origin.sh EDGE_DOMAIN [选项]
  --origin-domain FQDN  源站域名；默认 origin.EDGE_DOMAIN
  --reuse-client FILE   从已有的 Xray 客户端 JSON 继承原 UUID 和 XHTTP 路径
  --version TAG         指定 Xray-core 发布标签，例如 v26.12.31；默认 GitHub 最新发布
  --plan                只打印部署计划，不安装软件、不写文件；无需 root
  -h, --help           显示此说明

支持 Debian 12/13（amd64 / arm64，systemd）。请先给源站域名加 DNS-only A 记录，
并确保公网 TCP 80 / 443 可达。脚本不修改 Cloudflare、AxisNow、防火墙或 SSH。
EOF
}

die() { printf '错误：%s\n' "$*" >&2; exit 1; }

check_domain() {
    local name=$1 label
    local -a parts
    [[ ${#name} -le 253 && "$name" == *.* && "$name" =~ ^[a-z0-9.-]+$ &&
        "$name" != .* && "$name" != *. && "$name" != *..* ]] || die "无效域名：$name"
    IFS=. read -r -a parts <<< "$name"
    for label in "${parts[@]}"; do
        [[ "$label" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "无效域名：$name"
    done
    [[ ! "$label" =~ ^[0-9]+$ ]] || die "请填写域名，不是 IP：$name"
}

render() {
    local d=$1 edge=$2 origin=$3 prior=$4 release=$5
    python3 - "$d" "$edge" "$origin" "$prior" "$release" "$marker" <<'PY'
import json
import re
import secrets
import sys
import uuid
from pathlib import Path
from urllib.parse import quote, urlencode

directory, edge, origin, source, version, marker = sys.argv[1:]
d = Path(directory)
uid = str(uuid.uuid4())
path = "/xhttp/" + secrets.token_hex(10)
if source:
    try:
        previous = json.loads(Path(source).read_text())
        outbound = next(o for o in previous["outbounds"] if o["protocol"] == "vless")
        stream = outbound["streamSettings"]
        xhttp = stream["xhttpSettings"]
        settings = outbound["settings"]
        if "vnext" in settings:
            servers = settings["vnext"]
            if len(servers) != 1:
                raise ValueError
            users = servers[0]["users"]
        else:
            users = [settings]
        if (stream["network"] != "xhttp" or xhttp["mode"] != "packet-up"
                or stream["security"] != "tls"
                or stream["tlsSettings"]["serverName"].lower() != edge
                or xhttp["host"].lower() != edge
                or len(users) != 1 or users[0].get("flow")
                or users[0].get("encryption", "none") != "none"):
            raise ValueError
        uid = str(uuid.UUID(users[0]["id"]))
        path = xhttp["path"].rstrip("/")
        if not re.fullmatch(r"(?:/[a-zA-Z0-9_-]{1,100}){1,5}", path):
            raise ValueError
        if path == "/healthz" or path.startswith("/healthz/") or len(path) > 255:
            raise ValueError
    except (KeyError, IndexError, StopIteration, TypeError, AttributeError, ValueError, OSError):
        sys.exit("旧客户端 JSON 不符合本脚本的迁移格式，或入口 Host / SNI 不匹配。")

def write_json(filename, obj):
    (d / filename).write_text(json.dumps(obj, indent=2) + "\n")

server = {
    "log": {"loglevel": "warning"},
    "inbounds": [{
        "tag": "xhttp-in", "listen": "127.0.0.1", "port": 18080, "protocol": "vless",
        "settings": {"clients": [{"id": uid}], "decryption": "none"},
        "streamSettings": {
            "network": "xhttp", "security": "none",
            "xhttpSettings": {"path": path, "mode": "packet-up"}
        },
    }],
    "outbounds": [
        {"tag": "direct", "protocol": "freedom",
         "streamSettings": {"sockopt": {"domainStrategy": "UseIP"}}},
        {"tag": "blocked", "protocol": "blackhole"}
    ],
    "routing": {
        "domainStrategy": "IPOnDemand",
        "rules": [
            {"type": "field", "inboundTag": ["xhttp-in"], "outboundTag": "blocked",
             "ip": ["geoip:private", "169.254.0.0/16", "fc00::/7", "fe80::/10"]},
            {"type": "field", "inboundTag": ["xhttp-in"], "outboundTag": "blocked",
             "network": "tcp,udp", "port": "25"}
        ]
    }
}
client = {
    "log": {"loglevel": "warning"},
    "inbounds": [{"listen": "127.0.0.1", "port": 17887,
                  "protocol": "socks", "settings": {"udp": False}}],
    "outbounds": [{
        "protocol": "vless",
        "settings": {"address": edge, "port": 443, "id": uid, "encryption": "none"},
        "streamSettings": {
            "network": "xhttp", "security": "tls",
            "tlsSettings": {"serverName": edge, "alpn": ["h2", "http/1.1"]},
            "xhttpSettings": {"host": edge, "path": path, "mode": "packet-up"}
        }
    }]
}
# The newer releases support the direct outbound firewall; keep the legacy
# restrictions when the operator pins a known older Xray release.
parts = tuple(map(int, re.match(r"v([0-9]+)\.([0-9]+)\.([0-9]+)", version).groups()))
if parts >= (26, 12, 31):
    server["outbounds"] = [{
        "tag": "direct", "protocol": "freedom",
        "settings": {"firewall": [
            {"action": "block", "ip": ["geoip:private", "169.254.0.0/16", "fc00::/7", "fe80::/10"]},
            {"action": "block", "network": "tcp,udp", "port": "25"},
        ]},
        "streamSettings": {"sockopt": {"domainStrategy": "UseIP"}}
    }]
    server.pop("routing")
write_json("server.json", server)
write_json("xray-client.json", client)
write_json("deployment.json", {"edge_domain": edge, "origin_domain": origin, "version": version})
q = urlencode(dict(encryption="none", security="tls", sni=edge, alpn="h2,http/1.1",
                   type="xhttp", host=edge, path=path, mode="packet-up"), quote_via=quote)
(d / "vless-uri.txt").write_text(f"vless://{uid}@{edge}:443?{q}#XHTTP-{edge}\n")
(d / "Caddyfile").write_text(f"""{marker}
{{
	servers {{
		protocols h1 h2
	}}
}}

{origin} {{
	header Cache-Control "private, no-store, no-transform"
	@xhttp path {path} {path}/*
	handle @xhttp {{
		reverse_proxy 127.0.0.1:18080 {{
			flush_interval -1
		}}
	}}
	handle /healthz {{
		respond "xhttp-origin-ok" 200
	}}
	handle {{
		respond 404
	}}
}}
""")
PY
}

cleanup() {
    local status=$?
    trap - EXIT
    set +e
    if (( rollback )); then
        printf '%s\n' '启动未完成，正在撤回本次服务配置；已安装的软件包会保留。' >&2
        systemctl disable --now xhttp-origin.service >/dev/null 2>&1
        if [[ -f "$work/Caddyfile.package" ]]; then
            install -m 0644 "$work/Caddyfile.package" "$caddyfile"
            systemctl stop caddy >/dev/null 2>&1
        fi
        rm -- "$unit" "$conf_dir/server.json" "$base/xray" "$base/geoip.dat" \
            "$state/deployment.json" "$state/xray-client.json" "$state/vless-uri.txt" 2>/dev/null
        rmdir -- "$conf_dir" "$base" "$state" 2>/dev/null
        systemctl daemon-reload
    fi
    if [[ -n "$work" && -d "$work" ]]; then
        rm -r -- "$work"
    fi
    exit "$status"
}

check_status() {
    local origin=$1 attempt body
    systemctl is-active --quiet xhttp-origin.service || die 'Xray 服务未运行：journalctl -u xhttp-origin -n 60'
    systemctl is-active --quiet caddy.service || die 'Caddy 服务未运行：journalctl -u caddy -n 60'
    printf '客户端文件（仅 root 可读）：%s/{xray-client.json,vless-uri.txt}\n' "$state"
    printf '正在通过本机 127.0.0.1 验证源站 HTTPS：https://%s/healthz\n' "$origin"
    for (( attempt=1; attempt<=8; attempt++ )); do
        if body=$(curl --noproxy '*' -fsS --connect-timeout 3 --max-time 5 \
                --resolve "$origin:443:127.0.0.1" "https://$origin/healthz" 2>/dev/null) &&
                [[ "$body" == xhttp-origin-ok ]]; then
            printf '%s\n' '源站 HTTPS 验证通过。接下来按说明配置 CDN 和边缘证书。'
            return 0
        fi
        if (( attempt < 8 )); then sleep 3; fi
    done
    printf '%s\n' '服务已安装，但源站 HTTPS 尚未验证。请检查 DNS、TCP 80/443 和 journalctl -u caddy -n 60；修正后重跑同一命令。' >&2
    return 2
}

package_caddyfile() {
    local expected actual
    [[ -f "$caddyfile" && ! -L "$caddyfile" ]] || return 1
    expected=$(dpkg-query -W -f='${Conffiles}' caddy 2>/dev/null |
        awk '$1=="/etc/caddy/Caddyfile" {print $2; exit}')
    [[ -n "$expected" ]] || return 1
    actual=$(md5sum "$caddyfile" | awk '{print $1}')
    [[ "$expected" == "$actual" ]]
}

main() {
    local edge='' origin='' prior='' version='' plan=0 arch asset endpoint
    local release digest url listener
    while (( $# )); do
        case $1 in
            -h|--help) usage; return 0 ;;
            --plan) plan=1; shift ;;
            --origin-domain|--reuse-client|--version)
                (( $# >= 2 )) && [[ -n "$2" && "$2" != --* ]] || die "$1 缺少值"
                case $1 in
                    --origin-domain) origin=$2 ;;
                    --reuse-client) prior=$2 ;;
                    --version) version=$2 ;;
                esac
                shift 2 ;;
            -*) die "未知参数：$1" ;;
            *) [[ -z "$edge" ]] || die "多余参数：$1"; edge=$1; shift ;;
        esac
    done
    [[ -n "$edge" ]] || { usage >&2; return 1; }
    edge=$(printf '%s' "$edge" | tr '[:upper:]' '[:lower:]')
    origin=$(printf '%s' "${origin:-origin.$edge}" | tr '[:upper:]' '[:lower:]')
    check_domain "$edge"
    check_domain "$origin"
    [[ "$edge" != "$origin" ]] || die '入口域名和源站域名必须不同。'
    [[ -z "$version" || "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z-]+)*$ ]] ||
        die 'Xray 标签格式错误，例如 v26.12.31。'
    [[ -z "$prior" || -r "$prior" ]] || die '旧客户端 JSON 读取失败。'
    printf '入口：%s\n源站：%s\nXray：%s\n' "$edge" "$origin" "${version:-最新官方发布}"
    if (( plan )); then
        printf '%s\n' '仅预览：不会修改服务器或请求 DNS/CDN API。'
        return 0
    fi

    [[ "$EUID" -eq 0 ]] || die '请用 sudo 或 root 运行。'
    [[ -r /etc/os-release && -d /run/systemd/system ]] || die '需要带 systemd 的 Debian。'
    # /etc/os-release 由操作系统维护。
    . /etc/os-release
    [[ "$ID" == debian && ( "$VERSION_ID" == 12 || "$VERSION_ID" == 13 ) ]] ||
        die '仅支持 Debian 12/13。'
    command -v ss >/dev/null || die '缺少 ss，请先安装 iproute2。'

    if [[ -f "$state/deployment.json" ]]; then
        grep -Fqx "$marker" "$caddyfile" || die '现有 Caddyfile 不是此脚本生成的，已停止。'
        python3 - "$state/deployment.json" "$edge" "$origin" "$version" <<'PY'
import json
import sys
from pathlib import Path
d = json.loads(Path(sys.argv[1]).read_text())
edge, origin, version = sys.argv[2:]
if (d["edge_domain"], d["origin_domain"]) != (edge, origin) or (version and version != d["version"]):
    sys.exit("已有部署的域名或版本不同。为了保留现有服务，本脚本不覆盖。")
print(f'已有部署（{d["version"]}）：保留现有凭据，不重装。')
PY
        check_status "$origin"
        return
    fi
    for listener in "$base" "$conf_dir" "$state" "$unit"; do
        [[ ! -e "$listener" && ! -L "$listener" ]] ||
            die "已存在 $listener；为避免覆盖现有服务，已停止。"
    done
    if [[ -e "$caddyfile" || -L "$caddyfile" ]]; then
        package_caddyfile || die '已有自定义 Caddyfile；请用新机器部署或手动合并配置。'
        if systemctl is-active --quiet caddy; then
            die 'Caddy 已在运行；确认它只在使用包的默认站点后，先手动停止，再重跑。'
        fi
    fi
    listener=$(ss -H -ltn '( sport = :80 or sport = :443 or sport = :18080 )')
    [[ -z "$listener" ]] || die 'TCP 80、443 或 18080 已被占用，未停止任何现有服务。'

    arch=$(dpkg --print-architecture)
    case $arch in
        amd64) asset=Xray-linux-64.zip ;;
        arm64) asset=Xray-linux-arm64-v8a.zip ;;
        *) die "暂不支持架构：$arch" ;;
    esac
    work=$(mktemp -d)
    trap cleanup EXIT

    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl caddy python3 unzip
    package_caddyfile || die '安装后发现非默认 Caddyfile，已停止。'
    install -m 0644 "$caddyfile" "$work/Caddyfile.package"
    # apt may have started its default site on a fresh server. Do not leave
    # that site running while the real config is prepared.
    systemctl stop caddy.service
    endpoint=https://api.github.com/repos/XTLS/Xray-core/releases/latest
    if [[ -n "$version" ]]; then endpoint="https://api.github.com/repos/XTLS/Xray-core/releases/tags/$version"; fi
    local -a fetch=(curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 --connect-timeout 8 --max-time 180)
    "${fetch[@]}" "$endpoint" -o "$work/release.json"
    python3 - "$work/release.json" "$asset" >"$work/asset-info" <<'PY'
import json
import re
import sys
from pathlib import Path
j = json.loads(Path(sys.argv[1]).read_text())
asset = sys.argv[2]
tag = j["tag_name"]
if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+(?:[.-][0-9A-Za-z-]+)*", tag) or j.get("draft"):
    sys.exit("发布标签无效。")
a = next((a for a in j["assets"] if a["name"] == asset), None)
url = f"https://github.com/XTLS/Xray-core/releases/download/{tag}/{asset}"
if a is None or a.get("browser_download_url") != url:
    sys.exit("官方发布中没有对应的架构文件。")
if not re.fullmatch(r"sha256:[0-9a-f]{64}", a.get("digest") or ""):
    sys.exit("官方发布未提供 SHA-256；请选择另一个发布标签。")
print(tag, a["digest"][7:], url)
PY
    read -r release digest url < "$work/asset-info"
    "${fetch[@]}" "$url" -o "$work/xray.zip"
    printf '%s  %s\n' "$digest" "$work/xray.zip" | sha256sum --check --status ||
        die '官方 Xray 文件的 SHA-256 校验失败。'
    unzip -q "$work/xray.zip" xray geoip.dat -d "$work"
    chmod 0700 "$work/xray"

    render "$work" "$edge" "$origin" "$prior" "$release"
    XRAY_LOCATION_ASSET="$work" "$work/xray" run -test -config "$work/server.json"
    XRAY_LOCATION_ASSET="$work" "$work/xray" run -test -config "$work/xray-client.json"
    caddy validate --adapter caddyfile --config "$work/Caddyfile"

    if ! getent group "$account" >/dev/null; then groupadd --system "$account"; fi
    if ! id "$account" >/dev/null 2>&1; then
        useradd --system --gid "$account" --no-create-home --shell /usr/sbin/nologin "$account"
    fi
    cat >"$work/xhttp-origin.service" <<'EOF'
[Unit]
Description=VLESS XHTTP loopback origin
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=xhttp-origin
Group=xhttp-origin
Environment=XRAY_LOCATION_ASSET=/opt/xhttp-origin
ExecStart=/opt/xhttp-origin/xray run -config /etc/xhttp-origin/server.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
EOF

    rollback=1
    install -d -m 0755 "$base"
    install -d -m 0750 -o root -g "$account" "$conf_dir"
    install -d -m 0700 "$state"
    install -m 0755 "$work/xray" "$base/xray"
    install -m 0644 "$work/geoip.dat" "$base/geoip.dat"
    install -m 0640 -o root -g "$account" "$work/server.json" "$conf_dir/server.json"
    install -m 0644 "$work/xhttp-origin.service" "$unit"
    install -m 0644 "$work/Caddyfile" "$caddyfile"
    install -m 0600 "$work/xray-client.json" "$work/vless-uri.txt" "$work/deployment.json" "$state/"
    systemctl daemon-reload
    systemctl enable --now xhttp-origin.service
    systemctl enable caddy.service
    systemctl reload-or-restart caddy.service
    sleep 1
    systemctl is-active --quiet xhttp-origin.service
    systemctl is-active --quiet caddy.service
    rollback=0
    printf '已部署 Xray %s。\n' "$release"
    check_status "$origin"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
