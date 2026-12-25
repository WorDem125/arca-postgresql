"use strict";

// В уведомление не попадают названия баз, профиль или сообщения службы.
const alertChoice = "arca.notifications",
  alertHistory = "arca.notified";
const observedJobs = new Map(),
  watching = new Set();
let deliveryError = "";
function browserPermission() {
  if (!window.isSecureContext || typeof window.Notification !== "function") return "unavailable";
  return Notification.permission;
}
function alertMode() {
  try {
    const mode = localStorage.getItem(alertChoice);
    if (!["on", "errors"].includes(mode)) return "";
    if (browserPermission() === "granted") return mode;
    // После отзыва разрешения включить рассылку сможет только сам пользователь.
    localStorage.removeItem(alertChoice);
    deliveryError = "Разрешение отозвано. Восстановите его в браузере и включите уведомления заново.";
  } catch {}
  return "";
}
function alertsEnabled() {
  return !!alertMode();
}
function setAlerts(on, errorsOnly = false) {
  try {
    if (on && browserPermission() === "granted")
      localStorage.setItem(alertChoice, errorsOnly ? "errors" : "on");
    else localStorage.removeItem(alertChoice);
    deliveryError = "";
  } catch {
    deliveryError = "Браузер блокирует сохранение настройки. Разрешите локальные данные сайта.";
  }
}
function testAlert() {
  if (alertsEnabled()) {
    try {
      const n = new Notification("ARCA", {
        body: "Проверка уведомлений. Задание не запускалось.",
        tag: "arca-test",
        silent: true,
      });
      n.onerror = () => {
        failedDelivery();
        if (modal.open && modal.querySelector("#alertOptions")) alertSettings();
      };
      $("#testResult").textContent = "Запрос передан браузеру. Проверьте системные уведомления.";
    } catch {
      failedDelivery();
      alertSettings();
    }
  } else alertSettings();
}
function alertSettings() {
  const permission = browserPermission(),
    active = alertsEnabled();
  const labels = {
    default: "Ещё не запрошено",
    granted: "Разрешено",
    denied: "Заблокировано",
    unavailable: "Не поддерживается",
  };
  const hint =
    permission === "denied"
      ? "Откройте настройки сайта в браузере, разрешите уведомления для локального адреса ARCA и вернитесь сюда."
      : permission === "unavailable"
        ? "Откройте локальный адрес ARCA в браузере с поддержкой системных уведомлений."
        : "Если сообщения не появляются, проверьте настройки уведомлений для браузера в операционной системе.";
  show(
    "Уведомления",
    `<dl>${line("В этом браузере", active ? "Включены" : "Выключены")}${line("Разрешение сайта", labels[permission] || "Неизвестно")}</dl>
 <div id="alertOptions" class="flow">
 <p>Сообщения относятся ко всем подключённым серверам. На экране видны только тип операции и результат.</p>
 ${
   active
     ? `<label class="check"><input type="checkbox" id="errorsOnly" ${alertMode() === "errors" ? "checked" : ""}>Только ошибки</label>
 <p>Снимите отметку, чтобы получать и сообщения об успешном завершении. Тестовое уведомление не запускает задание.</p>
 ${btn("testAlert", "Тестовое уведомление", "bell")}<p id="testResult" role="status"></p>`
     : ""
 }
 <p>Оставьте вкладку открытой. Проверка работает и в фоне до окончания сеанса. Если браузер приостановит вкладку, сообщение может прийти позже.</p>
 <p>${hint}</p>${deliveryError ? `<div class="err">${e(deliveryError)}</div>` : ""}
 <div class="actions">${btn("close", "Закрыть")}${permission === "denied" || permission === "unavailable" ? btn("alerts", "Обновить статус", "reload") : ""}${active ? btn("disableAlerts", "Отключить", "bell") : permission === "denied" || permission === "unavailable" ? "" : btn("enableAlerts", "Включить", "bell", "", "primary")}</div></div>`,
  );
  $("#alertOptions").dataset.permission = permission;
  const checkbox = $("#errorsOnly");
  if (checkbox)
    checkbox.onchange = () => {
      if (alertsEnabled()) setAlerts(true, checkbox.checked);
      else alertSettings();
    };
}
// Изменение разрешения через настройки сайта отслеживаем и при открытом окне.
function checkAlertPermission() {
  const active = alertsEnabled();
  const form = document.querySelector("#alertOptions");
  if (
    form &&
    (form.dataset.permission !== browserPermission() || active !== !!form.querySelector("#errorsOnly"))
  )
    alertSettings();
}
async function enableAlerts() {
  try {
    const permission =
      browserPermission() === "default" ? await Notification.requestPermission() : browserPermission();
    if (!connected || !modal.open || !modal.querySelector("[data-action=enableAlerts]")) return;
    setAlerts(permission === "granted");
    if (permission === "default")
      deliveryError = "Разрешение не получено. Вы можете включить уведомления позже.";
  } catch {
    deliveryError = "Браузер отклонил запрос. Проверьте разрешение в настройках сайта.";
  }
  if (connected && modal.open) alertSettings();
}
function failedDelivery() {
  setAlerts(false);
  deliveryError = "Браузер не смог показать сообщение. Проверьте разрешения и снова включите уведомления.";
  if (connected) toast(deliveryError);
}
async function deliverJobs(id, events) {
  function send() {
    if (!connected || !profiles[id] || !alertsEnabled()) return;
    let seen = JSON.parse(localStorage.getItem(alertHistory) || "[]");
    if (!Array.isArray(seen)) seen = [];
    const known = new Set(seen);
    for (const item of events) {
      const tag = "arca-" + id + "-" + item.id;
      if (known.has(tag)) continue;
      if (alertMode() === "errors" && item.state !== "error") continue;
      const title = Object.hasOwn(taskNames, item.op) ? taskNames[item.op] : "Задание";
      const n = new Notification("ARCA", {
        body: title + (item.state === "error" ? ". Ошибка. Проверьте журнал." : ". Готово"),
        tag,
        silent: true,
      });
      n.onerror = failedDelivery;
      known.add(tag);
    }
    localStorage.setItem(alertHistory, JSON.stringify([...known].slice(-1500)));
  }
  try {
    // Вторая вкладка проверит список уже показанных заданий после первой.
    if (navigator.locks) await navigator.locks.request("arca-alerts", send);
    else send();
  } catch {
    failedDelivery();
  }
}
function observeJobs(id, data) {
  const previous = observedJobs.get(id);
  const finished = (data.jobs || []).filter(
    (j) =>
      typeof j.id === "string" &&
      /^[a-zA-Z0-9_-]{1,100}$/.test(j.id) &&
      ["done", "error"].includes(j.state),
  );
  observedJobs.set(id, new Set(finished.map((j) => j.id)));
  // При первом чтении не рассылаем старые записи из журнала.
  if (!previous || !alertsEnabled()) return;
  const events = finished.filter((j) => !previous.has(j.id)).reverse();
  if (events.length) void deliverJobs(id, events);
}
async function watchWhileEditing(id) {
  // Фоновое чтение не изменяет данные открытой формы.
  if (watching.has(id) || Date.now() - (attempted[id] || 0) < 12000) return;
  watching.add(id);
  attempted[id] = Date.now();
  const stamp = revision[id],
    token = sessionStorage.token;
  try {
    const data = await api({ action: "rpc", pid: id, cmd: { op: "status" } });
    if (connected && sessionStorage.token === token && profiles[id] && stamp === revision[id])
      observeJobs(id, data);
  } catch {
    // После закрытия формы обычное обновление покажет ошибку подключения.
  } finally {
    watching.delete(id);
  }
}

// Один пароль на весь сервер. Ключи и пароли не включаем в черновики или паспорт.
const encryptionMode = (s) =>
  s?.encryption === "on" ? "Включено" : s?.encryption === "off" ? "Выключено" : "";
function encryptionButton(s) {
  return encryptionMode(s)
    ? btn(
        "encryption",
        s.encryption === "on" ? "Шифрование включено" : "Шифрование выключено",
        "shield",
        "",
        "small",
      )
    : "";
}
function encryptionHint(s) {
  if (!encryptionMode(s)) return "";
  return `<p>Шифрование новых архивов на сервере ${encryptionMode(s).toLowerCase()}. Режим меняется в разделе «Хранилища».</p>`;
}
function archiveMark(a) {
  return a.encrypted === true
    ? badge("Зашифрован", "ok", "shield")
    : a.encrypted === false
      ? badge("Без шифрования")
      : "";
}
function archiveSecurity(a) {
  return (
    (archiveMark(a) || "Агент не сообщил режим") +
    (a.keyId ? `<small>Идентификатор ключа <code>${e(a.keyId)}</code></small>` : "")
  );
}
function encryptedWarning(a) {
  return a.encrypted
    ? `<div class="notice warn">Архив зашифрован. До импорта на новом сервере задайте тот же пароль. В JSON его нет.${a.keyId ? `<br>Идентификатор ключа <code>${e(a.keyId)}</code>` : ""}</div>`
    : "";
}
function encryptionForm() {
  const state = current();
  if (!encryptionMode(state)) throw new Error("Агент не сообщил режим шифрования. Обновите состояние.");
  const disabled = state.encryption === "on",
    first = !disabled && !state.keyId;
  const password = (label, name) =>
    `<label>${label}<input type="password" required name="${name}" autocomplete="off" spellcheck="false" autocapitalize="off" maxlength="256"></label>`;
  form(
    "Шифрование архивов",
    operatorContext() +
      `<p>Режим действует для новых архивов всех баз сервера, включая копии по расписанию. Ранее созданные файлы не изменятся.</p>
 <p>Агент использует age с scrypt. Пароль хранится в защищённом файле сервера для работы по расписанию. После отключения он остаётся для чтения старых копий.</p>
 ${state.keyId ? `<p>Идентификатор ключа <code>${e(state.keyId)}</code></p>` : ""}
 ${first ? `<div class="notice warn">Сохраните пароль в безопасном месте вне сервера. При потере сервера без пароля зашифрованные архивы открыть не удастся. Для импорта с прежнего сервера задайте тот же пароль.</div>` : ""}
 ${password(first ? "Новый пароль" : "Текущий пароль", "passphrase")}
 ${first ? `<p>От 16 до 256 байт UTF-8 без переносов строк и пробелов по краям. Русская буква обычно занимает два байта.</p>${password("Повторите пароль", "repeat")}` : ""}
 <label class="check"><input type="checkbox" required>${first ? "Пароль сохранён отдельно от сервера" : disabled ? "Новые архивы будут создаваться без шифрования" : "Новые архивы будут зашифрованы прежним паролем"}</label>`,
    disabled ? "Отключить шифрование" : "Включить шифрование",
    async (v, t) => {
      if (
        errors[t.pid] ||
        pending[t.pid] ||
        current()?.keyId !== state.keyId ||
        current()?.encryption !== state.encryption
      )
        throw new Error("Обновите состояние сервера и заново откройте настройки.");
      const bytes = new TextEncoder().encode(v.passphrase).byteLength;
      if (
        bytes < 16 ||
        bytes > 256 ||
        /[\r\n\x00\uFFFD\uD800-\uDFFF]/u.test(v.passphrase) ||
        v.passphrase.trim() !== v.passphrase
      )
        throw new Error("Введите от 16 до 256 байт UTF-8 без переносов строк и пробелов по краям.");
      if (first && v.passphrase !== v.repeat)
        throw new Error("Пароли не совпадают. Введите оба значения заново.");
      const cmd = { op: "encryption", confirm: true, disabled, passphrase: v.passphrase };
      delete v.passphrase;
      delete v.repeat;
      await applySetting(
        cmd,
        disabled ? "Новые архивы будут без шифрования" : "Шифрование новых архивов включено",
      );
    },
  );
}
