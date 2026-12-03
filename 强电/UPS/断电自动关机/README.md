# UPS 断电有序关机方案（山特 C10KS + NMC-G2，Ceph 友好版）

一拖多：一台**非 Ceph 成员的独立 Linux 物理机**作 NUT 主机，通过 SNMP 读 UPS 的 NMC-G2 状态；断电后启动计时器，倒计时内来电则取消，到点仍未来电则由主机通过 SSH 编排所有节点有序关机。

> **维护约定（2026-12-03）**：本文档的**设备清单、编排步骤、开关机顺序、提交点位置、并行分组、异常分支**——任何变动，都**必须同步更新「流程图一（关机）」与「流程图二（开机）」两张 Mermaid 图**，并用 `mermaid.parse`（mermaid@11 + jsdom）校验语法。联动项还包括：待确认设备清单、关键参数表、验证清单，以及对话内的 SVG 可视化流程图。改完按项目约定 commit + push。

## 核心设计：为什么不用 FSD

FSD（Forced Shutdown）是 NUT 的广播式强制关机：主机 `upsmon -c fsd` 后所有从机同时收到信号各自关机。对 Ceph 集群有两个硬伤：

1. 多个 mon 无序掉线，3 节点剩 1 个时 quorum 丢失，仍在运行的 VM 的 IO 会 hang；
2. OSD 掉线被标记 out，触发 PG 重映射和数据迁移，来电后恢复慢甚至需人工介入。

本方案让 NUT **只负责感知和通知**，关机顺序由编排脚本控制：**先停所有 Ceph 客户端（VM/CT），验证集群健康，再设维护标志，最后逐节点停机**。依据 Proxmox 官方文档 `pveceph.adoc`「Shutdown PVE + Ceph HCI cluster」及 Red Hat Ceph Storage 管理指南。注意标志里包含 `pause`（冻结客户端 IO），必须在 VM 全部停止后才能设，否则 VM 会卡死。

## 拓扑与角色

```
市电 → 山特 C10KS（内置 NMC-G2，SNMP v2c / RFC1628 MIB）
              │ SNMP/UDP 161
        NUT 主机（独立 Linux 物理机，非 Ceph 成员，netserver）
              │ SSH 免密，按序调用
    ┌─────────┼──────────────┬─────────┐
    v         v              v         v
GPU 服务器×3  普通 Linux 节点  PVE 节点 1~7   NVR
(RTX3060台机+T140)  (srv1, srv2)   (7 台单集群/5 MON)  (本地录像盘，须优雅关机)
```

> **PVE 集群规模（2026-12-03 确认）**：**7 节点单集群，全部部署 Ceph（其中 5 个 MON）**——H3C R4900 G3 ×2 + Dell PowerEdge R740（750W）×4 + Lenovo ThinkSystem SR650 ×1。这一点修正了早期"3 节点"的假设，直接影响关机耗时与策略（见「并行化」与「电池续航预算」）。

- **主机必须是非 Ceph 成员**：否则设完标志它自己先失去 quorum，编排跑不完。
- **网关、交换机等网络设备也须接 UPS**，否则 SSH 编排链路会断。
- NMC-G2 支持 SNMP v1/v2c/v3、RFC1628 标准 MIB 与 EPPC MIB。

## 断电终态与电池保护

关机流程跑完后，理想终态是**所有服务器已安全关机，随即由编排主动关闭 UPS 总输出**——网络设备、树莓派、服务器同时断电，电池立即停止放电。来电后 NMC 自动恢复输出，所有设备一起上电；VM 按各自配置分三条路径启动（HA 拉起 / `pve-guests` 拉起 / 保持停机），两条自动路径都先等 Ceph 就绪、标志清除。

服务器硬件的上电有个**必须澄清的前提**：BIOS 的 AC Recovery 只在服务器 AC 输入真的经历"有电→断电→有电"的物理跳变时才触发。若 UPS 输出从未断过（市电闪断、关输出失败、提交点前中止），服务器的 AC 输入一直由电池顶着，没有跳变，AC Recovery **不会**触发——此时必须靠带外管理（iDRAC/IPMI）主动开机。详见「自启双保险」一节。

为什么不逐个关网络设备：绝大多数交换机没有关机命令（华为等厂商明确答复 CLI 只能 `reboot`），“关网络设备”实际就是切电源；而一旦切断交换机，树莓派就失去通往 NMC 的网络路径，既读不到 UPS 状态，也发不出来电后的恢复指令。所以让 UPS 关总输出是最干净的做法——**所有设备同进同退，没有控制回路的死结**。

放电分三阶段：

| 阶段 | 负载 | 电量 | 保护机制 |
|---|---|---|---|
| ① 满载放电 | 全部节点在线 | 100% → 约 90% | NUT 计时 300 秒后启动关机 |
| ② 短暂轻载 | 节点已关，等待关输出 | 剩余 60%～90% | 编排末尾按延时关输出（10 / 180 秒） |
| ③ 停止放电 | UPS 输出关闭 | 保持当前电量 | 电池停止放电；30% 阈值退化为兜底 |

**三层保护，互不冲突**：

| 层次 | 机制 | 触发点 | 作用 |
|---|---|---|---|
| 第一层 | NUT upssched + RFC1628 关输出 | 断电 300 秒 | 关服务器，随后主动关 UPS 输出，保数据并保电池 |
| 第二层 | NMC 低电量关输出 | 电池 30% | 编排失败时的兜底，避免深度放电 |
| 最后防线 | UPS 硬电压保护 | 单节 10.5V | 防止过放到底（此时已伤电池） |

### NMC-G2 低电量关输出设置（Web 界面）

NMC-G2 手册 2.5.3「停电关机」、2.4.3「关机排程」提供此功能：

1. 进入 **保护 → 停电关机**（或"管理 → UPS 关机"，不同固件版本菜单名略有差异）。
2. 触发条件选 **「低于电池容量设定值」**，阈值设 **30%**（想更保守可设 40%）。手册默认值为 30%。
3. 动作类型选 **「UPS 关闭」**；从触发到关输出的延迟默认 120 秒，按需要调整。
4. 确认 **「电池恢复后自动开机输出」**（手册称 UPS Restart threshold）已开启——UPS 关输出后来电必须自动恢复，否则树莓派和网络设备也要人工开机，整套自动化断掉。

> 也可按"剩余放电时间"或"放电时长"设条件（如后备 10 小时、放到 9 小时关输出），原理相同：提前切断负载，让电池保留适当电量，不让电压降到 10.8V 以下。

> 注意：NMC-G2 自带 CR1220 纽扣电池保存时间，掉电后时钟不丢；这比树莓派的情况好——树莓派无板载 RTC，长时间断电后来电时间会短暂不准，依赖 NTP 校正（见主机选型一节）。

### 电池续航预算（部署前必须核算）

**这是整套方案的物理前提，软件救不了电池不够。** 电池必须同时覆盖三段时间：

```
可用续航 T_battery  ≥  T_等待(300s)  +  T_关机流程  +  T_安全余量(≥2 分钟)
```

`T_关机流程` 按实测或估算逐项相加：

| 阶段 | 典型耗时 | 说明 |
|---|---|---|
| 关 GPU / 普通节点 | 30～90 秒 | 并发，取最慢一台 |
| 停 VM/CT（含 ACPI 优雅关机） | **60～180 秒** | 数据库 VM 的 `shutdown` 可能接近超时上限，取实测最慢值 |
| 验证 ceph -s + 设 6 标志 | 10～30 秒 | |
| 关 PVE（分批并发，每批 3 台） | 7 节点约 **240～420 秒** | 先关非 MON、MON 留最后一批；批间等 20 秒 |
| NVR 优雅关机 | 10～60 秒 | |
| 合计 `T_关机流程` | **约 5～12 分钟** | |

**核算示例**（7 台 PVE + 3 台 GPU + 2 台普通机 + NVR）：
`T_battery ≥ 5 分钟（等待）+ 6 分钟（关机）+ 2 分钟（余量）= 13 分钟`。

> ⚠️ **6 节点带来的续航压力（必须正视）**：若关 PVE 仍按串行（3 节点时代的做法），6 台需 **6～12 分钟**，整条流程变成 **8～18 分钟**，加 300 秒等待合计 **13～23 分钟**——远超 C10KS 在 6.4kW 负载下的能力，**必然在关机中途电池见底**。改 `BATCH_SIZE=3` 分批并发后，关 PVE 压到 2～4 分钟，总流程回到 **4～10 分钟**，加上等待约 **9～15 分钟**，才勉强落在可能范围内。**这是从 3 节点改 6 节点后最关键的一处调整。**

#### 负载数据现状：仅有量级参考，未经实测

机房负载以 `D:/Git/Work/OPS/机房/设备功率清单.xlsx` 为准（不在本仓库，仅作参考）：

| 指标 | 数值 | 说明 |
|---|---|---|
| 在册设备 | 29 台，最大功耗合计 **5324 W** | 含现有 2 台 GPU 机；**第 3 台 GPU 服务器在采购中，尚未计入** |
| 含 1.2 倍余量 | 6.39 kW（7.10 kVA @PF0.9） | 表内据此推荐 9.23 kVA，与 C10KS 的 10 kVA 卡在边缘 |
| 关机后残留负载 | 约 **673 W**（18 台：网络/安全/存储/光猫） | 仅为满载 5324W 的 **12.6%** |
| **加第 3 台 GPU 后（预估）** | **约 6.3～6.5 kW（8.4～8.7 kVA）** | 第 3 台为 **2×RTX 3060 + 1×RTX 4090**；按整机 1000～1200W 估 |

**服务器归属已全部厘清（11 台）**：

| 类别 | 台数 | 设备 | 功耗 |
|---|---|---|---|
| PVE 主集群 | 7 | R4900 G3 ×2（681W）、R740-750W ×4（400W）、SR650 ×1（500W） | 3462 W |
| 隔离内网 PVE | 1 | **Dell R740（1400W 机型）** | 193 W |
| GPU 服务器 | 2（+1 采购中） | 台式机 RTX3060（400W）、Dell T140 RTX3060（350W） | 750 W |
| 普通服务器 | 1 | 华为 TaiShan 2280 | 246 W |

> ⚠️ **这些数字不可作为决策依据**。用户明确说明**设备功率数据可能不准确**：清单中约 63% 的单台功耗为"估算"值，第 3 台 GPU 尚未计入。
>
> **第 3 台 GPU 的配置（2×RTX3060 + 1×RTX4090）需要特别注意**：GPU 芯片 TDP 合计约 790 W（3060 170W×2 + 4090 450W），加平台约 250～400 W，**整机满载预估 1000～1200 W**——比现有两台（400W / 350W）高出一倍以上。计入后总功耗约 **6.3～6.5 kW（8.4～8.7 kVA）**，**C10KS 的 10 kVA 占用率将达 84%～87%**，逼近上限。
>
> 这带来两个后果：① **容量上**已无多少余量，再加设备就会过载；② **续航上**负载提高会缩短后备时间，原本就紧张的 300 秒 + 关机流程余量会更小。第 3 台到货后必须实测整机功率并重新核算。

**当前决定（2026-12-03）：`orchestrate 300` 保持 300 秒不变，待用户实地测试后再定。** 理由：功率数据未经实测，此时调小计时缺乏依据；且 5 分钟等待窗口是用户明确要求的业务容忍时间。

#### 后续实测清单（用户已有计划）

| 要测什么 | 怎么测 | 用来决定 |
|---|---|---|
| 满载实际功率 | 钳形表测 UPS 输入/输出电流，或读 `upsc c10ks@localhost ups.load`（负载百分比 × 额定） | 校准总功耗，判断 10 kVA 是否够 |
| 满载后备时间 | 拔市电后读 `upsc c10ks@localhost battery.runtime`，并实测放电到 30% 的时长 | **决定 300 秒计时能否保留** |
| 关机流程耗时 | 手工触发编排，记录每步时间戳（日志已有） | 校准 `T_关机流程`，与上一行对比得出余量 |
| 第 3 台 GPU 功耗 | 机器到货后实测整机功率 | 重算总功耗与 UPS 容量 |

测出"满载后备时间"与"关机流程耗时"后，用下式复核：
`后备时间 − 300 秒 − T_关机流程 ≥ 2 分钟`。不满足才需要调小计时或减载/扩电池。

> 判断方法：`upsc c10ks@localhost battery.runtime` 在**满载**下读出的秒数，就是这个负载的实际后备时间。把它与 `T_关机流程` 对比，差值是余量；**差值小于 2 分钟就必须调小计时或减载**。别等真断电时才发现电池撑不到脚本跑完——那样会退化成"所有设备同时硬断"，前功尽弃。

### 编排末尾主动关 UPS 输出（含网络设备）

RFC1628 标准 MIB 的 `upsControl` 组提供“关输出 + 预约开机”能力，NMC-G2 支持标准 MIB；脚本已内置此逻辑（`UPS_OUTPUT_OFF=1` 默认开启）。四个写对象：

| OID（前缀 `.1.3.6.1.2.1.33.1.8.`） | 对象 | 脚本设值 | 作用 |
|---|---|---|---|
| `.1.0` | `upsShutdownType` | `1`（output） | 只关输出，UPS 系统与 NMC 保持在线 |
| `.3.0` | `upsStartupAfterDelay` | `0` | 预约开机；标准规定市电故障期间到期时须等来电才启动 |
| `.5.0` | `upsAutoRestart` | `1`（on） | 因断电或电池耗尽关机后自动重启 |
| `.2.0` | `upsShutdownAfterDelay` | `UPS_OUTPUT_DELAY` | 最后一步触发倒计时；设 `-1` 可取消 |

**顺序不可乱**：先把“关完以后怎么开”安排好，最后一步才写 `upsShutdownAfterDelay`。顺序反了，UPS 一断电，后续 SNMP 命令就发不出去了。脚本实际分四次 `snmpset` 调用，任一步失败只记警告，不影响前面已完成的服务器关机。

**代码逐行解析**

OID 前缀 `.1.3.6.1.2.1.33.1.8` 的含义：`1.3.6.1` 是 ISO 标准树，`.2` = mgmt，`.1` = mib-2，`.33` = UPS-MIB（RFC1628），`.1` = upsObjects，`.8` = **upsControl**（控制组）；末尾 `.0` 是标量实例的固定写法。

| 代码 | 含义 |
|---|---|
| `local base=".1.3.6.1.2.1.33.1.8"` | 定义 OID 公共前缀，后面拼接具体对象 |
| `command -v snmpset ... \|\| return 1` | 检查 `snmp` 包是否安装；没装就跳过，不阻断整机关机 |
| `snmpset -v2c -c "$SNMP_RW_COMMUNITY" "$NMC_IP" OID i 值` | 向 NMC 写入一个整数（`i` = INTEGER 类型）；`-v2c` 为 SNMP 版本，需读写 community |
| `.1.0 i 1` | `upsShutdownType = output(1)`：只关输出，不关整个 UPS 系统，NMC 保持在线 |
| `.3.0 i 0` | `upsStartupAfterDelay = 0`：预约开机；RFC1628 规定市电故障期间到期时须等来电才启动 |
| `.5.0 i 1` | `upsAutoRestart = on(1)`：因断电或电池耗尽关机后，来电自动重启 |
| `.2.0 i "$1"` | `upsShutdownAfterDelay = N`：`$1` 是传入的 `UPS_OUTPUT_DELAY`，到点关输出，**这一步才真正触发** |
| `>> "$LOG" 2>&1 \|\| { log ...; return 1; }` | 写日志；任一步失败记警告并退出函数，但不阻断已完成的服务器关机 |
| `log "已预约..."` | 记录成功，便于事后从日志核对 |

`upsStartupAfterDelay=0` 与 `upsAutoRestart=1` 看似重复，实则管不同场景：前者是显式预约的一次性开机动作，后者是被动停机后的恢复策略，二者互为冗余。

### NMC-G2 其他可用能力（本方案之外，建议启用）

NMC-G2 的能力远不止"读状态 + 关输出"。以下三项对本方案有直接帮助，建议部署时一并配置（依据《山特 NMC-G2 使用手册》2.7.10、2.4.4、2.3.2/2.3.3）。

#### ① 网络唤醒（WoL）——补掉 NAS 的自启盲区〔建议启用〕

手册 2.7.10 给出的触发条件：

| 场景 | 是否唤醒 |
|---|---|
| 网卡重启 / 网卡上电 | 唤醒 |
| **UPS 输出由 OFF 转为 ON** | **唤醒** |
| LoadSegment 由 OFF 转为 ON | 唤醒 |
| 设备因 UPS 事件被关机保护服务关闭后收到 AC 恢复 | 唤醒 |
| 收到 AC 恢复但当时没有任何设备被关闭 | 不唤醒 |

**配置**：设置 → 网络唤醒 → 添加设备，填 **MAC 地址**（`xx:xx:xx:xx:xx:xx`）+ 描述，勾选启用。右上角「测试」可直接发一次魔术包验证 MAC 是否填对。

**解决什么问题**：本方案有个盲区——NAS 被 SSH `/sbin/poweroff` 关掉后，若 UPS 输出**始终未断**（市电闪断、提交点前中止、关输出失败），NAS 停在关机态且不会自启，此前只能靠树莓派发 WoL 或人工按电源键。**NMC 自带 WoL 后，这条路径不再依赖树莓派**，也无需 NAS 侧做额外配置。

> ⚠️ **待真机验证**：手册说触发条件是"UPS 输出由 OFF 转为 ON"与"收到 AC 恢复事件"，但**未明确在市电闪断、UPS 输出未断的情况下是否会发 WoL 包**。部署时用「测试」按钮先验证 MAC 通，再拔市电模拟闪断，确认输出未断时是否真能唤醒 NAS。结果记入验证清单 7g。

#### ② 电池测试排程——验证"电池能撑 N 分钟"这个假设〔建议启用〕

手册 2.4.4：可按日期时间自动执行电池测试，类型有**快速电池测试 / 测试至电池低电位 / 预设时间电池测试**。

**为什么重要**：整套方案建立在"电池后备时间 ≥ 300 秒等待 + 关机流程耗时"这个前提上，但从不验证。电池会随年限衰减，等到真断电才发现撑不到脚本跑完，就已经晚了。

**建议配置**：每月一次，选**非业务时段**（如周六凌晨），类型选「预设时间电池测试」（时长可设，建议 5～10 分钟）。测试期间若市电真断，UPS 仍能正常带载，风险可控。

#### ③ 电池健康状态与更换通知〔建议启用〕

手册 2.3.2：电池健康分**通过 / 警告 / 失败 / 未知**四档，另有「电池更换通知」开关、「低电量警告阈值」（百分比或剩余秒数）、「UPS 重启阈值」（安全重启所需电量百分比）。

**核对要点**：NMC 的「UPS 重启阈值」应与我们脚本里的 `upsAutoRestart=1` + 低电量 30% 策略一致——若 NMC 设为 30% 但重启阈值要求更高（如 40%），可能出现"关了输出但因电量不足迟迟不恢复"的情况，需实测确认。

#### 其他次要能力

| 能力 | 位置 | 用途 |
|---|---|---|
| **测量值日志导出** | 2.3.3 | 拔电测试时自动记录功率/电池放电曲线，**做续航实测时不必手工记数** |
| 系统日志 / 报警导出 | 2.9.4 / 2.10.5 | 事后追溯，可导出 CSV |
| 环境监测 | 2.6 | 接温湿度传感器，带报警配置与传感器日志；机房没上环控可顺便用 |
| 邮件通知 | 2.7.1.3 / 3.14 | UPS 事件发邮件，可设事件通知例外 |
| 关机/开机排程 | 2.4.3 | 计划性维护用；**勿与本文的 NUT 计时同时启用**，会互相抢时序 |
| 多协议 | 2.7.6–2.7.8 | SNMP Trap 推送、Modbus TCP、LDAP/RADIUS 集中认证 |
| 防火墙 / 固件在线升级 / NTP | 2.7.5 / 2.9.1 / 3.8 | 安全与维护 |

> **不建议启用「代理关机顺序」（2.5.2）**：那是 NMC 自带的关机编排，与本方案的 NUT + SSH 编排功能重叠；两套同时跑会争抢时序，反而危险。

**流程图一：关机流程**（断电后的有序停机，GitHub 可直接渲染）

```mermaid
flowchart TD
    A["市电中断<br/>UPS 转电池供电，NMC 全程在线"] --> B["NUT 主机 SNMP 轮询到 OB<br/>upssched 启动 300 秒计时"]
    B --> C{"300 秒内来电?"}
    C -- 是，恢复OL --> Z["取消计时，不关机<br/>各节点保持运行"]
    C -- 否，仍OB --> D["触发 ups-orchestrated-shutdown"]

    subgraph PARA1["可回滚区 · ①②③ 并发（非 Ceph 客户端）"]
        E1["① GPU 服务器 ×3<br/>三台同时 poweroff"]
        E2["② 普通 Linux 节点<br/>各节点同时 poweroff"]
        E3["③ 隔离内网 PVE〔iDRAC〕<br/>chassis power soft 软关宿主机<br/>PVE 自停 VM，等 power status=off"]
    end
    D --> E1
    D --> E2
    D --> E3
    E1 --> CP{"不可逆提交点<br/>开始停 VM 前复查 ups.status"}
    E2 --> CP
    E3 --> CP
    CP -- 已恢复OL --> Z
    CP -- 仍OB --> COMMIT["提交 · 进入不可回滚区<br/>此后即使来电也不中止"]

    COMMIT --> G["③ 各 PVE 节点并发停 VM/CT<br/>节点内按全局顺序：先程序 VM → 后数据库 VM〔清单待补〕"]
    G --> H["④ 关 QNAP NAS<br/>VM 全停后 SSH /sbin/poweroff<br/>（配置 NAS_SSH_HOST 后生效）"]
    H --> I{"⑤ 验证 ceph -s 健康?"}
    I -- 异常 --> I1["记警告，仍继续设标志"]
    I -- 健康 --> J
    I1 --> J

    J["⑥ 设 6 个 Ceph 维护标志<br/>noout / norecover / norebalance<br/>nobackfill / nodown / pause<br/>pause 冻结 IO，须 VM 全停后"]
    J --> K["⑦ 分批并发关 PVE（每批 3 台）<br/>先关非 MON，MON 排最后一批<br/>6 标志已设，丢 quorum 无损"]
    K --> L["⑧ NVR 优雅关机<br/>录像盘安全落盘<br/>（配置 NVR_SHUTDOWN_CMD 后生效）"]
    L --> M["⑨ SNMP 预约关 UPS 总输出"]

    subgraph SNMP["SNMP 四次写入（顺序固定，失败只记警告）"]
        M1[".1.0 = 1<br/>shutdownType=output"] --> M2[".3.0 = 0<br/>startupAfterDelay"]
        M2 --> M3[".5.0 = 1<br/>autoRestart=on"]
        M3 --> M4[".2.0 = N<br/>触发关输出倒计时"]
    end
    M --> M1

    M4 --> N{"主机类型"}
    N -- x86 --> N1["HOST_SHUTDOWN=1<br/>主机 poweroff，DELAY=180"]
    N -- 树莓派 --> N2["HOST_SHUTDOWN=0<br/>保持运行，DELAY=10"]
    N1 --> O
    N2 --> O

    O["T+N 秒 UPS 关总输出<br/>网络设备/NAS/NVR/树莓派同断<br/>电池停止放电"]
    O --> P{"SNMP 写入失败?"}
    P -- 是 --> Q["退回 NMC 30% 低电量兜底关输出"]
    P -- 否 --> R["等待来电自动恢复"]
    Q --> R

    COMMIT -. 提交后来电不再中止，继续关到底 .-> K
```

时序硬约束：SNMP 写入必须发生在**主机自关之前、所有服务器关机之后**。主机一 `poweroff` 就发不出 SNMP；提前关输出则会切断 SSH 链路，编排跑不完。

#### 中途来电怎么办：不可逆提交点

假设编排跑到一半市电恢复，是否中止、能否安全中止，取决于**已经破坏了什么**。所有恢复动作（清 Ceph 标志、拉起 VM）都绑定在**节点开机事件**上——一旦某些节点已关机、标志已设，中途"停下来"既没机会触发恢复，又已经留下半截状态，是最差的中间态。因此以「**开始停 VM**」为界，分两段处理：

| 阶段 | 已发生的状态变更 | 来电后的正确处理 |
|---|---|---|
| **提交点之前**（计时中 / 关 GPU / 关 Linux 节点 / 关隔离内网 PVE） | 只有非 Ceph 节点被关；Ceph 未动、主集群 VM 未停、标志未设 | **中止编排**。已关节点靠带外管理（iDRAC/IPMI）主动开机恢复——此时 UPS 输出未断，AC Recovery 不会触发；主集群 VM/Ceph 从未被触碰，状态天然一致，无需补偿（隔离内网 PVE 的 VM 由 PVE 自身软关处理，若软关中途恢复则 PVE 与 VM 一并保持原状） |
| **提交点之后**（停 VM → 设标志 → 关 PVE → …） | VM 已停、标志已设、PVE 节点陆续关机 | **不中止，坚持关到底**。让流程走到终点（UPS 总输出关闭或主机收尾），来电后所有节点重新上电，开机链路 `wait-ceph-ready` 清标志、HA/`onboot` 各自恢复 VM，靠**全关全开**回到一致状态 |

为什么提交点后不能"就地刹车"：

- **停 VM 停到一半中止**——第③类之外，非 HA + `onboot=1` 的 VM 不会被拉起（节点没重启，`pve-guests.service` 不会再跑一遍），它们会莫名其妙停在关机状态；HA 管理的 VM 虽会被 HA 拉起，但此时 Ceph 尚未经 `wait-ceph-ready` 处理，可能撞上未清的 `pause`。
- **设完标志后中止**——`pause` 冻结所有客户端 IO，`noout`/`nodown` 阻止 OSD 上线。这套标志只在**节点开机时**由 `wait-ceph-ready` 清除。节点不重启就永远不清，Ceph 卡在维护模式，**只能人工介入**。
- **关了部分 PVE 节点后中止**——已关节点的 AC 输入若由 UPS 持续供电（无物理跳变），AC Recovery 不会触发，就一直停在关机态；未关节点带着标志继续跑，OSD 反复上下线，集群状态最混乱。

> **一句话原则**：**要么在提交点之前干净地停，要么一路走到终点靠全关全开恢复；绝不停在中间。**

**脚本已实现该策略**（`ups-orchestrated-shutdown`）：脚本内维护 `COMMITTED` 状态，提交点之前每步复查 `ups.status` 发现 OL 即中止；越过提交点（开始停主集群 VM）后置 `COMMITTED=1`，此后即使来电也只在日志记一条"检测到市电恢复，但已越过提交点，继续关到底"，绝不再 `exit`。早期版本在步骤 3/6 里仍会因来电直接 `exit 0`，会在设完 6 个标志后把 Ceph 卡在 `pause`、PVE 只关一半——这正是本方案要避免的最坏中间态，已修正。

#### 运维取消开关（提交点之前的人工干预）

编排启动后、**越过提交点之前**，运维可在 NUT 主机上立刻取消本次关机：

```bash
touch /run/nut/cancel      # 编排每步前检查此文件，存在即安全退出
rm -f /run/nut/cancel      # 下次断电前清掉，否则会一直拦着
```

- 取消只对**提交点之前**有效：一旦开始停主集群 VM，取消标志被忽略（此时中止反而更危险），脚本继续关到底。
- 适合场景：误报断电、临时检修、确认市电已稳但计时器还没到点。
- `/run` 是 tmpfs，重启自动清空，不必担心残留；但若在两个月内反复手动测试，记得手动 `rm`。
- 若想更克制，可把检查点放在步骤 1 之前（只关 GPU/Linux 阶段），越过提交点后彻底无视——当前实现就是如此。

#### 并行化：哪些能并发、哪些必须串行

关机追求快，能并行的尽量并行；开机追求稳，保持宽松等待即可（上文开机流程已经足够宽松，无需再提速）。关机各步的依赖边界：

| 步骤 | 并发性 | 依据 |
|---|---|---|
| ① GPU ×3、② 普通 Linux 节点、③ 隔离内网 PVE | **可并发**（三者之间也并发） | 都是非 Ceph 客户端，彼此无依赖，关早关晚不影响 Ceph 与 VM。③ 走 iDRAC `power soft` 软关宿主机→PVE 自停 VM→等 `power status=off`，耗时比 ①② 直接 poweroff 长，须等 iDRAC 确认 off 再进下一批 |
| ③ 各 PVE 节点停 VM/CT | **节点间可并发**；**节点内 VM 有顺序**（先程序后数据库，见下） | 各节点停各自的 VM 互不干扰；但被停 VM 之间可能有业务依赖 |
| ④⑤ 验证 + 设 6 标志 | **串行，且必须在所有 VM 停完之后** | 官方要求客户端全退场才能设 `pause`；验证与设标志同一节点，顺序固定 |
| ⑦ 分批并发关 PVE | **每批 3 台并发，MON 节点排最后一批**（`BATCH_SIZE=3`、`PROTECT_MON=1`） | 走到此步时 VM 已全停、`pause` 已冻结客户端 IO、`noout`/`nodown` 已阻止 OSD 标记 out/down——**此时丢 quorum 已无损**（无 IO 可冻、无重映射可触发），并发安全。串行关 7 台需 7~14 分钟，远超电池续航，必须并发。**MON 自动排最后**：脚本用 `ceph mon dump` 探测带 MON 的节点，先关纯 OSD 节点，保证 quorum 维持到最后 |
| ⑧ NVR、⑨ SNMP、主机收尾 | **串行** | NVR 在服务器全关后；SNMP 必须在主机自关前、服务器关完后 |

**VM 内部关机顺序（新增需求，细节待补）**：程序类 VM 要先于数据库类 VM 停止——让`应用`先优雅退出，避免数据库先下线导致应用报错、数据不一致。顺序是**全局的**：程序 VM 可能在 A 节点、数据库 VM 在 B 节点，跨节点也要保证"全部程序停完 → 再停数据库"，所以不能简单地"各节点各停各的"，需要一个跨节点的全局有序清单。用户正在补充具体 VM 名单与依赖，已列为待办，信息齐全后再实现分层关停。开机侧不受此约束——开机由 HA/`onboot` 各管各的，数据库先起、程序后起由 VM 自身的 `startup: order=N` 控制，不在本方案脚本范围内。

**流程图二：开机流程**（来电后的自动恢复，与关机流程相对独立，依据 Proxmox 官方顺序）

```mermaid
flowchart TD
    A["市电恢复"] --> B["UPS 转回在线<br/>NMC 全程在线未掉电"]
    B --> C["NMC 自动开输出<br/>startupAfterDelay=0 + autoRestart=1"]
    C --> D["网络设备先起<br/>交换机/路由器/AC/AP/防火墙<br/>管理通路恢复"]
    D --> E0{"UPS 输出曾断开?"}
    E0 -- "是，有 AC 跳变" --> E1["硬件上电：BIOS AC Recovery 自启<br/>PVE 有 MON 节点优先"]
    E0 -- "否，输出未断" --> E2["硬件上电：主控发 chassis power on<br/>iDRAC/IPMI 逐个确认开机"]
    D --> N0["QNAP NAS 与服务器硬件同批上电<br/>随 UPS 输出恢复即加电，QTS 自行引导<br/>不进 SSH 编排，无需等待指令"]
    E1 --> N1["隔离内网 PVE 同批上电<br/>AC Recovery 或 iDRAC power on<br/>无 Ceph / 无 iSCSI，不进主集群等待"]
    E2 --> N1
    N1 --> N2["PVE 自举后 VM 靠 onboot 自启<br/>编排不主动拉起，独立于主集群"]
    N2 --> M
    E1 --> F["Ceph 服务就绪<br/>MON quorum 成立，OSD/mgr 起来<br/>wait-ceph-ready 硬等 ceph -s"]
    E2 --> F
    F --> G{"600 秒内 Ceph 就绪?"}
    G -- 否 --> G1["阻止 HA / pve-guests 启动<br/>宁可 VM 不启，不能撞 pause"]
    G -- 是 --> H["反序清 6 个标志<br/>pause → nodown → nobackfill<br/>→ norebalance → norecover → noout<br/>pause 最先清，解除客户端 IO 冻结"]
    H --> I["iSCSI 软等待（120 秒）<br/>NAS 已随同批上电，QTS 通常已就绪<br/>3260 端口 → iscsiadm session<br/>→ pvesm status active<br/>超时只警告、照样放行 VM"]
    N0 --> I
    I --> J{"按 VM 配置分三条路径"}
    J --> J1["① HA 管理<br/>pve-ha-lrm 挂 ExecStartPre 延迟<br/>HA 拉起，忽略 onboot/boot order"]
    J --> J2["② 非 HA + onboot=1<br/>pve-guests 挂 ExecStartPre 延迟<br/>startup order 串行，delay=180"]
    J --> J3["③ 非 HA + onboot=0<br/>无服务触碰，保持停机"]
    J1 --> K["集群恢复 HEALTH_OK"]
    J2 --> K
    J3 --> K
    K --> M["全程无需人工介入<br/>树莓派随输出恢复自动上电<br/>NAS/iscsid 自动重连 iSCSI LUN"]
```

开机顺序的三个硬约束（与关机侧严格对称）：

1. **先开有 MON 的节点**——关机时先关无 MON、有 MON 最后；来电时反过来，MON 节点先起，才能尽快恢复 quorum。
2. **pause 必须先清，再启动 VM**——`pause` 冻结所有客户端 IO，若 VM 在标志清除前启动，其 IO 会被直接冻结、卡死。所以顺序是「Ceph 服务全就绪 → 反序清 6 标志 → 再启 guest」，不能颠倒。
3. **HA 拉起由延迟拦截**——HA manager 只看 corosync quorum 和节点在线状态，**完全不感知 Ceph 健康度**；`shutdown_policy=freeze` 只管"关机时不迁移"，不管来电后的启动时机。必须用 `ExecStartPre` 延迟 `pve-ha-lrm.service`，等 Ceph 就绪、标志清完才让 HA 开始拉起 guest。
4. **iSCSI 只做软等待，不拦截启动**——与 Ceph 不同：VM 连不上 iSCSI LUN 仍能启动，`iscsid` 会在 NAS 上线后自动重连会话；只有 Ceph 的 `pause` 才会真正冻结已启动 VM 的 IO。所以 `wait-ceph-ready` 对 Ceph 是硬拦截（超时阻止启动），对 iSCSI 只是尽力等待（默认 120 秒，让 NAS 优先就绪），**超时只记警告、照样放行 VM**。两者分开预算。

开机流程全程无需人工介入。**服务器硬件与 QNAP NAS 在同一批上电**——两者都接在 UPS 输出上，输出一恢复就同时得电：服务器靠 AC Recovery 或带外开机引导系统，NAS 加电后 QTS 自行引导（与服务器同批、无需编排指令）。这样等流程走到 iSCSI 软等待时，NAS 通常已经就绪，几乎不会白等满 120 秒。树莓派主机在 UPS 输出关闭后 5V 真正断电，来电恢复供电相当于重新插电而自动启动，不依赖 `poweroff` 后的自启能力。**但服务器不同**——若 UPS 输出未断，服务器 AC 输入无跳变，AC Recovery 不会触发，必须靠带外开机（见下节）。树莓派始终在线正是这套兜底的前提。

> ⚠️ **NAS 的同类盲区**：上述"同批上电"成立的前提是 UPS 输出真的断过——加电这个动作让 QTS 从冷启动引导。但若关机走的是 SSH `/sbin/poweroff`、而 UPS 输出**始终未断**（市电闪断后恢复、提交点前中止、SNMP 关输出失败），NAS 就停在关机态，仅靠供电恢复不会自己开机，与服务器 AC Recovery 的盲区同源。补救办法：① 关机后由常驻树莓派发 WoL 唤醒（需 QNAP 开启 Wake-on-LAN）；② 或改用 QNAP 原生 SNMP UPS 联动做关机、由它自行管理来电开机（但独立计时难与编排对齐，见待确认清单）；③ 或最坏情况人工按电源键。此点依赖 NAS 型号/QTS 的 WoL 支持，已列入待确认清单。

部署前先探测 NMC-G2 是否开放了写对象（只读 community 无权写）：

```bash
snmpset -v2c -c <RW社区> <NMC_IP> .1.3.6.1.2.1.33.1.8.1.0 i 1
snmpget -v2c -c <RW社区> <NMC_IP> .1.3.6.1.2.1.33.1.8.5.0
```

第一条设 `upsShutdownType=output` 是安全的（仅定义后续动作类型，不触发关机）。若报 `noSuchObject` 或权限错误，说明未实现 RFC1628 控制组，把脚本的 `UPS_OUTPUT_OFF` 改为 `0`，退回用 NMC Web 的「关机排程」设“UPS 关闭 + 来电恢复输出”。RW community 仅限内网使用，不要用 `public` / `private` 这类默认值。

**来电自启链路**：市电恢复 → NMC 的 `upsAutoRestart` 自动开输出 → 网络设备、树莓派、**QNAP NAS 与服务器硬件同一批上电**（NAS 加电后 QTS 自行引导）；服务器硬件上电分两种——**UPS 输出曾断开**则靠 BIOS AC Recovery 自启，**输出未断**则由始终在线的树莓派经 iDRAC/IPMI 发 `power on`（PVE 节点有 MON 的先起）→ Ceph 服务就绪 → 各节点 `wait-ceph-ready` 反序清 6 标志 → **尽力等 iSCSI 就绪（软等待，超时放行；NAS 已同批上电，通常已就绪）** → **按各 VM 配置走三条启动路径**。全程无需人工介入，也不存在"树莓派先醒但网络不通"的窗口。

### 三类 VM 的启动路径（核心原则：脚本不直接启停任何 VM）

| 类别 | 配置 | 谁来拉起 | 如何保证不撞 `pause` |
|---|---|---|---|
| ① HA 管理 | 在 `/etc/pve/ha/resources.cfg` 中 | **HA manager**，忽略 `onboot` 与 `boot order` | `pve-ha-lrm.service` 挂 `ExecStartPre=wait-ceph-ready`，延迟到 Ceph 就绪后才启动 LRM |
| ② 非 HA、开机自启 | `onboot: 1` | **`pve-guests.service`**，按 `startup: order=N,up=M` 串行 | `pve-guests.service` 同样挂 `ExecStartPre=wait-ceph-ready`；可叠加 `startall-onboot-delay` |
| ③ 非 HA、开机不启 | `onboot: 0` | **无人拉起**，保持停机 | 没有任何服务去碰它，脚本不遍历 `qm list` 全量启动 |

> **关键修正**：早期版本让 `post-boot-unset-flags` 清完标志后 `qm start` 所有 guest，会误启第③类（用户明确有开机不启动的 VM）。现改为脚本只做「等 Ceph + 清标志」，启动交还给各自的服务路径。

**⚠️ HA 抢跑问题**：HA manager 不感知 Ceph 状态，节点一重新加入集群就发现 guest 期望状态是 `started` 并命令 LRM 拉起——此时 Ceph 可能未就绪或 `pause` 未清。更麻烦的是社区确认 **guest 启动失败后 HA 不重试、不迁移**，直接进 error 状态需人工处理；Proxmox 员工也明确 HA 不理会 guest 的 boot delay。因此必须用 systemd drop-in 延迟 LRM，见「部署步骤 4」。

**第二类 VM 数量待确认**：数量会变，决定 `startall-onboot-delay` 取值（节点级，最大 300 秒）。当前按保守值 **180 秒**配置，后续按实际数量调整；数量变化不影响 Ceph 等待逻辑，只影响串行启动耗时。已记录待办。

- **树莓派**：`UPS_OUTPUT_DELAY=10`，编排结束后 10 秒断电，来电自动启动；`HOST_SHUTDOWN=0` 表示不主动执行 `poweroff`，与“被 UPS 断电后自动上电”不矛盾。
- **x86 主机**：`HOST_SHUTDOWN=1` 时必须把 `UPS_OUTPUT_DELAY` 改为 `180`（大于主机 poweroff 耗时），否则主机还没关完就被硬断电。

### 机房系统盘点框架

逐个系统分析时，按以下五个维度定位，最后汇总成完整关机清单与顺序：

| 维度 | 要确认什么 |
|---|---|
| **供电** | 接哪台 UPS / 哪路市电？是否在断电保护范围内？ |
| **角色** | 跑什么服务？有无状态（数据库、VM、Ceph）？ |
| **关机动作** | 需要优雅关机、直接断电、还是保持运行？ |
| **编排位置** | 第几步关？与其他系统有无依赖顺序？ |
| **来电自启** | AC Recovery / 带外管理（iDRAC、IPMI、iLO）/ 手动？ |

### 自启双保险：AC Recovery 与带外管理

#### 为什么 AC Recovery 不能单独依赖

BIOS 的 AC Recovery（各厂商叫法不同：`Restore on AC Power Loss`、`After Power Failure`、`AC BACK`）触发条件是服务器 **AC 输入引脚真的经历"有电 → 断电 → 有电"的物理跳变**——华为官方明确要求"电源断开、主机内置电完全释放、再接通电源"才生效，断电太短、电容未放完都可能不触发。

关键在于：**它认的是服务器电源口的物理电平，不是"市电故障"这个逻辑事件。** UPS 正好在中间把这两者隔开了：

- 市电断了，但 UPS 输出 220V 一直在线 → 服务器 AC 输入从未掉电 → **无跳变 → AC Recovery 不触发**；
- 权威资料直接点名此场景：*"UPS output stays on. The PC does not see AC loss, so it does not switch off and later restart."*

所以"关机后靠 BIOS AC Recovery 自启"只在**UPS 输出真的断过再恢复**时成立。以下情况输出不会断，AC Recovery 全部失效：

1. 市电闪断时间短，编排未走到 SNMP 关输出就来电；
2. 提交点前检测到来电中止编排，此时已关了几台节点；
3. SNMP 关输出失败 / NMC 不支持 RFC1628 控制组（`UPS_OUTPUT_OFF=0`）；
4. 电量未到 30% 就来电，NMC 低电量策略未触发。

这些情况下已关的服务器会**一直停在关机态**，必须人工开机——除非有带外管理。

#### 带外管理（iDRAC / IPMI / iLO）

BMC（基带管理控制器）有独立处理器、内存、网口，由 **+5V Standby 待机电源**供电：只要服务器还接着电（UPS 输出在），即使主机处于 S5 关机、甚至没完成 POST，BMC 依然在线可访问，能远程开关机。Dell 官方确认服务器关机时 iDRAC 仍可访问（系统健康灯蓝色常亮即表示在线）。iDRAC 是 Dell 的实现，HPE 叫 iLO， Supermicro 等用标准 IPMI，Redfish 是跨平台 REST API。

常用命令（在主控树莓派上执行）：

```bash
# 标准 IPMI（iDRAC/iLO/BMC 均支持 IPMI 2.0）
ipmitool -I lanplus -H <BMC_IP> -U <user> -P <pass> chassis power status   # 查状态
ipmitool -I lanplus -H <BMC_IP> -U <user> -P <pass> chassis power on        # 开机
ipmitool -I lanplus -H <BMC_IP> -U <user> -P <pass> chassis power soft      # 优雅关机（走 ACPI）

# Redfish（跨平台 REST，iDRAC 9 / iLO 6 均支持）
curl -k -u <user>:<pass> -X POST \
  https://<BMC_IP>/redfish/v1/Systems/System.Embedded.1/Actions/ComputerSystem.Reset \
  -H 'Content-Type: application/json' -d '{"ResetType":"On"}'
```

> ⚠️ 关机用 `power soft`（ACPI 优雅关机）而非 `power off`（硬断电）——后者等同拔电，会伤数据。iDRAC/iLO 的专有 CLI（`racadm` / `racadm serveraction`）也可用，但 IPMI 命令跨平台通用，优先用它。

#### 双保险策略

| 层级 | 触发条件 | 开机途径 | 谁来做 |
|---|---|---|---|
| **主路径** | UPS 输出**真的断过再恢复**（正常流程末尾 SNMP 关输出成功） | BIOS AC Recovery 硬件自启 | 服务器自身固件，无需网络 |
| **兜底路径** | UPS 输出**未断**（闪断 / 关输出失败 / 提交点前中止） | 主控检测 `ups.status` 从 OB 回 OL → 遍历带外清单逐台 `chassis power on`，`chassis power status` 确认已起 | 常驻在线的树莓派主控 |

两者可以叠加，不冲突：AC Recovery 已把机器开起来时，`chassis power on` 对已开机节点是空操作（幂等）。所以**兜底脚本无条件对所有带外节点发一次开机命令即可**，不必先判断谁没起来——简单且健壮。

**硬性前提（不是偏好）**：主控必须**常驻在线**。若主控是 x86 且自己也 `poweroff` 了、UPS 输出又没断，它自己也起不来，就没人能发带外开机命令，整套自动化断在最后一步。所以采用带外兜底时，**主机选型锁定树莓派**（`HOST_SHUTDOWN=0`）。

**另一个前提**：带外管理网口要能访问。网络设备的供电随 UPS 总输出走——若输出断过，交换机重启期间 BMC 网口暂时不可达，但此时 AC Recovery 主路径已生效、不依赖 BMC；若输出未断，交换机一直在线，BMC 随时可达。两条路径正好互补。

#### 隔离内网 PVE 服务器（特殊情况：有 VM、需优雅、业务网隔离）

这台"不联网服务器"实际是**一台连隔离内网的 PVE 单节点**——**Dell PowerEdge R740（1400W 机型，实测峰值约 193W）**：无 Ceph、无 HA，内部跑几个 VM（含数据库类，需优雅停机）。三个决定性事实：

- **iDRAC 管理口树莓派可达**（业务网隔离，但带外管理口互通）→ 带外开关机兜底**有效**；
- **UPS 不互通**（隔离内网够不到 NMC）→ 它自己感知不了断电，本地不装 NUT，全靠外部编排；
- **VM 需优雅停机** → 不能对宿主机硬断电，但树莓派够不到业务网、也没法进去手动 `qm stop`。

**关机：iDRAC 软关宿主机，让 PVE 自己优雅停 VM。** 既然进不了业务网，就不进去——树莓派对 iDRAC 发一次 `chassis power soft`（ACPI 软关宿主机），触发 PVE 走正常 systemd shutdown，而 `pve-guests` 的关机流程会**按 `startup: order` 反序逐个优雅停 VM**（数据库 VM 先起后停、程序 VM 后起先停，天然满足"先程序后数据库"），全部停完才真正关机。树莓派只需能访问 iDRAC，全程不碰业务网。

```bash
# 树莓派执行：软关宿主机（PVE 自停 VM），再轮询确认关机完成
ipmitool -I lanplus -H <BMC_IP> -U <user> -P <pass> chassis power soft
# 轮询直到 off（VM 停止耗时可能数十秒到几分钟，取决于数据库 shutdown）
ipmitool -I lanplus -H <BMC_IP> -U <user> -P <pass> chassis power status
```

> 前提：VM 需在 PVE 里正确设置 `startup: order`（数据库 order 小、程序 order 大）与合理的 `shutdown` 超时。若某 VM 不响应 ACPI，PVE 会超时后 `qm stop --now` 硬停——数据库 VM 要确保其 systemd 能响应 ACPI SIGTERM 并 clean shutdown。

**开机：AC Recovery 或带外兜底，VM 靠 `onboot` 自启（编排不干预）。** 输出真断过 → BIOS AC Recovery 硬件自启；输出未断 → 树莓派经 iDRAC 发 `chassis power on`。PVE 自举后，**VM 不由编排主动拉起，而是各 VM 按自身 `onboot` 设置自行启动**——需自启的设 `onboot:1`（`pve-guests` 按 `startup: order` 拉起）、不需要的保持 `onboot:0` 停机。与主集群"脚本不碰 VM"的哲学一致，只是这里无 Ceph / iSCSI 等待，纯靠 PVE 本地 `onboot` 机制。

**编排位置：第一批**（非 Ceph 成员、无主集群依赖，与 GPU 服务器同批并行下线）；因其走"软关 → PVE 停 VM → 关机"的完整流程，耗时比 GPU 直接 `poweroff` 长，编排须等 iDRAC 确认 `power status=off` 再进入下一批。

**前提**：理想终点成立的条件是电池撑到所有节点关完。若某些系统耗电大、关得慢，电池提前见底，终点会退化为"所有设备同时断电"——这属于供电容量规划问题，不是软件能解决的。

#### 待确认设备清单（持续更新）

> 用户正在逐个盘点机房设备。以下项目待补充具体信息后，再据此核对关机路径与编排位置；已确定的策略不变。
>
> **数据来源**：网络设备、安全设备、NVR、NAS 的型号与数量已由 `D:/Git/Work/OPS/机房/设备功率清单.xlsx` 补全（该表不在本仓库）。该表中约 63% 的单台功耗为估算值，**型号与数量可信、功耗仅供量级参考**。服务器侧的"哪台是 PVE / GPU / 普通节点"对应关系表中未标注，待逐台确认。

| 设备 | 已确认信息 | 待补充 | 关机策略（已定） |
|---|---|---|---|
| **硬盘录像机 NVR** | 接在 C10KS 上；录像存本地磁盘；**功率清单补全**：供电 48V/1.36A（适配器折算约 65W，清单取 75W）；备注提示"若摄像头单独统计，主机仅 10~20W" | 品牌型号、固件版本（**功率清单未标注品牌**） | **必须优雅关机**，排在服务器全关之后、UPS 关总输出之前。突然断电会损坏录像盘文件系统。固件 ≥V4.1.70 build 190307 的海康可用 SNMP-UPS 原生联动；否则用厂商 API（`PUT /ISAPI/System/shutdown` / `magicBox.cgi?action=shutdown`，须真机验证），无 shutdown 接口则走兜底方案 |
| **PVE 集群（7 节点 / 5 MON）** | **7 台单集群，全部部署 Ceph，其中 5 个 MON**（用户 2026-12-03 确认）：H3C R4900 G3 ×2（681W）+ Dell R740 750W ×4（400W）+ Lenovo SR650 ×1（500W） | **各节点主机名**、**哪 5 台带 MON**、`CEPH_FLAG_NODE` 选哪台、每台实际 VM 数 | 步骤③停 VM（跨节点，先程序后数据库待清单）→ 步骤④关 NAS → ⑤验证 → ⑥设 6 标志 → **⑦分批并发关（每批 3 台）**。**6 台串行需 6~12 分钟会耗尽电池，务必用 `BATCH_SIZE=3` 并发**；3 节点集群才需设 1 |
| **GPU 服务器 ×3** | 物理机；接在 C10KS 上；不使用 Ceph；业务无需先停（可直接关机）；**现有 2 台已确认型号**：台式机（RTX 3060）图形工作站 400W + Dell PowerEdge T140（RTX 3060）塔式服务器 350W；**第 3 台采购中，配置为 2×RTX 3060 + 1×RTX 4090**（三台合计：两个 RTX3060 配置、一个 RTX4090 配置） | 主机名、BIOS 来电自启是否开启；第 3 台整机功耗实测值 | **第一批关机**：在任何 Ceph 操作之前，直接 `systemctl poweroff`。耗电大，早关可为 Ceph 节点争取电池时间。非 Ceph 成员，提前关不影响 quorum。⚠️ 仍须走系统 poweroff，不能留到 UPS 总输出硬断 |
| **普通服务器（华为 TaiShan 2280）** | 2U 鲲鹏服务器，246W（实测峰值），750W 单电源无冗余；接在 C10KS 上（按清单） | 主机名、跑什么服务、是否需优雅停机、BIOS 来电自启 | **按普通 Linux 节点处理**：进 `LINUX_NODES`，走 `secondary/ups-shutdown`（停服务 → poweroff），排在第一批（与 GPU 同批可并行） |
| **交换机** | 已接 UPS；**型号数量已由功率清单补全**：H3C S5560S-28P-SI 三层 ×1（23W）、S1850V2-9P ×1（12W）、S1850V2-26P ×1（20W）、S1850V2-28P ×1（20W）、TP-Link TL-SG1005P PoE ×1（5W，自耗） | — （已补全） | 随 UPS 总输出断电，来电自动上电；不逐个关（多数无关机命令，提前断会切断 SSH 编排链路） |
| **路由器** | 已接 UPS；**已补全**：H3C ER3200G3 多 WAN ×1（10W）、H3C GR3200 ×1（25W） | — （已补全） | 同上 |
| **无线控制器 AC** | 已接 UPS；**已补全**：**iKuai IK-A130**（15W）—— 该机为多业务一体机，在本机房**实际承担 AC 角色**，管理下挂 2 台 IK-H19 AP。⚠️ 功率清单把其类型标为"多业务企业路由器"，与实际用途不符 | — （已补全） | 同上。**注意**：它既是无线控制器、可能也承担出口路由，一旦断电则无线网络与管理面同时中断；随总输出断电即可 |
| **无线 AP** | 已接 UPS（经 PoE 交换机）；**已补全**：iKuai IK-H19 Wi-Fi6 吸顶 AP ×2（14W/台），802.3af/at PoE 供电，功耗已单列（不与 PoE 交换机重复计算）；**由 IK-A130 作 AC 管理** | — （已补全） | 同上 |
| **其他网络安全设备** | 已接 UPS；**已补全**：天融信 TopACM（ACM-B2504）上网行为管理 1U ×1（100W，估算）、天融信 TopVPN 6000（TV-B2104）安全接入网关 1U ×1（100W，估算）、中孚 ZF03D-01 V2.0 互联网接入口检测器 ×1（150W，估算，海光 C86 3230/16GB/1TB） | — （策略已定） | 三台均**直接断电**，随 UPS 总输出。**中孚检测器已确认无管理权限，无法优雅关机**；虽为服务器级硬件（150W，超过全部交换机之和），若其写审计日志，硬断会丢失最近数分钟记录——已知悉并接受。三台功耗均为估算值 |

> **网络与安全设备汇总（18 台，关机后残留负载约 673W）**：交换机 5（80W）+ 路由器 2（35W）+ AC 1（15W）+ AP 2（28W）+ 上网行为管理 1（100W）+ VPN 1（100W）+ 中孚检测器 1（150W）+ NVR 1（75W）+ NAS 1（60W）+ 光猫 3（30W）。
>
> 这 18 台**全部不进 SSH 逐节点关机列表**，但**并非"一律硬断"**，要分两类：
>
> | 类别 | 设备 | 处理 | 依据 |
> |---|---|---|---|
> | **可直接断电**（16 台，约 538W） | 交换机 5、路由器 2、AC、AP 2、上网行为管理、VPN、中孚检测器、光猫 3 | 随 UPS 总输出断电，无任何前置动作 | 无关机命令（"关"即断电，无收益）；无落盘状态，硬断安全。**中孚检测器已确认无管理权限，只能直接断电**（若其写审计日志，最近数分钟可能丢失） |
> | **必须优雅关机**（2 台，约 135W） | **NVR**（75W）、**QNAP NAS**（60W） | 走各自关机接口，**必须在 UPS 关总输出之前完成** | 均带磁盘阵列/录像盘，硬断会损坏文件系统。NVR 排在服务器全关之后；NAS 排在所有 VM 停完之后 |
>
> 为什么其他设备不提前关：① 多数无关机命令，提前关无收益；② **提前断会切断编排自身的 SSH 链路**，后面服务器就关不掉了。
| **隔离内网 PVE 服务器**（原"不联网服务器"） | **Dell PowerEdge R740（1400W 机型）**，PVE 单节点、无 Ceph、无 HA，内有几个 VM（含数据库类，需优雅停机）；业务网隔离，树莓派够不到；**iDRAC 管理口树莓派可达**；**UPS 不互通**（本地不装 NUT，全靠外部编排） | iDRAC IP / 凭据、iDRAC 管理口接法、VM 的 `startup: order` 与 `onboot` 配置、BIOS AC Recovery 是否开 | **关开机都走 iDRAC 带外，VM 交 PVE 自管**：关机发 `chassis power soft`（ACPI 软关宿主机 → PVE 按 `startup: order` 反序优雅停 VM → 宿主机关机），轮询 `power status=off` 确认；开机输出断过靠 AC Recovery、未断靠 iDRAC `power on`；**VM 靠 `onboot` 自启，编排不主动拉起**；位置第一批（与 GPU 并行）。详见「隔离内网 PVE 服务器」小节 |
| **第 3 台 GPU 服务器** | 采购中，尚未到货；**表中未计入**（现表仅 2 台 GPU 机） | 到货后实测整机功率、确认电源规格与 BIOS AC Recovery | 加入第一批关机（与现有 GPU 同批）。**其功耗决定 UPS 容量是否够用**：入门级约 +1000W（总约 6.3kW / 7.6kVA），双卡/四卡可达 +1800~3500W（总 7.1~8.8kW / 8.5~11.8kVA），**10kVA 的 C10KS 可能不足**。到货后须重算总功耗与续航，详见「电池续航预算」 |
| **第二类 VM**（非 HA + onboot=1） | 由 `pve-guests.service` 在 Ceph 就绪后拉起；`startall-onboot-delay` 当前 180 秒 | **数量（会变）** | 数量的变化只影响串行启动耗时与延迟取值（最大 300 秒），不影响 Ceph 等待逻辑；确认后调整 `startall-onboot-delay` |
| **VM 关机分层** | 已知原则：**先关程序 VM，后关数据库 VM**（避免数据库先下线导致应用报错、数据不一致）；顺序是跨节点全局的 | **程序 VM 清单、数据库 VM 清单、跨节点依赖关系** | 待补清单后在步骤③实现分层关停：先并发停所有程序 VM，确认全停再并发停数据库 VM；各 PVE 节点间仍并发。当前 `ups-stop-guests` 是"每节点停全部 VM"，未分层。详见「并行化」一节 |
| **QNAP NAS** | 部分 VM 的存储后端；**已确认走 iSCSI**（非 NFS）；**与服务器硬件同批上电**（用户确认）；开机侧 iSCSI 等待已落地；**功率清单补全**：4 盘位、约 60W（4×3.5" HDD 满载估算） | 型号、QTS 版本、是否接 C10KS、SSH/免密（含 console menu 是否关闭）、**是否支持 Wake-on-LAN（输出未断时的来电自启兜底）** | **必须优雅关机**：停完 VM/CT 后由编排 SSH 执行 `/sbin/poweroff`，排在「设 Ceph 标志」之前。不推荐 QNAP 原生 SNMP UPS 联动（独立计时难与编排对齐）。**开机同批上电**：输出恢复即加电、QTS 自行引导，无需编排；但若 SSH 关机后 UPS 输出未断，NAS 停在关机态不会自启（与 AC Recovery 盲区同源），兜底靠 WoL（待确认支持）或人工。开机侧 `wait-ceph-ready` 已加 iSCSI 三层软等待（3260 端口 → `iscsiadm session` → `pvesm status`），NAS 已同批上电通常秒过；**超时只警告、不阻止 VM**（iscsid 会自动重连 LUN）；部署时填 `ISCSI_NAS_IP` / `ISCSI_STORAGE` 并设 `node.startup=automatic` |

**共同结论**：所有网络设备（交换机 5 台、路由器 2 台、AC 1 台、AP 2 台、安全设备 3 台，型号数量已由功率清单补全）不进入 SSH 编排的逐节点关机列表；由编排末尾的 SNMP 关总输出统一断电，来电后 NMC 自动恢复输出，设备自启。**隔离内网 PVE 服务器**也不进 SSH 列表，关开机都走 iDRAC 带外通道（关机发 `chassis power soft` 由 PVE 自停 VM，开机后 VM 靠 `onboot` 自启）。需要单独插入编排步骤的设备有两类：**GPU 服务器**（第一批关，省电）与 **NVR**（服务器全关后、关总输出前，优雅关机）。VM 启动分三条路径（HA / onboot=1 / onboot=0），脚本不直接启停任何 VM。所有服务器的上电采取**双保险**：AC Recovery 为主（UPS 输出断过时），带外开机为兜底（输出未断时，由常驻树莓派执行）。

> **关机后残留负载约 673W（18 台网络/安全/存储设备）**，为满载（5324W）的 **12.6%**。这意味着服务器一关完，负载就掉到不到八分之一，电池续航会大幅延长——真正的高负载窗口只存在于「300 秒等待 + 停 VM」这一小段，这也是续航核算的重点。

## 主机选型：x86 物理机 vs 树莓派

两者都满足"独立物理机"要求，区别在**来电自启**：

| | x86 物理机 | 树莓派 |
|---|---|---|
| 来电自启 | BIOS 设 AC Recovery = Power On，**但仅在 AC 真断过再恢复时生效**；输出未断时照样不自启 | 无 BIOS，执行 `poweroff` 后即使 5V 仍在也不会自启；**正因不关机，才能做带外开机的常驻主控** |
| 功耗 | 30～100 W | 5～15 W（同样电池容量下续航长得多） |
| 主机是否关机 | 关（最后一步） | **不关**，一直运行 |
| 适用 | 有机房现成机器 | 推荐，省电、体积小 |

**树莓派配置方法**：把 `ups-orchestrated-shutdown` 和 `ups-emergency-shutdown` 顶部的 `HOST_SHUTDOWN` 改为 `0`，编排/紧急脚本执行完所有节点关机后，主机不再自行 `poweroff`，而是保持运行等待来电。

为什么这样更可靠：树莓派不执行 `poweroff`，避开了“关机后不自启”的坑；编排末尾由 NMC 关掉 UPS 输出，5V 真正断电，来电恢复供电相当于重新插电，树莓派自动启动。功耗极低，全程在线到最后一刻也没有实际负担。**更关键的是**：如果 UPS 输出没断、服务器 AC Recovery 失效，只有这台常驻在线的树莓派能检测到来电并主动发带外开机命令——若主控也是关机的 x86，就没人来做这件事了。所以**带外兜底方案下，树莓派主控是硬性前提，不是偏好**。

注意三层关系（见「断电终态与电池保护」）：正常情况下编排在关完服务器后主动关 UPS 输出，电池保留大部分电量；若编排失败，NMC 低电量策略（30%）兜底；只有这两层都失效才会真正耗尽——那属于供电系统容量规划问题，不是软件能解决的。

树莓派其余部署要点：

- **系统**：Raspberry Pi OS Lite，装 `nut nut-server nut-client snmp`；`snmp-ups` 驱动在 ARM 上正常支持，`ups.conf` 照抄即可。
- **网络**：用有线网口，不用 WiFi——WiFi 依赖 AP，AP 重启期间 NUT 会失联。
- **存储**：NUT 日志持续写，建议高耐久 SD 卡（SanDisk Max Endurance）或 USB SSD；日志可放 tmpfs 减少写入。
- **供电**：USB-C 电源适配器质量要好，确保电池耗尽再恢复时输出稳定。
- **时间**：无板载 RTC，长时间断电后来电时间可能不准（依赖 NTP 同步）；要精确日志可加 DS3231 RTC 模块。

## 关机顺序（务必理解）

> **2026-12-02 修正**：早期版本把「设 Ceph 标志」放在关 VM 之前，且缺 `pause` 标志，顺序是错的。现按 Proxmox 官方文档 `pveceph.adoc` 的「Shutdown PVE + Ceph HCI cluster」章节重排。核心原则：**Ceph 是服务方，VM 是客户方——客户先退场，服务方才能收摊。**

```
断电 300 秒仍未来电（期间来电则取消计时，全部保持运行）
  ↓
① 关 GPU 服务器 ×3  ┐
                     ├─ ①② 并发（非 Ceph 客户端，无依赖）
② 关普通 Linux 节点 ┘
  ↓
  ★ 不可逆提交点：开始停 VM（此后即使来电也不中止，坚持关到底）
  ↓
③ 各 PVE 节点并发停 VM / CT；节点内先程序 VM、后数据库 VM〔分层清单待补〕
   （Ceph 客户端退场，PVE 节点与 Ceph 仍在线）
  ↓
④ 关 QNAP NAS（VM 已停，SSH /sbin/poweroff；iSCSI 后端须在设标志前退场）
  ↓
⑤ 验证 ceph -s 健康（客户端已停，服务仍正常）
  ↓
⑥ 设 6 个 Ceph 维护标志：
   noout / norecover / norebalance / nobackfill / nodown / pause
  ↓
⑦ 分批并发关 PVE：每批 3 台并发，每节点 停OSD → 停mon/MGR → poweroff
   ★ 自动把 MON 节点排到最后一批（PROTECT_MON=1），先关纯 OSD 节点
   6 标志已设 → 丢 quorum 无损；批间等 20 秒
   ⚠ 3 节点集群须把 BATCH_SIZE 设为 1 退回串行
  ↓
⑧ NVR 优雅关机（录像盘落盘；型号/固件待确认）
  ↓
⑨ SNMP 预约关闭 UPS 总输出（网络设备、树莓派一并断电，来电自动恢复）
  ↓
⑩ 主机自己最后关机（x86）／不执行 poweroff（树莓派）
```

提交点**之前**每步复查 `ups.status`，发现 OL 立即中止并靠带外开机回滚已关节点；提交点**之后**不再中止，靠"全关全开"恢复一致性——详见上文「中途来电怎么办」。SNMP 写入失败只记警告、不回滚已完成的关机，由 NMC 30% 低电量策略兜底关输出。

**脚本实现状态（与流程图对照）**：`primary/ups-orchestrated-shutdown` 已实现 8 步，对应上图的 ①②③⑤⑥⑦（GPU、Linux、VM/CT、验证、设标志、关 PVE）+ 预约关输出 + 主机收尾。**提交点逻辑已落地**（`COMMITTED` 状态：提交点前可中止、提交点后坚持关到底）与**运维取消开关**（`/run/nut/cancel`）。**④ NAS 关机与 ⑧ NVR 关机尚未写进脚本**——两者依赖待确认信息（NAS 的 SSH/免密与供电、NVR 的品牌型号与固件接口），已在设备清单列为待办，信息补齐后插入脚本的对应位置。当前若直接部署，NAS 与 NVR 不受编排控制：NAS 的 LUN 在 VM 停后自然闲置、随总输出断电（数据已落盘的低风险场景），但 NVR 被硬断电有损坏录像盘文件系统的风险，**在 NVR 脚本落地前建议不要依赖全自动流程**。

**VM 停止方式（优雅优先）**：`pve/ups-stop-guests` 已改为先对所有 VM 并发发起 `qm shutdown`（ACPI 优雅关机，`SHUTDOWN_TIMEOUT` 默认 180 秒），轮询直至全部停止；仅超时未停的才 `qm stop` 强制，并在日志明确告警需事后检查该 guest 数据一致性。CT 同理走 `pct shutdown`。早期版本直接 `qm stop --timeout 30`，数据库 VM 若未在 30 秒内响应 ACPI 即等同硬停，已修正。

**VM 关机分层的已知限制**：`ups-stop-guests` 按节点内 `qm list` 的 vmid 顺序处理，**没有**实现"跨节点先停程序 VM、后停数据库 VM"。原因是编排侧对 PVE 是"逐节点 SSH 调用"，每个节点内一次停完，无法保证 A 节点的数据库 VM 晚于 B 节点的程序 VM。要实现跨节点分层，需把编排改为"按跨节点 VM 清单统一调度"（脚本架构重构），**待用户提供程序/数据库 VM 清单后再做**，当前已列为已知风险。

**为什么 `pause` 必须最后设**：`pause` 会冻结 Ceph 的所有客户端 IO。如果 VM 还在跑就设它，VM 的读写会直接卡死。所以必须先把 VM/CT 全停、再验证 `ceph -s` 健康、最后才设标志。

六个标志的作用：

- `noout`：OSD 下线不标记 out，不触发 PG 重映射
- `norecover` / `norebalance` / `nobackfill`：阻止后台数据搬运
- `nodown`：心跳丢失不标记 down
- `pause`：**暂停客户端 IO**（这也是来电后必须先清它的原因）

**MON 节点顺序与并发策略**：设标志和验证操作**必须在多个 MON 在线时完成**（步骤 ③⑤ 都在步骤 ⑥ 之前，天然满足）。进入步骤 ⑦ 后，**VM 已全停、`pause` 已冻结客户端 IO、`noout`/`nodown` 已阻止 OSD 标记 out/down**——此时即使 MON 同时掉线丢 quorum，**数据层也毫发无损**：没有客户端 IO 可冻结，也没有 PG 重映射会触发；来电重启后 MON 重新选举即可恢复。因此关 PVE 阶段**可以并发**，这正是 6 节点集群能压住关机耗时的关键。

> ⚠️ **3 节点集群例外**：若集群只有 3 个 MON，并发关会让 quorum 在"仍有节点在关机过程中"时就丢失，可能出现 OSD 在退出前被短暂标记异常。**3 节点请把 `BATCH_SIZE` 设为 1（退回串行，先无 MON 后有 MON）**；6 节点（本机房）用默认 3。

`CEPH_FLAG_NODE` 应设成带 MON、且在最后一批里关闭的那台（保证设标志时它还在线）。

编排中途若市电恢复，提交点之前每步复查 `ups.status` 发现 OL 会中止（已关节点靠带外开机恢复，AC Recovery 在 UPS 输出未断时不生效）；提交点之后不再中止，坚持关到底。详见「中途来电怎么办」与「自启双保险」。

**权威依据**：Proxmox `pveceph.adoc` 的 `pveceph_shutdown` 章节（2024 年合入），Red Hat Ceph Storage 管理指南「关闭并重启集群」，二者流程一致。

## 文件说明

| 文件 | 部署到 | 作用 |
|---|---|---|
| `primary/ups-orchestrator.conf` | 主机 `/etc/ups-orchestrator.conf` | **站点配置**：节点清单、NMC 地址、SNMP 口令、时序参数。**改机房只改这里，不动脚本**；`chmod 600` |
| `primary/ups-state.sh` | 主机 `/usr/local/bin/` | **状态上报模块**：编排每步写 `/run/ups-state.json`；真实运行后学习各步耗时 |
| `dashboard/ups-dashboard.py` | 树莓派 `/opt/ups-dashboard/` | **只读状态面板后端**：SSE 推送 + UPS 指标 + 历史；绝不 SSH 节点 |
| `dashboard/index.html` | 树莓派 `/opt/ups-dashboard/` | 面板前端：步骤卡片、进度条、横幅、历史回看，自适应手机 |
| `primary/ups.conf` | 主机 `/etc/nut/` | snmp-ups 轮询 NMC-G2 |
| `primary/nut.conf` | 主机 `/etc/nut/` | `MODE=netserver` |
| `primary/upsd.conf` | 主机 `/etc/nut/` | 监听 3493 |
| `primary/upsd.users` | 主机 `/etc/nut/` | upsmon 账号 |
| `primary/upsmon.conf` | 主机 `/etc/nut/` | 监控 UPS 状态，通知交给 upssched |
| `primary/upssched.conf` | 主机 `/etc/nut/` | ONBATT 300 秒计时，LOWBATT 30 秒紧急计时 |
| `primary/upssched-cmd` | 主机 `/usr/bin/` | 计时到点触发对应脚本 |
| `primary/ups-orchestrated-shutdown` | 主机 `/usr/local/bin/` | 主编排。**读取 `/etc/ups-orchestrator.conf`，自身不含站点信息**：关 GPU → 普通节点 → 隔离内网 PVE（iDRAC）→ 停 VM/CT → 关 NAS → 验证 ceph → 设 6 标志 → 分批关 PVE（MON 最后）→ NVR → 关输出 → 自关 |
| `primary/ups-emergency-shutdown` | 主机 `/usr/local/bin/` | 低电量紧急路径：跳过优雅停机直接 poweroff |
| `primary/ups-shutdown` | 主机 `/usr/local/bin/` | 主机自身优雅关机（编排最后一步调用） |
| `pve/ups-stop-guests` | 各 PVE 节点 `/usr/local/bin/` | **只停 VM/CT**（Ceph 客户端），节点与 Ceph 保持在线，供设标志前调用 |
| `pve/ups-shutdown-pve` | 各 PVE 节点 `/usr/local/bin/` | 停 OSD → 停 mon/MGR → poweroff（VM 已由 up-stop-guests 停止） |
| `pve/wait-ceph-ready` | **各** PVE 节点 `/usr/local/bin/` | Ceph **硬拦截**：等 MON quorum → 反序清 6 标志（pause 最先）；iSCSI **软等待**：三层探测让 NAS 优先就绪，超时只警告放行；**不启任何 VM/CT** |
| `pve/ha-lrm-override.conf` | 各节点 `/etc/systemd/system/pve-ha-lrm.service.d/override.conf` | 延迟 HA LRM 启动，等 Ceph 就绪后才允许 HA 拉起 guest |
| `pve/guests-override.conf` | 各节点 `/etc/systemd/system/pve-guests.service.d/override.conf` | 延迟 `pve-guests`，让 `onboot: 1` 的 guest 晚于 Ceph 就绪启动 |
| `pve/post-boot-unset-flags` | **各** PVE 节点 `/usr/local/bin/` | 手动补跑入口（等同 `wait-ceph-ready`），清标志用；不再启动 VM/CT |
| `secondary/ups-shutdown` | 普通 Linux 节点 `/usr/local/bin/` | 停数据库/应用 → poweroff |

**站点相关配置全部集中在 `/etc/ups-orchestrator.conf`**：`NMC_IP`、`SNMP_RW_COMMUNITY`、`GPU_NODES`、`LINUX_NODES`、`CEPH_NODES`（可自动发现）、`ISOLATED_PVE`、`BMC_NODES`、`NAS_SSH_HOST`、`NVR_SHUTDOWN_CMD`、`BATCH_SIZE` 等。脚本本身可直接升级覆盖，不会丢失配置。

改配置的两种方式：直接编辑该文件，或临时用 `UPS_ORCHESTRATOR_CONF=/path/to/test.conf` 指向测试配置做演练。

> Windows 上编辑的脚本是 CRLF 换行，直接 scp 到 Linux 会报 `bad interpreter`。用 `git clone` 拉取（仓库存的是 LF），或部署后执行 `sed -i 's/\r$//' <脚本>` 转换。

## 部署步骤

### 1. NMC-G2 侧

1. 登录 Web 界面，确认 SNMP 已启用、community 改为强 community；另建一个 **RW community** 供 `snmpset` 关输出使用（不要用 `public` / `private`）。
2. 配置「停电关机」策略：低于电池容量 **30%** 时执行「UPS 关闭」，作为编排失败时的兜底（详见「断电终态与电池保护」）。
3. 确认「电池恢复后自动开机输出」已开启——UPS 关输出后来电必须自动恢复。
4. 探测 RFC1628 控制组是否可写：`snmpset -v2c -c <RW社区> <NMC_IP> .1.3.6.1.2.1.33.1.8.1.0 i 1`；若失败，把配置文件的 `UPS_OUTPUT_OFF` 改为 `0`，改用 Web「关机排程」。
5. 记录 NMC-G2 的 IP（填入 `/etc/ups-orchestrator.conf` 的 `NMC_IP`，以及 `/etc/nut/ups.conf` 的 `port`）。
6. **配置网络唤醒（WoL）**〔建议〕：设置 → 网络唤醒 → 添加 NAS 的 MAC 地址并启用；点「测试」确认能唤醒。用于补掉"NAS 被 SSH 关机后、UPS 输出未断时不自启"的盲区（详见「NMC-G2 其他可用能力」）。
7. **配置电池测试排程**〔建议〕：控制 → 电池测试排程，每月一次、非业务时段，用于持续验证电池后备时间。
8. **启用电池更换通知**〔建议〕：测量值 → 电池数据，勾选「电池更换通知」，并核对「UPS 重启阈值」与低电量 30% 策略不冲突。
9. **不要启用「代理关机顺序」**：那是 NMC 自带编排，会与 NUT 计时抢时序。

### 2. SSH 免密

在 NUT 主机上生成密钥并分发到所有节点：

```bash
ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519 -N ''
for h in srv1 srv2 pve1 pve2 pve3 pve4 pve5 pve6 pve7 <GPU节点主机名>; do
  ssh-copy-id -i /root/.ssh/id_ed25519.pub root@$h
done
```

### 3. NUT 主机

```bash
cp primary/{nut.conf,ups.conf,upsd.conf,upsd.users,upsmon.conf,upssched.conf} /etc/nut/
cp primary/upssched-cmd /usr/bin/
cp primary/ups-orchestrated-shutdown primary/ups-emergency-shutdown primary/ups-shutdown /usr/local/bin/
cp primary/ups-orchestrator.conf /etc/ups-orchestrator.conf
chmod +x /usr/bin/upssched-cmd /usr/local/bin/ups-orchestrated-shutdown \
         /usr/local/bin/ups-emergency-shutdown /usr/local/bin/ups-shutdown
chown root:root /etc/ups-orchestrator.conf && chmod 600 /etc/ups-orchestrator.conf
```

**站点配置全部在 `/etc/ups-orchestrator.conf`，不改脚本。** 至少填这四项：

```bash
NMC_IP="192.168.1.20"                  # NMC 管理 IP
SNMP_RW_COMMUNITY="强口令"              # 读写 community
GPU_NODES="gpu1 gpu2 gpu3"             # GPU/图形工作站（无则留空）
LINUX_NODES="srv1 taisan"              # 普通 Linux 服务器
```

PVE 节点默认**自动发现**（`CEPH_AUTO_DISCOVER=1`）：脚本通过 `pvecm nodes` 取节点列表，集群扩缩容无需改配置。前提是主控已对某个 PVE 节点配置 SSH 免密（脚本用 `CEPH_FLAG_NODE`，留空则取 `CEPH_NODES` 第一个，两者都空时自动发现会失败并回退）。若想固定顺序，设 `CEPH_AUTO_DISCOVER=0` 并手工填 `CEPH_NODES`。

**MON 无需手工标注**：`PROTECT_MON=1` 时脚本用 `ceph mon dump` 自动识别哪些节点带 MON，并把它们排到最后一批关。

其余按需填：`ISOLATED_PVE`（隔离内网 PVE，格式 `名称|iDRAC_IP|用户|密码`）、`NAS_SSH_HOST`、`NVR_SHUTDOWN_CMD`、`BMC_NODES`（带外开机兜底）。

主机需装 `snmp` 包提供 `snmpset`（`apt install -y snmp`）；隔离内网 PVE 需 `ipmitool`。**x86 主机**要改两项：`UPS_OUTPUT_DELAY=180`、`HOST_SHUTDOWN=1`；**树莓派**保持 `HOST_SHUTDOWN=0`。

各 PVE 节点需部署**两个**脚本：`ups-stop-guests`（只停 VM/CT，供步骤 3 调用）与 `ups-shutdown-pve`（停 OSD/mon + poweroff，供步骤 6 调用），均 `chmod +x`。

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
cp pve/ups-stop-guests pve/ups-shutdown-pve pve/wait-ceph-ready pve/post-boot-unset-flags /usr/local/bin/
chmod +x /usr/local/bin/ups-stop-guests /usr/local/bin/ups-shutdown-pve \
         /usr/local/bin/wait-ceph-ready /usr/local/bin/post-boot-unset-flags
```

`datacenter.cfg` 仍需设 `ha: shutdown_policy=freeze`——本方案虽不用 FSD，但来电自启瞬间 HA 仍可能尝试迁移，freeze 可避免：

```bash
pvesh set /cluster/options -ha.shutdown_policy freeze
```

**关键：延迟 HA 与 pve-guests，堵住"VM 抢跑"**。在每个 PVE 节点装两个 systemd drop-in：

```bash
mkdir -p /etc/systemd/system/pve-ha-lrm.service.d /etc/systemd/system/pve-guests.service.d
cp pve/ha-lrm-override.conf  /etc/systemd/system/pve-ha-lrm.service.d/override.conf
cp pve/guests-override.conf  /etc/systemd/system/pve-guests.service.d/override.conf
systemctl daemon-reload
```

两者都执行 `ExecStartPre=/usr/local/bin/wait-ceph-ready`：**Ceph 硬拦截**——阻塞等到 `ceph osd dump` 能返回（MON quorum 成立）、反序清 6 标志；**iSCSI 软等待**——尽力等 NAS 优先就绪，超时只警告，然后允许服务启动。

- **不要用 `HEALTH_OK` 作等待条件**：`pause`/`noout` 存在时 `ceph -s` 显示 `HEALTH_WARN: OSDMAP_FLAGS`，死等 HEALTH_OK 会永远等不到（标志正是脚本自己要清的）。
- **iSCSI 三层软等待**：`wait-ceph-ready` 依次检查 ① 3260 端口可达（`nc`，缺失时用 `/dev/tcp`）→ ② `iscsiadm -m session` 出现 NAS IP → ③ `pvesm status` 状态 active。端口通不代表 LUN 可用、会话建立不代表卷已激活，三层全过最理想；但**任一环超时只记警告、不阻止 VM 启动**——VM 连不上 LUN 仍能起，`iscsid` 会在 NAS 上线后自动重连会话。
- **iSCSI 前置设置**（部署时一次性做，不进脚本）：
  ```bash
  iscsiadm -m node -p <NAS_IP>:3260 --op update -n node.startup -v automatic
  systemctl enable --now iscsid
  ```
  不设 `node.startup=automatic`，重启后会话不会自动建立，软等待会白等满 120 秒——虽然不阻止启动，但拖慢了开机。
- **超时行为**：Ceph 硬等 `MAX_WAIT`（默认 600 秒），超时返回非 0 阻止 HA / pve-guests 启动（宁可 VM 不启，也不能撞 `pause`）；iSCSI 软等 `ISCSI_WAIT`（默认 120 秒），超时只警告放行。两者分开计时，iSCSI 的 120 秒叠加在 Ceph 之后仍远小于 drop-in 的 `TimeoutStartSec=660`。
- **第②类 VM 启动延迟**：节点级 `startall-onboot-delay` 当前按 180 秒（Web：节点 → System → Options → Start on boot delay，最大 300 秒），数量待补后可调整。

### 5. 普通 Linux 节点

```bash
cp secondary/ups-shutdown /usr/local/bin/
chmod +x /usr/local/bin/ups-shutdown
# 编辑脚本，把停服务列表改成实际的服务名
```

### 6. 来电恢复

正式流程无须手动干预——部署步骤 4 的两个 drop-in 会在开机时自动调用 `wait-ceph-ready`，等 Ceph 就绪并清完标志后，HA 与 `pve-guests` 才各自拉起属于他们的 VM。第③类（`onboot: 0`）无人触碰，保持停机。

**带外开机兜底〔脚本待落地〕**：若 UPS 输出未断、服务器没因 AC Recovery 自启，需由常驻树莓派在检测到 `ups.status` 从 OB 回 OL 时，对带外清单逐台执行 `chassis power on`（幂等，已开机的节点是空操作），再用 `chassis power status` 确认；随后各节点自身的 `wait-ceph-ready` 正常接管。NUT 的 `NOTIFYFLAG ONLINE SYSLOG+EXEC` 已配置，可把带外开机脚本挂到 ONLINE 通知上。隔离内网 PVE 服务器同样在此步被开机（其 iDRAC 管理口可达，是带外兑底的有效目标）。脚本待 I/O 清单与凭据补齐后编写（见「自启双保险」与待办清单）。

`post-boot-unset-flags` 保留为**手动补跑入口**（例如 drop-in 未生效时临时清标志）：

```bash
/usr/local/bin/post-boot-unset-flags
```

它等价于 `wait-ceph-ready`：Ceph 硬拦截 + 清标志 + iSCSI 软等待，**不启动任何 VM/CT**。三类 VM 的 `onboot` 按真实意图设置即可：

- ① HA 管理的 guest：`onboot` 被 HA 忽略，无需特别设置
- ② 非 HA 且要开机自启：`qm set <vmid> --onboot 1`，配 `startup: order=N,up=M`
- ③ 非 HA 且开机不启：`qm set <vmid> --onboot 0`，保持默认即可

## 关键参数

| 参数 | 位置 | 说明 |
|---|---|---|
| **所有以下参数均在 `/etc/ups-orchestrator.conf`** | — | 脚本本身不含站点信息，改机房只改此文件 |
| `CEPH_AUTO_DISCOVER=1` | 配置文件 | 1=用 `pvecm nodes` 自动发现 PVE 节点（推荐）；0=用手工 `CEPH_NODES` |
| `ISOLATED_PVE` | 配置文件 | 隔离内网 PVE：`名称\|iDRAC_IP\|用户\|密码`，走 `chassis power soft` |
| `NAS_SSH_HOST` | 配置文件 | QNAP NAS 的 SSH 主机；留空则跳过 NAS 关机 |
| `NVR_SHUTDOWN_CMD` | 配置文件 | NVR 关机命令/URL；留空则跳过（硬断有损坏录像盘风险） |
| `BMC_NODES` | 配置文件 | 带外开机兜底清单：`名称\|BMC_IP\|用户\|密码`；留空则仅靠 AC Recovery |
| `orchestrate 300` | `upssched.conf` | 断电多久开始关机。**必须小于 UPS 在该负载下的续航减去整个关机流程耗时**。当前保持 **300 秒**（用户要求的业务容忍时间）；功率数据未经实测，**待实测满载后备时间后再决定是否调小**（详见「电池续航预算」） |
| `emergency 30` | `upssched.conf` | 电池低电量兜底，一般 30 秒够 |
| `WAIT_ROUNDS=24` × `WAIT_INTERVAL=5` | 编排脚本 | 单节点最长等待 120 秒。VM 多时可加大，但会拉长总时长 |
| `GPU_NODES` | 编排脚本顶部 | 3 台 GPU 服务器主机名，待补；留空则跳过该步 |
| `CEPH_NODES` | 编排脚本顶部 | PVE 节点，**当前 7 台（R4900 G3×2 + R740×4 + SR650）** |
| `CEPH_FLAG_NODE` | 编排脚本顶部 | 执行 ceph 命令的节点，须是带 MON、且在最后一批关闭的那台 |
| `LINUX_NODES` | 编排脚本顶部 | 普通 Linux 节点，按实际主机名改 |
| `BATCH_SIZE=3` | 编排脚本顶部 | 关 PVE 时每批并发台数。**6 节点用 3**（两批关完，压住耗时）；**3 节点设 1**（退回串行） |
| `BATCH_SETTLE=20` | 编排脚本顶部 | 批次间停顿秒数，等上一批真正下线再打下一批 |
| `WAIT_STORAGE_TIMEOUT=600` | `pve/wait-ceph-ready` | **Ceph 硬等待**预算（兼容旧名 `WAIT_CEPH_TIMEOUT`）；超时返回非 0，阻止 HA / pve-guests 拉起 VM |
| `ISCSI_WAIT=120` | `pve/wait-ceph-ready` | **iSCSI 软等待**上限；超时只记警告、不阻止 VM 启动（iscsid 会自动重连 LUN） |
| `ISCSI_NAS_IP` / `ISCSI_STORAGE` | `pve/wait-ceph-ready` | iSCSI 探测参数：NAS IP 与 pvesm 存储 ID。**留空即跳过 iSCSI 等待**；模型与供电待确认后填 |
| `startall-onboot-delay=180` | 各 PVE 节点 System → Options | 第②类 VM（非 HA + onboot=1）串行启动延迟，最大 300 秒；**数量待补，会变** |
| `HOST_SHUTDOWN=1` | 两个关机脚本顶部 | x86 主机最后关机；**树莓派改 0**，主机不执行 poweroff。带外兜底方案下必须是 0 |
| `CANCEL_FILE=/run/nut/cancel` | `ups-orchestrated-shutdown` 顶部 | 运维取消开关：提交点前 touch 此文件即安全退出；提交点后被忽略 |
| `SHUTDOWN_TIMEOUT=180` | `pve/ups-stop-guests` 顶部 | 单 VM/CT 优雅关机（ACPI）超时；超时后 `qm stop` 强制并告警。按最慢的数据库 shutdown 设定 |
| `BMC_NODES` / `BMC_IP` / `BMC_USER` / `BMC_PASS`〔待落地〕 | 带外开机脚本（主控树莓派） | 需要带外兜底的节点及其 BMC/iDRAC 地址凭据；不联网服务器也在其中（iDRAC 管理口可达，已澄清为隔离内网 PVE 单节点）。待补清单后编写 |
| `UPS_OUTPUT_OFF=1` | 两个关机脚本顶部 | 1=关完服务器后主动关 UPS 总输出（含网络设备）；0=留给 NMC 低电量策略 |
| `NMC_IP` / `SNMP_RW_COMMUNITY` | 两个关机脚本顶部 | NMC 管理 IP 与读写 community；只读 community 无法关输出 |
| `UPS_OUTPUT_DELAY=10/30` | 编排/紧急脚本顶部 | 关输出延时。树莓派 10 秒；**x86 主机改 180**（大于 poweroff 耗时）；紧急路径 30 秒 |
| 电池容量阈值 30% | NMC-G2「停电关机」 | 编排失败时的兜底，低于此值关 UPS 输出，避免深度放电 |
| UPS 关输出延迟 120 秒 | NMC-G2「停电关机」 | 阈值触发到真正关输出的缓冲，默认 120 秒 |

## 状态面板与演练（dashboard/）

树莓派常驻在线，顺带托管一个只读状态面板，手机打开即可看到关机进度。

### 架构：写者与读者分离

| 角色 | 是谁 | 做什么 |
|---|---|---|
| **唯一写者** | `ups-orchestrated-shutdown` | 每执行一步，原子写入 `/run/ups-state.json` |
| **唯一读者** | `dashboard/ups-dashboard.py` | 只读该文件，SSE 推给浏览器 |

**关键约束：面板绝不主动 SSH / ping 任何节点。** 原因有二：断电时网络正在断，探测只会狂超时；而且会与编排争抢免密连接、拖慢关机。面板只呈现编排已经知道的事实。

`/run` 是 tmpfs，不磨损 SD 卡；UPS 关输出后树莓派断电、页面自然断线——这本身说明流程走完了。来电后树莓派自启，面板恢复并加载历史，可回看整个过程。

### 页面内容

- **UPS 实时指标**：状态、电量、剩余续航、负载（只读本机 `upsc`，零额外开销）
- **步骤卡片**：按"可回滚区 / 不可回滚区 / 收尾"分组，逐项点亮，显示每步耗时
- **横幅提示**：越过提交点、中途来电、演练模式
- **历史记录**：最近 20 次运行可回看

### 演练模式：验证流程而不真关机

**取消按钮已取消**——真断电时人不在现场，且提交点后禁止中止，留按钮只会误导。**改为只读 + 演练**。

演练的核心是**把"执行动作"和"判断逻辑"分开**：

| 类型 | 例子 | 演练时 |
|---|---|---|
| 动作类 | SSH 关机、`ipmitool power soft`、`snmpset` 关输出、`ceph osd set` | **只打印，不执行** |
| 判断/等待类 | `ping`、`upsc`、`pvecm nodes`、`ceph mon dump` | **照常执行**，这正是要验证的 |

用法：

```bash
sudo UPS_DRYRUN=1 /usr/local/bin/ups-orchestrated-shutdown
```

**等待时长会自我校准**：每次真实运行把各步实际耗时记进 `/var/lib/ups-dashboard/timings.json`（保留最近 5 次的滑动平均）；演练时优先用学到的均值代替固定超时。所以**第一次演练只是跑通，之后会越来越贴近真实节奏**。演练自身的耗时不会污染这份数据。

> ⚠️ 演练模式**绝不**发送 `snmpset`——一旦发出会真把 UPS 输出关掉。代码里已在演练分支直接跳过。

### 部署

```bash
# 依赖
apt install -y python3-flask

# 面板
mkdir -p /opt/ups-dashboard /var/lib/ups-dashboard/history
cp dashboard/ups-dashboard.py dashboard/index.html /opt/ups-dashboard/
chmod +x /opt/ups-dashboard/ups-dashboard.py

# 状态上报模块
cp primary/ups-state.sh /usr/local/bin/
chmod +x /usr/local/bin/ups-state.sh
```

systemd 服务 `/etc/systemd/system/ups-dashboard.service`：

```ini
[Unit]
Description=UPS Shutdown Dashboard
After=network-online.target nut-server.service

[Service]
Type=simple
WorkingDirectory=/opt/ups-dashboard
Environment=UPS_NAME=c10ks@localhost
ExecStart=/usr/bin/python3 /opt/ups-dashboard/ups-dashboard.py
Restart=always
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
```

```bash
systemctl daemon-reload && systemctl enable --now ups-dashboard
# 浏览器访问 http://<树莓派IP>:8080
```

**安全**：默认无鉴权，仅限内网。需要简单保护时创建 `/etc/ups-dashboard.token`，访问需带 `?t=<token>`：

```bash
head -c 24 /dev/urandom | base64 > /etc/ups-dashboard.token
chmod 600 /etc/ups-dashboard.token
```

> 面板只读，不提供任何改状态的能力，即使暴露也无关机风险；但仍不建议暴露到公网。

## 验证清单

1. `upsc c10ks@localhost` 能读到 `ups.status: OL`、`battery.charge`。
2. SSH 免密：主机 `ssh root@pve1 hostname` 无密码返回。
3. 确认主机不在 Ceph 集群里。
4. 确认 PVE `ha.shutdown_policy=freeze` 已生效。
5. 拔 UPS 市电输入实测，观察日志 `/var/log/ups-shutdown.log`：顺序是否为 GPU → 普通节点 → 停 VM/CT → `ceph -s` → 设 6 标志 → 逐节点关 PVE（先无 MON）。
6. 恢复市电后确认 `ceph -s` 回到 HEALTH_OK，6 个标志（含 pause）已清除；若 pause 未清，VM 启动会卡住。
7. 有带外管理的节点（含隔离内网 PVE 服务器）配置 IPMI/iDRAC 凭据并实测 `chassis power on/soft/status` 可用（见「自启双保险」与「隔离内网 PVE 服务器」）；另实测该 PVE：发 `chassis power soft` 后其 VM 是否被 PVE 按 `startup: order` 反序优雅停完、`power status` 最终变 off，开机后 VM 是否按 `onboot` 自行拉起；x86 主机与其余节点 BIOS 开 AC Recovery = Power On（树莓派主机无需此步，改为确认 `HOST_SHUTDOWN=0`）。PVE VM 按三类配置核对：①HA guest 交给 HA（忽略 onboot）；②非 HA 要自启设 `onboot: 1`；③非 HA 不启设 `onboot: 0`，脚本绝不误启。
7a. 每个 PVE 节点确认两个 drop-in 已就位（`systemctl cat pve-ha-lrm.service | grep ExecStartPre`、`systemctl cat pve-guests.service | grep ExecStartPre` 均显示 `wait-ceph-ready`）；`startall-onboot-delay=180` 已设（第②类数量待补后可调整）。
7b. iSCSI（QNAP 信息补齐后）：`iscsiadm -m session | grep <NAS_IP>` 能在开机后自动出现；`pvesm status <storage>` 为 active；日志出现“iSCSI 存储已就绪”。若 NAS 尚未起来，日志应为“超时…仍放行 guest 启动”，且 VM 照常启动、NAS 上线后 LUN 自动重连——这才是软等待的预期行为，不是故障。
7c. 带外兜底：树莓派上 `ipmitool -I lanplus -H <BMC_IP> -U <user> -P <pass> chassis power status` 能读到关机态；`chassis power on` 后节点能起来。模拟"UPS 输出未断"场景（不关输出、手动关一台节点、恢复市电），确认主控能发带外开机把该节点拉起。
7d. **提交点行为**：分别模拟两种情况——①停 VM 之前恢复市电，确认日志出现"提交点前复查…安全中止"且不再继续；②设完 6 标志后强制让 `ups.status` 变 OL（可临时改脚本插桩），确认日志出现"已越过不可逆提交点，继续关到底"且**流程不中断**，最终 PVE 全部关闭。
7e. **取消开关**：编排运行到步骤 1 时 `touch /run/nut/cancel`，确认下一步前日志出现"检测到取消标志…取消关机编排"并退出；`rm -f /run/nut/cancel` 后再次触发验证不受影响。
7f. **VM 优雅关机**：`pve/ups-stop-guests` 执行后，日志应为"请求 VM N 优雅关机（ACPI）"；若某数据库 VM 落在 180 秒内正常关机则**不应**出现"强制停止"告警；若出现告警，需检查该 VM 的 systemd 是否能响应 SIGTERM 并在超时内完成。
7g. **NMC 网络唤醒（WoL）**：① 在「设置 → 网络唤醒」录入 NAS 的 MAC 并启用；② 点「测试」按钮，确认 NAS 能被唤醒（验证 MAC 填对）；③ **关键**：把 NAS 手动关机后**拔市电模拟闪断**（UPS 输出不断），10 秒后恢复市电，观察 NAS 是否被自动唤醒——手册未明确"输出未断"时是否发 WoL 包，这一步决定它能否替代树莓派发 WoL。结果无论成败都记下来。
7h. **电池测试排程**：NMC「控制 → 电池测试排程」新建一条月度计划，手动触发一次，确认「测量值 → 电池健康」状态变为"通过"；若为"警告/失败"，说明电池已衰减，**必须重新核算续航，不能沿用 300 秒计时**。
8. NMC-G2 Web 确认「停电关机」阈值 30% 与「电池恢复后自动开机输出」已配置；`snmpset` 探测 RFC1628 控制组可写。
9. 实测：拔市电后观察日志出现“已预约 N 秒后关闭 UPS 输出”，到点后网络设备与树莓派断电；恢复市电确认全部自启，PVE 清标志。

## 已知风险

- **续航与容量数据未经验证**：机房功率清单中约 63% 为估算值，第 3 台 GPU 服务器（在采购中）尚未计入；若其为双卡/四卡机型，现有 10 kVA 的 C10KS 可能不足以承载。`orchestrate 300` 与 `SHUTDOWN_TIMEOUT` 当前未按实测调整，**须待实地测试满载后备时间与关机流程耗时后再定**，否则存在"电池先见底、关机半途硬断"的风险。
- **VM 关机未实现跨节点分层**：`ups-stop-guests` 按节点内 vmid 顺序停，不能保证"所有程序 VM 先于所有数据库 VM"。数据库 VM 与程序 VM 同节点时可能顺序颠倒，应用可能先于数据库退出而报错。待提供 VM 清单后把编排改为跨节点统一调度。
- **强制停止会伤数据**：`ups-stop-guests` 对超出 `SHUTDOWN_TIMEOUT`（默认 180 秒）仍未关机的 VM 执行 `qm stop` 强制停止，日志会告警。数据库 VM 应确保其 systemd 能响应 ACPI 并在 180 秒内完成 clean shutdown，否则会被硬停。
- **取消开关只对提交点前有效**：`/run/nut/cancel` 在开始停主集群 VM 后不再生效，这是有意设计。若测试后忘删，下次断电会被拦下——`/run` 重启清空，但短期内重复测试需手动 `rm`。
- **SSH 链路依赖网络**：断电后若交换机先掉电，编排会失败。网关/交换机必须接 UPS。
- **标志残留**：若某节点关机失败或编排中断，`noout` 等标志会一直留着，来电后需手动 `unset`（`wait-ceph-ready` / `post-boot-unset-flags` 幂等，可重复执行）。**`pause` 未清会导致所有 VM IO 冻结**，开机拦截必须可靠。
- **pause 时序**：`pause` 只能在 VM/CT 全部停止后设置；若 VM 仍在运行就设，VM 会立即卡死。编排已把「停 VM」放在「设标志」之前，不要手工调整顺序。
- **HA 抢跑**：HA manager 不感知 Ceph 状态，`shutdown_policy=freeze` 也不管来电启动时机；guest 启动失败后 HA 不重试、不迁移，直接进 error 需人工处理。两个 drop-in 是唯一拦截手段，漏装任一节点都有风险。
- **iSCSI 无需硬拦截**：VM 连不上 LUN 仍能启动，`iscsid` 会在 NAS 上线后自动重连会话——这与 Ceph 的 `pause` 冻结 IO 有本质区别。`wait-ceph-ready` 对 iSCSI 只做软等待（让 NAS 优先就绪），超时只警告放行，不会因 NAS 故障拖垮整机启动。填 `ISCSI_NAS_IP` 才有等待窗口，另需确认 `node.startup=automatic`，否则重启后无会话、软等待白等满 120 秒。
- **Ceph 未就绪时拒绝启 VM**：`wait-ceph-ready` 超时返回非 0 会阻止 HA / pve-guests 启动，VM 保持停机；修复 Ceph 后需重启服务或节点恢复，属有意设计（宁可不启，不可撞 `pause`）。
- **第②类 VM 数量变化**：`startall-onboot-delay` 当前按 180 秒保守值；数量增加后要相应加大（最大 300 秒），否则后面的 VM 可能被 PVE 判为 skipped 且不再重试。
- **MON 节点顺序**：必须先关无 MON 节点、最后关有 MON 节点；来电时反过来先开 MON 节点。顺序错了会反复丢 quorum。
- **总时长比 FSD 长**：逐节点等待会拉长关机过程，务必核算 UPS 续航余量。
- **主机非 Ceph 成员是硬要求**：若主机也是 Ceph 节点，设标志后它自己会先失去 quorum，编排无法完成。
- **RW community 安全**：`snmpset` 需要读写 community，仅限内网，勿用默认值；NMC 管理口不应暴露到公网。
- **x86 主机关输出延时**：`UPS_OUTPUT_DELAY` 必须大于主机 poweroff 耗时，否则主机会在关机中途被硬断电。
- **RFC1628 控制组兼容性**：若 NMC-G2 不支持写对象，主动关输出会失败（日志有警告），退回 Web 关机排程 + 低电量兜底。
- **延时窗口内来电**：`upsShutdownAfterDelay` 倒计时期间若市电恢复，NMC 未必取消倒计时；最坏情况是输出短暂关闭后由 `upsStartupAfterDelay` 立即恢复，设备重启一次但无害。若要主动取消：`snmpset -v2c -c <RW社区> <NMC_IP> .1.3.6.1.2.1.33.1.8.2.0 i -1`。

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
apt install -y nut nut-server nut-client snmp
```

`snmp-ups` 驱动包含在 `nut-server` 里，不用装 `snmpd` 守护进程（只是 SNMP 客户端）；但要装 `snmp` 包提供 `snmpset` 命令行工具，供编排末尾关 UPS 输出用。验证驱动存在：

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
for h in srv1 srv2 pve1 pve2 pve3 pve4 pve5 pve6 <GPU节点主机名>; do
  ssh-copy-id -i /root/.ssh/id_ed25519.pub root@$h
done
ssh root@pve1 hostname            # 逐个验证无密码返回主机名
```

### A7. 部署关机脚本与配置（树莓派关键改动）

```bash
cp /tmp/nut-primary/upssched-cmd              /usr/bin/
cp /tmp/nut-primary/ups-orchestrated-shutdown /usr/local/bin/
cp /tmp/nut-primary/ups-emergency-shutdown    /usr/local/bin/
cp /tmp/nut-primary/ups-shutdown              /usr/local/bin/
cp /tmp/nut-primary/ups-orchestrator.conf     /etc/ups-orchestrator.conf
chmod +x /usr/bin/upssched-cmd /usr/local/bin/ups-*
chown root:root /etc/ups-orchestrator.conf && chmod 600 /etc/ups-orchestrator.conf
```

**不再编辑脚本**——只需编辑配置文件 `nano /etc/ups-orchestrator.conf`，树莓派上的关键项：

```bash
HOST_SHUTDOWN=0                       # 树莓派必须为 0（不执行 poweroff）
UPS_OUTPUT_DELAY=10                   # 树莓派 10 秒即可
NMC_IP="192.168.1.20"                 # NMC-G2 管理 IP
SNMP_RW_COMMUNITY="<RW社区>"          # 读写 community
GPU_NODES="gpu1 gpu2 gpu3"            # GPU/图形工作站主机名
LINUX_NODES="srv1 taisan"             # 普通 Linux 服务器
CEPH_AUTO_DISCOVER=1                  # PVE 节点自动发现（推荐）
PROTECT_MON=1                         # MON 节点自动排到最后一批
BATCH_SIZE=3                          # 每批并发台数（3 节点集群设 1）
```

节点名按实际改。CRLF 转换：

```bash
sed -i 's/\r$//' /usr/bin/upssched-cmd /usr/local/bin/ups-* /etc/ups-orchestrator.conf
```

**`HOST_SHUTDOWN` 留成 1 的后果**：树莓派执行 `poweroff` 后不会自启，整套自动化在来电后失效。

**演练技巧**：不想影响正式配置时，可 `UPS_ORCHESTRATOR_CONF=/tmp/test.conf /usr/local/bin/ups-orchestrated-shutdown`，用测试配置跑一遍。

### A8. 各节点脚本

在**各节点**上做（树莓派只是通过 SSH 调用）：

- PVE 节点：`pve/ups-stop-guests`（停 VM/CT）、`pve/ups-shutdown-pve`（停 OSD/mon + poweroff）、`pve/wait-ceph-ready`（等 Ceph + 清标志）、`pve/post-boot-unset-flags`（手动补跑入口）**四个脚本**都放到 `/usr/local/bin/`，`chmod +x`；再装两个 systemd drop-in（`ha-lrm-override.conf`、`guests-override.conf`）并 `systemctl daemon-reload`；确认 `pvesh set /cluster/options -ha.shutdown_policy freeze`
- 普通节点：`secondary/ups-shutdown` → `/usr/local/bin/`，`chmod +x`，编辑里面的服务列表
- GPU 节点：`secondary/ups-shutdown` → `/usr/local/bin/`，`chmod +x`，无需改服务列表（直接 poweroff）

### A9. 重启服务并实测

```bash
systemctl restart nut-server nut-monitor
systemctl status nut-monitor | head
```

验证顺序（别一上来就拔市电）：

1. `upsc c10ks@localhost ups.status` → `OL`
2. 拔 UPS 市电输入，观察定时器（可 `upsschedctl -l` 查看）
3. `tail -f /var/log/ups-shutdown.log`，看顺序是否为 GPU → 普通节点 → 停 VM/CT → 验证 ceph → 设 6 标志 → 逐节点关 PVE
4. 确认日志出现“已预约 10 秒后关闭 UPS 输出”，到点后网络设备与树莓派断电
5. 恢复市电，确认节点自启回来，观察 `wait-ceph-ready` 清标志日志，再确认三类 VM 各自按预期（HA 拉起 / onboot=1 自启 / onboot=0 保持停机）

### A10. 树莓派特有注意事项

- **无板载 RTC**：长时间断电后来电时间会短暂不准，NTP 联网后自动校正；要精确日志可加 DS3231 RTC 模块。
- **SD 卡写入**：NUT 日志持续写盘，建议高耐久卡或把 `/var/log` 挂 tmpfs。
- **供电**：USB-C 电源适配器质量要好，确保电池耗尽再恢复时输出稳定。
- **网络**：只用有线；WiFi 依赖 AP，AP 重启期间 NUT 会失联。
