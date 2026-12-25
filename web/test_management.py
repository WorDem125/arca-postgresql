"""Локальные проверки формата команд без передачи каких-либо ключей агенту."""
from unittest import TestCase, main
from secrets import token_hex
import management


class Management(TestCase):
    def test_encryption(self):
        for disabled in (True, False):
            cmd = dict(op="encryption", disabled=disabled, confirm=True, passphrase="я"*8)
            management.check_command(cmd)
            management.check_command({**cmd, "passphrase":"я"*128})
            for text in ("я"*7, "я"*129, " "*18, " а"*10, "я"*9+" ", "а"*16+"\rб",
                         "а"*16+"\nб","я"*8+"\x00", "я"*8+"\ufffd", "я"*8+"\ud800"):
                with self.assertRaises(ValueError):
                    management.check_command({**cmd, "passphrase":text})
            for diff in (dict(confirm=False),dict(disabled=0),dict(passphrase=None),dict(repeat="x")):
                with self.assertRaises(ValueError):
                    management.check_command({**cmd, **diff})
            self.assertFalse(management.safe_response({"error":cmd["passphrase"]},cmd))
            self.assertFalse(management.safe_response({"items":[{"passphrase":"x"}]},{}))
            self.assertTrue(management.safe_response({"encryption":"on","keyId":"id"}, cmd))

    def test_scopes(self):
        for scope in ("server", "node:crm", "db:orders", "db:crm/notes"):
            management.check_command(dict(op="rule",scope=scope,targets=["default"],keep=0,confirm=True))
        management.check_command(dict(op="rule",scope="db:crm/notes",inherit=True,confirm=True))
        with self.assertRaises(ValueError):
            management.check_command(dict(op="rule",scope="server",inherit=True,confirm=True))
        with self.assertRaises(ValueError):
            management.check_command(dict(op="rule",scope="server",targets=["a","a"],keep=3,confirm=True))
        with self.assertRaises(ValueError):
            management.check_command(dict(op="rule",scope="server",targets=[],keep=10001,confirm=True))

    def test_no_private_response(self):
        cmd = dict(accessKey=token_hex(16),secretKey=token_hex(24))
        self.assertTrue(management.safe_response({"stores":[{"name":"Учебный пример"}]},cmd))
        for key in ("accessKey","secretKey"):
            self.assertFalse(management.safe_response({"stores":[{key:"пример"}]},{}))
            self.assertFalse(management.safe_response({"error":cmd[key]},cmd))

    def test_no_endpoint_credentials(self):
        cmd = dict(op="storeTest",accessKey=token_hex(16),secretKey=token_hex(24),
                   store=dict(provider="custom",name="Пример",bucket="example",region="demo",endpoint="https://example.invalid"))
        management.check_command(cmd)
        for endpoint in ("https://example.invalid?extra", "http://example.invalid", "https://example.invalid/extra"):
            cmd["store"]["endpoint"]=endpoint
            with self.assertRaises(ValueError):
                management.check_command(cmd)

    def test_rename(self):
        cmd = dict(op="storeRename",storeId="demo",name="Запасной",confirm=True)
        management.check_command(cmd)
        for diff in [dict(confirm=False),dict(name="  "),dict(name=""),dict(endpoint="other")]:
            with self.assertRaises(ValueError):
                management.check_command({**cmd,**diff})

    def test_confirm(self):
        for op in ("storeKeys","storeAdd","storeToggle","rule"):
            with self.assertRaises(ValueError):
                management.check_command(dict(op=op,confirm=False))
        management.check_command(dict(op="storeToggle",storeId="example",disabled=True,confirm=True))
        management.check_command(dict(op="storeTest",storeId="example"))
        management.check_command(dict(op="copy",storeId="example",id="d"*32,requestId="sample"))


if __name__=="__main__":
    main(verbosity=2)
