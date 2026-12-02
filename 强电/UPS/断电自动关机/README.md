# UPS 断电有序关机方案（山特 C10KS + NMC-G2，Ceph 友好版）

一拖多：一台**非 Ceph 成员的独立 Linux 物理机**作 NUT 主机，通过 SNMP 读 UPS 的 NMC-G2 状态；断电后启动计时器，倒计时内来电则取消，到点仍未来电则由主机通过 SSH 编排所有节点有序关机。

## 核心设计：为什么不用 FSD

FSD（Forced Shutdown）是 NUT 的广播式强制关机：主机 `upsmon -c fsd` 后所有从机同时收到信号各自关机。对 Ceph 集群有两个硬伤：

1. 多个 mon 无序掉线，3 节点剩 1 个时 quorum 丢失，仍在运行的 VM 的 IO 会 hang；
2. OSD 掉线被标记 out，触发 PG 重映射和数据迁移，来电后恢复慢甚至需人工介入。

本方案让 NUT **只负责感知和通知**，关机顺序由编排脚本控制：在还有 quorum 时先设好 Ceph 维护标志，再逐节点停机。依据 Red Hat / IBM 官方 Ceph 停机流程（先设维护标志，再逐节点停服务）。

## 拓扑与角色

```
市电 → 山特 C10KS（内置 NMC-G2，SNMP v2c / RFC1628 MIB）
              │ SNMP/UDP 161
        NUT 主机（独立 Linux 物理机，非 Ceph 成员，netserver）
              │ SSH 免密，按序调用
    ┌─────────┼──────────────┐
    v         v              v
普通 Linux 节点  PVE 节点 1/2/3   （主机最后自关）
(srv1, srv2)   (Ceph mon+OSD)
```

- **主机必须是非 Ceph 成员**：否则设完标志它自己先失去 quorum，编排跑不完。
- **网关、交换机等网络设备也须接 UPS**，否则 SSH 编排链路会断。
- NMC-G2 支持 SNMP v1/v2c/v3、RFC1628 标准 MIB 与 EPPC MIB。

## 断电终态与电池保护

关机流程跑完后，理想终态是**只剩树莓派（NUT 主机）和网络设备（交换机、网关）持续运行**，其余节点全部安全关机。来电后网络设备先起、节点靠 BIOS AC Recovery 自启、树莓派一直在线（或电池耗尽真断电后重新上电自启）。

但这个终态带来一个容易被忽略的问题：**轻载放电最伤电池**。只剩几十瓦负载时电池电压下降慢，UPS 的低压硬保护来得更晚，反而放得更深。放电分三阶段：

| 阶段 | 负载 | 电量 | 保护机制 |
|---|---|---|---|
| ① 满载放电 | 全部节点在线 | 100% → 约 90% | NUT 计时 300 秒后启动关机 |
| ② 轻载放电 | 只剩主机+网络设备 | 缓慢降到 30% | **NMC 低电量关输出**（主动） |
| ③ 停止放电 | UPS 输出关闭 | 保留约 30% | 硬保护：单节 10.5V（最后防线，已伤电池，不依赖） |

**三层保护，互不冲突**：

| 层次 | 机制 | 触发点 | 作用 |
|---|---|---|---|
| 第一层 | NUT upssched | 断电 300 秒 | 关服务器，保数据 |
| 第二层 | NMC 低电量关输出 | 电池 30% | 关 UPS 输出，保电池 |
| 最后防线 | UPS 硬电压保护 | 单节 10.5V | 防止过放到底（此时已伤电池） |

### NMC-G2 低电量关输出设置（Web 界面）

NMC-G2 手册 2.5.3「停电关机」、2.4.3「关机排程」提供此功能：

1. 进入 **保护 → 停电关机**（或"管理 → UPS 关机"，不同固件版本菜单名略有差异）。
2. 触发条件选 **「低于电池容量设定值」**，阈值设 **30%**（想更保守可设 40%）。手册默认值为 30%。
3. 动作类型选 **「UPS 关闭」**；从触发到关输出的延迟默认 120 秒，按需要调整。
4. 确认 **「电池恢复后自动开机输出」**（手册称 UPS Restart threshold）已开启——UPS 关输出后来电必须自动恢复，否则树莓派和网络设备也要人工开机，整套自动化断掉。

> 也可按"剩余放电时间"或"放电时长"设条件（如后备 10 小时、放到 9 小时关输出），原理相同：提前切断负载，让电池保留适当电量，不让电压降到 10.8V 以下。

> 注意：NMC-G2 自带 CR1220 纽扣电池保存时间，掉电后时钟不丢；这比树莓派的情况好——树莓派无板载 RTC，长时间断电后来电时间会短暂不准，依赖 NTP 校正（见主机选型一节）。

### 机房系统盘点框架

逐个系统分析时，按以下五个维度定位，最后汇总成完整关机清单与顺序：

| 维度 | 要确认什么 |
|---|---|
| **供电** | 接哪台 UPS / 哪路市电？是否在断电保护范围内？ |
| **角色** | 跑什么服务？有无状态（数据库、VM、Ceph）？ |
| **关机动作** | 需要优雅关机、直接断电、还是保持运行？ |
| **编排位置** | 第几步关？与其他系统有无依赖顺序？ |
| **来电自启** | BIOS AC Recovery？还是手动？ |

**前提**：理想终点成立的条件是电池撑到所有节点关完。若某些系统耗电大、关得慢，电池提前见底，终点会退化为"所有设备同时断电"——这属于供电容量规划问题，不是软件能解决的。

## 主机选型：x86 物理机 vs 树莓派

两者都满足"独立物理机"要求，区别在**来电自启**：

| | x86 物理机 | 树莓派 |
|---|---|---|
| 来电自启 | BIOS 设 AC Recovery = Power On 即可 | 无 BIOS，执行 `poweroff` 后即使 5V 仍在也不会自启 |
| 功耗 | 30～100 W | 5～15 W（同样电池容量下续航长得多） |
| 主机是否关机 | 关（最后一步） | **不关**，一直运行 |
| 适用 | 有机房现成机器 | 推荐，省电、体积小 |

**树莓派配置方法**：把 `ups-orchestrated-shutdown` 和 `ups-emergency-shutdown` 顶部的 `HOST_SHUTDOWN` 改为 `0`，编排/紧急脚本执行完所有节点关机后，主机不再自行 `poweroff`，而是保持运行等待来电。

为什么这样更可靠：树莓派功耗极低，不关机没有实际负担；若市电长时间不来导致电池耗尽，5V 会**真正断电**，来电恢复供电相当于重新插电，树莓派会自动启动——反而避开了 `poweroff` 后不自启的坑。

注意这里有两层兜底：正常情况下 NMC-G2 会在电池 30% 时主动关闭 UPS 输出（保护电池，见「断电终态与电池保护」）；只有市电长时间不来、连这一层也走完时才会真正耗尽——那属于供电系统容量规划问题，不是软件能解决的。

树莓派其余部署要点：

- **系统**：Raspberry Pi OS Lite，装 `nut nut-server nut-client snmp`；`snmp-ups` 驱动在 ARM 上正常支持，`ups.conf` 照抄即可。
- **网络**：用有线网口，不用 WiFi——WiFi 依赖 AP，AP 重启期间 NUT 会失联。
- **存储**：NUT 日志持续写，建议高耐久 SD 卡（SanDisk Max Endurance）或 USB SSD；日志可放 tmpfs 减少写入。
- **供电**：USB-C 电源适配器质量要好，确保电池耗尽再恢复时输出稳定。
- **时间**：无板载 RTC，长时间断电后来电时间可能不准（依赖 NTP 同步）；要精确日志可加 DS3231 RTC 模块。

## 关机顺序（务必理解）

```
断电 300 秒仍未来电
  ↓
① 趁有 quorum：在 pve1 上设 Ceph 维护标志
   noout / norecover / norebalance / nobackfill / nodown
  ↓
② 关普通 Linux 节点（不影响 Ceph）
  ↓
③ 逐节点关 PVE：每节点 停VM → 停OSD → 停mon/MGR → poweroff
   等该节点 ping 不通，再处理下一台
  ↓
④ 主机自己最后关机
```

3 节点 Ceph 关掉第 1 台后剩 2 个 mon（quorum 成立），关掉第 2 台后只剩 1 个（quorum 丢失）。**所有需要 quorum 的操作必须在还剩 2 个 mon 时完成**——这是步骤 ① 放在最前面的原因。

- `noout`：OSD 下线不标记 out，不触发 PG 重映射
- `norecover` / `norebalance` / `nobackfill`：阻止后台数据搬运
- `nodown`：心跳丢失不标记 down

编排中途若市电恢复，每个节点关机前都会复查 `ups.status`，发现 OL 立即中止后续关机（已关节点靠 AC Recovery 自启）。

## 文件说明

| 文件 | 部署到 | 作用 |
|---|---|---|
| `primary/ups.conf` | 主机 `/etc/nut/` | snmp-ups 轮询 NMC-G2 |
| `primary/nut.conf` | 主机 `/etc/nut/` | `MODE=netserver` |
| `primary/upsd.conf` | 主机 `/etc/nut/` | 监听 3493 |
| `primary/upsd.users` | 主机 `/etc/nut/` | upsmon 账号 |
| `primary/upsmon.conf` | 主机 `/etc/nut/` | 监控 UPS 状态，通知交给 upssched |
| `primary/upssched.conf` | 主机 `/etc/nut/` | ONBATT 300 秒计时，LOWBATT 30 秒紧急计时 |
| `primary/upssched-cmd` | 主机 `/usr/bin/` | 计时到点触发对应脚本 |
| `primary/ups-orchestrated-shutdown` | 主机 `/usr/local/bin/` | 主编排：设标志 → 关普通节点 → 逐节点关 PVE → 自关 |
| `primary/ups-emergency-shutdown` | 主机 `/usr/local/bin/` | 低电量紧急路径：跳过优雅停机直接 poweroff |
| `primary/ups-shutdown` | 主机 `/usr/local/bin/` | 主机自身优雅关机（编排最后一步调用） |
| `pve/ups-shutdown-pve` | 各 PVE 节点 `/usr/local/bin/` | 停 VM/CT → 停 OSD → 停 mon/MGR → poweroff |
| `pve/post-boot-unset-flags` | 任一 PVE 节点 `/usr/local/bin/` | 来电后清除 Ceph 维护标志 |
| `secondary/ups-shutdown` | 普通 Linux 节点 `/usr/local/bin/` | 停数据库/应用 → poweroff |

所有脚本和配置文件中的占位符（`<NMC_IP>`、`<强密码>`、`CEPH_NODES`、`LINUX_NODES`）部署前必须替换。

> Windows 上编辑的脚本是 CRLF 换行，直接 scp 到 Linux 会报 `bad interpreter`。用 `git clone` 拉取（仓库存的是 LF），或部署后执行 `sed -i 's/\r$//' <脚本>` 转换。

## 部署步骤

### 1. NMC-G2 侧

1. 登录 Web 界面，确认 SNMP 已启用、community 改为强 community。
2. 配置「停电关机」策略：低于电池容量 **30%** 时执行「UPS 关闭」（保护电池，详见「断电终态与电池保护」一节）。
3. 确认「电池恢复后自动开机输出」已开启——UPS 关输出后来电必须自动恢复，否则树莓派和网络设备无法自启。
4. 记录 NMC-G2 的 IP（填入 `primary/ups.conf` 的 `port`）。

### 2. SSH 免密

在 NUT 主机上生成密钥并分发到所有节点：

```bash
ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519 -N ''
for h in srv1 srv2 pve1 pve2 pve3; do
  ssh-copy-id -i /root/.ssh/id_ed25519.pub root@$h
done
```

### 3. NUT 主机

```bash
cp primary/{nut.conf,ups.conf,upsd.conf,upsd.users,upsmon.conf,upssched.conf} /etc/nut/
cp primary/upssched-cmd /usr/bin/
cp primary/ups-orchestrated-shutdown primary/ups-emergency-shutdown primary/ups-shutdown /usr/local/bin/
chmod +x /usr/bin/upssched-cmd /usr/local/bin/ups-orchestrated-shutdown \
         /usr/local/bin/ups-emergency-shutdown /usr/local/bin/ups-shutdown
systemctl restart nut-server nut-client
```

按实际节点名修改 `ups-orchestrated-shutdown` 顶部的 `CEPH_FLAG_NODE`、`CEPH_NODES`、`LINUX_NODES`。

`upsmon.conf` 关键行：

```
MONITOR c10ks@localhost 1 upsmon <强密码> primary
NOTIFYFLAG ONLINE SYSLOG+EXEC
NOTIFYFLAG ONBATT SYSLOG+EXEC
NOTIFYFLAG LOWBATT SYSLOG+EXEC
NOTIFYCMD /usr/sbin/upssched
SHUTDOWNCMD "/usr/local/bin/ups-shutdown"
```

先验证 `upsc c10ks@localhost` 能读到 `ups.status: OL` 和 `battery.charge`。若状态读不出来，把 `ups.conf` 的 `mibs=ietf` 改成 `mibs=eppc`。

### 4. PVE 节点

```bash
cp pve/ups-shutdown-pve pve/post-boot-unset-flags /usr/local/bin/
chmod +x /usr/local/bin/ups-shutdown-pve /usr/local/bin/post-boot-unset-flags
```

`datacenter.cfg` 仍需设 `ha: shutdown_policy=freeze`——本方案虽不用 FSD，但来电自启瞬间 HA 仍可能尝试迁移，freeze 可避免：

```bash
pvesh set /cluster/options -ha.shutdown_policy freeze
```

### 5. 普通 Linux 节点

```bash
cp secondary/ups-shutdown /usr/local/bin/
chmod +x /usr/local/bin/ups-shutdown
# 编辑脚本，把停服务列表改成实际的服务名
```

### 6. 来电恢复

在任一 PVE 节点上，等 `ceph -s` 显示 HEALTH_OK 后执行（脚本内已等待，可重复执行）：

```bash
/usr/local/bin/post-boot-unset-flags
```

## 关键参数

| 参数 | 位置 | 说明 |
|---|---|---|
| `orchestrate 300` | `upssched.conf` | 断电多久开始关机。**必须小于 UPS 在该负载下的续航减去整个关机流程耗时**。10 kVA 满载可能只有 5～10 分钟，若节点多、逐个等待慢，建议改 180 秒 |
| `emergency 30` | `upssched.conf` | 电池低电量兜底，一般 30 秒够 |
| `WAIT_ROUNDS=24` × `WAIT_INTERVAL=5` | 编排脚本 | 单节点最长等待 120 秒。VM 多时可加大，但会拉长总时长 |
| `CEPH_NODES` / `LINUX_NODES` | 编排脚本顶部 | 按实际主机名改 |
| `HOST_SHUTDOWN=1` | 两个关机脚本顶部 | x86 主机最后关机；**树莓派改 0**，主机保持运行 |
| 电池容量阈值 30% | NMC-G2「停电关机」 | 低于此值关 UPS 输出，避免轻载深度放电伤电池 |
| UPS 关输出延迟 120 秒 | NMC-G2「停电关机」 | 阈值触发到真正关输出的缓冲，默认 120 秒 |

## 验证清单

1. `upsc c10ks@localhost` 能读到 `ups.status: OL`、`battery.charge`。
2. SSH 免密：主机 `ssh root@pve1 hostname` 无密码返回。
3. 确认主机不在 Ceph 集群里。
4. 确认 PVE `ha.shutdown_policy=freeze` 已生效。
5. 拔 UPS 市电输入实测，观察日志 `/var/log/ups-shutdown.log`：标志是否设置成功、节点是否按序下线。
6. 恢复市电后确认 `ceph -s` 回到 HEALTH_OK，标志已清除。
7. x86 主机与所有节点 BIOS 开 AC Recovery = Power On（树莓派主机无需此步，改为确认 `HOST_SHUTDOWN=0`）；PVE VM 设 `qm set <vmid> --onboot 1`。
8. 在 NMC-G2 Web 确认「停电关机」阈值 30% 与「电池恢复后自动开机输出」已配置；若条件允许，做一次电池放电测试验证关输出与恢复。

## 已知风险

- **SSH 链路依赖网络**：断电后若交换机先掉电，编排会失败。网关/交换机必须接 UPS。
- **标志残留**：若某节点关机失败或编排中断，`noout` 等标志会一直留着，来电后需手动 `unset`（`post-boot-unset-flags` 幂等，可重复执行）。
- **总时长比 FSD 长**：逐节点等待会拉长关机过程，务必核算 UPS 续航余量。
- **主机非 Ceph 成员是硬要求**：若主机也是 Ceph 节点，设标志后它自己会先失去 quorum，编排无法完成。

---

## 附录：树莓派主机从零配置

以树莓派 4B/5 + Raspberry Pi OS Lite (64-bit) 为例。前置条件：高耐久 SD 卡或 USB SSD、有线接入接了 UPS 的交换机。

### A1. 烧录系统

1. 用 Raspberry Pi Imager 烧录 `Raspberry Pi OS Lite (64-bit)`。
2. 烧录前点右下角齿轮预配置：设 hostname `nut-host`、开启 SSH（先用密码认证）、设用户名密码（如 `pi`）、**不要配 WiFi**（用网线）。
3. 烧完插卡/SSD、接网线、接 UPS 供电，开机。

### A2. SSH 登录并切 root

```bash
ssh pi@<树莓派IP>
sudo -i                          # 后续全部以 root 操作，脚本要 SSH 到各节点
```

建议设静态 IP（路由器 DHCP 按 MAC 绑定最省事），或改 `/etc/dhcpcd.conf`：

```
interface eth0
static ip_address=192.168.1.50/24
static routers=192.168.1.1
static domain_name_servers=192.168.1.1
```

### A3. 安装 NUT

```bash
apt update && apt upgrade -y
apt install -y nut nut-server nut-client
```

`snmp-ups` 驱动包含在 `nut-server` 里，不用装 `snmpd`（只是 SNMP 客户端）。验证驱动存在：

```bash
dpkg -L nut-server | grep snmp-ups
```

### A4. 配置 NUT（6 个文件）

Windows 的 scp 对中文路径支持不好，先把 `primary/` 整个目录拷到 `D:/nut/`，再在 Windows 本机执行：

```bash
scp -r D:/nut/primary root@192.168.1.50:/tmp/nut-primary/
```

回到树莓派：

```bash
cp /tmp/nut-primary/{nut.conf,ups.conf,upsd.conf,upsd.users,upsmon.conf,upssched.conf} /etc/nut/
```

逐个修改：

**`/etc/nut/ups.conf`** — `port` 改成 NMC-G2 的实际 IP，community 改成强 community：

```
[c10ks]
    driver = snmp-ups
    port = 192.168.1.20
    community = <你的SNMP community>
    snmp_version = v2c
    mibs = ietf
    pollfreq = 15
    desc = "SANTAK C10KS + NMC-G2"
```

- `/etc/nut/nut.conf`：`MODE=netserver`
- `/etc/nut/upsd.conf`：`LISTEN 0.0.0.0 3493`（只本机读可改 `127.0.0.1`）
- `/etc/nut/upsd.users` 与 `/etc/nut/upsmon.conf`：两处 `<强密码>` 换成同一个真实密码

`/etc/nut/upsmon.conf` 确认这几行：

```
MONITOR c10ks@localhost 1 upsmon <强密码> primary
NOTIFYFLAG ONLINE SYSLOG+EXEC
NOTIFYFLAG ONBATT SYSLOG+EXEC
NOTIFYFLAG LOWBATT SYSLOG+EXEC
NOTIFYCMD /usr/sbin/upssched
SHUTDOWNCMD "/usr/local/bin/ups-shutdown"
```

收紧权限并确保 upssched 的管道目录存在：

```bash
chown root:nut /etc/nut/upsd.users /etc/nut/upsmon.conf /etc/nut/upssched.conf
chmod 640 /etc/nut/upsd.users /etc/nut/upsmon.conf /etc/nut/upssched.conf
printf 'd /run/nut 0755 nut nut -\n' > /etc/tmpfiles.d/nut-run.conf
systemd-tmpfiles --create
```

### A5. 启动并验证 NUT 读到 UPS

```bash
systemctl enable --now nut-driver
systemctl enable --now nut-server
systemctl enable --now nut-monitor
upsc c10ks@localhost ups.status       # 应输出 OL
upsc c10ks@localhost battery.charge   # 应输出百分比
```

**读不出来怎么办**：把 `ups.conf` 的 `mibs = ietf` 改成 `mibs = eppc`，`systemctl restart nut-driver` 再试；仍失败就查 `journalctl -u nut-driver -f`，确认 SNMP community 和 IP 没写错。

### A6. 配置 SSH 免密（树莓派 → 所有节点）

```bash
ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519 -N ''
for h in srv1 srv2 pve1 pve2 pve3; do
  ssh-copy-id -i /root/.ssh/id_ed25519.pub root@$h
done
ssh root@pve1 hostname            # 逐个验证无密码返回主机名
```

### A7. 部署关机脚本（树莓派关键改动）

```bash
cp /tmp/nut-primary/upssched-cmd              /usr/bin/
cp /tmp/nut-primary/ups-orchestrated-shutdown /usr/local/bin/
cp /tmp/nut-primary/ups-emergency-shutdown    /usr/local/bin/
cp /tmp/nut-primary/ups-shutdown              /usr/local/bin/
chmod +x /usr/bin/upssched-cmd /usr/local/bin/ups-*
```

编辑两个脚本顶部（`nano /usr/local/bin/ups-orchestrated-shutdown` 和 `nano /usr/local/bin/ups-emergency-shutdown`）：

```
HOST_SHUTDOWN=0                       # 原来是 1，树莓派必须改 0
CEPH_FLAG_NODE="pve1"
CEPH_NODES="pve1 pve2 pve3"
LINUX_NODES="srv1 srv2"
```

节点名按实际改。CRLF 转换：

```bash
sed -i 's/\r$//' /usr/bin/upssched-cmd /usr/local/bin/ups-*
```

**`HOST_SHUTDOWN` 留成 1 的后果**：树莓派执行 `poweroff` 后不会自启，整套自动化在来电后失效。

### A8. 各节点脚本

在**各节点**上做（树莓派只是通过 SSH 调用）：

- PVE 节点：`pve/ups-shutdown-pve` → `/usr/local/bin/`，`chmod +x`，确认 `pvesh set /cluster/options -ha.shutdown_policy freeze`
- 普通节点：`secondary/ups-shutdown` → `/usr/local/bin/`，`chmod +x`，编辑里面的服务列表

### A9. 重启服务并实测

```bash
systemctl restart nut-server nut-monitor
systemctl status nut-monitor | head
```

验证顺序（别一上来就拔市电）：

1. `upsc c10ks@localhost ups.status` → `OL`
2. 拔 UPS 市电输入，观察定时器（可 `upsschedctl -l` 查看）
3. `tail -f /var/log/ups-shutdown.log`，看标志是否设置、节点是否按序下线
4. 恢复市电，确认节点自启回来，在 PVE 上跑 `post-boot-unset-flags` 清标志

### A10. 树莓派特有注意事项

- **无板载 RTC**：长时间断电后来电时间会短暂不准，NTP 联网后自动校正；要精确日志可加 DS3231 RTC 模块。
- **SD 卡写入**：NUT 日志持续写盘，建议高耐久卡或把 `/var/log` 挂 tmpfs。
- **供电**：USB-C 电源适配器质量要好，确保电池耗尽再恢复时输出稳定。
- **网络**：只用有线；WiFi 依赖 AP，AP 重启期间 NUT 会失联。
