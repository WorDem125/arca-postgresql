"""Изолированная проверка интерфейса. Запросы API завершаются внутри Playwright."""
import hashlib
from playwright.sync_api import sync_playwright

from import_lab import URL

sample = "Синтетический пример".encode()
archive = dict(id="a" * 32, db="notes", sha256=hashlib.sha256(sample).hexdigest(), size=len(sample),
               local=False, storage="both", cloud="ok", error="Мало места на диске сервера",
               verified=True, toc=True, created="2026-12-24T15:00:00Z", durationMs=100)
state = dict(databases=["notes"], cloud=True, jobs=[], schedules=[], archives=[archive])


def test(page):
    commands = []
    errors = []
    valid = True

    def route_local(route):
        msg = route.request.post_data_json
        action = msg["action"]
        if action == "login":
            route.fulfill(json={"token": "fixture", "seconds": 3600})
        elif action == "profiles":
            route.fulfill(json={"fixture": {"name": "Учебный пример"}})
        elif action == "probe":
            route.fulfill(json={"pin": "SHA256:" + "A"*43})
        elif action == "rpc":
            op = msg["cmd"]["op"]
            commands.append(op)
            if op == "status":
                route.fulfill(json=state)
            elif op=="restore":
                cmd=msg["cmd"]
                assert len(cmd["requestId"])==36
                state["jobs"]=[dict(id="b"*32,db="notes",op="restore",target=cmd["target"],requestId=cmd["requestId"],
                                   archive=cmd["id"],state="done",time=archive["created"],message="Готово")]
                route.abort()
            elif op == "backup":
                route.abort()
            elif op == "download":
                route.fulfill(body=sample if valid else b"x"*len(sample), content_type="application/octet-stream")
            else:
                errors.append(op)
                route.abort()
        else:
            errors.append(action)
            route.abort()

    def button(action, area=""):
        page.locator(area + " button[data-action=" + action + "]").first.click()

    page.route("**/api", route_local)
    page.on("pageerror", lambda error: errors.append(type(error).__name__))
    page.goto(URL)
    page.fill("#code", "учебный пример")
    page.click("#login .primary")
    button("server")
    page.wait_for_selector(".notice.warn")
    assert "Копия доступна в S3" in page.locator(".notice.warn").inner_text()
    button("details", ".item")
    assert page.locator("#modal button[data-action=restore]").is_enabled()
    button("restore", "#modal")
    assert page.locator("#modal input[name=target]").is_visible()
    page.keyboard.press("Escape")
    with page.expect_download() as event:
        button("download", ".latest")
    assert event.value.path().read_bytes() == sample
    button("close", "#modal > .flow")
    valid = False
    button("download", ".latest")
    page.wait_for_selector("#modal .err:has-text('Сумма файла в браузере отличается')")
    page.keyboard.press("Escape")
    print("Отказ диска при наличии S3. Предупреждение показано, доступна форма восстановления.")
    print("Синтетический файл принят. Файл того же размера с иной суммой отклонён браузером.")
    button("backup")
    page.click("#modal [type=submit]")
    page.wait_for_selector("#modalTitle:has-text('Результат требует проверки')")
    assert not page.locator("#modal [type=submit]").count()
    button("check", "#modal")
    page.wait_for_selector("#alert:has-text('Связь установлена')")
    assert commands.count("backup") == 1 and commands[-1] == "status"
    assert page.locator('button.on[data-id="jobs"]').count() == 1
    print("После обрыва проверка связи запросила только status и открыла журнал. Повторных заданий нет.")
    button("restore",".feature")
    page.check("#modal input[type=checkbox]")
    page.click("#modal [type=submit]")
    page.wait_for_selector("#modalTitle:has-text('Результат требует проверки')")
    button("check","#modal")
    page.wait_for_selector("#restoreNotice:has-text('Восстановление найдено')")
    page.reload()
    page.wait_for_selector("#restoreNotice:has-text('Восстановление найдено')")
    assert state["jobs"][0]["requestId"] in page.locator("#restoreNotice").inner_text()
    button("restore",".feature")
    assert commands.count("restore")==1 and commands[-1]=="status" and not page.locator("#modal[open]").count()
    button("ackRestore")
    print("После обрыва ответа restore запрос найден по requestId при проверке связи и после обновления вкладки. Отправлен один restore.")
    button("add")
    page.fill("input[name=name]", "Проверка")
    page.fill("input[name=host]", "demo.invalid")
    page.click("#modal [type=submit]")
    page.fill("input[name=reference]", "SHA256:" + "B"*43)
    page.click("#modal [type=submit]")
    page.wait_for_selector("#modal .err:has-text('Отпечатки различаются')")
    print("Несовпадающий эталон заблокировал подключение до отправки add.")
    assert not errors, errors


if __name__ == "__main__":
    with sync_playwright() as pw:
        browser = pw.chromium.launch()
        try:
            page = browser.new_page(locale="ru-RU", timezone_id="Asia/Vladivostok", service_workers="block")
            page.set_default_timeout(5000)
            test(page)
        finally:
            browser.close()
