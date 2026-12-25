import SwiftUI
import Foundation

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    // Крестик закрывает только окно. Завершение через ⌘Q остаётся штатным.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct ARCA: App {
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var appDelegate
    @StateObject var model = Store()
    @Environment(\.scenePhase) private var phase

    @LocalState private var inputMonitor: Any?

    private func observeInput() {
        guard inputMonitor == nil else { return }
        // Только события текущего приложения. Не читаем символы клавиш и содержимое полей.
        let actions: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .scrollWheel, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .swipe, .magnify, .rotate]
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: actions) { [weak model] event in
            guard let model, !model.locked else { return event }
            return model.recordActivity() ? event : nil
        }
    }

    init() {
        // Закрываем доступ других пользователей к новым файлам архивов и профилей.
        _ = umask(0o077)
        if ProcessInfo.processInfo.environment["ARCA_ASK"] == "yes" {
            // OpenSSH читает ответ из анонимного канала. Текст удалённого запроса не показываем.
            var parent = [CChar](repeating:0,count:4096)
            guard proc_pidpath(getppid(),&parent,UInt32(parent.count)) > 0,
                  String(cString:parent) == "/usr/bin/ssh",
                  Prompt.isOTP(CommandLine.arguments.last ?? "") else { exit(1) }
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let panel = NSAlert()
            panel.messageText = "Одноразовый код SSH"
            panel.informativeText = "Введите только 6–10 цифр из приложения-аутентификатора для профиля «" + (ProcessInfo.processInfo.environment["ARCA_PROFILE"] ?? "ARCA") + "». Никогда не вводите пароль Mac или кодовую фразу ключа."
            let field = NSSecureTextField(frame:NSRect(x:0,y:0,width:310,height:26))
            panel.accessoryView = field
            panel.addButton(withTitle:"Продолжить")
            panel.addButton(withTitle:"Отмена")
            panel.window.initialFirstResponder = field
            app.activate()
            while panel.runModal() == .alertFirstButtonReturn {
                let code = field.stringValue
                field.stringValue = ""
                if Prompt.valid(code) {
                    FileHandle.standardOutput.write(Data((code + "\n").utf8))
                    exit(0)
                }
                panel.messageText = "Код SSH должен содержать 6–10 цифр"
            }
            exit(1)
        }
    }

    var body: some Scene {
        Window("ARCA",id:"arca") {
            Dashboard()
                .environmentObject(model)
                .background(WindowBounds())
                .onAppear {
                    model.start()
                    model.startPolling()
                    observeInput()
                    if !CommandLine.arguments.contains("--background") { NSApp.activate() }
                }
                .alert("ARCA", isPresented:Binding(get:{ !model.notice.isEmpty && (!model.locked || model.notice.hasPrefix("Вход отменён")) },set:{ if !$0 { model.notice = "" } })) {
                    Button("Закрыть") { model.notice = "" }
                } message: { Text(model.notice) }
                .onChange(of:phase) { _, next in
                    if next == .background { model.leftApplication() }
                    if next == .active { model.allowAction() }
                }
                .onDisappear {
                    if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
                    inputMonitor = nil
                    if model.protected { model.lock() }
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.willSleepNotification)) { _ in
                    if model.protected { model.lock() }
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.screensDidSleepNotification)) { _ in
                    if model.protected { model.lock() }
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.sessionDidResignActiveNotification)) { _ in
                    if model.protected { model.lock() }
                }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.didResignActiveNotification)) { _ in
                    model.leftApplication()
                }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.willBecomeActiveNotification)) { _ in
                    model.allowAction()
                }
        }
        .defaultSize(width:1120,height:680)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("Переход") {
                Button("Предыдущий экран") {
                    guard NSApp.keyWindow?.sheetParent == nil, NSApp.modalWindow == nil else { return }
                    model.back()
                }.keyboardShortcut("[").disabled(model.locked || model.history.isEmpty)
            }
        }
    }
}

enum Modal: Hashable, Identifiable {
    case notifications, add, backup, schedule, restore, fingerprint, rule(String), copy, folder
    var id: Self { self }
}

struct Dashboard: View {
    @EnvironmentObject var model: Store
    @LocalState private var scheduleAfterRule:Store.Focus?
    @LocalState private var modal: Modal?
    @LocalState private var remove = false
    @LocalState private var acknowledge = false
    @AppStorage("Theme") private var theme = "system"

    var body: some View {
        // Высота списков и журнала не должна влиять на размер окна AppKit.
        GeometryReader { bounds in
            content.frame(width:bounds.size.width,height:bounds.size.height,alignment:.topLeading)
                .clipped()
        }
        .frame(minWidth:940,idealWidth:1120,maxWidth:.infinity,minHeight:570,idealHeight:680,maxHeight:.infinity)
    }

    private var content:some View {
        Group {
            if model.locked {
                // Экран входа занимает всё окно, даже когда рабочая область выровнена по левому краю.
                VStack(spacing: 0) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 48, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text("ARCA заблокирована")
                        .font(.title.bold())
                        .padding(.top, 18)
                    Text("Для входа используйте Touch ID или пароль Mac.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 8)
                    Button("Разблокировать") { model.authenticate() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                        .padding(.top, 22)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                VStack(spacing:0) {
                    if !model.profiles.isEmpty {
                        navigationBar
                        Divider()
                    }
                    HStack(spacing:0) {
                        sidebar.frame(width:212)
                            .background(Color(nsColor:.controlBackgroundColor))
                            .clipped()
                        Divider()
                        Group {
                            if let profile = model.profile {
                                if model.area == .matrix { Matrix() }
                                else { server(profile) }
                            } else { Welcome { modal = .add } }
                        }
                        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
                        .clipped()
                        .id(model.page)
                    }.frame(maxHeight:.infinity).clipped()
                }
                .sheet(item:$modal,onDismiss:{
                    if let destination = scheduleAfterRule {
                        scheduleAfterRule = nil
                        guard destination.profile == model.profile, let p = destination.profile,
                              model.info?.databases?.contains(destination.db) == true, !model.locked else { return }
                        model.visit(.database,server:p.id,db:destination.db)
                        // Сначала закрывается старый лист и обновляется выбор базы.
                        DispatchQueue.main.async {
                            guard modal == nil, !model.locked, model.area == .database,
                                  model.available(destination) else { return }
                            modal = .schedule
                        }
                    }
                }) { item in
                    LimitedSheet {
                    switch item {
                    case .notifications: NotificationSettings(alerts:model.alerts)
                    case .add: AddServer()
                    case .folder: MirrorSetup()
                    case .rule(let scope):
                        if let info = model.info { RuleEditor(snap:info,scope:scope) { db in scheduleAfterRule = Store.Focus(profile:model.profile,db:db) } }
                    case .copy:
                        if let item = model.archive, let info = model.info { CopySheet(item:item,snap:info) }
                    case .fingerprint:
                        if let profile = model.profile { Fingerprint(profile:profile) }
                    default: ActionSheetView(action:item)
                    }
                    }
                }

            }
        }
        .onChange(of:model.mirrorID) { _,_ in
            // При смене базы во время обновления закрываем форму, привязанную к предыдущей.
            if modal != .add { modal = nil }
        }
        .onChange(of:model.locked) { _, locked in
            if locked { modal = nil; acknowledge = false; remove = false }
        }
        .confirmationDialog("Снять блокировку новых заданий?",isPresented:$acknowledge,titleVisibility:.visible) {
            Button("Журнал проверен, снять блокировку") { model.acknowledge() }
            Button("Отмена",role:.cancel) {}
        } message: {
            Text("Продолжайте только после сверки с администратором. Команда не будет отправлена повторно. Новый запуск может создать ещё одну копию.")
        }
        .preferredColorScheme(theme == "dark" ? .dark : theme == "light" ? .light : nil)
        .confirmationDialog("Удалить профиль «\(model.profile?.name ?? "")» с Mac?",isPresented:$remove,titleVisibility:.visible) {
            Button("Удалить профиль",role:.destructive) { model.remove() }
            Button("Отмена",role:.cancel) {}
        } message: { Text("Ключ SSH, базы и архивы останутся на месте.") }
    }

    private var addButton: some View {
        Button("Добавить сервер",systemImage:"plus.circle") { modal = .add }.keyboardShortcut("n")
    }

    // Панель расположена в области содержимого окна. Прокручиваются только списки под ней.
    private var navigationBar:some View {
        HStack(spacing:12) {
            if model.area != .matrix {
                Button("Обзор",systemImage:"rectangle.grid.2x2") { model.visit(.matrix) }
                    .keyboardShortcut("1")
            }
            Spacer()
            Button("Проверить связь",systemImage:"arrow.clockwise") {
                if model.area == .matrix { model.refreshAll() }
                else if let p = model.profile { model.request(p,interactive:true) }
            }.keyboardShortcut("r").disabled(model.profile == nil || model.server.loading)
            if model.area == .database && model.profile != nil {
                Button("Расписание",systemImage:"calendar.badge.clock") { modal = .schedule }
                    .keyboardShortcut("t").disabled(!model.enabled || model.database.isEmpty)
                Button("Создать копию",systemImage:"plus") { modal = .backup }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("b").disabled(!model.enabled || model.database.isEmpty || model.ongoing)
            }
        }.labelStyle(.titleAndIcon).controlSize(.large).padding(.horizontal,16)
        .frame(height:54).background(Color(nsColor:.windowBackgroundColor))
    }

    private func section(_ area:Area,_ icon:String) -> some View {
        Button { model.visit(area) } label: {
            Label(area.title,systemImage:icon)
                .frame(maxWidth:.infinity,alignment:.leading)
                .padding(.horizontal,9).padding(.vertical,7).contentShape(Rectangle())
        }.buttonStyle(.plain)
        .background(model.area == area ? Color.accentColor.opacity(0.16) : .clear,in:RoundedRectangle(cornerRadius:8))
    }

    func heading(_ title:String) -> some View {
        Text(title).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.leading,8).padding(.top,10).padding(.bottom,3)
    }

    func showRule(_ id:String) {
        // Область и окно меняются вместе. При первом показе нельзя подставлять правило сервера.
        modal = .rule(id)
    }

    private var sidebar: some View {
        VStack(spacing:0) {
            ScrollView {
                VStack(alignment:.leading,spacing:2) {
                    heading("Серверы")
                    ForEach(model.profiles) { p in
                        let state = model.states[p.id]
                        Button { model.visit(.database,server:p.id) } label: {
                            HStack(spacing:10) {
                                Image(systemName:"server.rack").foregroundStyle(.tint)
                                VStack(alignment:.leading,spacing:2) {
                                    Text(p.name).lineLimit(1)
                                    Text(state?.status ?? "Ожидание").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }.padding(.horizontal,9).padding(.vertical,6).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .background(p.id == model.selected && model.area != .matrix ? Color.accentColor.opacity(0.14) : .clear,in:RoundedRectangle(cornerRadius:8))
                    }
                    if let info = model.info {
                        if info.v2 {
                            heading("Настройки сервера")
                            section(.stores,"cloud")
                            section(.rules,"slider.horizontal.3")
                            section(.encryption,"lock.shield")
                        }
                        ForEach(info.clusters) { node in
                            heading("Контейнер " + node.name)
                            ForEach(node.databases ?? [],id:\.self) { db in
                                Button { model.visit(.database,server:model.selected,db:db) } label: {
                                    HStack {
                                        Label(plainDB(db),systemImage:"cylinder.split.1x2").lineLimit(1)
                                        Spacer()
                                        Text(String(info.archivesFor(db).count)).foregroundStyle(.secondary)
                                    }.padding(.horizontal,9).padding(.vertical,6).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                .background(db == model.database && model.area == .database ? Color.accentColor.opacity(0.18) : .clear,in:RoundedRectangle(cornerRadius:8))
                            }
                        }
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,8).padding(.bottom,12)
            }.scrollBounceBehavior(.basedOnSize).clipped().id(model.page)
            Divider()
            HStack {
                addButton.buttonStyle(.plain)
                Spacer()
                Menu {
                    Button("Уведомления macOS",systemImage:"bell") { modal = .notifications }
                    Divider()
                    Picker("Оформление",selection:$theme) {
                        Text("Как в macOS").tag("system")
                        Text("Светлое").tag("light")
                        Text("Тёмное").tag("dark")
                    }.pickerStyle(.inline)
                    Divider()
                    Button(model.protected ? "Отключить блокировку" : "Включить блокировку") { model.authenticate(toggle:true) }
                    if model.protected {
                        Menu("Автоблокировка") {
                            Picker("Автоблокировка", selection: Binding(
                                get: { model.lockDelay }, set: { model.setLockDelay($0) }
                            )) {
                                ForEach(LockDelay.allCases, id: \.self) { delay in
                                    Text(delay.title).tag(delay)
                                }
                            }.pickerStyle(.inline)
                        }
                    }
                    Button("Заблокировать сейчас") { model.lock() }.keyboardShortcut("l")
                    Divider()
                    Button("Удалить профиль",role:.destructive) { remove = true }
                        .disabled(model.profile == nil || model.server.loading)
                } label: { Image(systemName:"gearshape").accessibilityLabel("Настройки") }
                    .help("Настройки").menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }.padding()
        }
    }

    func server(_ profile:Profile) -> some View {
        VStack(alignment:.leading,spacing:15) {
            if model.area == .database || model.info == nil {
            HStack {
                VStack(alignment:.leading,spacing:4) {
                    Text(model.database.isEmpty ? profile.name : plainDB(model.database))
                        .font(.largeTitle.bold()).lineLimit(1)
                    if !model.database.isEmpty { Text(model.displayPath).foregroundStyle(.secondary) }
                }
                Spacer()
                if model.server.loading || model.ongoing { ProgressView().controlSize(.small) }
                VStack(alignment:.trailing,spacing:5) {
                    if model.server.online && !model.database.isEmpty {
                        let bytes = model.copies.reduce(Int64(0)) { $0 + $1.size }
                        Label(bytesLabel(bytes) + " в архивах",systemImage:"archivebox").font(.headline)
                    }
                    if let time = model.server.time {
                        Text("Обновлено в \(time.formatted(date:.omitted,time:.standard))")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            }
            if let error = model.server.error {
                HStack {
                    Label(error,systemImage:"exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Spacer()
                    if model.server.keyChanged {
                        Button("Сверить отпечаток") { modal = .fingerprint }
                    } else {
                        Button("Проверить связь") { model.request(profile,interactive:true) }.disabled(model.server.loading)
                    }
                }
            }
            if let pending = model.server.receipt, !model.server.loading {
                HStack {
                    Text(pending.title + ", " + pending.db + ". Ответ не подтверждён. Проверьте журнал перед новым запуском.")
                        .foregroundStyle(.orange).help(pending.id)
                    Spacer()
                    if model.server.online {
                        Button("Проверить связь") { model.request(profile,interactive:true) }
                        Button("Я проверил журнал") { acknowledge = true }
                    }
                }
            } else if model.server.recovered != nil, model.server.online, model.lastAction?.requestId == model.server.recovered {
                Label("Задание найдено после обрыва связи", systemImage:"arrow.clockwise.circle").foregroundStyle(.secondary)
            }
            if let info = model.info {
                if !model.server.online {
                    Text("Показаны последние полученные данные. Действия приостановлены.").font(.callout).bold()
                }
                if model.area == .stores && info.v2 {
                    DestinationPage(snap:info).id(profile.id)
                } else if model.area == .encryption && info.v2 {
                    EncryptionPage(snap:info).id(profile.id)
                } else if model.area == .rules && info.v2 {
                    RulePage(snap:info,edit:showRule).id(profile.id)
                } else if let previous = model.missing[model.selected] {
                    ContentUnavailableView("Выберите базу заново",systemImage:"cylinder.split.1x2",
                        description:Text(previous + "\nБаза исчезла из списка. Выберите доступную базу в боковом меню.")).frame(maxWidth:.infinity,maxHeight:.infinity)
                } else if model.database.isEmpty {
                    ContentUnavailableView("Нет доступных баз", systemImage:"cylinder.split.1x2")
                } else {
                summary
                if info.v2 { RuleSummary(snap:info,edit:showRule) }
                HStack {
                    Picker("",selection:Binding(get:{ model.tab },set:{ model.changeTab($0) })) {
                        Text("Копии (\(model.copies.count))").tag(0)
                        Text("Журнал").tag(1)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    Spacer()
                    Button(model.mirrorNote,systemImage:"folder.badge.plus") { modal = .folder }
                        .buttonStyle(.link).foregroundStyle(model.mirrorFailures[model.mirrorID] == nil ? Color.accentColor : Color.orange)
                    Button {
                        modal = .schedule
                    } label: {
                        Label(model.schedule.map { "Следующая копия " + timestamp($0.next) } ?? "Настроить расписание",systemImage:"calendar.badge.clock")
                    }.buttonStyle(.link).disabled(!model.enabled)
                }
                if let receipt = model.server.receipt, receipt.db == model.database, model.server.loading {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(receipt.title + "   Ждём ответа сервера")
                        Spacer()
                        Text(model.database).foregroundStyle(.secondary)
                    }.lineLimit(1).frame(height:22)
                } else if let job = model.lastAction {
                    ActionResult(job:job)
                } else if let job = model.serverAction {
                    Label("На сервере   " + job.title + "   " + job.status + "   " + timestamp(job.time,compact:true),
                          systemImage:job.active ? "clock" : "exclamationmark.triangle")
                        .lineLimit(1).foregroundStyle(job.active ? Color.secondary : .orange).help(job.message ?? "")
                }
                if model.tab == 1 { Journal().id(model.page) }
                else if model.copies.isEmpty {
                    ContentUnavailableView {
                        Label("Копий пока нет",systemImage:"archivebox")
                    } description: { Text("Создайте первую копию базы \(info.path(model.database)), затем проверьте восстановление.") }
                    actions: {
                        Button("Создать копию") { modal = .backup }.disabled(!model.enabled || model.ongoing)
                    }.frame(maxWidth:.infinity,maxHeight:.infinity)
                } else { History(restore:{ modal = .restore },copy:{ modal = .copy }) }
                }
            } else if model.server.loading {
                ContentUnavailableView("Подключение по SSH", systemImage:"network")
            } else {
                ContentUnavailableView("Нет актуальных данных",systemImage:"network.slash",description:Text("Другие серверы доступны в боковой панели."))
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
        .padding(.horizontal,18).padding(.vertical,14)
    }

    private var summary: some View {
        let last = model.copies.filter(\.restoredOK).max { ($0.restoredAt ?? "") < ($1.restoredAt ?? "") }
        return HStack(spacing:14) {
            stat(last == nil ? "clock" : "checkmark.seal.fill","Последнее восстановление",
                 last.map { timestamp($0.restoredAt) } ?? "Восстановление ещё не проверяли",last == nil ? .secondary : .green,last)
            stat("archivebox.fill","Последняя копия",model.copies.first.map { timestamp($0.created) } ?? "Копий пока нет",.blue,model.copies.first)
        }
    }

    func stat(_ icon:String, _ title:String, _ value:String, _ color:Color, _ item:Archive?) -> some View {
        VStack(alignment:.leading,spacing:8) {
            HStack(spacing:6) {
                Image(systemName:icon).foregroundStyle(color)
                Text(title).foregroundStyle(.secondary).font(.callout)
                Spacer(minLength:4)
                if let item {
                    if model.tab == 0 && model.archive?.id == item.id {
                        Text("Открыт ниже").font(.callout).foregroundStyle(.secondary)
                    } else {
                        Button("Открыть архив") { model.openArchive(item.id) }
                            .controlSize(.small).buttonStyle(.bordered)
                            .accessibilityLabel(title + ". Открыть архив")
                            .help("Открыть архив от " + timestamp(item.created))
                    }
                }
            }
            Text(value).font(.title3.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.78)
        }
        .padding(13).frame(maxWidth:.infinity,alignment:.leading)
        .background(color.opacity(0.075),in:RoundedRectangle(cornerRadius:14))
    }
}


// Если восстановленная рамка оказалась за экраном, подгоняем её один раз после открытия.
// Не меняем положение при смене страницы, изменении данных и обычном перемещении окна.
struct WindowBounds:NSViewRepresentable {
    final class Probe:NSView {
        private var installed = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !installed, let window else { return }
            installed = true
            DispatchQueue.main.async { [weak window] in
                guard let window, !window.styleMask.contains(.fullScreen),
                      let screen = window.screen ?? NSScreen.main else { return }
                let rect = WindowPlacement.fit(window.frame,inside:screen.visibleFrame)
                if rect != window.frame { window.setFrame(rect,display:true,animate:false) }
            }
        }
    }
    func makeNSView(context:Context) -> Probe { Probe() }
    func updateNSView(_ view:Probe,context:Context) {}
}

// Один экземпляр формы сохраняет введённые поля при появлении подсказок и ошибок.
struct LimitedSheet<Content:View>:View {
    @ViewBuilder let content:() -> Content
    @LocalState private var height:CGFloat = 500
    var body:some View {
        ScrollView {
            content().fixedSize(horizontal:true,vertical:true)
                .onGeometryChange(for:CGFloat.self) { $0.size.height } action: { value in
                    guard value > 0 else { return }
                    height = WindowPlacement.sheetHeight(value)
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width:590,height:height).clipped()
    }
}
