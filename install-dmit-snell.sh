#!/usr/bin/env bash
# =====================================================================
# DMIT LAX.EB.CORONA (Debian 13 x86_64, 1C1G) 一键部署与全链路调优脚本
# 功能：
#   1. 安装 Snell v6.0.0（保留已有 PSK 幂等重跑，传 --reset-psk 可强制轮换）
#   2. 部署内核 TCP/BBR 24M/384M 动态窗口、TFO=3、禁空闲慢启动、僵尸连接回收
#   3. 启用出站 IPv6 临时隐私地址（隐藏网卡 MAC，保留固定入站 IPv6）
#   4. 停用冲突占内存的 tuned，切换 journald 为 24M 纯内存零磁盘写入模式
#   5. 部署 eth0 HTB(580/600Mbit) + FQ(flow_limit 1000) 抗晚高峰限速器丢包服务
#   6. 部署本机 Unbound ~96M 纯内存预取 DNS 缓存并与 Snell 联动（1.1.1.1 兜底）
#
# 可选环境变量覆盖示例：
#   SNELL_PORT=18280 HTB_RATE=580mbit HTB_CEIL=600mbit SNELL_DOMAIN=example.com bash install-dmit-snell.sh
# =====================================================================
set -euo pipefail

# --- 0. 可调参数与命令行选项 ---
SNELL_VER="${SNELL_VER:-v6.0.0}"
SNELL_PORT="${SNELL_PORT:-18280}"
SNELL_MODE="${SNELL_MODE:-default}"
DNS_PREF="${DNS_PREF:-default}"
HTB_RATE="${HTB_RATE:-580mbit}"
HTB_CEIL="${HTB_CEIL:-600mbit}"
SNELL_DOMAIN="${SNELL_DOMAIN:-}"

RESET_PSK=0
for arg in "$@"; do
  case "$arg" in
    --reset-psk) RESET_PSK=1 ;;
    *) echo "未知参数: $arg (仅支持 --reset-psk)" >&2; exit 1 ;;
  esac
done

# --- 1. 系统与权限前置检查 ---
[ "$(id -u)" -eq 0 ] || { echo '错误：请以 root 权限运行此脚本' >&2; exit 1; }
[ "$(uname -m)" = 'x86_64' ] || { echo '错误：仅支持 x86_64/amd64 架构' >&2; exit 1; }
# shellcheck source=/dev/null
. /etc/os-release
[ "${ID:-}" = 'debian' ] || { echo '错误：此脚本仅适用于 Debian 系统' >&2; exit 1; }

NIC="$(ip -o -4 route show to default | awk '{print $5; exit}')"
[ -n "$NIC" ] || NIC='eth0'

export DEBIAN_FRONTEND=noninteractive

echo "==> [1/7] 安装基础依赖与 Unbound 内存 DNS 组件 (网卡: $NIC)..."
# 临时阻止 dpkg 安装期间自动拉起尚未配置的 unbound（避免精简镜像缺 root.key 报错）
install -m 755 /dev/stdin /usr/sbin/policy-rc.d <<'POLICY'
#!/bin/sh
exit 101
POLICY
workdir="$(mktemp -d)"
cleanup() {
  rm -f /usr/sbin/policy-rc.d
  rm -rf "$workdir"
}
trap cleanup EXIT

apt-get update -qq
apt-get install -y --no-install-recommends \
  ca-certificates curl openssl unzip iproute2 unbound bind9-dnsutils
rm -f /usr/sbin/policy-rc.d
apt-get clean

# --- 2. 核查基础预置项并写入内核网络与 IPv6 隐私参数 ---
echo "==> [2/7] 配置内核 TCP/BBR 动态缓冲与出站 IPv6 隐私扩展..."
if [ ! -f /etc/sysctl.d/99-bbr-network.conf ]; then
  cat > /etc/sysctl.d/99-bbr-network.conf <<'SYSBASE'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
vm.swappiness = 15
kernel.panic = -1
net.ipv6.conf.all.accept_ra = 2
net.ipv6.conf.default.accept_ra = 2
net.ipv6.conf.all.autoconf = 1
SYSBASE
fi

if ! grep -rqs 'DefaultLimitNOFILE' /etc/systemd/system.conf /etc/systemd/system.conf.d/ 2>/dev/null; then
  mkdir -p /etc/systemd/system.conf.d
  printf '[Manager]\nDefaultLimitNOFILE=65535:65535\n' > /etc/systemd/system.conf.d/99-nofile.conf
fi

cat > /etc/sysctl.d/99-dmit-proxy-opt.conf <<'SYSOPT'
# DMIT LAX.EB.CORONA (1C1G, 2Gbps) <-> China Mobile 500M/50M (~140-160ms RTT)
# Companion to 99-bbr-network.conf (zero duplicate keys)

# 1. Socket & TCP Dynamic Buffers (24MiB max; keep rmem_default/wmem_default untouched)
net.core.rmem_max = 25165824
net.core.wmem_max = 25165824
net.ipv4.tcp_rmem = 4096 131072 25165824
net.ipv4.tcp_wmem = 4096 65536 25165824

# 2. Global TCP Memory Guardrail (4KB pages: 192MiB / 256MiB / 384MiB)
net.ipv4.tcp_mem = 49152 65536 98304

# 3. Anti-Bufferbloat Low-Jitter Backpressure (128KiB ~= 2.1ms @ 500Mbps)
net.ipv4.tcp_notsent_lowat = 131072

# 4. High-RTT Connection Reuse, Server TFO & Blackhole PMTUD
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1

# 5. Connection Lifecycle, Zombie Cleanup & 1vCPU Burst Backlog
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 30
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.core.netdev_max_backlog = 2500
net.ipv4.tcp_max_syn_backlog = 1024
SYSOPT

cat > /etc/sysctl.d/99-ipv6-privacy.conf <<IPV6PRIV
net.ipv6.conf.all.use_tempaddr = 2
net.ipv6.conf.default.use_tempaddr = 2
net.ipv6.conf.${NIC}.use_tempaddr = 2

net.ipv6.conf.all.temp_prefered_lft = 86400
net.ipv6.conf.default.temp_prefered_lft = 86400
net.ipv6.conf.${NIC}.temp_prefered_lft = 86400

net.ipv6.conf.all.temp_valid_lft = 172800
net.ipv6.conf.default.temp_valid_lft = 172800
net.ipv6.conf.${NIC}.temp_valid_lft = 172800
IPV6PRIV

# --- 3. 停用冗余 tuned、启用纯内存日志并加载 sysctl ---
echo "==> [3/7] 停用冲突服务 tuned 并切换 journald 至纯内存零写入模式..."
systemctl disable --now tuned.service 2>/dev/null || true

mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-ram-only.conf <<'JOURNAL'
[Journal]
Storage=volatile
RuntimeMaxUse=24M
JOURNAL
systemctl restart systemd-journald
rm -rf /var/log/journal

sysctl --system >/dev/null

# --- 4. 配置 HTB + FQ 聚合防限速整形服务 ---
echo "==> [4/7] 配置 ${NIC} 队列整形 HTB (${HTB_RATE}/${HTB_CEIL}) + FQ (flow_limit 1000)..."
cat > /etc/systemd/system/eth0-fq.service <<QDISC
[Unit]
Description=Configure HTB ${HTB_RATE}/${HTB_CEIL} + FQ qdisc on ${NIC} (anti-policer & BBR pacing)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c "/usr/sbin/tc qdisc del dev ${NIC} root 2>/dev/null || true; /usr/sbin/tc qdisc add dev ${NIC} root handle 1: htb default 10 && /usr/sbin/tc class add dev ${NIC} parent 1: classid 1:10 htb rate ${HTB_RATE} ceil ${HTB_CEIL} burst 1m cburst 1m quantum 60000 && /usr/sbin/tc qdisc add dev ${NIC} parent 1:10 handle 10: fq limit 10000 flow_limit 1000"
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
QDISC

# --- 5. 配置本机 Unbound ~96M 纯内存预取缓存 ---
echo "==> [5/7] 配置本机 Unbound 纯内存预取 DNS 缓存 (127.0.0.1:53)..."
rm -f /etc/unbound/unbound.conf.d/root-auto-trust-anchor-file.conf
systemctl disable --now unbound-resolvconf.service 2>/dev/null || true

cat > /etc/unbound/unbound.conf.d/99-dmit-cache.conf <<'UNBOUND'
server:
    interface: 127.0.0.1
    port: 53
    do-ip4: yes
    do-ip6: yes
    do-udp: yes
    do-tcp: yes
    access-control: 127.0.0.0/8 allow
    access-control: 0.0.0.0/0 refuse
    access-control: ::/0 refuse

    # Single vCPU lock-free tuning
    num-threads: 1
    msg-cache-slabs: 1
    rrset-cache-slabs: 1
    infra-cache-slabs: 1
    key-cache-slabs: 1

    # ~96 MiB RAM cache footprint (200k+ DNS records)
    msg-cache-size: 16m
    rrset-cache-size: 32m
    neg-cache-size: 4m
    so-rcvbuf: 4m
    so-sndbuf: 4m

    # Pure high-speed RAM cache + background prefetch + expired fallback
    module-config: "iterator"
    prefetch: yes
    serve-expired: yes
    serve-expired-ttl: 86400
    serve-expired-client-timeout: 0
    cache-min-ttl: 60
    cache-max-ttl: 86400

    minimal-responses: yes
    qname-minimisation: yes
    hide-identity: yes
    hide-version: yes

forward-zone:
    name: "."
    forward-first: no
    forward-addr: 1.1.1.1
    forward-addr: 1.0.0.1
    forward-addr: 8.8.8.8
    forward-addr: 8.8.4.4
UNBOUND

unbound-checkconf >/dev/null
systemctl reset-failed unbound.service 2>/dev/null || true
systemctl enable --now unbound.service
systemctl restart unbound.service

# --- 6. 下载安装 Snell 并生成/复用 PSK ---
echo "==> [6/7] 下载校验 Snell ${SNELL_VER} 并写入安全配置..."
curl -fsSL --retry 3 -o "$workdir/snell.zip" \
  "https://dl.nssurge.com/snell/snell-server-${SNELL_VER}-linux-amd64.zip"
unzip -tq "$workdir/snell.zip"
unzip -q "$workdir/snell.zip" -d "$workdir"

snell_changed=0
if ! cmp -s "$workdir/snell-server" /usr/local/bin/snell-server 2>/dev/null; then
  install -o root -g root -m 755 "$workdir/snell-server" /usr/local/bin/snell-server
  snell_changed=1
fi

existing_psk=''
if [ "$RESET_PSK" -eq 0 ] && [ -f /etc/snell/snell-server.conf ]; then
  existing_psk="$(awk -F'=' '/^[[:space:]]*psk[[:space:]]*=/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}' /etc/snell/snell-server.conf || true)"
fi

if [ -n "$existing_psk" ]; then
  psk="$existing_psk"
  psk_note='已复用现有配置中的 PSK（如需强制重置请加 --reset-psk）'
else
  psk="$(openssl rand -hex 32)"
  psk_note='已生成全新随机 256-bit PSK'
fi

install -d -o root -g root -m 700 /etc/snell
(
  umask 077
  cat > "$workdir/snell-server.conf" <<SNELLCONF
[snell-server]
listen = 0.0.0.0:${SNELL_PORT},[::]:${SNELL_PORT}
psk = ${psk}
mode = ${SNELL_MODE}
dns-ip-preference = ${DNS_PREF}
dns = 127.0.0.1, 1.1.1.1
SNELLCONF
)
if ! cmp -s "$workdir/snell-server.conf" /etc/snell/snell-server.conf 2>/dev/null; then
  install -o root -g root -m 600 "$workdir/snell-server.conf" /etc/snell/snell-server.conf
  snell_changed=1
fi

cat > "$workdir/snell.service" <<'UNIT'
[Unit]
Description=Snell v6.0.0 Proxy Server
After=network-online.target unbound.service
Wants=network-online.target unbound.service

[Service]
Type=simple
DynamicUser=yes
LoadCredential=snell-server.conf:/etc/snell/snell-server.conf
ExecStart=/usr/local/bin/snell-server -c ${CREDENTIALS_DIRECTORY}/snell-server.conf
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
UNIT
if ! cmp -s "$workdir/snell.service" /etc/systemd/system/snell.service 2>/dev/null; then
  install -o root -g root -m 644 "$workdir/snell.service" /etc/systemd/system/snell.service
  snell_changed=1
fi

# --- 7. 启动全部服务并做自检与结果输出 ---
echo "==> [7/7] 校验并启动 systemd 服务..."
systemd-analyze verify /etc/systemd/system/eth0-fq.service /etc/systemd/system/snell.service
systemctl daemon-reload
systemctl enable --now eth0-fq.service
systemctl restart eth0-fq.service
systemctl enable --now snell.service
if [ "$snell_changed" -eq 1 ] || ! systemctl is-active --quiet snell.service; then
  systemctl restart snell.service
  sleep 1
fi

for svc in unbound.service eth0-fq.service snell.service; do
  systemctl is-active --quiet "$svc" || {
    echo "错误：服务 $svc 未正常运行：" >&2
    journalctl -u "$svc" -n 20 --no-pager >&2
    exit 1
  }
done

[ -n "$(ss -H -lnt "sport = :${SNELL_PORT}")" ] || { echo "错误：Snell 未监听 TCP ${SNELL_PORT}" >&2; exit 1; }
[ -n "$(ss -H -lnu 'sport = :53 and src 127.0.0.1')" ] || { echo '错误：Unbound 未监听 127.0.0.1:53' >&2; exit 1; }

# 预热并验证一次本机 DNS 0ms 缓存
dig @127.0.0.1 cp.cloudflare.com +short >/dev/null 2>&1 || true
dns_warm_ms="$(dig @127.0.0.1 cp.cloudflare.com +stats 2>/dev/null | awk '/Query time:/{print $4" "$5}' || echo 'ok')"

# 获取公网 IPv4 与固定入站 IPv6（注意避开 temporary 临时出站地址！）
server_ip4="$(curl -4fsS --max-time 6 https://api.ipify.org || true)"
[ -n "$server_ip4" ] || server_ip4="$(ip -4 -o addr show dev "$NIC" scope global | awk '{sub(/\/.*/, "", $4); print $4; exit}')"
[ -n "$server_ip4" ] || server_ip4='你的VPS公网IPv4'

server_ip6="$(ip -6 -o addr show dev "$NIC" scope global mngtmpaddr | awk '{sub(/\/.*/, "", $4); print $4; exit}')"
if [ -z "$server_ip6" ]; then
  server_ip6="$(ip -6 -o addr show dev "$NIC" scope global -temporary | awk '{sub(/\/.*/, "", $4); print $4; exit}')"
fi
[ -n "$server_ip6" ] || server_ip6='你的VPS固定IPv6'

target_host="${SNELL_DOMAIN:-你的双栈域名}"

cat <<SUMMARY

=====================================================================
 部署与全链路调优完成！(Snell ${SNELL_VER} + HTB/FQ + Unbound 内存 DNS)
=====================================================================
 网卡 / 队列 : ${NIC} -> HTB (${HTB_RATE} / ceil ${HTB_CEIL}) + FQ (flow_limit 1000)
 本机内存DNS : 127.0.0.1:53 (二次缓存命中实测: ${dns_warm_ms})
 日志模式    : 纯内存 volatile (上限 24M, 零磁盘写入)
 公网 IPv4   : ${server_ip4}   (域名 A 记录指向此地址)
 入站 IPv6   : ${server_ip6}   (域名 AAAA 记录指向此固定地址，切勿填临时地址)
 监听端口    : TCP ${SNELL_PORT} (IPv4 + IPv6 双栈, TFO 已开启)
 PSK 状态    : ${psk_note}
 PSK 密钥    : ${psk}
---------------------------------------------------------------------
 Surge 配置片段（替换域名后直接粘贴到 [Proxy] 与 [Proxy Group]）：

[Proxy]
DMIT-v4 = snell, ${target_host}, ${SNELL_PORT}, psk=${psk}, version=6, mode=${SNELL_MODE}, reuse=true, tfo=true, ecn=auto, ip-version=v4-only, block-quic=auto
DMIT-v6 = snell, ${target_host}, ${SNELL_PORT}, psk=${psk}, version=6, mode=${SNELL_MODE}, reuse=true, tfo=true, ecn=auto, ip-version=v6-only, block-quic=auto

[Proxy Group]
Proxy = select, Auto-Dual, DMIT-v4, DMIT-v6, DIRECT
Auto-Dual = smart, DMIT-v4, DMIT-v6
=====================================================================
SUMMARY
