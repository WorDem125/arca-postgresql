import SwiftUI

struct Welcome: View {
    let start: () -> Void
    // Значок окна Finder может ещё не обновиться. Берём изображение из самой сборки.
    static let icon = Bundle.main.url(forResource: "ARCA", withExtension: "icns")
        .flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        GeometryReader { area in
            ScrollView {
                instructions
                    .frame(maxWidth: .infinity, minHeight: area.size.height)
            }.scrollBounceBehavior(.basedOnSize)
        }
    }

    private var instructions: some View {
        VStack(spacing: 16) {
            Group {
                if let icon = Self.icon, icon.isValid {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "externaldrive.badge.checkmark")
                        .font(.system(size: 52)).foregroundStyle(.tint)
                }
            }.frame(width: 84, height: 84).accessibilityHidden(true)
            VStack(spacing:6) {
                Text("Первая копия PostgreSQL").font(.largeTitle.bold())
                Text("Подключите сервер, сохраните архив и проверьте восстановление.")
                    .foregroundStyle(.secondary)
            }
            VStack(alignment:.leading,spacing:18) {
                step("server.rack","Подготовьте сервер","Попросите администратора установить агент ARCA и разрешить ваш открытый SSH-ключ.")
                step("key","Подключитесь с Mac","Укажите адрес, пользователя, порт и закрытый ключ. Сверьте отпечаток сервера с администратором.")
                step("checkmark.seal","Проверьте первую копию","Выберите контейнер и базу. Создайте копию и восстановите её в отдельную тестовую базу.")
            }.padding(22).frame(maxWidth:520).background(.quaternary.opacity(0.5),in:RoundedRectangle(cornerRadius:18))
            Button("Добавить сервер",systemImage:"plus",action:start)
                .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
            Text("Для удалённого сервера Docker на Mac не требуется.").font(.callout).foregroundStyle(.secondary)
        }.padding(20)
    }
    func step(_ symbol:String,_ title:String,_ detail:String) -> some View {
        HStack(alignment:.top,spacing:16) {
            Image(systemName:symbol).font(.title2).foregroundStyle(.tint).frame(width:30,height:26)
            VStack(alignment:.leading,spacing:4) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
}

struct Metric: View {
    let title, value, icon:String
    var color: Color = .blue
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack(spacing:7) {
                Image(systemName:icon).foregroundStyle(color)
                Text(title).foregroundStyle(.secondary).font(.callout).lineLimit(1)
            }
            Text(value).font(.title2.bold()).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
        }.padding(14).frame(maxWidth:.infinity,alignment:.leading)
        .background(color.opacity(0.075),in:RoundedRectangle(cornerRadius:14))
    }
}

struct PageTitle: View {
    @EnvironmentObject var model: Store
    let title:String
    let subtitle:String
    var body: some View {
        HStack(alignment:.top) {
            VStack(alignment:.leading,spacing:5) {
                Text(title).font(.largeTitle.bold())
                Text(subtitle).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Spacer()
            if model.server.loading { ProgressView().controlSize(.small) }
        }
    }
}

struct Matrix: View {
    @EnvironmentObject var model: Store
    @LocalState private var search = ""
    @LocalState private var problemsOnly = false
    @LocalState private var limit = ""
    struct Entry: Identifiable {
        let profile:Profile
        let snap:Snapshot
        let db:String
        let issues:[String]
        let copies:[Archive]
        var id:String { profile.id + "|" + db }
        var bytes:Int64 { copies.reduce(0) { $0 + $1.size } }
        var restored:Archive? {
            copies.filter(\.restoredOK).max { ($0.restoredAt ?? "") < ($1.restoredAt ?? "") }
        }
    }

    private var profiles:[Profile] { model.profiles.filter { limit.isEmpty || limit == $0.id } }
    private var entries:[Entry] {
        var result = [Entry]()
        for p in profiles {
            guard let state = model.states[p.id], state.online, let snap = state.snapshot else { continue }
            for db in snap.databases ?? [] {
                let names = p.name + " " + snap.path(db) + " " + snap.destinations(snap.effective("db:" + db))
                if search.isEmpty || names.localizedCaseInsensitiveContains(search) {
                    result.append(Entry(profile:p,snap:snap,db:db,issues:snap.issues(db),copies:snap.archivesFor(db)))
                }
            }
        }
        return result
    }

    var body: some View {
        let all = entries
        let rows = all.filter { !problemsOnly || !$0.issues.isEmpty }
        let missing = profiles.filter { model.states[$0.id]?.online != true }
        let total = rows.reduce(Int64(0)) { $0 + $1.bytes }
        VStack(alignment:.leading,spacing:16) {
            PageTitle(title:"Обзор",subtitle:"Только доступные базы. Размер архива учитывается один раз, независимо от числа реплик.")
            HStack(spacing:10) {
                Metric(title:"Серверы на связи",value:"\(profiles.count - missing.count) из \(profiles.count)",icon:"server.rack",color:.green)
                Metric(title:"Базы в списке",value:"\(rows.count)",icon:"cylinder.split.1x2")
                Metric(title:"Объём архивов",value:bytesLabel(total),icon:"archivebox",color:.indigo)
                Metric(title:"Требуют внимания",value:"\(all.filter { !$0.issues.isEmpty }.count)",icon:"exclamationmark.triangle",color:.orange)
            }
            HStack {
                TextField("Сервер, контейнер, база или S3",text:$search).textFieldStyle(.roundedBorder)
                Picker("Сервер",selection:$limit) {
                    Text("Все серверы").tag("")
                    ForEach(model.profiles) { Text($0.name).tag($0.id) }
                }.labelsHidden().frame(maxWidth:165)
                Toggle("Только проблемы",isOn:$problemsOnly).toggleStyle(.checkbox)
            }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    ForEach(missing) { p in
                        HStack {
                            Label(p.name + ", " + (model.states[p.id]?.status ?? "Ожидание"),systemImage:"network.slash")
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("Открыть сервер") { model.visit(.database,server:p.id) }
                        }.padding(.vertical,10)
                        Divider()
                    }
                    if rows.isEmpty {
                        ContentUnavailableView("Нет подходящих баз", systemImage:"line.3.horizontal.decrease.circle",
                                               description:Text("Проверьте подключение или измените фильтр."))
                    } else {
                        ForEach(rows) { row in
                            Button { model.visit(.database,server:row.profile.id,db:row.db) } label: {
                                matrixRow(row)
                            }.buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
            }
        }.padding(24).onChange(of:model.profiles) { _, p in if !p.contains(where:{ $0.id == limit }) { limit = "" } }
    }

    func matrixRow(_ row: Entry) -> some View {
        let rule = row.snap.effective("db:" + row.db)
        return HStack(alignment:.center,spacing:13) {
            Image(systemName:row.issues.isEmpty ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(row.issues.isEmpty ? Color.green : .orange)
            VStack(alignment:.leading,spacing:4) {
                Text(plainDB(row.db)).font(.headline)
                Text(row.profile.name + "  ›  " + row.snap.container(row.db)).foregroundStyle(.secondary)
                Text("Архивов  \(row.copies.count)    \(bytesLabel(row.bytes))").font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth:.infinity,alignment:.leading)
            VStack(alignment:.leading,spacing:4) {
                Text("По правилу  " + row.snap.destinations(rule)).lineLimit(2)
                if let latest = row.copies.first {
                    Text("Сохранено  " + latest.location).foregroundStyle(.secondary)
                }
                if !row.issues.isEmpty { Text(row.issues.joined(separator:"  ")).font(.caption).foregroundStyle(.orange) }
            }.frame(maxWidth:.infinity,alignment:.leading)
            VStack(alignment:.trailing,spacing:4) {
                Text("Копия  " + timestamp(row.copies.first?.created,compact:true))
                Text("Восстановление  " + timestamp(row.restored?.restoredAt,compact:true)).foregroundStyle(.secondary)
            }.font(.callout)
            Image(systemName:"chevron.right").foregroundStyle(.secondary)
        }.padding(.vertical,13).padding(.trailing,6).contentShape(Rectangle())
    }
}

struct RuleSummary: View {
    @EnvironmentObject var model: Store
    let snap:Snapshot
    let edit: (String) -> Void
    var body: some View {
        let scope = "db:" + model.database
        let rule = snap.effective(scope)
        HStack(spacing:10) {
            Image(systemName:"point.3.connected.trianglepath.dotted").font(.title3).foregroundStyle(.tint)
            VStack(alignment:.leading,spacing:2) {
                Text("По правилу  " + snap.destinations(rule)).font(.headline).lineLimit(2)
                if model.schedule?.storage == "local" && !rule.ids.isEmpty {
                    Text("По расписанию копии остаются только на диске сервера").foregroundStyle(.orange)
                }
                Text((rule.scope == scope ? "Своё правило" : snap.inheritance(rule.scope)) + "      " + rule.retention)
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Изменить правило") { edit(scope) }.disabled(!model.enabled)
        }.padding(.horizontal,12).padding(.vertical,9)
        .background(.quaternary.opacity(0.4),in:RoundedRectangle(cornerRadius:12))
    }
}
