#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""AutoDL GPU probe.

SSH into the rented AutoDL instance, run nvidia-smi, and print ONE json line
on stdout. Never raises for expected failures -- always prints {"ok": false, ...}.

Usage:
    python probe.py --host connect.xxx.autodl.com --port 30555 ^
        --user root --password *** --timeout 15
"""

from __future__ import annotations

import argparse
import json
import sys
import time

GPU_QUERY = (
    "nvidia-smi --query-gpu=index,name,memory.total,memory.used,"
    "utilization.gpu,temperature.gpu --format=csv,noheader,nounits"
)


def emit(payload, code=0):
    sys.stdout.write(json.dumps(payload, ensure_ascii=True) + "\n")
    sys.stdout.flush()
    return code


def parse_gpus(text):
    """Parse `nvidia-smi --query-gpu=... --format=csv,noheader,nounits` output.

    Lines look like:  0, NVIDIA GeForce RTX 4090, 24564, 512, 0, 45
    The card name is split off from the RIGHT so a comma inside the name can
    not shift the numeric columns.
    """
    gpus = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line:
            continue
        try:
            head, total, used, util, temp = line.rsplit(",", 4)
            index, name = head.split(",", 1)
            gpus.append(
                {
                    "index": int(index.strip()),
                    "name": name.strip(),
                    "total_mb": int(float(total.strip())),
                    "used_mb": int(float(used.strip())),
                    "util": int(float(util.strip())),
                    "temp_c": int(float(temp.strip())),
                }
            )
        except (ValueError, TypeError):
            continue
    return gpus


def main(argv=None):
    ap = argparse.ArgumentParser(description="Probe AutoDL GPU usage over SSH")
    ap.add_argument("--host", required=True)
    ap.add_argument("--port", type=int, default=22)
    ap.add_argument("--user", default="root")
    ap.add_argument("--password", default="")
    ap.add_argument("--key-file", default="")
    ap.add_argument("--timeout", type=float, default=15.0)
    args = ap.parse_args(argv)

    try:
        import paramiko
    except ImportError as exc:  # pragma: no cover
        return emit({"ok": False, "error": "paramiko_missing", "detail": str(exc)}, 1)

    client = paramiko.SSHClient()
    client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    kwargs = {
        "hostname": args.host,
        "port": args.port,
        "username": args.user,
        "timeout": args.timeout,
        "banner_timeout": args.timeout,
        "auth_timeout": args.timeout,
        "allow_agent": False,
        "look_for_keys": bool(args.key_file),
    }
    if args.password:
        kwargs["password"] = args.password
    if args.key_file:
        kwargs["key_filename"] = args.key_file

    started = time.time()
    try:
        client.connect(**kwargs)
    except paramiko.AuthenticationException:
        return emit(
            {"ok": False, "error": "auth_failed", "detail": "用户名或密码不正确"}
        )
    except paramiko.SSHException as exc:
        return emit(
            {"ok": False, "error": "ssh_error", "detail": "%s: %s" % (type(exc).__name__, exc)}
        )
    except Exception as exc:  # socket.timeout / ConnectionRefused / DNS ...
        return emit(
            {"ok": False, "error": "connect_failed", "detail": "%s: %s" % (type(exc).__name__, exc)}
        )

    rc = -1
    out = ""
    err = ""
    try:
        _, stdout, stderr = client.exec_command(GPU_QUERY, timeout=args.timeout)
        out = stdout.read().decode("utf-8", "replace")
        err = stderr.read().decode("utf-8", "replace")
        rc = stdout.channel.recv_exit_status()
    except Exception as exc:
        return emit(
            {"ok": False, "error": "exec_failed", "detail": "%s: %s" % (type(exc).__name__, exc)}
        )
    finally:
        client.close()

    detail = (err or out).strip()
    if rc != 0 or not out.strip():
        low = detail.lower()
        if "no devices" in low or "no gpu" in low or "nvml" in low:
            return emit({"ok": False, "error": "no_gpu", "detail": detail[:400]})
        return emit(
            {"ok": False, "error": "nvidia_smi_failed", "rc": rc, "detail": detail[:400]}
        )

    gpus = parse_gpus(out)
    if not gpus:
        return emit({"ok": False, "error": "parse_failed", "detail": out[:400]})

    return emit(
        {
            "ok": True,
            "host": args.host,
            "elapsed_ms": int((time.time() - started) * 1000),
            "gpus": gpus,
        }
    )


if __name__ == "__main__":
    sys.exit(main())