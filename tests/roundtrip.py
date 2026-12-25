"""Сквозная проверка на изолированной учебной базе ARCA."""

import base64
import hashlib
import json
import os
import pathlib
import subprocess
import sys
import time
import uuid

if __name__ != "__main__" or not __debug__ or sys.argv[1:] != []:
    raise SystemExit(
        "Запустите python3 tests/roundtrip.py без оптимизации на учебном стенде."
    )
root = pathlib.Path(__file__).resolve().parents[2]
os.chdir(root)
ssh = [str(pathlib.Path(__file__).resolve().parents[1] / "docker/rpc.sh"), "3"]


def rpc(op, **opts):
    p = subprocess.run(
        ssh,
        input=json.dumps(dict(op=op, **opts)) + "\n",
        text=True,
        stdout=subprocess.PIPE,
        timeout=90,
    )
    return json.loads(p.stdout)


def sql(name, query):
    cmd = [
        "docker",
        "exec",
        "-u",
        "postgres",
        "arca-lab3-db-1",
        "psql",
        "-XAt",
        "-v",
        "ON_ERROR_STOP=1",
        "-d",
        name,
        "-c",
        query,
    ]
    return subprocess.check_output(cmd, text=True).strip()


def job(op, **opts):
    req = uuid.uuid4().hex
    response = rpc(op, requestId=req, **opts)
    assert "error" not in response, response.get("error")
    for _ in range(60):
        state = rpc("status")
        matches = [j for j in state["jobs"] if j.get("requestId") == req]
        assert len(matches) == 1
        j = matches[0]
        if j["state"] in ("done", "error"):
            print(
                op, j["id"], j["state"], j["durationMs"], "мс", j["message"], flush=True
            )
            assert j["state"] == "done"
            return j["archive"]
        time.sleep(0.5)
    raise TimeoutError(op)


print(time.strftime("%F %T %z"), "Запад")
status = rpc("status")
assert status["cloud"] == False
assert set(status["databases"]) == {"orders", "notes"}
assert "error" in rpc("backup", db="isolated")
metrics = "select (select count(*) from customers),count(*),sum(amount) from orders"
rows = "select o.id,c.id,c.name,o.amount from orders o join customers c on c.id=o.customer_id order by o.id"
before = sql("orders", metrics)
assert before == "3|4|1000"
original = sql("orders", rows)
note = sql("notes", "select * from notes")
# Изменять заказ можно только при точном совпадении с учебным набором.
if (
    original.splitlines()
    != ["1|1|Анна|100", "2|2|Иван|200", "3|3|Олег|300", "4|1|Анна|400"]
    or note != "1|Контроль ARCA"
):
    raise SystemExit("Данные отличаются от учебного примера. Проверка остановлена.")
print(original, note, sep="\n")
aid = job("backup", db="orders", storage="local")
job("verify", id=aid)
a = next(a for a in rpc("status")["archives"] if a["id"] == aid)
assert a["verified"] and a["toc"]
data = rpc("download", id=aid)
raw = base64.b64decode(data["data"], validate=True)
assert hashlib.sha256(raw).hexdigest() == a["sha256"] == data["sha256"]
os.umask(0o077)
if len(aid) != 32 or any(c not in "0123456789abcdef" for c in aid):
    raise ValueError("Агент вернул некорректное имя архива")
path = pathlib.Path("Резервные_копии") / (aid + ".dump")
path.parent.mkdir(exist_ok=True)
with path.open("xb") as archive:
    archive.write(raw)
print(path, len(raw), a["sha256"], a["cloud"])
assert "error" in rpc("restore", id=aid, target="orders", confirm=True)
target = "arca_test_" + uuid.uuid4().hex[:10]
try:
    sql("orders", "update orders set amount=450 where id=4 and amount=400")
    job("restore", id=aid, target=target, confirm=True)
    changed, restored = sql("orders", metrics), sql(target, metrics)
    print("Источник", changed, "Копия", target, restored)
    assert changed == "3|4|1050" and restored == before
    assert sql(target, rows) == original and sql("notes", "select * from notes") == note
    assert (
        sql(
            target,
            "select count(*) from pg_constraint where conrelid='orders'::regclass and contype='f'",
        )
        == "1"
    )
    sql("postgres", "drop database " + target)
finally:
    sql("orders", "update orders set amount=400 where id=4 and amount=450")
assert sql("orders", rows) == original
print("Строки, внешний ключ, вторая база и возврат к исходному состоянию проверены.")

# В отчёт попадают только результаты завершившегося опыта. Для просмотра сеть не нужна.
from html import escape

report = path.with_suffix(".html")
columns = ""
for label, values in [
    ("До изменения", before),
    ("После изменения", changed),
    ("Восстановлено", restored),
]:
    clients, orders, total = values.split("|")
    columns += f"<section><h2>{label}</h2><strong>{int(total):,} руб.</strong><p>Клиентов {int(clients)}<br>Заказов {int(orders)}</p></section>".replace(
        ",", " "
    )
with report.open("x", encoding="utf-8") as f:
    f.write(f"""<!doctype html><html lang="ru"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
<title>Результат восстановления в ARCA</title>
<style>
body{{max-width:950px;margin:8vh auto;padding:1.5rem;background:#f2f6fb;color:#10243a;font:17px/1.5 system-ui}}
main{{display:flex;gap:12px;flex-wrap:wrap}}section{{background:white;flex:1;min-width:200px;border-radius:20px;padding:20px}}
section:last-child{{background:#c8f4e5}}h2{{font-size:17px}}strong{{font-size:32px}}small{{color:#1556ba;font-weight:650}}
code{{overflow-wrap:anywhere}}article{{margin-top:25px;padding:24px;background:white;border-radius:20px}}
</style><small>ARCA　 /　 ЗАПАД　 /　 orders　 /　 {time.strftime("%d.%m.%Y %H:%M:%S %z")}</small>
<h1>В копии сохранилась исходная сумма</h1><main>{columns}</main>
<article>Заказ № 4 изменился на 50 руб. после копирования. В новой базе он снова равен 400 руб.
Строки заказов с клиентами совпали с эталоном. Внешний ключ на месте. Запись в notes осталась прежней.
<p>Запись поверх orders отклонена. Временная база <code>{escape(target)}</code> удалена. Исходные заказы возвращены к эталону.</p>
Архив　<code>{escape(aid)}</code><br>SHA-256　<code>{escape(a["sha256"])}</code></article></html>""")
print(report)
if os.getenv("ARCA_SHOW_REPORT") == "1" and sys.platform == "darwin":
    subprocess.run(["open", str(report)], check=True)
