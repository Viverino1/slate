import SwiftUI

struct ContentView: View {
    var body: some View {
        InfiniteCanvas()
            .ignoresSafeArea()
            .statusBarHidden(true)
    }
}

#Preview {
    ContentView()
        .preferredColorScheme(.dark)
}
