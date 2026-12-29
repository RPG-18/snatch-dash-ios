import SwiftUI
import YandexMapsMobile

@main
struct SnatchDashApp: App {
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
        }
    }
}
