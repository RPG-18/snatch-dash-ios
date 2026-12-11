import SwiftUI

struct ContentView: View {
    @Bindable var model: DashConnectionModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Точный SSID", text: $model.ssid)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("dashSSID")
                    SecureField("Пароль (пусто для открытой сети)", text: $model.password)
                        .textContentType(.password)
                        .accessibilityIdentifier("dashPassword")
                    if model.canConnect {
                        Button("Подключить", systemImage: "wifi") { model.connect() }
                            .accessibilityIdentifier("dashConnect")
                    } else {
                        Button("Отключить", systemImage: "wifi.slash", role: .destructive) {
                            model.disconnect()
                        }
                        .disabled(model.snapshot.phase == .disconnecting)
                        .accessibilityIdentifier("dashDisconnect")
                    }
                } header: {
                    Text("Wi-Fi дэша")
                } footer: {
                    Text(
                        "iOS запросит подтверждение подключения и доступ к локальной сети. Отключение не удаляет сохранённую Wi-Fi-сеть."
                    )
                }
                Section("Состояние") {
                    Text(model.snapshot.message)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("dashStatus")
                    if model.snapshot.phase == .ready {
                        Label("Управляющий протокол готов", systemImage: "checkmark.circle")
                    }
                    Text(model.videoStatus)
                        .accessibilityIdentifier("dashVideoStatus")
                    if let code = model.snapshot.lastButton {
                        Text("Кнопка дэша: 0x\(String(code, radix: 16, uppercase: true))")
                    }
                }
                #if DEBUG
                    Section {
                        NavigationLink("Приёмка") { AcceptanceView(model: model) }
                            .accessibilityIdentifier("dashAcceptance")
                    }
                #endif
                Section {
                    Text(
                        "Карта и системные медиаданные ещё не подключены. Видеоконвейеру нужен источник изображения. Длительная работа при заблокированном iPhone требует отдельной проверки."
                    )
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Snatch Dash")
        }
        .onChange(of: scenePhase, initial: true) {
            model.setForeground(scenePhase == .active)
            #if DEBUG
                if scenePhase != .inactive { model.acceptance.scene(active: scenePhase == .active) }
            #endif
        }
    }
}

#Preview {
    ContentView(model: DashConnectionModel())
}
