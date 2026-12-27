import SwiftUI

struct PenArtwork: View {
    let ink: Color

    private var inkFinish: LinearGradient {
        LinearGradient(colors: [ink.mix(with: .black, by: 0.35), ink,
                                ink.mix(with: .white, by: 0.38), ink,
                                ink.mix(with: .black, by: 0.45)],
                       startPoint: .top, endPoint: .bottom)
    }

    var body: some View {
        let barrel = Path { path in
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: 69, y: 0))
            path.addQuadCurve(to: CGPoint(x: 109, y: 9), control: CGPoint(x: 89, y: 1.7))
            path.addLine(to: CGPoint(x: 109, y: 19))
            path.addQuadCurve(to: CGPoint(x: 69, y: 28), control: CGPoint(x: 89, y: 26.3))
            path.addLine(to: CGPoint(x: 0, y: 28))
            path.closeSubpath()
        }
        let tip = Path { path in
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: 15, y: 3.4))
            path.addCurve(to: CGPoint(x: 15, y: 6.6),
                          control1: CGPoint(x: 17, y: 3.7),
                          control2: CGPoint(x: 17, y: 6.3))
            path.addLine(to: CGPoint(x: 0, y: 10))
            path.closeSubpath()
        }

        ZStack(alignment: .leading) {
            barrel.fill(LinearGradient.blackBarrel(from: .top, to: .bottom))
                .overlay(barrel.stroke(.white.opacity(0.2), lineWidth: 0.5))
            Rectangle().fill(inkFinish)
                .frame(width: 6)
                .offset(x: 62)
            tip.fill(inkFinish)
                .frame(width: 17, height: 10)
                .offset(x: 109)
        }
        .frame(width: 128, height: 28)
        .drawingGroup()
        .shadow(color: .black.opacity(0.45), radius: 3, y: 2)
    }
}
