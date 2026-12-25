"""Проверка навигации и отмены на синтетических данных. Все команды API остаются внутри браузера."""
import os
from playwright.sync_api import sync_playwright
from test_management_ui import fixture
from import_lab import URL, ROOT


def test(page):
    state = fixture()
    state['encryption']='off'
    original = state['archives'][1]
    latest = dict(original,id='c'*32,created='2026-12-24T16:30:25Z',restoredAt='',restored='')
    state['archives'].append(latest)
    profiles={'example':dict(name='Учебный сервер'),'second':dict(name='Проверка доступа')}
    changes=[]
    errors=[]
    access=False
    failed=True

    def fake(route):
        nonlocal failed,access
        b=route.request.post_data_json
        action=b['action']
        if action=='login':
            if b['code']=='ошибка':
                return route.fulfill(status=401,json=dict(error='Проверьте код'))
            return route.fulfill(json=dict(token='model',seconds=3600))
        if action=='logout':
            return route.fulfill(json={})
        if action=='profiles':
            return route.fulfill(json=profiles)
        if action=='remove':
            changes.append(action)
            del profiles[b['pid']]
            return route.fulfill(json={})
        if action!='rpc':
            errors.append(action)
            return route.abort()
        cmd=b['cmd']
        op=cmd['op']
        if b['pid']=='second' and not access:
            if b.get('otp'):
                access=True
            else:
                return route.fulfill(status=428,json=dict(error='Нужен код SSH'))
        if op!='status':
            changes.append(op)
        if op=='schedule':
            state['schedules']=[s for s in state['schedules'] if s['db']!=cmd['db']]
            if cmd['minutes']:
                state['schedules'].append(cmd)
        if op=='storeTest' and failed:
            failed=False
            return route.fulfill(status=422,json=dict(error='Проверьте права на бакет'))
        return route.fulfill(json=state)

    def button(action,key=None,area=''):
        query='button[data-action="'+action+'"]'+('[data-id="'+key+'"]' if key else '')
        page.locator(area+' '+query).first.click()

    def photo(name):
        if os.environ.get('ARCA_UX')=='1':
            page.screenshot(path=str(ROOT/'Проверки'/'Снимки'/('Web-UX-'+name+'.png')))

    def closed():
        page.wait_for_selector('#modal[open]',state='hidden')
        page.wait_for_timeout(70)

    def cross():
        button('close',area='#modal > .spread')
        closed()

    def cancel():
        button('close',area='#modal form')
        closed()

    def submit():
        page.click('#modal [type=submit]')
        closed()

    def resized(width):
        page.set_viewport_size(dict(width=width,height=620 if width<1000 else 940))

    def fit(width):
        assert page.evaluate('document.documentElement.scrollWidth<=innerWidth'),width
        assert page.evaluate("!modal.open || modal.scrollWidth<=modal.clientWidth"),width

    page.route('**/api',fake)
    page.on('pageerror',lambda error:errors.append(type(error).__name__))
    page.goto(URL)
    with page.expect_file_chooser() as picker:
        page.click('#chooseCode')
    picker.value.set_files(dict(name='ошибка',mimeType='text/plain',buffer=b''))
    page.wait_for_selector('#login .err:not(:empty)')
    page.fill('#code','ошибка')
    page.click('#login .primary')
    page.wait_for_selector('#login .err:has-text("Проверьте код")')
    page.fill('#code','пример')
    page.click('#login .primary')
    page.wait_for_selector('.item.overview[data-connected=true]')
    for selection in ('attention','ok','offline','all'):
        page.select_option('#filter',selection)
        assert page.locator('.item.overview[data-connected]').count()>0
    button('open','second:')
    button('otp')
    cancel()
    button('otp')
    page.fill('[name=otp]','тест')
    submit()
    assert access
    button('home',area='header')
    button('panel','containers')
    button('choose','example')
    button('db','orders')
    assert 'arca_test_demo' in page.locator('.feature').inner_text()
    assert latest['id'][:8] in page.locator('.latest').inner_text()
    photo('01-две-копии')
    button('details',area='.feature')
    assert original['id'] in page.locator('#modal').inner_text()
    button('recovery')
    button('details',area='#modal')
    assert original['id'] in page.locator('#modal').inner_text()
    cross()
    button('details',area='.latest')
    assert latest['id'] in page.locator('#modal').inner_text()
    page.go_back()
    closed()
    assert page.locator('.feature').count()==1
    button('tab','jobs')
    page.go_back()
    page.wait_for_selector('.tabs .on[data-id=archives]')
    page.go_forward()
    page.wait_for_selector('.tabs .on[data-id=jobs]')
    page.go_back()
    page.go_back()
    page.wait_for_selector('section.node')
    page.go_forward()
    page.wait_for_selector('.feature')
    assert not changes
    print('Неподходящий файл, ошибка кода, вход, четыре фильтра, второй фактор, отмена и повтор. Архив восстановления и последняя копия различаются. Возврат из паспорта, назад и вперёд без изменения данных.')
    for width in (320,375,390,500,680,760,768,990,1024,1440):
        resized(width)
        fit(width)
        button('details',area='.feature')
        fit(width)
        page.evaluate("modal.scrollTop=modal.scrollHeight")
        assert page.evaluate("modal.querySelector('button').getBoundingClientRect().top>=0")
        assert page.evaluate("modal.querySelector('button').getBoundingClientRect().bottom<=innerHeight")
        cross()
        if width==320:
            photo('02-узкое-окно')
    resized(375)
    for action in ('backup','schedule','editRule'):
        button(action)
        cancel()
    for action in ('restore','verify','copy'):
        button('details',area='.feature')
        button(action,area='#modal')
        cancel()
    button('tab','config')
    button('remove')
    cancel()
    assert not changes
    button('tab','schedule')
    button('schedule',area='.pad')
    if page.locator('.calendar button').count():
        page.click('.calendar button')
        page.keyboard.press('Escape')
        if not page.locator('#modal[open]').count():
            button('schedule',area='.pad')
    page.fill('[name=day]','31.02.2035')
    page.click('#modal [type=submit]')
    page.wait_for_selector('#modal .err:not(:empty)')
    assert not changes
    page.fill('[name=day]','20.02.2035')
    page.fill('[name=clock]','13:25')
    page.fill('[name=minutes]','42')
    page.select_option('[name=storage]','auto')
    submit()
    assert state['schedules'][-1]['minutes']==42
    button('stop')
    cancel()
    button('stop')
    submit()
    assert changes==['schedule','schedule']
    print('Десять ширин. Прокрутка архива и крестик, отмена создания, расписания, правила, восстановления, проверки, копирования, удаления профиля. Неверная дата, исправление, отключение расписания.')
    button('panel','stores')
    button('newStore')
    page.click('.guide summary')
    page.evaluate("modal.scrollTop=modal.scrollHeight")
    photo('03-прокрутка')
    cross()
    button('encryption')
    cancel()
    button('storeInfo','third')
    button('rename')
    cancel()
    button('storeInfo','third')
    button('keys')
    cancel()
    button('storeInfo','third')
    button('toggle')
    cancel()
    assert changes==['schedule','schedule']
    button('testStore','second')
    page.click('#modal [type=submit]')
    page.wait_for_selector('#modal .err:has-text("Проверьте права")')
    submit()
    assert changes[-2:]==['storeTest','storeTest']
    button('openCopy')
    assert 'crm / orders' in page.locator('#modal').inner_text()
    cross()
    button('panel','containers')
    button('editRule','node:crm')
    cancel()
    button('editRule','node:crm')
    page.check('[name=confirm]')
    submit()
    assert changes[-1]=='rule'
    button('panel','stores')
    button('newStore')
    page.fill('[name=name]','Пример')
    page.evaluate('lock("Сеанс завершён")')
    page.fill('#code','пример')
    page.click('#login .primary')
    button('discard')
    assert not page.locator('.draft').count()
    button('home')
    button('server','second')
    button('tab','config')
    button('remove')
    submit()
    assert changes[-1]=='remove' and len(profiles)==1
    button('exit')
    page.wait_for_selector('#login')
    assert not errors,errors
    print('Свёрнутые и раскрытые справки, отмена смены ключей, названия, отключения S3 и шифрования. Ошибка проверки бакета и явный повтор. Открытие проблемной копии, правило контейнера, сброс черновика, удаление учебного профиля и выход.')


if __name__=='__main__':
    with sync_playwright() as pw:
        browser=pw.chromium.launch(headless=True)
        try:
            page=browser.new_page(locale='ru-RU',timezone_id='Asia/Vladivostok',viewport=dict(width=1400,height=1000),service_workers='block')
            page.set_default_timeout(6000)
            test(page)
        finally:
            browser.close()
