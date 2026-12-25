"""Первичная настройка двух закрытых хранилищ учебного узла."""

import json
import os
from pathlib import Path
import subprocess
import time

here = Path(__file__).resolve().parent
keys = Path(os.getenv("KEYS", here.parents[1] / ".work/keys"))


def rpc(**request):
    proc = subprocess.run(
        [here / "rpc.sh", "1"],
        input=json.dumps(request) + "\n",
        text=True,
        capture_output=True,
        timeout=60,
    )
    if not proc.stdout:
        raise RuntimeError("SSH учебного узла недоступен")
    reply = json.loads(proc.stdout)
    if "error" in reply:
        raise RuntimeError(reply["error"])
    return reply


def params(node, bucket, name, provider="custom"):
    return dict(
        store=dict(
            name=name,
            provider=provider,
            region="us-east-1",
            endpoint="http://" + node + ":9000",
            bucket=bucket,
        ),
        accessKey=(keys / (node + "-id")).read_text().strip(),
        secretKey=(keys / (node + "-secret")).read_text().strip(),
    )


def create(p):
    for _ in range(12):
        proc = subprocess.run(
            ["docker", "exec", "-i", "arca-lab1-agent-1", "/arca", "lab-bucket"],
            input=json.dumps(p),
            text=True,
            capture_output=True,
            timeout=15,
        )
        if not proc.returncode or "409" in proc.stdout:
            return
        time.sleep(1)
    raise RuntimeError(
        "Не удалось создать учебный бакет. Проверьте доступность RustFS. "
        + proc.stdout[:130]
    )


if __name__ == "__main__":
    status = rpc(op="status")
    initial = not status["stores"]
    for node, label in [("s3a", "Основное хранилище"), ("s3b", "Резервное хранилище")]:
        p = params(node, "arca-" + node, label)
        if any(
            x["endpoint"] == p["store"]["endpoint"]
            and x["bucket"] == p["store"]["bucket"]
            for x in status["stores"]
        ):
            continue
        create(p)
        status = rpc(op="storeAdd", confirm=True, **p)
        print(label, "запись, чтение и удаление подтверждены")
    if initial:
        a, b = [x["id"] for x in status["stores"]]
        for scope, targets in [
            ("server", [a]),
            ("node:crm", [b]),
            ("db:shop/orders", [a, b]),
        ]:
            rpc(op="rule", scope=scope, targets=targets, confirm=True)
            print(scope, "назначено хранилищ", len(targets))
