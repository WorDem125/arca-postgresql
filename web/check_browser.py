"""Повторяемая проверка стенда в отдельном браузере без создания новых заданий."""
import hashlib
from datetime import datetime
from playwright.sync_api import sync_playwright
from import_lab import URL, STATE


def check(page):
    failures = []
    page.on("pageerror", lambda error: failures.append(type(error).__name__))
    page.set_default_timeout(14000)
    page.goto(URL)
    page.set_input_files("#codeFile", STATE / "code")
    page.wait_for_selector(".overview[data-connected=true]")
    print("Вход по файлу, обзор открыт")
    page.select_option("#filter", "attention")
    page.select_option("#filter", "all")
    page.locator('button[data-action=server]:has-text("Восток")').click()
    page.wait_for_selector(".hero")
    page.locator("button[data-action=db][data-id=orders]").click()
    page.locator('button[data-action=tab][data-id=jobs]').click()
    page.reload()
    page.wait_for_selector('button.on[data-action=tab][data-id=jobs]')
    assert page.locator("h1").inner_text() == "orders"
    assert "Восток" in page.locator("header").inner_text()
    print("После перезагрузки сохранились профиль, база и журнал")
    page.locator('button[data-action=tab][data-id=archives]').click()
    for width in [1400, 1220, 1141, 1050, 991, 950, 768, 735, 520, 390, 360, 320]:
        page.set_viewport_size({"width": width, "height": 844})
        assert page.evaluate("document.documentElement.scrollWidth") <= width
        assert page.evaluate("""[...document.querySelectorAll('.item, .tabs, .item button')]
                                 .every(e=>e.scrollWidth<=e.clientWidth+1)""")
    print("Список архивов на 12 ширинах от 320 до 1400 px без переполнения")
    page.set_viewport_size({"width": 1280, "height": 800})
    archive = page.locator(".feature button[data-action=details]")
    if archive.count():
        archive.click()
        digest = page.locator("#modal code").last.inner_text()
        with page.expect_download(timeout=100000) as response:
            page.locator("#modal button[data-action=download]").click()
        download = response.value
        data = download.path().read_bytes()
        assert digest == hashlib.sha256(data).hexdigest()
        print("Скачано", len(data), "Б, SHA-256", digest)
        page.keyboard.press("Escape")
    page.locator('button[data-action="exit"]').click()
    page.wait_for_selector("#code")
    assert not failures, failures
    print("Выход подтверждён, ошибок сценариев браузера нет")


if __name__ == "__main__":
    print(datetime.now().astimezone().isoformat())
    with sync_playwright() as pw:
        browser = pw.chromium.launch()
        print("Изолированный Chromium", browser.version)
        try:
            check(browser.new_page(timezone_id="Asia/Vladivostok"))
        finally:
            browser.close()
