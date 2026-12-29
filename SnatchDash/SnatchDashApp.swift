import SwiftUI
import YandexMapsMobile

@main
struct SnatchDashApp: App {
    @UIApplicationDelegateAdaptor(MapBackgroundEvents.self) private var mapBackgroundEvents
    @Environment(\.scenePhase) private var phase
    @State private var connection = DashConnectionModel()

    init() {
        if let key = Bundle.main.object(forInfoDictionaryKey: "YandexMapKitAPIKey") as? String,
            !key.isEmpty
        {
            YMKMapKit.setApiKey(key)
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(model: connection)
                .task(id: phase) {
                    guard phase == .active else { return }
                    await MapBackgroundEvents.start()
                    #if DEBUG
                        await MapBackgroundEvents.requestAcceptanceDownload()
                    #endif
                }
        }
    }
}
