"use strict";
// Уровни управления относятся к выбранному серверу. История всегда привязана к полному ключу базы.
let panel = ["containers", "stores"].includes(sessionStorage.panel) ? sessionStorage.panel : "";
let onlyProblems = false;
const advanced = (state) => Array.isArray(state?.nodes);
const storeBy = (s, id) => (s?.stores || []).find((x) => x.id === id);
const storeName = (s, id) => storeBy(s, id)?.name || (id === "default" ? "Основное S3" : id);
const dbName = (key) => String(key).split("/").at(-1);
const nodeOf = (s, key) => s?.nodes?.find((n) => n.databases?.includes(key))?.name || key.split("/")[0];
const dbPath = (s, key) => (advanced(s) && key ? `${nodeOf(s, key)} / ${dbName(key)}` : key);
const operatorContext = () =>
  `<div class="notice row">${svg("server")}<strong>${e(profiles[pid].name)}</strong></div>`;
const directRule = (s, scope) => (s?.rules || []).find((r) => r.scope === scope);
const parentScope = (s, scope) =>
  scope.startsWith("db:") ? "node:" + nodeOf(s, scope.slice(3)) : "server";
function ruleFor(s, scope) {
  const direct = directRule(s, scope);
  if (direct) return { ...direct, targets: direct.targets || [] };
  if (scope === "server") return { scope: "server", targets: [], keep: 0 };
  return ruleFor(s, parentScope(s, scope));
}
const scopeName = (s, scope) =>
  scope === "server"
    ? "Сервер"
    : scope.startsWith("node:")
      ? "Контейнер " + scope.slice(5)
      : "База " + dbPath(s, scope.slice(3));
const policyFrom = (s, scope, r = ruleFor(s, scope)) =>
  scope === r.scope
    ? "Своё правило"
    : "От " + (r.scope === "server" ? "сервера" : "контейнера " + r.scope.slice(5));
const keepText = (r) => (r.keep ? `Последние ${r.keep} шт.` : "Без ротации");
const names = (s, ids) => (ids || []).map((id) => storeName(s, id)).join(", ");
const destinations = (s, r) => (r.targets?.length ? "Диск сервера и " + names(s, r.targets) : "Диск сервера");
const assigned = (s, item) => (s.rules || []).filter((rule) => rule.targets?.includes(item.id));
const disabledFor = (s, r) => r.targets.some((id) => !storeBy(s, id) || storeBy(s, id).disabled);
const present = (s, id) => (s.databases || []).filter((k) => ruleFor(s, "db:" + k).targets.includes(id));
// В старых записях облачная копия принадлежит основному хранилищу. Не приписываем её текущему правилу.
function actual(a) {
  const info = Object.entries(a.replicas || {}).sort(([a], [b]) => a.localeCompare(b));
  for (const id of a.targets || []) {
    if (!info.some(([x]) => x === id)) info.push([id, "unknown"]);
  }
  if (!info.length && a.cloud && a.cloud !== "off") info.push(["default", a.cloud]);
  return info;
}
const hasSource = (a) => a.local || actual(a).some(([, state]) => state === "ok");
function replicas(a, s = current()) {
  return `<div class="actual">${a.local ? badge("Диск сервера", "", "server") : ""}${
    actual(a)
      .map(([id, status]) => {
        const label = storeName(s, id);
        if (status === "ok") return badge(label + " (есть)", "ok", "cloud");
        if (status === "error") return badge(label + " (ошибка)", "bad", "warning");
        if (status === "pending") return badge(label + " (отправка)", "wait", "clock");
        return badge(label + " (нет сведений)");
      })
      .join("") || (!a.local ? badge("Нет подтверждения", "bad") : "")
  }</div>`;
}
const recent = (s, key) =>
  list(s, key)
    .slice()
    .sort((a, b) => Date.parse(b.created) - Date.parse(a.created))[0];
const sumSize = (arr) => size(arr.reduce((total, a) => total + Number(a.size || 0), 0));
const problemFor = (s, key) => {
  const r = ruleFor(s, "db:" + key),
    a = recent(s, key);
  if (disabledFor(s, r)) return "Недоступное хранилище";
  if (r.targets.some((id) => storeBy(s, id)?.error)) return "Сбой проверки S3";
  if (a && actual(a).some(([, state]) => state === "error")) return "Ошибка передачи";
  if (list(s, key, "jobs")[0]?.state === "error") return "Сбой задания";
  if (!a) return "Нет копий";
  if (needsAttention(a)) return "Нужна проверка";
  if (!lastRestore(list(s, key))) return "Не восстанавливали";
  return "";
};
const manageTabs = () =>
  `<div class="manage-nav">${btn("panel", "Контейнеры", "layers", "containers", panel === "containers" ? "on" : "")}${btn("panel", "Хранилища", "cloud", "stores", panel === "stores" ? "on" : "")}</div>`;
function switchPanel(next, id = pid) {
  if (id !== pid) {
    db = "";
    lostDb = "";
  }
  panel = next;
  pid = id;
  onlyProblems = false;
  tab = "archives";
  if (!pid && Object.keys(profiles).length === 1) pid = Object.keys(profiles)[0];
  draw();
  rememberPage();
  window.scrollTo(0, 0);
}
function managePage(s, p) {
  const storage = panel === "stores",
    title = storage ? "Хранилища" : "Контейнеры";
  if (!p) {
    const cards = Object.entries(profiles)
      .map(([id, profile]) => {
        const state = cache[id];
        const label = errors[id]
          ? "Требуется подключение"
          : !state
            ? "Подключение"
            : advanced(state)
              ? storage
                ? "Хранилищ " + (state.stores || []).length
                : "Контейнеров " + state.nodes.length + ", баз " + state.databases.length
              : "Агент 1.x";
        return btn(
          "choose",
          `<span><strong>${e(profile.name)}</strong><small>${e(label)}</small></span>${svg("right")}`,
          "server",
          id,
          "choose",
        );
      })
      .join("");
    return `<div class="heading"><h1>${title}</h1><p>Выберите сервер для управления.</p></div><div class="pickers">${cards || btn("add", "Добавить сервер", "add", "", "primary")}</div>`;
  }
  if (errors[pid] || !s) return serverPage(s, p);
  const titleBar = `<div class="heading spread"><div><h1>${title}</h1><p>${storage ? "Подключения S3" : "Источники PostgreSQL"} на сервере «${e(p.name)}»</p></div>
 <div class="actions">${encryptionButton(s)}${btn("panel", storage ? "Контейнеры" : "Хранилища", storage ? "layers" : "cloud", storage ? "containers" : "stores")}
 ${!advanced(s) ? "" : storage ? btn("newStore", "Добавить хранилище", "add", "", "primary") : btn("editRule", "Правило сервера", "route", "server", "primary")}</div></div>`;
  if (!advanced(s))
    return (
      titleBar +
      `<div class="box">${empty("Нужен агент ARCA 2.0", "Установленная версия не сообщает о контейнерах и правилах. Прежние копии по-прежнему доступны.", btn("db", "Открыть базы", "db", db, "primary"), "server")}</div>`
    );
  return titleBar + (storage ? storesPage(s) : containersPage(s));
}
const problemToggle = (count) =>
  !count && !onlyProblems
    ? badge("Без замечаний", "ok", "ok")
    : btn(
        "problems",
        onlyProblems ? "Показать все" : "Требуют внимания (" + count + ")",
        "warning",
        "",
        onlyProblems ? "small primary" : "small",
      );
const metric = (label, value) => `<div><small>${label}</small><strong>${e(value)}</strong></div>`;
function containersPage(s) {
  const defaultRule = ruleFor(s, "server"),
    dbs = s.databases || [],
    all = s.archives || [];
  const count = dbs.filter((k) => problemFor(s, k)).length;
  const nodes = s.nodes
    .map((n) => {
      const scope = "node:" + n.name,
        r = ruleFor(s, scope),
        keys = n.databases || [];
      const visible = keys.filter((k) => !onlyProblems || problemFor(s, k));
      if (onlyProblems && !visible.length) return "";
      const rows = visible
        .map((k) => {
          const rule = ruleFor(s, "db:" + k),
            arr = list(s, k),
            latest = recent(s, k),
            warning = problemFor(s, k);
          return `<div class="dbline">
    <div>${btn("db", e(dbName(k)), "db", k, "link", `Открыть ${dbPath(s, k)}`)}<small>Архивы (${arr.length}), ${sumSize(arr)}</small></div>
    <div><small class="mobile-title">Правило</small><strong>${e(destinations(s, rule))}</strong><small>${e(policyFrom(s, "db:" + k, rule))}<br>${keepText(rule)}</small></div>
    <div><small class="mobile-title">Последняя копия</small>${latest ? date(latest.created) + replicas(latest, s) : "Нет архивов"}</div>
    <div>${warning ? badge(warning, /Сбой|Ошибка|Недоступ/.test(warning) ? "bad" : "wait") : badge("Восстановление", "ok", "ok") + "<small>" + date(lastRestore(arr)?.restoredAt) + "</small>"}</div>
    <div class="actions">${btn("editRule", "Правило", "", "db:" + k, "small", `Правило базы ${dbPath(s, k)}`)}</div>
    </div>`;
        })
        .join("");
      return `<section class="box node">
    <div class="node-head spread"><div class="row"><i>${svg("layers")}</i><div><h2>${e(n.name)}</h2><p>${e(policyFrom(s, scope, r))}<br>${e(destinations(s, r))}<br>${keepText(r)}</p></div></div>
    ${btn("editRule", "Правило контейнера", "route", scope, "small", "Правило контейнера " + n.name)}</div>
    ${rows ? `<div class="dbline heading-row"><span>База данных</span><span>Для новых копий</span><span>Последняя копия</span><span>Состояние</span><span>Настройка</span></div>${rows}` : '<p class="pad">Разрешённых баз пока нет. Проверьте конфигурацию агента.</p>'}
   </section>`;
    })
    .join("");
  return `<div class="flow">
 <div class="server-rule box"><div class="row"><i>${svg("route")}</i><div><small>По умолчанию для сервера</small><h2>${e(destinations(s, defaultRule))}</h2><p>${keepText(defaultRule)}</p></div></div>
 <div class="totals">${metric("Базы", dbs.length)}${metric("Архивы", all.length)}${metric("Объём архивов", sumSize(all))}</div></div>
 <div class="spread"><p class="small">Правило базы важнее правила контейнера. Перенос старых архивов выполняется отдельно.</p>${problemToggle(count)}</div>
 ${nodes || `<div class="box">${empty(onlyProblems ? "Проблем не найдено" : "Нет доступных контейнеров", onlyProblems ? "Показаны только базы, требующие внимания." : "Контейнер PostgreSQL добавляет администратор в конфигурацию агента.", "", "layers")}</div>`}
 </div>`;
}
function storeStatus(x) {
  return x.disabled
    ? badge("Отключено")
    : x.error
      ? badge("Ошибка проверки", "bad", "warning")
      : x.checked
        ? badge("Проверено", "ok", "ok")
        : badge("Не проверяли", "wait", "clock");
}
const storeFailures = (s, id) =>
  (s.archives || []).filter((a) => actual(a).some(([k, v]) => k === id && v === "error"));
const storeProblem = (x) =>
  Boolean(x.error || (!x.disabled && !x.checked) || storeFailures(current(), x.id).length);
function stored(s, id) {
  return (s.archives || []).filter((a) => actual(a).some(([k, v]) => k === id && v === "ok"));
}
const providerName = (s, id) =>
  s.providers?.find((x) => x.id === id)?.name || { yandex: "Яндекс", custom: "Свой S3" }[id] || id;
function storesPage(s) {
  const stores = s.stores || [],
    count = stores.filter(storeProblem).length;
  if (!stores.length)
    return `<div class="box">${empty("Добавьте первое хранилище", "Сейчас архивы сохраняются на сервере. Подготовьте закрытый бакет S3 и отдельную пару ключей. После подключения назначьте хранилище контейнеру или базе.", btn("newStore", "Подключить S3", "add", "", "primary"), "cloud")}</div>`;
  const cards = stores
    .filter((x) => !onlyProblems || storeProblem(x))
    .map((x) => {
      const arr = stored(s, x.id),
        keys = present(s, x.id),
        latest = arr.slice().sort((a, b) => Date.parse(b.created) - Date.parse(a.created))[0];
      const failed = (s.archives || []).filter((a) =>
        actual(a).some(([k, v]) => k === x.id && v === "error"),
      );
      return `<article class="box store-card flow">
    <div class="spread"><div class="row"><i>${svg("cloud")}</i><div><h2>${e(x.name)}</h2><p>${e(providerName(s, x.provider))}, ${e(x.region)}</p></div></div>${storeStatus(x)}</div>
    <div class="totals">${metric("Базы по правилу", keys.length)}${metric("Копии в S3", arr.length)}${metric("Объём", sumSize(arr))}</div>
    <dl>${line("Проверка доступа", x.checked ? exact(x.checked) : "Нет успешной проверки")}${line("Последняя копия", latest ? date(latest.created) : "Нет копий")}${line("Ошибки передачи", failed.length ? btn("openCopy", "Показать ошибки (" + failed.length + ")", "warning", failed[0].id, "link danger") : 0)}</dl>
    ${x.error ? `<div class="err">${e(x.error)}</div>` : ""}
    <div class="grow">${keys.length ? `<small>Для новых копий</small><p>${keys.map((k) => e(dbPath(s, k))).join(", ")}</p>` : `<p>Нет назначений для новых копий.</p>${btn("panel", "Выбрать базы", "route", "containers", "link")}`}</div>
    <div class="actions">${!x.disabled ? btn("testStore", "Проверить", "shield", x.id, "small") : ""}${btn("storeInfo", "Настройки", "", x.id, "small", "Настройки " + x.name)}</div>
  </article>`;
    })
    .join("");
  return `<div class="flow"><div class="spread"><p class="small">Проверка доступа и сохранённые копии учитываются отдельно.</p>${problemToggle(count)}</div>
 <div class="store-grid">${cards || `<div class="box">${empty("Все проверки пройдены", "У активных подключений нет замечаний.", "", "ok")}</div>`}</div></div>`;
}
function storeInfo(id) {
  const s = current(),
    x = storeBy(s, id),
    scopes = assigned(s, x);
  const examples = stored(s, id)
    .sort((a, b) => Date.parse(b.created) - Date.parse(a.created))
    .slice(0, 4);
  show(
    x.name,
    `${operatorContext()}<dl>${line("Поставщик", e(providerName(s, x.provider)))}${line("Адрес S3", e(x.endpoint))}${line("Регион", e(x.region))}${line("Бакет", e(x.bucket))}${line("Доступ", storeStatus(x))}${line("Назначения", scopes.map((r) => e(scopeName(s, r.scope))).join(", ") || "Нет")}</dl>
 ${examples.length ? `<div><h3>Последние копии</h3>${examples.map((a) => btn("openCopy", e(dbPath(s, a.db)) + ", " + exact(a.created), "box", a.id, "link")).join("")}</div>` : ""}
 ${x.managed ? "<p>Ключи этого подключения меняются через установщик агента.</p>" : ""}
 ${scopes.length ? "<p>Перед отключением уберите назначения в разделе «Контейнеры».</p>" : ""}
 <div class="actions">${btn("panel", "Контейнеры", "layers", "containers", "small")}${btn("rename", "Переименовать", "", id, "small")}${!x.managed ? btn("keys", "Заменить ключи", "shield", id, "small") : ""}
 ${x.disabled || !scopes.length ? btn("toggle", x.disabled ? "Включить" : "Отключить", "", id, "small " + (x.disabled ? "" : "danger")) : ""}</div>`,
  );
}

async function applySetting(cmd, label) {
  const id = pid;
  try {
    await sync(id, cmd);
    if (!connected || id !== pid) return;
    if (cmd.op === "encryption" && current()?.encryption !== (cmd.disabled ? "off" : "on"))
      throw new Error("Сервер не подтвердил режим шифрования. Обновите состояние и проверьте настройки.");
    onlyProblems = false;
    modal.close();
    draw();
    toast(label);
    return true;
  } catch (err) {
    if (!connected) return false;
    if (err.status === 422 && cmd.op === "storeTest" && cmd.storeId) await sync(id);
    if (err.status && err.status < 500) throw err;
    show(
      "Проверьте состояние",
      operatorContext() +
        `<p>${e(err.message)}</p><p>Обновите настройки перед повтором. Ключи повторно не отправляются.</p>${btn("check", "Проверить связь", "reload", "", "primary")}`,
    );
    return false;
  } finally {
    delete cmd.accessKey;
    delete cmd.secretKey;
    delete cmd.passphrase;
  }
}
function editRule(scope) {
  const s = current(),
    chosen = ruleFor(s, scope),
    own = chosen.scope === scope,
    inherited = scope !== "server" ? ruleFor(s, parentScope(s, scope)) : null;
  const stores = (s.stores || []).filter((x) => !x.disabled);
  const mode = inherited
    ? `<label>Источник правила<select name="mode">
 <option value="inherit" ${own ? "" : "selected"}>Наследовать от уровня «${e(scopeName(s, inherited.scope))}»</option>
 <option value="own" ${own ? "selected" : ""}>Задать своё правило</option></select></label>`
    : "";
  const checkboxes = stores
    .map(
      (x) =>
        `<label class="check"><input type="checkbox" name="dest" value="${e(x.id)}" ${chosen.targets.includes(x.id) ? "checked" : ""}><span>${e(x.name)}</span>${storeStatus(x)}</label>`,
    )
    .join("");
  form(
    "Правило хранения",
    `<div class="notice">${e(profiles[pid].name)} → <strong>${e(scopeName(s, scope))}</strong></div>${mode}
 <div id="ownRule" class="flow">
 <div class="targets"><h3>Дополнительные копии в S3</h3><p>Без выбранных хранилищ останется только диск.</p>
 ${checkboxes || "<p>Сначала включите или добавьте хранилище.</p>"}</div>
 <label>Сколько последних копий хранить на каждую базу<input type="number" min="0" max="10000" value="${e(chosen.keep || 0)}" name="keep" required></label></div>
 <div id="previewRule" class="notice" role="status"></div>
 <label class="check"><input type="checkbox" name="confirm" required>Подтверждаю правило и число хранимых копий</label>`,
    "Применить",
    async (v) => {
      const proposal = read();
      if (proposal.targets?.length > 12) throw new Error("Выберите до 12 хранилищ.");
      const affected = impact(proposal);
      if (affected.conflict)
        throw new Error(
          "У базы " +
            dbPath(s, affected.conflict) +
            " запланирована отправка в S3. Измените расписание или оставьте хранилище.",
        );
      await applySetting(proposal, "Правило обновлено. Текущие архивы не переносились.");
    },
  );
  const formNode = modal.querySelector("form");
  formNode.dataset.draft = "rule";
  formNode.dataset.scope = scope;
  modal.target.scope = scope;
  function read() {
    const base = { op: "rule", scope, confirm: true };
    if (formNode.elements.mode?.value === "inherit") return { ...base, inherit: true };
    return {
      ...base,
      targets: [...formNode.querySelectorAll("input[name=dest]:checked")].map((x) => x.value),
      keep: Number(formNode.elements.keep.value),
    };
  }
  function impact(proposal) {
    const rules = (s.rules || []).filter((x) => x.scope !== scope);
    if (!proposal.inherit) rules.push(proposal);
    const preview = { ...s, rules };
    const touched = s.databases.filter(
      (key) => ruleFor(s, "db:" + key).scope === scope || ruleFor(preview, "db:" + key).scope === scope,
    );
    const conflict = touched.find(
      (key) =>
        ["s3", "both"].includes(list(s, key, "schedules")[0]?.storage) &&
        !ruleFor(preview, "db:" + key).targets.length,
    );
    const localOnly = touched.filter(
      (key) =>
        list(s, key, "schedules")[0]?.storage === "local" && ruleFor(preview, "db:" + key).targets.length,
    );
    return { touched, conflict, localOnly };
  }
  function preview() {
    const proposal = read(),
      applied = proposal.inherit ? inherited : proposal,
      { touched, localOnly } = impact(proposal);
    $("#ownRule").hidden = !!proposal.inherit;
    $("#ownRule")
      .querySelectorAll("input")
      .forEach((i) => (i.disabled = !!proposal.inherit));
    const count = applied.keep
      ? `Цель ротации для каждой базы — ${e(applied.keep)} последних копий. Старые архивы могут быть удалены после проверок.`
      : "Ротация отключена. Старые архивы не перемещаются.";
    $("#previewRule").innerHTML =
      `<strong>${e(destinations(s, applied))}</strong><br>${count}<br>Затронуто баз ${touched.length}${touched.length ? " — " + touched.map((k) => e(dbPath(s, k))).join(", ") : ""}`;
    if (localOnly.length)
      $("#previewRule").innerHTML +=
        `<br><strong>По расписанию только на диск</strong><br>${localOnly.map((k) => e(dbPath(s, k))).join(", ")}<br>Чтобы отправлять эти копии в S3, откройте расписание каждой базы и выберите «По правилу».`;
    $("#previewRule").classList.toggle("warn", !!applied.keep || localOnly.length > 0);
  }
  formNode.addEventListener("input", (ev) => {
    if (ev.target.name !== "confirm") {
      formNode.elements.confirm.checked = false;
      preview();
    }
  });
  preview();
}
const credentialFields =
  () => `<div class="cols"><label>Идентификатор ключа<input type="password" name="accessKey" autocomplete="off" spellcheck="false" maxlength="1024" required></label><label>Секретный ключ<input type="password" name="secretKey" autocomplete="off" spellcheck="false" maxlength="1024" required></label></div>
<p>Ключи уйдут по SSH выбранному агенту. После отправки поля очищаются. Проверка создаёт, читает и удаляет пробный объект.</p>`;
function newStore(previous) {
  const providers = current().providers || [];
  if (!providers.length) throw new Error("Агент не передал список поставщиков. Обновите состояние.");
  form(
    "Добавить хранилище",
    `${operatorContext()}
 <div class="cols"><label>Название<input name="name" required maxlength="64" placeholder="Например, Восток"></label>
 <label>Поставщик<select name="provider">${providers.map((x) => `<option value="${e(x.id)}">${e(x.name)}</option>`).join("")}</select></label></div>
 <details class="guide notice"><summary>Где взять данные для подключения?</summary><div id="storeGuide"></div></details>
 <label>Адрес S3<input name="endpoint" type="url" required placeholder="https://" spellcheck="false"></label>
 <p>Сверьте адрес и регион с настройками бакета. Свой адрес согласуйте с администратором агента.</p>
 <div class="cols"><label>Регион<input name="region" required></label><label>Бакет<input name="bucket" required spellcheck="false"></label></div>
 ${credentialFields()}

 <label class="check"><input type="checkbox" name="transient">Только проверить, без сохранения</label>
 <label class="check"><input type="checkbox" name="accepted" required>Подтверждаю адрес и передачу ключей</label>`,
    "Проверить и добавить",
    async (v) => {
      const store = Object.fromEntries(
        ["name", "provider", "endpoint", "region", "bucket"].map((k) => [k, v[k].trim()]),
      );
      const test = !!v.transient;
      const command = {
        op: test ? "storeTest" : "storeAdd",
        store,
        accessKey: v.accessKey,
        secretKey: v.secretKey,
      };
      if (!test) command.confirm = true;
      const ok = await applySetting(
        command,
        test
          ? "Проверка пройдена. Подключение не сохранено."
          : "Подключение добавлено. Назначьте базы в разделе «Контейнеры».",
      );
      if (ok && !test) {
        show(
          "Хранилище добавлено",
          operatorContext() +
            `<p>Подключение «${e(store.name)}» проверено. Чтобы новые копии попадали в S3, отметьте это хранилище в правиле сервера, контейнера или базы. Прежние архивы не перемещаются.</p>
          <div class="actions">${btn("close", "Позже")}${btn("editRule", "Правило сервера", "route", "server")}${btn("panel", "Выбрать базы", "layers", "containers", "primary")}</div>`,
        );
      }
      if (ok && test) {
        show(
          "Проверка пройдена",
          operatorContext() +
            `<p>Агент записал, прочитал и удалил тестовый объект. Подключение и ключи не сохранены. Для добавления проверьте данные и заново введите оба ключа.</p><div class="actions">${btn("close", "Готово")}<button type="button" class="primary" id="reuseStore">Перейти к добавлению</button></div>`,
        );
        $("#reuseStore").onclick = () => newStore(store);
      }
    },
  );
  const f = modal.querySelector("form"),
    controls = f.elements;
  f.dataset.draft = "store";
  const setProvider = () => {
    const provider = providers.find((x) => x.id === controls.provider.value);
    controls.endpoint.value = provider?.endpoint || "";
    controls.accessKey.value = controls.secretKey.value = "";
    controls.accepted.checked = false;
    renderGuide(controls.provider.value);
    controls.region.value = provider?.region || "";
  };
  if (previous) controls.provider.value = previous.provider;
  setProvider();
  if (previous) {
    for (const k of ["name", "endpoint", "region", "bucket"]) controls[k].value = previous[k];
    controls.accessKey.focus();
  }
  controls.provider.onchange = setProvider;
  f.oninput = (ev) => {
    if (ev.target.name === "endpoint") controls.accessKey.value = controls.secretKey.value = "";
    if (ev.target.name !== "accepted") controls.accepted.checked = false;
  };
  controls.transient.onchange = () => {
    f.querySelector("[type=submit]").textContent = controls.transient.checked
      ? "Проверить без сохранения"
      : "Проверить и добавить";
  };
}
function renameStore(id) {
  const x = storeBy(current(), id);
  if (!x) throw new Error("Обновите список хранилищ.");
  form(
    "Переименовать хранилище",
    `${operatorContext()}<p>Бакет ${e(x.bucket)}. Изменится только название. Адрес, правила и прежние архивы сохранятся.</p>
 <label>Новое название<input name="name" value="${e(x.name)}" required maxlength="64"></label>
 <label class="check"><input type="checkbox" required>Подтверждаю переименование</label>`,
    "Переименовать",
    (v) =>
      applySetting(
        { op: "storeRename", storeId: id, name: v.name.trim(), confirm: true },
        "Название изменено",
      ),
  );
}
function rotateKeys(id) {
  const x = storeBy(current(), id);
  if (!x || x.managed) throw new Error("Для этого подключения используйте установщик.");
  form(
    "Заменить ключи",
    `${operatorContext()}<div><h3>${e(x.name)}</h3><p>${e(x.endpoint)} / ${e(x.bucket)}</p></div>${credentialFields()}
 <label class="check"><input required type="checkbox">Подтверждаю замену после успешной проверки</label>`,
    "Проверить и заменить",
    (v) =>
      applySetting(
        { op: "storeKeys", storeId: id, accessKey: v.accessKey, secretKey: v.secretKey, confirm: true },
        "Ключи проверены и заменены.",
      ),
  );
}
function toggleStore(id) {
  const s = current(),
    x = storeBy(s, id),
    next = !x.disabled;
  if (next && assigned(s, x).length) throw new Error("Сначала уберите хранилище из правил.");
  form(
    next ? "Отключить хранилище?" : "Включить хранилище?",
    `${operatorContext()}<h3>${e(x.name)}</h3><p>${next ? "Архивы сохранятся. Пока хранилище отключено, облачные копии могут быть недоступны." : "После включения проверьте доступ и назначения."}</p>
 <label class="check"><input required type="checkbox">Подтверждаю изменение</label>`,
    next ? "Отключить" : "Включить",
    () =>
      applySetting(
        { op: "storeToggle", storeId: id, disabled: next, confirm: true },
        "Состояние подключения обновлено.",
      ),
  );
}
function testStore(id) {
  const x = storeBy(current(), id);
  form(
    "Проверка доступа к S3",
    `${operatorContext()}<h3>${e(x.name)}</h3><p>Агент запишет, прочитает и удалит пробный объект. Действующие архивы не изменятся.</p>`,
    "Проверить",
    () => applySetting({ op: "storeTest", storeId: id }, "Проверка доступа пройдена."),
  );
}
function newDestinations(a) {
  // При сбое назначенной выгрузки нужен повтор, а не дублирование назначения.
  return (current().stores || []).filter((x) => !x.disabled && !actual(a).some(([id]) => id === x.id));
}
function copyElsewhere(a) {
  const dest = newDestinations(a);
  if (!dest.length) {
    show(
      "Копирование в S3",
      `<p>Нет доступного назначения без этой копии. Проверьте подключения.</p>${btn("panel", "Хранилища", "cloud", "stores", "primary")}`,
    );
    return;
  }
  form(
    "Скопировать в S3",
    `${context()}<p>${exact(a.created)}, ${size(a.size)}</p><code>${e(a.id)}</code>
  <label>Дополнительное хранилище<select name="storeId">${dest.map((x) => `<option value="${e(x.id)}">${e(x.name)} / ${e(x.bucket)}</option>`).join("")}</select></label>
  <p>Исходные копии сохранятся. Правило для следующих архивов останется прежним.</p>`,
    "Скопировать",
    (v, target) =>
      run({ op: "copy", id: a.id, storeId: v.storeId, requestId: crypto.randomUUID() }, target),
  );
}
function databaseRouting(s) {
  const node = nodeOf(s, db),
    r = ruleFor(s, "db:" + db);
  return `<div class="dbtabs" aria-label="Контейнеры и базы данных"><label class="node-select"><span class="sub">Контейнер</span>
 <select id="nodePicker">${s.nodes.map((n) => `<option value="${e(n.name)}" ${n.name === node ? "selected" : ""} ${!n.databases?.length ? "disabled" : ""}>${e(n.name)}</option>`).join("")}</select></label>
 ${(s.nodes.find((n) => n.name === node)?.databases || []).map((k) => btn("db", e(dbName(k)), "db", k, k === db ? "on" : "")).join("")}</div>
 <div class="routing strip box spread"><div><strong>${e(destinations(s, r))}</strong><small>${e(policyFrom(s, "db:" + db, r))}<br>${keepText(r)}</small></div>
 ${btn("editRule", "Правило базы", "route", "db:" + db, "small")}</div>
 ${r.targets.length && list(s, db, "schedules")[0]?.storage === "local" ? `<div class="notice warn spread"><span>По расписанию копии остаются только на диске. Для S3 выберите «По правилу».</span>${btn("schedule", "Изменить расписание", "clock", "", "small")}</div>` : ""}`;
}
function storageDescription(mode) {
  const s = current(),
    r = ruleFor(s, "db:" + db),
    labels = names(s, r.targets);
  if (mode === "auto") return destinations(s, r) + ". Правило определяется при запуске.";
  if (mode === "local") return "Архив останется только на диске сервера.";
  if (!r.targets.length) return "Назначьте хранилище в правиле или выберите другой режим.";
  return mode === "both"
    ? "Диск сервера и хранилища S3 — " + labels
    : "Только " + labels + ". После успешной передачи агент удалит файл с диска сервера.";
}
function storageChoices(value) {
  const s = current(),
    r = ruleFor(s, "db:" + db),
    selected = value || "auto";
  return `<label>Хранение<select name="storage">${["auto", "local", "both", "s3"].map((k) => `<option value="${k}" ${k === selected ? "selected" : ""} ${["s3", "both"].includes(k) && (!r.targets.length || disabledFor(s, r)) ? "disabled" : ""}>${locations[k]}</option>`).join("")}</select></label><p id="storageHint" aria-live="polite">${e(storageDescription(selected))}</p>`;
}
function uploadPlan(a) {
  const source = actual(a).map(([id]) => id);
  const planned = source.length ? source : ruleFor(current(), "db:" + a.db).targets;
  return `<p>${source.length ? "Исходные назначения" : "По текущему правилу"}<br>${e(names(current(), planned) || "Хранилище не выбрано")}</p>`;
}

// Для восстановления нужны фактические назначения архива, которые могли отличаться от правил сегодня.
// Копируем только перечисленные поля. Профиль, ключи и текст ошибок остаются за пределами файла.
function recoveryData(a, s = current()) {
  const prefix = a.prefix || "";
  if (
    ![a.id, a.db, a.sha256, prefix, a.created].every((x) => typeof x === "string") ||
    !/^[a-f0-9]{32}$/.test(a.id) ||
    !/^[a-f0-9]{64}$/.test(a.sha256) ||
    (prefix && !/^[a-f0-9]{32}\/[a-zA-Z0-9_.-]{1,80}\/[a-z][a-z0-9_]{0,62}\/$/.test(prefix)) ||
    !Number.isSafeInteger(a.size) ||
    a.size <= 0 ||
    !Number.isFinite(Date.parse(a.created))
  )
    throw new Error("Неполные сведения об архиве. Обновите состояние и проверьте архив.");
  const states = new Map(actual(a));
  const targets = [...new Set([...(a.targets || []), ...states.keys()])];
  const stores = targets.map((id) => {
    const x = storeBy(s, id);
    const endpoint = x?.endpoint || "";
    if (endpoint) {
      const u = new URL(endpoint);
      if (
        !["https:", "http:"].includes(u.protocol) ||
        u.username ||
        u.password ||
        u.search ||
        u.hash ||
        u.pathname !== "/"
      )
        throw new Error(
          "Проверьте адрес хранилища. В карточку допустимы только адреса без параметров и данных доступа.",
        );
    }
    const data = {
      id,
      name: x?.name || storeName(s, id),
      provider: x?.provider || "",
      bucket: x?.bucket || "",
      region: x?.region || "",
      endpoint,
      status: states.get(id) || "unknown",
    };
    if (Object.values(data).some((v) => typeof v !== "string"))
      throw new Error("Некорректные данные хранилища.");
    return data;
  });
  return {
    version: 1,
    ...(typeof a.encrypted === "boolean" ? { encrypted: a.encrypted } : {}),
    ...(typeof a.keyId === "string" && a.keyId ? { keyId: a.keyId } : {}),
    id: a.id,
    db: a.db,
    sha256: a.sha256,
    prefix,
    objectKey: "arca/" + prefix + a.id + ".dump",
    created: a.created,
    size: a.size,
    targets,
    stores,
  };
}
function recoveryDialog(a) {
  const info = recoveryData(a),
    confirmed = info.stores.filter((x) => x.status === "ok");
  const missing = info.stores.some((x) => !x.bucket || !x.endpoint);
  show(
    "Карточка восстановления",
    `${context()}
 ${encryptedWarning(a)}
 <p>Сохраните JSON отдельно от сервера и ключей. Он нужен для сверки SHA-256. Если у вас есть файл .dump и JSON, доступ к бакету не требуется. Для импорта из S3 подключите бакет с архивом на новом сервере.</p>
 <dl>${line("Создание", exact(a.created) + " " + e(tz))}${line("Объём", size(a.size))}${line("Подтверждено в S3", confirmed.map((x) => e(x.name)).join(", ") || "Нет")}</dl>
 ${!confirmed.length ? '<div class="notice warn">Доступной облачной копии пока не подтверждено. Скачайте сам архив на другой носитель.</div>' : ""}
 ${missing ? '<div class="notice warn">Агент не сообщил все параметры старых хранилищ. Для импорта из S3 уточните адрес и бакет у администратора.</div>' : ""}
 <p>В файле указаны имена баз, адреса хранилищ и бакеты. Не публикуйте его. Ключей и профилей SSH в нём нет.</p>
 <div class="actions">${btn("details", "Назад", "", a.id)}${btn("saveRecovery", "Скачать JSON", "download", a.id, "primary")}</div>`,
  );
}
function downloadRecovery(a) {
  const body = JSON.stringify(recoveryData(a), null, 2) + "\n";
  const url = URL.createObjectURL(new Blob([body], { type: "application/json;charset=utf-8" }));
  const link = document.createElement("a");
  link.href = url;
  link.download = "arca-" + a.id + "-recovery.json";
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 60000);
  modal.close();
  toast("JSON передан браузеру. Сохраните его отдельно от сервера.");
}

// Только на время повторного входа и только в памяти текущей вкладки.
// Не копируем пароль, одноразовый код, ключи, подтверждения и весь FormData.
let pendingDraft = null;
function rememberForm() {
  const f = modal.querySelector("form");
  if (!modal.open || !f?.dataset.draft || !pid) return;
  const kind = f.dataset.draft;
  const fields = {
    store: ["name", "provider", "region", "endpoint", "bucket"],
    rule: ["mode", "keep"],
    schedule: ["day", "clock", "minutes", "storage"],
  }[kind];
  if (!fields) return;
  const data = {};
  for (const k of fields) {
    const v = f.elements.namedItem(k)?.value;
    if (v == null || v.length > 512) continue;
    if (k === "endpoint" && v) {
      try {
        const u = new URL(v);
        if (
          u.username ||
          u.password ||
          u.search ||
          u.hash ||
          u.pathname !== "/" ||
          !["http:", "https:"].includes(u.protocol)
        )
          continue;
      } catch {
        continue;
      }
    }
    data[k] = v;
  }
  const safe = { pid, kind, db, data, scope: f.dataset.scope, until: Date.now() + 600000 };
  if (kind === "rule")
    safe.targets = [...f.querySelectorAll("input[name=dest]:checked")].map((x) => x.value);
  if (kind === "store") safe.transient = !!f.elements.transient.checked;
  pendingDraft = safe;
  setTimeout(() => {
    if (pendingDraft === safe) {
      pendingDraft = null;
      if (connected) draw();
    }
  }, 600000);
}
function draftBanner() {
  if (
    !pendingDraft ||
    Date.now() >= pendingDraft.until ||
    pendingDraft.pid !== pid ||
    !current() ||
    errors[pid]
  )
    return "";
  return `<div class="draft notice spread"><span>Сеанс прервался. В этой вкладке остался черновик без ключей. Проверьте поля и подтвердите заново.</span><div class="actions">${btn("discard", "Сбросить", "", "", "small")}${btn("resume", "Продолжить", "", "", "small primary")}</div></div>`;
}
function resumeDraft() {
  const d = pendingDraft;
  if (!d || d.pid !== pid || Date.now() >= d.until) return;
  const s = current();
  if (!s || errors[pid]) throw new Error("Обновите состояние сервера.");
  if (d.kind === "store") {
    if (!advanced(s)) throw new Error("Проверьте версию агента.");
    newStore();
  }
  if (d.kind === "rule") {
    if (
      !advanced(s) ||
      !["server", ...s.nodes.map((n) => "node:" + n.name), ...s.databases.map((k) => "db:" + k)].includes(
        d.scope,
      )
    )
      throw new Error("Уровень правила больше недоступен. Проверьте настройки.");
    editRule(d.scope);
  }
  if (d.kind === "schedule") {
    if (!s.databases.includes(d.db)) throw new Error("База больше недоступна.");
    navigate(pid, d.db);
    schedule();
  }
  const f = modal.querySelector("form");
  for (const [k, v] of Object.entries(d.data)) {
    const input = f.elements.namedItem(k);
    if (!input) continue;
    if (input.tagName === "SELECT" && ![...input.options].some((o) => o.value === v && !o.disabled))
      continue;
    input.value = v;
  }
  if (d.kind === "store") {
    renderGuide(f.elements.provider.value);
    f.elements.transient.checked = d.transient;
    f.elements.transient.dispatchEvent(new Event("change", { bubbles: true }));
  }
  if (d.kind === "rule") {
    f.querySelectorAll("input[name=dest]").forEach((x) => (x.checked = d.targets.includes(x.value)));
    f.elements.keep.dispatchEvent(new Event("input", { bubbles: true }));
  }
  if (d.kind === "schedule") f.elements.storage.dispatchEvent(new Event("change", { bubbles: true }));
  pendingDraft = null;
  draw();
}

// Ссылки задаются в клиенте и не зависят от адресов или ключей, введённых оператором.
const providerDocs = {
  yandex: [
    ["Пример настроек SDK", "https://yandex.cloud/ru/docs/storage/tools/boto"],
    [
      "сервисный аккаунт и IAM",
      "https://yandex.cloud/ru/docs/compute/operations/vm-connect/auth-inside-vm",
    ],
  ],
  selectel: [
    [
      "Адрес и пул",
      "https://docs.selectel.ru/migrations/migrate-to-cloud-servers/migrate-servers-via-images/",
    ],
  ],
  cloudru: [
    [
      "Параметры подключения Evolution Object Storage",
      "https://cloud.ru/docs/tutorials-evolution/list/topics/managed-trino__trino-s3",
    ],
  ],
  timeweb: [
    ["Пример адреса и региона", "https://timeweb.cloud/docs/s3-storage/supported-features/presigned-url"],
  ],
  mws: [
    ["Настройка AWS CLI", "https://mws.ru/docs/cloud-platform/storage/general/instruments-aws-cli.html"],
    ["регион S3", "https://mws.ru/docs/cloud-platform/storage/general/instruments-s3cmd.html"],
  ],
  beget: [
    [
      "Настройка клиента S3",
      "https://beget.com/ru/kb/faq/cloud/podklyuchenie-k-obektnomu-hranilishchu-s3-pri-pomoshchi-klientov-aws-cli-s3cmd-cyberduck-sdk",
    ],
  ],
};
function renderGuide(id) {
  const docs = Object.hasOwn(providerDocs, id) ? providerDocs[id] : [];
  const tip = {
    yandex:
      "В Яндекс Облаке привяжите сервисный аккаунт к виртуальной машине и предоставьте ему доступ к бакету. В мастере установки агента укажите имя бакета. Вводить ключи здесь не нужно.",
    selectel: "Уточните пул бакета. Его код входит в адрес и указывается в поле региона.",
    cloudru: "Для Evolution обратите внимание на дефис перед числом в регионе ru-central-1.",
    timeweb: "Сверьте регион в панели Timeweb Cloud с настройками выбранного бакета.",
    mws: "В настройках MWS сравните регион с параметром bucket_location в примере s3cmd.",
    beget: "В коде региона ru1 нет дефиса.",
  }[id];
  const links = docs
    .map(
      ([title, url]) =>
        `<a href="${e(url)}" target="_blank" rel="noopener noreferrer" referrerpolicy="no-referrer">${e(title)}</a>`,
    )
    .join("<br>");
  $("#storeGuide").innerHTML = `<ol>
 <li>В панели поставщика откройте объектное хранилище S3. Создайте закрытый бакет или выберите существующий. Введите его имя без адреса.</li>
 <li>В настройках бакета найдите адрес сервиса (Endpoint) и код региона (Region). Сверьте оба поля. В адресе укажите только протокол и сервер без имени бакета и пути.</li>
 <li>Получите пару ключей S3 с правами записи, чтения и удаления объектов этого бакета. В первое поле вставьте Access Key ID, во второе Secret Access Key. Пароль от личного кабинета здесь не подходит.</li>
 </ol>${tip ? `<p>${e(tip)}</p>` : ""}${links ? `<p>${links}</p><p>Инструкции откроются в новой вкладке. ARCA не передаёт значения полей поставщику по ссылке.</p>` : "<p>Для собственного сервиса запросите эти данные у администратора. Убедитесь, что адрес разрешён агентом.</p>"}`;
}
