#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
export LC_ALL=C

base=/opt/xhttp-origin
conf_dir=/etc/xhttp-origin
state=/var/lib/xhttp-origin
caddyfile=$conf_dir/Caddyfile
legacy_caddyfile=/etc/caddy/Caddyfile
xray_service=xhttp-origin.service
caddy_service=xhttp-origin-caddy.service
unit_dir=/etc/systemd/system
marker='# managed by install-xhttp-origin.sh'
default_xray=v26.12.31
default_caddy=v2.11.9
work=''
rollback=0

usage() {
    cat <<'EOF'
用法：
  sudo bash install-xhttp-origin.sh                   # 中文交互菜单
  sudo bash install-xhttp-origin.sh EDGE_DOMAIN [选项]

安装选项：
  --origin-domain FQDN  源站域名；默认 origin.EDGE_DOMAIN
  --reuse-client FILE   从已有的 Xray 客户端 JSON 继承原 UUID 和 XHTTP 路径
  --version TAG|latest  指定 Xray 发布标签；也可显式选最新，默认使用固定版本
  --plan                只打印部署计划，不修改系统；无需 root

快捷命令：
  --status              查看当前安装的服务和源站 HTTPS 状态
  --show-link           在终端显示导入链接（含凭据，需 root）
  --interactive        显式进入交互菜单
  -h, --help           显示此说明

支持 Debian 12/13、Ubuntu 22.04/24.04/26.04 LTS、Fedora 43–45，
以及 Rocky Linux / AlmaLinux / RHEL / CentOS Stream 9/10。
需要 systemd 和 x86_64 或 arm64。源站域名请先做仅 DNS 解析，开放公网 TCP 80/443。
脚本不修改 DNS、CDN、防火墙或 SSH。
EOF
    printf '默认版本：Xray %s，Caddy %s。\n' "$default_xray" "$default_caddy"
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
    local d=$1 edge=$2 origin=$3 prior=$4 release=$5 caddy_release=${6:-}
    python3 - "$d" "$edge" "$origin" "$prior" "$release" "$marker" "$caddy_release" <<'PY'
import json
import re
import secrets
import sys
import uuid
from pathlib import Path
from urllib.parse import quote, urlencode

directory, edge, origin, source, version, marker, caddy_version = sys.argv[1:]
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
write_json("deployment.json", {"edge_domain": edge, "origin_domain": origin,
                             "version": version, "caddy_version": caddy_version})
q = urlencode(dict(encryption="none", security="tls", sni=edge, alpn="h2,http/1.1",
                   type="xhttp", host=edge, path=path, mode="packet-up"), quote_via=quote)
(d / "vless-uri.txt").write_text(f"vless://{uid}@{edge}:443?{q}#XHTTP-{edge}\n")
(d / "Caddyfile").write_text(f"""{marker}
{{
	admin off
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

backend_for() {
    local distro=$1 ver=$2 major
    major=${ver%%.*}
    case "$distro:$ver" in
        debian:12|debian:13|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04)
            printf '%s\n' apt; return ;;
    esac
    case "$distro:$major" in
        fedora:43|fedora:44|fedora:45|rocky:9|rocky:10|almalinux:9|almalinux:10|rhel:9|rhel:10|centos:9|centos:10)
            printf '%s\n' dnf; return ;;
        *) return 1 ;;
    esac
}

missing_dependencies() {
    local backend=$1 ip_package tool
    local -a deps=()
    case "$backend" in
        apt) ip_package=iproute2 ;;
        dnf) ip_package=iproute ;;
        *) return 1 ;;
    esac
    if [[ ! -s /etc/ssl/certs/ca-certificates.crt && ! -s /etc/pki/tls/certs/ca-bundle.crt ]]; then
        deps+=(ca-certificates)
    fi
    if ! command -v ss >/dev/null; then deps+=("$ip_package"); fi
    if ! command -v flock >/dev/null; then deps+=(util-linux); fi
    for tool in curl python3 unzip tar gzip; do
        if ! command -v "$tool" >/dev/null; then deps+=("$tool"); fi
    done
    if (( ${#deps[@]} > 0 )); then printf '%s\n' "${deps[@]}"; fi
    return 0
}

fetch_dependencies() {
    local backend=$1
    shift
    (( $# )) || return 0
    case "$backend" in
        apt)
            apt-get update
            DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l \
                apt-get install -y --no-install-recommends --no-upgrade "$@"
            ;;
        dnf) dnf install -y "$@" ;;
        *) die '未知的软件包管理方式。' ;;
    esac
}

assert_ports() {
    local listeners
    listeners=$(ss -H -ltn '( sport = :80 or sport = :443 or sport = :18080 )') ||
        die '端口检查失败。'
    [[ -z "$listeners" ]] || die 'TCP 80、443 或 18080 已被占用，未停止任何现有服务。'
}

is_release_tag() {
    [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z-]+)*$ ]]
}

fetch() {
    curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 --connect-timeout 8 --max-time 180 "$@"
}

xray_release() {
    local requested=$1 final tag
    if [[ "$requested" != latest ]]; then
        printf '%s\n' "${requested:-$default_xray}"
        return
    fi
    final=$(fetch -o /dev/null -w '%{url_effective}' https://github.com/XTLS/Xray-core/releases/latest) || return 1
    [[ "$final" == https://github.com/XTLS/Xray-core/releases/tag/* ]] || return 1
    tag=${final##*/}
    is_release_tag "$tag" || return 1
    printf '%s\n' "$tag"
}

download_xray() {
    local release=$1 arch=$2 dir=$3 asset digest url
    case "$arch" in
        amd64) asset=Xray-linux-64.zip ;;
        arm64) asset=Xray-linux-arm64-v8a.zip ;;
        *) return 1 ;;
    esac
    url="https://github.com/XTLS/Xray-core/releases/download/$release/$asset"
    case "$release:$arch" in
        "$default_xray:amd64") digest=0bbcb82064445b3bac014f36769a5edb0450572648663980b37348c4ecd2b6dd ;;
        "$default_xray:arm64") digest=4ec39fc76592cc756f213157852600e2b973721367f84cae63015ddffa8b3b03 ;;
        *)
            fetch "$url.dgst" -o "$dir/xray.dgst" || return 1
            digest=$(awk -F '= *' '/^SHA2-256=/{sub(/\r$/, "", $2); print $2}' "$dir/xray.dgst")
            ;;
    esac
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
    fetch "$url" -o "$dir/xray.zip" || return 1
    printf '%s  %s\n' "$digest" "$dir/xray.zip" | sha256sum --check --status
}

download_caddy() {
    local arch=$1 dir=$2 asset digest
    asset="caddy_${default_caddy#v}_linux_$arch.tar.gz"
    case "$arch" in
        amd64) digest=5b8cb7faf8726a2028ad96a66e54e6e81e8f361bc6175e5d22bbd997cc5177fb ;;
        arm64) digest=5e377cff994fc9362a6fcf695c53f226cfca3a3ef85bd3a3687cf252d6310165 ;;
        *) return 1 ;;
    esac
    fetch "https://github.com/caddyserver/caddy/releases/download/$default_caddy/$asset" -o "$dir/caddy.tar.gz" || return 1
    printf '%s  %s\n' "$digest" "$dir/caddy.tar.gz" | sha256sum --check --status
}

write_units() {
    local dir=$1
    cat >"$dir/xhttp-origin.service" <<'EOF'
[Unit]
Description=VLESS XHTTP loopback origin
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
DynamicUser=yes
LoadCredential=server.json:/etc/xhttp-origin/server.json
Environment=XRAY_LOCATION_ASSET=/opt/xhttp-origin
ExecStart=/opt/xhttp-origin/xray run -config %d/server.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
EOF
    cat >"$dir/xhttp-origin-caddy.service" <<'EOF'
[Unit]
Description=Caddy HTTPS frontend for XHTTP origin
Wants=network-online.target xhttp-origin.service
After=network-online.target xhttp-origin.service

[Service]
Type=notify
DynamicUser=yes
StateDirectory=xhttp-origin-caddy
StateDirectoryMode=0700
Environment=HOME=/var/lib/xhttp-origin-caddy
Environment=XDG_DATA_HOME=/var/lib/xhttp-origin-caddy/data
Environment=XDG_CONFIG_HOME=/var/lib/xhttp-origin-caddy/config
ExecStart=/opt/xhttp-origin/caddy run --config /etc/xhttp-origin/Caddyfile --adapter caddyfile
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
}

cleanup() {
    local status=$?
    trap - EXIT
    set +e
    if (( rollback )); then
        printf '%s\n' '启动未完成，正在撤回本次服务配置；系统依赖和已产生的证书状态会保留。' >&2
        journalctl -u "$xray_service" -u "$caddy_service" -n 18 --no-pager >&2
        systemctl disable --now "$caddy_service" "$xray_service" >/dev/null 2>&1
        rm -- "$unit_dir/$xray_service" "$unit_dir/$caddy_service" "$caddyfile" "$conf_dir/server.json" \
            "$base/xray" "$base/geoip.dat" "$base/caddy" \
            "$state/deployment.json" "$state/xray-client.json" "$state/vless-uri.txt" 2>/dev/null
        rmdir -- "$conf_dir" "$base" "$state" 2>/dev/null
        systemctl daemon-reload
    fi
    if [[ -n "$work" && -d "$work" ]]; then
        rm -r -- "$work"
    fi
    exit "$status"
}

read_deployment() {
    local manifest=$1
    python3 - "$manifest" <<'PY'
import json
import re
import sys
from pathlib import Path
d = json.loads(Path(sys.argv[1]).read_text())
for key in ("edge_domain", "origin_domain", "version"):
    value = d[key]
    if not isinstance(value, str) or not re.fullmatch(r"[a-zA-Z0-9.-]+", value):
        sys.exit(f"部署记录字段无效：{key}")
print(d["edge_domain"], d["origin_domain"], d["version"],
      "standalone" if "caddy_version" in d else "legacy")
PY
}

check_status() {
    local origin=$1 active_frontend=$2 attempt body
    systemctl is-active --quiet "$xray_service" || die "Xray 服务未运行：journalctl -u $xray_service -n 60"
    systemctl is-active --quiet "$active_frontend" || die "Caddy 服务未运行：journalctl -u $active_frontend -n 60"
    printf '客户端文件（仅 root 可读）：%s/{xray-client.json,vless-uri.txt}\n' "$state"
    printf '%s\n' '如需在终端显示导入链接，另运行 sudo bash install-xhttp-origin.sh --show-link。'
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
    printf '服务已安装，但 HTTPS 尚未验证。请检查源站 DNS、TCP 80/443 和 journalctl -u %s -n 60。\n' "$active_frontend" >&2
    return 2
}

existing_deployment() {
    local info saved_edge saved_origin saved_version install_type active_frontend active_conf
    local expected_edge=${1:-} expected_origin=${2:-} expected_version=${3:-}
    [[ "$EUID" -eq 0 ]] || die '请用 sudo 或 root 查看部署状态。'
    [[ -f "$state/deployment.json" ]] || die '未找到本脚本的安装记录。'
    info=$(read_deployment "$state/deployment.json") || die '读取安装记录失败。'
    read -r saved_edge saved_origin saved_version install_type <<< "$info"
    if [[ -n "$expected_edge" ]]; then
        [[ "$saved_edge" == "$expected_edge" && "$saved_origin" == "$expected_origin" &&
            ( -z "$expected_version" || "$expected_version" == latest || "$saved_version" == "$expected_version" ) ]] ||
            die '已有部署的域名或版本不同；现有服务未被覆盖。'
    fi
    case "$install_type" in
        standalone) active_frontend=$caddy_service; active_conf=$caddyfile ;;
        legacy) active_frontend=caddy.service; active_conf=$legacy_caddyfile ;;
        *) die '未知的 Caddy 安装方式。' ;;
    esac
    grep -Fqx -- "$marker" "$active_conf" || die '现有 Caddyfile 不带本脚本的配置标记。'
    printf '已有部署：%s → %s，Xray %s。未修改服务或凭据。\n' "$saved_edge" "$saved_origin" "$saved_version"
    check_status "$saved_origin" "$active_frontend"
}

show_link() {
    [[ "$EUID" -eq 0 ]] || die '请用 sudo 或 root 查看导入链接。'
    [[ -f "$state/vless-uri.txt" && ! -L "$state/vless-uri.txt" ]] || die '未找到导入链接。'
    printf '%s\n' '下方链接含节点凭据，请勿公开分享。' >&2
    cat -- "$state/vless-uri.txt"
}

tty_ask() {
    printf '%s' "$1" >&3
    IFS= read -r "$2" <&3
}

interactive() {
    local choice edge origin prior version answer
    local -a args
    { exec 3<>/dev/tty; } 2>/dev/null || die '当前没有交互终端；请传入入口域名，或使用 --help。'
    while :; do
        printf '\n%s\n' '========== Caddy + Xray XHTTP 源站 ==========' \
            '1) 安装 / 检查原有部署' '2) 查看服务与源站 HTTPS 状态' \
            '3) 显示客户端导入链接（含凭据）' '4) 只预览部署计划' '0) 退出' >&3
        tty_ask '请选择 [1-4 / 0]：' choice || return 0
        case "$choice" in
            1|4) break ;;
            2) existing_deployment; return ;;
            3)
                tty_ask '在此终端显示含凭据的链接？[y/N]：' answer || return 0
                if [[ "$answer" == y || "$answer" == Y ]]; then show_link; fi
                return ;;
            0) return 0 ;;
            *) printf '%s\n' '请输入菜单中的数字。' >&3 ;;
        esac
    done
    tty_ask '入口域名（例如 edge.example.com）：' edge || return 0
    [[ -n "$edge" ]] || die '入口域名为必填项。'
    tty_ask "源站域名 [origin.$edge]：" origin || return 0
    tty_ask '迁移旧节点时输入旧客户端 JSON 路径；新部署直接回车：' prior || return 0
    tty_ask 'Xray 版本〔回车用固定版本；填 latest 则选择最新〕：' version || return 0
    args=("$edge")
    if [[ -n "$origin" ]]; then args+=(--origin-domain "$origin"); fi
    if [[ -n "$prior" ]]; then args+=(--reuse-client "$prior"); fi
    if [[ -n "$version" ]]; then args+=(--version "$version"); fi
    if (( choice == 4 )); then main "${args[@]}" --plan; return; fi
    main "${args[@]}" --plan
    printf '%s\n' '请确认源站 DNS 和公网 TCP 80/443 已准备好。安装不会覆盖正在运行的其他站点。' >&3
    tty_ask '开始安装或检查？[y/N]：' answer || return 0
    if [[ "$answer" == y || "$answer" == Y ]]; then
        main "${args[@]}"
    else
        printf '%s\n' '已取消，本机未修改。' >&3
    fi
}

main() {
    local edge='' origin='' prior='' version='' plan=0 backend platform arch
    local release path systemd_name systemd_version lockfd deps
    local -a missing=()
    if (( $# == 0 )); then interactive; return; fi
    if (( $# == 1 )); then
        case "$1" in
            --status) existing_deployment; return ;;
            --show-link) show_link; return ;;
            --interactive) interactive; return ;;
        esac
    fi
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
    [[ -z "$version" || "$version" == latest ]] || is_release_tag "$version" ||
        die 'Xray 标签格式错误，例如 v26.12.31 或 latest。'
    [[ -z "$prior" || ( -f "$prior" && -r "$prior" ) ]] || die '旧客户端 JSON 读取失败。'
    printf '入口：%s\n源站：%s\nXray：%s\nCaddy：%s\n' "$edge" "$origin" "${version:-$default_xray}" "$default_caddy"
    if [[ -n "$prior" ]]; then printf '%s\n' '凭据：从旧客户端 JSON 继承（不显示内容）'; fi
    if (( plan )); then
        printf '%s\n' '仅预览：不会修改服务器或请求 DNS/CDN API。'
        return 0
    fi

    [[ "$EUID" -eq 0 ]] || die '请用 sudo 或 root 运行。'
    [[ -r /etc/os-release && -d /run/systemd/system ]] || die '需要一台以 systemd 启动的 Linux 服务器。'
    # /etc/os-release 由操作系统维护。
    backend=$( . /etc/os-release; backend_for "${ID:-}" "${VERSION_ID:-}" ) ||
        die '当前发行版或版本不在支持列表中，请看 --help。'
    platform=$( . /etc/os-release; printf '%s' "${PRETTY_NAME:-Linux}" )
    read -r systemd_name systemd_version _ < <(systemctl --version)
    [[ "$systemd_name" == systemd && "$systemd_version" =~ ^[0-9]+$ ]] &&
        (( 10#$systemd_version >= 247 )) || die '需要 systemd 247 或更高版本。'

    case "$(uname -m)" in
        x86_64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) die '暂不支持此 CPU 架构，仅支持 x86_64 / arm64。' ;;
    esac

    if [[ -f "$state/deployment.json" ]]; then
        existing_deployment "$edge" "$origin" "$version"
        return
    fi
    printf '系统：%s（%s / %s）\n' "$platform" "$backend" "$arch"
    if command -v ss >/dev/null; then assert_ports; fi
    printf '%s\n' '[1/4] 准备系统依赖'
    deps=$(missing_dependencies "$backend") || die '识别系统依赖失败。'
    if [[ -n "$deps" ]]; then
        mapfile -t missing <<< "$deps"
        fetch_dependencies "$backend" "${missing[@]}"
    fi
    for path in flock ss curl python3 unzip tar gzip sha256sum; do
        command -v "$path" >/dev/null || die "系统依赖未就绪：$path"
    done
    exec {lockfd}>/run/xhttp-origin-installer.lock
    flock -n "$lockfd" || die '已有另一个安装进程在运行。'
    for path in "$base" "$conf_dir" "$state" "$unit_dir/$xray_service" "$unit_dir/$caddy_service"; do
        [[ ! -e "$path" && ! -L "$path" ]] ||
            die "已存在 $path；为避免覆盖现有服务，已停止。"
    done
    assert_ports
    work=$(mktemp -d)
    trap cleanup EXIT

    printf '%s\n' '[2/4] 下载官方 Xray / Caddy 并校验 SHA-256'
    release=$(xray_release "$version") || die '获取最新 Xray 标签失败；可重试，或使用默认固定版本。'
    download_xray "$release" "$arch" "$work" || die '下载或校验 Xray 失败。'
    download_caddy "$arch" "$work" || die '下载或校验 Caddy 失败。'
    unzip -p "$work/xray.zip" xray >"$work/xray"
    unzip -p "$work/xray.zip" geoip.dat >"$work/geoip.dat"
    tar -xOzf "$work/caddy.tar.gz" caddy >"$work/caddy"
    chmod 0700 "$work/xray" "$work/caddy"

    printf '%s\n' '[3/4] 生成并验证配置'
    render "$work" "$edge" "$origin" "$prior" "$release" "$default_caddy"
    XRAY_LOCATION_ASSET="$work" "$work/xray" run -test -config "$work/server.json"
    XRAY_LOCATION_ASSET="$work" "$work/xray" run -test -config "$work/xray-client.json"
    XDG_DATA_HOME="$work/validate-data" XDG_CONFIG_HOME="$work/validate-config" \
        "$work/caddy" validate --adapter caddyfile --config "$work/Caddyfile"
    write_units "$work"
    assert_ports

    printf '%s\n' '[4/4] 安装并启动 systemd 服务'
    rollback=1
    install -d -m 0755 "$base" "$conf_dir"
    install -d -m 0700 "$state"
    install -m 0755 "$work/xray" "$work/caddy" "$base/"
    install -m 0644 "$work/geoip.dat" "$base/"
    install -m 0600 "$work/server.json" "$conf_dir/server.json"
    install -m 0644 "$work/Caddyfile" "$caddyfile"
    install -m 0644 "$work/$xray_service" "$work/$caddy_service" "$unit_dir/"
    install -m 0600 "$work/xray-client.json" "$work/vless-uri.txt" "$work/deployment.json" "$state/"
    systemctl daemon-reload
    systemctl enable --now "$xray_service" "$caddy_service"
    sleep 1
    systemctl is-active --quiet "$xray_service"
    systemctl is-active --quiet "$caddy_service"
    rollback=0
    printf '已部署 Xray %s 和 Caddy %s。\n' "$release" "$default_caddy"
    check_status "$origin" "$caddy_service"
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
