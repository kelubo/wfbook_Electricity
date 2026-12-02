# UPS 断电自动关机方案（山特 C10KS + NMC-G2）

一拖多：一台 Linux 物理机作 NUT 主机轮询 UPS 的 NMC-G2（SNMP），其余 Linux 物理机与 Proxmox 集群节点作从机。市电中断后启动计时器，倒计时内来电则取消，到点仍未来电则触发关机。

## 两套方案，按环境选择

| 方案 | 目录 | 触发方式 | 适用 |
|---|---|---|---|
| **FSD 群发版**（本文档） | `primary/`、`secondary/`、`pve/`、`common/` | 主机 `upsmon -c fsd` 广播，从机各自关机，靠 `DELAY` 错峰 | 无 Ceph 或 Ceph 节点少；拓扑简单 |
| **无 FSD 编排版** | `无FSD编排/` | NUT 只通知，主机 SSH 逐节点编排，先设 Ceph 维护标志再有序停机 | 有 Ceph 集群，需避免 quorum 丢失触发数据迁移 |

**若有 Ceph 集群，优先用 `无FSD编排/`**：FSD 群发会让多个 mon 无序掉线，3 节点剩 1 个时 quorum 丢失，IO 会 hang；OSD 掉线还会触发 PG 重映射。编排版在还有 quorum 时先设 `noout` 等维护标志，再逐节点停机，从根源避开这两个问题。以下为 FSD 群发版的说明。

## 拓扑与角色

```
市电 → 山特 C10KS（内置 NMC-G2，SNMP v2c / RFC1628 MIB）
              │ SNMP/UDP 161
        NUT 主机（一台 Linux 物理机，netserver）
              │ NUT 协议 / UDP 3493
    ┌─────────┼──────────┐
 Linux 物理机  Linux 物理机  Proxmox 集群各节点
  (netclient)  (netclient)   (netclient + HA 处理)
```

- 网关、交换机等网络设备也须接 UPS，否则从机收不到 FSD。
- NMC-G2 支持 SNMP v1/v2c/v3、RFC1628 标准 MIB 与 EPPC MIB；默认 Web 账号 admin/admin，SNMP 默认 community public。

## 文件说明

| 路径 | 用途 |
|---|---|
| `primary/` | NUT 主机配置（连 NMC-G2 的 SNMP） |
| `secondary/` | 普通 Linux 物理机从机配置 |
| `pve/` | Proxmox VE 节点从机配置（含关机脚本与错峰延时） |
| `common/ups-shutdown` | 通用优雅关机脚本模板（停服务 → 停机） |

说明：错峰关机由 `pve/ups-shutdown-pve` 中的 `DELAY` 实现（node1=0、node2=30、node3=60 秒）。从机是由主机发出的 FSD 直接触发 `SHUTDOWNCMD` 的，因此不应再在从机上依赖本地 `upssched` 计时器。

所有示例中的占位符（`<NMC_IP>`、`<主机IP>`、`<强密码>`、`<vmid>`）部署前必须替换。

## 部署顺序

### 1. NMC-G2 侧
1. 登录 Web 界面，确认 SNMP 已启用、community 已改为非 public 的强 community（读写 community 若用于 UPS 关机命令须单独设置）。
2. 确认「电池恢复后自动开机输出」类选项已开启；把 UPS 低电量关输出的延时设得**晚于**服务器关机时间。
3. 记录 NMC-G2 的 IP（示例 `<NMC_IP>`）。

### 2. NUT 主机（一台 Linux 物理机）
1. `apt install nut nut-server nut-client snmp`（Debian/Ubuntu）或 `dnf install nut nut-client nut-server net-snmp-utils`（RHEL 系）。
2. 按 `primary/` 中的文件写入 `/etc/nut/`（RHEL 为 `/etc/ups/`）。
3. `upsd.users` 中把 `<强密码>` 换成真实密码，各从机用同一账号。
4. `systemctl restart nut-server nut-client`；`upsc c10ks@localhost` 应能读到 `ups.status: OL`、`battery.charge` 等。若读不到状态，把 `ups.conf` 的 `mibs=ietf` 改成 `mibs=eppc` 再试。
5. `upssched-cmd` 放到 `/usr/bin/` 并 `chmod +x`；`ups-shutdown` 放到 `/usr/local/bin/` 并 `chmod +x`。
6. 用 `upssched -l` 可查看当前挂起的计时器。

### 3. 普通 Linux 从机
1. `apt install nut-client`。
2. 按 `secondary/` 写入配置，`<主机IP>` 填 NUT 主机地址，`<强密码>` 与主机一致。
3. 部署 `common/ups-shutdown`（按本机实际服务修改），`systemctl restart nut-client`。
4. `upsc c10ks@<主机IP>` 验证能读到状态。

### 4. Proxmox 集群节点
1. 每个节点按 `pve/` 写入配置，`<主机IP>` 填 NUT 主机地址。
2. 关键：把数据中心 HA 关机策略设为 freeze，避免全集群同时关机时 HA 互相迁移造成死锁。在任一节点执行：
   `pvesh set /cluster/options -ha.shutdown_policy freeze`
   或直接编辑 `/etc/pve/datacenter.cfg` 加入 `ha: shutdown_policy=freeze`。来电且集群恢复后如需自动恢复迁移，可改回 `migrate`。
3. 错峰：有 Ceph 时，把 `pve/ups-shutdown-pve` 部署到 `/usr/local/bin/ups-shutdown-pve`，并将各节点的 `DELAY` 分别设为 0 / 30 / 60 秒，避免同时失去 quorum 被 fencing；无 Ceph 可全部保持 0。
4. 每台 VM 设置来电自启：`qm set <vmid> --onboot 1`。
5. BIOS 开启 AC Recovery = Power On，否则来电后主机不会自行启动。

## 关键参数说明

| 参数 | 含义 |
|---|---|
| `AT ONBATT * START-TIMER shutdown 300` | 市电中断后启动 300 秒计时器 |
| `AT ONLINE * CANCEL-TIMER shutdown` | 市电恢复则取消计时器 |
| `AT LOWBATT * START-TIMER shutdown 30` | 电池低电量兜底，30 秒后关机 |
| `HOSTSYNC 60` | 主机发 FSD 后等待从机下线的秒数 |
| `upsmon -c fsd` | 主机触发强制关机序列：先通知从机，再关自己 |
| `SHUTDOWNCMD` | 本机真正执行的关机命令 |

延时 300 秒须明显短于该负载下 UPS 的实际续航，至少留一半余量；C10KS 具体续航以实测为准。

## 验证清单

1. `upsc c10ks@localhost` 读到 `ups.status: OL`、`battery.charge`。
2. `upssched -l` 查看计时器状态。
3. 拔 UPS 市电输入实测三条路径：短时断电（来电取消计时）、长时断电（到点关机）、低电量（兜底关机）。
4. 不要在业务运行期用 `upsmon -c fsd` 直接测试——它会真的关机，请安排维护窗口。

## 注意事项

- 交换机/网关必须接 UPS，否则从机因网络中断收不到 FSD，可能各自走 LOWBATT 兜底。
- PVE 全集群同时关机时，即使 freeze 也可能出现无 quorum 分区与 fencing 告警；错峰延时是缓解手段，建议在测试集群上验证后再上生产。
- NMC-G2 若设置 SNMP v3，需同步修改 `ups.conf` 的 `snmp_version`、`secLevel`、`secName` 等参数。
