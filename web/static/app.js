"use strict";
const $ = (q) => document.querySelector(q),
  root = $("#root"),
  modal = $("#modal");
const paths = {
  bell: "M5 10a7 7 0 0 1 14 0v4l2 3H3l2-3z M9 20q3 4 6 0",
  layers: "M12 2 2 7l10 5 10-5z M2 12l10 5 10-5 M2 17l10 5 10-5",
  route: "M3 4h6v6H3z M15 14h6v6h-6zM9 7h8v4 M6 10v7h6",
  box: "M3 8h18v12H3z M2 4h20v4H2z M9 12h6",
  db: "M4 6a8 3 0 1 0 16 0a8 3 0 1 0-16 0V18a8 3 0 0 0 16 0V6M4 12a8 3 0 0 0 16 0",
  add: "M12 4v16M4 12h16",
  dashboard: "M3 3h7v7H3z M14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z",
  ok: "M4 12l5 5L20 6",
  shield: "M12 2l8 3v6q0 7-8 11-8-4-8-11V5z M8 12l3 3 5-6",
  server: "M3 4h18v6H3zM3 14h18v6H3zM6 7h1M6 17h1",
  reload: "M20 10a8 8 0 1 0-1 7 M20 4v6h-6",
  exit: "M11 4H4v16h7m-1-8h11m-5-5 5 5-5 5",
  calendar: "M3 5h18v16H3zM7 3v4m10-4v4M3 10h18M7 14h2m3 0h2M7 17h2",
  clock: "M21 12a9 9 0 1 1-18 0a9 9 0 0 1 18 0M12 7v5l3 2",
  close: "M6 6l12 12M18 6 6 18",
  right: "M9 6l6 6-6 6",
  download: "M12 3v12m-5-5 5 5 5-5M4 15v5h16v-5",
  warning: "M12 3 2 21h20zM12 10v4m0 3v.1",
  cloud: "M6 18a4 4 0 0 1-1-8 7 7 0 0 1 13-1 4.5 4.5 0 1 1 0 9z",
  restore: "M3 10a9 9 0 1 1 1 7 M3 4v6h6M12 8v5l3 1",
};
const svg = (id) =>
  `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="${paths[id]}"/></svg>`;
const e = (value) =>
  String(value ?? "").replace(
    /[&<>"']/g,
    (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c],
  );
const logo = '<div class="brand"><img src="/logo.svg" alt="">ARCA<em>WEB</em></div>';
const btn = (action, text, icon = "", id = "", style = "", label = "") =>
  `<button type="button" data-action="${action}" data-id="${e(id)}" class="${style}" ${label ? `aria-label="${e(label)}" title="${e(label)}"` : ""}>${icon ? svg(icon) : ""}${text}</button>`;
const badge = (txt, style = "", icon = "") =>
  `<span class="badge ${style}">${icon ? svg(icon) : ""}${e(txt)}</span>`;
const empty = (title, detail, action = "", icon = "box") =>
  `<div class="empty">${svg(icon)}<h2>${e(title)}</h2><p>${e(detail)}</p>${action}</div>`;
const line = (label, value) => `<div><dt>${label}</dt><dd>${value}</dd></div>`;
const cell = (label, value) => `<div><span class="sub">${label}</span>${value}</div>`;
const fmt = (s, opts) => (s ? new Date(s).toLocaleString("ru-RU", opts) : "—");
const date = (s) =>
  fmt(s, { day: "numeric", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit" }).replace(
    " г.",
    "",
  );
const exact = (s) => (s ? date(s) + ":" + String(new Date(s).getSeconds()).padStart(2, "0") : "—");
const time = (s) => fmt(s, { hour: "2-digit", minute: "2-digit", second: "2-digit" });
const tz = Intl.DateTimeFormat().resolvedOptions().timeZone;
const size = (n) =>
  n >= 1048576 ? `${(n / 1048576).toFixed(2)} МиБ` : n >= 1024 ? `${(n / 1024).toFixed(1)} КиБ` : `${n} Б`;
const duration = (ms) => (ms >= 1000 ? `${(ms / 1000).toFixed(2)} с` : `${ms} мс`);
const locations = { auto: "По правилу", local: "Диск сервера", both: "Сервер и S3", s3: "Только S3" };
const taskNames = {
  copy: "Копирование в S3",
  backup: "Создание копии",
  verify: "Проверка архива",
  restore: "Восстановление",
  upload: "Выгрузка в S3",
  schedule: "Расписание",
  rotate: "Ротация",
};
const jobBadge = (j) =>
  ({
    done: badge("Готово", "ok", "ok"),
    queued: badge("В очереди", "wait", "clock"),
    running: badge("В работе", "wait", "clock"),
    error: badge("Ошибка", "bad", "warning"),
  })[j.state] || badge(j.state);
const working = (j) => j.state === "running" || j.state === "queued";
const list = (s, db, key = "archives") => (s?.[key] || []).filter((a) => a.db === db);
const diskWarning = (a) => a?.storage === "both" && !a.local && a.cloud === "ok";
const needsAttention = (a) =>
  Boolean(a && (a.error || a.cloud === "error" || diskWarning(a) || !a.verified || !a.toc));
const lastRestore = (arr) =>
  arr.filter((a) => a.restoredAt).sort((a, b) => Date.parse(b.restoredAt) - Date.parse(a.restoredAt))[0];
let profiles = {},
  cache = {},
  errors = {},
  checked = {},
  attempted = {},
  pending = {},
  revision = {},
  connected = false;
let pid = sessionStorage.pid || "",
  db = sessionStorage.db || "",
  lostDb = sessionStorage.lostDb || "",
  tab = sessionStorage.tab || "archives",
  filter = "all";
let timer,
  alarm,
  actionBusy = false;
const current = () => cache[pid],
  archive = (id) => current()?.archives?.find((a) => a.id === id);
function toast(text) {
  clearTimeout(timer);
  $("#alert").textContent = text;
  $("#alert").hidden = false;
  timer = setTimeout(() => ($("#alert").hidden = true), 3600);
}
function lock(message = "") {
  if (message) rememberForm();
  else pendingDraft = null;
  connected = false;
  observedJobs.clear();
  pages.clear();
  clearTimeout(alarm);
  modal.close();
  modal.innerHTML = "";
  $("#alert").hidden = true;
  delete sessionStorage.token;
  delete sessionStorage.expiry;
  profiles = {};
  cache = {};
  errors = {};
  checked = {};
  attempted = {};
  pending = {};
  revision = {};
  root.innerHTML = `<main class="login"><div class="flow">${logo}<form id="login" class="box flow">
    <h1>Локальная сессия</h1><p>Выберите файл <code>code</code> из папки состояния ARCA Web или введите код вручную. При перезапуске контейнера код меняется.</p>
    <input hidden id="codeFile" type="file"><button type="button" id="chooseCode">Выбрать файл code</button>
    <label>Код входа<input type="password" required autocomplete="off" id="code"></label>
    <div role="alert" class="err">${e(message)}</div><button class="primary">${svg("shield")} Войти</button>
    </form><span class="hint">Сеанс действует один час на этом компьютере</span></div></main>`;
  $("#code").focus();
  $("#chooseCode").onclick = () => $("#codeFile").click();
  $("#codeFile").onchange = async (event) => {
    const file = event.target.files[0];
    if (!file) return;
    if (file.name !== "code" || file.size > 64) return lock("Выберите файл code из папки ARCA Web.");
    try {
      const code = (await file.text()).trim();
      if (!/^[a-zA-Z0-9_-]{32}$/.test(code)) return lock("Файл не содержит код ARCA Web.");
      $("#code").value = code;
      $("#login").requestSubmit();
    } catch {
      lock("Не удалось прочитать файл. Введите код вручную.");
    }
  };
  $("#login").onsubmit = async (event) => {
    event.preventDefault();
    const code = $("#code").value.trim();
    $("#code").value = "";
    try {
      const result = await api({ action: "login", code });
      sessionStorage.token = result.token;
      sessionStorage.expiry = Date.now() + result.seconds * 1000;
      await boot();
    } catch (err) {
      lock(err.message);
    }
  };
}
async function api(body) {
  // Вкладка хранит токен в sessionStorage. Браузер не добавляет его к запросам на другие порты.
  const token = sessionStorage.token;
  let r;
  try {
    r = await fetch("/api", {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: "Bearer " + (token || "") },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(
        ["download", "encryption"].includes(body.cmd?.op) || body.cmd?.op?.startsWith("store")
          ? 130000
          : 65000,
      ),
    });
  } catch {
    throw new Error("Веб-сервис не ответил. Проверьте Docker и обновите состояние перед повтором.");
  }
  if (token !== sessionStorage.token) throw new Error("Сеанс изменился.");
  if (r.ok && body.cmd?.op === "download") return r.blob();
  let result;
  try {
    result = await r.json();
  } catch {
    throw new Error("Ответ веб-сервиса неполный. Проверьте связь и откройте журнал.");
  }
  if (token !== sessionStorage.token) throw new Error("Сеанс изменился.");
  if (!r.ok) {
    if (r.status === 401 && token) lock(result.error);
    throw Object.assign(new Error(result.error), { status: r.status });
  }
  return result;
}
async function boot() {
  clearTimeout(alarm);
  const left = Number(sessionStorage.expiry) - Date.now();
  if (!sessionStorage.token || !left || left < 0) return lock();
  alarm = setTimeout(() => lock("Сеанс завершён. Войдите снова."), left);
  try {
    profiles = await api({ action: "profiles" });
  } catch (err) {
    return lock(err.message);
  }
  if (!profiles[pid]) pid = "";
  connected = true;
  draw();
  rememberPage(false);
  refresh();
}
async function sync(id, cmd = { op: "status" }, otp) {
  // Поздний ответ фоновой проверки не должен затереть новое задание.
  const stamp = (revision[id] = (revision[id] || 0) + 1);
  pending[id] = true;
  attempted[id] = Date.now();
  try {
    const data = await api({ action: "rpc", pid: id, cmd, otp });
    if (!profiles[id] || revision[id] !== stamp) return;
    data.databases ??= [];
    // В состоянии нового агента false опускается при сериализации.
    if (encryptionMode(data)) for (const a of data.archives || []) a.encrypted ??= false;
    cache[id] = data;
    delete errors[id];
    checked[id] = Date.now();
    observeJobs(id, data);
  } catch (err) {
    if (
      revision[id] === stamp &&
      profiles[id] &&
      (cmd.op === "status" || !err.status || err.status >= 500 || [403, 409, 428].includes(err.status))
    )
      errors[id] = err;
    if (cmd.op !== "status" || otp) throw err;
  } finally {
    if (revision[id] === stamp) {
      delete pending[id];
      if (connected) draw();
    }
  }
}
function refresh() {
  for (const id of Object.keys(profiles)) if (!pending[id]) sync(id);
}
setInterval(() => {
  if (connected) checkAlertPermission();
  if (!connected || actionBusy || ((document.hidden || modal.open) && !alertsEnabled())) return;
  for (const id of Object.keys(profiles)) {
    if (pending[id] || [403, 409, 428].includes(errors[id]?.status)) continue;
    if (errors[id] && Date.now() - (attempted[id] || 0) < 30000) continue;
    if (Date.now() - (checked[id] || 0) > 12000 || cache[id]?.jobs?.some(working)) {
      if (modal.open) watchWhileEditing(id);
      else sync(id);
    }
  }
}, 2000);
function draw() {
  if (!connected) return;
  const focus = document.activeElement,
    prior = focus.dataset.action;
  const pos = prior ? [...root.querySelectorAll("button")].indexOf(focus) : -1;
  const state = current(),
    profile = profiles[pid];
  // Если источник исчез, выбор другой базы должен сделать сам оператор.
  if (state && db && !state.databases.includes(db)) {
    lostDb = db;
    db = "";
    tab = "archives";
  }
  if (state && !db && !lostDb && !panel) db = state.databases[0] || "";
  if (modal.open && !actionBusy && modal.target && !validTarget(modal.target)) {
    modal.close();
    toast("Список источников изменился. Выберите сервер и базу заново.");
  }
  Object.assign(sessionStorage, { pid, db, tab, panel, lostDb });
  const nav = Object.entries(profiles)
    .map(([id, p]) =>
      btn(
        "server",
        `<span>${e(p.name)}</span><small>${errors[id] ? "Ошибка" : cache[id] ? "На связи" : "Проверка"}</small>`,
        "server",
        id,
        id === pid ? "on" : "",
      ),
    )
    .join("");
  root.innerHTML = `<div id="shell"><aside>${logo}${btn("home", "Обзор", "dashboard", "", pid || panel ? "" : "on")}${manageTabs()}
    <div class="sub">Серверы ${Object.keys(profiles).length}</div><nav aria-label="Серверы">${nav}</nav>
    ${btn("add", "<span>Добавить сервер</span>", "add", "", "add", "Добавить сервер")}
    <footer><div class="row small">${svg("shield")} Локальная сессия</div>${btn("alerts", "<span>Уведомления</span>", "bell", "", "", "Уведомления")}${btn("exit", "<span>Выйти</span>", "exit", "", "", "Выйти")}</footer>
    </aside><main><header><div class="row">${profile ? btn("home", "Серверы", "", "", "link") + svg("right") + "<strong>" + e(profile.name) + "</strong>" + (panel ? svg("right") + (panel === "stores" ? "Хранилища" : "Контейнеры") : db ? svg("right") + e(dbPath(state, db)) : "") : "ARCA Web для PostgreSQL"}</div>
    <div class="row"><span class="headerTime">${pid && checked[pid] ? "Данные на " + time(checked[pid]) + " " : ""}${e(tz)}</span>${btn("refresh", "Обновить", "reload", "", "link")}</div></header>
    ${draftBanner()}${panel ? managePage(state, profile) : profile ? serverPage(state, profile) : overview()}</main></div>`;
  if (pos >= 0) {
    const next = [...root.querySelectorAll("button")].filter(
      (b) => b.dataset.action === prior && b.dataset.id === focus.dataset.id,
    );
    (next.find((b) => b.textContent === focus.textContent) || next[0])?.focus({ preventScroll: true });
  }
  if (["filter", "nodePicker"].includes(focus.id))
    document.getElementById(focus.id)?.focus({ preventScroll: true });
}
function overview() {
  const ids = Object.keys(profiles),
    online = ids.filter((id) => cache[id] && !errors[id]);
  const rows = ids.flatMap((id) =>
    (cache[id]?.databases?.length && !errors[id] ? cache[id].databases : [""]).map((name) => ({
      id,
      name,
    })),
  );
  const attention = ({ id, name }) =>
    !!errors[id] ||
    (!!cache[id] &&
      (advanced(cache[id]) && name
        ? !!problemFor(cache[id], name)
        : !lastRestore(list(cache[id], name)) || needsAttention(list(cache[id], name)[0])));
  const choices = {
    all: "Все базы",
    attention: "Требуют внимания",
    ok: "Восстановление проверено",
    offline: "Нет связи",
  };
  const selected = rows.filter(
    (r) =>
      filter === "all" ||
      (filter === "offline"
        ? errors[r.id]
        : filter === "ok"
          ? r.name && lastRestore(list(cache[r.id], r.name))
          : attention(r)),
  );
  const stats = [
    ["server", "Серверы на связи", online.length + " / " + ids.length],
    ["db", "Доступные базы", rows.filter((r) => r.name).length],
    ["warning", "Требуют внимания", rows.filter(attention).length],
  ];
  return (
    `<div class="heading spread"><div><h1>Обзор</h1><p>Резервные копии PostgreSQL</p></div>${btn("add", "Добавить сервер", "add", "", "primary")}</div>` +
    (!ids.length
      ? `<div class="box">${empty("Подключите первый сервер", "Приготовьте адрес SSH и отпечаток ключа сервера. На сервере должен работать агент ARCA.", "", "server")}</div>`
      : `<div class="stats box">${stats.map(([icon, title, n]) => `<div><small>${svg(icon)}${title}</small><b>${n}</b></div>`).join("")}</div>
  <div class="spread tools"><h2>Серверы и базы</h2><select id="filter" aria-label="Показать базы">${Object.entries(
    choices,
  )
    .map(([k, v]) => `<option value="${k}" ${k === filter ? "selected" : ""}>${v}</option>`)
    .join("")}</select></div>
  <div class="list box"><div class="item overview head"><span>Сервер</span><span>База данных</span><span>Последняя копия</span><span>Восстановление</span><span>Действие</span></div>
  ${
    selected
      .map(({ id, name }) => {
        const arr = list(cache[id], name),
          last = recent(cache[id], name),
          checked = lastRestore(arr),
          err = errors[id];
        return `<div class="item overview" data-connected="${!!cache[id] && !err}">${cell("Сервер", `<div class="row"><strong>${e(profiles[id].name)}</strong></div>`)}
    ${cell("База данных", name ? `<div class="row">${svg("db")}${e(dbName(name))}</div>${advanced(cache[id]) ? "<small>" + e(nodeOf(cache[id], name)) + "</small>" : ""}` : err ? badge(err.status === 428 ? "Нужен код" : err.status === 409 ? "Ключ изменён" : "Нет связи", "bad") : cache[id] ? "Нет баз" : "Проверяем")}
    ${cell("Последняя копия", last ? date(last.created) + (last.cloud === "error" ? '<small class="red">Ошибка S3</small>' : diskWarning(last) ? '<small class="red">Только в S3, сбой диска</small>' : "") : name ? "Нет копий" : "—")}
    ${cell("Восстановление", checked ? badge("Проверено", "ok", "ok") + "<small>" + date(checked.restoredAt) + "</small>" : name ? badge("Не проверяли") : "—")}
    <div class="actions">${btn("open", "Открыть", "", id + ":" + name, "small", "Открыть " + profiles[id].name + " " + name)}</div></div>`;
      })
      .join("") || empty("Совпадений нет", "Выберите другой фильтр.")
  }</div>`)
  );
}

function places(a) {
  if (advanced(current())) return replicas(a);
  const cloud =
    {
      ok: badge("В S3", "ok", "cloud"),
      error: badge("Ошибка S3", "bad", "warning"),
      pending: badge("Выгрузка", "wait", "clock"),
    }[a.cloud] || "";
  return (a.local ? badge("Сервер", "", "server") + " " : "") + cloud || "Нет копии";
}
function integrity(a) {
  return a.verified && a.toc
    ? badge("Проверен", "ok", "ok")
    : a.error
      ? badge("Проверьте", "bad", "warning")
      : badge("Без проверки");
}
function retryHint(a) {
  if (!a?.retryAt || !Number.isFinite(Date.parse(a.retryAt))) return "";
  return (
    "Повтор выгрузки в S3 назначен на " +
    exact(a.retryAt) +
    " " +
    e(tz) +
    ". Ручной повтор отменит запланированную попытку."
  );
}
function archiveWarning(a) {
  return [archiveProblem(a), retryHint(a)].filter(Boolean).join(" ");
}
function archiveProblem(a) {
  if (a && advanced(current())) {
    const states = actual(a),
      good = states.filter(([, status]) => status === "ok").length;
    if (good && (a.cloud === "error" || states.some(([, status]) => status === "error"))) {
      return (
        "Подтверждено копий в S3 — " +
        good +
        " из " +
        states.length +
        ". Можно скачать архив или восстановить базу. Проверьте остальные хранилища."
      );
    }
  }
  if (diskWarning(a))
    return "Копия доступна в S3. На сервере её нет. Проверьте место и права на диске сервера.";
  if (a?.cloud === "error" && a.local)
    return "На сервере сохранено. В облако не загружено. Проверьте подключение к S3.";
  if (a?.cloud === "error")
    return "Копия в S3 не подтверждена. Проверьте подключение и нажмите «Проверить архив» в карточке копии.";
  return "";
}
function serverPage(s, p) {
  const err = errors[pid],
    remove = btn("remove", "Отключить профиль", "", "", "link danger");
  if (err || !s)
    return `<div class="spread heading"><h1>${e(p.name)}</h1>${remove}</div><div class="box">${err ? empty(err.status === 428 ? "Подтвердите вход" : err.status === 409 ? "Ключ сервера изменился" : err.status === 403 ? "Доступ отклонён" : "Нет подключения", err.message, err.status === 428 ? btn("otp", "Ввести код", "shield", "", "primary") : btn("check", "Проверить связь", "reload", "", "primary"), "warning") : empty("Подключение", "Проверяем ключ и запрашиваем данные агента.", "", "server")}</div>`;
  if (lostDb)
    return `<div class="heading"><h1>${e(p.name)}</h1></div><div class="box pad flow"><h2>Выберите базу заново</h2><p role="alert">База ${e(lostDb)} пропала из списка. Проверьте контейнер и доступ к базе перед продолжением.</p><div class="actions">${s.databases.map((k) => btn("db", e(dbPath(s, k)), "db", k)).join("") || btn("refresh", "Обновить", "reload")}</div></div>`;
  if (!db)
    return `<div class="box">${empty("Нет доступных баз", "Проверьте список разрешённых баз на сервере.", remove, "db")}</div>`;
  const arr = list(s, db).sort((a, b) => Date.parse(b.created) - Date.parse(a.created)),
    jobs = list(s, db, "jobs"),
    schedule = list(s, db, "schedules")[0];
  const latest = arr[0],
    restored = lastRestore(arr),
    active = jobs.filter(working);
  const tabs = { archives: "Архивы", jobs: "Журнал", schedule: "Расписание", config: "Подключение" };
  let body = "";
  if (tab === "archives")
    body = `<div class="list box">${
      arr.length
        ? `<div class="item head"><span>Дата создания</span><span>Размер</span><span>Хранение</span><span>Целостность</span><span>Действия</span></div>` +
          arr
            .map(
              (a) => `<div class="item">
    ${cell("Дата создания", `<strong>${exact(a.created)}</strong><small class="mono">${e(a.id.slice(0, 10))}</small>`)}
    ${cell("Размер", size(a.size) + "<small>" + duration(a.durationMs) + "</small>")}
    ${cell("Хранение", archiveMark(a) + places(a) + (retryHint(a) ? "<small>" + retryHint(a) + "</small>" : ""))}
    ${cell("Целостность", integrity(a) + (a.restoredAt ? "<small>Восстановлен</small>" : ""))}
    <div class="actions">${btn("details", "Подробнее", "", a.id, "small", "Подробнее об архиве " + a.id.slice(0, 10))}${btn("download", "", "download", a.id, "small square", "Скачать архив " + a.id.slice(0, 10))}</div>
  </div>`,
            )
            .join("")
        : empty(
            "Архивов пока нет",
            "Создайте первую копию, затем проверьте её восстановлением в отдельную базу.",
          )
    }</div>`;
  if (tab === "jobs")
    body = `<div class="list box">${
      jobs.length
        ? `<div class="item head"><span>Запуск</span><span>Задание</span><span>Подробности</span><span>Статус</span></div>` +
          jobs
            .map(
              (j) => `<div class="item jobs">
    ${cell("Запуск", exact(j.time) + "<small>" + (working(j) ? "Выполняется" : duration(j.durationMs)) + "</small>")}
    ${cell("Задание", `<strong>${e(taskNames[j.op] || j.op)}</strong><small>${e(j.target || locations[j.storage])}</small>${j.targets?.length ? `<small>${e(names(s, j.targets))}</small>` : ""}`)}
    ${cell("Подробности", `<small class="mono">ID ${e(j.id)}</small>${j.archive ? `<small class="mono">Архив ${e(j.archive)}</small>` : ""}<span class="${j.state === "error" ? "red" : ""}">${e(j.message)}</span>`)}
    ${cell("Статус", jobBadge(j))}</div>`,
            )
            .join("")
        : empty("Журнал пуст", "Здесь будут видны задания агента, результаты и ошибки.", "", "clock")
    }</div>`;
  if (tab === "schedule")
    body = `<div class="box pad flow"><h2>Копии по расписанию</h2><p>Задания выполняются на сервере, даже если закрыть браузер.</p>
    ${schedule ? `<dl>${line("Следующий запуск", date(schedule.next) + " " + e(tz))}${line("Интервал", e(schedule.minutes) + " мин")}${line("Хранение", e(locations[schedule.storage])) + (advanced(s) ? line("При текущем правиле", e(storageDescription(schedule.storage))) : "")}</dl>` : "<p>Запуски не назначены.</p>"}
    <div class="actions">${schedule ? btn("stop", "Отключить", "", "", "danger") : ""}${btn("schedule", schedule ? "Изменить" : "Настроить", "clock", "", "primary")}</div></div>`;
  if (tab === "config" && advanced(s))
    body = `<div class="box pad flow"><h2>Сервер ${e(p.name)}</h2><dl>${line("SSH Ed25519", "Ключ подтверждён")}${line("Контейнеры", s.nodes.length)}${line("Подключено хранилищ", (s.stores || []).length)}${line("Шифрование", encryptionButton(s) || "Агент не сообщил режим")}</dl><div class="actions">${btn("panel", "Контейнеры", "layers", "containers")}${btn("panel", "Хранилища", "cloud", "stores")}${remove}</div></div>`;
  if (tab === "config" && !advanced(s))
    body = `<div class="box pad flow"><h2>Сервер ${e(p.name)}</h2><dl>${line("SSH Ed25519", "Ключ подтверждён")}${line("Yandex Object Storage", s.cloud ? "Настроен на сервере" : "Не настроен")}${line("Последняя копия в S3", date(arr.find((a) => a.cloud === "ok")?.created))}</dl><p>Настройки S3 меняет администратор на сервере. Статус подключения к бакету проверяется при выгрузке.</p><div class="actions">${remove}</div></div>`;
  return `<div class="spread heading"><div><h1>${e(dbName(db))}</h1><p>PostgreSQL на сервере «${e(p.name)}»</p></div><div class="actions">${btn("schedule", "Расписание", "clock")}${btn("backup", "Создать копию", "add", "", "primary")}</div></div>
    ${advanced(s) ? databaseRouting(s) : `<div class="dbtabs" aria-label="Базы данных">${s.databases.map((name) => btn("db", e(name), "db", name, name === db ? "on" : "")).join("")}</div>`}
    <div class="flow">
    ${restoreNotice(s)}
    ${active.length ? `<div class="notice spread" role="status"><span>${active.map((j) => e(taskNames[j.op]) + " " + (j.state === "running" ? "в работе" : "в очереди")).join(", ")}</span>${btn("tab", "К журналу", "clock", "jobs", "link")}</div>` : ""}
    ${archiveWarning(latest) ? `<div class="notice warn spread"><span>${archiveWarning(latest)}</span>${latest.cloud === "error" && hasSource(latest) && s.cloud ? btn("upload", "Повторить выгрузку", "cloud", latest.id, "small") : btn("details", "Открыть копию", "box", latest.id, "small")}</div>` : jobs[0]?.state === "error" ? `<div class="err spread"><span>${e(jobs[0].message)}</span>${btn("tab", "Открыть журнал", "", "jobs", "small")}</div>` : ""}
    <div class="hero"><section class="feature"><div class="sub">${restored ? "Последнее восстановление" : "Восстановление"}</div><div class="text">
    ${restored ? `<h2>${exact(restored.restoredAt)}</h2><p>База ${e(restored.restored)}<br>Архив от ${exact(restored.created)}</p>` : "<h2>Восстановление ещё не проверяли</h2>"}
    </div>${restored ? btn("details", "Открыть исходный архив", "box", restored.id, "small") : latest ? btn("restore", "Проверить восстановление", "restore", latest.id, "small") : ""}</section>
    <section class="box latest"><div class="sub">${svg("box")} Последняя копия</div><div><h2>${latest ? exact(latest.created) : "Нет копий"}</h2>
    <p>${latest ? size(latest.size) + ", " + duration(latest.durationMs) + "<br>ID " + e(latest.id.slice(0, 8)) : "Сначала создайте архив"}</p></div>${latest ? `<div class="actions">${btn("details", "Подробнее", "box", latest.id, "link")}${btn("download", "Скачать", "download", latest.id, "link")}</div>` : ""}</section></div></div>
    <div class="tabs">${Object.entries(tabs)
      .map(([k, v]) =>
        btn(
          "tab",
          v + (k === "archives" ? ` <span>${arr.length}</span>` : ""),
          "",
          k,
          k === tab ? "on" : "",
        ),
      )
      .join("")}</div>${body}`;
}
// Привязываем окно к выбранному источнику, включая контейнер в ключе базы.
function validTarget(t) {
  if (t.pid !== pid || (t.pid && !profiles[t.pid])) return false;
  const s = current();
  if (t.db && (db !== t.db || !s?.databases.includes(t.db) || errors[pid])) return false;
  if (t.scope?.startsWith("db:") && !s?.databases.includes(t.scope.slice(3))) return false;
  if (t.scope?.startsWith("node:") && !s?.nodes?.some((n) => n.name === t.scope.slice(5))) return false;
  return true;
}
function show(title, html) {
  $("#alert").hidden = true;
  modal.innerHTML = `<div class="spread"><h2 id="modalTitle">${e(title)}</h2>${btn("close", "", "close", "", "link", "Закрыть")}</div><div class="flow">${html}</div>`;
  modal.target = { pid, db: modal.querySelector("[data-database]")?.dataset.database || "" };
  if (!modal.open) {
    if (!history.state?.dialog && !returning) {
      rememberPage(false);
      history.pushState({ dialog: true, view: history.state.view }, "");
    }
    modal.showModal();
  }
  modal.scrollTop = 0;
}
function form(title, html, label, submit) {
  show(
    title,
    `<form autocomplete="off"><fieldset class="flow">${html}<div class="err" role="alert"></div><div class="actions">${btn("close", "Отмена")}<button type="submit" class="primary">${label}</button></div></fieldset></form>`,
  );
  const target = modal.target;
  const node = modal.querySelector("form"),
    fields = node.querySelector("fieldset");
  node.onsubmit = async (ev) => {
    ev.preventDefault();
    if (actionBusy) return;
    const values = Object.fromEntries(new FormData(node));
    // Поля ключей очищаем до ожидания ответа, в том числе при отказе агента.
    for (const input of node.querySelectorAll("input[type=password]")) input.value = "";
    actionBusy = true;
    fields.disabled = true;
    const cross = modal.querySelector("[data-action=close]");
    cross.disabled = true;
    node.querySelector(".err").textContent = "";
    const button = node.querySelector("[type=submit]"),
      original = button.textContent;
    button.textContent = "Подождите";
    try {
      if (!validTarget(target))
        throw new Error("Источник изменился. Закройте форму и выберите сервер и базу заново.");
      if ((target.db || target.scope) && pending[target.pid])
        throw new Error("Идёт обновление списка баз. Дождитесь результата и проверьте выбор.");
      await submit(values, target);
    } catch (err) {
      node.querySelector(".err").textContent = err.message;
    } finally {
      actionBusy = false;
      fields.disabled = false;
      cross.disabled = false;
      button.textContent = original;
      delete values.accessKey;
      delete values.secretKey;
      delete values.otp;
      delete values.passphrase;
      delete values.repeat;
    }
  };
  node.querySelector("input,select")?.focus();
}
function storageHint(mode) {
  if (advanced(current())) return storageDescription(mode);
  if (mode === "both")
    return "Архив останется на сервере. Агент также отправит его в Yandex Object Storage.";
  if (mode === "s3") return "После успешной передачи в S3 агент удалит архив с диска сервера.";
  return "Архив останется только на сервере. При потере диска понадобится независимая копия.";
}
function storage(value = "") {
  if (advanced(current())) return storageChoices(value);
  const cloud = current().cloud;
  const mode = cloud ? value || "both" : "local";
  return `<label>Место хранения<select name="storage">${Object.entries(locations)
    .map(
      ([k, v]) =>
        `<option value="${k}" ${k === mode ? "selected" : ""} ${k !== "local" && !cloud ? "disabled" : ""}>${v}</option>`,
    )
    .join("")}</select></label>
  <p id="storageHint" aria-live="polite">${cloud ? "" : "Облако не настроено. "}${storageHint(mode)}</p>`;
}
function context() {
  return `<div class="notice" data-database="${e(db)}">${e(profiles[pid].name)} → <strong>${e(dbPath(current(), db))}</strong></div>`;
}
// При обрыве в памяти вкладки остаётся только номер запроса. Саму команду не сохраняем.
const restoreKey = (server, key) => "restore:" + server + ":" + key;
function restoreNotice(s) {
  const requestId = sessionStorage.getItem(restoreKey(pid, db));
  if (!requestId) return "";
  const j = list(s, db, "jobs").find((j) => j.op === "restore" && j.requestId === requestId);
  const text = j
    ? `<strong>Восстановление найдено в журнале</strong> ${jobBadge(j)}<br>Задание <code>${e(j.id)}</code><br>База ${e(j.target)}`
    : "<strong>Восстановление пока не найдено</strong><br>Обновите журнал и проверьте базу на сервере. Не запускайте восстановление повторно до сверки.";
  return `<div id="restoreNotice" class="notice spread ${j ? "" : "warn"}" role="status"><div>${text}<br>Запрос <code>${e(requestId)}</code></div><div class="actions">${btn("check", "Обновить", "reload", "", "small")}${!j || !working(j) ? btn("ackRestore", "Результат проверен", "", "", "small") : ""}</div></div>`;
}
async function run(cmd, target) {
  if (!target.db || !validTarget(target) || (cmd.id && archive(cmd.id)?.db !== target.db))
    throw new Error("База или архив больше недоступны. Закройте форму и выберите источник заново.");
  const key = restoreKey(target.pid, target.db);
  if (cmd.op === "restore") {
    if (sessionStorage.getItem(key))
      throw new Error("Проверьте предыдущее восстановление в журнале и подтвердите результат.");
    sessionStorage.setItem(key, cmd.requestId);
  }
  try {
    await sync(target.pid, cmd);
    if (!connected) return;
    if (cmd.op === "restore") sessionStorage.removeItem(key);
  } catch (err) {
    if (!connected) return;
    if (err.status && err.status < 500) {
      if (cmd.op === "restore") sessionStorage.removeItem(key);
      throw err;
    }
    // После обрыва разрешаем только чтение состояния, без повторного запуска задания.
    tab = cmd.op === "schedule" ? "schedule" : "jobs";
    draw();
    show(
      "Результат требует проверки",
      context() +
        `<p>${e(err.message)}</p>
      ${cmd.op === "restore" ? `<p>После подключения ARCA поищет в журнале запрос <code>${e(cmd.requestId)}</code>. Автоматического повтора не будет.</p>` : ""}
      <p>Задание могло быть принято. Проверьте связь и ${tab === "jobs" ? "журнал" : "расписание"} перед повторным запуском.</p>
      ${btn("check", "Проверить связь", "reload", "", "primary")}`,
    );
    return;
  }
  if (cmd.op !== "schedule") tab = "jobs";
  modal.close();
  draw();
  toast(cmd.op === "schedule" ? "Расписание сохранено" : "Задание принято. Статус появится в журнале.");
}
function addServer() {
  form(
    "Добавить сервер",
    `<label>Название<input name="name" required maxlength="40" placeholder="Север"></label><label>Адрес SSH<input name="host" required placeholder="db.example.org"></label>
    <div class="cols"><label>Порт<input type="number" name="port" min="1" max="65535" value="22" required></label><label>Пользователь<input name="user" value="arca" required></label></div>
    <details class="guide notice"><summary>Где взять адрес и отпечаток?</summary><p>Попросите администратора агента прислать адрес, порт и пользователя SSH. Для учебного сервера в Docker укажите <code>host.docker.internal</code> и проброшенный порт.</p><p>Отдельно запросите отпечаток Ed25519 сервера, который начинается с <code>SHA256:</code>. Проверьте его по доверенному каналу. Ключ клиента уже подключён к веб-контейнеру.</p></details>`,
    "Получить отпечаток",
    async (p) => {
      const { pin } = await api({ action: "probe", ...p });
      const confirm = (otp) =>
        form(
          "Сверка ключа SSH",
          `<p>Сравните отпечаток Ed25519 с данными администратора для ${e(p.name)}.</p>
        <div class="notice"><code>${e(pin)}</code></div>
        ${otp ? otpField : '<label>Эталон от администратора<input name="reference" required maxlength="60" placeholder="SHA256:" spellcheck="false"></label><p>Получите эталон по отдельному доверенному каналу. Вставьте его целиком.</p>'}`,
          "Подключить",
          async (values) => {
            try {
              if (!otp && values.reference.trim() !== pin)
                throw new Error(
                  "Отпечатки различаются. Подключение остановлено. Уточните ключ у администратора.",
                );
              const result = await api({ action: "add", ...p, pin, otp: values.otp });
              profiles = await api({ action: "profiles" });
              modal.close();
              navigate(result.pid);
              sync(result.pid);
            } catch (err) {
              if (err.status === 428) confirm(true);
              else throw err;
            }
          },
        );
      confirm(false);
    },
  );
}
const otpField =
  '<label>Второй фактор SSH<input name="otp" autocomplete="one-time-code" type="password" required></label>';
function details(a) {
  show(
    "Карточка архива",
    `${context()}<dl>
    ${line("Создание", exact(a.created) + " " + e(tz))}${line("ID", `<code>${e(a.id)}</code>`)}
    ${line("Размер и длительность", size(a.size) + ", " + duration(a.durationMs))}
    ${line("Хранение", places(a))}
    ${line("Шифрование", archiveSecurity(a))}
    ${line("SHA-256", a.verified ? badge("Совпадает", "ok", "ok") : "Не подтверждена")}
    ${line("Оглавление pg_restore", a.toc ? badge("Прочитано", "ok", "ok") : "Не подтверждено")}
    ${line("Восстановление", a.restoredAt ? exact(a.restoredAt) + "<br>" + e(a.restored) : "Не проверяли")}
    </dl><code>${e(a.sha256)}</code>${archiveWarning(a) ? `<div class="notice warn">${archiveWarning(a)}</div>` : ""}${a.error ? `<div class="${diskWarning(a) ? "notice" : "err"}">${e(a.error)}</div>` : ""}
    <div class="notice spread"><span>На случай потери сервера</span>${btn("recovery", "Карточка восстановления", "download", a.id, "small")}</div>
    <div class="actions">${btn("download", "Скачать", "download", a.id)}${btn("verify", "Проверить архив", "shield", a.id)}
    ${advanced(current()) && newDestinations(a).length ? btn("copy", "Копировать в S3", "cloud", a.id) : ""}
    ${current().cloud && hasSource(a) && !["ok", "pending"].includes(a.cloud) && (!advanced(current()) || actual(a).length || ruleFor(current(), "db:" + a.db).targets.length) ? btn("upload", a.cloud === "error" ? "Повторить выгрузку" : "Выгрузить в S3", "cloud", a.id) : ""}
    ${btn("restore", "Восстановить", "restore", a.id, "primary")}</div>`,
  );
}
async function download(a) {
  const id = pid;
  if (!/^[a-f0-9]{32}$/.test(a.id)) throw new Error("Неверный идентификатор архива.");
  show("Получаем архив", "<p>Веб-сервер сверит SHA-256 перед передачей файла в браузер.</p>");
  const blob = await api({ action: "rpc", pid: id, cmd: { op: "download", id: a.id }, sha256: a.sha256 });
  if (blob.size !== a.size) throw new Error("Получен неполный файл. Обновите сведения об архиве.");
  const digest = await crypto.subtle.digest("SHA-256", await blob.arrayBuffer());
  const actual = Array.from(new Uint8Array(digest), (value) => value.toString(16).padStart(2, "0")).join(
    "",
  );
  if (actual !== a.sha256)
    throw new Error("Сумма файла в браузере отличается. Не используйте архив. Проверьте его на сервере.");
  if (!modal.open || pid !== id || $("#modalTitle").textContent !== "Получаем архив") return;
  const link = document.createElement("a");
  link.href = URL.createObjectURL(blob);
  link.download = `arca-${a.id}.dump`;
  link.click();
  setTimeout(() => URL.revokeObjectURL(link.href), 60000);
  show(
    "Архив передан браузеру",
    `<p>Браузер сверил SHA-256 с карточкой. Сумма совпала. Файл на вашем диске ещё не проверен.</p><code>${e(a.sha256)}</code><p>На macOS выполните в папке загрузки команду и сравните результат с этой суммой.</p><div class="notice"><code>shasum -a 256 ${e(link.download)}</code></div>${btn("close", "Готово", "", "", "primary")}`,
  );
}
// История хранит только номер экрана. Формы, ключи и команды в неё не попадают.
const pages = new Map();
let returning = false;
history.scrollRestoration = "manual";
function rememberPage(push = true) {
  const old = history.state?.view;
  const route = { pid, db, lostDb, panel, tab, filter, onlyProblems };
  if (push && pages.has(old) && JSON.stringify(pages.get(old)) === JSON.stringify(route)) return;
  const view = crypto.randomUUID();
  pages.set(view, route);
  if (pages.size > 120) pages.delete(pages.keys().next().value);
  if (push && !history.state?.dialog) history.pushState({ view }, "");
  else history.replaceState({ view }, "");
}
window.addEventListener("popstate", (ev) => {
  if (!connected) return;
  if (returning) {
    returning = false;
    rememberPage(false);
    return;
  }
  if (actionBusy) {
    rememberPage(false);
    return;
  }
  if (modal.open) modal.close();
  const route = pages.get(ev.state?.view);
  if (route && (!route.pid || profiles[route.pid])) {
    ({ pid, db, lostDb, panel, tab, filter, onlyProblems } = route);
  } else {
    pid = db = panel = lostDb = "";
    tab = "archives";
    filter = "all";
    onlyProblems = false;
  }
  draw();
  rememberPage(false);
  window.scrollTo(0, 0);
});
function navigate(id = "", name = "") {
  panel = "";
  onlyProblems = false;
  pid = id;
  db = name;
  lostDb = "";
  tab = "archives";
  draw();
  rememberPage();
  window.scrollTo(0, 0);
}
// Показываем одинаковое местное время и при системной локали с 12-часовым форматом.
function russianDate(iso) {
  return iso.slice(0, 10).split("-").reverse().join(".");
}
function plannedTime(day, clock) {
  if (!/^[0-9]{2}\.[0-9]{2}\.[0-9]{4}$/.test(day) || !/^[0-9]{2}:[0-9]{2}$/.test(clock))
    throw new Error("Введите дату в формате ДД.ММ.ГГГГ и время в формате ЧЧ:ММ.");
  const iso = day.split(".").reverse().join("-") + "T" + clock;
  const moment = new Date(iso);
  if (
    !Number.isFinite(moment.getTime()) ||
    new Date(moment.getTime() - moment.getTimezoneOffset() * 60000).toISOString().slice(0, 16) !== iso
  )
    throw new Error("Такой даты или времени нет. Проверьте день, месяц и часы.");
  if (moment.getTime() < Date.now() - 60000) throw new Error("Укажите будущий запуск.");
  return moment.toISOString();
}
function schedule() {
  const sc = list(current(), db, "schedules")[0],
    next = sc ? new Date(sc.next) : new Date(Date.now() + 3600000);
  const local = new Date(next.getTime() - next.getTimezoneOffset() * 60000).toISOString().slice(0, 16);
  form(
    "Расписание",
    `${context()}<div class="cols"><div><label for="nextDay">Дата запуска</label><div class="row calendar">
    <input required id="nextDay" name="day" maxlength="10" placeholder="ДД.ММ.ГГГГ" value="${russianDate(local)}">
    <input type="date" id="picker" tabindex="-1" aria-label="Выбрать дату запуска" value="${local.slice(0, 10)}">
    </div></div><label>Время (${e(tz)})<input name="clock" required placeholder="ЧЧ:ММ" maxlength="5" value="${local.slice(11)}"></label></div>
    <label>Интервал в минутах<input name="minutes" type="number" min="1" max="525600" value="${e(sc?.minutes || 1440)}" required></label>${encryptionHint(current())}${storage(sc?.storage)}`,
    "Сохранить",
    (v, target) =>
      run(
        {
          op: "schedule",
          db: target.db,
          minutes: Number(v.minutes),
          next: plannedTime(v.day, v.clock),
          storage: v.storage,
        },
        target,
      ),
  );
  modal.querySelector("form").dataset.draft = "schedule";
  const picker = $("#picker"),
    day = $("#nextDay");
  if (typeof picker.showPicker === "function") {
    const button = document.createElement("button");
    button.type = "button";
    button.innerHTML = svg("calendar");
    button.setAttribute("aria-label", "Выбрать в календаре");
    button.title = "Выбрать в календаре";
    picker.parentElement.append(button);
    button.onclick = () => {
      picker.value = day.value.split(".").reverse().join("-");
      picker.showPicker();
    };
    picker.onchange = () => {
      if (picker.value) day.value = russianDate(picker.value);
    };
  }
}
modal.addEventListener("close", () => {
  if (!modal.open) {
    modal.replaceChildren();
    if (connected && history.state?.dialog && !returning) {
      returning = true;
      history.back();
    }
  }
});
document.addEventListener("change", (ev) => {
  if (ev.target.id === "nodePicker") {
    const node = current().nodes.find((item) => item.name === ev.target.value);
    if (node?.databases?.length) navigate(pid, node.databases[0]);
    else {
      draw();
      toast("В контейнере нет доступных баз. Выберите другой контейнер.");
    }
  }
  if (ev.target.name === "storage") $("#storageHint").textContent = storageHint(ev.target.value);
  if (ev.target.id === "filter") {
    filter = ev.target.value;
    draw();
    rememberPage(false);
  }
});
modal.addEventListener("cancel", (ev) => {
  if (actionBusy) ev.preventDefault();
});
document.addEventListener("click", async (ev) => {
  const element = ev.target.closest("button[data-action]");
  if (!element || actionBusy) return;
  const { action, id } = element.dataset;
  const a = archive(id);
  try {
    switch (action) {
      case "resume":
        resumeDraft();
        break;
      case "discard":
        pendingDraft = null;
        draw();
        break;
      case "recovery":
        recoveryDialog(a);
        break;
      case "saveRecovery":
        downloadRecovery(a);
        break;
      case "panel":
        modal.close();
        switchPanel(id);
        break;
      case "choose":
        switchPanel(panel, id);
        break;
      case "problems":
        onlyProblems = !onlyProblems;
        draw();
        rememberPage(false);
        break;
      case "editRule":
        editRule(id);
        break;
      case "newStore":
        newStore();
        break;
      case "testStore":
        testStore(id);
        break;
      case "storeInfo":
        storeInfo(id);
        break;
      case "rename":
        renameStore(id);
        break;
      case "keys":
        rotateKeys(id);
        break;
      case "toggle":
        toggleStore(id);
        break;
      case "openCopy":
        navigate(pid, a.db);
        details(a);
        break;
      case "copy":
        copyElsewhere(a);
        break;
      case "home":
        navigate();
        break;
      case "open":
        navigate(...id.split(":"));
        break;
      case "server":
        if (panel) switchPanel(panel, id);
        else navigate(id);
        break;
      case "db":
        navigate(pid, id);
        break;
      case "tab":
        tab = id;
        draw();
        rememberPage();
        document.querySelector(".tabs")?.scrollIntoView({ block: "nearest" });
        break;
      case "check": {
        const id = pid;
        modal.close();
        if (pending[id]) {
          toast("Проверяем связь");
          break;
        }
        element.disabled = true;
        toast("Получаем состояние агента");
        await sync(id, { op: "status" });
        if (connected && id === pid)
          toast(
            errors[id]
              ? "Данные не обновлены. Проверьте сообщение сервера."
              : "Связь установлена. Данные обновлены.",
          );
        break;
      }
      case "refresh":
        refresh();
        toast("Запрашиваем состояние серверов");
        break;
      case "alerts":
        alertSettings();
        break;
      case "testAlert":
        testAlert();
        break;
      case "enableAlerts":
        await enableAlerts();
        break;
      case "disableAlerts":
        setAlerts(false);
        alertSettings();
        break;
      case "encryption":
        encryptionForm();
        break;
      case "exit": {
        const promise = api({ action: "logout" });
        lock();
        await promise.catch(() => {});
        break;
      }
      case "close":
        modal.close();
        break;
      case "add":
        addServer();
        break;
      case "otp":
        form("Вход по SSH", otpField, "Подтвердить", async (v) => {
          await sync(pid, { op: "status" }, v.otp);
          modal.close();
        });
        break;
      case "remove":
        form(
          "Отключить профиль?",
          `<p>Профиль «${e(profiles[pid].name)}» и его отпечаток будут удалены из ARCA Web. Сервер и архивы сохранятся.</p>`,
          "Отключить",
          async () => {
            await api({ action: "remove", pid });
            delete profiles[pid];
            delete cache[pid];
            delete errors[pid];
            modal.close();
            navigate();
          },
        );
        break;
      case "backup":
        form(
          "Создать копию",
          context() + encryptionHint(current()) + storage(),
          "Создать копию",
          (v, target) =>
            run(
              { op: "backup", db: target.db, storage: v.storage, requestId: crypto.randomUUID() },
              target,
            ),
        );
        break;
      case "details":
        details(a);
        break;
      case "schedule":
        schedule();
        break;
      case "stop":
        form("Отключить расписание?", context(), "Отключить", (_, target) =>
          run({ op: "schedule", db: target.db, minutes: 0 }, target),
        );
        break;
      case "verify":
      case "upload":
        form(
          action === "verify" ? "Проверить архив" : "Передать копию в S3",
          context() +
            `<p>${exact(a.created)}, ${size(a.size)}</p><code>${e(id)}</code>` +
            (action === "upload" && retryHint(a) ? `<div class="notice warn">${retryHint(a)}</div>` : "") +
            (action === "verify"
              ? "<p>Агент сверит SHA-256 и прочитает оглавление архива. Новая база при этом не создаётся.</p>"
              : advanced(current())
                ? uploadPlan(a)
                : ""),
          action === "verify" ? "Проверить архив" : "Выгрузить",
          (_, target) => run({ op: action, id }, target),
        );
        break;
      case "ackRestore":
        sessionStorage.removeItem(restoreKey(pid, db));
        draw();
        break;
      case "restore":
        if (sessionStorage.getItem(restoreKey(pid, db))) {
          modal.close();
          tab = "jobs";
          draw();
          document.querySelector("#restoreNotice")?.scrollIntoView({ block: "center" });
          break;
        }
        form(
          "Восстановление в новую базу",
          `${context()}<p>Копия от ${exact(a.created)}</p><code>${e(id)}</code>
        <p>Это контрольное восстановление в новую базу. Права исходных пользователей не переносятся.</p>
        <label>Новая база на сервере «${e(profiles[pid].name)}»<input name="target" pattern="arca_test_[a-z0-9_]{1,53}" value="arca_test_${Date.now().toString(36)}" required></label>
        <p>Используйте префикс <code>arca_test_</code>, затем латинские строчные буквы, цифры или подчёркивания.</p>
        <label class="check"><input type="checkbox" required>Подтверждаю восстановление в отдельную базу</label>`,
          "Восстановить",
          (v, target) =>
            run(
              { op: "restore", id, target: v.target, confirm: true, requestId: crypto.randomUUID() },
              target,
            ),
        );
        break;
      case "download":
        await download(a);
        break;
    }
  } catch (err) {
    if (!connected) return;
    show("Действие не выполнено", `<div class="err">${e(err.message)}</div>${btn("close", "Закрыть")}`);
  }
});
boot();
