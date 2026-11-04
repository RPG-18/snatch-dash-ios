import SwiftUI

@main
struct SnatchDashApp: App {
    @State private var connection = DashConnectionModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: connection)
        }
    }
}
