import SwiftUI

enum DestinationAction: Identifiable {
    case add, rename(Destination), replace(Destination), test(Destination), toggle(Destination)
    var id:String {
        switch self {
        case .add:return "add"
        case .rename(let d):return "rename-" + d.id
        case .replace(let d):return "replace-" + d.id
        case .test(let d):return "test-" + d.id
        case .toggle(let d):return "toggle-" + d.id
        }
    }
}

struct DestinationPage: View {
    @EnvironmentObject var model:Store
    let snap:Snapshot
    @LocalState private var action:DestinationAction?
    @LocalState private var problems = false
    @LocalState private var notice = ""
    var body: some View {
        let stores = snap.stores ?? []
        let filtered = stores.filter { !problems || !$0.healthy || failures($0.id) > 0 }
        VStack(alignment:.leading,spacing:15) {
            PageTitle(title:"Хранилища",subtitle:(model.profile?.name ?? "") + "\nДоступ к бакету и наличие архивов проверяются отдельно.")
            HStack(spacing:10) {
                Metric(title:"Доступ проверен",value:"\(stores.filter(\.healthy).count) из \(stores.count)",icon:"checkmark.icloud",color:.green)
                Metric(title:"Реплики в S3",value:"\(stores.reduce(0) { $0 + snap.stored($1.id).count })",icon:"doc.on.doc")
                Metric(title:"Объём реплик",value:bytesLabel(stores.reduce(Int64(0)) { $0 + bytes($1.id) }),icon:"externaldrive",color:.indigo)
            }
            HStack {
                Toggle("Только проблемы",isOn:$problems).toggleStyle(.checkbox)
                Spacer()
                Button("Добавить хранилище",systemImage:"plus") { action = .add }
                    .buttonStyle(.borderedProminent).disabled(!model.enabled)
            }
            if !notice.isEmpty {
                Label(notice,systemImage:"checkmark.circle").foregroundStyle(.secondary)
                    .onTapGesture { notice = "" }
            }
            if filtered.isEmpty {
                ContentUnavailableView(problems ? "Нет проблем по фильтру" : "Здесь появятся хранилища S3",
                                       systemImage:"cloud",description:Text(problems ? "Снимите фильтр, чтобы увидеть весь список." : "Добавьте бакет, проверьте доступ и назначьте его в правилах хранения."))
            } else {
                ScrollView {
                    LazyVStack(spacing:12) {
                        ForEach(filtered) { row($0) }
                    }.padding(.trailing,4)
                }
            }
        }
        .onChange(of:model.focus) { _,_ in action = nil }
        .sheet(item:$action) { choice in
            LimitedSheet {
            switch choice {
            case .add: Credentials(snap:snap,existing:nil) { notice = $0 }
            case .rename(let d): RenameDestination(item:d) { notice = $0 }
            case .replace(let d): Credentials(snap:snap,existing:d) { notice = $0 }
            case .test(let d): StoreConfirmation(item:d,test:true) { notice = $0 }
            case .toggle(let d): StoreConfirmation(item:d,test:false) { notice = $0 }
            }
            }
        }
    }

    func bytes(_ id:String) -> Int64 { snap.stored(id).reduce(0) { $0 + $1.size } }
    func failures(_ id:String) -> Int { (snap.archives ?? []).filter { $0.replica(id) == "error" }.count }

    func row(_ d:Destination) -> some View {
        let assigned = (snap.rules ?? []).filter { $0.ids.contains(d.id) }
        let routed = (snap.databases ?? []).filter { snap.effective("db:" + $0).ids.contains(d.id) }
        let provider = snap.providers?.first(where:{ $0.id == d.provider })?.name ?? d.provider
        return VStack(alignment:.leading,spacing:10) {
            HStack(spacing:11) {
                Image(systemName:"cloud.fill").font(.title2).foregroundStyle(d.active ? Color.accentColor : .secondary)
                VStack(alignment:.leading,spacing:3) {
                    Text(d.name).font(.title3.bold())
                    Text(provider + ", " + (d.region ?? "Регион не задан")).foregroundStyle(.secondary)
                }
                Spacer()
                Label(d.status,systemImage:d.healthy ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(d.healthy ? Color.green : .orange)
            }
            HStack {
                Text("Копий в S3  \(snap.stored(d.id).count)    Объём  \(bytesLabel(bytes(d.id)))").font(.headline)
                Spacer()
                Text("Ошибок  \(failures(d.id))").foregroundStyle(failures(d.id) > 0 ? Color.orange : .secondary)
            }
            Text("Последняя успешная проверка  " + timestamp(d.checked)).foregroundStyle(.secondary)
            if let error = d.error, !error.isEmpty { Text(error).foregroundStyle(.orange) }
            DisclosureGroup("Назначено базам (\(routed.count))") {
                VStack(alignment:.leading,spacing:5) {
                    ForEach(routed,id:\.self) { db in Text(snap.path(db)) }
                    if assigned.isEmpty { Text("Нет назначений. Выберите хранилище в правилах.") }
                    else { Text("Правила  " + assigned.map { snap.label($0.scope) }.joined(separator:", ")) }
                    Text("Бакет  " + (d.bucket ?? "Не указан"))
                    Text("Адрес  " + (d.endpoint ?? "Не указан")).textSelection(.enabled)
                }.font(.callout).frame(maxWidth:.infinity,alignment:.leading).padding(.top,5)
            }
            HStack {
                Button("Проверить доступ") { action = .test(d) }.disabled(!d.active)
                Button("Переименовать") { action = .rename(d) }
                if d.managed != true { Button("Заменить ключи") { action = .replace(d) } }
                else { Text("Ключи задаёт установщик").font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button(d.active ? "Отключить" : "Включить") { action = .toggle(d) }
                    .disabled(d.active && !assigned.isEmpty)
                    .help(d.active && !assigned.isEmpty ? "Сначала снимите назначения в правилах." : "Изменить состояние хранилища")
            }.disabled(!model.enabled)
            if d.active && !assigned.isEmpty {
                Text("Чтобы отключить, сначала исключите хранилище из правил.").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(16).background(.quaternary.opacity(0.4),in:RoundedRectangle(cornerRadius:15))
    }
}

struct StoreConfirmation: View {
    @EnvironmentObject var model:Store
    @Environment(\.dismiss) var dismiss
    let item:Destination
    let test:Bool
    let done:(String)->Void
    @LocalState private var opened:Store.Focus?
    @LocalState private var waiting = false
    @LocalState private var message = ""
    var title:String { test ? "Проверить доступ" : item.active ? "Отключить хранилище" : "Включить хранилище" }
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            Text(title).font(.title.bold())
            Text((model.profile?.name ?? "") + "  ›  " + item.name).font(.headline)
            Text(test ? "Агент запишет, прочитает и удалит небольшой тестовый объект в выбранном бакете." :
                    item.active ? "После отключения новые выгрузки и чтение через это хранилище могут стать недоступны. Сами объекты останутся в бакете." :
                    "После включения проверьте доступ и при необходимости назначьте хранилище в правилах.")
                .fixedSize(horizontal:false,vertical:true)
            if !message.isEmpty { Text(message).foregroundStyle(.orange) }
            HStack {
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction).disabled(waiting)
                Spacer()
                if waiting { ProgressView().controlSize(.small) }
                Button(title) {
                    waiting = true
                    let fields:[String:Any] = test ? ["op":"storeTest","storeId":item.id] :
                        ["op":"storeToggle","storeId":item.id,"disabled":item.active,"confirm":true]
                    Task {
                        do {
                            guard let opened else { throw Failure("Откройте форму заново.") }; try await model.configure(fields,opened:opened)
                            if let updated = model.info?.destination(item.id), test && !updated.healthy {
                                message = updated.error ?? "Проверка не подтверждена."
                            } else {
                                done(item.name + (test ? "  доступ проверен" : item.active ? "  отключено" : "  включено"))
                                dismiss()
                            }
                        } catch { message = error.localizedDescription }
                        waiting = false
                    }
                }.buttonStyle(.borderedProminent).disabled(!model.enabled || waiting)
            }
        }.padding(25).frame(width:490).interactiveDismissDisabled(waiting).onAppear { opened = model.focus }
    }
}

struct Credentials: View {
    @EnvironmentObject var model:Store
    @Environment(\.dismiss) var dismiss
    let snap:Snapshot
    let existing:Destination?
    let done:(String)->Void
    @LocalState private var name = ""
    @LocalState private var provider = ""
    @LocalState private var endpoint = ""
    @LocalState private var region = ""
    @LocalState private var bucket = ""
    @LocalState private var access = ""
    @LocalState private var secret = ""
    @LocalState private var confirm = false
    @LocalState private var opened:Store.Focus?
    @LocalState private var waiting = false
    @LocalState private var message = ""
    @LocalState private var successful = false

    var valid:Bool {
        let fields = [access,secret,name,provider,endpoint,region,bucket]
        guard fields.allSatisfy({ !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && !$0.contains("\n") }),
              let parts = URLComponents(string:endpoint), parts.host != nil,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return false }
        return parts.scheme == "https" || (parts.scheme == "http" && provider == "custom")
    }

    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            Text(existing == nil ? "Добавить хранилище" : "Заменить ключи").font(.title.bold())
            Text("Сервер  " + (model.profile?.name ?? "")).foregroundStyle(.secondary)
            Form {
                if existing == nil {
                    TextField("Название",text:$name,prompt:Text("Резервный архив"))
                    Picker("Провайдер",selection:$provider) {
                        if provider.isEmpty { Text("Выберите провайдера").tag("") }
                        ForEach(snap.providers ?? []) { p in Text(p.name).tag(p.id) }
                    }
                    TextField("Адрес S3",text:$endpoint,prompt:Text("https://storage.example.org"))
                    TextField("Регион",text:$region)
                    TextField("Бакет",text:$bucket)
                } else {
                    LabeledContent("Хранилище",value:name)
                    LabeledContent("Адрес",value:endpoint)
                    LabeledContent("Бакет",value:bucket)
                }
                SecureField("Идентификатор ключа",text:$access)
                SecureField("Секретный ключ",text:$secret)
            }.textFieldStyle(.roundedBorder).disabled(waiting)
            if endpoint.hasPrefix("http://") {
                Text("HTTP не защищает канал до бакета. Используйте его только на изолированном тестовом стенде с разрешённым адресом.").foregroundStyle(.orange)
            }
            Text("Проверьте адрес, регион и бакет. Разрешённые адреса задаёт администратор. Агент создаст, прочитает и удалит тестовый объект. Ключи передаются по SSH и не сохраняются в профиле Mac.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Toggle(existing == nil ? "Подтверждаю сохранение на сервере" : "Подтверждаю замену ключей на сервере",isOn:$confirm)
            if !message.isEmpty { Text(message).foregroundStyle(successful ? Color.green : .orange).fixedSize(horizontal:false,vertical:true) }
            HStack {
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction).disabled(waiting)
                Spacer()
                if waiting { ProgressView().controlSize(.small) }
                if existing == nil {
                    Button("Проверить без сохранения") { send(test:true) }.disabled(!valid || !model.enabled || waiting)
                }
                Button(existing == nil ? "Сохранить" : "Заменить") { send(test:false) }
                    .buttonStyle(.borderedProminent).disabled(!valid || !model.enabled || !confirm || waiting)
            }
        }.padding(26).frame(width:550)
        .interactiveDismissDisabled(waiting).onAppear { opened = model.focus }
        .onAppear {
            if let item = existing {
                name = item.name; provider = item.provider; endpoint = item.endpoint ?? ""
                region = item.region ?? ""; bucket = item.bucket ?? ""
            } else if let first = snap.providers?.first { provider = first.id; loadPreset(first) }
        }
        .onChange(of:provider) { _, current in
            if existing == nil, let p = snap.providers?.first(where:{ $0.id == current }) { loadPreset(p) }
        }
        .onChange(of:[name,provider,endpoint,region,bucket,access,secret]) { _,_ in
            message = ""; confirm = false; successful = false
        }
        .onDisappear { access = ""; secret = "" }
    }

    func loadPreset(_ p:Provider) {
        endpoint = p.endpoint ?? ""
        region = p.region ?? ""
    }

    func send(test:Bool) {
        guard valid, !waiting else { return }
        waiting = true
        var fields:[String:Any] = ["accessKey":access,"secretKey":secret]
        if let item = existing {
            fields["op"] = "storeKeys"
            fields["storeId"] = item.id
        } else {
            fields["op"] = test ? "storeTest" : "storeAdd"
            fields["store"] = ["name":name,"provider":provider,"endpoint":endpoint,"region":region,"bucket":bucket]
        }
        if !test { fields["confirm"] = true }
        Task {
            do {
                guard let opened else { throw Failure("Откройте форму заново.") }; try await model.configure(fields,opened:opened)
                if test {
                    successful = true
                    message = "Проверка прошла. Настройки ещё не сохранены."
                } else {
                    access = ""; secret = ""
                    done(existing == nil ? "Хранилище добавлено. Назначьте его в правилах." : "Ключи заменены.")
                    dismiss()
                }
            } catch { successful = false; message = error.localizedDescription }
            waiting = false
        }
    }
}

struct RenameDestination: View {
    @EnvironmentObject var model:Store
    @Environment(\.dismiss) var dismiss
    let item:Destination
    let done:(String) -> Void
    @LocalState private var name = ""
    @LocalState private var message = ""
    @LocalState private var opened:Store.Focus?
    @LocalState private var waiting = false
    var title:String { name.trimmingCharacters(in:.whitespacesAndNewlines) }
    var duplicate:Bool { model.info?.stores?.contains { $0.id != item.id && $0.name.caseInsensitiveCompare(title) == .orderedSame } ?? false }
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            Text("Переименовать хранилище").font(.title.bold())
            Text((model.profile?.name ?? "") + "  ›  " + item.name).font(.headline)
            Text("Изменится только имя. Бакет, архивы и правила останутся прежними.")
            TextField("Новое имя",text:$name).textFieldStyle(.roundedBorder).disabled(waiting)
            if duplicate { Text("На сервере уже есть хранилище с таким именем").foregroundStyle(.orange) }
            if title.utf8.count > 160 { Text("Сократите имя до 160 байт").foregroundStyle(.orange) }
            if !message.isEmpty { Text(message).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true) }
            HStack {
                Button("Отмена") { dismiss() }.disabled(waiting).keyboardShortcut(.cancelAction)
                Spacer()
                if waiting { ProgressView().controlSize(.small) }
                Button("Переименовать") {
                    waiting = true
                    let fields:[String:Any] = ["op":"storeRename","storeId":item.id,"name":title,"confirm":true]
                    Task {
                        do {
                            guard let opened else { throw Failure("Откройте форму заново.") }; try await model.configure(fields,opened:opened)
                            done("Новое имя хранилища «" + title + "»")
                            dismiss()
                        } catch { message = error.localizedDescription }
                        waiting = false
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(waiting || duplicate || !model.enabled || title == item.name || title.isEmpty || title.utf8.count > 160)
            }
        }.padding(24).frame(width:500)
        .onAppear { name = item.name }
        .interactiveDismissDisabled(waiting).onAppear { opened = model.focus }
    }
}
