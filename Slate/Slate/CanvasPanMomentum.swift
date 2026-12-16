import CoreGraphics
import Foundation

nonisolated struct CanvasPanMomentum {
    private let origin: CGPoint
    private let worldVelocity: CGPoint
    private let decay: Double
    let duration: TimeInterval

    init?(origin: CGPoint, screenVelocity: CGPoint, zoom: CGFloat, decelerationRate: Double) {
        let speed = hypot(screenVelocity.x, screenVelocity.y)
        guard speed.isFinite, speed >= 75, zoom.isFinite, zoom > 0,
              decelerationRate > 0, decelerationRate < 1 else { return nil }

        // UIScrollView's rate is a velocity multiplier per millisecond.
        let decay = -1_000 * log(decelerationRate)
        let cappedSpeed = min(speed, 6_000)
        let scale = cappedSpeed / speed / zoom
        self.origin = origin
        self.worldVelocity = CGPoint(x: -screenVelocity.x * scale, y: -screenVelocity.y * scale)
        self.decay = decay
        self.duration = log(cappedSpeed / 12) / decay
    }

    func origin(after elapsed: TimeInterval) -> CGPoint {
        let time = min(max(elapsed, 0), duration)
        let travel = -expm1(-decay * time) / decay
        return CGPoint(x: origin.x + worldVelocity.x * travel, y: origin.y + worldVelocity.y * travel)
    }
}
