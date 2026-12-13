#!/usr/bin/env bash
# Debian / Ubuntu · 单节点 · sudo bash install.sh [--server-ip IPv4] [--port 443]
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [[ ${1-} == -h || ${1-} == --help ]]; then
    echo 'sudo bash install.sh [--server-ip 公网IPv4] [--port 443] [--handshake-host www.apple.com]'
    echo '首次默认自动查询出口 IPv4。原参数重跑可恢复 clash.yaml，不更换凭据。'
    exit 0
fi
[[ $EUID == 0 ]] || { echo '请使用 sudo bash install.sh' >&2; exit 1; }
[[ -f /etc/debian_version && -d /run/systemd/system ]] ||
    { echo '需要使用 systemd 的 Debian 或 Ubuntu。' >&2; exit 1; }
if [[ ! -x /usr/bin/python3 || ! -x /usr/bin/curl || ! -x /usr/bin/ss || ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get -qq update
    apt-get -y -qq install --no-install-recommends python3 curl ca-certificates iproute2
fi
umask 077
exec /usr/bin/python3 -I - "$@" <<'PYTHON'
import argparse, fcntl, grp, hashlib, ipaddress, json, os, pwd, re, secrets
import shutil, socket, ssl, subprocess as sp, sys, tempfile, time, uuid
from pathlib import Path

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

def server_config(ip, port, host, user_id, private, short):
    inbound = {"type": "vless", "listen": "0.0.0.0", "listen_port": port,
        "users": [{"uuid": user_id, "flow": FLOW}],
        "tls": {"enabled": True, "server_name": host, "reality": {
            "enabled": True, "private_key": private, "short_id": [short],
            "handshake": {"server": host, "server_port": 443}}}}
    # 先解析再过滤，禁止访问内网、云元数据、回环或服务器自身。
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
    - "https://1.1.1.1/dns-query#VPS"
proxies:
  - name: VPS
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
    proxies: [VPS]
rules:
  - MATCH,出口
""".encode()

def listening(port):
    return read("ss", "-H", "-lntp", "sport", "=", f":{port}")

def check_service(port):
    for _ in range(25):
        pid = read("systemctl", "show", "sing-box", "-p", "MainPID", "--value")
        if pid not in ("", "0") and f"pid={pid}," in listening(port):
            if success("systemctl", "is-active", "sing-box") and success("systemctl", "is-enabled", "sing-box"):
                return
        time.sleep(0.4)
    raise RuntimeError("服务未正常监听。请查看 journalctl -u sing-box -n 30。")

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

    ip = args.server_ip or old.get("ip")
    if not ip:
        try:
            ip = read(*CURL, "-4", "--noproxy", "*", "--max-time", "15", "https://api.ipify.org")
        except sp.CalledProcessError:
            raise RuntimeError("自动查询失败，请添加 --server-ip 你的公网IPv4。") from None
    addr = ipaddress.IPv4Address(ip)
    require(addr.is_global and not addr.is_multicast, "请提供服务器的公网 IPv4。")
    port = args.port if args.port is not None else (oldport or 443)
    host = args.handshake_host or ("www.apple.com" if fresh else oldhost)
    require(0 < port < 65536, "端口应在 1 到 65535 之间。")
    if port != oldport or not active:
        require(not listening(port), f"TCP {port} 已占用，请用 --port 指定空闲端口。")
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
        data = server_config(ip, port, host, user_id, private, short)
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
        check_service(port)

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

    print(f"服务已运行并启用自启，监听 TCP {port}。服务端配置 {CONF}")
    if shutil.which("ufw"):
        sp.run(["ufw", "status"], check=False)
    elif shutil.which("firewall-cmd"):
        sp.run(["firewall-cmd", "--query-port", f"{port}/tcp"], check=False)
    else:
        print("主机防火墙规则待核对。")
    print(f"云安全组需放行 TCP {port}。脚本不会修改防火墙或 SSH。")
    print("在自己电脑上执行以下命令取回配置，然后用 Mihomo 客户端导入。")
    print(f"scp -p {owner.pw_name}@{ip}:{CLIENT} ./clash.yaml")

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--server-ip")
    parser.add_argument("--port", type=int)
    parser.add_argument("--handshake-host")
    try:
        with open("/run/sb-personal.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            install(parser.parse_args())
    except (OSError, RuntimeError, sp.CalledProcessError, ValueError, KeyError, IndexError) as exc:
        sys.exit(f"安装失败，{exc}")
PYTHON
