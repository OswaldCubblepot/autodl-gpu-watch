#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""AutoDL 实例状态 / 空闲 GPU 库存查询，以及开机。

用法:
    python autodl.py check   --config config.json     # 看实例所在机器有没有空闲卡
    python autodl.py poweron --config config.json     # 把目标实例开机（会自动挑关机中的那台）

始终输出**一行 JSON**，退出码恒为 0，方便 PowerShell 解析。
"""
import argparse
import json
import sys
import urllib.error
import urllib.request

BASE = "https://www.autodl.com"
UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"


class Fail(Exception):
    def __init__(self, code, detail=""):
        super().__init__(code)
        self.code = code
        self.detail = detail


def load_config(path):
    with open(path, "r", encoding="utf-8-sig") as f:
        return json.load(f)


def stock_cfg(cfg):
    s = cfg.get("stock") or {}
    return {
        "token": str(s.get("token") or "").strip(),
        "appVersion": str(s.get("appVersion") or "v6.61.1").strip(),
        "instanceUuid": str(s.get("instanceUuid") or "").strip(),
        "gpuNameKeyword": str(s.get("gpuNameKeyword") or "").strip(),
        "scanOtherMachines": bool(s.get("scanOtherMachines", True)),
    }


def api(cfg, path, body, timeout=20):
    sc = stock_cfg(cfg)
    if not sc["token"]:
        raise Fail("no_token", "config.json 的 stock.token 是空的")
    req = urllib.request.Request(
        BASE + path,
        data=json.dumps(body).encode("utf-8"),
        headers={
            "Authorization": sc["token"],
            "AppVersion": sc["appVersion"],
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": UA,
            "Origin": BASE,
            "Referer": BASE + "/console/instance/list",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as exc:
        body_text = ""
        try:
            body_text = exc.read().decode("utf-8", "replace")[:200]
        except Exception:  # noqa: BLE001
            pass
        raise Fail("http_%s" % exc.code, body_text)
    except Exception as exc:  # noqa: BLE001
        raise Fail("network", "%s: %s" % (type(exc).__name__, exc))
    try:
        payload = json.loads(raw)
    except ValueError:
        raise Fail("bad_json", raw[:200])
    code = payload.get("code")
    if code != "Success":
        raise Fail(str(code or "unknown"), str(payload.get("msg") or "")[:200])
    return payload.get("data")


def list_instances(cfg):
    data = api(cfg, "/api/v1/instance", {
        "status": [], "charge_type": [], "name": "", "sub_name": "",
        "page_index": 1, "page_size": 90,
    })
    return (data or {}).get("list") or []


def pick_instance(cfg, rows):
    want = stock_cfg(cfg)["instanceUuid"]
    if want:
        for r in rows:
            if str(r.get("uuid", "")).lower() == want.lower():
                return r
        raise Fail("instance_not_found", "找不到 uuid=%s 的实例" % want)
    if not rows:
        raise Fail("no_instance", "这个账号下没有实例")
    # 优先挑关机状态的那台
    for r in rows:
        if str(r.get("status")) in ("shutdown", "shutdown_by_starting_error"):
            return r
    return rows[0]


def summarize_instance(r):
    return {
        "uuid": r.get("uuid", ""),
        "name": r.get("name") or r.get("machine_alias") or "",
        "status": str(r.get("status", "")),
        "statusAt": str(r.get("status_at", "")),
        "region": r.get("region_name", ""),
        "regionSign": r.get("region_sign", ""),
        "machineId": r.get("machine_id", ""),
        "machineAlias": r.get("machine_alias", ""),
        "gpuName": r.get("snapshot_gpu_alias_name") or r.get("user_define_gpu_name") or "",
        "gpuIdle": int(r.get("gpu_idle_num") or 0),
        "gpuTotal": int(r.get("gpu_all_num") or 0),
        "reqGpu": int(r.get("req_gpu_amount") or 1),
        "pricePerHour": round(float(r.get("payg_price") or 0) / 1000.0, 2),
        "startMode": r.get("start_mode", ""),
        "sshCommand": r.get("ssh_command", ""),
        "sshHost": r.get("proxy_host", ""),
        "sshPort": r.get("ssh_port", 0),
    }


def scan_machines(cfg, instance):
    """旁路扫描：其它机器上有没有同型号空闲卡（新建/克隆才用得上）。"""
    sc = stock_cfg(cfg)
    if not sc["scanOtherMachines"]:
        return []
    keyword = sc["gpuNameKeyword"].lower()
    body = {
        "charge_type": "payg",
        "gpu_type_name": [instance["gpuName"]] if instance.get("gpuName") else [],
        "gpu_idle_num": 1,
        "region_sign_list": [],
        "default_order": True,
        "machine_tag_name": [], "mount_net_disk": False, "cpu_arch": [], "chip_corp": [],
        "instance_disk_size_order": "", "date_range": "", "date_from": "", "date_to": "",
        "pay_price_order": "", "gpu_idle_type": "",
        "page_index": 1, "page_size": 50,
    }
    # gpu_type_name 必须是接口里的确切名字；同型号优先，过滤不到就退化成全量
    try:
        data = api(cfg, "/api/v1/user/machine/list", body)
        rows = (data or {}).get("list") or []
    except Fail:
        rows = []
    if not rows:
        body["gpu_type_name"] = []
        try:
            data = api(cfg, "/api/v1/user/machine/list", body)
            rows = (data or {}).get("list") or []
        except Fail:
            rows = []
    out = []
    for m in rows:
        idle = int(m.get("gpu_idle_num") or 0)
        if idle <= 0:
            continue
        name = str(m.get("gpu_name") or "")
        if keyword and keyword not in name.lower():
            continue
        out.append({
            "machineId": m.get("machine_id", ""),
            "machineAlias": m.get("machine_alias", ""),
            "region": m.get("region_name", ""),
            "regionSign": m.get("region_sign", ""),
            "gpuName": name,
            "gpuIdle": idle,
            "gpuTotal": int(m.get("gpu_number") or 0),
            "pricePerHour": round(float(m.get("payg_price") or 0) / 1000.0, 2),
        })
    out.sort(key=lambda x: (x["gpuName"] != instance.get("gpuName"), x["pricePerHour"]))
    return out[:8]


def cmd_check(cfg):
    sc = stock_cfg(cfg)
    rows = list_instances(cfg)
    inst = summarize_instance(pick_instance(cfg, rows))
    can_power_on = (
        inst["gpuIdle"] >= inst["reqGpu"]
        and inst["status"] not in ("running", "starting")
    )
    result = {
        "ok": True,
        "checkedAt": "",
        "instance": inst,
        "canPowerOn": can_power_on,
        "reason": "",
        "otherMachines": [],
        "instanceUuid": sc["instanceUuid"],
        "allInstances": [
            {"uuid": r.get("uuid", ""), "status": str(r.get("status", "")),
             "gpuName": r.get("snapshot_gpu_alias_name", "")}
            for r in rows
        ],
    }
    if inst["status"] in ("running", "starting"):
        result["reason"] = "实例已经在开机/运行中"
    elif inst["gpuIdle"] < inst["reqGpu"]:
        result["reason"] = "实例所在机器当前没有空闲卡（%d/%d 空闲）" % (inst["gpuIdle"], inst["gpuTotal"])
    else:
        result["reason"] = "所在机器有空闲卡，可以直接开机"
    try:
        result["otherMachines"] = scan_machines(cfg, inst)
    except Fail as exc:
        result["scanError"] = exc.code
    return result


def cmd_poweron(cfg):
    rows = list_instances(cfg)
    inst = summarize_instance(pick_instance(cfg, rows))
    if inst["status"] in ("running", "starting"):
        return {"ok": True, "already": True, "instance": inst, "message": "实例本来就已经开机/正在启动"}
    api(cfg, "/api/v1/instance/power_on", {"instance_uuid": inst["uuid"]})
    return {"ok": True, "already": False, "instance": inst,
            "message": "已发送开机指令：%s" % inst["uuid"]}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("command", choices=["check", "poweron"])
    ap.add_argument("--config", required=True)
    args = ap.parse_args()
    try:
        cfg = load_config(args.config)
        data = cmd_check(cfg) if args.command == "check" else cmd_poweron(cfg)
    except Fail as exc:
        data = {"ok": False, "error": exc.code, "detail": exc.detail}
    except Exception as exc:  # noqa: BLE001
        data = {"ok": False, "error": "crash", "detail": "%s: %s" % (type(exc).__name__, exc)}
    if data.get("ok"):
        import datetime
        data["checkedAt"] = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    sys.stdout.write(json.dumps(data, ensure_ascii=True) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())