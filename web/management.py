"""Проверки расширений ARCA 2.0 на границе браузера и агента."""
import re
from urllib.parse import urlsplit

DATABASE = r"(?:[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}/)?[a-z][a-z0-9_]{0,62}"
SCOPE = rf"(?:server|node:[a-zA-Z0-9][a-zA-Z0-9_.-]{{0,62}}|db:{DATABASE})"
ID = r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,99}"
FIELDS = {
    "encryption": {"disabled", "passphrase", "confirm"},
    "rule": {"scope", "targets", "keep", "inherit", "confirm"},
    "storeTest": {"store", "storeId", "accessKey", "secretKey"},
    "storeAdd": {"store", "accessKey", "secretKey", "confirm"},
    "storeRename": {"storeId", "name", "confirm"},
    "storeKeys": {"storeId", "accessKey", "secretKey", "confirm"},
    "storeToggle": {"storeId", "disabled", "confirm"},
    "copy": {"id", "storeId", "requestId"},
}


def matches(pattern, value):
    return isinstance(value, str) and bool(re.fullmatch(pattern, value))


def check_command(cmd):
    op = cmd["op"]
    if op not in FIELDS or set(cmd) - FIELDS[op] - {"op"}:
        raise ValueError("Команда управления не поддерживается.")
    if "confirm" in FIELDS[op] and cmd.get("confirm") is not True:
        raise ValueError("Подтвердите изменение настроек.")
    if op == "encryption":
        if type(cmd.get("disabled")) is not bool:
            raise ValueError("Укажите режим шифрования.")
        phrase = cmd.get("passphrase")
        if (not matches(r"[^\r\n\x00\ufffd\ud800-\udfff]+", phrase) or phrase.strip() != phrase
                or not 16 <= len(phrase.encode("utf-8")) <= 256):
            raise ValueError("Нужен пароль от 16 до 256 байт UTF-8 без переносов строк и пробелов по краям.")
        return
    if op == "rule":
        scope = cmd.get("scope")
        if not matches(SCOPE, scope):
            raise ValueError("Уточните уровень правила.")
        if cmd.get("inherit") is True:
            if scope == "server" or "targets" in cmd or "keep" in cmd:
                raise ValueError("Наследование доступно только контейнеру или базе.")
            return
        targets = cmd.get("targets")
        if not isinstance(targets, list) or len(targets)>12 or not all(matches(ID, i) for i in targets) or len(set(targets)) != len(targets):
            raise ValueError("Выберите хранилища без повторов.")
        if type(cmd.get("keep")) is not int or not 0 <= cmd["keep"] <= 10000:
            raise ValueError("Укажите число копий от 0 до 10 000. Ноль отключает ротацию.")
        return
    if op in {"copy", "storeRename", "storeKeys", "storeToggle"} or "storeId" in cmd:
        if not matches(ID, cmd.get("storeId")):
            raise ValueError("Обновите список хранилищ.")
    if op == "storeRename":
        name = cmd.get("name")
        if not matches(r"[^\x00-\x1f]{1,64}", name) or name.strip() != name:
            raise ValueError("Введите название хранилища длиной до 64 символов.")
        return
    if op == "copy":
        if not matches("[0-9a-f]{32}", cmd.get("id")) or not matches(ID, cmd.get("requestId")):
            raise ValueError("Проверьте выбранный архив.")
        return
    if op == "storeToggle":
        if type(cmd.get("disabled")) is not bool:
            raise ValueError("Укажите новое состояние хранилища.")
        return
    if op == "storeTest" and "storeId" in cmd:
        if len(cmd) != 2:
            raise ValueError("Для проверки существующего хранилища укажите только его идентификатор.")
        return
    if op != "storeKeys":
        store = cmd.get("store")
        if not isinstance(store, dict) or set(store) != {"name", "provider", "endpoint", "region", "bucket"}:
            raise ValueError("Заполните все поля хранилища.")
        if not all(matches(r"[^\x00-\x1f]{1,512}", value) and value == value.strip() for value in store.values()):
            raise ValueError("Уберите лишние пробелы и проверьте поля хранилища.")
        if store["provider"] not in {"yandex", "selectel", "cloudru", "timeweb", "mws", "beget", "custom"}:
            raise ValueError("Выберите поставщика S3.")
        try:
            address = urlsplit(store["endpoint"])
            _ = address.port
        except ValueError:
            raise ValueError("Проверьте адрес хранилища.") from None
        if (not address.hostname or address.scheme not in {"https", "http"} or address.username is not None
                or address.query or address.fragment or address.path not in ("", "/")):
            raise ValueError("Укажите адрес S3 без пути, параметров и данных входа.")
        if address.scheme == "http" and store["endpoint"].rstrip("/") not in {"http://s3a:9000","http://s3b:9000"}:
            raise ValueError("Для внешнего хранилища требуется HTTPS.")
    if not all(matches(r"[^\x00-\x20]{1,1024}", cmd.get(k)) for k in ("accessKey", "secretKey")):
        raise ValueError("Введите оба ключа без пробелов и переносов строк.")


def private_fields(value):
    """Агент вправе вернуть только общедоступные сведения о подключении."""
    if isinstance(value, dict):
        for k, item in value.items():
            if k.lower().replace("_", "") in {"accesskey", "secretkey", "secretaccesskey", "accesskeyid", "password", "passphrase"}:
                return True
            if private_fields(item):
                return True
    elif isinstance(value, list):
        return any(private_fields(item) for item in value)
    return False


def safe_response(data, cmd):
    if private_fields(data):
        return False
    # Не возвращаем введённые значения даже при ошибке промежуточного сервиса.
    secrets = [cmd[k] for k in ("accessKey", "secretKey", "passphrase") if cmd.get(k)]
    if not secrets:
        return True
    def clean(value):
        if isinstance(value, str):
            return not any(key in value for key in secrets)
        if isinstance(value, dict):
            return all(clean(k) and clean(item) for k,item in value.items())
        if isinstance(value, list):
            return all(clean(item) for item in value)
        return True
    return clean(data)
