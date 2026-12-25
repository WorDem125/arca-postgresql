#!/usr/bin/env python3
"""Подключение дополнительных контейнеров PostgreSQL 16 к установленному агенту ARCA."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import time

AGENT = "arca-agent"
ROLE = "arca_worker"
BAD_DB = {"all", "replication", "sameuser", "samerole", "samegroup"}


class Problem(Exception):
    pass


def require(ok, msg):
    if not ok:
        raise Problem(msg)


def docker(*args, data="", message=None, raw=False):
    # Вывод Docker, PostgreSQL и содержимое файла доступа не попадают в журнал.
    p = subprocess.run(["docker", *args], input=data, capture_output=True, text=True, timeout=60)
    require(p.returncode == 0, message or "Сбой команды Docker " + args[0] + ". Проверьте контейнеры и права.")
    return p.stdout if raw else p.stdout.strip()


def inspect(obj, fmt):
    return docker("inspect", "-f", fmt, obj, message="Контейнер " + obj + " не найден.")


def sql(host, command, db="postgres"):
    return docker("exec", "-i", "-u", "postgres", host, "psql", "-XAtq", "-v", "ON_ERROR_STOP=1",
                  "-U", "postgres", "-d", db, data=command + "\n",
                  message="Проверьте локальный административный доступ к PostgreSQL и наличие базы " + db + ".")


def cluster_id(host):
    require(re.fullmatch("[a-z0-9][a-z0-9_.-]{0,62}", host), "Укажите полное имя контейнера строчными буквами.")
    require(inspect(host, "{{.Name}} {{.State.Running}}") == "/" + host + " true",
            "Контейнер должен работать. Укажите его полное имя.")
    require(re.fullmatch("16[0-9]{4}", sql(host, "SHOW server_version_num;")), "Требуется PostgreSQL 16.")
    number = sql(host, "SELECT system_identifier FROM pg_control_system();")
    require(number.isdigit(), "Не удалось определить идентификатор кластера.")
    return number


def validate(name, dbs):
    require(re.fullmatch("[a-z][a-z0-9_-]{0,62}", name), "Имя узла должно начинаться со строчной латинской буквы.")
    require(dbs and len(set(dbs)) == len(dbs), "Укажите неповторяющиеся имена баз через запятую.")
    for db in dbs:
        require(re.fullmatch("[a-z][a-z0-9_]{0,62}", db) and not db.startswith("arca_test_")
                and db not in BAD_DB, "Недопустимое или зарезервированное имя базы.")


def atomic(path, content):
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as tmp:
        tmp.write(content)
        tmp.flush()
        os.fsync(tmp.fileno())
    os.replace(tmp.name, path)
    directory = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def save(state, records):
    # В реестре хоста только идентификаторы и стадии установки. Пароли остаются в томе.
    marker = state / "nodes-active"
    active = any(r["phase"] != "removed" for r in records.values())
    if active:
        atomic(marker, "1\n")
    atomic(state / "nodes-registry.json", json.dumps(records, indent=2) + "\n")
    if not active:
        marker.unlink(missing_ok=True)


def status():
    result = json.loads(docker("exec", "-i", AGENT, "/arca", "rpc", data='{"op":"status"}\n',
                               message="Агент не ответил. Проверьте его запуск и журнал."))
    require(isinstance(result.get("nodes"), list), "Нужна версия агента с поддержкой нескольких узлов.")
    return result


def read_secret(image):
    # Временный контейнер без сети и записи журналов работает с тем же именованным томом.
    args = ("run", "--rm", "--pull=never", "--network", "none", "--log-driver", "none",
            "--read-only", "--user", "70:70", "--cap-drop=ALL", "-v", "arca-secret:/secret:ro")
    raw = docker(*args, "--entrypoint", "sh", image, "-ec",
                 'if test -f /secret/nodes.json; then cat /secret/nodes.json; else echo "[]"; fi',
                 message="Не удалось прочитать nodes.json. Сверьте том arca-secret и его права.")
    rows = json.loads(raw)
    require(isinstance(rows, list) and len(rows) == len({r["name"] for r in rows}),
            "Повтор имени или неправильный формат nodes.json.")
    return rows


def write_secret(image, rows):
    # Изменение через временный файл и переименование видно уже запущенному агенту.
    docker("run", "--rm", "-i", "--pull=never", "--network", "none", "--log-driver", "none",
           "--read-only", "--user", "root", "-v", "arca-secret:/secret", "--entrypoint", "sh",
           image, "-ec", """
umask 077
file=$(mktemp /secret/.nodes.XXXXXX)
trap 'test ! -f "$file" || rm "$file"' EXIT
cat >"$file"
chown 70:70 "$file"
chmod 600 "$file"
sync
mv "$file" /secret/nodes.json
sync
""", data=json.dumps(rows) + "\n", message="Не удалось записать nodes.json. Проверьте том и свободное место.")
    require(read_secret(image) == rows, "Не удалось подтвердить содержимое nodes.json.")


def network_info(name, record, create=False):
    net = "arca-node-" + name
    if net not in docker("network", "ls", "--format", "{{.Name}}").splitlines():
        if not create:
            return None
        docker("network", "create", "--internal", "--label", "arca.node=" + record["cluster"], net)
    info = json.loads(docker("network", "inspect", net))[0]
    require(info["Internal"] and info["Labels"].get("arca.node") == record["cluster"],
            "Сеть " + net + " имеет другого владельца или внешнее подключение.")
    participants = {c["Name"] for c in (info.get("Containers") or {}).values()}
    require(participants <= {AGENT, record["host"]}, "В сети " + net + " обнаружен посторонний контейнер.")
    return info


def attached(container, network):
    return network in json.loads(inspect(container, "{{json .NetworkSettings.Networks}}"))


def connect(name, record, create=False):
    info = network_info(name, record, create)
    require(info, "Не найден выделенный мост. Повторите подключение узла " + name + ".")
    for container in (record["host"], AGENT):
        if not attached(container, info["Name"]):
            docker("network", "connect", info["Name"], container)
    subnet = info["IPAM"]["Config"][0]["Subnet"]
    require(re.fullmatch("[0-9.]+/[0-9]+", subnet), "У выделенной сети нет IPv4.")
    return subnet


def role_oid(host):
    value = sql(host, "SELECT oid,rolsuper,rolcreaterole,rolreplication,rolbypassrls,EXISTS(SELECT 1 FROM pg_auth_members WHERE member=r.oid) FROM pg_roles r WHERE rolname='arca_worker';")
    if not value:
        return ""
    require(value.endswith("|f|f|f|f|f"), "Обнаружена роль с лишними правами. Автоматическое изменение запрещено.")
    return value.split("|")[0]


def read_rules(host):
    path = sql(host, "SHOW hba_file;")
    require(path.startswith("/"), "Не определён файл правил PostgreSQL.")
    rules = docker("exec", "-u", "postgres", host, "cat", path, raw=True)
    return path, rules


def replace_rules(host, path, content):
    docker("exec", "-i", "-u", "postgres", host, "sh", "-ec", """
file=$1
tmp=$(mktemp "$file.XXXXXX")
trap 'test ! -f "$tmp" || rm "$tmp"' EXIT
cat >"$tmp"
chmod 600 "$tmp"
mv "$tmp" "$file"
""", "rules", path, data=content,
           message="Не удалось заменить pg_hba.conf. Нужен доступ на запись к каталогу данных.")
    require(sql(host, "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL;") == "0"
            and sql(host, "SELECT pg_reload_conf();") == "t", "PostgreSQL отклонил правила доступа.")


def change_hba(name, record, subnet=None):
    host = record["host"]
    path, original = read_rules(host)
    begin = "# ARCA NODE " + name + " BEGIN\n"
    end = "# ARCA NODE " + name + " END\n"
    base = original
    if begin in original or end in original:
        require(original.startswith(begin) and original.count(begin) == original.count(end) == 1,
                "Изменена разметка блока ARCA. Сверьте pg_hba.conf вручную.")
        base = original.split(end, 1)[1]
    require(not any(line.startswith("# ARCA ") for line in base.splitlines()), "Найдена другая конфигурация ARCA.")
    block = ""
    if subnet:
        block = (begin + "local all arca_worker reject\n"
                 + "host " + ",".join(record["databases"]) + ",/^arca_test_[a-z0-9_]+$ arca_worker "
                 + subnet + " scram-sha-256\n"
                 + "host all arca_worker all reject\n"
                 + "host all all " + subnet + " reject\n" + end)
    if block + base != original:
        try:
            replace_rules(host, path, block + base)
        except Problem:
            replace_rules(host, path, original)
            raise


def set_role(host, dbs, password=None):
    if password is None:
        sql(host, "ALTER ROLE arca_worker NOLOGIN NOCREATEDB PASSWORD NULL;")
    else:
        docker("exec", "-i", "-u", "postgres", "-e", "PGOPTIONS=-c password_encryption=scram-sha-256",
               host, "psql", "-Xq", "-U", "postgres", "-d", "postgres", "-v", "ON_ERROR_STOP=1",
               "-c", r"\password arca_worker", data=(password + "\n") * 2,
               message="Не удалось установить пароль служебной роли.")
    action, direction = ("GRANT", "TO") if password else ("REVOKE", "FROM")
    for db in dbs:
        sql(host, "\n".join(f"{action} {what} {direction} arca_worker;" for what in (
            'CONNECT ON DATABASE :"DBNAME"', "USAGE ON SCHEMA public",
            "SELECT ON ALL TABLES IN SCHEMA public", "SELECT ON ALL SEQUENCES IN SCHEMA public")), db)
    if password:
        sql(host, "ALTER ROLE arca_worker LOGIN CREATEDB;")


def probe(row):
    # Проверяем результат DNS до передачи пароля. Одинаковые алиасы в разных сетях опасны.
    network = "arca-node-" + row["name"]
    address = json.loads(inspect(row["host"], "{{json .NetworkSettings.Networks}}"))[network]["IPAddress"]
    addresses = docker("exec", AGENT, "getent", "hosts", row["host"],
                       message="Контейнер не виден агенту. Проверьте сеть " + network + ".")
    require(address and {line.split()[0] for line in addresses.splitlines()} == {address},
            "Неоднозначный адрес контейнера. Устраните совпадение сетевых имён до подключения.")
    for db in row["databases"]:
        # Даже при успешной выгрузке схемы у новой последовательности может не быть SELECT.
        missing = sql(row["host"], """
            SELECT count(*) FROM pg_class c JOIN pg_namespace n ON c.relnamespace=n.oid
            WHERE n.nspname='public' AND (
                (c.relkind IN ('r','p','m') AND NOT has_table_privilege('arca_worker',c.oid,'SELECT'))
                OR (c.relkind='S' AND NOT has_sequence_privilege('arca_worker',c.oid,'SELECT')));
        """, db)
        require(missing == "0", "Недоступны объекты public (" + missing + ") в базе " +
                row["name"] + "/" + db + ". Сверьте таблицы и последовательности. " +
                "Для выдачи чтения существующим объектам повторите nodes.py --name " + row["name"] + ".")
        for attempt in range(4):
            try:
                docker("exec", "-i", AGENT, "sh", "-ec",
                       'IFS= read -r PGPASSWORD; export PGPASSWORD PGCONNECT_TIMEOUT=5; '
                       'pg_dump -w -h "$1" -U arca_worker -Fc --schema-only -d "$2" >/dev/null',
                       "probe", row["host"], db, data=row["password"] + "\n",
                       message="Нет доступа к " + row["name"] + "/" + db + ". Проверьте сеть и роль.")
                break
            except Problem:
                if attempt == 3:
                    raise
                time.sleep(.4)
        print("Проверено чтение схемы " + row["name"] + "/" + db)


def ensure_idle(result, name, removing):
    prefix = name + "/"
    require(not any(j["db"].startswith(prefix) and j["state"] in ("queued", "running") for j in result["jobs"] or []),
            "Дождитесь завершения заданий этого узла.")
    if removing:
        scheduled = [s["db"] for s in result["schedules"] or [] if s["db"].startswith(prefix)]
        require(not scheduled, "Откройте расписание каждой базы и выключите его для " +
                ", ".join(scheduled) + ". Затем повторите отключение узла.")
        scopes = [r["scope"] for r in result["rules"] or []
                  if r["scope"] == "node:" + name or r["scope"].startswith("db:" + prefix)]
        require(not scopes, "В разделе «Правила хранения» выберите «Наследовать» и сохраните " +
                "для каждого уровня (" + ", ".join(scopes) + "). Затем повторите отключение узла.")


def validate_rpc(name, dbs):
    result = status()
    keys = {name + "/" + d for d in dbs}
    by_node = {n["name"]: set(n["databases"]) for n in result["nodes"]}
    require((keys and by_node.get(name) == keys or not keys and name not in by_node)
            and {key for key in result["databases"] if key.startswith(name + "/")} == keys,
            "Агент не подтвердил изменение узла. Проверьте версию ARCA и формат nodes.json.")


def attach(state, records, name, record, image, rows):
    host, dbs = record["host"], record["databases"]
    current = next((r for r in rows if r["name"] == name), None)
    password = current["password"] if current else secrets.token_hex(32)
    row = dict(name=name, host=host, user=ROLE, password=password, databases=dbs)
    record["phase"] = "preparing"
    records[name] = record
    save(state, records)
    subnet = connect(name, record, True)
    change_hba(name, record, subnet)
    if not role_oid(host):
        sql(host, "CREATE ROLE arca_worker NOLOGIN;")
        record["role"] = role_oid(host)
        save(state, records)
    require(record.get("role") and role_oid(host) == record["role"], "Владелец роли изменился.")
    set_role(host, dbs, password)
    probe(row)
    updated = [row if r["name"] == name else r for r in rows] if current else rows + [row]
    try:
        if updated != rows:
            write_secret(image, updated)
        validate_rpc(name, dbs)
    except Problem:
        write_secret(image, rows)
        raise
    record["phase"] = "active"
    save(state, records)
    print("Узел " + name + " доступен. Агент продолжает работу без перезапуска.")


def detach(state, records, name, record, image, rows):
    records[name] = record
    record["phase"] = "removing"
    save(state, records)
    if any(r["name"] == name for r in rows):
        updated = [r for r in rows if r["name"] != name]
        try:
            write_secret(image, updated)
            validate_rpc(name, [])
            # За время записи клиент мог успеть назначить узлу расписание или правило.
            ensure_idle(status(), name, True)
        except Problem:
            write_secret(image, rows)
            record["phase"] = "active"
            save(state, records)
            raise
    host = record["host"]
    if record.get("role") and role_oid(host):
        require(record["role"] == role_oid(host), "Роль заменена. Автоматический отзыв прав остановлен.")
        set_role(host, record["databases"])
    change_hba(name, record)
    info = network_info(name, record)
    if info:
        net = info["Name"]
        for obj in (AGENT, host):
            if attached(obj, net):
                docker("network", "disconnect", net, obj)
        docker("network", "rm", net)
    record["phase"] = "removed"
    save(state, records)
    print("Отключён только узел " + name + ". Архивы, данные и владелец тестовых баз сохранены.")


def validate_records(records, rows, primary):
    expected = {n for n, r in records.items() if r["phase"] == "active"}
    actual = {r["name"] for r in rows}
    require(expected <= actual, "Потеряны настройки узла. Проверьте том arca-secret и его резервную копию.")
    for row in rows:
        name = row["name"]
        record = records.get(name)
        require(record and record["phase"] != "removed" and name != primary
                and record["host"] == row["host"] and record["databases"] == row["databases"]
                and row["user"] == ROLE and re.fullmatch("[0-9a-f]{64}", row["password"]),
                "Реестр отличается от nodes.json. Сверьте оба экземпляра, не перезаписывая файл доступа.")


def main_phase(phase, records, rows):
    for name, record in records.items():
        if record["phase"] == "removed":
            continue
        require(record["phase"] == "active", "Завершите подключение или откат узла " + name + ".")
        validate(name, record["databases"])
        host = record["host"]
        require(cluster_id(host) == record["cluster"] and role_oid(host) == record["role"],
                "Подменён контейнер или служебная роль узла " + name + ".")
        info = network_info(name, record)
        require(info, "Пропала сеть узла " + name + ". Повторите подключение через nodes.py.")
        if phase == "reconnect":
            connect(name, record)
        if phase == "check":
            require(all(attached(c, info["Name"]) for c in (AGENT, host)),
                    "Проверьте подключение к сети узла " + name + ".")
            probe(next(r for r in rows if r["name"] == name))
            validate_rpc(name, record["databases"])
    if phase == "check":
        print("Дополнительные узлы проверены.")


def run(args):
    os.umask(0o077)
    state = Path(args.state)
    require(state.is_absolute() and state.is_dir() and not state.is_symlink()
            and (state / "owned").is_file() and (state / "bases").is_file(),
            "Сначала завершите установку arca.sh. Для нестандартного каталога укажите --state.")
    primary = (state / "owned").read_text().strip()
    primary_cluster = (state / "cluster").read_text().strip()
    require(primary_cluster.isdigit(), "Проверьте состояние основного кластера.")
    record_file = state / "nodes-registry.json"
    records = json.loads(record_file.read_text()) if record_file.exists() else {}
    label = "arca-install-" + primary
    require(docker("volume", "inspect", "-f", '{{index .Labels "arca.owner"}}', "arca-secret") == label,
            "Том доступа принадлежит другой установке.")
    if args.main_phase == "preflight":
        image = args.image or "arca-agent:dev"
    else:
        require(inspect(AGENT, '{{index .Config.Labels "arca.owner"}}') == label,
                "Агент принадлежит другой установке.")
        image = inspect(AGENT, "{{.Image}}")
        mounts = json.loads(inspect(AGENT, "{{json .Mounts}}"))
        require(any(m["Destination"] == "/run/arca" and m.get("Name") == "arca-secret"
                    and not m["RW"] for m in mounts), "Проверьте подключение тома arca-secret только для чтения.")
    rows = read_secret(image)
    validate_records(records, rows, primary)
    if args.main_phase or args.check:
        main_phase(args.main_phase or "check", records, rows)
        return
    result = status()
    primary_names = {n["name"] for n in result["nodes"] if "/" not in "".join(n["databases"])}
    require(primary_names == {primary}, "Имя основного узла отличается от PGHOST. Проверьте установку.")
    if not args.yes:
        print("Подключённые узлы", ", ".join(sorted(r["name"] for r in rows)) or "нет")
        if not args.rollback:
            print(docker("ps", "--format", "{{.Names}}  {{.Image}}  {{.Networks}}"))
    name = args.name or (input("Имя узла в ARCA: ").strip() if not args.yes else "")
    require(name and name != primary, "Нужно отдельное имя узла, отличное от PGHOST.")
    prev = records.get(name)
    if args.rollback:
        require(prev and prev["phase"] != "removed", "Такой узел не подключён.")
    host = args.db or (prev and prev["host"]) or (input("Контейнер PostgreSQL 16: ").strip() if not args.yes else "")
    require(host and host not in (AGENT, primary), "Укажите дополнительный контейнер --db.")
    ident = cluster_id(host)
    require(ident != primary_cluster, "Это основной кластер.")
    require(prev is None or (prev["host"] == host and prev["cluster"] == ident),
            "Имя узла закреплено за другим кластером. Проверьте Compose и том данных.")
    for key, other in records.items():
        if key != name:
            require(ident != other["cluster"] and host != other["host"], "Этот кластер уже закреплён за другим именем.")
    dbs = args.databases.split(",") if args.databases else (prev and prev["databases"])
    if not dbs and not args.yes:
        print(sql(host, "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY 1;"))
        dbs = input("Разрешённые базы через запятую: ").strip().split(",")
    validate(name, dbs)
    require(not prev or prev["databases"] == dbs or prev["phase"] == "removed",
            "Перед изменением списка баз отключите узел.")
    record = dict(prev or {}, host=host, cluster=ident, databases=dbs)
    require(not prev or prev["phase"] != "removing" or args.rollback, "Сначала завершите откат узла.")
    for db in dbs:
        require(sql(host, "SELECT current_database();", db) == db, "Не найдена база " + db + ".")
    role = role_oid(host)
    require(not role or role == record.get("role"), "Роль arca_worker принадлежит другой установке.")
    if not prev:
        require("# ARCA " not in read_rules(host)[1], "Обнаружены сторонние правила ARCA.")
    network_info(name, record)
    ensure_idle(result, name, args.rollback)
    print("Узел", name, "в контейнере", host, "с базами", ", ".join(dbs))
    if args.rollback:
        print("Из агента исчезнут базы узла. Служебный вход отключится, мост будет удалён. Данные сохранятся.")
    else:
        print("Добавится внутренняя сеть arca-node-" + name + ". Агент получит чтение public и право CREATEDB.")
        print("Перечитаются правила PostgreSQL. Службу и агент перезапускать не нужно.")
    if not args.yes and input("Применить изменения? Напишите да: ").strip() != "да":
        print("Отменено без изменений.")
        return
    ensure_idle(status(), name, args.rollback)
    (detach if args.rollback else attach)(state, records, name, record, image, rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", default="/etc/arca", help="каталог основной установки")
    parser.add_argument("--name", help="имя узла в приложении")
    parser.add_argument("--db", help="контейнер PostgreSQL 16")
    parser.add_argument("--databases", help="базы через запятую")
    parser.add_argument("--rollback", action="store_true", help="отключить указанный узел")
    parser.add_argument("--yes", action="store_true", help="применить без дополнительного вопроса")
    parser.add_argument("--check", action="store_true", help="проверить дополнительные узлы")
    parser.add_argument("--main-phase", choices=["preflight", "reconnect", "check"], help=argparse.SUPPRESS)
    parser.add_argument("--image", help=argparse.SUPPRESS)
    args = parser.parse_args()
    with Path(__file__).with_name("arca.sh").open() as master:
        # Вызов из arca.sh уже защищён той же блокировкой.
        if not args.main_phase:
            fcntl.flock(master, fcntl.LOCK_EX | fcntl.LOCK_NB)
        require(not (args.check and args.rollback), "Откат и проверка выполняются раздельно.")
        run(args)


if __name__ == "__main__":
    try:
        main()
    except Problem as e:
        sys.exit("Ошибка. " + str(e))
    except BlockingIOError:
        sys.exit("Мастер уже выполняется. Дождитесь его завершения.")
    except (KeyboardInterrupt, EOFError):
        sys.exit("Мастер прерван. Проверьте состояние узла перед повтором.")
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired):
        sys.exit("Сбой доступа или формата данных. Проверьте Docker, реестр и права. Повторите команду либо выполните откат.")
