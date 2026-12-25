"""Изолированный опыт с двумя настоящими S3-серверами RustFS и учебной PostgreSQL."""

import base64
import hashlib
import json
import os
import secrets
import subprocess as sp
import time
import tempfile
from pathlib import Path

if not __debug__ or __name__ != "__main__":
    raise SystemExit("Запустите тест без оптимизации")
base = Path(__file__).resolve().parents[1] / "docker"
name = "arca-qa-" + secrets.token_hex(4)
image = os.getenv("ARCA_TEST_IMAGE", "arca-agent:dev")
keys = tempfile.TemporaryDirectory(dir=base.parents[1] / ".work")
os.environ.update(KEYS=keys.name, NODE="1")
sp.run(["sh", base / "lab-keys.sh"], check=True)
agent = name + "-agent"


def run(*args, raw=None, check=True):
    return sp.run(
        ["docker", *args],
        input=raw,
        capture_output=True,
        check=check,
        text=True,
        timeout=100,
    )


def compose(*args):
    return run(
        "compose",
        "-p",
        name,
        "-f",
        base / "compose.yaml",
        "-f",
        base / "multi.yaml",
        *args,
    )


def rpc(op="status", reject=False, **params):
    result = run(
        "exec",
        "-i",
        agent,
        "/arca",
        "rpc",
        raw=json.dumps(dict(op=op, **params)),
        check=False,
    )
    data = json.loads(result.stdout)
    assert ("error" in data) == reject, data.get("error", "Ждали отказ")
    assert all(
        p.read_text().strip() not in result.stdout for p in Path(keys.name).iterdir()
    )
    return data


def job(op, fail=False, **params):
    token = secrets.token_hex(10)
    s = rpc(op, requestId=token, **params)
    for _ in range(100):
        j = next(z for z in s["jobs"] if z.get("requestId") == token)
        if j["state"] in ("done", "error"):
            break
        time.sleep(0.3)
        s = rpc()
    print(op, j["state"], j["archive"], j["message"])
    assert j["state"] == ("error" if fail else "done")
    return next(a for a in s["archives"] if a["id"] == j["archive"])


def sql(db, q):
    return run(
        "exec",
        "-u",
        "postgres",
        name + "-db-1",
        "psql",
        "-XAt",
        "-v",
        "ON_ERROR_STOP=1",
        "-d",
        db,
        "-c",
        q,
    ).stdout.strip()


def checkdownload(a):
    raw = base64.b64decode(rpc("download", id=a["id"])["data"], validate=True)
    assert hashlib.sha256(raw).hexdigest() == a["sha256"]


def rule(targets, scope="server", keep=0):
    rpc("rule", scope=scope, confirm=True, targets=targets, keep=keep)


def credentials(n):
    return dict(
        accessKey=Path(keys.name, n + "-id").read_text().strip(),
        secretKey=Path(keys.name, n + "-secret").read_text().strip(),
    )


def setup():
    compose("up", "-d", "db", "s3a", "s3b")
    run(
        "create",
        "--name",
        agent,
        "--cap-drop=ALL",
        "--network",
        name + "_private",
        "-e",
        "PGUSER=keeper",
        "-e",
        "PGHOST=db",
        "-e",
        "ARCA_DATABASES=orders,notes",
        "-e",
        "ARCA_LAB=1",
        "-v",
        "/data",
        image,
    )
    run("network", "connect", name + "_objects", agent)
    run("start", agent)
    providers = rpc()["providers"]
    print(
        "Проверка профилей на двух локальных адресах RustFS. Регион учебного стенда us-east-1."
    )
    for i, p in enumerate(providers):
        n = ["s3a", "s3b"][i % 2]
        spec = dict(
            name=p["name"],
            provider=p["id"],
            endpoint="http://" + n + ":9000",
            region="us-east-1",
            bucket="test-" + p["id"],
        )
        fields = dict(store=spec, **credentials(n))
        for _ in range(20):
            r = run(
                "exec",
                "-i",
                agent,
                "/arca",
                "lab-bucket",
                raw=json.dumps(fields),
                check=False,
            )
            if not r.returncode:
                break
            time.sleep(0.5)
        assert not r.returncode, r.stdout
        rpc("storeTest", **fields)
        state = rpc("storeAdd", confirm=True, **fields)
        print(p["id"], "PUT GET DELETE подтверждены, ключи в RPC отсутствуют")
        rpc("storeAdd", reject=True, confirm=True, **fields)
    return [v["id"] for v in state["stores"]]


def test():
    ids = setup()
    a, b = ids[:2]
    rpc("storeKeys", storeId=a, confirm=True, reject=True, **credentials("s3b"))
    rpc("storeTest", storeId=a)
    rpc("storeKeys", storeId=a, confirm=True, **credentials("s3a"))
    print(
        "Неверная замена отклонена, прежние ключи работают, проверена повторная запись"
    )
    rule([a, b])
    rpc("storeToggle", storeId=a, disabled=True, confirm=True, reject=True)
    original = job("backup", db="orders", storage="s3")
    assert not original["local"] and original["replicas"] == {a: "ok", b: "ok"}
    rule([b], "db:orders")
    second = job("backup", db="orders", storage="auto")
    assert second["targets"] == [b]
    rpc("rule", scope="db:orders", inherit=True, confirm=True)
    print("Смена правила не изменила прежние адреса, наследование восстановлено")
    run("stop", "-t", "2", name + "-s3a-1")
    failed = job("backup", db="orders", storage="auto", fail=True)
    print("Одна реплика недоступна. Проверяем локальный файл и вторую реплику")
    assert failed["local"] and failed["replicas"] == {a: "error", b: "ok"}
    checkdownload(failed)
    job("verify", id=original["id"], fail=True)
    checkdownload(original)
    target = "arca_test_mirror"
    job("restore", id=original["id"], target=target, confirm=True)
    assert sql(target, "select count(*),sum(amount) from orders") == "4|1000"
    print("Восстановление только из второго S3, 4 заказа на 1000 руб.")
    run("start", name + "-s3a-1")
    for _ in range(30):
        try:
            rpc("storeTest", storeId=a)
            break
        except AssertionError:
            time.sleep(0.5)
    if os.getenv("ARCA_WAIT_RETRY") == "1":
        print("Ждём автоматический повтор", failed["retryAt"])
        run("restart", "-t", "3", agent)
        for _ in range(80):
            st = rpc()
            repeated = [
                j
                for j in st["jobs"]
                if j["archive"] == failed["id"] and j["op"] == "upload"
            ]
            if repeated and repeated[0]["state"] == "done":
                break
            time.sleep(2)
        assert len(repeated) == 1 and repeated[0]["state"] == "done"
        print("Один автоматический повтор после перезапуска", repeated[0]["finished"])
        fixed = next(row for row in st["archives"] if row["id"] == failed["id"])
    else:
        fixed = job("upload", id=failed["id"])
    assert fixed["replicas"] == {a: "ok", b: "ok"}
    job("verify", id=original["id"])
    rule([b])
    rpc("storeToggle", storeId=a, disabled=True, confirm=True)
    rpc("storeToggle", storeId=a, disabled=False, confirm=True)
    rule(ids, "db:notes", 2)
    first = job("backup", db="notes", storage="auto")
    assert all(first["replicas"][v] == "ok" for v in ids)
    job("backup", db="notes", storage="auto")
    item = job("backup", db="notes", storage="auto")
    for _ in range(40):
        s = rpc()
        if not any(x["id"] == first["id"] for x in s["archives"]):
            break
        time.sleep(0.25)
    assert len([x for x in s["archives"] if x["db"] == "notes"]) == 2
    print("7 назначений, KEEP=2, проверка и ротация прошли")
    run("restart", "-t", "3", agent)
    checkdownload(item)
    assert len(rpc()["stores"]) == 7
    print("Перезапуск сохранил все подключения. Протокол пройден.")


def scheduled():
    a, b, *_ = setup()
    rule([a])
    when = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 10))
    rpc("schedule", db="orders", minutes=1, next=when, storage="auto")
    rpc("schedule", db="notes", minutes=1, next=when, storage="local")
    rule([b])
    print("Расписание создано, адрес изменён до запуска", when)
    time.sleep(16)
    state = rpc()
    orders = next(x for x in state["archives"] if x["db"] == "orders")
    note = next(x for x in state["archives"] if x["db"] == "notes")
    assert orders["replicas"] == {b: "ok"} and note["cloud"] == "off"
    print(
        "Авто использует новое назначение, явное локальное расписание осталось на диске"
    )
    run("stop", "-t", "2", agent)
    print("Остановка на два пропущенных срока")
    time.sleep(126)
    run("start", agent)
    for _ in range(25):
        state = rpc()
        if len(state["archives"]) >= 4 and all(
            x["cloud"] in ("off", "ok") for x in state["archives"]
        ):
            break
        time.sleep(0.5)
    for db in ("orders", "notes"):
        assert len([a for a in state["archives"] if a["db"] == db]) == 2
        assert any(
            j["op"] == "schedule" and j["db"] == db and "Пропущено" in j["message"]
            for j in state["jobs"]
        )
        rpc("schedule", db=db, minutes=0, storage="auto")
    assert not rpc()["schedules"]
    print(
        "После пропуска двух сроков создано по одной актуальной копии на базу. Расписания отключены."
    )


print(time.strftime("%F %T %z"), name)
try:
    if os.getenv("ARCA_SCHEDULE_TEST") == "1":
        scheduled()
    else:
        test()
finally:
    run("rm", "-fv", agent, check=False)
    compose("down", "-v")
    keys.cleanup()
    print("Изолированный стенд удалён")
