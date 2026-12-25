# Базовые команды ARCA

Для нескольких контейнеров и S3 см. [дополнения 2.0](API2.md).

SSH команда arca, принудительно /arca rpc через docker exec -i. Один запрос и ответ JSON по строке. Ошибка {"error":"текст"}. Время UTC RFC3339. Все успешные операции кроме download возвращают полный status, обновлять опросом.
{"op":"status"}
{"op":"backup","db":"orders","requestId":"uuid"}
{"op":"verify","id":"..."}
{"op":"restore","id":"...","target":"arca_test_123","confirm":true}
{"op":"upload","id":"..."}
{"op":"schedule","db":"orders","minutes":1440,"next":"..."} (0 отключает)
{"op":"download","id":"..."} -> {"data":"base64","sha256":"..."}
status пример
{"databases":["orders","notes"],"cloud":false,"archives":[{"id":"...","db":"orders","created":"...","size":123,"durationMs":250,"sha256":"...","verified":true,"restored":"arca_test_123","cloud":"off","error":""}],"jobs":[{"id":"...","db":"orders","op":"backup","state":"done","message":"","time":"...","archive":"..."}],"schedules":[{"db":"orders","minutes":1440,"next":"..."}]}
cloud архива off/pending/ok/error. state queued/running/done/error. Массивы могут быть null. target arca_test_[a-z0-9_]+. SSH пользователь arca, ключ ed25519, локальные стенды 127.0.0.1 порты 22431–22433. Web через host.docker.internal. Демо orders, notes.
Расширения backup + schedule поле storage: local / both / s3 (по умолчанию both с бакетом, иначе local). Архив получает local bool, toc bool, restoredAt RFC3339.
