import SwiftUI

@main
struct ComicReaderApp: App {
    @StateObject private var store = LibraryStore()
    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(store)
        }
    }
}
