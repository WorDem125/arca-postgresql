"""Локальные проверки защитных условий. Сетевые подключения и реальные ключи не нужны."""
from email.message import Message
from io import BytesIO
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase, main
from unittest.mock import MagicMock, Mock, patch

import server as web


class Controls(TestCase):
    def setUp(self):
        web.sessions.clear()
        web.attempts.clear()

    def failure(self, expected, function, *args):
        with self.assertRaises(web.Failure) as error:
            function(*args)
        self.assertEqual(expected, error.exception.status)

    def test_login_window(self):
        with patch.object(web.time, "monotonic", return_value=50) as now:
            for _ in range(web.MAX_FAILURES):
                self.failure(401, web.authenticate, None)
            self.failure(429, web.authenticate, web.LOGIN)
            now.return_value += web.LOGIN_WINDOW
            token = web.authenticate(web.LOGIN)["token"]
            web.require_session(token)
            now.return_value += 3600
            self.failure(401, web.require_session, token)

    def test_restore_request(self):
        cmd = dict(op="restore", id="a"*32, requestId="demo-001", target="arca_test_sample", confirm=True)
        body = dict(action="rpc", pid="b"*16, cmd=cmd)
        with patch.object(web, "request_agent") as agent:
            web.dispatch("demo", body)
            agent.assert_called_once_with("demo", body["pid"], cmd, None)
            agent.reset_mock()
            for value in ("", "c"*101, None, "x y"):
                cmd["requestId"] = value
                self.failure(400, web.dispatch, "demo", body)
            agent.assert_not_called()

    def test_encryption_command(self):
        cmd = dict(op="encryption", disabled=False, passphrase="я"*8, confirm=True)
        body = dict(action="rpc", pid="a"*16, cmd=cmd)
        with patch.object(web, "request_agent") as agent:
            web.dispatch("demo", body)
            agent.assert_called_once_with("demo", body["pid"], cmd, None)
        state = dict(cloud=False, databases=[], jobs=[], schedules=[], archives=[])
        web.validate_state(state)
        web.validate_state(dict(**state, encryption="on",keyId="a"*32))
        self.failure(502, web.validate_state, dict(**state,encryption="unknown"))

    def test_request_size(self):
        data = b'{"action":"profiles"}'.ljust(web.BODY_LIMIT)
        headers = Message()
        headers["Content-Length"] = str(len(data))
        self.assertEqual("profiles", web.read_request(headers, BytesIO(data))["action"])
        self.failure(400, web.read_request, headers, BytesIO(data[:-1]))
        headers.replace_header("Content-Length", str(len(data)+1))
        self.failure(413, web.read_request, headers, BytesIO(data))
        headers["Content-Length"] = str(len(data))
        self.failure(400, web.read_request, headers, BytesIO(data))

    def test_no_key_before_trust(self):
        channel = Mock()
        with patch.object(web, "connect", return_value=(channel, "полученный отпечаток")), \
                patch.object(web.paramiko.Ed25519Key, "from_private_key_file") as read_key:
            self.failure(409, web.open_ssh, {"pin": "другой отпечаток"}, None)
            read_key.assert_not_called()
            channel.auth_publickey.assert_not_called()
            channel.close.assert_called_once()

    def test_known_host(self):
        existing = {"name": "Узел", "host": "test.invalid", "port": 22, "user": "arca", "pin": "SHA256:" + "A"*43}
        candidate = dict(existing, pin="SHA256:" + "B"*43, user="other", host="TEST.invalid.")
        self.failure(409, web.check_profile, candidate, {"a":existing})

    def test_private_file(self):
        with TemporaryDirectory() as temp:
            path = Path(temp) / "code"
            path.write_text("образец")
            path.chmod(0o644)
            web.private_write(path, "новое значение")
            self.assertEqual(0o600, path.stat().st_mode & 0o777)
            self.assertEqual("новое значение", path.read_text())

    def test_cloud_without_disk(self):
        a = dict(id="a"*32, db="demo", sha256="b"*64, local=False, storage="both", cloud="ok",
                 error="На диске нет места", verified=True, toc=True)
        state = dict(databases=["demo"], cloud=True, jobs=[], schedules=[], archives=[a])
        web.validate_state(state)
        a["verified"] = "false"
        self.failure(502, web.validate_state, state)

    def test_truncated_state(self):
        self.failure(502, web.validate_state, dict(databases=[], cloud=True))

    def test_transfer_limits(self):
        web.sessions["session"] = web.time.monotonic()+60
        fake = MagicMock()
        fake.is_active.return_value = True
        channel = fake.open_session.return_value.__enter__.return_value
        channel.recv.return_value = b"12345"
        pair = ("session", "a"*16)
        with patch.dict(web.connections, {pair: fake}), patch.object(web, "STATE_LIMIT", 4):
            self.failure(502, web.request_agent, *pair, {"op":"status"}, None, {"name":"образец"})
            channel.exec_command.assert_called_once_with("arca")
            self.assertEqual(1, channel.recv.call_count)


if __name__ == "__main__":
    main(verbosity=2)
