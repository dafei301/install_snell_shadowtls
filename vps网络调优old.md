# DMIT LAX.EB.CORONA + Snell v6 + Surge 全链路优化终版手册（重装速查 SOP）

> **文档状态**：**已在生产 VPS 实装，并通过 20:30–20:40 中国移动黄金晚高峰全场景压测定稿**
> **用途**：VPS 重装 Debian 13 后的一站式复现手册。所有参数均经 Linux 6.12 内核机制核验、Surge 官方文档对齐及移动晚高峰控制变量实测收敛，专为 **1C1G（965 MiB RAM）稳定跑满 500M 下行 / 50M 上行（RTT ~140–150ms）、极低重传、极低满载抖动、零 OOM 风险** 设计。

---

## 0. 环境画像与 20:35 黄金晚高峰实测成果

- **服务端**：DMIT LAX.EB.CORONA（KVM，1 vCPU AMD EPYC 9654 / 1GB RAM / 20GB SSD / 2Gbps 端口，IPv4 + IPv6 `/64` 双栈，Debian 13 / Linux `6.12.95+deb13-amd64`），仅运行 `snell-server v6.0.0`。
- **客户端**：中国移动家宽（500 Mbps 下行 / 50 Mbps 上行，CMIN2 回程实测 `141–145ms`），MacBook Pro（Apple Silicon / macOS 27+，运行 iOS 版 Surge）+ iPhone（iOS 版 Surge），域名双栈接入。

### 20:35 黄金晚高峰实测对比数据（Wi-Fi 无线环境）

| 验证维度（20:30–20:40 晚高峰） | 调优前 / 仅单流限速（纯 `FQ`） | **终版方案（内核调优 + `HTB 580/600M + FQ`）** |
| --- | --- | --- |
| **8 线程 240MB 重度并发重传率** | 纯 `FQ` 无聚合上限：多流叠加打出近 2Gbps 突发撞击移动限速器，重传高达 **`6.72%–17.94%`**（单次丢 `1.7万–4.6万` 包） | **重传骤降至 `0.04%–0.26%`（直降 25–430 倍），伪重传 `DSACK = 0`** |
| **8 线程满载并发 Ping 延迟与抖动** | 满载平均 `183.3 ms`，峰值冲至 **`282.6 ms`**，抖动 **`38.7 ms`** | **满载平均仅 `150.4–153.8 ms`（比空载仅高 `2–3 ms`！），抖动压至 `2.8–7.8 ms`（直降 5–10 倍）** |
| **单流峰值与并发峰值吞吐** | 原 `tcp_wmem=4MiB` 锁死在 ~150–220 Mbps | **20:36 晚高峰单流实测 `395–474 Mbps`（非高峰 IPv6 单流峰值 `631 Mbps`），晚高峰多流稳定 `430–459 Mbps`** |
| **海外网页真实响应（HTTPS TTFB）** | 每次停顿慢启动 + 重复握手 | **Google `149.6 ms`、YouTube `148.7 ms`、GitHub `161.9 ms`（完全贴合 1×RTT 物理光速极限）** |
| **1vCPU 与 1GB 内存开销** | `tuned` 冲突占 32 MiB；`CAKE` 拆包占 CPU 偏高 | **满载 1vCPU 仅占 `16%–32%`；重启稳定态可用内存高达 `742–750 MiB`，`Swap = 0B`，`TCPMemoryPressures = 0`** |

---

## 一、VPS 服务端重装后操作步骤（按顺序一键执行）

### Step 1：核对镜像默认预置项（避免重复配置）

DMIT Debian 13 镜像默认已内置以下合理配置，**如已存在则保持原样不要重复写入**：
- `/etc/sysctl.d/99-bbr-network.conf`：含 `net.core.default_qdisc = fq`、`net.ipv4.tcp_congestion_control = bbr`、`vm.swappiness = 15`、`kernel.panic = -1`、`net.ipv6.conf.all.accept_ra = 2`、`net.ipv6.conf.default.accept_ra = 2`、`net.ipv6.conf.all.autoconf = 1`。
- `/etc/systemd/system.conf.d/99-cloud-init-nofile.conf`：含 `DefaultLimitNOFILE=65535:65535`。
- 1 GiB `/swapfile`（若重装后无 Swap，建议补建 1 GiB swapfile 作为 1GB 内存兜底防线）。

核对命令：
```bash
cat /etc/sysctl.d/99-bbr-network.conf
swapon --show
grep -R "LimitNOFILE" /etc/systemd/system.conf* 2>/dev/null
```

---

### Step 2：写入核心网络调优文件 `/etc/sysctl.d/99-dmit-proxy-opt.conf`

直接复制执行：

```bash
cat <<'EOF' > /etc/sysctl.d/99-dmit-proxy-opt.conf
# DMIT LAX.EB.CORONA (1C1G, 2Gbps) <-> China Mobile 500M/50M (~140-160ms RTT)
# Note: fq, bbr, vm.swappiness=15, kernel.panic=-1, accept_ra=2 already in 99-bbr-network.conf

# 1. Socket & TCP Buffers (16MiB max covers 500M*160ms BDP + BBR gain + remote upstream window)
# Keep rmem_default/wmem_default at kernel default (212992) to avoid idle socket memory waste
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 131072 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216

# 2. Global TCP Memory Guardrail (in 4KB pages: 128MiB / 192MiB / 256MiB, safe on 965MiB RAM)
net.ipv4.tcp_mem = 32768 49152 65536

# 3. Proxy Anti-Bufferbloat & Low-Jitter Backpressure (128KiB ~= 2.1ms wire buffer at 500Mbps)
# Empirically proven to cut retransmission & buffer pruning while halving unsent queue RAM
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

> **明确保持不变的合理默认项**：`somaxconn=4096`、`tcp_ecn=2`、`tcp_timestamps=1`、`tcp_sack=1`、`tcp_dsack=1`、`tcp_window_scaling=1`、`tcp_moderate_rcvbuf=1`、`tcp_adv_win_scale=1`、`rmem_default/wmem_default=212992`。

---

### Step 3：写入出站 IPv6 隐私扩展 `/etc/sysctl.d/99-ipv6-privacy.conf`

让 VPS 出站 IPv6 自动使用随机临时地址以隐藏网卡 MAC（EUI-64），同时保留入站固定 IPv6 不变；采用 24 小时优先 / 48 小时有效周期，避免每小时换 IP 触发目标站风控：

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

### Step 4：停用冲突且占内存的 `tuned` 并加载 sysctl

`tuned`（`virtual-guest`）与 `vm.swappiness=15` 冲突且常驻占用 ~32 MiB 内存（对纯代理无增益）：

```bash
systemctl disable --now tuned 2>/dev/null || true
sysctl --system
```

---

### Step 5：配置 `eth0` 聚合防限速整形 `HTB (580/600Mbit) + FQ (flow_limit 1000)` 并开机自启【晚高峰核心升级】

**为什么用 `HTB 580/600M + FQ` 替代单纯 `FQ`（20:35 晚高峰实测决定性差异）**：
- DMIT 物理网口为 **2,000 Mbps**，而你本地中国移动 500M 家宽在运营商光猫/BRAS 侧存在约 **580–600 Mbps** 的硬限速器（Policer）。
- 纯 `FQ` 的 `maxrate` 只能限制**单条流**；一旦浏览器/下载器/测速并发开启 6–8 条流，聚合发包速率仍会瞬间冲向 **1.5–2.0 Gbps**，直接撞上移动限速器引发大面积尾部丢包（实测 8 线程重传率飙至 `6.7%–17.9%`、延迟暴涨至 `282 ms`）。
- 采用 **`HTB (rate 580mbit ceil 600mbit burst 1m)` 作为聚合总阀门 + `FQ (flow_limit 1000)` 作为叶队列**：
  1. 完整保留 64KB TSO 硬件卸载（不像 `CAKE` 拆包消耗 CPU 且压低单流速度）与 `sch_fq` 原生 BBR pacing；
  2. 将整机出站总速率平滑约束在移动 500M 家宽的真实余量上限（580–600M）以内，多流并发不再撞墙丢包，满载边下载边看网页/打视频延迟仅波动 **2–4 ms**；
  3. 仅作用于 `eth0` 出站（TX），VPS 从海外源站拉取数据（RX）依然享受完整 **2,000 Mbps** 入站带宽。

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
*(备注：未来若本地家宽升级至 1000M，只需把上面 `rate 580mbit ceil 600mbit` 相应改为 `rate 1050mbit ceil 1100mbit` 并 `systemctl restart eth0-fq.service` 即可。)*

---

### Step 6：Snell v6.0.0 配置与服务模板

`/etc/snell/snell-server.conf`：

```ini
[snell-server]
listen = 0.0.0.0:18280,[::]:18280
psk = <替换为你的PSK>
mode = default
# default = 双栈回源（配合 Step 3 自动使用临时隐私 IPv6）；若部分站点对 IPv6 风控严也可填 prefer-ipv4
dns-ip-preference = default
```

`/etc/systemd/system/snell.service`：

```ini
[Unit]
Description=Snell v6.0.0 Proxy Server
After=network-online.target
Wants=network-online.target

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
```

配置完成后重启 Snell：

```bash
systemctl restart snell.service
```

---

## 二、VPS 一键验收命令（重装跑完复制核对）

```bash
echo "=== 1. 核心 Sysctl ==="
sysctl net.core.default_qdisc net.ipv4.tcp_congestion_control \
  net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.tcp_mem \
  net.ipv4.tcp_notsent_lowat net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_fastopen \
  net.ipv4.tcp_mtu_probing net.core.netdev_max_backlog net.ipv4.tcp_max_syn_backlog \
  net.ipv4.tcp_tw_reuse net.ipv4.tcp_fin_timeout \
  net.ipv4.tcp_keepalive_time net.ipv4.tcp_keepalive_intvl net.ipv4.tcp_keepalive_probes \
  vm.swappiness net.ipv6.conf.eth0.use_tempaddr

echo "=== 2. HTB + FQ 队列状态 (应看到 htb 580Mbit/600Mbit + fq flow_limit 1000p, dropped 0) ==="
tc -s class show dev eth0
tc -s qdisc show dev eth0

echo "=== 3. IPv6 临时出站地址 (应同时存在 temporary 与 mngtmpaddr) ==="
ip -6 a show dev eth0

echo "=== 4. 服务与内存 (snell/eth0-fq 为 active，tuned 为 inactive) ==="
systemctl is-active snell.service eth0-fq.service tuned.service || true
free -h

echo "=== 5. Snell 监听与 FD 限制 (应为 65535) ==="
ss -tulnp | grep 18280
grep "Max open files" /proc/$(systemctl show snell.service -p MainPID --value)/limits
```

---

## 三、Surge 客户端标准配置（iPhone & Mac 通用）

### 1. `[Proxy]` 与 `[Proxy Group]` 节点配置（两种方式二选一）

**方式 A（进阶推荐：同域名显式拆 v4 / v6 进 `smart` 智能组，告别 Happy Eyeballs 盲区）**
无需额外配置子域名，直接对同一个双栈域名分别指定 `ip-version=v4-only` 与 `v6-only`，交由 Surge `smart` 策略组综合延迟、持续吞吐与丢包率动态优选（且在面板中一眼可见当前走 v4 还是 v6）：

```ini
[Proxy]
DMIT-v4 = snell, <你的域名>, 18280, psk=<你的PSK>, version=6, mode=default, reuse=true, tfo=true, ecn=auto, ip-version=v4-only, block-quic=auto
DMIT-v6 = snell, <你的域名>, 18280, psk=<你的PSK>, version=6, mode=default, reuse=true, tfo=true, ecn=auto, ip-version=v6-only, block-quic=auto

[Proxy Group]
DMIT = smart, DMIT-v4, DMIT-v6
```

**方式 B（极简但单节点：由系统/Surge 双栈竞速）**
```ini
[Proxy]
# 若实测 IPv6 持续低延迟/零重传，也可将 ip-version=dual 改为 ip-version=prefer-v6
DMIT = snell, <你的域名>, 18280, psk=<你的PSK>, version=6, mode=default, reuse=true, tfo=true, ecn=auto, ip-version=dual, block-quic=auto
```

- `version=6, mode=default`：对齐服务端 Snell v6.0.0。
- `reuse=true` ↔ VPS `tcp_slow_start_after_idle=0`：长连接池复用（实测晚高峰 Google/YouTube 热连接 TTFB 仅 **149 ms**，等于单次物理 RTT）。
- `tfo=true` ↔ VPS `tcp_fastopen=3`：新建隧道省 1 RTT。
- `ip-version=dual`（或 `prefer-v6`）：Happy Eyeballs 双栈竞速择优。
- `ecn=auto` ↔ VPS `tcp_ecn=2`：安全被动协商。
- `block-quic=auto`（或 `on`）：Snell v6 已移除 QUIC Proxy Mode，阻断代理 QUIC 让流量回退 HTTP/2 over TCP，吃满 BBR + HTB/FQ 整形红利。
- **避坑**：不要加 `udp-relay=true`（Snell v3+ 原生支持 UDP），不要加 `obfs`。

### 2. `[General]` 核对项

```ini
[General]
ipv6 = true
ipv6-vif = auto
dns-server = system, 223.5.5.5, 119.29.29.29
```

- **避坑**：不要把大流量视频/测速域名（如 `*.googlevideo.com`、`*.icloud-content.com`）放进 MitM 列表；国内遥测/广告域名（如 `*.jddebug.com`）建议分流 `DIRECT` 或 `REJECT`。

---

## 四、Mac 端临时调优命令与已知边界备忘（不做永久系统修改）

### 1. Mac 端按需临时生效命令（重启自动还原系统默认）

macOS 27 冷启动默认 `kern.ipc.maxsockbuf = 8 MiB`、`autorcvbufmax = 4 MiB`，在 150 ms 延迟下会将 Mac **单线程**下载上限限制在 ~223 Mbps（多线程下载不受影响，默认即可跑满 400–500M）。

**日常无需修改**；仅在需要测试或跑满**单线程**跨洋大文件下载时，在终端临时执行以下一条命令即可（**不写任何系统持久化文件，重启 Mac 自动 100% 还原**）：

```bash
# 顺序不可颠倒：先放宽 maxsockbuf (32MiB)，再设 autorcvbufmax (24MiB) 与 recvspace (512KiB)
sudo sysctl -w \
  kern.ipc.maxsockbuf=33554432 \
  net.inet.tcp.autorcvbufmax=25165824 \
  net.inet.tcp.recvspace=524288
```

> **禁止改动的 Mac 参数**：保持 `sendspace=131072`、`autosndbufmax=4194304`、`win_scale_factor=3`、`delayed_ack=3` 默认不动。

### 2. 已知物理与软件边界备忘（避免日后误判为 VPS 问题）

- **iOS 版 Surge 跑在 Mac 上**：晚高峰实测 `utun4` 下单流上传已提升至 ~33.5 Mbps（本地代理端口 `127.0.0.1:6152` 实测最高可达 45–50 Mbps）。
- **iPhone 单线程下载上限**：iOS 硬限制单连接接收窗口为 `4 MiB`（`wscale=6`），150 ms 下单流物理上限约 **223 Mbps**（实测 200+ Mbps 已达极值），多线程下载仍可跑满，单流上传可满 50 Mbps。
- **家庭 Wi-Fi 信道与上行 SQM**：
  - 若 Mac 多线程下载跌至 300M 左右，按住 `Option` 点击菜单栏 Wi-Fi 图标检查协商速率（Transmit Rate）；若掉到 ~600 Mbps（MCS 5–6）说明同信道拥挤（如信道 149 强邻居干扰），切换路由器 5GHz 到空闲信道（如 `36 / 44 / 157 / 161`）即可拉满。
  - 若家中有主路由（OpenWrt / 爱快 / 梅林等）且经常跑满 50M 上行（如网盘/iCloud 备份），可在主路由对上行开启 SQM（`fq_codel` 或 `cake`，限速设为 ~`45 Mbps`），防止上行跑满时拖慢全家延迟。

---

## 五、VPS 一键回滚方案

如需将 VPS 恢复至镜像初始状态：

```bash
rm -f /etc/sysctl.d/99-dmit-proxy-opt.conf
systemctl disable --now eth0-fq.service 2>/dev/null || true
rm -f /etc/systemd/system/eth0-fq.service
systemctl daemon-reload
systemctl enable --now tuned 2>/dev/null || true
reboot
```
