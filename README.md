# sb

轻量级 sing-box 一键脚本，只保留 **Hysteria2** 与 **VLESS-REALITY** 两种协议，并内置 **Cloudflare Argo** 隧道管理。

- 安装后自动生成 IPv4 / IPv6 节点（服务器有公网 IPv6 时生成 V6）
- Hysteria2 默认端口 `55201`（UDP）
- VLESS-REALITY 默认端口 `55202`（TCP）
- 输出分享链接、Clash YAML、Throne JSON
- 全部文件集中在 `/etc/sb`
- 只有 `sb` 一个快捷命令

## 一键安装

需 root 运行。

```bash
bash <(curl -fsSL -H "Accept: application/vnd.github.raw" "https://api.github.com/repos/flyto23/sb/contents/sb.sh?ref=main" || curl -fsSL "https://raw.githubusercontent.com/flyto23/sb/main/sb.sh?v=$(date +%s)")
```

Alpine 系统请先安装 bash：

```bash
apk add bash curl
```

安装完成后输入：

```bash
sb
```

## 升级 / 修复

如果已经安装旧版本，或 `sb` 仍指向旧命令，执行下面命令重新安装脚本本身（会保留现有端口和节点凭据）：

```bash
bash <(curl -fsSL -H "Accept: application/vnd.github.raw" "https://api.github.com/repos/flyto23/sb/contents/sb.sh?ref=main" || curl -fsSL "https://raw.githubusercontent.com/flyto23/sb/main/sb.sh?v=$(date +%s)") --install
```

完成后执行：

```bash
unalias sb 2>/dev/null
unset -f sb 2>/dev/null
hash -r
```

或直接重新登录 SSH。

## 主菜单

```text
1. 更新脚本
2. 配置信息
3. 修改配置
4. 重新生成配置
5. argo管理
88. 删除脚本
0. 退出脚本
```

- **2. 配置信息**：查看当前节点分享链接、文件位置和运行状态。
- **3. 修改配置**：按协议进入子菜单，分别修改 Hysteria2 的端口/密码/SNI，或 VLESS-REALITY 的端口/UUID/SNI，保存后自动重启。
- **4. 重新生成配置**：重新生成密码、UUID、证书和 REALITY 密钥，端口保持不变。
- **5. argo管理**：快速隧道、固定隧道、状态/启停、删除隧道、卸载 Argo。
- **88. 删除脚本**：停止并删除服务、程序、配置、证书、日志、分享链接、Clash/Throne 文件和 Argo 文件，同时删除 `/usr/local/bin/sb` 及脚本自身。

## 生成的文件

全部位于 `/etc/sb`：

| 文件 | 说明 |
| --- | --- |
| `/etc/sb/config.json` | sing-box 服务端配置 |
| `/etc/sb/meta.conf` | 节点凭据与端口 |
| `/etc/sb/links.txt` | 分享链接，按 `#V4` / `#V6` 分块 |
| `/etc/sb/clash.yaml` | Clash / mihomo 配置 |
| `/etc/sb/throne.json` | Throne 可导入的 sing-box 出站 JSON 数组 |
| `/etc/sb/tls/` | Hysteria2 自签证书 |
| `/etc/sb/bin/` | sing-box、cloudflared |

服务名：`sb.service`（systemd）或 `sb`（OpenRC）。

## 链接格式

`links.txt` 与终端输出都按以下格式分块，可直接复制到客户端：

```text
#V4
hysteria2://...
vless://...

#V6
hysteria2://...
vless://...
```

Hysteria2 使用自签证书，客户端需要允许不安全连接；Clash 配置已设置 `skip-cert-verify: true`，Throne 配置已设置 `insecure: true`。

## 常见问题

### 输入 sb 提示 `/usr/local/bin/sing-box: No such file or directory`

这是旧版脚本留在当前终端里的 shell 别名或旧软链接，不是新脚本的问题，**不需要把 sb.sh 放到 /root**。

新脚本安装时会清理旧的 `sing-box`、`suoha`、`sb` 软链接和别名；如果当前终端在安装前已经加载过旧别名，执行：

```bash
unalias sb 2>/dev/null
hash -r
```

或者直接重新登录 SSH。之后 `sb` 会指向 `/usr/local/bin/sb`。

## 防火墙

如服务器启用了防火墙，请放行：

```bash
# ufw
ufw allow 55201/udp
ufw allow 55202/tcp

# firewalld
firewall-cmd --permanent --add-port=55201/udp
firewall-cmd --permanent --add-port=55202/tcp
firewall-cmd --reload
```

修改端口后请同步调整防火墙。

## Argo 说明

Argo 是可选功能，不参与 Hysteria2 / VLESS-REALITY 节点生成。固定隧道可把本地 HTTP 或 TCP 服务暴露到 Cloudflare；TCP 服务需要客户端使用 `cloudflared access`。不需要时可在菜单 `5` 中卸载，或直接使用 `88` 彻底删除。

## 支持系统

- Debian / Ubuntu / CentOS / Fedora / Alpine
- systemd / OpenRC
- amd64 / arm64 / armv7

## 致谢

- [SagerNet/sing-box](https://github.com/SagerNet/sing-box)
- [233boy/sing-box](https://github.com/233boy/sing-box)
- [cloudflare/cloudflared](https://github.com/cloudflare/cloudflared)
- 原 Argo-suoha 项目作者 tt

## 免责声明

本项目仅供学习、研究与安全测试使用。请遵守所在地法律法规及服务提供商条款。使用本项目产生的任何后果由使用者自行承担。

## License

GPL-3.0
