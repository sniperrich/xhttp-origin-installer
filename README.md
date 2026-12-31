# Caddy + Xray XHTTP：换落地机部署手册

这个脚本把 **Caddy + Xray XHTTP 源站**装到一台新的 systemd Linux 服务器上：

`客户端 → CDN HTTPS → Caddy HTTPS → 127.0.0.1:18080 的 Xray → 目标站`

公网入口是 `edge.example.com`，源站默认是 `origin.edge.example.com`。Xray 使用 VLESS、`xhttp`、`packet-up`；Caddy 自动管理源站证书，只转发脚本生成的 XHTTP 路径，并关闭响应缓冲。脚本不内置服务器 IP、密码或节点凭据，也不会修改 DNS、CDN、SSH 或防火墙。

## 支持系统

| 系统 | 支持版本 |
|---|---|
| Debian | 12、13 |
| Ubuntu LTS | 22.04、24.04、26.04 |
| Fedora | 43、44、45 |
| Rocky Linux / AlmaLinux / RHEL / CentOS Stream | 9、10 |

支持 `x86_64` 和 `arm64`。需要已经用 **systemd 247+** 启动的系统，以及可用的系统软件源和 GitHub 下载连接。Alpine / OpenRC、未运行 systemd 的容器不在范围内。系统包管理器只用于准备依赖；Caddy 和 Xray 使用校验过 SHA-256 的官方发布包，不需要额外的软件源。

## 1. 先在 DNS 托管端准备源站记录

假设你选的入口域名是 `edge.example.com`：

| 类型 | 名称（完整域名） | 内容 | 记录模式 |
|---|---|---|---|
| A | `origin.edge.example.com` | 新落地机的公网 IPv4 | **仅 DNS（不经过代理）** |

如果希望用独立的源站名字，例如 `edge-origin.example.com`，请把 A 记录建在该域名，然后用 `--origin-domain` 传给脚本。只在新机的 IPv6 确实能从公网访问时才加 AAAA；不要留指向旧机器的 AAAA。

服务器需要公网 **TCP 80 / 443** 可达（用于签发证书和 HTTPS 回源），本机 **TCP 18080** 空闲。18080 只监听回环，不开到公网。默认源站 A 记录会公开落地机 IP，这个方案不是源站隐藏方案。

## 2. 运行交互安装器

在**新落地机**上下载并运行：

```bash
curl -fL -o install-xhttp-origin.sh https://raw.githubusercontent.com/sniperrich/xhttp-origin-installer/main/install-xhttp-origin.sh
sudo bash ./install-xhttp-origin.sh
```

菜单里选 **安装 / 检查原有部署**，依次输入：

1. **入口域名**：例如 `edge.example.com`。
2. **源站域名**：回车默认 `origin.edge.example.com`，也可以手填。
3. **旧客户端 JSON 路径**：只在迁移时填；全新安装直接回车。
4. **Xray 版本**：回车使用脚本固定版本，也可以填发布标签或 `latest`。

核对计划后输入 `y` 才安装。菜单还可只预览、检查服务及证书、或在确认后显示导入链接。导入链接含节点凭据，请勿截图或公开分享。

### 命令行模式

已有自动化仍可直接传参数，传入域名时不弹菜单：

```bash
sudo bash ./install-xhttp-origin.sh edge.example.com --origin-domain edge-origin.example.com
bash ./install-xhttp-origin.sh edge.example.com --plan
sudo bash ./install-xhttp-origin.sh --status
sudo bash ./install-xhttp-origin.sh --show-link
```

- `--version v26.12.31` 可指定 Xray 发布版本；`--version latest` 显式请求最新。默认固定 Caddy 和 Xray 版本，直接从官方发布下载并校验 SHA-256，不依赖 GitHub API。相同参数重跑只复查现有安装，保留原凭据，不更新二进制。升级请先做好备份，再单独安排。
- 脚本使用自己的 Caddy 实例和配置文件，不改系统原来的 Caddyfile，也不停止其他服务。如果 80、443、18080 已占用，就停止安装。它不会改 DNS、防火墙或 SELinux。
- 两个服务启动后，脚本用源站 SNI 和正常证书校验访问本机 `/healthz`。退出码 **2** 表示服务已经安装，但 HTTPS 暂未验证。检查公网 DNS、TCP 80/443 以及 Caddy 日志后，可重跑或执行 `--status`。
- 客户端文件为 `/var/lib/xhttp-origin/vless-uri.txt` 和 `/var/lib/xhttp-origin/xray-client.json`（仅 root 可读）；可用 SSH/SFTP 私下取回。

从另一台机器确认公网能访问源站：

```bash
curl -fsS https://origin.edge.example.com/healthz
# 预期：xhttp-origin-ok
```

新安装使用 `/etc/xhttp-origin/Caddyfile` 和 `/etc/xhttp-origin/server.json`：

```bash
sudo systemctl status xhttp-origin xhttp-origin-caddy --no-pager
sudo journalctl -u xhttp-origin -u xhttp-origin-caddy -n 100 --no-pager
```

旧版用系统自带的 `caddy.service`。新版安装器能识别该部署并检查状态，不会搬动它的配置、证书或凭据。

## 3. 在任意兼容的 CDN 上接入

选明确允许该用途、支持 HTTPS 回源及原样转发 XHTTP 的服务。各家面板名称不同，配置时核对这些值：

| 配置项 | 示例 |
|---|---|
| 公网入口 / 自定义域名 | `edge.example.com` |
| 客户端连接 | HTTPS 443 |
| 源站地址 | `origin.edge.example.com`；如果面板要求填 IP，则填新落地机公网 IP |
| 回源协议 / 端口 | HTTPS / 443 |
| 回源 HTTP Host / TLS SNI | `origin.edge.example.com`，与源站证书匹配 |

1. 在 CDN 为入口域名申请或绑定证书。若面板要求添加域名验证记录（CNAME 或 TXT），到 DNS 托管端按提示原样填写；服务商要求保留用于续签的就不要删除。
2. 按 CDN 指示设置入口域名解析，一般是 CNAME 指向分配的边缘域名；使用仅 DNS 模式，避免在前面无意再套一层代理。**证书验证记录与业务入口记录是两回事。** 源站 A/AAAA 记录保持直接指向落地机。
3. 对生成的 XHTTP 路径，确保 CDN 原样转发 GET/POST 和完整路径，且支持所需的流式响应。仅针对该路径避免缓存、响应缓冲和交互式挑战；保持回源证书校验正常。
4. 等入口证书有效后，从客户端电脑访问入口。预期返回 `xhttp-origin-ok`；随后导入节点做一次完整请求。健康检查成功只代表 TLS 和回源通了，不等于 VLESS 已验证。

```bash
curl -fsS https://edge.example.com/healthz
```

如果已取得可用的边缘 IP、但不想切公共 DNS，可以先这样验证指定边缘。将 `EDGE_IP` 换成服务商提供的地址：

```bash
curl --resolve 'edge.example.com:443:EDGE_IP' -fsS https://edge.example.com/healthz
```

如果用 Xray 客户端固定边缘，只换连接地址，**TLS SNI、HTTP Host 和 XHTTP 路径都保留原值**。

## 4. 只换落地：保留旧客户端

保留同一个公开入口域名，用**新的源站子域名**提前给新机器签证书，这样旧线不停：

1. 把新域名（例如 `origin-v2.edge.example.com`）的仅 DNS A 记录指向新机。
2. 把原先的 **Xray 客户端 JSON** 私下复制到新机的 `/root/old-xray-client.json`（`0600`）。支持脚本生成的客户端 JSON，以及同结构的旧版单节点 VLESS 配置。
3. 首次安装时执行：

```bash
sudo bash ./install-xhttp-origin.sh edge.example.com \
  --origin-domain origin-v2.edge.example.com \
  --reuse-client /root/old-xray-client.json
```

4. 先验证新源站 HTTPS 及健康检查；然后在 CDN 编辑原入口，只替换回源地址、回源 Host 和 TLS SNI。入口 CNAME、入口证书、客户端 UUID 和路径都不变。
5. 用旧客户端做完整请求，核对出口已经换成新机；确认稳定后再撤旧机。若验证失败，把面板的源站 IP 和 Host 还原即可。

如果省略 `--reuse-client`，新机会生成新的 UUID 和路径；这时旧客户端配置就不匹配了。

参考：[Caddy 自动 HTTPS](https://caddyserver.com/docs/automatic-https) · [Xray 官方发布](https://github.com/XTLS/Xray-core/releases)。
