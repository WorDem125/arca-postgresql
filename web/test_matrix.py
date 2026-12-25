"""Матрица нажатий в Chromium. Собираются имена действий, без полей формы и сетевых данных."""
from collections import Counter
import re
from pathlib import Path

from playwright.sync_api import sync_playwright
import test_navigation_ui
import test_management_ui
import test_recovery_ui
import test_protection_ui


def run(browser):
    actions=set(re.findall(r'case "([a-zA-Z]+)":',Path("static/app.js").read_text()))
    extras={"отмена","крестик","ввод","отправка","файл","календарь","справка","к добавлению"}
    counts={}

    def prepare(context):
        def count(name):
            if name in actions or name in extras:
                tally[name]+=1
        context.expose_function("registerClick",count)
        context.add_init_script("""
        document.addEventListener("click", event=>{
            if(!event.isTrusted)return;
            const b=event.target.closest('button,summary');
            if(!b)return;
            let name=b.dataset.action;
            if(name==="close"&&b.closest("form"))name="отмена";
            if(name==="close"&&b.closest("#modal > .spread"))name="крестик";
            if(!name){
              if(b.id==="chooseCode")name="файл";
              else if(b.id==="reuseStore")name="к добавлению";
              else if(b.matches("summary"))name="справка";
              else if(b.closest(".calendar"))name="календарь";
              else if(b.type==="submit")name=b.closest("#login")?"ввод":"отправка";
            }
            if(name)window.registerClick(name);
        },true);
        """)

    for test in (test_navigation_ui,test_management_ui,test_recovery_ui,test_protection_ui):
        tally=Counter()
        if test is test_protection_ui:
            test.test(browser,prepare)
        else:
            context=browser.new_context(locale='ru-RU',timezone_id='Asia/Vladivostok',
                                        viewport=dict(width=1400,height=1000),service_workers="block")
            prepare(context)
            page=context.new_page()
            page.set_default_timeout(8500)
            test.test(page)
            context.close()
        counts[test.__name__]=tally
    print("Кнопки data-action",len(actions))
    print("Действие",*counts,sep="\t")
    for item in sorted(actions|extras):
        print(item,*[n[item] for n in counts.values()],sep="\t")
    missing=actions-set().union(*counts.values())
    if missing:
        raise AssertionError("Без нажатия "+", ".join(sorted(missing)))


if __name__=="__main__":
    with sync_playwright() as pw:
        browser=pw.chromium.launch(headless=True)
        try:
            run(browser)
        finally:
            browser.close()
