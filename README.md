# Caddy + Xray XHTTP：换落地机部署手册

这个脚本把 **Caddy + Xray XHTTP 源站**装到一台新的 Debian 12/13（amd64 / arm64）服务器上：

`客户端 → CDN HTTPS → Caddy HTTPS → 127.0.0.1:18080 的 Xray → 目标站`

公网入口是 `edge.example.com`，源站默认是 `origin.edge.example.com`。Xray 使用 VLESS、`xhttp`、`packet-up`；Caddy 自动管理源站证书，只转发脚本生成的 XHTTP 路径，并关闭响应缓冲。脚本不内置服务器 IP、密码或节点凭据，也不会修改 DNS、CDN、SSH 或防火墙。

## 1. 先在 Cloudflare 准备源站 DNS

假设你选的入口域名是 `edge.example.com`：

| 类型 | 名称（完整域名） | 内容 | 代理状态 |
|---|---|---|---|
| A | `origin.edge.example.com` | 新落地机的公网 IPv4 | **仅 DNS（灰云）** |

如果希望用独立的源站名字，例如 `edge-origin.example.com`，请把 A 记录建在该域名，然后用 `--origin-domain` 传给脚本。只在新机的 IPv6 确实能从公网访问时才加 AAAA；不要留指向旧机器的 AAAA。

服务器需要公网 **TCP 80 / 443** 可达（用于签发证书和 HTTPS 回源），本机 **TCP 18080** 空闲。18080 只监听回环，不开到公网。默认源站 A 记录会公开落地机 IP，这个方案不是源站隐藏方案。

## 2. 把脚本传到新服务器，再执行

把 `install-xhttp-origin.sh` 上传到新机器的 `/root/install-xhttp-origin.sh`，然后运行：

```bash
sudo bash /root/install-xhttp-origin.sh edge.example.com
```

如果你选了不同的源站名：

```bash
sudo bash /root/install-xhttp-origin.sh edge.example.com \
  --origin-domain edge-origin.example.com
```

- `--plan` 只打印计划，不安装也不写文件。可用 `--version v26.12.31` 指定发行版；省略则初次安装时读取 GitHub 最新官方发布，并按发布元数据校验 SHA-256。相同域名重跑保留原凭据和版本，不会暗中升级。
- 脚本针对新机：80、443、18080 有其他服务在用，或存在自定义 Caddyfile，则停止，不覆盖已有站点。成功部署后，可重跑同一命令复查。
- 脚本会验证两个 systemd 服务，并经本机 127.0.0.1 用**源站 SNI 和正常证书校验**访问 `/healthz`。若返回状态码 2，表示服务已装好，但 HTTPS 尚未验证；检查 DNS 和防火墙后重跑。
- 客户端文件在服务器上的 `/var/lib/xhttp-origin/vless-uri.txt` 和 `/var/lib/xhttp-origin/xray-client.json`，权限为 root-only。用 SSH/SFTP 的私有渠道取回，不要贴到公网或提交到 Git。脚本不会把 UUID 输出到终端。

安装完可从你自己的电脑确认公网能访问新源站（不用 `-k`）：

```bash
curl -fsS https://origin.edge.example.com/healthz
# 预期：xhttp-origin-ok
```

源站配置：`/etc/caddy/Caddyfile`、`/etc/xhttp-origin/server.json`；服务名为 `caddy` 和 `xhttp-origin`。排障：

```bash
sudo systemctl status caddy xhttp-origin --no-pager
sudo journalctl -u caddy -u xhttp-origin -n 100 --no-pager
```

## 3. AxisNow 面板：添加端点和边缘证书

1. **Edge → Provider**：用已订阅且允许这种用途的提供商（例如你确认允许的 DreamCloud）。记下它分配给你租户的 **CNAME**。别把节点接到明确写着禁止代理的订阅上。
2. **Endpoint → Domain → Add**：填写以下值。新源站若还没建 Origin 对象，可在 Origin Address 输入新机公网 IP，点 **Add**，再从下拉项选中它。

   | 字段 | 值 |
   |---|---|
   | Domain | `edge.example.com` |
   | Listen Ports | HTTPS 443 |
   | Origin Address | 新落地机的公网 IP |
   | Origin Parameters | `https://origin.edge.example.com:443`；Origin Host 填源站域名 |

   CDN 应原样转发 XHTTP 的 GET/POST 和路径，不缓存该路径，也不要把它送进交互式挑战。回源保持 HTTPS；不需要忽略证书错误。
3. 在新域名的 **Certificate Status → Apply** 申请**单域名**托管证书。若面板显示 DCV CNAME，在 Cloudflare 按面板的 **Name / Value** 原样添加，设为 **仅 DNS**，然后点 **Check now**。验证 CNAME 保留，供续签使用。这条不是业务流量的入口 CNAME。
4. 在 Cloudflare 给入口 `edge.example.com` 添加 **仅 DNS 的 CNAME**，指向你选的 AxisNow 提供商所分配的 CNAME。**Cloudflare 只负责 DNS，别开橙云**。源站 A 记录保持不变。
5. 等边缘证书显示 **Valid**，从客户端电脑访问下面的地址，确认返回 `xhttp-origin-ok`，然后导入节点做真实请求。健康检查成功只说明 TLS 和回源通了，不等于 VLESS 已验证。

```bash
curl -fsS https://edge.example.com/healthz
```

如果先验证某个已订阅的边缘 EIP、还不想切 DNS，可以合法校验证书并保留域名：

```bash
curl --resolve 'edge.example.com:443:EDGE_IP' -fsS https://edge.example.com/healthz
```

把 `EDGE_IP` 换成面板里的真实边缘 IP。若用 Xray 客户端固定边缘，只换出站的连接地址，**TLS SNI、HTTP Host 和 XHTTP 路径都保留原值**。

## 4. 只换落地：保留旧客户端

保留同一个公开入口域名，用**新的源站子域名**提前给新机器签证书，这样旧线不停：

1. 把新域名（例如 `origin-v2.edge.example.com`）的 DNS-only A 记录指向新机。
2. 把原先的 **Xray 客户端 JSON** 私下复制到新机的 `/root/old-xray-client.json`（`0600`）。支持脚本生成的客户端 JSON，以及同结构的旧版单节点 VLESS 配置。
3. 首次安装时执行：

```bash
sudo bash /root/install-xhttp-origin.sh edge.example.com \
  --origin-domain origin-v2.edge.example.com \
  --reuse-client /root/old-xray-client.json
```

4. 先验证新源站 HTTPS 及健康检查；然后在 AxisNow **编辑原端点**，只换 **Origin Address** 和 **Origin Host**。入口 CNAME、入口证书、客户端 UUID 和路径都不变。
5. 用旧客户端做完整请求，核对出口已经换成新机；确认稳定后再撤旧机。若验证失败，把面板的源站 IP 和 Host 还原即可。

如果省略 `--reuse-client`，新机会生成新的 UUID 和路径；这时旧客户端配置就不匹配了。

参考：[Caddy 自动 HTTPS](https://caddyserver.com/docs/automatic-https) · [Xray 官方发布](https://github.com/XTLS/Xray-core/releases) · [AxisNow + Cloudflare 官方文档](https://www.axisnow.io/zh/docs/guide/axisnow-cloudflare)。
