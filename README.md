# vpn-proxy · 公网与局域网一键部署

在 Debian 或 Ubuntu 上部署一个 sing-box 节点，使用 VLESS、TCP、REALITY 和 XTLS Vision。脚本在服务器本机生成密钥并导出完整的 `clash.yaml`。手机和电脑可直接导入支持 Mihomo 内核的 Clash 客户端。

## 快速开始

需要 systemd、amd64 或 arm64、Python 3.8 或更高版本及 root 或 sudo 权限。下方在线命令需要 curl。局域网服务器无需独立的公网 IP，但仍需能访问软件下载源、握手站点和目标网站。已有其他方式安装的 sing-box 时，脚本会退出，避免覆盖。

### 在局域网内使用

先在服务器上查看网卡地址。

```bash
ip -br -4 addr show up
```

选择一条客户端可以访问的私有 IPv4。将下方 `192.168.1.100` 换成该地址，省略网段掩码。建议为服务器固定该地址或设置 DHCP 地址保留。

```bash
curl -fsSL https://raw.githubusercontent.com/JW-Yin/vpn-proxy/main/install.sh -o install.sh && sudo bash install.sh --server-ip 192.168.1.100 --port 4000
```

示例中 sing-box 只监听 `192.168.1.100:4000`。其他网卡上的地址不用于该节点。确认主机防火墙允许预期客户端访问 TCP 4000，局域网内使用无需公网端口映射。

### 在公网云服务器上使用

```bash
curl -fsSL https://raw.githubusercontent.com/JW-Yin/vpn-proxy/main/install.sh -o install.sh && sudo bash install.sh --port 4000
```

首次自动查询公网 IPv4。请在云安全组和主机防火墙中核对入站 TCP 4000。若公网入口与实际出口不同，用 `--server-ip` 指定客户端连接的公网 IPv4，并确认端口映射正确。

### 已有 install.sh

已有当前版本时，从脚本所在目录执行以下命令之一即可。更新旧版本时只需替换脚本，保留原有服务端配置和状态文件。

```bash
# 局域网，替换为本机实际地址
sudo bash install.sh --server-ip 192.168.1.100 --port 4000

# 首次自动查询公网地址，已有部署则沿用已保存的地址
sudo bash install.sh --port 4000
```

## 取回并使用配置

1. 安装成功后，复制终端最后显示的 `scp` 命令，在**自己的电脑上**执行。也可以通过 SFTP 取回 `/var/lib/sb-personal/clash.yaml`。
2. 导入文件，启用配置并选择规则模式。在「出口」策略组中，节点名与客户端连接的 IPv4 一致。公网模式显示公网 IP，局域网模式显示所选内网 IP，例如 `192.168.1.100`。旧版用户替换脚本后，运行 `sudo bash install.sh` 并重新导入生成的 YAML，即可更新节点名。
3. 让浏览器或其他应用使用客户端代理。客户端默认使用本机混合端口 7890，`allow-lan: false` 可以保持不变。

每台服务器独立生成凭据。多台设备使用同一份 YAML 时共享身份。请勿将 YAML、服务端配置或状态文件上传到公开仓库或在线转换网站。

### 自动识别 SSH 端口

照常安装即可。假设你通过 SSH 端口 `2222` 登录，代理监听 `4000`，脚本会给出类似下面的命令。大写 `-P` 指定 SSH 端口，小写 `-p` 保留文件权限和时间。

```bash
scp -P 2222 -p root@192.168.1.100:/var/lib/sb-personal/clash.yaml ./clash.yaml
```

脚本优先识别当前 SSH 连接的服务端端口。无法识别时，依次检查本机 SSH 监听端口和 sshd 配置。若有多个候选端口，只执行与登录端口对应的那一行。若探测不到端口，命令沿用本地 SSH 默认设置。

如果公网端口 `30222` 映射到服务器的 `22`，服务器通常只能看到 `22`。可直接将取回命令改为 `-P 30222`，或在服务器上指定外部端口。

```bash
sudo bash install.sh --ssh-port 30222
```

`--ssh-port` 仅影响本次显示的取回命令，不修改 SSH 设置、代理端口或 YAML。若 SSH 使用单独的管理地址，请将命令中 `@` 后的 IP 换成登录地址。

## 地址与端口规则

| 用法 | sing-box 监听地址 | 写入客户端的地址 |
| --- | --- | --- |
| 首次省略 `--server-ip` | `0.0.0.0` | 通过 [ipify](https://www.ipify.org/) 查询的公网 IPv4 |
| 指定公网 IPv4 | `0.0.0.0` | 指定的公网 IPv4，支持云平台 NAT |
| 指定本机的私有 IPv4 | 仅指定地址 | 同一个私有 IPv4 |
| 重跑时省略地址或端口 | 沿用未指定的参数 | 按本次生效的地址和端口重新导出 |

- 局域网模式支持 `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`。地址必须已配置在本机启用的非回环网卡上。多网卡时手动选一个地址。未分配或已消失的地址会触发报错，不会自动改为公网监听。
- 显式指定地址会跳过公网 IP 查询。首次默认端口为 TCP 443，`--port` 可更换端口。首次安装及更换握手主机时会检查默认的 `www.apple.com` 或 `--handshake-host` 指定主机的证书和 TLS 1.3 连接。
- 绑定局域网地址只限制入口地址。所有能到达该地址并持有有效凭据的设备均可连接。脚本不添加来源白名单，不修改防火墙、路由或 SSH。出站由系统路由决定，服务端保留对私有目标、回环和云元数据等地址的访问限制。
- 只管理一个节点。切换时重新运行脚本，传入新地址即可。切回公网时请显式填写公网 IPv4，服务将恢复在所有 IPv4 地址上监听。改地址、端口或握手主机后，请重新导入生成的 YAML。

## 验证与维护

在服务器上确认服务和监听地址，示例端口为 4000。

```bash
systemctl is-active sing-box
systemctl is-enabled sing-box
sudo ss -H -lntp 'sport = :4000'
```

局域网模式应看到 sing-box 监听所选地址，例如 `192.168.1.100:4000`。在客户端通过节点访问网页时，可核对 Mihomo 的连接记录，并在服务器查看已建立的连接。

```bash
sudo ss -H -ntp state established 'sport = :4000'
```

在客户端电脑上通过实际的 Mihomo 混合端口查询公网出口。

```bash
curl --noproxy '' --proxy socks5h://127.0.0.1:7890 https://api.ipify.org
```

同一路由器后的设备可能共享公网 IPv4，单靠出口 IP 相同无法证明请求经过了节点。客户端默认不启用 TUN，只有交给 Mihomo 的流量才会走代理。固定出口无法保证匿名性。

| 操作 | 在服务器上执行 |
| --- | --- |
| 重新导出，保留地址、端口和凭据 | `sudo bash install.sh` |
| 只改代理端口 | `sudo bash install.sh --port 8443` |
| 指定本次取回命令的 SSH 端口 | `sudo bash install.sh --ssh-port 30222` |
| 切到指定公网地址，替换示例中的中文占位符 | `sudo bash install.sh --server-ip 你的公网IPv4 --port 4000` |
| 查看最近的日志 | `sudo journalctl -u sing-box -n 30 --no-pager` |
| 停用并取消开机自启 | `sudo systemctl disable --now sing-box` |

脚本全新安装时按 SHA-256 校验官方 [sing-box 1.14.9](https://github.com/SagerNet/sing-box/releases/tag/v1.14.9) 软件包。已管理的实例会复用原内核及凭据，配置与服务状态正常时重跑不会重启。候选配置校验失败时保留原配置，更新后启动检查失败会尝试恢复原服务。

服务端配置位于 `/etc/sing-box/config.json`，管理状态位于 `/var/lib/sb-personal/state.json`。若脚本提示配置被外部修改，请先核对文件和配置目录，保留原文件以便恢复。

## 验证范围

在 Debian 13 amd64 的隔离虚拟机中，使用 sing-box 1.14.9 和 [Mihomo 1.19.35](https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.35) 测试。测试网络内的下载站、握手站和目标站由本地服务模拟，客户端与服务器使用独立的网络环境。

- 两张网卡、三个私有地址逐一切换，客户端只能通过指定地址接入。验证了 HTTPS、UDP、另一地址上同端口的 Web 服务共存，以及地址消失和端口冲突时保留原配置。
- 从旧版公网配置升级，核对原凭据、重复导出和进程状态。完成公网与局域网双向切换，模拟启动检查失败后确认旧监听和配置已恢复。
- 局域网服务器重启后自动恢复指定地址的监听，原客户端配置仍可转发 HTTPS 和 UDP。
- 在 SSH 同时监听两个端口时，root 通过 `2222` 登录后直接运行脚本，普通用户通过 `2223` 登录后用 sudo 运行。两次均执行了脚本输出的 `scp` 命令，取回的文件与原件逐字节一致。另验证了 systemd 套接字监听、sshd 配置回退、手动指定和非法端口处理。
- 已核对 amd64 和 arm64 两种包的摘要。Ubuntu、arm64 实机及实际公网链路需在目标环境验证。
