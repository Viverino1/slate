import CoreGraphics
import Foundation
import Metal
import PDFKit

nonisolated struct PDFScannedRegion: Codable, Sendable, Equatable {
    var minU: Double
    var minV: Double
    var maxU: Double
    var maxV: Double
    var sourceDPI: Double
    var hasOverlappingVectors: Bool

    var uvRect: CGRect {
        CGRect(x: minU, y: minV, width: maxU - minU, height: maxV - minV)
    }

    var isFullPage: Bool {
        minU <= 0.02 && minV <= 0.02 && maxU >= 0.98 && maxV >= 0.98 && !hasOverlappingVectors
    }
}

nonisolated struct PDFScanDetectionResult: Sendable {
    let regions: [PDFScannedRegion]
    var isFullScannedPage: Bool {
        regions.count == 1 && regions[0].isFullPage
    }
}

nonisolated enum PDFScanDetector {
    private final class ScanState {
        struct ResourcesContext {
            let stream: CGPDFContentStreamRef
            let xobjects: CGPDFDictionaryRef?
            let pageToDisplay: CGAffineTransform
            let displayRect: CGRect
        }

        struct GraphicsState {
            var ctm: CGAffineTransform = .identity
            var textRenderMode: Int = 0
        }

        struct RawImageHit {
            var uvRect: CGRect
            var areaFraction: Double
            var bpc: Int
            var dpi: Double
        }

        var contextStack: [ResourcesContext] = []
        var gstateStack: [GraphicsState] = [GraphicsState()]
        var textMatrix: CGAffineTransform = .identity
        var textLineMatrix: CGAffineTransform = .identity
        var currentPathBounds: CGRect = .null
        var visibleVectorBoxes: [CGRect] = []
        var visibleTextOps = 0
        var visiblePathOps = 0
        var imageHits: [RawImageHit] = []
        var depth = 0

        var currentCTM: CGAffineTransform {
            gstateStack.last?.ctm ?? .identity
        }

        var currentRenderMode: Int {
            gstateStack.last?.textRenderMode ?? 0
        }

        func toUVRect(_ userRect: CGRect, using ctm: CGAffineTransform) -> CGRect? {
            guard let ctx = contextStack.last,
                  !userRect.isNull, !userRect.isEmpty,
                  ctx.displayRect.width > 1, ctx.displayRect.height > 1 else {
                return nil
            }
            let total = ctm.concatenating(ctx.pageToDisplay)
            let p0 = CGPoint(x: userRect.minX, y: userRect.minY).applying(total)
            let p1 = CGPoint(x: userRect.maxX, y: userRect.minY).applying(total)
            let p2 = CGPoint(x: userRect.minX, y: userRect.maxY).applying(total)
            let p3 = CGPoint(x: userRect.maxX, y: userRect.maxY).applying(total)
            let minX = min(min(p0.x, p1.x), min(p2.x, p3.x))
            let maxX = max(max(p0.x, p1.x), max(p2.x, p3.x))
            let minY = min(min(p0.y, p1.y), min(p2.y, p3.y))
            let maxY = max(max(p0.y, p1.y), max(p2.y, p3.y))

            let u0 = max(0.0, min(1.0, (minX - ctx.displayRect.minX) / ctx.displayRect.width))
            let u1 = max(0.0, min(1.0, (maxX - ctx.displayRect.minX) / ctx.displayRect.width))
            // displayRect is bottom-up Y, top-down UV v maps displayRect.maxY -> 0
            let v0 = max(0.0, min(1.0, (ctx.displayRect.maxY - maxY) / ctx.displayRect.height))
            let v1 = max(0.0, min(1.0, (ctx.displayRect.maxY - minY) / ctx.displayRect.height))
            let rect = CGRect(x: u0, y: v0, width: max(0, u1 - u0), height: max(0, v1 - v0))
            return rect.width > 0.0005 && rect.height > 0.0005 ? rect : nil
        }

        func recordPointInPath(_ x: CGFloat, _ y: CGFloat) {
            let pt = CGPoint(x: x, y: y)
            currentPathBounds = currentPathBounds.isNull
                ? CGRect(origin: pt, size: .zero)
                : currentPathBounds.union(CGRect(origin: pt, size: .zero))
        }
    }

    static func detect(on page: PDFPage, displayRect: CGRect) -> PDFScanDetectionResult {
        guard let cgPage = page.pageRef,
              displayRect.width > 1, displayRect.height > 1 else {
            return PDFScanDetectionResult(regions: [])
        }

        let state = ScanState()
        let pageTransform = page.transform(for: .cropBox)
        let stream = CGPDFContentStreamCreateWithPage(cgPage)
        defer { CGPDFContentStreamRelease(stream) }

        scanStream(
            stream,
            resourcesDict: cgPage.dictionary,
            pageToDisplay: pageTransform,
            displayRect: displayRect,
            state: state
        )

        guard !state.imageHits.isEmpty else {
            return PDFScanDetectionResult(regions: [])
        }

        let noVisibleVectors = state.visibleTextOps == 0 && state.visiblePathOps == 0
        var unionRasterArea: Double = 0
        var maxRasterArea: Double = 0
        var largeSignificantDPI: Double = 0
        var bestOverallDPI: Double = 0

        for hit in state.imageHits {
            unionRasterArea += hit.areaFraction
            maxRasterArea = max(maxRasterArea, hit.areaFraction)
            bestOverallDPI = max(bestOverallDPI, hit.dpi)
            if hit.areaFraction >= 0.18 {
                largeSignificantDPI = max(largeSignificantDPI, hit.dpi)
            }
        }

        // Full-page scanned PDF (e.g. raw scan or Acrobat MRC layer split into FG mask + BG JPEG)
        if noVisibleVectors && (maxRasterArea >= 0.35 || unionRasterArea >= 0.45) {
            let chosenDPI = max(96.0, min(420.0, largeSignificantDPI > 0 ? largeSignificantDPI : bestOverallDPI))
            return PDFScanDetectionResult(regions: [
                PDFScannedRegion(
                    minU: 0,
                    minV: 0,
                    maxU: 1,
                    maxV: 1,
                    sourceDPI: chosenDPI,
                    hasOverlappingVectors: false
                )
            ])
        }

        // Merge overlapping/touching scanned image boxes cleanly (for scanned portions inside regular PDFs)
        var merged: [(rect: CGRect, dpi: Double)] = []
        for hit in state.imageHits {
            guard hit.uvRect.width >= 0.025 && hit.uvRect.height >= 0.025 else { continue }
            var currentRect = hit.uvRect
            var currentDPI = hit.dpi
            var changed = true
            while changed {
                changed = false
                for idx in stride(from: merged.count - 1, through: 0, by: -1) {
                    if merged[idx].rect.insetBy(dx: -0.008, dy: -0.008).intersects(currentRect) {
                        currentRect = currentRect.union(merged[idx].rect)
                        currentDPI = max(currentDPI, merged[idx].dpi)
                        merged.remove(at: idx)
                        changed = true
                    }
                }
            }
            merged.append((currentRect, currentDPI))
        }

        var regions: [PDFScannedRegion] = []
        for item in merged {
            let r = item.rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !r.isNull, r.width >= 0.025, r.height >= 0.025 else { continue }
            let area = Double(r.width * r.height)
            if noVisibleVectors && area >= 0.40 {
                regions.append(PDFScannedRegion(
                    minU: 0, minV: 0, maxU: 1, maxV: 1,
                    sourceDPI: max(96.0, min(420.0, item.dpi)),
                    hasOverlappingVectors: false
                ))
                return PDFScanDetectionResult(regions: [regions.last!])
            }
            let overlaps = state.visibleVectorBoxes.contains { $0.intersects(r) }
            regions.append(PDFScannedRegion(
                minU: Double(r.minX),
                minV: Double(r.minY),
                maxU: Double(r.maxX),
                maxV: Double(r.maxY),
                sourceDPI: max(96.0, min(420.0, item.dpi)),
                hasOverlappingVectors: overlaps
            ))
        }
        return PDFScanDetectionResult(regions: regions)
    }

    private static func scanStream(
        _ stream: CGPDFContentStreamRef,
        resourcesDict: CGPDFDictionaryRef?,
        pageToDisplay: CGAffineTransform,
        displayRect: CGRect,
        state: ScanState
    ) {
        guard state.depth < 8 else { return }
        var xobjects: CGPDFDictionaryRef?
        if let resourcesDict {
            var res: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(resourcesDict, "Resources", &res), let res {
                CGPDFDictionaryGetDictionary(res, "XObject", &xobjects)
            } else {
                // Direct resource dictionary (Form XObject fallback)
                CGPDFDictionaryGetDictionary(resourcesDict, "XObject", &xobjects)
            }
        }
        let resolvedXObjects = xobjects ?? state.contextStack.last?.xobjects

        state.contextStack.append(.init(
            stream: stream,
            xobjects: resolvedXObjects,
            pageToDisplay: pageToDisplay,
            displayRect: displayRect
        ))
        state.depth += 1
        defer {
            state.depth -= 1
            state.contextStack.removeLast()
        }

        guard let table = CGPDFOperatorTableCreate() else { return }
        defer { CGPDFOperatorTableRelease(table) }

        CGPDFOperatorTableSetCallback(table, "q") { _, infoPtr in
            guard let infoPtr else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            s.gstateStack.append(s.gstateStack.last ?? .init())
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, infoPtr in
            guard let infoPtr else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            if s.gstateStack.count > 1 { s.gstateStack.removeLast() }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, infoPtr in
            guard let infoPtr, let m = PDFScanDetector.popMatrix(scanner) else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            let idx = s.gstateStack.count - 1
            s.gstateStack[idx].ctm = m.concatenating(s.gstateStack[idx].ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Tr") { scanner, infoPtr in
            guard let infoPtr else { return }
            var mode: CGPDFInteger = 0
            guard CGPDFScannerPopInteger(scanner, &mode) else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            s.gstateStack[s.gstateStack.count - 1].textRenderMode = Int(mode)
        }
        CGPDFOperatorTableSetCallback(table, "BT") { _, infoPtr in
            guard let infoPtr else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            s.textMatrix = .identity
            s.textLineMatrix = .identity
        }
        CGPDFOperatorTableSetCallback(table, "Tm") { scanner, infoPtr in
            guard let infoPtr, let m = PDFScanDetector.popMatrix(scanner) else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            s.textMatrix = m
            s.textLineMatrix = m
        }
        CGPDFOperatorTableSetCallback(table, "Td") { scanner, infoPtr in
            guard let infoPtr else { return }
            var ty: CGPDFReal = 0, tx: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &ty), CGPDFScannerPopNumber(scanner, &tx) else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            s.textLineMatrix = CGAffineTransform(translationX: tx, y: ty).concatenating(s.textLineMatrix)
            s.textMatrix = s.textLineMatrix
        }
        CGPDFOperatorTableSetCallback(table, "TD") { scanner, infoPtr in
            guard let infoPtr else { return }
            var ty: CGPDFReal = 0, tx: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &ty), CGPDFScannerPopNumber(scanner, &tx) else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            s.textLineMatrix = CGAffineTransform(translationX: tx, y: ty).concatenating(s.textLineMatrix)
            s.textMatrix = s.textLineMatrix
        }

        let textDrawCB: CGPDFOperatorCallback = { _, infoPtr in
            guard let infoPtr else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            guard s.currentRenderMode != 3 else { return } // Ignore invisible OCR text layer
            s.visibleTextOps += 1
            let textCTM = s.textMatrix.concatenating(s.currentCTM)
            if let uv = s.toUVRect(CGRect(x: 0, y: -4, width: 24, height: 16), using: textCTM) {
                s.visibleVectorBoxes.append(uv)
            }
        }
        for op in ["Tj", "TJ", "'", "\""] {
            CGPDFOperatorTableSetCallback(table, op, textDrawCB)
        }

        CGPDFOperatorTableSetCallback(table, "m") { scanner, infoPtr in
            guard let infoPtr else { return }
            var y: CGPDFReal = 0, x: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &y), CGPDFScannerPopNumber(scanner, &x) else { return }
            Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue().recordPointInPath(x, y)
        }
        CGPDFOperatorTableSetCallback(table, "l") { scanner, infoPtr in
            guard let infoPtr else { return }
            var y: CGPDFReal = 0, x: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &y), CGPDFScannerPopNumber(scanner, &x) else { return }
            Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue().recordPointInPath(x, y)
        }
        CGPDFOperatorTableSetCallback(table, "re") { scanner, infoPtr in
            guard let infoPtr else { return }
            var h: CGPDFReal = 0, w: CGPDFReal = 0, y: CGPDFReal = 0, x: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &h), CGPDFScannerPopNumber(scanner, &w),
                  CGPDFScannerPopNumber(scanner, &y), CGPDFScannerPopNumber(scanner, &x) else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            let r = CGRect(x: x, y: y, width: w, height: h).standardized
            s.currentPathBounds = s.currentPathBounds.isNull ? r : s.currentPathBounds.union(r)
        }
        for op in ["c", "v", "y"] {
            CGPDFOperatorTableSetCallback(table, op) { scanner, infoPtr in
                guard let infoPtr else { return }
                var y3: CGPDFReal = 0, x3: CGPDFReal = 0
                guard CGPDFScannerPopNumber(scanner, &y3), CGPDFScannerPopNumber(scanner, &x3) else { return }
                Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue().recordPointInPath(x3, y3)
            }
        }
        let pathPaintCB: CGPDFOperatorCallback = { _, infoPtr in
            guard let infoPtr else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            if !s.currentPathBounds.isNull && (s.currentPathBounds.width > 0.1 || s.currentPathBounds.height > 0.1) {
                s.visiblePathOps += 1
                if let uv = s.toUVRect(s.currentPathBounds, using: s.currentCTM) {
                    s.visibleVectorBoxes.append(uv)
                }
            }
            s.currentPathBounds = .null
        }
        for op in ["S", "s", "f", "F", "f*", "B", "B*", "b", "b*"] {
            CGPDFOperatorTableSetCallback(table, op, pathPaintCB)
        }
        CGPDFOperatorTableSetCallback(table, "n") { _, infoPtr in
            guard let infoPtr else { return }
            Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue().currentPathBounds = .null
        }

        CGPDFOperatorTableSetCallback(table, "Do") { scanner, infoPtr in
            guard let infoPtr else { return }
            let s = Unmanaged<ScanState>.fromOpaque(infoPtr).takeUnretainedValue()
            var namePtr: UnsafePointer<Int8>?
            guard CGPDFScannerPopName(scanner, &namePtr),
                  let namePtr,
                  let xobjs = s.contextStack.last?.xobjects else {
                return
            }
            var xobjStream: CGPDFStreamRef?
            guard CGPDFDictionaryGetStream(xobjs, namePtr, &xobjStream),
                  let xobjStream,
                  let dict = CGPDFStreamGetDictionary(xobjStream) else {
                return
            }
            var subtypePtr: UnsafePointer<Int8>?
            guard CGPDFDictionaryGetName(dict, "Subtype", &subtypePtr), let subtypePtr else { return }
            let subtype = String(cString: subtypePtr)

            if subtype == "Image" {
                var w: CGPDFInteger = 0
                var h: CGPDFInteger = 0
                var bpc: CGPDFInteger = 8
                CGPDFDictionaryGetInteger(dict, "Width", &w)
                CGPDFDictionaryGetInteger(dict, "Height", &h)
                CGPDFDictionaryGetInteger(dict, "BitsPerComponent", &bpc)
                guard w > 0, h > 0 else { return }

                let ctm = s.currentCTM
                let unitX = hypot(ctm.a, ctm.b)
                let unitY = hypot(ctm.c, ctm.d)
                guard unitX >= 20, unitY >= 20 else { return }

                let dpiX = Double(w) / (Double(unitX) / 72.0)
                let dpiY = Double(h) / (Double(unitY) / 72.0)
                let effectiveDPI = min(dpiX, dpiY)

                if effectiveDPI < 420 || (bpc == 1 && effectiveDPI <= 650) {
                    if let uv = s.toUVRect(CGRect(x: 0, y: 0, width: 1, height: 1), using: ctm) {
                        s.imageHits.append(.init(
                            uvRect: uv,
                            areaFraction: Double(uv.width * uv.height),
                            bpc: Int(bpc),
                            dpi: effectiveDPI
                        ))
                    }
                }
            } else if subtype == "Form" {
                s.gstateStack.append(s.gstateStack.last ?? .init())
                var matrixArr: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(dict, "Matrix", &matrixArr),
                   let matrixArr,
                   CGPDFArrayGetCount(matrixArr) == 6 {
                    var vals = [CGPDFReal](repeating: 0, count: 6)
                    var ok = true
                    for i in 0..<6 {
                        if !CGPDFArrayGetNumber(matrixArr, i, &vals[i]) {
                            ok = false
                            break
                        }
                    }
                    if ok {
                        let m = CGAffineTransform(a: vals[0], b: vals[1], c: vals[2], d: vals[3], tx: vals[4], ty: vals[5])
                        let idx = s.gstateStack.count - 1
                        s.gstateStack[idx].ctm = m.concatenating(s.gstateStack[idx].ctm)
                    }
                }
                let ctx = s.contextStack.last!
                let formContent = CGPDFContentStreamCreateWithStream(xobjStream, dict, ctx.stream)
                PDFScanDetector.scanStream(
                    formContent,
                    resourcesDict: dict,
                    pageToDisplay: ctx.pageToDisplay,
                    displayRect: ctx.displayRect,
                    state: s
                )
                CGPDFContentStreamRelease(formContent)
                if s.gstateStack.count > 1 { s.gstateStack.removeLast() }
            }
        }

        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(state).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
    }

    private static func popMatrix(_ scanner: CGPDFScannerRef) -> CGAffineTransform? {
        var vals = [CGPDFReal](repeating: 0, count: 6)
        for i in stride(from: 5, through: 0, by: -1) {
            if !CGPDFScannerPopNumber(scanner, &vals[i]) { return nil }
        }
        return CGAffineTransform(a: vals[0], b: vals[1], c: vals[2], d: vals[3], tx: vals[4], ty: vals[5])
    }
}

nonisolated final class PDFScanUpscaler: @unchecked Sendable {
    static let shared = PDFScanUpscaler()

    private struct FlowParams {
        var stepRadius: Float
        var strength: Float
    }

    private let queue: MTLCommandQueue?
    private let device: MTLDevice?
    private let lock = NSLock()

    private let upsamplePipeline: MTLComputePipelineState?
    private let copyGrayToHalfPipeline: MTLComputePipelineState?
    private let blurScalarHPipeline: MTLComputePipelineState?
    private let blurScalarVPipeline: MTLComputePipelineState?
    private let structureTensorPipeline: MTLComputePipelineState?
    private let blurTensorHPipeline: MTLComputePipelineState?
    private let blurTensorVPipeline: MTLComputePipelineState?
    private let directionalSmoothPipeline: MTLComputePipelineState?
    private let edgeFinishPipeline: MTLComputePipelineState?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    inline float cubicWeight(float x) {
        float ax = abs(x);
        if (ax <= 1.0) return (1.5 * ax - 2.5) * ax * ax + 1.0;
        if (ax < 2.0) return ((-0.5 * ax + 2.5) * ax - 4.0) * ax + 2.0;
        return 0.0;
    }

    kernel void upsampleCatmullRom(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint dw = dst.get_width(), dh = dst.get_height();
        if (gid.x >= dw || gid.y >= dh) return;
        uint sw = src.get_width(), sh = src.get_height();

        float sx = (float(gid.x) + 0.5) * (float(sw) / float(dw)) - 0.5;
        float sy = (float(gid.y) + 0.5) * (float(sh) / float(dh)) - 0.5;
        int ix = int(floor(sx)), iy = int(floor(sy));
        float fx = sx - float(ix), fy = sy - float(iy);

        float sum = 0.0;
        for (int j = -1; j <= 2; ++j) {
            int cy = clamp(iy + j, 0, int(sh) - 1);
            float wy = cubicWeight(float(j) - fy);
            float rowSum = 0.0;
            for (int i = -1; i <= 2; ++i) {
                int cx = clamp(ix + i, 0, int(sw) - 1);
                rowSum += src.read(uint2(cx, cy)).r * cubicWeight(float(i) - fx);
            }
            sum += rowSum * wy;
        }
        dst.write(float4(clamp(sum, 0.0, 1.0), 0.0, 0.0, 1.0), gid);
    }

    kernel void copyGrayToHalf(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = dst.get_width(), h = dst.get_height();
        if (gid.x >= w || gid.y >= h) return;
        dst.write(float4(src.read(gid).r, 0.0, 0.0, 1.0), gid);
    }

    kernel void blurScalarH(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant int &radius [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = src.get_width(), h = src.get_height();
        if (gid.x >= w || gid.y >= h) return;
        int x = int(gid.x);
        float sum = 0.0;
        for (int d = -radius; d <= radius; ++d) {
            sum += src.read(uint2(clamp(x + d, 0, int(w) - 1), gid.y)).r;
        }
        dst.write(float4(sum / float(radius * 2 + 1), 0.0, 0.0, 1.0), gid);
    }

    kernel void blurScalarV(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant int &radius [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = src.get_width(), h = src.get_height();
        if (gid.x >= w || gid.y >= h) return;
        int y = int(gid.y);
        float sum = 0.0;
        for (int d = -radius; d <= radius; ++d) {
            sum += src.read(uint2(gid.x, clamp(y + d, 0, int(h) - 1))).r;
        }
        dst.write(float4(sum / float(radius * 2 + 1), 0.0, 0.0, 1.0), gid);
    }

    kernel void structureTensor(
        texture2d<float, access::read> img [[texture(0)]],
        texture2d<float, access::write> outTensor [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = img.get_width(), h = img.get_height();
        if (gid.x >= w || gid.y >= h) return;
        int x = int(gid.x), y = int(gid.y);
        int xm = max(x - 1, 0), xp = min(x + 1, int(w) - 1);
        int ym = max(y - 1, 0), yp = min(y + 1, int(h) - 1);

        float a00 = img.read(uint2(xm, ym)).r, a10 = img.read(uint2(x, ym)).r, a20 = img.read(uint2(xp, ym)).r;
        float a01 = img.read(uint2(xm, y )).r,                                   a21 = img.read(uint2(xp, y )).r;
        float a02 = img.read(uint2(xm, yp)).r, a12 = img.read(uint2(x, yp)).r, a22 = img.read(uint2(xp, yp)).r;

        float gx = (-a00 + a20 - 2.0 * a01 + 2.0 * a21 - a02 + a22) * 0.25;
        float gy = (-a00 - 2.0 * a10 - a20 + a02 + 2.0 * a12 + a22) * 0.25;
        outTensor.write(float4(gx * gx, gx * gy, gy * gy, 1.0), gid);
    }

    kernel void blurTensorH(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant int &radius [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = src.get_width(), h = src.get_height();
        if (gid.x >= w || gid.y >= h) return;
        int x = int(gid.x);
        float3 sum = float3(0.0);
        for (int d = -radius; d <= radius; ++d) {
            sum += src.read(uint2(clamp(x + d, 0, int(w) - 1), gid.y)).rgb;
        }
        dst.write(float4(sum / float(radius * 2 + 1), 1.0), gid);
    }

    kernel void blurTensorV(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant int &radius [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = src.get_width(), h = src.get_height();
        if (gid.x >= w || gid.y >= h) return;
        int y = int(gid.y);
        float3 sum = float3(0.0);
        for (int d = -radius; d <= radius; ++d) {
            sum += src.read(uint2(gid.x, clamp(y + d, 0, int(h) - 1))).rgb;
        }
        dst.write(float4(sum / float(radius * 2 + 1), 1.0), gid);
    }

    struct FlowParams {
        float stepRadius;
        float strength;
    };

    kernel void directionalSmooth(
        texture2d<float, access::sample> cur [[texture(0)]],
        texture2d<float, access::read> tensor [[texture(1)]],
        texture2d<float, access::write> dst [[texture(2)]],
        constant FlowParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = dst.get_width(), h = dst.get_height();
        if (gid.x >= w || gid.y >= h) return;
        constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);

        float3 j = tensor.read(gid).rgb;
        float a = j.x, b = j.y, c = j.z;
        float trace = a + c;
        float disc = sqrt((a - c) * (a - c) + 4.0 * b * b);
        float l1 = 0.5 * (trace + disc);
        float l2 = 0.5 * (trace - disc);
        float coh = l1 > 1e-5 ? pow(clamp((l1 - l2) / (l1 + l2 + 1e-5), 0.0, 1.0), 1.5) : 0.0;

        float2 t = float2(-b, a - l2);
        if (abs(t.x) + abs(t.y) < 1e-6) t = float2(l2 - c, b);
        float len = length(t);
        t = len > 1e-6 ? t / len : float2(1.0, 0.0);

        float2 pos = float2(gid) + 0.5;
        float center = cur.sample(s, pos).r;
        if (coh > 0.05) {
            float2 off1 = t * (p.stepRadius * 0.5);
            float2 off2 = t * p.stepRadius;
            float s1p = cur.sample(s, pos + off1).r;
            float s1m = cur.sample(s, pos - off1).r;
            float s2p = cur.sample(s, pos + off2).r;
            float s2m = cur.sample(s, pos - off2).r;
            float aligned = 0.24 * center + 0.22 * (s1p + s1m) + 0.16 * (s2p + s2m);
            float blended = mix(center, aligned, coh * p.strength);
            dst.write(float4(blended, 0.0, 0.0, 1.0), gid);
        } else {
            dst.write(float4(center, 0.0, 0.0, 1.0), gid);
        }
    }

    kernel void edgeFinish(
        texture2d<float, access::read> cur [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = dst.get_width(), h = dst.get_height();
        if (gid.x >= w || gid.y >= h) return;
        int x = int(gid.x), y = int(gid.y);
        float v = cur.read(gid).r;

        float lo = v, hi = v;
        for (int dy = -2; dy <= 2; dy += 2) {
            int cy = clamp(y + dy, 0, int(h) - 1);
            for (int dx = -2; dx <= 2; dx += 2) {
                float nv = cur.read(uint2(clamp(x + dx, 0, int(w) - 1), cy)).r;
                lo = min(lo, nv);
                hi = max(hi, nv);
            }
        }
        float contrast = hi - lo;
        float edgeFactor = clamp((contrast - 0.14) / 0.24, 0.0, 1.0);
        float crisp = smoothstep(0.38, 0.60, v);
        float res = mix(v, crisp, edgeFactor);
        dst.write(float4(res, 0.0, 0.0, 1.0), gid);
    }
    """

    private init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let q = dev.makeCommandQueue(),
              let lib = try? dev.makeLibrary(source: Self.shaderSource, options: nil) else {
            device = nil
            queue = nil
            upsamplePipeline = nil
            copyGrayToHalfPipeline = nil
            blurScalarHPipeline = nil
            blurScalarVPipeline = nil
            structureTensorPipeline = nil
            blurTensorHPipeline = nil
            blurTensorVPipeline = nil
            directionalSmoothPipeline = nil
            edgeFinishPipeline = nil
            return
        }

        func makePipe(_ name: String) -> MTLComputePipelineState? {
            guard let fn = lib.makeFunction(name: name) else { return nil }
            return try? dev.makeComputePipelineState(function: fn)
        }

        device = dev
        queue = q
        upsamplePipeline = makePipe("upsampleCatmullRom")
        copyGrayToHalfPipeline = makePipe("copyGrayToHalf")
        blurScalarHPipeline = makePipe("blurScalarH")
        blurScalarVPipeline = makePipe("blurScalarV")
        structureTensorPipeline = makePipe("structureTensor")
        blurTensorHPipeline = makePipe("blurTensorH")
        blurTensorVPipeline = makePipe("blurTensorV")
        directionalSmoothPipeline = makePipe("directionalSmooth")
        edgeFinishPipeline = makePipe("edgeFinish")
    }

    func upscaleInkMask(
        bytes: [UInt8],
        srcWidth: Int,
        srcHeight: Int,
        dstWidth: Int,
        dstHeight: Int
    ) -> [UInt8]? {
        let scaleRatio = max(Float(dstWidth) / max(Float(srcWidth), 1), Float(dstHeight) / max(Float(srcHeight), 1))
        guard scaleRatio > 1.05 else { return nil }
        return runPipeline(
            bytes: bytes,
            srcWidth: srcWidth,
            srcHeight: srcHeight,
            dstWidth: dstWidth,
            dstHeight: dstHeight,
            scaleRatio: scaleRatio,
            upsampleFromSource: true
        )
    }

    func polishInkMaskAtCurrentScale(
        bytes: [UInt8],
        width: Int,
        height: Int,
        effectiveScale: Float
    ) -> [UInt8]? {
        guard effectiveScale > 1.08 else { return nil }
        return runPipeline(
            bytes: bytes,
            srcWidth: width,
            srcHeight: height,
            dstWidth: width,
            dstHeight: height,
            scaleRatio: effectiveScale,
            upsampleFromSource: false
        )
    }

    private func runPipeline(
        bytes: [UInt8],
        srcWidth: Int,
        srcHeight: Int,
        dstWidth: Int,
        dstHeight: Int,
        scaleRatio: Float,
        upsampleFromSource: Bool
    ) -> [UInt8]? {
        guard srcWidth > 1, srcHeight > 1, dstWidth > 1, dstHeight > 1,
              bytes.count >= srcWidth * srcHeight,
              let device, let queue,
              let pUp = upsamplePipeline,
              let pCopy = copyGrayToHalfPipeline,
              let pSH = blurScalarHPipeline,
              let pSV = blurScalarVPipeline,
              let pTen = structureTensorPipeline,
              let pBH = blurTensorHPipeline,
              let pBV = blurTensorVPipeline,
              let pFlow = directionalSmoothPipeline,
              let pFin = edgeFinishPipeline else {
            return nil
        }

        return lock.withLock {
            func makeTex(_ w: Int, _ h: Int, _ fmt: MTLPixelFormat, usage: MTLTextureUsage) -> MTLTexture? {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
                d.usage = usage
                d.storageMode = .shared
                return device.makeTexture(descriptor: d)
            }

            guard let srcT = makeTex(srcWidth, srcHeight, .r8Unorm, usage: [.shaderRead]),
                  let ping = makeTex(dstWidth, dstHeight, .r16Float, usage: [.shaderRead, .shaderWrite]),
                  let pong = makeTex(dstWidth, dstHeight, .r16Float, usage: [.shaderRead, .shaderWrite]),
                  let preA = makeTex(dstWidth, dstHeight, .r16Float, usage: [.shaderRead, .shaderWrite]),
                  let preB = makeTex(dstWidth, dstHeight, .r16Float, usage: [.shaderRead, .shaderWrite]),
                  let tenA = makeTex(dstWidth, dstHeight, .rgba16Float, usage: [.shaderRead, .shaderWrite]),
                  let tenB = makeTex(dstWidth, dstHeight, .rgba16Float, usage: [.shaderRead, .shaderWrite]),
                  let outT = makeTex(dstWidth, dstHeight, .r8Unorm, usage: [.shaderWrite]) else {
                return nil
            }

            bytes.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    srcT.replace(
                        region: MTLRegionMake2D(0, 0, srcWidth, srcHeight),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: srcWidth
                    )
                }
            }

            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else {
                return nil
            }

            let tg = MTLSize(width: 16, height: 16, depth: 1)
            let grid = MTLSize(width: (dstWidth + 15) / 16, height: (dstHeight + 15) / 16, depth: 1)

            enc.setComputePipelineState(upsampleFromSource ? pUp : pCopy)
            enc.setTexture(srcT, index: 0)
            enc.setTexture(ping, index: 1)
            enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)

            var preR = Int32(max(1, min(4, Int((scaleRatio * 0.55).rounded()))))
            var blurR = Int32(max(2, min(8, Int((scaleRatio * 1.65).rounded()))))

            enc.setComputePipelineState(pSH)
            enc.setTexture(ping, index: 0)
            enc.setTexture(preA, index: 1)
            enc.setBytes(&preR, length: 4, index: 0)
            enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)

            enc.setComputePipelineState(pSV)
            enc.setTexture(preA, index: 0)
            enc.setTexture(preB, index: 1)
            enc.setBytes(&preR, length: 4, index: 0)
            enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)

            enc.setComputePipelineState(pTen)
            enc.setTexture(preB, index: 0)
            enc.setTexture(tenA, index: 1)
            enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)

            enc.setComputePipelineState(pBH)
            enc.setTexture(tenA, index: 0)
            enc.setTexture(tenB, index: 1)
            enc.setBytes(&blurR, length: 4, index: 0)
            enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)

            enc.setComputePipelineState(pBV)
            enc.setTexture(tenB, index: 0)
            enc.setTexture(tenA, index: 1)
            enc.setBytes(&blurR, length: 4, index: 0)
            enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)

            let baseStep = max(1.5, min(6.5, scaleRatio * 1.65))
            let passes: [(Float, Float)] = [
                (baseStep, 0.92),
                (baseStep * 0.9, 0.92),
                (baseStep * 0.75, 0.90),
                (baseStep * 0.6, 0.88),
                (baseStep * 0.45, 0.85)
            ]
            var readT = ping
            var writeT = pong
            for (stepRadius, strength) in passes {
                var fp = FlowParams(stepRadius: stepRadius, strength: strength)
                enc.setComputePipelineState(pFlow)
                enc.setTexture(readT, index: 0)
                enc.setTexture(tenA, index: 1)
                enc.setTexture(writeT, index: 2)
                enc.setBytes(&fp, length: MemoryLayout<FlowParams>.stride, index: 0)
                enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
                swap(&readT, &writeT)
            }

            enc.setComputePipelineState(pFin)
            enc.setTexture(readT, index: 0)
            enc.setTexture(outT, index: 1)
            enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)

            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()

            guard cb.status == .completed else { return nil }
            var output = [UInt8](repeating: 0, count: dstWidth * dstHeight)
            output.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress {
                    outT.getBytes(
                        base,
                        bytesPerRow: dstWidth,
                        from: MTLRegionMake2D(0, 0, dstWidth, dstHeight),
                        mipmapLevel: 0
                    )
                }
            }
            return output
        }
    }
}
