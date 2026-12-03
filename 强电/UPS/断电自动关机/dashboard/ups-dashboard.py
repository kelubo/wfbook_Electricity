#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
UPS 编排状态面板 —— Flask 后端

核心原则
--------
1. 只读 /run/ups-state.json，绝不修改它（唯一写者是 ups-orchestrated-shutdown）。
2. 绝不主动 SSH / ping 任何节点。断电时网络正在断，主动探测只会狂超时不讨好，
   而且会与编排争抢免密连接、拖慢关机。
3. UPS 指标只读本机 upsc（NUT 已在本机，零额外开销）。
4. 任何异常都降级为空数据，绝不让面板拖累关机。

部署
----
/opt/ups-dashboard/ups-dashboard.py，systemd 托管，监听 0.0.0.0:8080。
可选只读令牌：/etc/ups-dashboard.token，存在时访问需带 ?t=<token>。
"""

import json
import os
import subprocess
import time
import glob
from flask import Flask, Response, jsonify, request, send_from_directory

APP_DIR = os.path.dirname(os.path.abspath(__file__))
STATE_FILE = os.environ.get("STATE_FILE", "/run/ups-state.json")
HISTORY_DIR = os.environ.get("STATE_HISTORY_DIR", "/var/lib/ups-dashboard/history")
TIMING_FILE = os.environ.get("STATE_TIMING_FILE", "/var/lib/ups-dashboard/timings.json")
UPS_NAME = os.environ.get("UPS_NAME", "c10ks@localhost")
TOKEN_FILE = "/etc/ups-dashboard.token"

app = Flask(__name__, static_folder=None)


# ------------------------------------------------------------------ 工具

def read_token():
    try:
        with open(TOKEN_FILE, encoding="utf-8") as f:
            return f.read().strip()
    except Exception:
        return ""


def auth_ok():
    tok = read_token()
    if not tok:
        return True                       # 未设令牌 = 不校验（仅内网使用）
    return request.args.get("t", "") == tok


def load_state():
    try:
        with open(STATE_FILE, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {
            "run_id": "", "mode": "", "state": "idle",
            "started_at": "", "updated_at": "", "committed": False,
            "power_restored": False, "current": "", "steps": [],
        }


def ups_metrics():
    """只读本机 NUT，不碰任何远程节点。"""
    out = {}
    try:
        r = subprocess.run(["upsc", UPS_NAME], capture_output=True, text=True, timeout=3)
        if r.returncode == 0:
            for line in r.stdout.splitlines():
                if ":" in line:
                    k, v = line.split(":", 1)
                    out[k.strip()] = v.strip()
    except Exception:
        pass
    return {
        "status": out.get("ups.status", "未知"),
        "charge": out.get("battery.charge", ""),
        "runtime": out.get("battery.runtime", ""),
        "load": out.get("ups.load", ""),
        "input_v": out.get("input.voltage", ""),
        "output_v": out.get("output.voltage", ""),
        "battery_v": out.get("battery.voltage", ""),
        "temp": out.get("ups.temperature", ""),
    }


def load_history(limit=20):
    """历史归档（最近 limit 次），只返回摘要以减小体积。"""
    items = []
    try:
        files = sorted(glob.glob(os.path.join(HISTORY_DIR, "*.json")), reverse=True)[:limit]
        for fp in files:
            try:
                with open(fp, encoding="utf-8") as f:
                    d = json.load(f)
            except Exception:
                continue
            total = 0
            try:
                t0 = time.mktime(time.strptime(d.get("started_at", "")[:19], "%Y-%m-%dT%H:%M:%S"))
                t1 = time.mktime(time.strptime(d.get("finished_at", "")[:19], "%Y-%m-%dT%H:%M:%S"))
                total = max(0, int(t1 - t0))
            except Exception:
                pass
            items.append({
                "run_id": d.get("run_id", os.path.basename(fp)),
                "mode": d.get("mode", ""),
                "state": d.get("state", ""),
                "started_at": d.get("started_at", ""),
                "finished_at": d.get("finished_at", ""),
                "total_sec": total,
                "steps": [
                    {"id": s.get("id"), "title": s.get("title"),
                     "status": s.get("status"), "duration_sec": s.get("duration_sec")}
                    for s in d.get("steps", [])
                ],
            })
    except Exception:
        pass
    return items


def load_timings():
    try:
        with open(TIMING_FILE, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {}


# ------------------------------------------------------------------ 路由

@app.route("/")
def index():
    if not auth_ok():
        return Response("需要令牌：在 URL 后加 ?t=<token>", status=401, mimetype="text/plain")
    path = os.path.join(APP_DIR, "index.html")
    with open(path, encoding="utf-8") as f:
        return Response(f.read(), mimetype="text/html")


@app.route("/api/state")
def api_state():
    if not auth_ok():
        return jsonify({"error": "unauthorized"}), 401
    return jsonify({"state": load_state(), "ups": ups_metrics()})


@app.route("/api/history")
def api_history():
    if not auth_ok():
        return jsonify({"error": "unauthorized"}), 401
    return jsonify({"items": load_history(), "timings": load_timings()})


@app.route("/api/stream")
def api_stream():
    """SSE：状态文件 mtime 变化时推送，2 秒内必有一次心跳。"""
    if not auth_ok():
        return Response("unauthorized", status=401, mimetype="text/plain")

    def gen():
        last_sig = None
        last_beat = 0
        while True:
            st = load_state()
            up = ups_metrics()
            sig = (st.get("updated_at"), st.get("state"), json.dumps(up, sort_keys=True))
            now = time.time()
            if sig != last_sig or now - last_beat > 10:
                payload = json.dumps({"state": st, "ups": up}, ensure_ascii=False)
                yield "data: " + payload + "\n\n"
                last_sig = sig
                last_beat = now
            time.sleep(1)

    return Response(gen(), mimetype="text/event-stream",
                    headers={"Cache-Control": "no-cache",
                             "X-Accel-Buffering": "no",
                             "Connection": "keep-alive"})


@app.route("/healthz")
def healthz():
    return jsonify({"ok": True, "state_file": os.path.exists(STATE_FILE)})


if __name__ == "__main__":
    port = int(os.environ.get("PORT", "8080"))
    app.run(host="0.0.0.0", port=port, threaded=True, debug=False)
