import SwiftUI

struct AddServer: View {
    @EnvironmentObject var model: Store
    @Environment(\.dismiss) var dismiss
    @LocalState private var draft = Profile(name:"",host:"",port:22,user:"arca",key:"",pin:"")
    @LocalState private var checking = false
    @LocalState private var error = ""
    @LocalState private var confirmed = false

    var missing:String? {
        if draft.name.trimmingCharacters(in:.whitespaces).isEmpty { return "Дайте серверу короткое имя. Оно будет видно в боковой панели." }
        if draft.host.isEmpty { return "Введите адрес без ssh:// и без имени пользователя." }
        if draft.user.isEmpty || !(1...65535).contains(draft.port) { return "Проверьте имя пользователя и порт от 1 до 65 535." }
        if draft.key.isEmpty || draft.key.hasSuffix(".pub") { return "Выберите закрытый ключ. Файл с расширением .pub — открытая часть." }
        if model.profiles.contains(where:{ $0.id == draft.id || $0.name == draft.name }) { return "Такое имя или подключение уже есть в списке серверов." }
        return nil
    }
    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            Text("Добавить сервер").font(.title.bold())
            Text(draft.pin.isEmpty ? "Шаг 1. Подключение SSH" : "Шаг 2. Проверка сервера").foregroundStyle(.secondary)
            Form {
                TextField("Название",text:$draft.name,prompt:Text("Север"))
                TextField("Адрес",text:$draft.host,prompt:Text("server.example.org"))
                TextField("Порт SSH",value:$draft.port,format:.number.grouping(.never))
                TextField("Пользователь",text:$draft.user)
                LabeledContent("Закрытый ключ") {
                    HStack {
                        Text(draft.key.isEmpty ? "Файл не выбран" : URL(fileURLWithPath:draft.key).lastPathComponent)
                            .foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Button("Выбрать") {
                            let panel = NSOpenPanel()
                            panel.showsHiddenFiles = true
                            panel.canChooseDirectories = false
                            if let url = model.chooseFile(panel) { draft.key = url.path }
                        }
                    }
                }
            }.textFieldStyle(.roundedBorder).disabled(checking || !draft.pin.isEmpty)
            if draft.pin.isEmpty {
                Text(missing ?? "Администратор должен разрешить ваш открытый ключ для команд ARCA. Закрытый ключ остаётся на Mac.").foregroundStyle(.secondary)
            } else {
                Divider()
                Text("Сверьте отпечаток Ed25519 с администратором.").bold()
                Text(draft.pin).font(.system(.callout,design:.monospaced)).textSelection(.enabled)
                Toggle("Отпечаток совпадает",isOn:$confirmed)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if draft.pin.isEmpty {
                    if checking { ProgressView().controlSize(.small) }
                    Button("Получить отпечаток") {
                        let profile = draft
                        checking = true
                        error = ""
                        Task {
                            defer { checking = false }
                            guard !Task.isCancelled, model.allowAction() else { return }
                            do { draft.pin = try await Task.detached { try SSH.scan(profile).pin }.value }
                            catch { self.error = error.localizedDescription }
                        }
                    }.keyboardShortcut(.defaultAction).disabled(checking || missing != nil)
                } else {
                    Button("Назад") { draft.pin = ""; confirmed = false }
                    Button("Подключиться") { dismiss(); model.add(draft) }
                        .keyboardShortcut(.defaultAction).disabled(!confirmed)
                }
            }
        }.padding(28).frame(width:530)
    }
}

// Привязываем диалог выбора к самой форме, даже если главное окно временно потеряло фокус.
private struct FolderPanelAnchor:NSViewRepresentable {
    let view:NSView
    func makeNSView(context:Context) -> NSView { view }
    func updateNSView(_ nsView:NSView,context:Context) {}
}

struct ActionSheetView: View {
    let action:Modal
    @EnvironmentObject var model:Store
    @Environment(\.dismiss) var dismiss
    @LocalState private var opened:Store.Focus?
    @LocalState private var storage = "local"
    @LocalState private var minutes = 1440
    @LocalState private var next = Date().addingTimeInterval(3600)
    @LocalState private var enabled = true
    @LocalState private var target = "arca_test_" + UUID().uuidString.prefix(8).lowercased()
    @LocalState private var item: Archive?
    @LocalState private var confirmed = false

    @LocalState private var folderAnchor = NSView()
    @LocalState private var folder: ArchiveFolder?
    @LocalState private var folderError = ""

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Куда сохранить эту копию"
        panel.prompt = "Выбрать папку"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let folder { panel.directoryURL = URL(fileURLWithPath:folder.path,isDirectory:true) }
        guard let window = folderAnchor.window else {
            folderError = "Закройте форму и снова нажмите «Создать копию»."
            return
        }
        model.chooseBackupFolder(panel,in:window) { url in
            guard model.available(opened) else { return }
            do {
                let selected = try ArchiveFolder(url)
                try selected.checkWritable()
                folder = selected
                folderError = ""
            } catch { folderError = error.localizedDescription }
        }
    }

    private var localDestination:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Label("Mac или внешний диск",systemImage:"folder").font(.headline)
                Spacer()
                if folder != nil {
                    Button("Убрать") { folder = nil; folderError = "" }
                        .help("Создать копию без разового сохранения в эту папку")
                }
                Button(folder == nil ? "Выбрать папку…" : "Сменить…") { chooseFolder() }
                    .background(FolderPanelAnchor(view:folderAnchor))
            }
            if let folder {
                Text(folder.path).lineLimit(1).truncationMode(.middle).help(folder.path).textSelection(.enabled)
            }
            Text(folder == nil ? "Можно дополнительно сохранить эту копию в папку. Лимит архива — 128 МиБ." : "ARCA проверит SHA-256 и сохранит архив до 128 МиБ и файл JSON. Только для этой копии.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if let mirror = model.mirror {
                Text("Автозагрузка включена в " + mirror.folder.path)
                    .font(.callout).lineLimit(1).truncationMode(.middle).help(mirror.folder.path)
            }
            if !folderError.isEmpty {
                Text(folderError).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    var title: String {
        switch action {
        case .restore: return "Пробное восстановление"
        case .schedule: return "Расписание копирования"
        default: return "Новая резервная копия"
        }
    }
    var valid: Bool {
        guard model.available(opened), model.enabled, !model.ongoing else { return false }
        if action == .restore {
            return confirmed && item != nil && target.range(of:"^arca_test_[a-z0-9_]{1,53}$",options:.regularExpression) != nil
        }
        if action == .schedule && enabled { return (1...525600).contains(minutes) && next > Date() && (!(storage == "s3" || storage == "both") || model.canUpload) }
        return true
    }

    var body: some View {
        VStack(alignment:.leading,spacing:17) {
            Text(title).font(.title.bold())
            Label(model.displayPath,systemImage:"cylinder.split.1x2")
                .font(.title3.weight(.semibold))
            Divider()
            if action == .restore {
                Text("Из архива от \(timestamp(item?.created))").bold()
                Text(item?.id ?? "").monospaced().textSelection(.enabled)
                Label("В новую базу в контейнере " + (model.info?.container(model.database) ?? ""),systemImage:"arrow.down")
                TextField("arca_test_copy",text:$target).textFieldStyle(.roundedBorder).font(.title3)
                    .onChange(of:target) { _,_ in confirmed = false }
                Text("Это контрольное восстановление в новую базу. Права исходных пользователей не переносятся.").fixedSize(horizontal:false,vertical:true)
                Text("После arca_test_ допустимы строчные латинские буквы, цифры и знак подчёркивания. Если база уже существует, агент остановит операцию.")
                    .foregroundStyle(.secondary)
                if target.range(of:"^arca_test_[a-z0-9_]{1,53}$",options:.regularExpression) == nil {
                    Text("Проверьте имя базы. Пример — arca_test_orders.").foregroundStyle(.orange)
                }
                Toggle("Подтверждаю восстановление в отдельную базу",isOn:$confirmed)
            } else {
                if action == .schedule {
                    Toggle("Автоматическое копирование",isOn:$enabled)
                    if enabled {
                        DatePicker("Следующий запуск",selection:$next,in:Date()...)
                        Text(TimeZone.current.identifier + "  Интервал отсчитывается в минутах").foregroundStyle(.secondary)
                        HStack {
                            TextField("Каждые",value:$minutes,format:.number.grouping(.never)).textFieldStyle(.roundedBorder)
                            Text("мин.")
                            Button("Час") { minutes = 60 }
                            Button("Сутки") { minutes = 1440 }
                        }
                    }
                }
                if enabled {
                    if let snap = model.info, snap.supportsEncryption {
                        Label(snap.encrypting ? "Шифрование включено на сервере" : "Шифрование на сервере выключено",systemImage:snap.encrypting ? "lock.fill" : "lock.open").foregroundStyle(.secondary)
                    }
                    Picker("Хранение",selection:$storage) {
                        if model.info?.v2 == true { Text("По правилу").tag("auto") }
                        Text("Диск сервера").tag("local")
                        if model.canUpload {
                            Text("Сервер и S3").tag("both")
                            Text("Только S3").tag("s3")
                        }
                    }.pickerStyle(.segmented)
                    if let info = model.info, let rule = model.activeRule, info.v2 && storage != "local" {
                        Text("Назначение  " + info.destinations(rule)).font(.headline)
                        Text("Источник правила  " + info.label(rule.scope) + "      " + rule.retention).foregroundStyle(.secondary)
                    }
                    if storage == "auto" && model.canUpload {
                        Text("Архив останется на диске сервера и отправится в S3 по правилу на момент запуска.").foregroundStyle(.secondary)
                    } else if storage == "both" {
                        Text("Архив останется на диске сервера и в назначенных хранилищах S3.").foregroundStyle(.secondary)
                    } else if storage == "s3" {
                        Text("После выгрузки агент удалит файл с диска сервера. Для восстановления потребуется доступ к S3.").foregroundStyle(.secondary)
                    } else {
                        Text(storage == "auto" ? "Сейчас S3 не назначено. Архив останется на диске сервера." : "Архив останется на диске сервера без выгрузки в S3.").foregroundStyle(.secondary)
                    }
                    if action == .backup {
                        Divider()
                        localDestination
                    }
                }
            }
            HStack {
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(action == .restore ? "Восстановить" : action == .schedule ? "Сохранить" : "Создать копию") {
                    guard valid else { return }
                    if let folder {
                        do { try folder.checkWritable() }
                        catch { folderError = error.localizedDescription; return }
                    }
                    confirm()
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .padding(28).frame(width:action == .restore ? 495 : 560)
        .onAppear {
            opened = model.focus
            item = model.archive
            storage = model.info?.v2 == true ? "auto" : model.canUpload ? "both" : "local"
            if action == .schedule, let schedule = model.schedule {
                storage = schedule.storage ?? storage
                minutes = schedule.minutes
                next = parsed(schedule.next) ?? next
            }
        }
    }

    func confirm() {
        guard valid, let opened else { return }
        switch action {
        case .restore:
            if let item, item.checked { model.submit(["op":"restore","id":item.id,"target":target,"confirm":true]) }
        case .schedule:
            model.submit(["op":"schedule","db":opened.db,"storage":storage,"minutes":enabled ? minutes : 0,
                          "next":ISO8601DateFormatter().string(from:next)])
        default:
            model.submit(["op":"backup","db":opened.db,"storage":storage],saveTo:folder)
        }
    }
}

struct Fingerprint: View {
    @EnvironmentObject var model: Store
    let profile: Profile
    @Environment(\.dismiss) var dismiss
    @LocalState private var observed = ""
    @LocalState private var error = ""

    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Label("Сверка отпечатка сервера \(profile.name)",systemImage:"lock.shield")
                .font(.title2.bold())
            Text("Вход заблокирован. При сверке ARCA запрашивает только открытый ключ сервера.")
            Divider()
            Text("Ожидаемый Ed25519").font(.headline)
            Text(profile.pin).monospaced().textSelection(.enabled)
            Text("Получен сейчас").font(.headline)
            if !observed.isEmpty {
                Text(observed).monospaced().textSelection(.enabled)
                if observed == profile.pin {
                    Text("Сохранённый отпечаток снова совпадает. Закройте это окно и обновите состояние сервера.").foregroundStyle(.secondary)
                } else {
                    Text("Свяжитесь с администратором по независимому каналу. Если замену подтвердят, удалите старый профиль через меню внизу слева и добавьте сервер заново, сверив всю строку.")
                        .foregroundStyle(.secondary)
                }
            } else if !error.isEmpty {
                Text(error).foregroundStyle(.orange)
            } else { ProgressView().controlSize(.small) }
            HStack {
                Spacer()
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(28).frame(width:560)
        .task {
            guard !Task.isCancelled, model.allowAction() else { return }
            do { observed = try await Task.detached { try SSH.scan(profile).pin }.value }
            catch { self.error = error.localizedDescription }
        }
    }
}
