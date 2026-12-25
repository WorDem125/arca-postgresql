"""Восстановление доверенного учебного архива в отдельном экземпляре PostgreSQL."""

import hashlib
import json
from pathlib import Path
import re
import secrets
import subprocess
import sys
import time

if len(sys.argv) != 3 or not __debug__:
    raise SystemExit(
        "Укажите файл <ID>.dump и SHA-256 из доверенного журнала. Используйте только учебные данные."
    )
path = Path(sys.argv[1])
aid = path.stem
sha = sys.argv[2]
if not re.fullmatch("[0-9a-f]{32}", aid) or not re.fullmatch("[0-9a-f]{64}", sha):
    raise SystemExit("Проверьте ID архива и SHA-256.")
raw = path.read_bytes()
if not raw or hashlib.sha256(raw).hexdigest() != sha:
    raise SystemExit("Файл уже отличается от эталона. Импорт отменён.")
net = "arca-rescue-" + secrets.token_hex(8)
db = net + "-pg"
agent = net + "-agent"
created = []


def docker(*args, data=None):
    return (
        subprocess.check_output(["docker", *args], input=data, timeout=60)
        .decode()
        .strip()
    )


def sql(database, query):
    return docker(
        "exec",
        "-u",
        "postgres",
        db,
        "psql",
        "-XAt",
        "-v",
        "ON_ERROR_STOP=1",
        "-d",
        database,
        "-c",
        query,
    )


def rpc(**request):
    result = json.loads(
        docker("exec", "-i", agent, "/arca", "rpc", data=json.dumps(request).encode())
    )
    if "error" in result:
        raise RuntimeError(result["error"])
    return result


# Удалять можно только контейнеры, чьи идентификаторы вернул этот запуск.
network = docker("network", "create", "--internal", net)
try:
    created.append(
        docker(
            "run",
            "-d",
            "--name",
            db,
            "--network",
            net,
            "-e",
            "POSTGRES_HOST_AUTH_METHOD=trust",
            "postgres:16-alpine",
        )
    )
    for _ in range(40):
        if (
            subprocess.run(
                [
                    "docker",
                    "exec",
                    db,
                    "pg_isready",
                    "-h",
                    "127.0.0.1",
                    "-U",
                    "postgres",
                ],
                stdout=subprocess.DEVNULL,
            ).returncode
            == 0
        ):
            break
        time.sleep(1)
    else:
        raise TimeoutError("Учебная PostgreSQL не запустилась")
    sql("postgres", "CREATE ROLE rescue LOGIN CREATEDB")
    sql("postgres", "CREATE DATABASE orders")
    created.append(
        docker(
            "run",
            "-d",
            "--name",
            agent,
            "--network",
            net,
            "--cap-drop=ALL",
            "-e",
            "PGHOST=" + db,
            "-e",
            "PGUSER=rescue",
            "-e",
            "ARCA_DATABASES=orders",
            "arca-agent:dev",
        )
    )
    cmd = ["exec", "-i", agent, "/arca", "import", "orders", aid, sha, "-"]
    # Меняем один байт в памяти. Файл на Mac и данные основного стенда остаются прежними.
    bad = bytes([raw[0] ^ 1]) + raw[1:]
    result = subprocess.run(
        ["docker", *cmd], input=bad, capture_output=True, timeout=30
    )
    assert (
        result.returncode
        and b"SHA-256" in result.stderr + result.stdout
        and not rpc(op="status")["archives"]
    )
    print("Повреждённый дубликат отклонён. Каталог пуст.")
    print(docker(*cmd, data=raw), aid)
    denied = subprocess.run(
        ["docker", "exec", "-i", agent, "/arca", "rpc"],
        input=json.dumps(
            dict(op="restore", id=aid, target="orders", confirm=True)
        ).encode(),
        capture_output=True,
        timeout=30,
    )
    assert denied.returncode and "error" in json.loads(denied.stdout)
    print("Запись поверх orders запрещена.")
    target = "arca_test_rescue"
    rpc(op="restore", id=aid, target=target, confirm=True)
    for _ in range(100):
        j = next(x for x in rpc(op="status")["jobs"] if x["op"] == "restore")
        if j["state"] in ("done", "error"):
            break
        time.sleep(0.25)
    assert j["state"] == "done", j["message"]
    rows = sql(target, "select id,customer_id,amount from orders order by id")
    values = sql(
        target,
        "select (select count(*) from customers),count(*),sum(amount),(select count(*) from pg_constraint where contype='f' and conrelid='orders'::regclass) from orders",
    )
    assert values == "3|4|1000|1" and rows == "1|1|100\n2|2|200\n3|3|300\n4|1|400"
    print("Вторая PostgreSQL, клиенты, заказы, сумма и внешние ключи", values)
finally:
    for cid in reversed(created):
        subprocess.run(["docker", "rm", "-fv", cid], stdout=subprocess.DEVNULL)
    docker("network", "rm", network)
print("Учебные контейнеры и временная сеть удалены.")
