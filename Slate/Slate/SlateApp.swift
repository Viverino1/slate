import SwiftUI

@main
struct SlateApp: App {
    @State private var library = NotebookLibrary()

    var body: some Scene {
        WindowGroup {
            ContentView(library: library)
                .preferredColorScheme(.dark)
        }
    }
}
