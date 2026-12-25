import SwiftUI

struct RulePage: View {
    @EnvironmentObject var model:Store
    let snap:Snapshot
    let edit:(String) -> Void
    @LocalState private var exceptions = false
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            PageTitle(title:"Правила хранения",subtitle:(model.profile?.name ?? "") + "\nБаза наследует настройки контейнера, контейнер — настройки сервера. Собственное правило заменяет унаследованное целиком.")
            HStack {
                Text("Уровень и назначение").font(.headline)
                Spacer()
                Toggle("Только свои правила",isOn:$exceptions).toggleStyle(.checkbox)
            }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:2) {
                    row("server",model.profile?.name ?? "",0)
                    ForEach(snap.clusters) { node in
                        let id = "node:" + node.id
                        if !exceptions || snap.assigned(id) != nil { row(id,node.name,1) }
                        ForEach(node.databases ?? [],id:\.self) { db in
                            if !exceptions || snap.assigned("db:" + db) != nil {
                                row("db:" + db,snap.path(db),2)
                            }
                        }
                    }
                }
            }.scrollBounceBehavior(.basedOnSize).clipped()
            Text("Здесь показаны назначения для новых копий. Фактические места хранения конкретного архива указаны в его карточке.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    func row(_ key:String,_ title:String,_ depth:Int) -> some View {
        let rule = snap.effective(key)
        return HStack(spacing:14) {
            HStack(spacing:10) {
                Image(systemName:["server.rack","shippingbox","cylinder.split.1x2"][depth]).foregroundStyle(.tint)
                VStack(alignment:.leading,spacing:4) {
                    Text(title).font(.headline).lineLimit(2)
                    Text(["Сервер","Контейнер","База"][depth]).font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.leading,CGFloat(depth)*18).frame(maxWidth:.infinity,alignment:.leading)
            VStack(alignment:.leading,spacing:4) {
                Text(snap.destinations(rule)).fontWeight(.medium)
                Text(key == rule.scope ? "Своё правило" : snap.inheritance(rule.scope))
                    .foregroundStyle(key == rule.scope ? Color.accentColor : .secondary).font(.callout)
            }.frame(maxWidth:.infinity,alignment:.leading)
            Text(rule.retention).foregroundStyle(.secondary).font(.callout)
            Button("Изменить") { edit(key) }.accessibilityLabel( "Изменить правило  " + snap.label(key)).disabled(!model.enabled)
        }.padding(12)
        .background(depth == 0 ? Color.accentColor.opacity(0.09) : depth == 1 ? Color.secondary.opacity(0.075) : Color.clear,in:RoundedRectangle(cornerRadius:12))
    }
}

struct RuleEditor: View {
    @EnvironmentObject var model:Store
    @Environment(\.dismiss) var dismiss
    let snap:Snapshot
    let scope:String
    var schedule:(String)->Void = { _ in }
    @LocalState private var opened:Store.Focus?
    @LocalState private var selected:Set<String> = []
    @LocalState private var inherit = false
    @LocalState private var limit = "0"
    @LocalState private var confirm = false
    @LocalState private var waiting = false
    @LocalState private var message = ""
    private var inherited:StorageRule { snap.effective(snap.parent(scope)) }
    private var current:StorageRule {
        inherit ? inherited : StorageRule(scope:scope,targets:selected.sorted(),keep:Int(limit))
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text("Правило хранения").font(.title.bold())
            Text((model.profile?.name ?? "") + "    " + snap.label(scope)).font(.headline)
            if scope != "server" {
                Picker("Источник",selection:$inherit) {
                    Text("Наследовать").tag(true)
                    Text("Своё правило").tag(false)
                }.pickerStyle(.segmented)
            }
            if inherit {
                Label("Источник правила  " + snap.label(inherited.scope),systemImage:"arrow.turn.down.right")
                    .foregroundStyle(.secondary)
            } else {
                Text("Куда выгружать копии с диска сервера").font(.headline)
                ScrollView {
                    VStack(alignment:.leading,spacing:10) {
                        if (snap.stores ?? []).isEmpty { Text("Сначала добавьте хранилище в разделе «Хранилища».").foregroundStyle(.secondary) }
                        ForEach(snap.stores ?? []) { item in
                            Toggle(isOn:Binding(get:{ selected.contains(item.id) },set:{
                                if $0 { selected.insert(item.id) } else { selected.remove(item.id) }
                            })) {
                                HStack {
                                    Text(item.name)
                                    Spacer()
                                    Text(item.status).foregroundStyle(item.healthy ? Color.green : .secondary)
                                }
                            }.disabled(!item.active && !selected.contains(item.id))
                        }
                    }.padding(.trailing,8)
                }.frame(height:min(125,CGFloat(max(1,(snap.stores ?? []).count))*31))
                HStack {
                    Text("Сколько последних копий хранить")
                    TextField("0",text:$limit).textFieldStyle(.roundedBorder).frame(width:70)
                }
                Text("0 — без автоматического удаления. При положительном лимите следующая ротация может удалить старые копии, в том числе из S3.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            VStack(alignment:.leading,spacing:7) {
                Text("Результат  " + snap.destinations(current)).font(.headline)
                Text(current.retention)
                Text("Баз под этим правилом — \(snap.applicable(scope).count). Исключения нижних уровней сохранятся. Существующие архивы автоматически не переносятся.")
                    .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }.padding(14).frame(maxWidth:.infinity,alignment:.leading)
            .background(.quaternary.opacity(0.5),in:RoundedRectangle(cornerRadius:12))
            if !inherit && (!(0...10000).contains(Int(limit) ?? -1) || selected.count > 12) {
                Text("Допустимо от 0 до 10 000 копий и до 12 хранилищ.").foregroundStyle(.orange)
            }
            let overrides = (model.info ?? snap).diskSchedules(scope)
            if !current.ids.isEmpty && !overrides.isEmpty {
                Text("Расписание «Диск сервера» пропустит S3. Чтобы включить выгрузку, выберите «По правилу» в расписании. Переход закроет несохранённое правило.")
                    .foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
                ScrollView {
                    VStack(alignment:.leading) {
                        ForEach(overrides,id:\.self) { db in
                            Button("Открыть расписание  " + snap.path(db)) {
                                guard opened == model.focus else { return }
                                schedule(db)
                                dismiss()
                            }.buttonStyle(.link).disabled(waiting)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }.frame(height:min(65,CGFloat(overrides.count)*23))
            }
            Toggle("Подтверждаю изменение правила",isOn:$confirm)
            if !message.isEmpty { Text(message).foregroundStyle(.orange).lineLimit(4) }
            HStack {
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction).disabled(waiting)
                Spacer()
                if waiting { ProgressView().controlSize(.small) }
                Button("Применить") {
                    guard let opened, opened == model.focus else { return }
                    waiting = true
                    let fields = ConfigRequest.rule(scope:scope,inherit:inherit,targets:selected,keep:Int(limit) ?? 0)
                    Task {
                        do { try await model.configure(fields,opened:opened); dismiss() }
                        catch { message = error.localizedDescription }
                        waiting = false
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(!model.enabled || waiting || !confirm || (!inherit && (!(0...10000).contains(Int(limit) ?? -1) || selected.count > 12)))
            }
        }.padding(20).frame(width:565)
        .interactiveDismissDisabled(waiting)
        .onAppear {
            opened = model.focus
            let rule = snap.effective(scope)
            inherit = scope != "server" && rule.scope != scope
            selected = Set(rule.ids)
            limit = String(rule.limit)
        }
        .onChange(of:selected) { _,_ in confirm = false }
        .onChange(of:limit) { _,_ in confirm = false }
        .onChange(of:inherit) { _,_ in confirm = false }
    }
}
