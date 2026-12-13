# 个人云服务器一键部署

适用范围为使用 systemd 的 Debian 或 Ubuntu，架构为 amd64 或 arm64，服务器有固定公网 IPv4，且尚未安装 sing-box。客户端使用支持 Mihomo 内核的 Clash。

## 安装和取回

把 `install.sh` 上传到服务器，在脚本所在目录运行一次。

```bash
sudo bash install.sh
```

1. 脚本安装 [sing-box 1.14.9](https://github.com/SagerNet/sing-box/releases/tag/v1.14.9)，在本机生成 UUID、REALITY 密钥对和 Short ID，写入并检查配置，启用官方 systemd 服务，最后导出 `clash.yaml`。全程无需菜单或在线转换。
2. 在云安全组和主机防火墙中确认允许入站 **TCP 443**。如果指定其他端口，放行实际端口。脚本不更改 SSH、防火墙或云安全组。
3. 将完成时显示的 `scp -p ...` 命令复制到**自己的电脑**执行。若使用非标准 SSH 端口，在 `scp` 后加 `-P 端口号`。也可通过 SFTP 下载 `/var/lib/sb-personal/clash.yaml`。
4. 将文件导入 Clash，启用该配置并选用规则模式。让需要的应用使用客户端代理，例如开启客户端的系统代理。多台设备可导入同一份文件，共用同一份凭据，请勿公开分享。

## 确认出口

在电脑上通过 Mihomo 默认的本地端口发起一次请求。若客户端覆盖了端口，把 7890 换成实际值。

```bash
curl --noproxy '' --proxy socks5h://127.0.0.1:7890 https://api.ipify.org
```

返回值应与云服务器的公网出口 IPv4 相同。只有交给 Mihomo 的流量才会走服务器。配置中没有直连回退，未开启 TUN。固定出口无法保证使用代理的事实不可识别。

## 仅在需要时调整

- 首次运行通过 HTTPS 向 [ipify](https://www.ipify.org/) 查询出口地址。若查询失败或入站地址不同，运行 `sudo bash install.sh --server-ip 你的固定公网IPv4`。显式指定地址会跳过查询，无法改变云厂商的出站 NAT。
- 443 已占用时，运行 `sudo bash install.sh --port 8443`。可与 `--server-ip` 一起使用。
- REALITY 默认握手主机为 `www.apple.com`。脚本检查服务器能否连接其 TCP 443，并校验证书和 TLS 1.3。客户端连接的节点地址始终是云服务器 IP。必要时通过 `--handshake-host 域名` 指定另一台支持 TLS 1.3 的握手主机。
- 重新导出时再次执行 `sudo bash install.sh`。会保留地址、端口和凭据，服务正常且配置未变时不会重启。修改端口或地址后请重新导入。服务端私钥只保存在 `/etc/sing-box/config.json`，不要将其发到客户端。
- 查看状态可运行 `sudo systemctl status sing-box --no-pager`。配置校验失败时保留原配置，更新时若启动检查失败，脚本会尝试恢复原设置。需要停用并取消开机启动时，运行 `sudo systemctl disable --now sing-box`，随后可撤销自己添加的端口放行规则。

## 验证记录

在 Debian 13 amd64 隔离虚拟机内，使用官方 sing-box 1.14.9 和 [Mihomo 1.19.35](https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.35)。测试网络没有公网连接，由本地测试服务模拟下载地址、握手站点和出口回显，软件包与两个内核均为正式发行文件。

| 项目 | 结果 |
| --- | --- |
| 安装包 | 已核验 SagerNet 软件源签名，并比对 amd64 和 arm64 的软件包摘要。安装时脚本按内置 SHA-256 校验固定版本 |
| 安装与导出 | 官方 systemd 服务启用成功，两端配置分别通过 `sing-box check`、`mihomo -t`。客户端文件权限为 0600，未包含服务端私钥 |
| 连通与故障 | HTTPS 与 UDP 转发成功。回环 IP 及指向回环的域名访问失败。错误 UUID 和服务停用时，代理请求均失败 |
| 重跑与回滚 | 删除客户端文件后重跑，文件内容相同且服务进程号不变。已测端口占用、无效配置、模拟启动检查失败后还原、切换端口 |
| 固定出口 | 在相互隔离的客户端、服务器和测试站点网络中按默认参数安装，监听 TCP 443。客户端无法直接访问测试站点，经节点访问 IP 和两个域名时，站点记录的来源均为服务器地址 |
| 开机自启 | 重启后 systemd 自动拉起 sing-box。首次固定等待两秒时监听尚未就绪，复测等待实际监听后，确认进程、端口和客户端配置均正确 |

尚未在你的云服务器、实际公网链路、Ubuntu 或 arm64 实机上测试。真实云安全组、SSH 登录方式、默认握手站点的可达性和实际公网出口取决于部署环境。
