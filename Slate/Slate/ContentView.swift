import SwiftUI

struct ContentView: View {
    @State private var selection = ToolSelection()
    @State private var drag: SwitcherDrag?

    var body: some View {
        InfiniteCanvas(onEdgeDrag: handleDrag)
            .overlay {
                if let drag {
                    ToolSwitcher(drag: drag)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.16), value: drag != nil)
            .ignoresSafeArea()
            .statusBarHidden(true)
    }

    private func handleDrag(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: gesture.view)
        if gesture.state == .began {
            let delta = gesture.translation(in: gesture.view)
            drag = SwitcherDrag(selection: selection, origin: CGPoint(x: point.x - delta.x, y: point.y - delta.y))
        }
        switch gesture.state {
        case .began, .changed:
            drag?.move(to: point)
        case .ended:
            if var finished = drag {
                finished.move(to: point)
                selection = finished.selection
            }
            drag = nil
        default:
            drag = nil
        }
    }
}

#Preview {
    ContentView()
        .preferredColorScheme(.dark)
}
