#!/usr/bin/env bash
# Debian / Ubuntu · 单节点 · sudo bash install.sh [--server-ip IPv4] [--port 443]
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [[ ${1-} == -h || ${1-} == --help ]]; then
    cat <<'HELP'
sudo bash install.sh [--server-ip IPv4] [--port 端口] [--handshake-host 域名] [--ssh-port 端口]
首次不指定地址会查询公网 IPv4，默认 TCP 443，默认握手主机 www.apple.com。
指定公网 IPv4 时监听 0.0.0.0，支持云平台 NAT。
指定本机 RFC 1918 私有地址时只监听该地址，例如
  sudo bash install.sh --server-ip 192.168.1.100 --port 4000
重跑时保留未指定的参数和已有凭据。无参数重跑可重新导出 clash.yaml。
自动识别 SSH 登录端口。若外网端口经过映射，--ssh-port 仅指定本次 scp 使用的端口。
HELP
    exit 0
fi
[[ $EUID == 0 ]] || { echo '请使用 sudo bash install.sh' >&2; exit 1; }
[[ -f /etc/debian_version && -d /run/systemd/system ]] ||
    { echo '需要使用 systemd 的 Debian 或 Ubuntu。' >&2; exit 1; }
if [[ ! -x /usr/bin/python3 || ! -x /usr/bin/curl || ! -x /usr/bin/ss || ! -s /etc/ssl/certs/ca-certificates.crt ]] || ! command -v ip >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get -qq update
    apt-get -y -qq install --no-install-recommends python3 curl ca-certificates iproute2
fi
umask 077
exec /usr/bin/python3 -I - "$@" <<'PYTHON'
import argparse, fcntl, grp, hashlib, ipaddress, json, os, pwd, re, secrets
import shlex, shutil, socket, ssl, subprocess as sp, sys, tempfile, time, uuid
from pathlib import Path

if sys.version_info < (3, 8):
    sys.exit("需要 Python 3.8 或更高版本。")

# 官方稳定版。摘要取自 SagerNet 签名的 APT 索引，安装时不改系统软件源。
VERSION = "1.14.9"
PACKAGES = {
    "amd64": ("ver_1LXYzy", "8148ab03f5d053ad8305223f2248d2dc38d18e6205dcb5d06daf1daeb763b657"),
    "arm64": ("ver_16o62e", "b392ba12969e46d960dfa91ab0047ae1e583c8ca90ecfa6cefc184a13b51ce27"),
}
SB = "/usr/bin/sing-box"
CONF = Path("/etc/sing-box/config.json")
DIR = Path("/var/lib/sb-personal")
STATE, CLIENT = DIR / "state.json", DIR / "clash.yaml"
FLOW = "xtls-rprx-vision"
CURL = ["curl", "-qfsSL", "--proto", "=https", "--connect-timeout", "12"]
ANY = "0.0.0.0"
LAN_NETS = tuple(ipaddress.IPv4Network(cidr) for cidr in
                 ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))

def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)

def read(*args):
    return sp.check_output(args, text=True, stdin=sp.DEVNULL).strip()

def success(*args):
    return sp.run(args, stdout=sp.DEVNULL, stderr=sp.DEVNULL).returncode == 0

def save(path, data, uid=0, gid=0, mode=0o600):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        try:
            f.write(data)
            f.flush()
            os.fchown(f.fileno(), uid, gid)
            os.fchmod(f.fileno(), mode)
            os.fsync(f.fileno())
            os.replace(f.name, path)
        finally:
            Path(f.name).unlink(missing_ok=True)

def digest(data):
    return hashlib.sha256(data).hexdigest()

def state_hash(config, ip, public):
    return digest(config + b"\0" + ip.encode() + b"\0" + public.encode())

def endpoint(requested, saved):
    # 只在首次且没有显式参数时查询。内网地址丢失时不回退到公网。
    ip = requested if requested is not None else saved
    automatic = ip is None
    if automatic:
        try:
            ip = read(*CURL, "-4", "--noproxy", "*", "--max-time", "15", "https://api.ipify.org")
        except sp.CalledProcessError:
            raise RuntimeError("查询公网 IPv4 失败，请用 --server-ip 指定地址。") from None
    try:
        addr = ipaddress.IPv4Address(ip)
    except ipaddress.AddressValueError:
        raise RuntimeError("地址无效，请用 --server-ip 指定单个 IPv4，不带端口或掩码。") from None
    require(str(addr) == ip, "请使用标准点分十进制 IPv4 地址。")
    if any(addr in network for network in LAN_NETS):
        require(not automatic, "公网查询返回了私有地址，请用 --server-ip 显式指定。")
        interfaces = json.loads(read("ip", "-j", "-4", "address", "show", "up"))
        found = any(info.get("local") == ip for nic in interfaces
                    if "LOOPBACK" not in nic.get("flags", [])
                    for info in nic.get("addr_info", []))
        require(found, f"{ip} 未配置在本机已启用的非回环网卡上。请用 ip -br -4 addr 查看。")
        return ip, ip
    require(addr.is_global and not addr.is_multicast and not addr.is_reserved,
            "仅接受公网 IPv4 或本机的 10/8、172.16/12、192.168/16 私有地址。")
    return ip, ANY

def validate_host(host):
    require(len(host) <= 253 and "." in host and all(
        re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?", s)
        for s in host.split(".")), "握手主机应为合法域名。")
    ctx = ssl.create_default_context()
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.set_alpn_protocols(["h2", "http/1.1"])
    with socket.create_connection((host, 443), timeout=10) as raw:
        with ctx.wrap_socket(raw, server_hostname=host):
            pass

def server_config(ip, listen, port, host, user_id, private, short):
    inbound = {"type": "vless", "listen": listen, "listen_port": port,
        "users": [{"uuid": user_id, "flow": FLOW}],
        "tls": {"enabled": True, "server_name": host, "reality": {
            "enabled": True, "private_key": private, "short_id": [short],
            "handshake": {"server": host, "server_port": 443}}}}
    # 这里限制的是代理请求的目的地址，不限制客户端来自哪个网段。
    rules = [
        {"action": "resolve", "strategy": "ipv4_only", "server": "local"},
        {"ip_version": 6, "action": "reject"},
        {"ip_is_private": True, "action": "reject"},
        {"ip_cidr": ["0.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16",
                     "168.63.129.16/32", "192.0.0.0/24", "198.18.0.0/15",
                     "224.0.0.0/3", ip + "/32"], "action": "reject"}]
    obj = {"log": {"level": "warn"}, "inbounds": [inbound],
           "dns": {"servers": [{"type": "local", "tag": "local"}]},
           "outbounds": [{"type": "direct", "tag": "out"}],
           "route": {"rules": rules, "final": "out", "default_domain_resolver": "local"}}
    return (json.dumps(obj, indent=2) + "\n").encode()

def client_config(ip, port, host, user_id, public, short):
    return f"""mixed-port: 7890
allow-lan: false
bind-address: "127.0.0.1"
mode: rule
log-level: warning
ipv6: false
dns:
  enable: true
  ipv6: false
  nameserver:
    - "https://1.1.1.1/dns-query#{ip}"
proxies:
  - name: "{ip}"
    type: vless
    server: "{ip}"
    port: {port}
    uuid: "{user_id}"
    network: tcp
    udp: true
    packet-encoding: xudp
    tls: true
    flow: {FLOW}
    servername: "{host}"
    client-fingerprint: chrome
    reality-opts:
      public-key: "{public}"
      short-id: "{short}"
proxy-groups:
  - name: 出口
    type: select
    proxies: ["{ip}"]
rules:
  - MATCH,出口
""".encode()

def main_pid():
    return read("systemctl", "show", "sing-box", "-p", "MainPID", "--value")

def listeners(port):
    rows = read("ss", "-H", "-lntp", "sport", "=", f":{port}")
    for row in rows.splitlines():
        fields = row.split()
        require(len(fields) >= 5 and fields[3].endswith(f":{port}"), "无法识别 ss 返回的监听地址。")
        local = fields[3].rsplit(":", 1)[0].split("%", 1)[0]
        yield local, re.findall(r"\bpid=(\d+),", row)

def check_available(listen, port, previous_pid):
    for local, pids in listeners(port):
        if previous_pid in pids:
            continue
        wildcard = local in (ANY, "*", "[::]")
        conflict = wildcard or local == listen or (listen == ANY and not local.startswith("["))
        require(not conflict, f"{local}:{port} 已被其他服务占用，请用 --port 指定空闲端口。")

def check_service(listen, port):
    for _ in range(50):
        pid = main_pid()
        if pid not in ("", "0") and {addr for addr, pids in listeners(port) if pid in pids} == {listen}:
            if success("systemctl", "is-active", "sing-box") and success("systemctl", "is-enabled", "sing-box"):
                return
        time.sleep(0.4)
    raise RuntimeError(f"未确认 sing-box 正在监听 {listen}:{port}。请查看 journalctl -u sing-box -n 30。")

def ssh_port(value):
    if not re.fullmatch(r"[0-9]{1,5}", value) or not 1 <= int(value) <= 65535:
        raise argparse.ArgumentTypeError("SSH 端口应为 1 到 65535 之间的整数。")
    return int(value)

def ssh_probe(*args):
    # 只读探测。没装 sshd 或探测失败也不能影响已完成的部署。
    try:
        result = sp.run(args, stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.DEVNULL,
                        text=True, errors="replace", timeout=3)
        return result.stdout if result.returncode == 0 else ""
    except (OSError, sp.TimeoutExpired):
        return ""

def ssh_ports():
    for key, count in (("SSH_CONNECTION", 4), ("SSH_CLIENT", 3)):
        fields = os.environ.get(key, "").split()
        if len(fields) == count:
            try:
                return {ssh_port(fields[-1])}, "当前 SSH 会话"
            except argparse.ArgumentTypeError:
                pass

    # sudo 可能清理环境变量。仅匹配本进程祖先中的 sshd，忽略其他登录会话。
    parents = set()
    pid = os.getppid()
    while pid > 1 and pid not in parents:
        parents.add(pid)
        try:
            status = Path(f"/proc/{pid}/status").read_text(errors="replace")
            pid = int(status.split("PPid:", 1)[1].split()[0])
        except (OSError, IndexError, ValueError):
            break
    current, listening = set(), set()
    for line in ssh_probe("ss", "-H", "-ntap").splitlines():
        fields = line.split(None, 5)
        if len(fields) != 6 or '"sshd' not in fields[5]:
            continue
        try:
            port = ssh_port(fields[3].rsplit(":", 1)[-1])
        except argparse.ArgumentTypeError:
            continue
        if fields[0] == "LISTEN" and '"sshd",' in fields[5]:
            listening.add(port)
        if fields[0] == "ESTAB":
            owners = re.findall(r'"sshd(?:-session)?",pid=(\d+),', fields[5])
            if any(int(p) in parents for p in owners):
                current.add(port)
    if len(current) == 1:
        return current, "当前 SSH 连接"

    # Ubuntu 可由 systemd 代为监听，此时 ss 可能只显示 systemd。
    for unit in ("ssh.socket", "sshd.socket"):
        info = ssh_probe("systemctl", "show", "-p", "ActiveState", "-p", "Listen", unit)
        if "ActiveState=active" in info.splitlines():
            for number in re.findall(r"(?:^|[=: ])(\d{1,5})\s+\(Stream\)", info):
                if 1 <= int(number) <= 65535:
                    listening.add(int(number))
    if current & listening:
        return current & listening, "当前 SSH 连接"
    if listening:
        return listening, "本机 SSH 监听"
    config = ssh_probe("sshd", "-T")
    ports = (re.findall(r"(?im)^listenaddress\s+\S+:(\d{1,5})\b", config)
             or re.findall(r"(?im)^port\s+(\d{1,5})\b", config))
    return {int(p) for p in ports if 1 <= int(p) <= 65535}, "sshd 配置，未确认监听"

def print_download(user, ip, override):
    ports, source = ({override}, "手动指定") if override else ssh_ports()
    remote = shlex.quote(f"{user}@{ip}:{CLIENT}")
    if not ports:
        print("未识别 SSH 端口，以下命令使用本地 SSH 默认设置。可通过 --ssh-port 指定登录端口。")
    elif len(ports) > 1:
        print(f"{source}有多个端口，请只执行与平时登录端口对应的那一行。")
    else:
        print(f"取回配置使用 SSH 端口 {next(iter(ports))}（{source}）。")
    print("在自己电脑上执行以下命令取回配置，然后用 Mihomo 客户端导入。")
    for port in sorted(ports) or [None]:
        option = f" -P {port}" if port else ""
        print(f"scp{option} -p {remote} ./clash.yaml")

def install(args):
    arch = read("dpkg", "--print-architecture")
    require(arch in PACKAGES, "仅支持 amd64 / arm64。")
    fresh = not STATE.exists()
    active = success("systemctl", "is-active", "sing-box")
    enabled = success("systemctl", "is-enabled", "sing-box")
    old, oldport = {}, None

    if fresh:
        require(not (active or enabled or DIR.exists() or CONF.parent.exists()
                     or shutil.which("sing-box") or success("systemctl", "cat", "sing-box")
                     or success("dpkg-query", "-W", "sing-box")),
                "检测到已有 sing-box 或残留目录，未覆盖。")
    else:
        old_state = STATE.read_bytes()
        old = json.loads(old_state)
        old_conf = CONF.read_bytes()
        require(state_hash(old_conf, old["ip"], old["public"]) == old["hash"]
                and list(CONF.parent.glob("*.json")) == [CONF],
                "配置或保存的凭据有变化，请先核对。")
        item = json.loads(old_conf)["inbounds"][0]
        oldport = item["listen_port"]
        oldhost = item["tls"]["server_name"]
        require(Path(SB).is_file(), "已有配置，但缺少 sing-box 可执行文件。")

    ip, listen = endpoint(args.server_ip, None if fresh else old["ip"])
    port = args.port if args.port is not None else (oldport or 443)
    host = args.handshake_host or ("www.apple.com" if fresh else oldhost)
    require(0 < port < 65536, "端口应在 1 到 65535 之间。")
    check_available(listen, port, main_pid() if active and oldport == port else None)
    if fresh or host != oldhost:
        validate_host(host)
    owner = pwd.getpwuid(int(os.environ.get("SUDO_UID", "0")))

    print("[1/6] 安装或复用官方 sing-box", flush=True)
    if fresh:
        tag, expected = PACKAGES[arch]
        url = f"https://deb.sagernet.org/files/{tag}/sing-box_{VERSION}_linux_{arch}.deb"
        with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
            pkg = Path(tmp) / "sing-box.deb"
            sp.run([*CURL, "--max-time", "240", "--retry", "2", "-o", pkg, url], check=True)
            require(digest(pkg.read_bytes()) == expected, "安装包 SHA-256 不符，已停止安装。")
            try:
                sp.run(["dpkg", "-i", pkg], check=True, stdin=sp.DEVNULL, stdout=sp.DEVNULL)
            except sp.CalledProcessError:
                if success("dpkg-query", "-W", "sing-box") and not success("dpkg", "--purge", "sing-box"):
                    print("请检查软件包残留。", file=sys.stderr)
                raise

    changed = False
    try:
        version = read(SB, "version").splitlines()[0]
        print(version, arch)
        if fresh:
            require(version == "sing-box version " + VERSION, "安装版本与预期不符。")
        group = grp.getgrnam("sing-box").gr_gid
        print("[2/6] 生成或复用 UUID")
        user_id = read(SB, "generate", "uuid") if fresh else item["users"][0]["uuid"]
        uuid.UUID(user_id)
        print("[3/6] 在服务器本机生成或复用 REALITY 密钥")
        if fresh:
            keys = dict(line.split(": ", 1) for line in read(SB, "generate", "reality-keypair").splitlines())
            private, public = keys["PrivateKey"], keys["PublicKey"]
            short = secrets.token_hex(4)
        else:
            reality = item["tls"]["reality"]
            private, public, short = reality["private_key"], old["public"], reality["short_id"][0]
        require(all(re.fullmatch(r"[A-Za-z0-9_-]{43}", k) for k in (public, private))
                and re.fullmatch(r"[0-9a-f]{8}", short), "凭据格式错误，已停止。")

        print("[4/6] 生成并校验服务端配置")
        data = server_config(ip, listen, port, host, user_id, private, short)
        with tempfile.TemporaryDirectory() as tmp:
            test = Path(tmp) / "candidate.json"
            test.write_bytes(data)
            sp.run([SB, "check", "-c", test], check=True)
        if fresh or data != old_conf:
            save(CONF, data, gid=group, mode=0o640)
            changed = True
        sp.run([SB, "check", "-C", CONF.parent], check=True)

        print("[5/6] 启用系统服务并确认端口", flush=True)
        if not enabled:
            sp.run(["systemctl", "enable", "sing-box"], check=True)
        if not active or changed:
            sp.run(["systemctl", "restart" if active else "start", "sing-box"], check=True)
        check_service(listen, port)

        print("[6/6] 导出 clash.yaml")
        if fresh:
            DIR.mkdir()
            DIR.chmod(0o711)
        state = {"hash": state_hash(data, ip, public), "ip": ip, "public": public}
        save(STATE, json.dumps(state).encode())
        save(CLIENT, client_config(ip, port, host, user_id, public, short), owner.pw_uid, owner.pw_gid)
    except BaseException:
        print("未完成，正在恢复原状态。", file=sys.stderr)
        if not active:
            success("systemctl", "stop", "sing-box")
        if not enabled:
            success("systemctl", "disable", "sing-box")
        if fresh:
            STATE.unlink(missing_ok=True)
            if DIR.exists() and not any(DIR.iterdir()):
                DIR.rmdir()
            if not success("dpkg", "--purge", "sing-box"):
                print("请检查软件包残留。", file=sys.stderr)
            success("systemctl", "daemon-reload")
        elif changed:
            save(CONF, old_conf, gid=group, mode=0o640)
            save(STATE, old_state)
            if active:
                sp.run(["systemctl", "restart", "sing-box"], check=True)
        raise

    mode = "公网" if listen == ANY else "局域网"
    print(f"{mode}模式，服务已运行并启用自启。监听 TCP {listen}:{port}，客户端连接 {ip}:{port}。")
    print(f"服务端配置 {CONF}，客户端配置 {CLIENT}")
    if shutil.which("ufw"):
        sp.run(["ufw", "status"], check=False)
    elif shutil.which("firewall-cmd"):
        sp.run(["firewall-cmd", "--query-port", f"{port}/tcp"], check=False)
    else:
        print("主机防火墙规则待核对。")
    if listen == ANY:
        print(f"请确认云安全组允许客户端访问 TCP {port}。")
    else:
        print(f"请确认局域网客户端能访问 {ip} 的 TCP {port}。局域网内使用无需公网端口映射。")
    print("脚本不会修改防火墙、路由或 SSH。")
    print_download(owner.pw_name, ip, args.ssh_port)

if __name__ == "__main__":
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument("--server-ip")
    parser.add_argument("--port", type=int)
    parser.add_argument("--ssh-port", type=ssh_port)
    parser.add_argument("--handshake-host")
    try:
        with open("/run/sb-personal.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            install(parser.parse_args())
    except (OSError, RuntimeError, sp.CalledProcessError, ValueError, KeyError, IndexError) as exc:
        sys.exit(f"安装失败，{exc}")
PYTHON
