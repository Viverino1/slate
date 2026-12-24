import CoreGraphics

/// A broad, slightly slanted nib. Store its swept area so the mark remains
/// editable as vector geometry at every zoom level.
struct HighlighterNib {
    private let width: CGFloat = 18
    private let transform: CGAffineTransform

    init(roll: CGFloat = 0) {
        transform = CGAffineTransform(rotationAngle: 0.14 + roll).scaledBy(x: 0.4, y: 1)
    }

    func outline(of centerline: CGPath) -> CGPath {
        // Stroke in nib space, then restore the aspect ratio. Filling this
        // outline once keeps a backtracking gesture at a single opacity.
        var inverse = transform.inverted()
        var forward = transform
        guard let line = centerline.copy(using: &inverse) else { return CGMutablePath() }
        let outline = line.copy(strokingWithWidth: width, lineCap: .round,
                                lineJoin: .round, miterLimit: 1)
        return outline.copy(using: &forward) ?? CGMutablePath()
    }
}
