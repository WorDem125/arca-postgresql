"""Модель RPC 2.0 для независимой проверки переходов в браузере без изменения серверов."""
import hashlib
import json
import os
import secrets

from playwright.sync_api import sync_playwright
from import_lab import URL, ROOT


SAMPLE = "Синтетический файл для проверки интерфейса".encode()

def fixture():
    providers = [dict(id="yandex", name="Яндекс", endpoint="https://storage.example.invalid", region="ru-central1"),
                 dict(id="custom", name="Другое S3", endpoint="", region="")]
    stores = [dict(id=k, name=n, provider="custom", endpoint="https://s3.example.invalid", region="test-1",
                   bucket="demo-" + k, managed=k == "default", disabled=False, error="",
                   checked="2026-12-24T16:00:00Z" if k != "third" else "")
              for k, n in [("default", "Основное"), ("second", "Резерв"), ("third", "Запасное")]]
    nodes = [dict(name="db",databases=["orders","notes"]), dict(name="crm",databases=["crm/orders","crm/notes"]),
             dict(name="shop",databases=["shop/orders"])]
    rules = [dict(scope="server", targets=["default"],keep=0),
             dict(scope="node:crm",targets=["second","default"],keep=5),
             dict(scope="db:crm/notes",targets=[],keep=0)]
    a = dict(id="a"*32,prefix="e"*32+"/crm/orders/", db="crm/orders", created="2026-12-24T16:10:00Z", size=len(SAMPLE), durationMs=140,
             sha256=hashlib.sha256(SAMPLE).hexdigest(), verified=True, toc=True, local=False, storage="s3", cloud="error",
             retryAt="2030-01-01T01:01:01Z",targets=["second","default"], replicas={"second":"error","default":"ok"},
             restored="",restoredAt="",error="Не удалось записать одну копию")
    b = dict(id="b"*32, db="orders", created="2026-12-24T15:40:00Z", size=15322, durationMs=124,
             sha256="e"*64, verified=True, toc=True, local=True, storage="both", cloud="ok",
             restored="arca_test_demo",restoredAt="2026-12-24T16:02:00Z",error="")
    return dict(databases=[db for n in nodes for db in n['databases']],nodes=nodes,rules=rules,
                cloud=True,archives=[a,b],jobs=[],schedules=[dict(db="crm/orders",next="2030-01-01T10:00:00Z",minutes=60,storage="local")],stores=stores,providers=providers)


def test(page):
    state = fixture()
    calls, failures = [], []
    profiles={}
    onboarding=[]
    held=[]
    pause=False
    pin="SHA256:"+"A"*43
    access, secret = secrets.token_hex(18), secrets.token_hex(24)

    def simulate(route):
        body = route.request.post_data_json
        action = body["action"]
        if action == "login":
            return route.fulfill(json={"token": "fixture", "seconds": 3600})
        if action == "profiles":
            return route.fulfill(json=profiles)
        if action=="probe":
            onboarding.append("probe")
            return route.fulfill(json={"pin":pin})
        if action=="add":
            assert body["pin"]==pin and body["host"]=="demo.invalid"
            onboarding.append("add")
            profiles["example"]={"name":"Учебный пример"}
            return route.fulfill(json={"pid":"example"})
        if action != "rpc":
            failures.append(action)
            return route.abort()
        cmd = body["cmd"]
        op = cmd["op"]
        if op=="status" and pause:
            held.append(route)
            return
        if op != "status":
            calls.append({k:v for k,v in cmd.items() if k not in ("accessKey","secretKey","passphrase")})
        if "accessKey" in cmd and not (cmd["accessKey"] == access and cmd["secretKey"] == secret):
            failures.append("ключи")
        if op == "download":
            return route.fulfill(body=SAMPLE,content_type="application/octet-stream")
        if op == "rule":
            state["rules"] = [r for r in state["rules"] if r["scope"] != cmd["scope"]]
            if not cmd.get("inherit"):
                state["rules"].append(dict(scope=cmd["scope"],keep=cmd["keep"],targets=cmd["targets"]))
        if op == "storeToggle":
            item=next(s for s in state["stores"] if s["id"]==cmd["storeId"])
            item["disabled"]=cmd["disabled"]
        return route.fulfill(json=state)

    def button(action, key=None, area=""):
        target = f'button[data-action="{action}"]' + (f'[data-id="{key}"]' if key is not None else "")
        page.locator(area+" "+target).first.click()

    def submit():
        page.click("#modal button[type=submit]")
        page.wait_for_selector("#modal[open]",state="hidden")

    def snapshot(name):
        if os.environ.get("ARCA_CAPTURE_MODEL") == "1":
            page.screenshot(path=str(ROOT/"Проверки"/"Снимки"/("Web-2-модель-"+name+".png")))

    def private_entry():
        page.fill("input[name=accessKey]",access)
        page.fill("input[name=secretKey]",secret)

    page.route("**/api", simulate)
    page.on("pageerror", lambda error: failures.append(type(error).__name__))
    page.goto(URL)
    page.fill("#code","пример")
    page.click("#login .primary")
    page.wait_for_selector("h2:has-text('Подключите первый сервер')")
    button("add")
    page.click("#modal .guide summary")
    page.fill("input[name=name]","Учебный пример")
    page.fill("input[name=host]","demo.invalid")
    page.click("#modal button[type=submit]")
    page.fill("input[name=reference]",pin)
    submit()
    assert onboarding==["probe","add"]
    button("home")
    page.wait_for_selector(".item.overview[data-connected=true]")
    print("Первое подключение на модели прошло от пустого профиля до подтверждения отпечатка и списка баз.")
    button("panel","containers")
    assert page.locator("section.node").count()==3
    assert page.locator(".dbline:not(.heading-row)").count()==5
    snapshot("контейнеры")
    button("problems")
    assert page.locator(".dbline:not(.heading-row)").count()==4
    button("problems")
    button("editRule","db:crm/orders")
    assert page.input_value("select[name=mode]")=="inherit"
    page.select_option("select[name=mode]","own")
    page.uncheck("input[name=dest][value=second]")
    page.fill("input[name=keep]","8")
    page.check("input[name=confirm]")
    page.evaluate('lock("Сеанс завершён")')
    page.fill("#code","пример")
    page.click("#login .primary")
    button("resume")
    assert not page.is_checked("input[name=confirm]") and page.input_value("input[name=keep]")=="8"
    page.check("input[name=confirm]")
    assert "По расписанию только на диск" in page.locator("#previewRule").inner_text()
    assert "«По правилу»" in page.locator("#previewRule").inner_text()
    print("Правило S3 предупреждает о расписании только на диск и предлагает режим по правилу.")
    snapshot("правило")
    submit()
    assert calls[-1]==dict(op="rule",scope="db:crm/orders",keep=8,targets=["default"],confirm=True)
    button("editRule","db:crm/orders")
    page.select_option("select[name=mode]","inherit")
    page.check("input[name=confirm]")
    submit()
    assert calls[-1]==dict(op="rule",scope="db:crm/orders",inherit=True,confirm=True)
    print("Контейнеры, фильтр, собственное правило и возврат к наследованию подтверждены.")
    button("db","crm/orders")
    assert "Для S3 выберите «По правилу»" in page.locator("main").inner_text()
    for action in ("backup","schedule","restore","editRule"):
        before=len(calls)
        pause=True
        button("refresh")
        if action=="restore":
            button("details","a"*32)
            button("restore",area="#modal")
            assert "Права исходных пользователей не переносятся." in page.locator("#modal").inner_text()
        elif action=="editRule":
            button(action,"db:crm/orders")
        else:
            button(action)
        assert len(held)==1
        if action=="backup":
            page.click("#modal [type=submit]")
            page.wait_for_selector("#modal .err:has-text('Идёт обновление')")
        pause=False
        missing={**state,"databases":[k for k in state["databases"] if k!="crm/orders"]}
        held.pop().fulfill(json=missing)
        page.wait_for_selector("h2:has-text('Выберите базу заново')")
        assert not page.locator("#modal[open]").count() and len(calls)==before
        assert not page.locator("button[data-action=backup]").count()
        button("refresh")
        button("db","crm/orders")
    print("Запоздалый status убрал crm/orders при открытии копии, расписания, восстановления и правила. Запросов изменения нет, orders автоматически не выбрана.")
    button("schedule")
    page.fill("[name=minutes]","394")
    page.evaluate('lock("Сеанс завершён")')
    page.fill("#code","пример")
    page.click("#login .primary")
    button("resume")
    assert page.input_value("[name=minutes]")=="394"
    page.keyboard.press("Escape")
    print("После прерывания сеанса проверены черновики правила и расписания.")
    button("backup")
    assert page.input_value("select[name=storage]")=="auto"
    submit()
    assert calls[-1]["op"]=="backup" and calls[-1]["db"]=="crm/orders" and calls[-1]["storage"]=="auto"
    button("tab","archives")
    button("details","a"*32)
    assert "Резерв (ошибка)" in page.locator("#modal").inner_text()
    assert "Подтверждено копий в S3 — 1 из 2" in page.locator("#modal").inner_text()
    snapshot("частичный-отказ")
    button("recovery")
    assert "доступ к бакету не требуется" in page.locator("#modal").inner_text()
    assert "Для импорта из S3 подключите бакет" in page.locator("#modal").inner_text()
    with page.expect_download() as downloaded:
        button("saveRecovery")
    card=json.loads(downloaded.value.path().read_bytes())
    assert set(card)==set("version id db prefix sha256 created size targets stores objectKey".split())
    assert card["objectKey"]=="arca/"+"e"*32+"/crm/orders/"+"a"*32+".dump"
    assert card["targets"]==["second","default"] and [x["status"] for x in card["stores"]]==["error","ok"]
    assert all(set(x)==set("id name bucket region endpoint status provider".split()) for x in card["stores"])
    button("details","a"*32)
    assert "11:01:01" in page.locator("#modal").inner_text()
    button("upload",area="#modal")
    assert "Ручной повтор отменит" in page.locator("#modal").inner_text()
    print("В карточке и подтверждении upload показан однократный повтор в часовом поясе браузера и отмена автоматической попытки.")
    submit()
    assert calls[-1]==dict(op="upload",id="a"*32)
    state["archives"][0]["replicas"]["default"]="error"
    button("refresh")
    button("tab","archives")
    page.wait_for_selector(".item .actual:has-text('Основное (ошибка)')")
    button("tab","archives")
    button("details","a"*32)
    assert page.locator('#modal [data-action=upload]').count()==0
    state["archives"][0]["replicas"]["default"]="ok"
    button("verify",area="#modal")
    submit()
    assert calls[-1]==dict(op="verify",id="a"*32)
    print("JSON содержит исходные адреса и статусы. При сбое одной реплики доступен upload, при сбое двух доступен verify.")
    button("tab","archives")
    button("details","a"*32)
    with page.expect_download() as downloaded:
        button("download",area="#modal")
    assert downloaded.value.path().read_bytes()==SAMPLE
    page.keyboard.press("Escape")
    button("details","a"*32)
    button("restore",area="#modal")
    page.check("#modal input[type=checkbox]")
    submit()
    assert calls[-1]["op"]=="restore" and calls[-1]["id"]=="a"*32 and calls[-1]["confirm"]
    print("Один из двух S3 недоступен, локального файла нет. Успешная копия доступна для скачивания и отправки команды восстановления.")
    button("tab","archives")
    button("details","a"*32)
    button("copy")
    assert page.locator("select[name=storeId] option").count()==1
    page.select_option("select[name=storeId]","third")
    submit()
    assert calls[-1]["op"]=="copy" and calls[-1]["storeId"]=="third"
    page.select_option("#nodePicker","db")
    assert "Основное (есть)" in page.locator(".item:not(.head)").first.inner_text()
    print("Передан полный ключ crm/orders. Автовыбор, отдельное копирование и старый архив проверены.")
    button("panel","stores")
    snapshot("хранилища")
    button("newStore")
    page.click("#modal .guide summary")
    assert "привяжите сервисный аккаунт к виртуальной машине" in page.locator("#storeGuide").inner_text()
    assert "В мастере установки агента укажите имя бакета" in page.locator("#storeGuide").inner_text()
    print("Подсказки отличают локальный импорт от S3, привязку сервисного аккаунта от настройки бакета.")
    page.fill("input[name=name]","Черновик")
    page.fill("input[name=bucket]","demo-s3")
    private_entry()
    page.check("[name=accepted]")
    page.evaluate('lock("Сеанс завершён")')
    assert page.evaluate("([a,b])=>[localStorage,sessionStorage,pendingDraft].every(x=>!JSON.stringify(x).includes(a)&&!JSON.stringify(x).includes(b))",[access,secret])
    page.fill("#code","пример")
    page.click("#login .primary")
    button("resume")
    assert page.input_value("input[name=name]")=="Черновик"
    assert page.input_value("input[name=bucket]")=="demo-s3"
    assert not page.input_value("input[name=accessKey]") and not page.input_value("input[name=secretKey]")
    assert not page.is_checked("[name=accepted]")
    page.keyboard.press("Escape")
    print("Смоделировано завершение сессии. После нового входа восстановлены название и бакет без ключей и подтверждения.")
    button("problems")
    assert page.locator(".store-card").count()==2
    button("problems")
    button("storeInfo","default")
    assert page.locator("#modal button[data-action=toggle],#modal button[data-action=keys]").count()==0
    page.keyboard.press("Escape")
    button("testStore","second")
    submit()
    assert calls[-1]==dict(op="storeTest",storeId="second")
    for mode in ("test","add"):
        button("newStore")
        page.fill("input[name=name]","Демо")
        page.fill("input[name=bucket]","demo-s3")
        assert page.input_value("input[name=region]")=="ru-central1"
        page.select_option("select[name=provider]","custom")
        assert not page.input_value("input[name=region]")
        page.fill("input[name=endpoint]","https://example.invalid")
        page.fill("input[name=region]","local")
        if mode=="test":
            page.check("[name=transient]")
            snapshot("добавление")
        assert page.locator('input[name=accessKey][type=password], input[name=secretKey][type=password]').count()==2
        private_entry()
        page.check("[name=accepted]")
        if mode=="test":
            page.click("#modal button[type=submit]")
            page.wait_for_selector("#modalTitle:has-text('Проверка пройдена')")
            page.click("#reuseStore")
            assert page.input_value("input[name=bucket]")=="demo-s3"
            assert not page.input_value("input[name=secretKey]") and not page.input_value("input[name=accessKey]")
            assert not page.is_checked("[name=transient]") and not page.is_checked("[name=accepted]")
            page.keyboard.press("Escape")
            assert calls[-1]["op"]=="storeTest" and "confirm" not in calls[-1]
        else:
            page.click("#modal [type=submit]")
            page.wait_for_selector("#modalTitle:has-text('Хранилище добавлено')")
            assert page.locator("#modal [data-action=panel]").count()==1
            button("editRule","server","#modal")
            page.wait_for_selector("#previewRule")
            page.keyboard.press("Escape")
            print("После подключения веб-клиент предложил назначение баз, проверен переход к правилу сервера.")
            assert calls[-1]["op"]=="storeAdd" and calls[-1]["confirm"]
    button("storeInfo","third")
    button("rename")
    page.fill("input[name=name]","Запас")
    page.check("#modal input[type=checkbox]")
    submit()
    assert calls[-1]==dict(op="storeRename",storeId="third",name="Запас",confirm=True)
    button("storeInfo","third")
    button("keys")
    private_entry()
    page.check("#modal input[type=checkbox]")
    submit()
    assert calls[-1]["op"]=="storeKeys"
    for disabled in (True,False):
        button("storeInfo","third")
        button("toggle")
        page.check("#modal input[type=checkbox]")
        submit()
        assert calls[-1]==dict(op="storeToggle",storeId="third",disabled=disabled,confirm=True)
    assert page.evaluate("([a,b])=>[localStorage,sessionStorage,document.body.innerText].every(x=>!JSON.stringify(x).includes(a)&&!JSON.stringify(x).includes(b))",[access,secret])
    print("Проверка нового и существующего подключения, добавление, замена ключей, отключение и включение прошли на модели. Ключей в хранилищах браузера и видимом тексте нет.")
    for width in [1400, 1140, 992, 780, 620, 390, 320]:
        page.set_viewport_size(dict(width=width,height=870))
        for mode in ("stores","containers"):
            button("panel",mode)
            assert page.evaluate("document.documentElement.scrollWidth")<=width, (width,mode)
    assert not failures, failures
    print("Два раздела на семи ширинах окна, страница без горизонтального переполнения.")


if __name__=="__main__":
    with sync_playwright() as pw:
        browser=pw.chromium.launch()
        try:
            page=browser.new_page(locale="ru-RU",timezone_id="Asia/Vladivostok",viewport=dict(width=1400,height=1000),service_workers="block")
            page.set_default_timeout(4500)
            test(page)
        finally:
            browser.close()
