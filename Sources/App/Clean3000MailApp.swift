import SwiftUI

@main
struct Clean3000MailApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var store = StorageModel()
    @StateObject private var folders = FolderStore()

    init() {
        let tab = UITabBarAppearance()
        tab.configureWithOpaqueBackground()
        tab.backgroundColor = UIColor(red: 23 / 255, green: 23 / 255, blue: 26 / 255, alpha: 1)
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab
    }

    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(model).environmentObject(store).environmentObject(folders)
        }
    }
}
