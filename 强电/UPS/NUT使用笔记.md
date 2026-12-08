# NUT（Network UPS Tools）入门与实践

> **这份文档怎么用**
>
> 不是 NUT 手册的中文翻译，而是**以一份典型配置为主线**的学习材料——
> 从一台山特 C10KS（NMC-G2 网卡）的实例出发，逐文件讲解。
> 学完能回答：为什么要有四个进程、upssched 到底在等什么、
> 断电后脚本是怎么被叫起来的、出问题该怎么查。
>
> 官方资料：
> - 官网 <https://networkupstools.org>
> - 用户手册 <https://networkupstools.org/docs/user-manual.chunked>
> - 支持设备库 <https://networkupstools.org/ddl/>

---

## 一、NUT 是什么，解决什么问题

UPS 厂商各有一套协议：APC 用私有协议，山特走 SNMP，Eaton 又是另一种。
**如果没有统一层，每换一个品牌就要重写一遍监控程序。**

NUT 做的事就是这一层抽象：

```
各家 UPS（私有协议）  →  NUT 统一变量名  →  你的程序只说一种话
```

统一之后，无论背后是 APC 还是山特，读电量都是 `battery.charge`，看状态都是 `ups.status: OL`。

**官网数据**：支持 195 家厂商、1389 个型号。

### 一个关键理解

NUT **不是一个程序**，而是**四个各管一段的程序**。这是理解它的第一步，也是最多人卡住的地方。

---

## 二、四个进程，各管一段

| 程序 | systemd 服务 | 职责 | 配置文件 |
|---|---|---|---|
| **驱动** `snmp-ups` | `nut-driver@c10ks` | **唯一直接与硬件对话**的进程 | `ups.conf` |
| **数据服务** `upsd` | `nut-server` | 把变量通过 TCP 3493 对外提供 | `upsd.conf`、`upsd.users` |
| **监控** `upsmon` | `nut-monitor` | 盯状态、判断事件、触发动作 | `upsmon.conf` |
| **定时器** `upssched` | 无（被 upsmon 调起） | 负责"等 N 秒再动作" | `upssched.conf` |

### 为什么拆这么细

**① 驱动与数据服务分离**：驱动要贴着硬件（USB、串口、SNMP），协议千差万别；`upsd` 提供统一的网络接口。这样"换品牌"只需换驱动，其他都不动。

**② 数据服务与监控分离**：`upsd` 是无状态的读取服务，多台机器可以同时连它。
**这正是本方案不需要 FSD 广播的原因**——每台机器自己连 `upsd` 拿状态，不需要中心广播。

**③ 定时器单独一个**：`upsmon` 只会"状态一变就叫你"，不会"等 300 秒"。
**这个等待功能就在 `upssched` 里**，也是「断电后延迟动作」这类场景最关键的一环。

---

## 三、逐文件讲解（对着你的配置看）

### 3.1 `ups.conf` —— 告诉 NUT 怎么连上 UPS

典型配置（`/etc/nut/ups.conf`）：

```ini
[c10ks]
    driver = snmp-ups
    port = <NMC_IP>
    community = public
    snmp_version = v2c
    mibs = ietf
    pollfreq = 15
    desc = "SANTAK C10KS + NMC-G2"
```

逐行含义：

| 行 | 含义 | 注意事项 |
|---|---|---|
| `[c10ks]` | **UPS 名称**，后面的命令都用它 | 全项目都用这个名字，改名要同步改所有地方 |
| `driver = snmp-ups` | 用 SNMP 驱动（对接 RFC1628 标准 MIB） | 若是 USB 连接则用 `usbhid-ups` |
| `port = <NMC_IP>` | 驱动连到哪个地址 | **要和 NMC 的实际 IP 一致**（现在是 192.168.1.240） |
| `community = public` | SNMP 团体名（即 v2c 的"口令"） | **必须和 NMC 里的公有通讯字（RO）一致**，否则连不上 |

> **SNMPv2c 的 community 就是口令**。它不像 v3 有"用户名 + 认证密码 + 私有密码"三件套，
> v1/v2c 只有一个字符串，拿到它就等于拿到对应权限。山特 NMC 有两个：
>
> | NMC 里的叫法 | 默认值 | 权限 | 用途 |
> |---|---|---|---|
> | 公有通讯字（RO, read-only） | `public` | 只读 | 读 UPS 状态——NUT 的 `ups.conf` 填这个 |
> | 私有通讯字（RW, read-write） | `private` | 读写 | `snmpset` 写控制对象（如关 UPS 输出）——只有编排的关输出步骤需要 |
>
> 依据：山特《Network Management Card 使用手册》「SNMPv1/2 配置」：
> "默认的公有通讯字密码 public，默认的私有通讯字密码 private"。
>
> **安全取舍**：RW community 能写=能关掉整个机房的 UPS 输出，务必换强口令；
> RO 只读，纯内网保持 `public` 风险不大。换 community 时 NMC Web、`ups.conf`（RO）、
> 编排配置（RO + RW）三处要同步改，否则读不到或写不进。
>
> **注意**：能读不代表能写。RO 用 `public` 读通了，只能证明只读链路好；
> RW 是否真是 `private`、NMC 是否实现 RFC1628 控制组，必须单独用 `snmpset` 验证，
> 不能从"读得到"推断。
| `snmp_version = v2c` | 协议版本 | 若 NMC 只开了 v3，这里要改成 `v3` 并加认证参数 |
| `mibs = ietf` | 用标准 MIB | 山特这类通用机型用 `ietf` 就够 |
| `pollfreq = 15` | 每 15 秒问一次 | **太频繁会增加 NMC 负担，太慢会漏事件** |
| `desc` | 描述，纯给人看 | — |

> 💡 **学习要点**：`driver` 决定了要填哪些字段。`snmp-ups` 要 `port`/`community`；
> USB 的 `usbhid-ups` 要 `port = auto`、可能要 `vendorid`/`productid`。
> 换驱动等于换一套参数，不能照抄。

### 3.2 `upsd.conf` —— 数据服务监听在哪

```ini
LISTEN 0.0.0.0 3493
```

- `0.0.0.0`：监听所有网卡，**允许局域网其他机器连接**
- `3493`：NUT 的标准端口（IANA 已注册）

> ⚠️ **安全提醒**：监听 `0.0.0.0` 意味着同网段任何机器都能连 3493。
>
> **特别注意**：NUT 的**只读访问默认不需要认证**（官方手册原文：
> "Credentials are not currently required for read-only access to NUT"）。
> 也就是说任何人连上来就能 `upsc` 读出你的负载、电量、型号。
> 写入和命令（`upsrw` / `upscmd`）才需要账号。
>
> 若只有本机用，改成 `LISTEN 127.0.0.1 3493` 更安全；
> 若非要多机访问，至少靠防火墙限制来源网段。

### 3.3 `upsd.users` —— 谁能连、能干什么

`upsmon` 连 `upsd` 需要账号。典型配置（`/etc/nut/upsd.users`）：

```ini
[upsmon]
    password = <强密码>
    upsmon primary
```

**只有监控账号，没有管理账号**——意味着不能远程执行 `upscmd`（电池测试、关蜂鸣器）。
若要这些功能，需另加一个 `[admin]`：

```ini
[upsmon]
    password = <强密码>
    upsmon primary

[admin]
    password = <另一个强密码>
    actions = SET
    instcmds = ALL
```

| 权限 | 含义 | 谁需要 |
|---|---|---|
| `upsmon primary` | 声明这是主监控，**有资格发 FSD** | 主监控机 |
| `upsmon secondary` | 从监控，只能被动接收 FSD | 若有多台机器接入 |
| `actions = SET` | 能改变量 | 管理员 |
| `instcmds = ALL` | 能执行即时命令（如电池测试、关机） | 管理员 |

> 💡 **`primary` / `secondary` 是 NUT 最容易被误解的概念**：
> 它们**不代表"谁管关机"**，只代表"谁有资格在电池耗尽时发 FSD 广播"。
> 若你们**不使用 FSD**（见第四节），`primary` 只是形式上的声明。

**密码怎么生成**：用系统随机源，并删掉 base64 里 NUT 配置不友好的字符——

```bash
P=$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 20)
```

`tr -d '/+='` 去掉 `/` `+` `=`：这些字符在 NUT 配置里容易引起解析问题。生成的密码要**同时写进 `upsd.users` 和 `upsmon.conf`**，建议先存一份（如 `/root/nut-mon-pass`），避免两处手抄不一致——密码对不上是最常见的 `Access denied` 原因。

**权限与加载顺序**：

```bash
sudo chown root:nut /etc/nut/upsd.users /etc/nut/upsmon.conf
sudo chmod 640 /etc/nut/upsd.users /etc/nut/upsmon.conf
sudo systemctl restart nut-server && sleep 2
sudo systemctl restart nut-monitor
```

- 属组必须是 `nut`（进程以该身份读），权限 `640`（文件含密码，不能给 644）。
- **顺序不能反**：`upsd` 先加载新账号，upsmon 才连得上；反了会报 `Access denied`。
- NUT 不热加载这两个文件，改了必须重启。

### 3.4 `upsmon.conf` —— 监控谁、出了事做什么

```ini
MONITOR c10ks@localhost 1 upsmon <强密码> primary
NOTIFYFLAG ONLINE  SYSLOG+EXEC
NOTIFYFLAG ONBATT  SYSLOG+EXEC
NOTIFYFLAG LOWBATT SYSLOG+EXEC
NOTIFYCMD /usr/sbin/upssched
SHUTDOWNCMD "/usr/local/bin/ups-shutdown"
HOSTSYNC 60
```

**这是最关键的配置文件**，逐行拆解：

#### `MONITOR` 行

```
MONITOR  c10ks@localhost  1  upsmon  <密码>  primary
         └────┬───────┘  │  └──┬──┘        └──┬──┘
          UPS名@主机     供电数  账号          角色
```

| 字段 | 示例取值 | 含义 |
|---|---|---|
| `c10ks@localhost` | — | 连本机的 upsd（因为驱动就在本机） |
| **`1`** | **1** | **这台 UPS 为几路电源供电**。有冗余电源的服务器可设 2 |
| `upsmon` | — | 用 `upsd.users` 里的哪个账号 |
| `primary` | — | 角色声明 |

> ⚠️ **`1` 这个数字很关键**：它表示"这台机器有 1 路电源接在这台 UPS 上"。
> 若设成 2 但实际只接了 1 路，NUT 会认为还有一路没断，**迟迟不触发关机**。

#### `NOTIFYFLAG` 行 —— 哪些事件要通知我

| 状态 | 含义 | 是否建议处理 |
|---|---|---|
| `ONLINE` | 回到市电 | ✅ `SYSLOG+EXEC` |
| `ONBATT` | **转到电池（即断电）** | ✅ **最重要的一条** |
| `LOWBATT` | 电池快耗尽 | ✅ 触发紧急关机 |
| `FSD` | 收到强制关机广播 | ❌ 不用（见下） |
| `COMMOK`/`COMMBAD` | 通信恢复/中断 | 可选，建议加 |
| `REPLBATT` | 电池需要更换 | 可选，建议加 |

`SYSLOG+EXEC` 意思是：**写系统日志 + 执行 `NOTIFYCMD`**。

#### `NOTIFYCMD` 与 `SHUTDOWNCMD` 的区别 ★ 容易混

| 指令 | 何时执行 | 典型指向 |
|---|---|---|
| `NOTIFYCMD` | **每次状态变化**都执行，带事件名参数 | `/usr/sbin/upssched`（转发给定时器） |
| `SHUTDOWNCMD` | **只在电池彻底耗尽**时执行一次 | `ups-shutdown`（紧急脚本） |

**理解这个区别是理解整套设计的关键**：

```
断电瞬间 → 状态变 ONBATT → NOTIFYCMD 执行 → upssched 开始计时 300 秒
                                              ↓ 300 秒内来电
                                            CANCEL（什么都不做）
                                              ↓ 300 秒后仍断电
                                            执行编排脚本（有序关机）
```

**所以 `NOTIFYCMD` 是"通知"，`SHUTDOWNCMD` 是"最后保命"。** 两者触发条件完全不同。

#### 分阶段接通：先做"只观察不动手"的安全态

首次配置 upsmon 时，**不要一次把动作口全打开**。先用一个不会触发任何动作的版本，确认认证链路通了：

```ini
MONITOR c10ks@localhost 1 upsmon <密码> primary
NOTIFYFLAG ONLINE  SYSLOG
NOTIFYFLAG ONBATT  SYSLOG
NOTIFYFLAG LOWBATT SYSLOG
SHUTDOWNCMD "/bin/true"
```

相比最终配置，这里刻意收敛了两处：

- `NOTIFYFLAG` **只留 `SYSLOG`，不加 `EXEC`** → 不调用 `NOTIFYCMD`，upssched 计时器不会启动
- `SHUTDOWNCMD` 指向 `/bin/true` → 即使走到关机分支也是空操作

**验证标准**：日志出现 `UPS c10ks@localhost on line power`。看到这一行，才证明账号、密码、`MONITOR` 行全部正确。

```bash
journalctl -u nut-monitor -n 30 --no-pager
```

确认后再逐项打开动作口（`SYSLOG+EXEC`、真实 `SHUTDOWNCMD`）。这样做的价值是**把"认证失败"和"动作逻辑错误"分开定位**——一次全开，出问题时两类故障混在一起，很难查。

> 这是分步调试 NUT 事件链最有效的方法，比一上来就测断电安全得多。

#### 启动日志怎么读（2026-12-08 实测）

`journalctl -u nut-monitor` 里有几行容易误判：

| 日志 | 含义 |
|---|---|
| `UPS: c10ks@localhost (primary) (power value 1)` | ✅ **认证成功的判据**——`MONITOR` 行生效、供电数正确 |
| `Sum of power values: 0` / `insufficient power configured` | ❌ `upsmon.conf` 没有 `MONITOR` 行，或供电数填 0，服务会反复重启 |
| `on line power` 没出现 | **不是故障**。upsmon 只在**状态变化**时打印该通知，启动时已是 OL 就不会重复打 |
| `No POWERDOWNFLAG value was configured` | 警告，不致命。不用 FSD、不靠 killpower 文件时可忽略；要消除就加 `POWERDOWNFLAG /etc/killpower` |
| `no custom notification command defined` | 没配 `NOTIFYCMD`。安全态下是故意的，最终配置里应指向 `upssched` |

**判据是 `power value 1` + `systemctl is-active` 返回 `active`**，不是 `on line power` 那行。

> 另一处时区坑：有些机器 `journalctl` 显示的是 **UTC**，与北京时间差 8 小时。
> 看日志时间前先 `date` 确认本机时区，否则会把「刚才的事」误读成昨天的旧日志。

#### `HOSTSYNC 60`

从机等待主机的最长时间。若只有一台机器，实际不起作用，但写上无害。

### 3.5 `upssched.conf` —— 定时器规则

```ini
CMDSCRIPT /usr/bin/upssched-cmd
PIPEFN /run/nut/upssched.pipe
LOCKFN /run/nut/upssched.lock
AT ONBATT  * START-TIMER  orchestrate 300
AT ONLINE  * CANCEL-TIMER orchestrate
AT LOWBATT * START-TIMER  emergency   30
AT ONLINE  * CANCEL-TIMER emergency
```

**这四行就是整套方案的"心脏"**。

| 行 | 含义 |
|---|---|
| `CMDSCRIPT` | 定时到点后执行的脚本（一个自己写的 shell 脚本） |
| `PIPEFN` | 内部通信管道文件，`upssched` 靠它接收事件 |
| `LOCKFN` | 锁文件，防止并发 |
| `AT ONBATT * START-TIMER orchestrate 300` | **断电时启动名为 `orchestrate` 的 300 秒计时器** |
| `AT ONLINE * CANCEL-TIMER orchestrate` | **来电时取消这个计时器** |

**关键理解：`upssched` 不认识"关机"，它只认"计时器名字"。**

真正决定做什么的，是 `CMDSCRIPT` 里按名字分支：

```bash
# upssched-cb.sh 的逻辑
case "$1" in
  orchestrate)  # 300 秒到点 → 有序关机
  emergency)    # 30 秒到点（低电量）→ 紧急关机
  *)            # 其他事件名 → 忽略
esac
```

> 💡 **这是最容易忽略的设计**：`upssched.conf` 只负责"何时叫"，`CMDSCRIPT` 负责"叫什么"。
> 想改等待时间，**只改 `upssched.conf` 里的 300**；想改具体做什么，**只改 `CMDSCRIPT`**。
> 两者解耦，互不影响。

### 3.6 四个文件的关系图

```
ups.conf        ──► 驱动怎么连 UPS（IP、community）
upsd.conf       ──► 数据服务监听在哪（端口）
upsd.users      ──► 谁能连、什么权限
upsmon.conf     ──► 监控谁、出事调谁
upssched.conf   ──► 等多久、到点执行谁
```

---

## 四、FSD：什么时候该用，什么时候不该用

FSD 是 NUT 里最容易用错的一个机制。**用对了很省事，用错了会毁数据。**

### FSD 是什么

**FSD = Forced Shutdown（强制关机）**。机制是：

```
某台机器判断「电池快没了」
      ↓
执行 upsmon -c fsd
      ↓
upsd 向所有连接着的 upsmon 广播 FSD
      ↓
所有机器同时执行 SHUTDOWNCMD
```

**特点：所有机器"同时"关机。** 注意这个"同时"——它既是优点，也是风险。

### 什么时候 FSD 是合适的

| 场景 | 是否适合 | 原因 |
|---|---|---|
| 几台**互不相关**的独立服务器（Web、文件、办公） | ✅ 适合 | 同时关没有相互依赖，谁先谁后无所谓 |
| 单机 + 一台存储，顺序靠**物理插座分组**就能表达 | ✅ 适合 | 负载分段本身就是顺序 |
| **分布式存储集群**（Ceph / GlusterFS） | ❌ **不适合** | 见下 |
| **数据库主从**（有序停机有事务影响） | ⚠️ 谨慎 | 副本无序掉线可能触发切换 |
| **虚拟化集群**（PVE / vSphere） | ❌ 不适合 | VM 必须先退场 |

**判断标准：** 机器之间**有没有"必须先关 A 才能关 B"的关系**。有，就不能用 FSD。

### 为什么对 Ceph 集群是灾难

以 Ceph 为例（其他分布式存储类似）：

| 问题 | 后果 |
|---|---|
| **多个 MON 无序掉线** | 集群同时关，MON 够不够维持 quorum 全看运气；剩 1 个时 quorum 丢失 |
| **VM 的 IO 会 hang** | 前端还在跑的 VM 写入时，后端 OSD 已经没了，IO 卡死 |
| **OSD 被标记 out** | 触发 PG 重映射和数据迁移，来电后恢复极慢，甚至需要人工介入 |

**一句话：Ceph 需要"有序撤退"，FSD 是"集体跳崖"。**

底层原因：Ceph 的关机顺序是**"客户端先退场，服务方才能收摊"**——
VM 是客户，OSD 是服务方。这个顺序**无法用物理插座分组表达**，
因为 6 台服务器的虚拟机分布是动态的。

### 不用 FSD 时怎么做

```
NUT 只负责「感知 + 通知」
        ↓
关机顺序完全由自己的脚本控制
        ↓
先停 VM → 验证集群健康 → 设维护标志 → 逐节点停机
```

**核心思路：把 NUT 的职责压到最小**——读状态、发通知。
**它不做任何"决定"，所有决策都在你的脚本里。**

这样做的代价是**要自己写脚本、自己保证顺序正确**；
换来的是**顺序完全可控、可以插入健康检查、可以记录每一步**。

> 📖 Ceph 场景的完整实现（含 6 个维护标志、`pause` 时序）见
> Proxmox 官方文档 `pveceph.adoc` 的「Shutdown PVE + Ceph HCI cluster」章节。

---

## 五、状态与变量：NUT 的"语言"

### 5.1 `ups.status` —— 最重要的一个变量

用空格分隔的**多个标志**，可能同时出现：

| 标志 | 含义 | 关注度 |
|---|---|---|
| `OL` | On Line，市电正常 | ★★★ |
| `OB` | On Battery，电池供电 | ★★★ **断电就是它** |
| `LB` | Low Battery，电量低 | ★★★ |
| `HB` | High Battery | 低 |
| `RB` | Replace Battery，需换电池 | ★★ |
| `CHRG` | 正在充电 | 低 |
| `DISCHRG` | 正在放电 | 低 |
| `BYPASS` | 旁路供电 | ★★ 异常信号 |
| `ALARM` | 有告警 | ★★ |
| `OFF` | 已关输出 | ★★ |
| `FSD` | 收到强制关机 | 视场景而定 |
| `CAL` | 校准/自检中 | 低 |

**实际值可能是 `OL CHRG`（市电正常且充电中）或 `OB DISCHRG`（放电中）**——**要用包含判断，不能等值比较**：

```bash
# ✗ 错误：值可能是 "OB DISCHRG"，等值比较会漏
if [ "$status" = "OB" ]; then ...

# ✓ 正确：用包含
case "$status" in *OB*) echo "断电了" ;; esac
```

**写脚本时所有状态判断都应该用 `*OB*` 这种模式**，就是这个原因。

### 5.2 常用变量速查

```bash
upsc c10ks@localhost
```

| 变量 | 示例 | 用途 |
|---|---|---|
| `ups.status` | `OL` | 总状态 |
| `battery.charge` | `100` | 电量百分比 |
| `battery.runtime` | `5220` | **剩余续航（秒）** |
| `battery.voltage` | `192.0` | 电池组电压 |
| `ups.load` | `21` | **负载百分比** |
| `input.voltage` | `210.0` | 输入电压 |
| `output.voltage` | `220.0` | 输出电压 |
| `ups.mfr` / `ups.model` | `SANTAK` / `C10KS` | 厂商型号 |
| `driver.version` | `2.8.x` | 驱动版本 |
| `ups.temperature` | `28.5` | 温度（部分机型有） |

> 💡 **`battery.runtime` 是这套系统里最该关注的值**。
> 它直接告诉你"还能撑多久"，比按容量估算准确得多。
> 建议部署后立即读一次做基准，之后每月电池测试后对比。

### 5.3 列出所有变量

```bash
upsc c10ks@localhost -l        # 简要
upsc c10ks@localhost 2>/dev/null | sort   # 全部（按字母序）
```

**不同机型提供的变量数量差别很大**——有的 30 个，有的 100+。
山特这类走 RFC1628 的，会有标准集；私有 OID 可能多出一些。

---

## 六、通知机制：从事件到脚本

### 6.1 upsmon 的六种通知

`upsmon` 在状态变化时，会通知以下事件（**注意这是"事件名"，不是"状态"**）：

| 事件 | 触发时机 |
|---|---|
| `ONLINE` | 从其他状态回到 OL |
| `ONBATT` | 从 OL 变为 OB |
| `LOWBATT` | 出现 LB 标志 |
| `FSD` | 收到 FSD 广播 |
| `COMMOK` / `COMMBAD` | 与 upsd 的通信恢复/中断 |
| `REPLBATT` | 出现 RB 标志 |
| `SHUTDOWN` | 正在执行 SHUTDOWNCMD |

### 6.2 事件的传递链

```
upsmon 检测到状态变化
    ↓
执行 NOTIFYCMD，把事件名作为第一个参数传过去
    ↓
/usr/sbin/upssched 收到（"ONBATT"）
    ↓
查 upssched.conf：ONBATT 该干什么？→ 启动 orchestrate 计时器
    ↓
（300 秒后）
    ↓
执行 CMDSCRIPT，把计时器名传过去
    ↓
upssched-cb.sh 收到（"orchestrate"）→ 调用编排脚本
```

**理解这条链，排错时就知道查哪一环**（详细排查步骤见 [第 8.2 节](#82-断电不触发的专项排查)）：

| 现象 | 可能断在哪 |
|---|---|
| 断电 5 分钟了脚本没跑 | `upssched.conf` 的 AT 规则？301 秒才到？ |
| 脚本跑了但没关机 | `upssched-cb.sh` 的分支写错？ |
| 完全没通知 | `upsmon.conf` 的 NOTIFYFLAG 漏了 ONBATT？ |

### 6.3 手动测试通知链

不用真断电，可以手工模拟。

**注意**：`upssched` **没有 `-c` 这种指定事件的选项**。它靠**环境变量 `UPSNAME` 和 `NOTIFYTYPE`** 判断发生了什么——这两个变量平时由 upsmon 传进来，手动测试时要自己设：

```bash
# 模拟 ONBATT 事件
sudo env UPSNAME=c10ks NOTIFYTYPE=ONBATT /usr/sbin/upssched

# 也可以直接测 CMDSCRIPT（跳过计时）
sudo UPS_DRYRUN=1 /usr/bin/upssched-cmd orchestrate
```

> ⚠️ **`upssched -l`（列出当前计时器）在 NUT 2.8.4 及更早版本不存在**，会报
> `invalid option -- 'l'`。该选项是 2026 年才加入开发主干的功能，官网在线手册
> 对应新版，照抄会踩坑。2.8.x 下请改用「看 CMDSCRIPT 是否被触发」的端到端验证
> （见 8.3 节），比列计时器更可靠。

> ⚠️ **最后一条会真的触发关机脚本**。必须配合 `UPS_DRYRUN=1` 使用。

---

## 七、常用命令

### 7.1 读状态

```bash
upsc c10ks@localhost              # 全部变量
upsc c10ks@localhost ups.status   # 只读一个
upsc c10ks@localhost ups.status ups.load battery.charge   # 读多个
upsc -l                           # 列出所有 UPS
```

### 7.2 控制

```bash
# 列出支持的命令
upscmd -l c10ks@localhost

# 常用即时命令（需要 admin 权限的账号）
upscmd -u admin -p <密码> c10ks@localhost test.battery.start.quick
upscmd -u admin -p <密码> c10ks@localhost test.battery.stop
upscmd -u admin -p <密码> c10ks@localhost beeper.disable

# 改变量（如低电量阈值）
upsrw -s battery.charge.low=30 -u admin -p <密码> c10ks@localhost
upsrw c10ks@localhost              # 列出可写变量
```

> ⚠️ **`upscmd` 的可用命令取决于驱动**。`snmp-ups` 支持的命令比 `usbhid-ups` 少，
> 部分功能要在 NMC 的 Web 界面上做。

### 7.3 服务管理

```bash
systemctl status nut-server nut-monitor          # 看状态
systemctl restart nut-driver@c10ks                # 重启单个驱动
systemctl list-units 'nut-*'                      # 列出所有 NUT 单元

# 排查驱动问题（最有用）
sudo upsdrvctl -D start c10ks                     # 调试模式启动，看详细日志
```

## 八、排错（故障现象 → 定位 → 解决）

> 这张表覆盖绝大多数会遇到的问题。**先按"现象"找到行，再照"先查这个"往下走。**

| 现象 | 先查这个 | 最可能的原因 |
|---|---|---|
| `upsc` 报 **Data stale** | `systemctl status nut-driver@c10ks` | 驱动挂了，或与 NMC 的连接断了 |
| `upsc` 报 **Connection refused** | `systemctl status nut-server` | `upsd` 没起，或 `LISTEN` 地址不对 |
| `upsc` 报 **Access denied** | `cat /etc/nut/upsd.users` | 账号密码不匹配，或权限不足 |
| `upsc` 报 **Driver not connected** | `upsdrvctl -D start c10ks` | 驱动启动失败，看详细报错 |
| `upsdrvctl` 报 **Can't start .../snmp-ups: No such file or directory** | `dpkg -L nut-snmp` | Debian/Ubuntu 把 `snmp-ups` 驱动**单独打包为 `nut-snmp`**，不在 `nut-server` 里；`apt install nut-snmp` 即可。不同版本驱动路径不同（`/usr/libexec/nut/`、`/usr/lib/nut/` 或 `/lib/nut/`），报错路径只是线索，根因是包没装 |
| `upsc` 什么都读不到但没报错 | `upsc -l` | UPS 名称写错了 |
| **驱动在跑但变量为空** | `ups.conf` 的 port / community | 连不上 NMC，见下节 |
| `snmpget` 用某 community 报 **Timeout**，换另一个却通 | 换已知可用的 community 交叉验证 | 该 community 不被 NMC 接受。SNMP agent 对未知 community 是**静默丢弃**（不返回错误），所以表现是 Timeout 而非 `read-only`/`auth` 错误。能读不代表能写：RO 通、RW 超时说明 RW community 没配或不对，须单独用 `snmpset` 验证 |
| `snmpset` 报 **(genError) A general failure occured** | 先确认 community 能读、OID 能读、值合法、账户有写权限 | `genError`（error 5）是 **agent 内部执行失败**，不是权限拒绝（`read-only`/`noAccess`=6）、不是值非法（`wrongValue`=10）、不是对象不存在（`noSuchObject`）。四项都满足仍 genError，说明**该 agent 的 SNMP 层是只读的**——只实现状态读取与 Trap，不实现 SET。常见于山特 NMC 系列：状态走 RFC1628、Trap 走 EPPC-MIB，但**控制对象两组都没有**（实测 EPPC 控制组 `1.3.6.1.4.1.935.10.1.1.8` 返回 `No Such Object`）。这类卡的控制要走 **Modbus TCP**（Web→设置→工业协议→启用，并下载「支持的映射表」查可写寄存器）。排查结论：**先读一次私有 MIB 验证是否存在**，不存在就别再试 SNMP SET |
| `snmpget` 某 OID 报 **No Such Object**，但 MIB 里明明有这个对象 | grep MIB 文件里该对象有没有 `INDEX` / `SEQUENCE` / `xxxEntry` | **实例号写错了**。SNMP 对象分两类：**标量（scalar）** 访问用 `OID.0`；**表列（columnar）** 用 `OID.<行索引>`。厂商私有 MIB 里的控制对象绝大多数是标量，习惯性写 `.1` 就会得到 `No Such Object`，极易误判成"设备不支持"。例：`upsEControlOutputOnOffControl` = `1.3.6.1.4.1.935.10.1.1.8.3.0`（标量），写成 `.8.3.1` 即报 No Such Object |
| `snmpset` 报 **notWritable** 且 `snmpget` 同一 OID 报 `No Such Object` | `snmpget` 把实例号改成 `.0` 重试 | 先确认是不是实例号问题（见上条）。若 `.0` 能读到、写入仍报 `notWritable`，才是真的只读对象。**不要仅凭一次 No Such Object 就断定设备不支持该功能** |
| `snmpset` 回显成功，但 `snmpget` 读回的不是写入值 | 看对象 DESCRIPTION 是否描述为"触发某序列" | 这是**动作触发器**（如山特 `upsEControlOutputOnOffControl`：1=关输出 2=取消 3=Sleep），执行后自动复位为 `none(4)`。**成功判据是 `snmpset` 的回显值**，不是回读值。持久配置项（如 `upsShutdownType`）才会保持写入值 |
| 标准 UPS-MIB 的 `upsShutdownType`(8.1.0) 写入报 `genError` | 查厂商是否另有私有 MIB 承载控制 | 部分厂商（如山特 NMC）标准 MIB **只实现状态读取**，控制放在私有 MIB。可从 Web「支持的 MIB」页下载厂商 MIB 文件核对。山特控制组 `1.3.6.1.4.1.935.10.1.1.8`（全部标量）：`.1` 关输出延迟、`.2` 开机延迟、`.3` 开关控制(1/2/3/4)、`.7` 剩余秒数 |
| **断电了但没触发任何动作** | `upssched.conf` 的 AT 规则 | 规则没写对，或计时器没启动 |
| **300 秒到了但脚本没跑** | `upssched-cmd` 的 case 分支 | 计时器名字对不上 |
| **脚本跑了但没关机** | 脚本自己的日志文件 | SSH 连不上，或节点清单为空 |
| **告警一条都没收到** | `/var/lib/ups-notify/notify.log` | 通道没启用，或 Webhook 错 |
| **来电后设备没自启** | BIOS 的 AC Recovery 设置 | AC Recovery 未设，或 UPS 输出没真断过 |

---

### 8.1 分层排查：NUT 的四段，逐段确认

**排错的核心是"定位断在哪一段"**，而不是到处乱试。按数据流顺序往下走：

```
① 驱动 ←→ NMC      ② 驱动 ←→ upsd      ③ upsd ←→ upsmon      ④ upsmon → 脚本
```

**第 ① 段：驱动能否连上 NMC**

```bash
# 1) 先确认网络
ping -c 2 192.168.1.240              # 若不通，见下面"ICMP 不通"说明

# 2) 再确认 SNMP 能读（绕过 NUT，直接测）
snmpget -v2c -c <community> 192.168.1.240 1.3.6.1.2.1.33.1.4.1.0
#    期望：INTEGER: 3   （3 = 市电正常）

# 3) 最后看驱动
sudo upsdrvctl -D start c10ks        # -D 是调试模式，会打印每次通信
```

> 💡 **`ping` 不通不代表设备挂了**。很多 NMC 默认禁 ICMP，
> 用 `snmpget` 或 `curl -k https://192.168.1.240` 交叉验证。

**第 ② 段：驱动能否供数给 upsd**

```bash
systemctl status nut-driver@c10ks
journalctl -u nut-driver@c10ks -n 50 --no-pager
# 正常应有 "Startup successful" 和周期性 "UPS ... : OL"
```

**第 ③ 段：upsd 能否对外供数**

```bash
systemctl status nut-server
ss -lntp | grep 3493                 # 确认端口在监听
upsc c10ks@localhost                 # 能读出来说明这段通了
```

**第 ④ 段：upsmon 是否在监控**

```bash
systemctl status nut-monitor
journalctl -u nut-monitor -n 50 --no-pager
# 正常应有 "UPS c10ks@localhost on line power"
# 断线会看到 "Communications with UPS lost"
```

**用 `upsc -l` 和 `upsc -c` 交叉验证**：

```bash
upsc -l                       # 列出本机 upsd 知道的 UPS
upsc -c c10ks@localhost       # 列出客户端（应该看到 upsmon 连着的记录）
```

**若 `upsc -c` 里没有 `upsmon`，说明 upsmon 根本没连上**——问题在 `upsmon.conf` 的 `MONITOR` 行或 `upsd.users` 的账号。

---

### 8.2 断电不触发的专项排查

这是最要紧的场景，**必须单独排查，不能等真断电才发现**。

**第一步：确认状态确实变了**

```bash
# 拔市电后立刻观察，应该从 OL 变 OB
watch -n1 'upsc c10ks@localhost ups.status'
```

若状态不变 → 问题在第 ① 段（SNMP 没读到），不是 NUT 的错。

**第二步：确认 upsmon 收到了事件**

```bash
journalctl -u nut-monitor -f
# 断电瞬间应出现：
#   "UPS c10ks@localhost on battery"
#   "Executing automatic power-fail shutdown" ← 若是 LOWBATT
```

若日志里**没有 on battery**，说明 `upsmon.conf` 的 `NOTIFYFLAG ONBATT` 漏了：

```ini
NOTIFYFLAG ONBATT SYSLOG+EXEC      # 必须有 EXEC，否则只记日志不触发
```

**第三步：确认 upssched 启动了计时器**

```bash
journalctl -f | grep -i upssched
# 应看到类似 "Starting timer orchestrate"
# 也可以直接看管道文件是否存在
ls -l /run/nut/upssched.pipe
```

若没启动 → 检查 `upssched.conf` 的 `AT ONBATT * START-TIMER ...` 那行，**注意 `AT` 后面的事件名必须和 upsmon 发的一致**。

**第四步：确认 CMDSCRIPT 被调用**

```bash
# 在 upssched-cb.sh 开头加一行调试（临时）
echo "$(date '+%F %T') got: $*" >> /tmp/upssched-debug.log
```

若 `got: orchestrate` 出现了但没关机 → 问题在编排脚本本身。

**第五步：确认编排脚本能跑**

```bash
# 直接用演练模式跑一遍，绕开 NUT
sudo /usr/local/bin/<你的编排脚本>   # 若有演练模式则加对应开关
```

**这五步走完，一定能在某一环找到断点。** 不要跳过任何一步。

---

### 8.3 手动模拟事件（不用真断电）

**最实用的排错手段**：不用拔电，直接构造事件。

```bash
# 模拟 ONBATT，触发计时器
# 注意：upssched 没有 -c 选项，它读环境变量 UPSNAME 和 NOTIFYTYPE
sudo env UPSNAME=c10ks NOTIFYTYPE=ONBATT /usr/sbin/upssched
journalctl -f | grep upssched        # 观察是否启动计时器

# —— 端到端验证（把 upssched.conf 计时临时改短，如 10 秒）——
sudo rm -f /tmp/upssched-mock.log                              # 清日志，避免旧记录干扰
sudo env UPSNAME=c10ks NOTIFYTYPE=ONBATT /usr/sbin/upssched    # 模拟断电，启动计时器
sleep 12                                                       # 计时 10 秒 + 2 秒余量
cat /tmp/upssched-mock.log                                     # 出现计时器名 = CMDSCRIPT 被真的调用

# 模拟来电，取消计时（需赶在计时器到点前执行）
sudo env UPSNAME=c10ks NOTIFYTYPE=ONLINE /usr/sbin/upssched
sleep 12
cat /tmp/upssched-mock.log                                     # 空/文件不存在 = 取消生效

# 跳过计时器，直接测 CMDSCRIPT（⚠️ 会真的触发编排）
sudo UPS_DRYRUN=1 /usr/bin/upssched-cmd orchestrate
```

> 💡 **验证计时器是否启动，用「端到端」而非「列计时器」**：
> 把 `upssched.conf` 的计时临时改短（如 10 秒），模拟 `ONBATT` 后等 12 秒，
> 看 `CMDSCRIPT` 有没有被调用（写日志 / `logger`）。
>
> **`upssched -l` 在 NUT 2.8.4 上不存在**（报 `invalid option -- 'l'`）——
> 这是 2026 年才加入开发主干的选项，官网手册是新版文档。老版本请用上面的端到端法。
> 真要用 `-l`（2.8.5+ 或开发版），输出字段为 TAB 分隔：
> `NAME` / `TIMEOUT_ABS` / `TIMEOUT_REL` / `NOTIFYTYPE` / `UPSNAME` / `NOTIFYMSG`。

> ⚠️ **最后一条 `upssched-cmd orchestrate` 会真的调用编排脚本**。
> 必须加 `UPS_DRYRUN=1`，否则可能真的开始关机器。

**推荐做法**：把 `upssched.conf` 的 `300` 临时改成 `10`，拔电测试 10 秒后就触发，测完改回来。
**改之前先在文件里加一行注释提醒自己**，否则很容易忘了改回去。

---

### 8.4 日志在哪看

| 日志 | 命令 | 看什么 |
|---|---|---|
| 驱动 | `journalctl -u nut-driver@c10ks -f` | 与 NMC 的通信 |
| upsd | `journalctl -u nut-server -f` | 客户端连接、认证失败 |
| upsmon | `journalctl -u nut-monitor -f` | **状态变化事件** |
| upssched | `journalctl \| grep upssched` | 计时器启动/取消 |
| 自定义脚本 | `tail -f <你的脚本日志>` | 每一步执行情况 |
| 告警 | `tail -f /var/lib/ups-notify/notify.log` | 发送成功/失败/落盘 |
| 状态文件 | `cat <你的状态文件>` | 执行到哪一步（若自己做了状态记录） |

**统一看全部**：

```bash
journalctl -u 'nut-*' -f --no-pager
```

---

### 8.5 常见坑（踩过才知道的）

**① `ups.status` 是多标志，不能用等值比较**

```bash
# ✗ 会漏：实际值可能是 "OB DISCHRG"，也可能只有 "OB"
[ "$status" = "OB" ]
[ "$status" = "OB DISCHRG" ] && ...      # 同样会漏

# ✓ 正确
case "$status" in *OB*) ... ;; esac
```

> 实测补充（2026-12-08，山特 C10KS + NMC-G2，ietf MIB 1.55）：
> 断电时 `upsc` 报的 **`ups.status` 只有 `OB`，没有 `DISCHRG`**。
> 所以"等值比较 `OB DISCHRG`"和"等值比较 `OB`"两种写法**都会漏判**。
> 唯一可靠的是包含判断。

**② `MONITOR` 行最后的数字不是 UPS 型号**

```
MONITOR c10ks@localhost 1 upsmon <密码> primary
                       ↑
              这台机器有几路电源接在这台 UPS 上
```

设成 `2` 但实际只接了 1 路 → **NUT 认为还有一路没断，迟迟不触发关机**。

**③ 改了 `upsd.users` 必须重启 upsd**

```bash
sudo systemctl restart nut-server
```

**NUT 不会热加载这个文件**。改了不重启，等于没改。

**④ 密码含特殊字符要加引号**

```ini
[upsmon]
    password = "p@ss#word!$"     # 有 $ # 空格等，必须引号
```

**⑤ `nut-driver` 是按 UPS 名实例化的**

```bash
systemctl restart nut-driver@c10ks    # 对
systemctl restart nut-driver          # 错，没有这个单元
```

**改 `ups.conf` 里的 UPS 名称后，服务名也要跟着改。**

**⑥ 演练和真实运行的日志会长在一起**

编排日志同一份，靠每行的时间戳区分。**演练前先记下当前时间**，方便事后定位。

**⑦ 快速试运行，别等 300 秒**

调试期间把 `upssched.conf` 改成：

```ini
AT ONBATT * START-TIMER orchestrate 10     # 10 秒就触发
```

**调完记得改回 300。** 建议在文件里加注释提醒自己。

**⑧ Debian/Ubuntu 上 SNMP 驱动是独立包**

```bash
sudo apt install -y nut-client nut-server nut-snmp snmp
dpkg -L nut-snmp | grep snmp-ups     # 确认驱动文件存在
```

漏装 `nut-snmp` 时 `upsdrvctl` 报 `Can't start .../snmp-ups: No such file or directory`。
**报错里的路径只是线索**，不同版本路径不同，不要照着建符号链接——装包即可。详见附录 A。

**⑨ `upsc` 输出里两个容易误读的值**

- `battery.runtime.low: 0` —— 低电量阈值未设。不用 FSD、靠定时器触发时无碍，要用 FSD 就必须设。
- `output.realpower.nominal` —— 有些 NMC 把 kVA 填进 W 字段（如 10000），**不能拿它算容量占比**。

---

### 8.6 一段自检脚本

把下面这段存成 `nut-check.sh`，一跑就能看出问题在哪一段：

```bash
#!/bin/bash
IP="${1:-192.168.1.240}"
COMM="${2:-public}"
UPS="${3:-ups1}"

echo "=== 1. 网络 ==="
ping -c2 -W2 "$IP" >/dev/null 2>&1 && echo "  ICMP 通" \
  || echo "  ICMP 不通（NMC 常禁 ping，不代表故障）"
code=$(curl -k -s -o /dev/null -m5 -w "%{http_code}" "https://$IP/" 2>/dev/null)
echo "  HTTPS: ${code:-无响应}"

echo "=== 2. SNMP（绕过 NUT 直测）==="
snmpget -v2c -c "$COMM" -t3 -r1 -Oqv "$IP" 1.3.6.1.2.1.33.1.4.1.0 2>&1 \
  | sed 's/^/  upsOutputSource: /'

echo "=== 3. NUT 驱动 ==="
systemctl is-active "nut-driver@${UPS%@*}" 2>/dev/null | sed 's/^/  nut-driver: /'

echo "=== 4. NUT 数据服务 ==="
systemctl is-active nut-server | sed 's/^/  nut-server: /'
upsc "$UPS" ups.status 2>&1 | sed 's/^/  status: /'

echo "=== 5. NUT 监控 ==="
systemctl is-active nut-monitor | sed 's/^/  nut-monitor: /'

echo "=== 6. 关键变量 ==="
upsc "$UPS" 2>/dev/null | grep -E "^(battery\.charge|battery\.runtime|ups\.load|input\.voltage):" \
  | sed 's/^/  /'
```

用法：

```bash
chmod +x nut-check.sh
./nut-check.sh 192.168.1.240 <community> c10ks
```

**哪一段先出问题，就是哪一段的故障。**
这也是 8.1 分层排查的自动化版本——出问题时先跑它，比逐条敲命令快。

---

## 九、NUT 不管的事（需要自己做的）

理解了 NUT 的能力边界，就知道哪些必须自己写：

| 事情 | NUT 能做吗 | 常见做法 |
|---|---|---|
| 读 UPS 状态 | ✅ | 用 `upsc` |
| 状态变化时通知 | ✅ | `upsmon` + `NOTIFYCMD` |
| 延迟 N 秒再动作 | ✅ | `upssched` |
| 电池耗尽时关本机 | ✅ | `SHUTDOWNCMD` |
| **有序关闭多台远程服务器** | ❌ | 自己的编排脚本 |
| **感知 Ceph 集群健康** | ❌ | 脚本里 `ceph -s` |
| **设置 Ceph 维护标志** | ❌ | 脚本里 `ceph osd set` |
| **关 UPS 总输出** | 部分 | 用 `snmpset` 直连 NMC 管理卡 |
| **推送微信/钉钉告警** | ❌ | 自己调 Webhook |
| **记录每步耗时** | ❌ | 自己的状态文件 |

**一句话：NUT 负责"感知 + 定时 + 关自己"，剩下的都要自己写。**

这也解释了为什么复杂场景的编排脚本动辄上千行——**NUT 只提供了 20%，剩下 80% 是特定业务（集群、数据库、存储）的关机逻辑**。

---

## 十、学习路径建议

按这个顺序看，每一步都动手验证一次：

| 顺序 | 做什么 | 验证方法 |
|---|---|---|
| 1 | 装 NUT，配 `ups.conf` | `upsc <UPS名> ups.status` 能读出 OL |
| 2 | 读一遍 `upsc` 的全部输出 | 认清每个变量的含义 |
| 3 | 看 `upsd.users` 与 `MONITOR` 行 | 手动 `upsc` 换账号测试权限 |
| 4 | 理解 `NOTIFYCMD` vs `SHUTDOWNCMD` | 用 `echo` 替换 NOTIFYCMD 观察触发时机 |
| 5 | 单独测 `upssched` | 手动构造 ONBATT，看计时器 |
| 6 | 测 `CMDSCRIPT` | 先用 `echo` 打印参数，确认无误再放开 |
| 7 | 整套演练 | 拔市电（或断 UPS 输入），观察全过程 |

**不建议一上来就啃官方手册**——先按上面 7 步跑通，遇到具体问题时再查手册，效率高得多。

---

## 十一、参考资料

| 内容 | 地址 |
|---|---|
| 官网 | <https://networkupstools.org> |
| 用户手册（查配置语法） | <https://networkupstools.org/docs/user-manual.chunked> |
| 支持设备库（查你的 UPS 用哪个驱动） | <https://networkupstools.org/ddl/> |
| 源码 | <https://github.com/networkupstools/nut> |
| RFC1628（UPS MIB 标准） | <https://www.rfc-editor.org/rfc/rfc1628> |
| 设备手册 | 各厂商官网（如本文示例的山特 NMC-G2、C10KS 手册） |

> **版本说明**：NUT 最新为 v2.8.5（2026-04）。
> 但 **`apt install` 装的是发行版打包版，通常落后几个小版本**。
> 查配置语法两者基本一致；看到某个新特性时，先用 `upsc` 或 `nut-scanner -v` 确认本机版本。

---

## 附录 A：Debian/Ubuntu 的安装与包拆分

NUT 上游只提供源码，**装什么、装到哪里由发行版决定**。Debian/Ubuntu 把驱动按类型拆成多个包，
这是最常见的坑：装了 `nut-server` 却起不来 SNMP 驱动。

| 包 | 提供什么 | 什么时候需要 |
|---|---|---|
| `nut-client` | `upsmon`、`upssched` | 总要 |
| `nut-server` | `upsd`、`upsdrvctl` | 总要 |
| `nut-snmp` | `snmp-ups` 驱动 | **UPS 走 SNMP / NMC 时必需** |
| `nut-driver` | USB、串口等基础驱动 | USB 直连 UPS 时 |
| `snmp` | `snmpget` / `snmpset` 命令行客户端 | 调试 SNMP、关 UPS 输出 |
| `snmpd` | SNMP **服务端**守护进程 | **不需要**（只读轮询不跑服务端） |

```bash
sudo apt install -y nut-client nut-server nut-snmp snmp
dpkg -L nut-snmp | grep snmp-ups
# 典型输出 /usr/libexec/nut/snmp-ups
# 旧版本可能位于 /usr/lib/nut/ 或 /lib/nut/
```

**四段启动顺序，缺一不可**：

```bash
sudo systemctl enable --now nut-driver@c10ks   # ① 驱动，按 UPS 名实例化
sudo systemctl restart nut-server              # ② upsd
sudo systemctl restart nut-monitor             # ③ upsmon
upsc c10ks                                     # ④ 验证
```

> ⚠️ **`restart nut-server` 不会自动拉起 `nut-driver@c10ks`**。
> 只起 upsd 就 `upsc`，会报 `Error: Driver not connected`。
> 驱动必须显式 `enable --now`，这也是 systemd 开机自启的前提。
