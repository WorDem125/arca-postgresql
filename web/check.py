"""Проверки локального веб-клиента. Существующие задания и базы не изменяются."""
import hashlib
import json
import platform
from datetime import datetime
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from import_lab import URL, STATE, pin


def test():
    code = (STATE / "code").read_text().strip()
    token = ""

    def call(status, action, origin=URL, **payload):
        encoded = json.dumps(dict(action=action, **payload)).encode()
        req = Request(URL + "/api", data=encoded,
                      headers={"Authorization": "Bearer " + token, "Origin": origin,
                               "Content-Type": "application/json"})
        try:
            reply = urlopen(req, timeout=40)
        except HTTPError as exc:
            reply = exc
        with reply:
            assert reply.status == status, (action, reply.status)
            data = reply.read()
            assert code.encode() not in data and b"PRIVATE KEY" not in data
            if reply.headers.get_content_type() == "application/octet-stream":
                return data
            return json.loads(data)

    print(datetime.now().astimezone().isoformat(), platform.machine())
    call(401, "profiles")
    call(401, "login", code="неверный код")
    token = call(200, "login", code=code)["token"]
    call(403, "profiles", origin="https://example.invalid")
    print("Вход без сессии и неверный код → 401, чужой источник → 403")
    try:
        profiles = call(200, "profiles")
        for i, name in enumerate(("Север", "Восток", "Запад"), 1):
            pid = next(k for k, p in profiles.items() if p["name"] == name)
            p = profiles[pid]
            assert p["host"] == "host.docker.internal" and p["port"] == 22430 + i
            assert call(200, "probe", **p)["pin"] == p["pin"] == pin(i)
            s = call(200, "rpc", pid=pid, cmd={"op": "status"})
            assert set(s["databases"]) == {"orders", "notes"}
            print(name, "ключ совпал, orders и notes доступны, архивов", len(s["archives"] or []))
            if i == 2:
                call(409, "add", **{**p, "pin": pin(1)})
                call(400, "rpc", pid=pid, cmd={"op": "restore", "id": "0"*32, "target": "orders", "confirm": True})
                call(400, "rpc", pid=pid, cmd={"op": "restore", "id": "0"*32, "target": "arca_test_check"})
                print("Другой ключ → 409, исходная цель и отсутствие подтверждения → 400")
                for a in (s["archives"] or []):
                    if not a["local"] or not a["verified"] or not a["restoredAt"] or a["size"] > 5000000:
                        continue
                    command = {"op": "download", "id": a["id"]}
                    call(400, "rpc", pid=pid, cmd=command, sha256="0" * 64)
                    data = call(200, "rpc", pid=pid, cmd=command, sha256=a["sha256"])
                    assert hashlib.sha256(data).hexdigest() == a["sha256"]
                    print("Неверный SHA-256 → 400, подтверждённый файл", a["id"], len(data), "Б", a["sha256"])
                    break
    finally:
        call(200, "logout")
    call(401, "profiles")
    print("Повторное использование сессии после выхода → 401")


if __name__ == "__main__":
    test()
