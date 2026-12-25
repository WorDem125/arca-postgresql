"""Подключает учебные узлы, только если их ключи совпадают с локальными эталонами."""
import base64
import hashlib
import json
import os
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[2]
KEYS = Path(os.environ.get("KEYS", ROOT / ".work" / "keys"))
STATE = Path(os.environ.get("ARCA_STATE", ROOT / ".work" / "web" / "state"))
URL = "http://127.0.0.1:18774"


def api(action, token="", **fields):
    payload = json.dumps({"action": action, **fields}).encode()
    req = Request(URL + "/api", data=payload, headers={"Origin": URL, "Authorization": "Bearer " + token,
                                                      "Content-Type": "application/json"})
    try:
        with urlopen(req, timeout=40) as response:
            return json.load(response)
    except HTTPError as exc:
        raise SystemExit(json.load(exc)["error"]) from None


def pin(i):
    public = (KEYS / f"host{i}.pub").read_text().split()[1]
    digest = hashlib.sha256(base64.b64decode(public)).digest()
    return "SHA256:" + base64.b64encode(digest).decode().rstrip("=")


def main():
    token = api("login", code=(STATE / "code").read_text().strip())["token"]
    try:
        existing = api("profiles", token)
        for i, name in enumerate(["Север", "Восток", "Запад"], 1):
            profile = dict(name=name, host="host.docker.internal", port=22430+i, user="arca", pin=pin(i))
            pid = next((key for key, item in existing.items() if item == profile), None)
            if not pid:
                pid = api("add", token, **profile)["pid"]
            state = api("rpc", token, pid=pid, cmd={"op": "status"})
            print(name, "подключён по SSH, базы", ", ".join(state["databases"]))
    finally:
        api("logout", token)


if __name__ == "__main__":
    main()
