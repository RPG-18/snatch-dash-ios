import SwiftUI

struct ContentView: View {
    @Bindable var model: DashConnectionModel
    @Environment(\.scenePhase) private var scenePhase

    private var acceptanceOwnsRide: Bool {
        #if DEBUG
            model.acceptance.activeRun != nil || model.acceptance.busy
        #else
            false
        #endif
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if model.usesDiagnosticStand {
                        Label("Без физического дэша", systemImage: "testtube.2")
                            .accessibilityIdentifier("dashStand")
                    } else {
                        TextField("Точный SSID", text: $model.ssid)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("dashSSID")
                        SecureField("Пароль (пусто для открытой сети)", text: $model.password)
                            .textContentType(.password)
                            .accessibilityIdentifier("dashPassword")
                    }
                    if model.canConnect {
                        Button("Подключить", systemImage: "wifi") { model.connect() }
                            .accessibilityIdentifier("dashConnect")
                        if model.hasSavedCredentials {
                            Button("Забыть сохранённое подключение", role: .destructive) {
                                model.forgetCredentials()
                            }
                            .accessibilityIdentifier("dashForgetCredentials")
                        }
                    } else {
                        Button("Отключить", systemImage: "wifi.slash", role: .destructive) {
                            model.disconnect()
                        }
                        .disabled(model.snapshot.phase == .disconnecting)
                        .accessibilityIdentifier("dashDisconnect")
                    }
                } header: {
                    Text(model.usesDiagnosticStand ? "Локальный стенд" : "Wi-Fi дэша")
                } footer: {
                    if model.usesDiagnosticStand {
                        Text("Маршрут и геопозиция тестовые. Сетевой обмен и внешнее изображение не проверяются.")
                    } else {
                        Text(
                            "После готовности K1G SSID и пароль сохраняются в Keychain этого iPhone. Отключение не удаляет сохранённую Wi-Fi-сеть."
                        )
                    }
                    if let notice = model.credentialNotice {
                        Text(notice)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("dashCredentialNotice")
                    }
                }
                Section("Состояние") {
                    Text(
                        model.usesDiagnosticStand && model.snapshot.phase == .ready
                            ? "Стенд готов" : model.snapshot.message
                    )
                    .textSelection(.enabled)
                    .accessibilityIdentifier("dashStatus")
                    if model.snapshot.phase == .ready, !model.usesDiagnosticStand {
                        Label("Управляющий протокол готов", systemImage: "checkmark.circle")
                    }
                    Text(model.videoStatus)
                        .accessibilityIdentifier("dashVideoStatus")
                    if let code = model.snapshot.lastButton {
                        Text("Кнопка дэша: 0x\(String(code, radix: 16, uppercase: true))")
                    }
                }
                RideSection(
                    ride: model.ride, canStart: !acceptanceOwnsRide && model.ride.canStart(with: model.snapshot)
                ) {
                    if !acceptanceOwnsRide { model.ride.start() }
                }
                #if DEBUG
                    if acceptanceOwnsRide {
                        Section {
                            Text("Запустите поездку из проверки блокировки в разделе „Приёмка“.").foregroundStyle(
                                .secondary)
                        }
                    }
                    Section {
                        NavigationLink("Приёмка") { AcceptanceView(model: model) }
                            .accessibilityIdentifier("dashAcceptance")
                    }
                #endif
                Section {
                    Text(
                        "Карта и системные медиаданные ещё не подключены. Изображение проверяйте на дэше."
                    )
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Snatch Dash")
        }
        .onChange(of: scenePhase, initial: true) {
            #if DEBUG
                let phase = scenePhase == .active ? "active" : scenePhase == .background ? "background" : "inactive"
                model.acceptance.scenePhase(phase)
                if scenePhase != .inactive { model.acceptance.scene(active: scenePhase == .active) }
            #endif
            model.setForeground(scenePhase == .active)
        }
    }
}

struct RideSection: View {
    let ride: DashRide
    let canStart: Bool
    let start: @MainActor () -> Void

    var body: some View {
        Section {
            switch ride.phase {
            case .idle:
                Button("Начать поездку", action: start)
                    .disabled(!canStart)
                    .accessibilityIdentifier("dashRideStart")
            case .authorizing:
                Text("Ожидание разрешения или готовности дэша")
                stopButton("Отменить")
            case .starting:
                Text("Запуск изображения на дэше")
                stopButton("Отменить")
            case .active:
                Text(ride.hasFix ? "Данные геопозиции получены" : "Геопозиция запрошена, ждём данные")
                stopButton("Завершить поездку")
            case .stopping:
                ProgressView("Завершение поездки")
                stopButton("Завершить поездку").disabled(true)
            }
            if ride.reducedAccuracy { Text("Приблизительная геопозиция").foregroundStyle(.secondary) }
            if let notice = ride.notice { Text(notice) }
        } header: {
            Text("Навигация")
        } footer: {
            if ride.phase == .idle {
                Text(
                    "Скорость и время поездки передаются на дэш. Геопозиция используется и при блокировке iPhone. Это увеличивает расход заряда."
                )
            }
        }
    }

    private func stopButton(_ title: LocalizedStringKey) -> some View {
        Button(title, role: .destructive) { ride.stop() }
            .accessibilityIdentifier("dashRideStop")
    }
}

#Preview {
    ContentView(model: DashConnectionModel())
}
