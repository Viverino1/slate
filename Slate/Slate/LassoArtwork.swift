import SwiftUI

extension LinearGradient {
    static func blackBarrel(from start: UnitPoint, to end: UnitPoint) -> LinearGradient {
        LinearGradient(stops: [
            .init(color: Color(white: 0.39), location: 0),
            .init(color: Color(white: 0.14), location: 0.06),
            .init(color: Color(white: 0.08), location: 0.24),
            .init(color: Color(white: 0.22), location: 0.72),
            .init(color: Color(white: 0.19), location: 0.84),
            .init(color: Color(white: 0.055), location: 0.97),
            .init(color: Color(white: 0.24), location: 1)
        ], startPoint: start, endPoint: end)
    }
}

struct LassoArtwork: View {
    var body: some View {
        let profile = Path { path in
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: 63, y: 0))
            path.addLine(to: CGPoint(x: 122, y: 15))
            path.addQuadCurve(to: CGPoint(x: 122, y: 19), control: CGPoint(x: 129, y: 17))
            path.addLine(to: CGPoint(x: 63, y: 34))
            path.addLine(to: CGPoint(x: 0, y: 34))
            path.closeSubpath()
        }

        Rectangle()
            .fill(LinearGradient.blackBarrel(from: .top, to: .bottom))
            .overlay(alignment: .trailing) {
                Path { stripes in
                    for x in stride(from: -30, through: 60, by: 10) {
                        stripes.move(to: CGPoint(x: x, y: 0))
                        stripes.addLine(to: CGPoint(x: x + 34, y: 34))
                    }
                }
                .stroke(.white.opacity(0.21), lineWidth: 3.6)
                .frame(width: 65)
                .clipped()
            }
            .clipShape(profile)
            .overlay(profile.stroke(.white.opacity(0.24), lineWidth: 0.7))
            .frame(width: 128, height: 34)
            .drawingGroup()
            .shadow(color: .black.opacity(0.45), radius: 3, y: 2)
    }
}
