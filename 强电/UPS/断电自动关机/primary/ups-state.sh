#!/bin/bash
# ============================================================
# UPS 编排状态上报模块
# ------------------------------------------------------------
# 由 ups-orchestrated-shutdown / ups-emergency-shutdown `source` 引入。
# 编排脚本是唯一写者；Web 面板是唯一读者。二者通过 /run/ups-state.json 解耦。
#
# 特点：
#   - 原子写入（先写 .tmp 再 mv），Web 不会读到半个 JSON
#   - 写在 tmpfs（/run），不磨损 SD 卡
#   - 任何失败都不影响主流程（return 0），状态面板是"锦上添花"
# ============================================================

STATE_FILE="${STATE_FILE:-/run/ups-state.json}"
STATE_HISTORY_DIR="${STATE_HISTORY_DIR:-/var/lib/ups-dashboard/history}"
STATE_MAX_HISTORY="${STATE_MAX_HISTORY:-20}"
# 从历史真实运行中学到的各步骤耗时（秒）；演练时用来替代固定超时
STATE_TIMING_FILE="${STATE_TIMING_FILE:-/var/lib/ups-dashboard/timings.json}"

# 步骤级计时：记录每个步骤实际耗时，供下次演练回放
STATE_STEP_START=""

# 步骤定义：id|标题|所属分组
# 分组用于面板分组显示：pre=可回滚区 commit=不可回滚区 post=收尾
UPS_STEPS=(
  "gpu|关闭 GPU / 图形工作站|pre"
  "linux|关闭普通 Linux 服务器|pre"
  "isolated|隔离内网 PVE（iDRAC 软关）|pre"
  "guests|停止主集群 VM / CT|commit"
  "nas|关闭 QNAP NAS|commit"
  "verify|验证 ceph -s|commit"
  "flags|设置 6 个 Ceph 标志|commit"
  "pve|关闭 PVE 节点（MON 最后）|commit"
  "nvr|NVR 优雅关机|commit"
  "ups|关闭 UPS 总输出|post"
  "host|主机收尾|post"
)

# 当前运行标识（每次编排开始生成，用于历史归档）
UPS_RUN_ID=""

# 内部：JSON 字符串转义（只处理必要的几个字符）
_json_esc(){
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

# 初始化一次运行：清空步骤状态，记录开始时间
# 用法：state_init [模式]   模式 = shutdown | drill | emergency
state_init(){
  local mode="${1:-shutdown}"
  UPS_RUN_ID=$(date '+%Y%m%d-%H%M%S')
  local now; now=$(date '+%Y-%m-%dT%H:%M:%S%z')
  local tmp="${STATE_FILE}.tmp.$$"

  {
    printf '{'
    printf '"run_id":"%s",' "$UPS_RUN_ID"
    printf '"mode":"%s",' "$(_json_esc "$mode")"
    printf '"state":"running",'
    printf '"started_at":"%s",' "$now"
    printf '"updated_at":"%s",' "$now"
    printf '"committed":false,'
    printf '"power_restored":false,'
    printf '"current":"",'
    printf '"steps":['
    local first=1
    for s in "${UPS_STEPS[@]}"; do
      IFS='|' read -r sid title grp <<< "$s"
      [ "$first" -eq 1 ] || printf ','
      first=0
      printf '{"id":"%s","title":"%s","group":"%s","status":"pending","detail":"","at":""}' \
        "$sid" "$(_json_esc "$title")" "$grp"
    done
    printf ']'
    printf '}'
  } > "$tmp" 2>/dev/null && mv -f "$tmp" "$STATE_FILE" 2>/dev/null
  return 0
}

# 更新某个步骤的状态与详情
# 用法：state_step <id> <status> [detail]
#   status: pending | running | done | skipped | failed | warn
# 当 status=running 时自动记下起点；非 running 时自动写入本步耗时 duration_sec。
state_step(){
  local sid="$1" st="$2" detail="${3:-}"
  local now; now=$(date '+%Y-%m-%dT%H:%M:%S%z')
  [ -f "$STATE_FILE" ] || return 0

  # 记录步骤起点（供计算 duration_sec）
  if [ "$st" = "running" ]; then
    STATE_STEP_START="$sid:$(date +%s)"
  fi

  # 计算耗时：若本次步骤的开始时间与当前步骤一致，则算出秒数
  # 只对真正执行过的步骤计时（done/warn/failed）；skipped 不算耗时，
  # 否则会把"跳过"学成"0 秒"，污染后续演练的节奏。
  local dur=""
  if [ -n "$STATE_STEP_START" ] && [ "$st" != "running" ]; then
    local s_id="${STATE_STEP_START%%:*}"
    local s_ts="${STATE_STEP_START##*:}"
    if [ "$s_id" = "$sid" ]; then
      case "$st" in
        done|warn|failed) dur=$(( $(date +%s) - s_ts )) ;;
      esac
      STATE_STEP_START=""
    fi
  fi

  # 用 python3 做 JSON 修改（树莓派自带），避免手写解析出错
  python3 - "$STATE_FILE" "$sid" "$st" "$detail" "$now" "${dur:-}" <<'PY' 2>/dev/null
import json,sys,os,tempfile
path,sid,st,detail,now,dur = sys.argv[1:7]
try:
    with open(path,encoding='utf-8') as f: d=json.load(f)
except Exception:
    sys.exit(0)
for s in d.get('steps',[]):
    if s['id']==sid:
        s['status']=st
        if detail: s['detail']=detail
        s['at']=now
        if dur:
            try: s['duration_sec']=int(dur)
            except ValueError: pass
        break
d['updated_at']=now
if st=='running': d['current']=sid
fd,tmp=tempfile.mkstemp(dir=os.path.dirname(path),prefix='.state-')
with os.fdopen(fd,'w',encoding='utf-8') as f:
    json.dump(d,f,ensure_ascii=False)
os.replace(tmp,path)
PY
  return 0
}

# 设置顶层字段（committed / power_restored / state / current）
# 用法：state_flag <key> <true|false|字符串>
state_flag(){
  local key="$1" val="$2"
  local now; now=$(date '+%Y-%m-%dT%H:%M:%S%z')
  [ -f "$STATE_FILE" ] || return 0
  python3 - "$STATE_FILE" "$key" "$val" "$now" <<'PY' 2>/dev/null
import json,sys,os,tempfile
path,key,val,now=sys.argv[1:5]
try:
    with open(path,encoding='utf-8') as f: d=json.load(f)
except Exception:
    sys.exit(0)
if val in ('true','false'): d[key]=(val=='true')
else: d[key]=val
d['updated_at']=now
fd,tmp=tempfile.mkstemp(dir=os.path.dirname(path),prefix='.state-')
with os.fdopen(fd,'w',encoding='utf-8') as f:
    json.dump(d,f,ensure_ascii=False)
os.replace(tmp,path)
PY
  return 0
}

# 结束本次运行：state=done|aborted|failed，并把记录归档到历史目录
state_finish(){
  local result="${1:-done}" note="${2:-}"
  local now; now=$(date '+%Y-%m-%dT%H:%M:%S%z')
  state_flag state "$result"
  [ -n "$note" ] && state_flag note "$note"
  state_flag finished_at "$now"

  # 归档：/var/lib/ups-dashboard/history/<run_id>.json
  if [ -f "$STATE_FILE" ] && mkdir -p "$STATE_HISTORY_DIR" 2>/dev/null; then
    cp -f "$STATE_FILE" "$STATE_HISTORY_DIR/${UPS_RUN_ID:-manual}.json" 2>/dev/null
    # 只保留最近 N 份
    ls -1t "$STATE_HISTORY_DIR"/*.json 2>/dev/null | tail -n +$((STATE_MAX_HISTORY+1)) \
      | xargs -r rm -f 2>/dev/null

    # 只有"真实运行"才把耗时学进 timings.json；
    # 演练(drill) 的耗时是人为的，学进去会自我污染。
    if [ "${UPS_RUN_MODE:-shutdown}" != "drill" ]; then
      state_learn_timings
    fi
  fi
  return 0
}

# ------------------------------------------------------------
# 耗时学习：从本次运行的状态文件里，把每个步骤的 duration_sec
# 累积进 timings.json（保留最近 5 次的滑动平均）。
# 演练时 state_get_timing 会读这份数据，用真实经验值代替固定超时。
# ------------------------------------------------------------
state_learn_timings(){
  [ -f "$STATE_FILE" ] || return 0
  mkdir -p "$(dirname "$STATE_TIMING_FILE")" 2>/dev/null
  python3 - "$STATE_FILE" "$STATE_TIMING_FILE" <<'PY' 2>/dev/null
import json,os,sys,tempfile
state_path,timing_path=sys.argv[1:3]
try:
    with open(state_path,encoding='utf-8') as f: st=json.load(f)
except Exception:
    sys.exit(0)
try:
    with open(timing_path,encoding='utf-8') as f: t=json.load(f)
except Exception:
    t={}
for s in st.get('steps',[]):
    d=s.get('duration_sec')
    if not isinstance(d,(int,float)) or d<=0:
        continue
    rec=t.setdefault(s['id'],{'samples':[]})
    samples=rec.get('samples',[])
    samples.append(round(float(d),1))
    rec['samples']=samples[-5:]            # 只留最近 5 次
    rec['avg']=round(sum(rec['samples'])/len(rec['samples']),1)
    rec['updated']=st.get('finished_at') or st.get('updated_at')
fd,tmp=tempfile.mkstemp(dir=os.path.dirname(timing_path),prefix='.timing-')
with os.fdopen(fd,'w',encoding='utf-8') as f:
    json.dump(t,f,ensure_ascii=False,indent=1)
os.replace(tmp,timing_path)
PY
  return 0
}

# 读取某步骤的历史平均耗时（秒）；没有记录时输出空
# 用法：state_get_timing <step_id>
state_get_timing(){
  [ -f "$STATE_TIMING_FILE" ] || return 0
  python3 - "$STATE_TIMING_FILE" "$1" <<'PY' 2>/dev/null
import json,sys
try:
    with open(sys.argv[1],encoding='utf-8') as f: t=json.load(f)
    v=t.get(sys.argv[2],{}).get('avg')
    if v: print(int(round(v)))
except Exception:
    pass
PY
  return 0
}
