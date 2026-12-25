"""Модель браузерных разрешений и агента без запросов к ОС, облаку и рабочим серверам."""
import json
import os
import secrets

from playwright.sync_api import sync_playwright
from import_lab import URL, ROOT
from test_management_ui import fixture


def test(browser,prepare=None):
    context = browser.new_context(locale="ru-RU", timezone_id="Asia/Vladivostok",
        viewport=dict(width=1440,height=980), service_workers="block")
    if prepare:
        prepare(context)
    # Системный интерфейс полностью заменён до открытия страницы.
    context.add_init_script("""
        window.notes=[];window.requests=0;
        window.Notification=class {
            static permission=localStorage.getItem("mock_permission")||"default";
            static async requestPermission(){window.requests++;localStorage.setItem("mock_permission","granted");return this.permission="granted"}
            constructor(title,options){window.notes.push([title,options])}
        };
    """)
    state = fixture()
    state["encryption"]="off"
    secret=secrets.token_urlsafe(27)
    key="d"*32
    changes=[]
    errors=[]

    def job(n,op,status):
        return dict(id=str(n)*32,op=op,db="orders",state=status,message="Служебное сообщение",
                    time="2026-12-24T16:00:00Z")

    state["jobs"]=[job(1,"backup","done"),job(2,"verify","running")]

    def rpc(route):
        b=route.request.post_data_json
        if b["action"]=="login":
            return route.fulfill(json=dict(token="model",seconds=3600))
        if b["action"]=="profiles":
            return route.fulfill(json={"a"*16:dict(name="Учебный пример")})
        cmd=b["cmd"]
        if cmd["op"]=="encryption":
            if set(cmd)!=set("op confirm disabled passphrase".split()) or cmd["confirm"] is not True:
                errors.append("поля команды")
                return route.abort()
            if cmd["passphrase"]!=secret:
                return route.fulfill(status=422,json={"error":"Нужен прежний пароль"})
            changes.append(cmd["disabled"])
            state["encryption"]="off" if cmd["disabled"] else "on"
            state["keyId"]=key
        elif cmd["op"]!="status":
            errors.append("неожиданная отправка")
            return route.abort()
        return route.fulfill(json=state)

    context.route("**/api",rpc)

    def start():
        p=context.new_page()
        p.set_default_timeout(6500)
        p.on("pageerror",lambda e: errors.append(type(e).__name__))
        p.goto(URL)
        p.fill("#code","пример")
        p.click("#login .primary")
        p.wait_for_selector(".item.overview[data-connected=true]")
        return p

    page=start()
    def button(action,key=None):
        selector='[data-action="'+action+'"]'+(('[data-id="'+key+'"]') if key else '')
        page.locator(selector).first.click()

    def photo(name):
        if os.environ.get("ARCA_CAPTURE_MODEL")=="1":
            page.screenshot(path=str(ROOT/"Проверки"/"Снимки"/("Web-модель-"+name+".png")))

    def submit(value,repeat=None,ok=True):
        page.fill("input[name=passphrase]",value)
        if repeat is not None:
            page.fill("input[name=repeat]",repeat)
        page.check("#modal input[type=checkbox]")
        page.click("#modal button[type=submit]")
        if ok:
            page.wait_for_selector("#modal[open]",state="hidden")
        else:
            page.wait_for_selector("#modal .err:not(:empty)")
            assert not page.input_value("input[name=passphrase]")

    button("alerts")
    assert page.evaluate("requests")==0
    assert "Выключены" in page.locator("#modal").inner_text()
    photo("уведомления")
    button("enableAlerts")
    page.wait_for_selector("[data-action=disableAlerts]")
    assert page.evaluate("requests===1 && !notes.length")
    page.keyboard.press("Escape")
    second=start()
    second.evaluate("Notification.permission='granted'")
    state["jobs"][1]["state"]="error"
    state["jobs"].extend([job(3,"backup","done"),job(4,"restore","done"),job(5,"copy","error")])
    page.evaluate("Object.defineProperty(document,'hidden',{value:true,configurable:true});checked[pid||Object.keys(profiles)[0]]=0")
    # Полностью дожидаемся фонового опроса и доставки, не вызывая refresh.
    page.wait_for_selector(".item.overview[data-connected=true]")
    for _ in range(35):
        page.wait_for_timeout(100)
        if page.evaluate("notes.length")==4:
            break
    assert page.evaluate("notes.length===4 && notes.every(([t,x])=>x.silent&&!/orders|Учебный|Служебное/.test(x.body))")
    assert page.evaluate("notes.filter(([t,x])=>x.body.includes('Ошибка')).length===2")
    second.evaluate("sync(Object.keys(profiles)[0])")
    page.evaluate("delete document.hidden")
    page.evaluate("sync(Object.keys(profiles)[0])")
    second.wait_for_timeout(200)
    assert second.evaluate("notes.length")==0 and page.evaluate("notes.length")==4
    second.close()
    button("alerts")
    button("testAlert")
    assert page.evaluate("notes.length===5&&notes[4][1].tag==='arca-test'")
    page.check("#errorsOnly")
    photo("только-ошибки")
    page.keyboard.press("Escape")
    state["jobs"].extend([job(6,"upload","done"),job(7,"verify","error")])
    page.evaluate("sync(Object.keys(profiles)[0])")
    page.wait_for_timeout(200)
    assert page.evaluate("notes.length===6 && notes[5][1].body.includes('Ошибка')")
    button("alerts")
    assert page.is_checked("#errorsOnly")
    page.evaluate("Notification.permission='denied'")
    page.wait_for_selector("#alertOptions .err:has-text('Разрешение отозвано')")
    assert page.evaluate("!localStorage.getItem('arca.notifications')")
    assert not page.locator("[data-action=testAlert]").count()
    page.evaluate("Notification.permission='granted'")
    page.wait_for_selector("[data-action=enableAlerts]")
    assert page.evaluate("!alertsEnabled()")
    button("enableAlerts")
    button("disableAlerts")
    assert page.evaluate("!alertsEnabled()")
    page.keyboard.press("Escape")
    print("Тестовая кнопка не создала задание. При режиме только ошибок показан один результат из двух. Снятие разрешения сбросило настройку, после возврата разрешения нужен явный выбор.")
    page.evaluate("Notification.permission='denied'")
    button("alerts")
    assert "Заблокировано" in page.locator("#modal").inner_text()
    page.keyboard.press("Escape")
    page.evaluate("window.Notification=undefined")
    button("alerts")
    assert "Не поддерживается" in page.locator("#modal").inner_text()
    page.keyboard.press("Escape")
    print("Подставной Notification. Запрос только после нажатия. Без рассылки старых событий. Фоновый опрос, четыре результата, две вкладки, повторов нет. Проверены отключение, отказ и отсутствие поддержки.")

    button("panel","stores")
    button("encryption")
    assert page.locator('#modal input[type=password]').count()==2
    photo("шифрование")
    submit("я"*129,"я"*129,False)
    submit(secret,secret+"x",False)
    assert not changes
    submit(secret,secret)
    assert changes==[False]
    button("encryption")
    assert page.locator('#modal input[type=password]').count()==1
    submit("другой пример пароля",ok=False)
    assert changes==[False]
    submit(secret)
    assert changes==[False,True]
    button("encryption")
    assert page.locator('#modal input[type=password]').count()==1
    submit(secret)
    assert changes==[False,True,False]
    assert page.evaluate("v=>![localStorage,sessionStorage,document.body.innerText,pendingDraft].some(x=>JSON.stringify(x).includes(v))",secret)
    state["archives"][0].update(encrypted=True,keyId=key)
    page.evaluate("sync(pid)")
    button("panel","containers")
    button("db","crm/orders")
    button("details","a"*32)
    assert "Зашифрован" in page.locator("#modal").inner_text()
    button("recovery")
    assert "тот же пароль" in page.locator("#modal").inner_text()
    photo("паспорт")
    with page.expect_download() as downloaded:
        button("saveRecovery")
    raw=downloaded.value.path().read_text()
    card=json.loads(raw)
    assert card["encrypted"] and card["keyId"]==key and secret not in raw
    print("Модель агента. Двойной ввод, длина UTF-8, несовпадение, неправильный пароль, включение и выключение, повторное включение. В JSON только признак шифрования и ID ключа сверх основных полей. Пароль не найден в хранилищах браузера, черновике, видимом тексте и паспорте.")
    for width in (320,390,780,1140,1440):
        page.set_viewport_size(dict(width=width,height=890))
        for mode in ("stores","containers"):
            button("panel",mode)
            button("encryption")
            assert page.evaluate("document.documentElement.scrollWidth<=innerWidth && modal.scrollWidth<=modal.clientWidth"),(width,mode)
            page.keyboard.press("Escape")
    assert not errors,errors
    context.close()

if __name__=="__main__":
    with sync_playwright() as pw:
        browser=pw.chromium.launch(headless=True)
        try:
            test(browser)
        finally:
            browser.close()
