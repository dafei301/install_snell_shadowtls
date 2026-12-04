# DMIT LAX.EB.CORONA + Snell v6 + Surge 全链路优化终版手册（重装速查 SOP）

> **文档状态**：**已在生产 VPS 实装验收（含内核 BBR/HTB+FQ 抗晚高峰整形 + Unbound 内存预取 DNS + 纯内存零磁盘日志）**
> **用途**：VPS 重装 Debian 13 后的一站式手动复现手册。所有步骤均经真机冷启动与移动晚高峰实测验证，专为 **1C1G（965 MiB RAM）跑满 500M 下行 / 50M 上行（RTT ~140–150ms）、0ms 内存级域名解析、极低满载抖动、零磁盘日志磨损、零 OOM 风险** 设计。

---

## 0. 环境画像与实测验收成果

- **服务端**：DMIT LAX.EB.CORONA（KVM，1 vCPU AMD EPYC 9654 / 1GB RAM / 20GB SSD / 2Gbps 端口，IPv4 + IPv6 `/64` 双栈，Debian 13 / Linux `6.12.95+deb13-amd64`），专用运行 `snell-server v6.0.0` + 本机 `Unbound` 内存 DNS。
- **客户端**：中国移动家宽（500 Mbps 下行 / 50 Mbps 上行，CMIN2 回程实测 `141–145ms`），MacBook Pro M3 Max（运行 iOS 版 Surge）+ iPhone（iOS 版 Surge），双栈接入。

### 核心实测指标

| 优化模块 | 优化前 / 默认态 | **终版实装表现** |
| --- | --- | --- |
| **晚高峰 8 线程重度并发重传率** | 纯 `FQ` 多流近 2Gbps 突发撞击移动限速器，重传 **`6.72%–17.94%`** | **`HTB 580/600M + FQ` 聚合整形后降至 `0.04%–0.26%`，伪重传 `DSACK = 0`** |
| **晚高峰满载并发延迟与抖动** | 满载均值 `183 ms`、峰值 `282.6 ms`、抖动 `38.7 ms` | **满载均值 `150.4–153.8 ms`（比空载仅高 `2–3 ms`），抖动 `2.8–7.8 ms`** |
| **下行与上行峰值吞吐** | 默认 `4MiB` 缓冲锁死单流 ~150–220 Mbps | **单流峰值 `474–631 Mbps`，晚高峰并发 `430–459 Mbps`，iPhone 上行跑满 `50 Mbps`** |
| **VPS 海外域名解析延迟与容错** | 裸连外部 DNS（`4–15+ ms`，6 小时偶发 8 次超时） | **`Unbound` 96M 纯内存缓存命中 `0 msec`，后台自动 `prefetch` + `serve-expired` 零超时** |
| **系统磁盘日志写入与 1GB 内存安全** | 持续写 SSD `/var/log/journal`；`tuned` 占 32 MiB | **`journald` 纯内存滚动（封顶 24M，0 磁盘写入）；稳定运行 `Swap = 0B`，`TCPMemoryPressures = 0`** |

---

## 一、VPS 服务端重装后操作步骤（按 Step 1 → Step 8 顺序复制执行）

### Step 1：核对镜像默认预置项（避免重复配置）

DMIT Debian 13 镜像默认已内置以下合理配置，**如已存在则保持原样不要重复写入**：
- `/etc/sysctl.d/99-bbr-network.conf`：含 `net.core.default_qdisc = fq`、`net.ipv4.tcp_congestion_control = bbr`、`vm.swappiness = 15`、`kernel.panic = -1`、`net.ipv6.conf.all.accept_ra = 2`、`net.ipv6.conf.default.accept_ra = 2`、`net.ipv6.conf.all.autoconf = 1`。
- `/etc/systemd/system.conf.d/99-cloud-init-nofile.conf`：含 `DefaultLimitNOFILE=65535:65535`。
- 1 GiB `/swapfile`（兜底防线）。

核对命令：
```bash
cat /etc/sysctl.d/99-bbr-network.conf
swapon --show
grep -R "LimitNOFILE" /etc/systemd/system.conf* 2>/dev/null
```

---

### Step 2：写入核心网络调优文件 `/etc/sysctl.d/99-dmit-proxy-opt.conf`

保持默认初始值（`rmem_default=212992`）与 `tcp_notsent_lowat=131072` 不变以锁死极低排队延迟，同时将按需动态上限放宽至 **24 MiB / 全局 384 MiB**：

```bash
cat <<'EOF' > /etc/sysctl.d/99-dmit-proxy-opt.conf
# DMIT LAX.EB.CORONA (1C1G, 2Gbps) <-> China Mobile 500M/50M (~140-160ms RTT)
# Note: fq, bbr, vm.swappiness=15, kernel.panic=-1, accept_ra=2 already in 99-bbr-network.conf

# 1. Socket & TCP Dynamic Buffers (24MiB max matches Mac 24MiB window & covers >200ms reroutes)
# Keep rmem_default/wmem_default at kernel default (212992) to avoid static bufferbloat
net.core.rmem_max = 25165824
net.core.wmem_max = 25165824
net.ipv4.tcp_rmem = 4096 131072 25165824
net.ipv4.tcp_wmem = 4096 65536 25165824

# 2. Global TCP Memory Guardrail (in 4KB pages: 192MiB / 256MiB / 384MiB)
net.ipv4.tcp_mem = 49152 65536 98304

# 3. Proxy Anti-Bufferbloat & Low-Jitter Backpressure (128KiB ~= 2.1ms wire buffer at 500Mbps)
net.ipv4.tcp_notsent_lowat = 131072

# 4. Preserve BBR cwnd across idle intervals (pairs with Surge reuse=true)
net.ipv4.tcp_slow_start_after_idle = 0

# 5. Enable Client + Server TCP Fast Open (bit0 + bit1 = 3, pairs with Snell v6 dual-stack TFO)
net.ipv4.tcp_fastopen = 3

# 6. On-demand PMTU Blackhole Probing (1 = probe only on blackhole, safe for PPPoE/IPv6)
net.ipv4.tcp_mtu_probing = 1

# 7. Connection Lifecycle, Zombie Cleanup & 1vCPU Burst Backlog
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 30
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.core.netdev_max_backlog = 2500
net.ipv4.tcp_max_syn_backlog = 1024
EOF
```

---

### Step 3：写入出站 IPv6 隐私扩展 `/etc/sysctl.d/99-ipv6-privacy.conf`

让 VPS 出站 IPv6 自动生成临时随机地址以隐藏网卡 MAC（EUI-64），同时保留入站固定 IPv6 不变（24h/48h 日轮换）：

```bash
cat <<'EOF' > /etc/sysctl.d/99-ipv6-privacy.conf
net.ipv6.conf.all.use_tempaddr = 2
net.ipv6.conf.default.use_tempaddr = 2
net.ipv6.conf.eth0.use_tempaddr = 2

net.ipv6.conf.all.temp_prefered_lft = 86400
net.ipv6.conf.default.temp_prefered_lft = 86400
net.ipv6.conf.eth0.temp_prefered_lft = 86400

net.ipv6.conf.all.temp_valid_lft = 172800
net.ipv6.conf.default.temp_valid_lft = 172800
net.ipv6.conf.eth0.temp_valid_lft = 172800
EOF
```

---

### Step 4：停用冗余 `tuned`、将日志改为纯内存模式并生效 sysctl

1. 停用与 `vm.swappiness=15` 冲突且占 ~32 MiB 内存的 `tuned`；
2. 将 `systemd-journald` 设为纯内存盘存储（`Storage=volatile`，上限锁死 `24M` 适配 `/run` 97M tmpfs），彻底消除日常 SSD 写入：

```bash
systemctl disable --now tuned 2>/dev/null || true

mkdir -p /etc/systemd/journald.conf.d
cat <<'EOF' > /etc/systemd/journald.conf.d/99-ram-only.conf
[Journal]
Storage=volatile
RuntimeMaxUse=24M
EOF
systemctl restart systemd-journald
rm -rf /var/log/journal

sysctl --system
```

---

### Step 5：配置 `eth0` 聚合防限速整形 `HTB (580/600Mbit) + FQ (flow_limit 1000)` 并开机自启

将 2Gbps 物理出站总速率平滑约束在移动 500M 家宽真实余量上限（580–600M）以内，杜绝多流并发撞击运营商限速器丢包，同时保留 64KB TSO 卸载、BBR 原生 pacing 与 2Gbps 入站高速回源：

```bash
cat <<'EOF' > /etc/systemd/system/eth0-fq.service
[Unit]
Description=Configure HTB 580/600Mbit + FQ qdisc on eth0 (anti-policer & BBR pacing)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c "/usr/sbin/tc qdisc del dev eth0 root 2>/dev/null || true; /usr/sbin/tc qdisc add dev eth0 root handle 1: htb default 10 && /usr/sbin/tc class add dev eth0 parent 1: classid 1:10 htb rate 580mbit ceil 600mbit burst 1m cburst 1m quantum 60000 && /usr/sbin/tc qdisc add dev eth0 parent 1:10 handle 10: fq limit 10000 flow_limit 1000"
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now eth0-fq.service
```
*(注：日后若家宽升级至 1000M，把上面 `rate 580mbit ceil 600mbit` 改为 `rate 1050mbit ceil 1100mbit` 后 `systemctl restart eth0-fq.service` 即可。)*

---

### Step 6：部署本机纯内存 DNS 预取缓存引擎 `Unbound`（`0 msec` 命中 + 防超时兜底）

利用空闲内存划拨 ~96 MiB 缓存池（可存 20 万+ 域名记录），仅监听本机 `127.0.0.1:53`（绝不对外网暴露），开启 `prefetch`（到期前后台静默刷新）与 `serve-expired`（上游波动时毫秒级秒回缓存）：

> **注意**：Debian 13 精简云镜像默认未带 `/var/lib/unbound/root.key`，必须按下方命令先移除 `root-auto-trust-anchor-file.conf` 并关闭 `unbound-resolvconf.service`（保持系统 `/etc/resolv.conf` 原样不动，避免与 cloud-init 冲突）。

```bash
apt-get update && apt-get install -y unbound bind9-dnsutils
rm -f /etc/unbound/unbound.conf.d/root-auto-trust-anchor-file.conf
systemctl disable --now unbound-resolvconf.service 2>/dev/null || true

cat <<'EOF' > /etc/unbound/unbound.conf.d/99-dmit-cache.conf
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

    # ~96 MiB RAM cache footprint (200k+ records)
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
EOF

unbound-checkconf
systemctl reset-failed unbound.service 2>/dev/null || true
systemctl enable --now unbound.service
systemctl restart unbound.service
apt-get clean
```

---

### Step 7：配置 Snell v6.0.0 接入本机 `Unbound` 内存缓存（带 `1.1.1.1` 双保险）

`/etc/snell/snell-server.conf`（通过 `dns = 127.0.0.1, 1.1.1.1` 优先走本机内存缓存，万一 `unbound` 维护停止也能无缝秒切 `1.1.1.1`）：

```ini
[snell-server]
listen = 0.0.0.0:18280,[::]:18280
psk = <替换为你的PSK>
mode = default
dns-ip-preference = default
dns = 127.0.0.1, 1.1.1.1
```

`/etc/systemd/system/snell.service`（声明在 `unbound.service` 之后启动）：

```bash
cat <<'EOF' > /etc/systemd/system/snell.service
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
EOF

systemctl daemon-reload
systemctl enable --now snell.service
systemctl restart snell.service
```

---

## 二、VPS 一键全量验收命令（重装跑完复制核对）

```bash
echo "=== 1. 核心 Sysctl (应见 25165824 与 49152 65536 98304) ==="
sysctl net.core.default_qdisc net.ipv4.tcp_congestion_control \
  net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.tcp_mem \
  net.ipv4.tcp_notsent_lowat net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_fastopen \
  net.ipv4.tcp_mtu_probing net.core.netdev_max_backlog net.ipv4.tcp_max_syn_backlog \
  net.ipv4.tcp_tw_reuse net.ipv4.tcp_fin_timeout \
  net.ipv4.tcp_keepalive_time net.ipv4.tcp_keepalive_intvl net.ipv4.tcp_keepalive_probes \
  vm.swappiness net.ipv6.conf.eth0.use_tempaddr

echo "=== 2. HTB + FQ 队列状态 (htb 580/600Mbit + fq flow_limit 1000p, dropped 0) ==="
tc -s class show dev eth0
tc -s qdisc show dev eth0

echo "=== 3. Unbound 0ms 内存缓存命中与 Snell 绑定验证 ==="
dig @127.0.0.1 www.youtube.com +stats | grep "Query time"
dig @127.0.0.1 www.youtube.com +stats | grep "Query time"
journalctl -u snell.service -n 10 --no-pager | grep "Effective IPv4 DNS"

echo "=== 4. 服务状态、纯内存日志与内存余量 ==="
systemctl is-active unbound.service snell.service eth0-fq.service systemd-journald tuned.service || true
ls -ld /var/log/journal 2>&1 || true
df -h /run /
free -h

echo "=== 5. 监听端口安全检查 (53 仅限 127.0.0.1，18280 双栈) ==="
ss -tulnp
```

---

## 三、Surge 客户端配置标准（详见同目录 `04-surge-profile.conf`）

完整可直接导入的精简高效模板已保存在同目录 `04-surge-profile.conf`，核心节点写法：

```ini
[Proxy]
DMIT-v4 = snell, <你的域名>, 18280, psk=<你的PSK>, version=6, mode=default, reuse=true, tfo=true, ecn=auto, ip-version=v4-only, block-quic=auto
DMIT-v6 = snell, <你的域名>, 18280, psk=<你的PSK>, version=6, mode=default, reuse=true, tfo=true, ecn=auto, ip-version=v6-only, block-quic=auto

[Proxy Group]
Proxy = select, Auto-Dual, DMIT-v4, DMIT-v6, DIRECT
Auto-Dual = smart, DMIT-v4, DMIT-v6
Apple = select, DIRECT, Proxy
```

*(小技巧：在本地 Surge 中把你 DMIT 的服务器 IP 加入 `skip-proxy` 或 `IP-CIDR,<你的VPS_IP>/32,DIRECT,no-resolve`，这样 SSH 管理重启 `snell.service` 时永远不会断开当前终端连接。)*

---

## 四、Mac 端临时调优命令与家庭网络备忘（不做永久系统修改）

### 1. Mac 端按需临时生效命令（重启自动还原系统默认）

日常多线程下载无需修改；仅在需要跑满**单线程**跨洋大文件下载/测速时，在终端临时执行（重启 Mac 即 100% 恢复出厂默认）：

```bash
sudo sysctl -w \
  kern.ipc.maxsockbuf=33554432 \
  net.inet.tcp.autorcvbufmax=25165824 \
  net.inet.tcp.recvspace=524288
```
> 保持 `sendspace=131072`、`autosndbufmax=4194304`、`win_scale_factor=3`、`delayed_ack=3` 默认不动。

### 2. 无线与终端边界备忘
- **家庭 Wi-Fi**：当前小米路由器 `5GHz 149 信道 (80MHz)` 在你家环境中拥有 **0 邻居干扰**与 **43–48 dB 信噪比**，2.4GHz 在 `6 信道 (20MHz)`，保持现状最优；**切勿**听信系统诊断改成仅 20MHz 频宽的 `165` 信道。若单台路由未组 Mesh 可顺手关闭小米后台「米家畅快连」。
- **终端差异**：iPhone 受 iOS `4 MiB` 接收窗口硬限，单流下载极值 ~223 Mbps（多线程仍可跑满，上传可满 50M）；Mac 上运行 iOS 版 Surge 经 `utun4` 单流上传已达 ~33.5 Mbps（临时走本地端口 `127.0.0.1:6152` 可达 45–50 Mbps）。

---

## 五、VPS 一键回滚方案

如需彻底还原至镜像初始状态：

```bash
sed -i '/^\s*dns\s*=/d' /etc/snell/snell-server.conf
systemctl restart snell.service
systemctl disable --now unbound.service eth0-fq.service 2>/dev/null || true
apt-get purge -y unbound && apt-get autoremove -y
rm -f /etc/unbound/unbound.conf.d/99-dmit-cache.conf \
      /etc/systemd/journald.conf.d/99-ram-only.conf \
      /etc/sysctl.d/99-dmit-proxy-opt.conf \
      /etc/systemd/system/eth0-fq.service
mkdir -p /var/log/journal
systemctl restart systemd-journald
systemctl daemon-reload
systemctl enable --now tuned 2>/dev/null || true
reboot
```
