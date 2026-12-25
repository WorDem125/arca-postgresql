"""Локальный клиент ARCA. Браузер не получает ключ SSH и не задаёт команды."""
import base64
import hashlib
import json
import logging
import os
import re
import secrets
import socket
import threading
import time
import tempfile
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import paramiko
import management

logging.getLogger("paramiko").setLevel(logging.CRITICAL)
os.umask(0o077)
STATE = Path("/state")
PROFILES = STATE / "profiles.json"
LOGIN = secrets.token_urlsafe(24)
ORIGIN = "http://127.0.0.1:18774"
LIMIT = 96 * 1024 * 1024
STATE_LIMIT = 4 * 1024 * 1024
BODY_LIMIT = 8192
LOGIN_WINDOW = 30
MAX_FAILURES = 5
attempts = deque()
LOCK = threading.RLock()
SLOTS = threading.BoundedSemaphore(1)
sessions = {}
connections = {}


class Failure(Exception):
    def __init__(self, message, status=400):
        self.status = status
        super().__init__(message)


def private_write(path, value):
    # Создаём отдельный файл с правами 600 и заменяем имя после полной записи.
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", encoding="utf-8", delete=False) as f:
        tmp = Path(f.name)
        try:
            f.write(value)
            f.flush()
            os.fsync(f.fileno())
            tmp.replace(path)
        finally:
            tmp.unlink(missing_ok=True)


def authenticate(code):
    # Веб-клиент доступен на одном компьютере. Ограничение общее для всех его вкладок.
    with LOCK:
        now = time.monotonic()
        while attempts and attempts[0] <= now - LOGIN_WINDOW:
            attempts.popleft()
        if len(attempts) >= MAX_FAILURES:
            wait = int(attempts[0] + LOGIN_WINDOW - now) + 1
            raise Failure(f"Слишком много попыток. Повторите вход через {wait} с.", 429)
        if not isinstance(code, str) or not secrets.compare_digest(LOGIN.encode(), code.encode()):
            attempts.append(now)
            raise Failure("Проверьте код входа из локального файла.", 401)
        attempts.clear()
        if len(sessions) >= 12:
            oldest = min(sessions, key=sessions.get)
            sessions.pop(oldest)
            disconnect(oldest)
        token = secrets.token_urlsafe(32)
        sessions[token] = now + 3600
        return {"token": token, "seconds": 3600}


def require_session(token):
    if sessions.get(token, 0) <= time.monotonic():
        raise Failure("Сеанс завершён. Войдите снова.", 401)


def read_request(headers, stream):
    lengths = headers.get_all("Content-Length", [])
    if "Transfer-Encoding" in headers or len(lengths) != 1 or not re.fullmatch("[0-9]+", lengths[0]):
        raise Failure("Укажите единственный заголовок размера запроса.")
    if len(lengths[0]) > 5 or not 1 <= int(lengths[0]) <= BODY_LIMIT:
        raise Failure("Размер запроса должен быть от 1 до 8192 байт.", 413)
    size = int(lengths[0])
    try:
        raw = stream.read(size)
    except TimeoutError:
        raise Failure("Истекло время получения запроса.", 408) from None
    if len(raw) != size:
        raise Failure("Запрос получен не полностью.")
    try:
        data = json.loads(raw.decode("utf-8"))
    except (ValueError, RecursionError):
        raise Failure("Не удалось прочитать запрос JSON.") from None
    if not isinstance(data, dict) or not isinstance(data.get("action"), str):
        raise Failure("Не указано действие.")
    return data


def load():
    return json.loads(PROFILES.read_text()) if PROFILES.exists() else {}


def save(value):
    private_write(PROFILES, json.dumps(value, ensure_ascii=False, indent=2))


def profile(body):
    result = {}
    for k, pattern in {"host": r"[a-zA-Z0-9._:-]{1,253}", "user": r"[a-z_][a-z0-9_-]{0,31}",
                       "name": r"[\w .—–-]{1,40}"}.items():
        if not isinstance(body.get(k), str):
            raise Failure("Заполните поля профиля.")
        value = body[k].strip()
        if not re.fullmatch(pattern, value):
            raise Failure("Проверьте адрес, имя пользователя и название профиля.")
        result[k] = value
    if not re.fullmatch("[0-9]{1,5}", str(body.get("port", ""))):
        raise Failure("Проверьте номер порта SSH.")
    result["port"] = int(body["port"])
    if not 1 <= result["port"] <= 65535:
        raise Failure("Порт SSH должен быть от 1 до 65535.")
    return result


def fingerprint(key):
    digest = hashlib.sha256(key.asbytes()).digest()
    return "SHA256:" + base64.b64encode(digest).decode().rstrip("=")


def connect(p):
    sock = socket.create_connection((p["host"], p["port"]), timeout=6)
    transport = paramiko.Transport(sock)
    try:
        # По умолчанию на стенде доверяем отпечаткам Ed25519.
        options = transport.get_security_options()
        options.key_types = ("ssh-ed25519",)
        transport.banner_timeout = 6
        transport.auth_timeout = 12
        transport.start_client(timeout=8)
        return transport, fingerprint(transport.get_remote_server_key())
    except Exception:
        transport.close()
        raise


def check_profile(p, stored):
    if not isinstance(p.get("pin"), str) or not re.fullmatch(r"SHA256:[A-Za-z0-9+/]{43}", p["pin"]):
        raise Failure("Нужен отпечаток Ed25519 в формате SHA256.")
    # Сверяем уже известный узел до подключения, даже при другом имени пользователя.
    for item in stored.values():
        endpoint = item["host"].lower().rstrip(".") == p["host"].lower().rstrip(".") and item["port"] == p["port"]
        if endpoint and item["pin"] != p["pin"]:
            raise Failure("Отпечаток отличается от сохранённого. Свяжитесь с администратором.", 409)
        if item["name"] == p["name"] or endpoint and item["user"] == p["user"]:
            raise Failure("Такое имя или подключение уже есть.")


def open_ssh(p, otp):
    transport, received = connect(p)
    try:
        if received != p["pin"]:
            raise Failure("Ключ сервера изменился. Доступ заблокирован. Сверьте отпечаток с администратором.", 409)
        # Приватный ключ остаётся в контейнере. Подпись предлагается только проверенному хосту.
        key = paramiko.Ed25519Key.from_private_key_file("/key")
        methods = transport.auth_publickey(p["user"], key)
        if "keyboard-interactive" in methods:
            if not otp:
                raise Failure("Сервер запрашивает второй фактор SSH.", 428)

            def answer(title, instructions, prompts):
                if len(prompts) != 1 or prompts[0][1]:
                    raise Failure("Сценарий второго фактора не поддерживается.")
                return [otp]
            transport.auth_interactive(p["user"], answer)
        if not transport.is_authenticated():
            raise Failure("Сервер не подтвердил вход по ключу.")
        return transport
    except Exception:
        transport.close()
        raise


def disconnect(token=None, pid=None):
    with LOCK:
        for pair in list(connections):
            if (token is None or pair[0] == token) and (pid is None or pid == pair[1]):
                connections.pop(pair).close()


def clean_expired():
    while True:
        with LOCK:
            for token, expiry in list(sessions.items()):
                if expiry <= time.monotonic():
                    sessions.pop(token)
                    disconnect(token)
        time.sleep(10)


def validate_state(answer):
    incomplete = Failure("Неполное состояние агента. Проверьте версию и обновите данные.", 502)
    if ("encryption" in answer and answer["encryption"] not in ("on","off")) or not isinstance(answer.get("keyId",""),str):
        raise incomplete
    if not isinstance(answer.get("cloud"), bool):
        raise incomplete
    for k in ("databases", "archives", "jobs", "schedules"):
        if k not in answer or answer[k] is not None and not isinstance(answer[k], list):
            raise incomplete
    if not all(isinstance(db, str) for db in answer["databases"] or []):
        raise incomplete
    for k in ("archives", "jobs", "schedules"):
        if any(not isinstance(item, dict) or not isinstance(item.get("db"), str) for item in answer[k] or []):
            raise incomplete
    for a in answer["archives"] or []:
        if type(a.get("encrypted",False)) is not bool or not isinstance(a.get("keyId",""),str):
            raise incomplete
        if not all(type(a.get(k)) is bool for k in ("verified", "toc", "local")):
            raise incomplete
        if (not isinstance(a.get("id"), str) or not re.fullmatch("[0-9a-f]{32}", a["id"])
                or not isinstance(a.get("sha256"), str) or not re.fullmatch("[0-9a-f]{64}", a["sha256"])
                or a.get("cloud") not in ("off", "pending", "ok", "error")):
            raise incomplete


def request_agent(token, pid, command, otp, pending=None):
    if not isinstance(pid, str) or not re.fullmatch("[0-9a-f]{16}", pid):
        raise Failure("Неверный идентификатор профиля.")
    if otp is not None and (not isinstance(otp, str) or len(otp) > 256):
        raise Failure("Проверьте второй фактор SSH.")
    payload = (json.dumps(command, ensure_ascii=False, separators=(",", ":")) + "\n").encode()
    if len(payload) > BODY_LIMIT:
        raise Failure("Команда слишком велика.", 413)
    pair = (token, pid)
    with LOCK:
        p = pending or load().get(pid)
        if not p:
            raise Failure("Профиль отсутствует. Обновите страницу.")
        t = connections.get(pair)
    if not t or not t.is_active():
        t = open_ssh(p, otp)
        with LOCK:
            if token not in sessions or (not pending and pid not in load()):
                t.close()
                raise Failure("Войдите заново.", 401)
            if pair in connections and connections[pair].is_active():
                t.close()
                t = connections[pair]
            else:
                connections[pair] = t
    try:
        with t.open_session(timeout=10) as channel:
            require_session(token)
            is_file = command["op"] == "download"
            limit = LIMIT if is_file else STATE_LIMIT
            # Таймер ограничивает всю передачу, включая ожидание принятия команды SSH.
            timeout = 80 if is_file or command["op"] == "encryption" or command["op"].startswith("store") else 20
            deadline = threading.Timer(timeout, channel.close)
            deadline.daemon = True
            deadline.start()
            try:
                channel.settimeout(timeout)
                channel.exec_command("arca")
                channel.sendall(payload)
                channel.shutdown_write()
                data = bytearray()
                while True:
                    chunk = channel.recv(65536)
                    if not chunk:
                        break
                    data.extend(chunk)
                    if len(data) > limit:
                        raise Failure("Ответ агента превышает лимит. Проверьте объём архива или журнала.", 502)
                if not deadline.is_alive():
                    raise Failure("Время ответа агента истекло. Обновите журнал перед повтором.", 504)
            finally:
                deadline.cancel()
            require_session(token)
            if not data:
                raise Failure("Агент не ответил. Проверьте его установку и права ключа.", 502)
            try:
                answer = json.loads(data)
            except (ValueError, RecursionError):
                raise Failure("Ответ агента неполный. Обновите журнал перед повтором.", 502) from None
            if not isinstance(answer, dict):
                raise Failure("Неверный ответ агента. Обновите состояние.", 502)
            if not is_file and not management.safe_response(answer, command):
                raise Failure("Ответ агента скрыт из-за закрытых полей. Проверьте конфигурацию сервера.", 502)
            if answer.get("error"):
                raise Failure(str(answer["error"])[:300], 422)
            if command["op"] == "download":
                if set(answer) != {"data", "sha256"}:
                    raise Failure("Неожиданный формат архива.")
            else:
                validate_state(answer)
            return answer
    except (OSError, EOFError, paramiko.SSHException):
        disconnect(token, pid)
        raise


def dispatch(token, b):
    action = b["action"]
    if action == "logout":
        with LOCK:
            sessions.pop(token, None)
            disconnect(token)
        return {}
    if action == "profiles":
        return load()
    if action in {"probe", "add"}:
        p = profile(b)
        if action == "probe":
            t, pin = connect(p)
            t.close()
            return {"pin": pin}
        p["pin"] = b.get("pin")
        check_profile(p, load())
        pid = secrets.token_hex(8)
        try:
            request_agent(token, pid, {"op": "status"}, b.get("otp"), p)
            with LOCK:
                profiles = load()
                require_session(token)
                check_profile(p, profiles)
                profiles[pid] = p
                save(profiles)
            return {"pid": pid}
        except Exception:
            disconnect(token, pid)
            raise
    pid = b["pid"]
    if action == "remove":
        with LOCK:
            profiles = load()
            profiles.pop(pid, None)
            save(profiles)
            disconnect(pid=pid)
        return {}
    if action != "rpc":
        raise Failure("Нет такого действия.")
    cmd = b["cmd"]
    op = cmd["op"]
    permitted = {"status": [], "backup": ["db", "requestId", "storage"], "verify": ["id"],
                 "download": ["id"], "upload": ["id"], "restore": ["id", "target", "confirm", "requestId"],
                 "schedule": ["db", "minutes", "next", "storage"]}
    if op in management.FIELDS:
        try:
            management.check_command(cmd)
        except ValueError as exc:
            raise Failure(str(exc)) from None
        return request_agent(token, pid, cmd, b.get("otp"))
    if op not in permitted or set(cmd) - set(permitted[op]) - {"op"}:
        raise Failure("Команда не поддерживается.")
    if op in {"verify", "download", "restore", "upload"} and not re.fullmatch("[a-f0-9]{32}", cmd.get("id", "")):
        raise Failure("Выберите существующий архив из списка.")
    if op in {"backup", "schedule"} and not management.matches(management.DATABASE, cmd.get("db", "")):
        raise Failure("Выберите базу из списка агента.")
    if op == "schedule" and (type(cmd.get("minutes")) is not int or not 0 <= cmd["minutes"] <= 525600):
        raise Failure("Укажите интервал от 1 до 525600 минут. Ноль отключает расписание.")
    if "storage" in cmd and cmd["storage"] not in {"local", "both", "s3", "auto"}:
        raise Failure("Выберите место хранения.")
    if op == "download" and not re.fullmatch("[a-f0-9]{64}", b.get("sha256", "")):
        raise Failure("Обновите сведения об архиве, чтобы получить его контрольную сумму.")
    if "requestId" in cmd and not management.matches(r"[a-zA-Z0-9_-]{1,100}", cmd["requestId"]):
        raise Failure("Некорректный номер запроса. Обновите страницу.")
    if op == "restore" and (cmd.get("confirm") is not True or
                             not re.fullmatch("arca_test_[a-z0-9_]{1,53}", cmd.get("target", ""))):
        raise Failure("Подтвердите восстановление в отдельную тестовую базу.")
    if op != "download":
        return request_agent(token, pid, cmd, b.get("otp"))
    if not SLOTS.acquire(blocking=False):
        raise Failure("Уже идёт скачивание. Дождитесь окончания передачи.", 429)
    try:
        answer = request_agent(token, pid, cmd, b.get("otp"))
        data = base64.b64decode(answer["data"], validate=True)
        if not data or hashlib.sha256(data).hexdigest() != answer["sha256"] or answer["sha256"] != b["sha256"]:
            raise Failure("SHA-256 не совпала. Скачивание остановлено.")
        return data
    finally:
        SLOTS.release()


class LocalServer(ThreadingHTTPServer):
    # Ограничиваем одновременно обслуживаемые сокеты до создания новых потоков.
    slots = threading.BoundedSemaphore(16)

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()

    def handle_error(self, request, client_address):
        # Не пишем параметры подключения и трассировки в журнал контейнера.
        logging.warning("Веб-запрос прерван.")


class Web(BaseHTTPRequestHandler):
    timeout = 10

    def log_message(self, *args):
        pass

    def reply(self, status, value, mime="application/json"):
        if mime == "application/json":
            value = json.dumps(value, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(value)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'self'; base-uri 'none'; frame-ancestors 'none'; object-src 'none'; form-action 'none'")
        self.send_header("Referrer-Policy", "no-referrer")
        if mime == "application/octet-stream":
            self.send_header("Content-Disposition", 'attachment; filename="arca.dump"')
        self.end_headers()
        self.wfile.write(value)

    def do_GET(self):
        files = {"/": ("index.html", "text/html; charset=utf-8"), "/app.js": ("app.js", "text/javascript"),
                 "/protection.js": ("protection.js", "text/javascript"),
                 "/management.js": ("management.js", "text/javascript"),
                 "/style.css": ("style.css", "text/css"), "/stack.svg": ("stack.svg", "image/svg+xml"),
                 "/logo.svg": ("logo.svg", "image/svg+xml")}
        if self.headers.get("Host") not in {"127.0.0.1:18774", "127.0.0.1:8080"} or self.path not in files:
            return self.reply(404, {})
        name, mime = files[self.path]
        self.reply(200, (Path("static") / name).read_bytes(), mime)

    def do_POST(self):
        try:
            if (self.path != "/api" or self.headers.get_all("Host") != ["127.0.0.1:18774"]
                    or self.headers.get_all("Origin") != [ORIGIN] or self.headers.get_content_type() != "application/json"):
                raise Failure("Доступ разрешён только с локального адреса ARCA.", 403)
            body = read_request(self.headers, self.rfile)
            if body["action"] == "login":
                return self.reply(200, authenticate(body.get("code")))
            auth = self.headers.get_all("Authorization", [])
            if len(auth) != 1 or not re.fullmatch(r"Bearer [A-Za-z0-9_-]{43}", auth[0]):
                raise Failure("Войдите в локальную сессию.", 401)
            token = auth[0][7:]
            require_session(token)
            result = dispatch(token, body)
            if body["action"] != "logout":
                require_session(token)
            self.reply(200, result, "application/octet-stream" if isinstance(result, bytes) else "application/json")
        except Failure as e:
            self.reply(e.status, {"error": str(e)})
        except paramiko.AuthenticationException:
            self.reply(403, {"error": "SSH отклонил вход. Проверьте ключ, права и второй фактор."})
        except TimeoutError:
            self.reply(504, {"error": "Истекло время ожидания. Обновите журнал перед повтором."})
        except (OSError, EOFError, paramiko.SSHException):
            self.reply(502, {"error": "Нет связи по SSH. Проверьте сервер и обновите журнал перед повтором."})
        except (TypeError, KeyError, ValueError, AttributeError):
            self.reply(400, {"error": "Проверьте поля запроса и версию агента."})
        except Exception:
            self.reply(500, {"error": "Не удалось обработать ответ. Проверьте состояние агента."})


if __name__ == "__main__":
    for path in (STATE, Path("/key"), PROFILES):
        if path.is_symlink() or (path.exists() and path.stat().st_mode & 0o077):
            raise SystemExit("Проверьте права доступа. Папке состояния нужны права 700, ключу и профилям 600.")
    paramiko.Ed25519Key.from_private_key_file("/key")
    private_write(STATE / "code", LOGIN + "\n")
    threading.Thread(target=clean_expired, daemon=True).start()
    LocalServer(("0.0.0.0", 8080), Web).serve_forever()
