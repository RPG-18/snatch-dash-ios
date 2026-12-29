#if DEBUG
    import SwiftUI
    import UIKit

    struct AcceptanceView: View {
        let model: DashConnectionModel
        @State private var creating = false
        @State private var dashModel = ""
        @State private var firmware = ""
        @State private var conditions = ""
        @State private var sim = AcceptanceRunModel.SIM.unknown

        private var run: AcceptanceRunModel { model.acceptance }

        var body: some View {
            Form {
                if run.stand != nil {
                    Section {
                        Label(
                            "Локальный стенд: аппаратный результат недоступен", systemImage: "exclamationmark.triangle")
                    }
                } else if run.isSimulator {
                    Section {
                        Label("Симулятор: аппаратный результат недоступен", systemImage: "exclamationmark.triangle")
                    }
                }
                if let error = run.error {
                    Section { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
                }
                if let id = run.activeRun {
                    checklist
                    Section("Прогон") {
                        Button("Завершить", role: .destructive) { Task { await run.finish() } }
                            .accessibilityIdentifier("acceptanceFinish")
                        Button("Поделиться", systemImage: "square.and.arrow.up") { Task { await run.export(id) } }
                    }
                    .disabled(run.busy)
                } else if creating {
                    setup
                } else {
                    Section {
                        Button("Новый прогон", systemImage: "plus.circle") { creating = true }
                            .accessibilityIdentifier("acceptanceNew")
                    }
                    .disabled(run.busy || run.ride.phase != .idle)
                }
                history
            }
            .navigationTitle("Приёмка")
            .task { await run.loadHistory() }
            .sheet(item: Binding(get: { run.share }, set: { run.share = $0 })) { item in
                AcceptanceShareSheet(files: item.files)
            }
        }

        private var setup: some View {
            Section {
                TextField("Модель дэша", text: $dashModel)
                TextField("Прошивка дэша", text: $firmware)
                Picker("SIM", selection: $sim) {
                    ForEach(AcceptanceRunModel.SIM.allCases) { Text($0.title).tag($0) }
                }
                TextField("Условия испытания", text: $conditions, axis: .vertical)
                Button("Начать прогон") {
                    Task {
                        await run.begin(model: dashModel, firmware: firmware, sim: sim, conditions: conditions)
                        if run.activeRun != nil { creating = false }
                    }
                }
                .accessibilityIdentifier("acceptanceStart")
            } header: {
                Text("Окружение")
            } footer: {
                Text(
                    "Не вводите SSID, пароль, IP, ключи или серийные номера. Без оборудования оставьте поля пустыми и зафиксируйте блокер в нужной задаче."
                )
            }
            .disabled(run.busy || run.ride.phase != .idle)
        }

        private var checklist: some View {
            ForEach(["networking", "video-pipeline"], id: \.self) { change in
                Section(change) {
                    ForEach(AcceptanceCriterion.allCases.filter { $0.change == change }) { criterion in
                        NavigationLink {
                            AcceptanceStepView(model: model, criterion: criterion)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(criterion.title)
                                Text("\(criterion.rawValue) · \(criterion.resultTitle(status(criterion)))")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier(criterion.rawValue)
                    }
                }
            }
        }

        private var history: some View {
            Section("История") {
                if run.history.isEmpty { Text("Нет сохранённых прогонов").foregroundStyle(.secondary) }
                ForEach(run.history, id: \.runID) { snapshot in
                    NavigationLink {
                        AcceptanceHistoryView(run: run, snapshot: snapshot)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(snapshot.events.first?.utc.formatted() ?? "Прогон")
                            Text(
                                "\(snapshot.status == .interrupted ? "Прерван" : "Завершён") · seq \(snapshot.lastSeq)"
                            )
                            .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("acceptanceHistoryRun")
                }
            }
        }

        private func status(_ criterion: AcceptanceCriterion) -> AcceptanceStatus {
            run.current.flatMap { AcceptanceEvaluation(snapshot: $0).attempts(for: criterion).last?.result } ?? .notRun
        }
    }

    private struct AcceptanceHistoryView: View {
        let run: AcceptanceRunModel
        let snapshot: AcceptanceJournal.Snapshot

        var body: some View {
            List {
                Button("Поделиться", systemImage: "square.and.arrow.up") { Task { await run.export(snapshot.runID) } }
                    .accessibilityIdentifier("acceptanceShareHistory")
                    .disabled(run.busy)
                Section("Отчёт") {
                    Text(AcceptanceReport.render(snapshot)).textSelection(.enabled)
                }
            }
            .navigationTitle(snapshot.status == .interrupted ? "Прерванный прогон" : "Завершённый прогон")
        }
    }

    private struct AcceptanceStepView: View {
        let model: DashConnectionModel
        let criterion: AcceptanceCriterion
        private var run: AcceptanceRunModel { model.acceptance }

        var body: some View {
            Form {
                Section("Ожидаемый результат и действия") { Text(criterion.instruction) }
                if let scope = run.scope, scope.task == criterion {
                    AcceptanceAttemptFields(model: model, criterion: criterion)
                        .id(scope.id)
                }
                Section {
                    Button(run.scope?.task == criterion ? "Повторить новой попыткой" : "Начать попытку") {
                        run.startAttempt(criterion)
                        Task { await run.refresh() }
                    }
                    .accessibilityIdentifier("acceptanceAttempt")
                    .disabled(run.busy || run.activeRun == nil || run.ride.phase != .idle)
                }
                attempts
            }
            .navigationTitle(criterion.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .task { await run.refresh() }
        }

        private var attempts: some View {
            let attempts = run.current.map { AcceptanceEvaluation(snapshot: $0).attempts(for: criterion) } ?? []
            return Section("Показания и результаты") {
                Button("Обновить показания", systemImage: "arrow.clockwise") { Task { await run.refresh() } }
                ForEach(attempts.reversed()) { attempt in
                    DisclosureGroup {
                        if !attempt.missing.isEmpty {
                            Text("Не хватает: \(attempt.missing.joined(separator: "; "))").foregroundStyle(.secondary)
                        }
                        if let summary = AcceptanceReport.rideSummary(attempt) {
                            Text(summary).font(.footnote)
                        }
                        ForEach(attempt.rows.reversed(), id: \.seq) { row in
                            Text(AcceptanceReport.describe(row, criterion: criterion)).font(.footnote)
                        }
                    } label: {
                        VStack(alignment: .leading) {
                            Text(criterion.resultTitle(attempt.result))
                            Text("Попытка \(attempt.id.uuidString.prefix(8))").font(.footnote).foregroundStyle(
                                .secondary)
                        }
                    }
                }
            }
        }
    }

    private struct AcceptanceAttemptFields: View {
        let model: DashConnectionModel
        let criterion: AcceptanceCriterion
        @State private var note = ""
        @State private var reason = ""
        @State private var sim = AcceptanceRunModel.SIM.unknown
        @State private var marks: [Int: AcceptanceMark] = [:]
        private var run: AcceptanceRunModel { model.acceptance }
        private var ready: Bool { model.snapshot.phase == .ready }

        var body: some View {
            Group {
                if criterion == .signing { AcceptanceSigningFields(run: run) }
                if [.control, .fixture, .recovery, .lockNetwork, .encoding, .live, .lockLive].contains(criterion) {
                    stimuli
                }
                if criterion.isLock {
                    AcceptanceRideControls(run: run, snapshot: model.snapshot)
                    Section {
                        Button("Блокирую", systemImage: "lock") { run.lockMarker(with: model.snapshot) }
                            .disabled(!run.canMarkLock(with: model.snapshot))
                        if run.ride.phase == .active, !run.ride.hasFix {
                            Text("Если нет измерения геопозиции, укажите это в наблюдении.")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if criterion == .recovery { wan }
                observations
                blocker
            }
            .disabled(run.busy)
        }

        private var stimuli: some View {
            Section {
                Text(ready ? "K1G готов" : "Подключитесь в штатной форме и дождитесь K1G ready")
                Text(model.videoStatus)
                if [.fixture, .control, .lockNetwork].contains(criterion) {
                    Button("Эталон H.264") { run.fixture() }
                        .disabled(!ready || run.videoBusy || run.ride.phase != .idle)
                }
                if criterion != .fixture {
                    if #available(iOS 17.4, *) {
                        let selection = Binding(get: { run.softwareEncoder }, set: run.setSoftwareEncoder)
                        Toggle("Программный H.264", isOn: selection)
                            .accessibilityHint("Для следующего живого потока или поездки. Не влияет на эталон.")
                            .disabled(!run.canChangeEncoder)
                    }
                    Button("Живой поток") { run.live() }
                        .disabled(!ready || run.videoBusy || run.ride.phase != .idle)
                }
                Button("Остановить видео") { Task { await run.stopVideo() } }
                    .disabled(
                        run.videoStopping
                            || (run.ride.phase == .idle && !run.requestedTestVideo && !run.videoBusy)
                            || run.ride.phase == .stopping
                    )
                if [.encoding, .recovery, .live, .lockLive].contains(criterion) {
                    Group {
                        Toggle("Moving: 2 м/с (выкл. — idle)", isOn: Binding(get: { run.moving }, set: run.setMoving))
                        Menu("Сцена живого потока") {
                            Button("Простая") { run.setScene(.simple) }
                            Button("Движущиеся полосы") { run.setScene(.stripes) }
                            Button("Детализированная") { run.setScene(.detailed) }
                        }
                    }
                    .disabled(run.ride.phase != .idle)
                }
                if [.control, .fixture, .live].contains(criterion) {
                    Menu("Обложка", systemImage: "photo") {
                        Button("Обложка A") { Task { await run.media(.a) } }
                        Button("Обложка B") { Task { await run.media(.b) } }
                        Button("Очистить") { Task { await run.media(nil) } }
                    }
                    .disabled(!ready || !model.snapshot.projectionActive)
                }
            } header: {
                Text("Действия на текущем соединении")
            } footer: {
                Text(
                    "Изображение и реакцию проверяйте на дэше. Смена режима останавливает прежний поток, не отключая управление."
                )
            }
        }

        private var wan: some View {
            Section("Разовая HTTPS-проба") {
                Picker("SIM", selection: $sim) {
                    ForEach(AcceptanceRunModel.SIM.allCases) { Text($0.title).tag($0) }
                }
                Button(sim == .unavailable ? "Зафиксировать отсутствие SIM" : "HTTPS GET (10 с)") { run.wan(sim: sim) }
                    .disabled(run.probing || sim == .unknown || (sim == .available && !ready))
                if run.probing { ProgressView("Запрос выполняется") }
            }
        }

        private var observations: some View {
            Section {
                Text("Не вводите SSID, пароль, IP, ключи, identity или серийные номера.").font(.footnote)
                    .foregroundStyle(.secondary)
                TextField("Что наблюдал на дэше", text: $note, axis: .vertical).lineLimit(2...5)
                ForEach(Array(criterion.observations.enumerated()), id: \.element) { index, label in
                    Picker(
                        label,
                        selection: Binding(
                            get: { marks[index] ?? .unset },
                            set: { mark in
                                marks[index] = mark
                                run.observe(mark, index: index, note: note)
                                Task { await run.refresh() }
                            })
                    ) {
                        Text(AcceptanceMark.unset.title).tag(AcceptanceMark.unset)
                        Text(AcceptanceMark.confirmed.title).tag(AcceptanceMark.confirmed)
                        Text(AcceptanceMark.negative.title).tag(AcceptanceMark.negative)
                        if criterion.isLock && index > 0 {
                            Text(AcceptanceMark.unknown.title).tag(AcceptanceMark.unknown)
                        }
                    }
                }
                Button("Сохранить наблюдение") {
                    run.note(note)
                    note = ""
                    Task { await run.refresh() }
                }
                .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("Ручное наблюдение")
            }
        }

        private var blocker: some View {
            Section("Блокер") {
                Button("Нет физического дэша") { saveBlocker("Нет физического дэша") }
                    .accessibilityIdentifier("acceptanceNoDash")
                Button("Нет подходящей подписи") {
                    saveBlocker("Подходящая подпись или установка на iPhone недоступна")
                }
                TextField("Другая причина (без секретов)", text: $reason, axis: .vertical)
                Button("Записать блокер") { saveBlocker(reason) }
                    .disabled(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }

        private func saveBlocker(_ reason: String) {
            run.block(reason)
            Task { await run.refresh() }
        }
    }

    private struct AcceptanceSigningFields: View {
        let run: AcceptanceRunModel
        @State private var digest = ""
        @State private var evidence = AcceptanceSigning()

        var body: some View {
            Section("Проверка на Mac") {
                Text(
                    """
                    codesign -d --entitlements :- "$APP"
                    security cms -D -i "$APP/embedded.mobileprovision"
                    plutil -extract NSLocalNetworkUsageDescription raw "$APP/Info.plist"
                    shasum -a 256 "$APP/SnatchDash"
                    """
                )
                .font(.footnote.monospaced()).textSelection(.enabled)
                TextField("SHA-256 исполняемого файла", text: $digest)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onChange(of: digest) {
                        evidence.artifactID = AcceptanceSigning.ArtifactID(
                            rawValue: digest.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                if !digest.isEmpty, evidence.artifactID == nil {
                    Text("Нужны 64 шестнадцатеричные цифры").foregroundStyle(.red)
                }
                entitlement("Hotspot Configuration", pair: $evidence.hotspotConfiguration)
                entitlement("Access Wi-Fi Information", pair: $evidence.wifiInfo)
                entitlement("Multicast Networking", pair: $evidence.multicast)
                availability("Описание Local Network", value: $evidence.usageDescriptionPresent)
                Toggle("Установлен именно этот артефакт", isOn: $evidence.installedArtifactConfirmed)
                    .disabled(evidence.artifactID == nil)
                Button("Записать результат проверки") {
                    run.recordSigning(evidence)
                    Task { await run.refresh() }
                }
            }
        }

        private func entitlement(_ name: String, pair: Binding<AcceptanceSigning.EntitlementPair>) -> some View {
            DisclosureGroup(name) {
                availability("В подписи", value: pair.signature)
                availability("В профиле", value: pair.profile)
            }
        }

        private func availability(_ label: String, value: Binding<Bool?>) -> some View {
            Picker(label, selection: value) {
                Text("Не проверено").tag(nil as Bool?)
                Text("Есть").tag(true as Bool?)
                Text("Нет").tag(false as Bool?)
            }
        }
    }

    private struct AcceptanceShareSheet: UIViewControllerRepresentable {
        let files: [URL]

        func makeUIViewController(context: Context) -> UIActivityViewController {
            UIActivityViewController(activityItems: files, applicationActivities: nil)
        }

        func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
    }
#endif
