"""Проверка зашифрованных архивов на отдельных PostgreSQL 16, RustFS и томах агента."""

import base64
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import time

base = Path(__file__).resolve().parents[1] / "docker"
project = "arca-crypt-" + secrets.token_hex(6)
image = os.environ.get("ARCA_TEST_IMAGE", "arca-agent:dev")
agents = []
hidden = set()


def docker(*args, data=b"", success=True):
    # Пароли попадают только во входной поток. Не включаем ответы агента в исключения.
    result = subprocess.run(
        ["docker", *args], input=data, capture_output=True, timeout=180
    )
    for value in hidden:
        if value in result.stdout or value in result.stderr:
            raise AssertionError("Секрет обнаружен в ответе или журнале")
    if success is not None and (result.returncode == 0) != success:
        raise AssertionError("Неожиданный результат операции Docker " + args[0])
    return result


def compose(*args):
    docker(
        "compose", "-p", project, "-f", base / "compose.yaml",
        "-f", base / "multi.yaml", *args,
    )


def encode(fields):
    return json.dumps(fields, ensure_ascii=False).encode() + b"\n"


def rpc(agent, op="status", *, reject=False, **fields):
    result = docker(
        "exec", "-i", agent, "/arca", "rpc",
        data=encode(dict(op=op, **fields)), success=not reject,
    )
    reply = json.loads(result.stdout)
    assert ("error" in reply) == reject, "Некорректный ответ RPC на " + op
    return reply


def new_agent():
    agent = docker(
        "create", "--cap-drop=ALL", "--security-opt=no-new-privileges",
        "--network", project + "_private", "-e", "PGHOST=db", "-e", "PGUSER=keeper",
        "-e", "ARCA_DATABASES=orders,notes", "-e", "ARCA_LAB=1", "-e", "ARCA_VAULT=/vault",
        "-v", "/data", "--mount", "type=volume,destination=/vault", image,
    ).stdout.decode().strip()
    agents.append(agent)
    docker("network", "connect", project + "_objects", agent)
    docker("start", agent)
    assert not rpc(agent)["archives"]
    return agent


def add_store(agent, keys, create=False):
    fields = dict(
        store=dict(
            name="Тестовый бакет", provider="custom", endpoint="http://s3a:9000",
            region="us-east-1", bucket="encrypted-test",
        ),
        accessKey=(keys / "s3a-id").read_text().strip(),
        secretKey=(keys / "s3a-secret").read_text().strip(),
    )
    if create:
        for _ in range(40):
            result = docker(
                "exec", "-i", agent, "/arca", "lab-bucket",
                data=encode(fields), success=None,
            )
            if result.returncode == 0:
                break
            time.sleep(0.5)
        else:
            raise AssertionError("Не создан учебный бакет RustFS")
    state = rpc(agent, "storeAdd", confirm=True, **fields)
    return state["stores"][0]["id"]


def archive(state, aid):
    return next(row for row in state["archives"] if row["id"] == aid)


def job(agent, op, *, fail=False, **args):
    token = secrets.token_hex(12)
    state = rpc(agent, op, requestId=token, **args)
    end = time.monotonic() + 120
    while time.monotonic() < end:
        current = next(j for j in state["jobs"] if j.get("requestId") == token)
        if current["state"] in ("done", "error"):
            assert current["state"] == ("error" if fail else "done"), op
            return archive(state, current["archive"])
        time.sleep(0.4)
        state = rpc(agent)
    raise TimeoutError("Не завершилась операция " + op)


def disk(agent, aid):
    return docker("exec", agent, "cat", "/data/" + aid + ".dump").stdout


def download(agent, item):
    reply = rpc(agent, "download", id=item["id"])
    raw = base64.b64decode(reply["data"], validate=True)
    assert len(raw) == item["size"]
    assert hashlib.sha256(raw).hexdigest() == reply["sha256"] == item["sha256"]
    return raw


def check_data(database):
    sql = "SELECT count(*),sum(amount) FROM orders JOIN customers ON customer_id=customers.id"
    value = docker(
        "exec", "-u", "postgres", project + "-db-1", "psql", "-XAtw",
        "-v", "ON_ERROR_STOP=1", "-d", database, "-c", sql,
    ).stdout.strip()
    assert value == b"4|1000", "Состав заказов не совпал"
    rows = docker(
        "exec", "-u", "postgres", project + "-db-1", "psql", "-XAtw",
        "-v", "ON_ERROR_STOP=1", "-d", database,
        "-c", "COPY (SELECT id,marker FROM extra ORDER BY id) TO STDOUT",
    ).stdout
    assert rows.count(b"\n") == 70000
    return hashlib.sha256(rows).digest()


def restore(agent, item, target):
    row = job(agent, "restore", id=item["id"], target=target, confirm=True)
    assert row["restored"] == target
    assert check_data("orders") == check_data(target), "Не совпала таблица extra"
    print("Восстановление", target, "и исходная база. По 4 заказа на 1000 рублей.")
    print("Содержимое 70 000 строк extra совпало по SHA-256.")


def change(agent, password, *, off=False, reject=False):
    return rpc(
        agent, "encryption", disabled=off, passphrase=password,
        confirm=True, reject=reject,
    )


def scheduled(agent, key_id):
    when = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 3))
    rpc(agent, "schedule", db="notes", storage="local", minutes=60, next=when)
    end = time.monotonic() + 90
    while time.monotonic() < end:
        state = rpc(agent)
        jobs = [j for j in state["jobs"] if j["db"] == "notes" and j["op"] == "backup"]
        if jobs and jobs[0]["state"] in ("done", "error"):
            assert len(jobs) == 1 and jobs[0]["state"] == "done"
            item = archive(state, jobs[0]["archive"])
            assert item["encrypted"] and item["keyId"] == key_id
            content = download(agent, item)
            assert content.startswith(b"age-encryption.org/v1")
            assert disk(agent, item["id"]) == content
            assert not rpc(agent, "schedule", db="notes", minutes=0)["schedules"]
            print("Расписание создало одну зашифрованную копию notes. Расписание снято.")
            return item, content
        time.sleep(0.5)
    raise TimeoutError("Задание расписания не завершилось")


def bring(agent, item, *, raw=None, store=None, reject=False):
    # В другом томе нет исходного журнала. S3 читается новым подключением.
    args = [store, item["prefix"]] if store else ["-"]
    docker(
        "exec", "-i", agent, "/arca", "import", item["db"], item["id"],
        item["sha256"], *args, data=raw or b"", success=not reject,
    )
    state = rpc(agent)
    if reject:
        assert not state["archives"]
        docker("exec", agent, "test", "!", "-e", "/data/" + item["id"] + ".dump")
        return
    row = archive(state, item["id"])
    # После переноса идентификатор относится уже к ключу принимающего сервера.
    assert row["imported"] and row["encrypted"] and row["keyId"] == state["keyId"]
    assert row["verified"] and row["toc"]


def test(keys):
    # При инициализации PostgreSQL принимает локальные запросы до завершения seed.sql.
    for _ in range(80):
        result = docker(
            "exec", project + "-db-1", "pg_isready", "-h", "127.0.0.1",
            "-U", "keeper", "-d", "orders", success=None,
        )
        if result.returncode == 0:
            break
        time.sleep(0.5)
    else:
        raise TimeoutError("Не запустилась PostgreSQL")
    # Случайные UUID плохо сжимаются. Оглавление занимает только начало этого архива.
    docker(
        "exec", "-u", "postgres", project + "-db-1", "psql", "-XAtw",
        "-v", "ON_ERROR_STOP=1", "-d", "orders", "-c",
        "CREATE TABLE extra AS SELECT n AS id,gen_random_uuid() AS marker "
        "FROM generate_series(1,70000) n; GRANT SELECT ON extra TO keeper",
    )
    source = new_agent()
    assert rpc(source)["encryption"] == "off"
    store = add_store(source, keys, create=True)
    rpc(source, "rule", scope="server", targets=[store], keep=0, confirm=True)
    plain = job(source, "backup", db="orders", storage="local")
    assert not plain.get("encrypted") and download(source, plain).startswith(b"PGDMP")
    password = "Тест-" + secrets.token_hex(16)
    wrong = "Ошибка-" + secrets.token_hex(16)
    hidden.update([password.encode(), wrong.encode()])
    invalid = [secrets.token_hex(6), password + " ", " " + password, password + "\n",
               password + "\r", password + "\0", "я" * 129]
    for value in invalid:
        hidden.add(value.encode())
        change(source, value, reject=True)
    rpc(source, "encryption", disabled=False, passphrase=password, confirm=False, reject=True)
    assert rpc(source)["encryption"] == "off"
    state = change(source, password)
    key_id = state["keyId"]
    assert key_id and state["encryption"] == "on"
    mode = docker("exec", source, "stat", "-c", "%a:%u", "/vault/archive.password")
    docker("exec", source, "test", "!", "-e", "/data/archive.password")
    paths = json.loads(docker("inspect", "-f", "{{json .Mounts}}", source).stdout)
    volumes = {entry["Destination"]: entry["Name"] for entry in paths}
    assert volumes["/vault"] != volumes["/data"]
    assert mode.stdout.strip() == b"600:70"
    print("Файл пароля только в отдельном томе /vault. Права 0600, владелец 70.")
    change(source, wrong, off=True, reject=True)
    assert rpc(source)["encryption"] == "on"
    print("Начальный режим выключен. Проверки пароля и подтверждения пройдены.")
    item = job(source, "backup", db="orders", storage="auto")
    aid = item["id"]
    assert item["encrypted"] and item["keyId"] == key_id
    assert item["local"] and item["replicas"] == {store: "ok"}
    assert item["cloud"] == "ok" and item["verified"] and item["toc"]
    raw = disk(source, aid)
    assert len(raw) > 1024 * 1024
    assert raw.startswith(b"age-encryption.org/v1") and b"PGDMP" not in raw
    assert raw == download(source, item)
    print("Диск и скачивание побайтно совпали. Размер", len(raw), "байт.")
    print("SHA-256 зашифрованной копии", item["sha256"])
    job(source, "verify", id=aid)
    restore(source, item, "arca_test_first")
    docker("restart", "-t", "2", source)
    assert rpc(source)["encryption"] == "on" and rpc(source)["keyId"] == key_id
    note, note_raw = scheduled(source, key_id)
    state = change(source, password, off=True)
    assert state["encryption"] == "off" and state["keyId"] == key_id
    change(source, wrong, reject=True)
    assert rpc(source)["encryption"] == "off"
    new = job(source, "backup", db="orders", storage="local")
    assert not new.get("encrypted") and download(source, new).startswith(b"PGDMP")
    assert job(source, "verify", id=plain["id"])["verified"]
    assert job(source, "verify", id=aid)["verified"]
    assert download(source, item) == raw
    print("После выключения новые копии открытые. Обе прежние версии читаются.")
    bad = raw[:-1] + bytes([raw[-1] ^ 1])
    docker("exec", "-i", source, "sh", "-ec", 'cat > "$1"', "test", aid + ".dump", data=bad)
    failed = job(source, "verify", fail=True, id=aid)
    assert not failed["local"] and failed["error"] and failed["cloud"] == "ok"
    assert download(source, item) == raw
    restore(source, item, "arca_test_cloud")
    assert disk(source, aid) == bad
    print("Повреждение замечено. Копия RustFS доступна, повреждённый файл сохранён.")
    denied = new_agent()
    bring(denied, item, raw=raw, reject=True)
    change(denied, wrong)
    bring(denied, item, raw=raw, reject=True)
    print("Без пароля и с другим паролем импорт отклонён. Файла и записи нет.")
    target = new_agent()
    assert change(target, password)["keyId"] != key_id
    bring(target, item, raw=bad, reject=True)
    bring(target, note, raw=note_raw)
    job(target, "restore", id=note["id"], target="arca_test_note", confirm=True)
    value = docker(
        "exec", "-u", "postgres", project + "-db-1", "psql", "-XAtw",
        "-d", "arca_test_note", "-c", "SELECT body FROM notes WHERE id=1",
    ).stdout.decode().strip()
    assert value == "Контроль ARCA"
    print("В чистый том импортирована скачанная копия notes. Текст совпал.")
    other_store = add_store(target, keys)
    bring(target, item, store=other_store)
    assert disk(target, aid) == raw == download(target, item)
    restore(target, item, "arca_test_moved")
    print("Чистый том получил из S3 тот же шифротекст. Неверная сумма отклонена.")
    for agent in agents:
        docker("logs", agent)
        docker("inspect", agent)
        docker("exec", agent, "cat", "/data/state.json")
    print("Секретов в ответах, журнале, state.json и конфигурации контейнеров не обнаружено.")


def main():
    scratch = base.parents[1] / ".work"
    scratch.mkdir(exist_ok=True)
    print(time.strftime("%Y-%m-%d %H:%M:%S %z"), project)
    with tempfile.TemporaryDirectory(dir=scratch) as root:
        keys = Path(root)
        os.environ.update(KEYS=root, NODE="1")
        subprocess.run(["sh", base / "lab-keys.sh"], check=True)
        hidden.update(v.read_bytes().strip() for v in keys.iterdir())
        try:
            compose("up", "--pull", "never", "-d", "--wait", "db", "s3a")
            test(keys)
        finally:
            for agent in reversed(agents):
                docker("rm", "-fv", agent, success=None)
            compose("down", "-v")
            for agent in agents:
                docker("container", "inspect", agent, success=False)
            print("Временные контейнеры, сети и тома удалены.")
    print("Проверка шифрования пройдена.")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Для теста нужны включённые проверки Python.")
    main()
