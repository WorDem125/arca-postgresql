#!/usr/bin/env python3
"""Импорт по паспорту архива на новый доверенный сервер. Запуск администратором."""

import argparse
import json
from pathlib import Path
import re
import subprocess


def fail(message):
    raise SystemExit(message)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("card", type=Path, help="сохранённый JSON из карточки архива")
    parser.add_argument(
        "--db",
        required=True,
        help="имя разрешённой базы на новом сервере, например crm/orders",
    )
    parser.add_argument(
        "--agent", default="arca-agent", help="контейнер агента на этом сервере"
    )
    parser.add_argument("--file", type=Path, help="взять архив с диска вместо S3")
    parser.add_argument(
        "--store", help="идентификатор подключённого хранилища на новом сервере"
    )
    parser.add_argument(
        "--yes", action="store_true", help="подтвердить импорт доверенного архива"
    )
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}", args.agent):
        fail("Проверьте имя агента")
    if args.file and args.store:
        fail("Выберите один источник")
    if args.card.stat().st_size > 65536:
        fail("Файл описания слишком большой")
    card = json.loads(args.card.read_text(encoding="utf-8"))
    if not isinstance(card, dict) or card.get("version") != 1:
        fail("Ожидается паспорт ARCA версии 1")
    aid, sha, prefix = (
        card.get("id", ""),
        card.get("sha256", ""),
        card.get("prefix") or "",
    )
    if not re.fullmatch("[a-f0-9]{32}", aid) or not re.fullmatch("[a-f0-9]{64}", sha):
        fail("Не удалось прочитать ID или SHA-256")
    if prefix and not re.fullmatch(
        "[0-9a-f]{32}/[a-zA-Z0-9_-]{1,80}/[a-z][a-z0-9_]{0,62}/", prefix
    ):
        fail("Недопустимый каталог объекта")
    if card.get("objectKey") != "arca/" + prefix + aid + ".dump":
        fail("Идентификатор не соответствует пути объекта")
    cmd = ["docker", "exec", "-i", args.agent, "/arca"]
    state = json.loads(
        subprocess.check_output(cmd + ["rpc"], input=b'{"op":"status"}\n', timeout=30)
    )
    if args.db not in state["databases"]:
        fail("Целевая база не подключена. Сначала подключите её через мастер.")
    if any(x["id"] == aid for x in state["archives"]):
        fail("Архив уже есть. Откройте его в приложении и проверьте.")
    cmd += ["import", args.db, aid, sha]
    if args.file:
        print("Источник — локальный файл")
        cmd += ["-"]
    else:
        # Адрес из паспорта никогда не становится адресом запроса.
        # Сверяем бакет с уже проверенной администратором конфигурацией.
        matches = [
            v
            for v in state["stores"]
            if not v["disabled"]
            and (not args.store or args.store == v["id"])
            and any(
                (o.get("endpoint"), o.get("bucket"), o.get("region"))
                == (v["endpoint"], v["bucket"], v["region"])
                for o in card.get("stores", [])
            )
        ]
        if len(matches) != 1:
            fail(
                "Подключите нужный бакет и регион в ARCA. При нескольких совпадениях задайте --store с ID нового подключения."
            )
        print("Выбрано подключение", matches[0]["id"])
        cmd += [matches[0]["id"], prefix]
    print("Архив", aid, "SHA-256", sha, "будет зарегистрирован для", args.db)
    if (
        not args.yes
        and input("Паспорт и источник проверены? Введите да для импорта. ") != "да"
    ):
        fail("Отменено")
    if args.file:
        with args.file.open("rb") as src:
            subprocess.run(cmd, stdin=src, check=True)
    else:
        subprocess.run(cmd, stdin=subprocess.DEVNULL, check=True)
    print(
        "Импорт завершён. В ARCA нажмите «Проверить связь» и восстановите архив в отдельную базу."
    )


if __name__ == "__main__":
    try:
        main()
    except (
        OSError,
        ValueError,
        KeyError,
        TypeError,
        AttributeError,
        EOFError,
        subprocess.SubprocessError,
    ):
        fail(
            "Импорт не подтверждён. Проверьте паспорт, доступ к Docker, папку архива и ответы агента."
        )
