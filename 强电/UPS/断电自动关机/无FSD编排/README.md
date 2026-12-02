# UPS 断电有序关机方案（无 FSD 编排版）

适用于：**Ceph 集群 + Proxmox VE + 若干普通 Linux 物理机**，山特 C10KS + NMC-G2。

## 为什么不用 FSD

FSD（Forced Shutdown）是 NUT 的广播式强制关机：主机 `upsmon -c fsd` 后，所有从机几乎同时收到信号、各自执行 `SHUTDOWNCMD`。对 Ceph 集群有两个问题：

1. 多个 mon 无序掉线，3 节点剩 1 个时 quorum 丢失，仍在运行的 VM 的 IO 会 hang；
2. OSD 掉线被标记 out，触发 PG 重映射和数据迁移，来电后要花很久恢复，甚至需要人工介入。

靠 `DELAY` 错峰是被动补丁。本方案让 NUT **只负责感知和通知**，关机顺序由一个编排脚本控制：在还有 quorum 时先设好 Ceph 维护标志，再逐节点停机。

## 拓扑与角色

```
NMC-G2 (SNMP) ──> NUT 主机（独立 Linux 物理机，非 Ceph 成员）
                        │
                        │ SSH 免密，按序调用
          ┌─────────────┼─────────────┐
          v             v             v
   普通 Linux 节点   PVE 节点 1/2/3   （主机最后自关）
   (srv1, srv2)     (Ceph mon+OSD)
```

- **NUT 主机**：必须是一台**非 Ceph 成员的独立 Linux 物理机**，全程在线、最后关机。它读 NMC-G2 的 SNMP 状态，断电超时后执行编排脚本。
- **普通 Linux 节点**：不跑 NUT，只需 SSH 免密 + `secondary/ups-shutdown` 脚本。
- **PVE 节点**：不跑 NUT，只需 SSH 免密 + `pve/ups-shutdown-pve` 脚本。
- **前提**：SSH 免密要从主机 root 配到所有节点 root；网关和交换机必须接 UPS，否则编排链路会断。

## 关键顺序（务必理解）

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

3 节点 Ceph 关掉第 1 台后剩 2 个 mon（quorum 成立），关掉第 2 台后只剩 1 个（quorum 丢失）。**所以所有需要 quorum 的操作（设标志）必须在还剩 2 个 mon 时完成**——这就是步骤 ① 放在最前面的原因。

`noout` 阻止 OSD 下线被标记 out，从而不触发 PG 重映射；`norecover`/`norebalance`/`nobackfill` 阻止后台数据搬运；`nodown` 阻止心跳丢失触发 down 标记。

## 文件说明

| 文件 | 部署到 | 作用 |
|---|---|---|
| `primary/upssched.conf` | NUT 主机 `/etc/nut/` | ONBATT 启动 300 秒计时，LOWBATT 启动 30 秒紧急计时 |
| `primary/upssched-cmd` | NUT 主机 `/usr/bin/` | 计时到点触发编排脚本 |
| `primary/ups-orchestrated-shutdown` | NUT 主机 `/usr/local/bin/` | 主编排脚本：设标志 → 关普通节点 → 逐节点关 PVE → 自关 |
| `primary/ups-emergency-shutdown` | NUT 主机 `/usr/local/bin/` | 低电量紧急路径：跳过优雅停机，直接逐节点 poweroff |
| `pve/ups-shutdown-pve` | 各 PVE 节点 `/usr/local/bin/` | 停 VM/CT → 停 OSD → 停 mon/MGR → poweroff |
| `pve/post-boot-unset-flags` | 任一 PVE 节点 `/usr/local/bin/` | 来电后清除 Ceph 维护标志 |
| `secondary/ups-shutdown` | 普通 Linux 节点 `/usr/local/bin/` | 停数据库/应用 → poweroff |

NUT 主机的 `ups.conf`、`nut.conf`、`upsd.conf`、`upsd.users`、`upsmon.conf` **复用主方案 `../primary/` 下的文件**，只需把 `upsmon.conf` 的 `NOTIFYCMD` 指向本方案的 `upssched-cmd`。

## 部署步骤

> Windows 上编辑的脚本是 CRLF 换行，直接 scp 到 Linux 会报 `bad interpreter`。用 `git clone` 拉取（仓库存的是 LF），或部署后执行 `sed -i 's/\r$//' <脚本>` 转换。

### 1. SSH 免密

在 NUT 主机上生成密钥并分发到所有节点：

```bash
ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519 -N ''
for h in srv1 srv2 pve1 pve2 pve3; do
  ssh-copy-id -i /root/.ssh/id_ed25519.pub root@$h
done
```

### 2. NUT 主机

复用 `../primary/` 的配置，确认 `upsmon.conf` 中：

```
MONITOR c10ks@localhost 1 upsmon <强密码> primary
NOTIFYFLAG ONLINE SYSLOG+EXEC
NOTIFYFLAG ONBATT SYSLOG+EXEC
NOTIFYFLAG LOWBATT SYSLOG+EXEC
NOTIFYCMD /usr/bin/upssched
SHUTDOWNCMD "/usr/local/bin/ups-shutdown"
```

从 `../primary/ups.conf` 的 `snmp-ups` 配置读 NMC-G2，先 `upsc c10ks@localhost` 验证能读到 `ups.status: OL`。

把本方案文件复制到位：

```bash
cp primary/upssched.conf       /etc/nut/upssched.conf
cp primary/upssched-cmd        /usr/bin/upssched-cmd
cp primary/ups-orchestrated-shutdown  /usr/local/bin/
cp primary/ups-emergency-shutdown     /usr/local/bin/
chmod +x /usr/bin/upssched-cmd /usr/local/bin/ups-orchestrated-shutdown /usr/local/bin/ups-emergency-shutdown
systemctl restart nut-server nut-client
```

按实际节点名修改 `ups-orchestrated-shutdown` 顶部的 `CEPH_NODES` 和 `LINUX_NODES`。

### 3. PVE 节点

```bash
cp pve/ups-shutdown-pve /usr/local/bin/
chmod +x /usr/local/bin/ups-shutdown-pve
```

`datacenter.cfg` 仍需设 `ha: shutdown_policy=freeze`——本方案虽然不用 FSD，但来电自启瞬间 HA 仍可能尝试迁移，freeze 可以避免。

### 4. 普通 Linux 节点

```bash
cp secondary/ups-shutdown /usr/local/bin/
chmod +x /usr/local/bin/ups-shutdown
# 编辑脚本，把停服务列表改成实际的服务名
```

### 5. 来电恢复

在任一 PVE 节点上，等 `ceph -s` 显示 HEALTH_OK 后执行：

```bash
/usr/local/bin/post-boot-unset-flags
```

也可做成 systemd oneshot 服务开机自启（脚本内已等待 quorum 健康）。

## 参数调整

| 参数 | 位置 | 说明 |
|---|---|---|
| `orchestrate 300` | `upssched.conf` | 断电多久开始关机。**必须小于 UPS 在该负载下的续航减去整个关机流程耗时**。10 kVA 满载可能只有 5～10 分钟，若节点多、逐个等待慢，建议改 180 秒 |
| `emergency 30` | `upssched.conf` | 电池低电量兜底，一般 30 秒够 |
| `ping 等待 24×5=120秒` | 编排脚本 | 单节点最长等待时间。实际 VM 多时可加大，但会拉长总时长 |
| `CEPH_NODES` / `LINUX_NODES` | 编排脚本顶部 | 按实际主机名改 |

## 验证清单

1. `upsc c10ks@localhost` 能读到 `ups.status: OL`、`battery.charge`。
2. SSH 免密：主机 `ssh root@pve1 hostname` 无密码返回。
3. **不要把主机加入 Ceph**——否则编排脚本执行时主机自己会失去 quorum。
4. 拔 UPS 市电输入实测，观察日志 `/var/log/ups-shutdown.log`：标志是否设置成功、节点是否按序下线。
5. 恢复市电后确认 `ceph -s` 回到 HEALTH_OK，标志已清除。
6. 所有节点 BIOS 开 AC Recovery = Power On；PVE VM 设 `--onboot 1`。

## 已知风险

- **SSH 链路依赖网络**：断电后若交换机先掉电，编排会失败。网关/交换机必须接 UPS。
- **标志残留**：若某节点关机失败或编排中断，`noout` 等标志会一直留着，来电后需手动 `unset`（`post-boot-unset-flags` 可重复执行，幂等）。
- **总时长比 FSD 长**：逐节点等待会拉长关机过程，务必核算 UPS 续航余量。
- **主机非 Ceph 成员是硬要求**：若主机也是 Ceph 节点，设标志后它自己会先失去 quorum，编排无法完成。
