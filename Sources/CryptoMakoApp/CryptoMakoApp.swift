import SwiftUI

@main
struct CryptoMakoApp: App {
    @StateObject private var list = VaultListModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(list)
        }
    }
}
