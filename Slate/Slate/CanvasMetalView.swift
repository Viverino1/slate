import Metal
import MetalKit
import PDFKit
import UIKit
import simd

struct CanvasSelectionTransform {
    let origin: CGPoint
    let scale: CGFloat
    let offset: CGPoint

    static let identity = CanvasSelectionTransform(origin: .zero, scale: 1, offset: .zero)
}

struct CanvasMetalFrame {
    let session: CanvasSession
    let grid: SpatialGrid
    let camera: CGPoint
    let zoom: CGFloat
    let dark: Bool
    let hiddenStrokeIDs: Set<UUID>
    let hiddenPageIDs: Set<UUID>
    let overriddenPages: [UUID: CanvasPDFPage]
    let floatingCutoutPages: [CanvasPDFPage]
    let selectedStrokeIDs: Set<UUID>
    let selectedPageIDs: Set<UUID>
    let selectionTransform: CanvasSelectionTransform?
    let draft: StrokeDraft?
}

private struct CanvasUniforms {
    var camera: SIMD2<Float>
    var viewSize: SIMD2<Float>
    var zoom: Float
    var displayScale: Float
    var transformOrigin: SIMD2<Float>
    var transformScale: Float
    var _pad0: Float = 0
    var transformOffset: SIMD2<Float>
}

private struct GridUniforms {
    var bgColor: SIMD4<Float>
    var dotColor: SIMD4<Float>
    var gridSpacing: Float
    var dotDiameter: Float
    var showDots: Float
    var _pad0: Float = 0
}

private struct PDFUniforms {
    var pageOriginAndSize: SIMD4<Float>
    var bgColor: SIMD4<Float>
    var inkColor: SIMD4<Float>
    var borderColor: SIMD4<Float>
    var detailUVRect: SIMD4<Float>
    var detailTexSize: SIMD2<Float>
    var quarterTurns: UInt32
    var _pad0: UInt32 = 0
}

private struct PenMetalVertex {
    var position: SIMD2<Float>
    var colorIndex: UInt32
    var _pad: UInt32 = 0
}

private struct PenPalette {
    var color0: SIMD4<Float>
    var color1: SIMD4<Float>
    var color2: SIMD4<Float>
}

private extension InkColor {
    var metalIndex: UInt32 {
        switch self {
        case .adaptive: 0
        case .red: 1
        case .blue: 2
        }
    }
}

private struct HighlighterKey: Hashable {
    let instanceID: ObjectIdentifier
    let lod: Int
}

private struct PenChunkBuffer {
    let buffer: MTLBuffer
    let vertexCount: Int
}

private struct HighlightBuffer {
    let buffer: MTLBuffer
    let vertexCount: Int
}

private final class PenBatch {
    var strokes: [InkStroke] = []
    var bounds: CGRect = .null
    var strokeIDs: Set<UUID> = []
    var buffersByLOD: [Int: PenChunkBuffer] = [:]

    func append(_ stroke: InkStroke) {
        strokes.append(stroke)
        bounds = bounds.union(stroke.bounds)
        strokeIDs.insert(stroke.id)
        buffersByLOD.removeAll(keepingCapacity: true)
    }

    func canAccept(_ stroke: InkStroke) -> Bool {
        guard strokes.count < 128 else { return false }
        let nextBounds = bounds.union(stroke.bounds)
        return nextBounds.width <= 2048 && nextBounds.height <= 2048
    }
}

final class CanvasMetalView: MTKView, MTKViewDelegate {
    private static let gridSpacing: CGFloat = 28
    private static let gridDotDiameter: CGFloat = 1.6

    private let commandQueue: MTLCommandQueue
    private let gridPipeline: MTLRenderPipelineState
    private let stencilClearPipeline: MTLRenderPipelineState
    private let pdfPipeline: MTLRenderPipelineState
    private let pdfCutoutPipeline: MTLRenderPipelineState
    private let highlighterMultiplyPipeline: MTLRenderPipelineState
    private let highlighterScreenPipeline: MTLRenderPipelineState
    private let penPipeline: MTLRenderPipelineState

    private let noStencilState: MTLDepthStencilState
    private let stencilGuardState: MTLDepthStencilState
    private let stencilClearState: MTLDepthStencilState

    private let textureCache: PDFTextureCache
    private let detailTileCache: PDFDetailTileCache
    private var prewarmedRevision = -1

    private var syncedRevision = -1
    private var syncedHiddenStrokes: Set<UUID> = []
    private var indexedPenStrokes: [InkStroke] = []
    private var penBatches: [PenBatch] = []
    private var highlightBuffers: [HighlighterKey: HighlightBuffer] = [:]
    private var stagingBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var stagingRingIndex = 0
    private var stagingCursor = 0

    var frameProvider: (() -> CanvasMetalFrame?)?

    init?(frame: CGRect, metalDevice: MTLDevice) {
        guard let queue = metalDevice.makeCommandQueue(),
              let library = try? metalDevice.makeLibrary(source: Self.shaderSource, options: nil) else {
            return nil
        }
        let device = metalDevice
        self.commandQueue = queue
        self.textureCache = PDFTextureCache(device: device, commandQueue: queue)
        self.detailTileCache = PDFDetailTileCache(device: device)

        let preferredSamples = device.supportsTextureSampleCount(4) ? 4 : 1

        guard let fsVert = library.makeFunction(name: "fullscreenVertex"),
              let gridFrag = library.makeFunction(name: "gridFragment"),
              let clearFrag = library.makeFunction(name: "stencilClearFragment"),
              let pdfVert = library.makeFunction(name: "pdfVertex"),
              let pdfFrag = library.makeFunction(name: "pdfFragment"),
              let pdfCutoutFrag = library.makeFunction(name: "pdfCutoutFragment"),
              let strokeVert = library.makeFunction(name: "strokeVertex"),
              let penVert = library.makeFunction(name: "penVertex"),
              let penFrag = library.makeFunction(name: "penFragment"),
              let hlMulFrag = library.makeFunction(name: "highlighterMultiplyFragment"),
              let hlScrFrag = library.makeFunction(name: "highlighterScreenFragment") else {
            return nil
        }

        do {
            let gridDesc = Self.makePipelineDescriptor(
                vertex: fsVert,
                fragment: gridFrag,
                sampleCount: preferredSamples
            )
            self.gridPipeline = try device.makeRenderPipelineState(descriptor: gridDesc)

            let clearDesc = Self.makePipelineDescriptor(
                vertex: fsVert,
                fragment: clearFrag,
                sampleCount: preferredSamples
            )
            clearDesc.colorAttachments[0].writeMask = []
            self.stencilClearPipeline = try device.makeRenderPipelineState(descriptor: clearDesc)

            let pdfDesc = Self.makePipelineDescriptor(
                vertex: pdfVert,
                fragment: pdfFrag,
                sampleCount: preferredSamples
            )
            self.pdfPipeline = try device.makeRenderPipelineState(descriptor: pdfDesc)

            let cutoutDesc = Self.makePipelineDescriptor(
                vertex: pdfVert,
                fragment: pdfCutoutFrag,
                sampleCount: preferredSamples
            )
            if let attachment = cutoutDesc.colorAttachments[0] {
                attachment.isBlendingEnabled = true
                attachment.rgbBlendOperation = .add
                attachment.sourceRGBBlendFactor = .one
                attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
                attachment.alphaBlendOperation = .add
                attachment.sourceAlphaBlendFactor = .one
                attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            self.pdfCutoutPipeline = try device.makeRenderPipelineState(descriptor: cutoutDesc)

            let penDesc = Self.makePipelineDescriptor(
                vertex: penVert,
                fragment: penFrag,
                sampleCount: preferredSamples
            )
            self.penPipeline = try device.makeRenderPipelineState(descriptor: penDesc)

            let mulDesc = Self.makePipelineDescriptor(
                vertex: strokeVert,
                fragment: hlMulFrag,
                sampleCount: preferredSamples
            )
            if let attachment = mulDesc.colorAttachments[0] {
                attachment.isBlendingEnabled = true
                attachment.rgbBlendOperation = .add
                attachment.sourceRGBBlendFactor = .zero
                attachment.destinationRGBBlendFactor = .sourceColor
                attachment.alphaBlendOperation = .add
                attachment.sourceAlphaBlendFactor = .zero
                attachment.destinationAlphaBlendFactor = .one
            }
            self.highlighterMultiplyPipeline = try device.makeRenderPipelineState(descriptor: mulDesc)

            let scrDesc = Self.makePipelineDescriptor(
                vertex: strokeVert,
                fragment: hlScrFrag,
                sampleCount: preferredSamples
            )
            if let attachment = scrDesc.colorAttachments[0] {
                attachment.isBlendingEnabled = true
                attachment.rgbBlendOperation = .add
                attachment.sourceRGBBlendFactor = .one
                attachment.destinationRGBBlendFactor = .oneMinusSourceColor
                attachment.alphaBlendOperation = .add
                attachment.sourceAlphaBlendFactor = .zero
                attachment.destinationAlphaBlendFactor = .one
            }
            self.highlighterScreenPipeline = try device.makeRenderPipelineState(descriptor: scrDesc)

            let noStencil = MTLDepthStencilDescriptor()
            noStencil.isDepthWriteEnabled = false
            noStencil.depthCompareFunction = .always

            let guardDesc = MTLDepthStencilDescriptor()
            guardDesc.isDepthWriteEnabled = false
            guardDesc.depthCompareFunction = .always
            let guardStencil = MTLStencilDescriptor()
            guardStencil.stencilCompareFunction = .notEqual
            guardStencil.stencilFailureOperation = .keep
            guardStencil.depthFailureOperation = .keep
            guardStencil.depthStencilPassOperation = .replace
            guardDesc.frontFaceStencil = guardStencil
            guardDesc.backFaceStencil = guardStencil

            let zeroDesc = MTLDepthStencilDescriptor()
            zeroDesc.isDepthWriteEnabled = false
            zeroDesc.depthCompareFunction = .always
            let zeroStencil = MTLStencilDescriptor()
            zeroStencil.stencilCompareFunction = .always
            zeroStencil.stencilFailureOperation = .zero
            zeroStencil.depthFailureOperation = .zero
            zeroStencil.depthStencilPassOperation = .zero
            zeroDesc.frontFaceStencil = zeroStencil
            zeroDesc.backFaceStencil = zeroStencil

            guard let s0 = device.makeDepthStencilState(descriptor: noStencil),
                  let s1 = device.makeDepthStencilState(descriptor: guardDesc),
                  let s2 = device.makeDepthStencilState(descriptor: zeroDesc) else {
                return nil
            }
            self.noStencilState = s0
            self.stencilGuardState = s1
            self.stencilClearState = s2
        } catch {
            return nil
        }

        super.init(frame: frame, device: device)
        isOpaque = true
        colorPixelFormat = .bgra8Unorm
        depthStencilPixelFormat = .stencil8
        sampleCount = preferredSamples
        clearStencil = 0
        framebufferOnly = true
        isPaused = true
        enableSetNeedsDisplay = true
        isUserInteractionEnabled = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        delegate = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("Use init(frame:)")
    }

    private static func makePipelineDescriptor(
        vertex: MTLFunction,
        fragment: MTLFunction,
        sampleCount: Int
    ) -> MTLRenderPipelineDescriptor {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.rasterSampleCount = sampleCount
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.depthAttachmentPixelFormat = .invalid
        descriptor.stencilAttachmentPixelFormat = .stencil8
        return descriptor
    }

    func applyLivePDFErase(patch: PDFImporter.LivePDFErasePatch, pageBytesProvider: () -> [UInt8]) {
        textureCache.applyLiveErase(patch: patch, pageBytesProvider: pageBytesProvider)
        detailTileCache.patchLiveErase(cutout: patch.cutout, for: patch.pageID)
    }

    func commitLivePDFErase(for page: CanvasPDFPage, bytes: [UInt8], width: Int, height: Int) {
        textureCache.commitLiveErase(for: page, bytes: bytes, width: width, height: height)
        detailTileCache.commitLiveErase(for: page.id, committedCutoutCount: page.erasedCutouts.count)
    }

    func clearLivePDFErases(cancellingPageIDs: Set<UUID> = []) {
        textureCache.clearLiveErases()
        detailTileCache.clearLiveErases(cancellingPageIDs: cancellingPageIDs)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        setNeedsDisplay()
    }

    func draw(in view: MTKView) {
        guard let frame = frameProvider?(),
              bounds.width > 0, bounds.height > 0,
              let renderPass = currentRenderPassDescriptor,
              let drawable = currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
            return
        }

        syncCaches(with: frame)
        stagingRingIndex = (stagingRingIndex + 1) % 3
        stagingCursor = 0

        let scale = Float(max(contentScaleFactor, 1))
        let visible = CGRect(
            origin: frame.camera,
            size: CGSize(width: bounds.width / frame.zoom, height: bounds.height / frame.zoom)
        )

        var baseUniforms = makeUniforms(frame: frame, scale: scale, transform: .identity)
        drawGrid(encoder: encoder, uniforms: &baseUniforms, frame: frame)

        // 1. Static PDF pages
        drawPDFPages(
            encoder: encoder,
            uniforms: &baseUniforms,
            pages: frame.session.pdfPages,
            pdfDocuments: frame.session.pdfDocuments,
            grid: frame.grid,
            visible: visible,
            zoom: frame.zoom,
            displayScale: CGFloat(scale),
            hiddenPageIDs: frame.hiddenPageIDs,
            overriddenPages: frame.overriddenPages,
            dark: frame.dark
        )

        // 2. Static highlighters (stenciled per stroke, blended against background + PDFs)
        var stencilTag: UInt32 = 1
        let visibleStrokeIndices = frame.grid.strokeIndices(in: visible)
        drawHighlighters(
            encoder: encoder,
            uniforms: &baseUniforms,
            frame: frame,
            visible: visible,
            strokeIndices: visibleStrokeIndices,
            stencilTag: &stencilTag
        )

        // Live highlighter draft renders beneath static pen ink so writing over highlights stays crisp.
        if let draft = frame.draft, let hlColor = draft.highlighterColor {
            drawLiveDraftHighlighter(
                encoder: encoder,
                uniforms: &baseUniforms,
                draft: draft,
                color: hlColor,
                dark: frame.dark,
                stencilTag: &stencilTag
            )
        }

        // 3. Static pen ink (chunked by spatial cell + color + LOD)
        drawStaticPenInk(
            encoder: encoder,
            uniforms: &baseUniforms,
            frame: frame,
            visible: visible
        )

        // 4. Live pen draft
        if let draft = frame.draft, !draft.isHighlighter {
            drawLiveDraftPen(encoder: encoder, uniforms: &baseUniforms, draft: draft, dark: frame.dark)
        }

        // 5. Moving / resizing selection overlay items
        if let selectionTransform = frame.selectionTransform {
            drawTransformingSelection(
                encoder: encoder,
                frame: frame,
                visible: visible,
                scale: scale,
                transform: selectionTransform,
                stencilTag: &stencilTag
            )
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func syncCaches(with frame: CanvasMetalFrame) {
        let session = frame.session
        if session.revision != prewarmedRevision {
            prewarmedRevision = session.revision
            let pagePayloads = session.pdfPages.map { (ObjectIdentifier($0.storage), $0.pngData) }
            let validKeys = Set(pagePayloads.map(\.0))
            textureCache.pruneUnused(keeping: validKeys)
            textureCache.prewarm(pages: pagePayloads)
        }

        let revisionChanged = session.revision != syncedRevision
        let hiddenChanged = frame.hiddenStrokeIDs != syncedHiddenStrokes

        if revisionChanged {
            let activeInstances = Set(session.strokes.lazy.filter(\.isHighlighter).map { ObjectIdentifier($0) })
            highlightBuffers = highlightBuffers.filter { activeInstances.contains($0.key.instanceID) }
            syncPenBatches(from: session.strokes)
            syncedRevision = session.revision
        }

        if hiddenChanged {
            let delta = frame.hiddenStrokeIDs.symmetricDifference(syncedHiddenStrokes)
            if !delta.isEmpty {
                for batch in penBatches where !batch.strokeIDs.isDisjoint(with: delta) {
                    batch.buffersByLOD.removeAll(keepingCapacity: true)
                }
            }
            syncedHiddenStrokes = frame.hiddenStrokeIDs
        }
    }

    private func syncPenBatches(from allStrokes: [InkStroke]) {
        let newPenStrokes = allStrokes.filter { !$0.isHighlighter }
        if newPenStrokes.count >= indexedPenStrokes.count,
           zip(indexedPenStrokes, newPenStrokes).allSatisfy({ $0 === $1 }) {
            for stroke in newPenStrokes[indexedPenStrokes.count...] {
                appendStrokeToBatches(stroke)
            }
            indexedPenStrokes = newPenStrokes
            return
        }

        let oldBatches = penBatches
        var signatureMap: [ObjectIdentifier: PenBatch] = [:]
        for batch in oldBatches {
            if let first = batch.strokes.first {
                signatureMap[ObjectIdentifier(first)] = batch
            }
        }

        penBatches.removeAll(keepingCapacity: true)
        for stroke in newPenStrokes {
            appendStrokeToBatches(stroke)
        }
        for batch in penBatches {
            if let first = batch.strokes.first,
               let prior = signatureMap[ObjectIdentifier(first)],
               prior.strokes.count == batch.strokes.count,
               zip(prior.strokes, batch.strokes).allSatisfy({ $0 === $1 }) {
                batch.buffersByLOD = prior.buffersByLOD
            }
        }
        indexedPenStrokes = newPenStrokes
    }

    private func appendStrokeToBatches(_ stroke: InkStroke) {
        if let last = penBatches.last, last.canAccept(stroke) {
            last.append(stroke)
        } else {
            let batch = PenBatch()
            batch.append(stroke)
            penBatches.append(batch)
        }
    }

    private func drawGrid(encoder: MTLRenderCommandEncoder, uniforms: inout CanvasUniforms, frame: CanvasMetalFrame) {
        let bg = Self.srgbColor(Self.canvasBackgroundColor(dark: frame.dark))
        let screenSpacing = Self.gridSpacing * frame.zoom
        let fadeStart: CGFloat = 7
        let fadeEnd: CGFloat = 3.5
        let showDots: Float = screenSpacing > fadeEnd ? 1 : 0
        let alpha = min(1, max(0, (screenSpacing - fadeEnd) / (fadeStart - fadeEnd)))
        let dotUIColor = frame.dark
            ? UIColor(white: 0.23, alpha: alpha)
            : UIColor(red: 0.84, green: 0.83, blue: 0.80, alpha: alpha)
        var gridUniforms = GridUniforms(
            bgColor: bg,
            dotColor: Self.srgbColor(dotUIColor),
            gridSpacing: Float(Self.gridSpacing),
            dotDiameter: Float(Self.gridDotDiameter),
            showDots: showDots
        )

        encoder.setRenderPipelineState(gridPipeline)
        encoder.setDepthStencilState(noStencilState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&gridUniforms, length: MemoryLayout<GridUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    private func drawPDFPages(
        encoder: MTLRenderCommandEncoder,
        uniforms: inout CanvasUniforms,
        pages: [CanvasPDFPage],
        pdfDocuments: [UUID: Data],
        grid: SpatialGrid,
        visible: CGRect,
        zoom: CGFloat,
        displayScale: CGFloat,
        hiddenPageIDs: Set<UUID>,
        overriddenPages: [UUID: CanvasPDFPage],
        dark: Bool
    ) {
        guard !pages.isEmpty else { return }
        let pageIndices = grid.pageIndices(in: visible)
        guard !pageIndices.isEmpty else { return }

        let bg = Self.srgbColor(Self.canvasBackgroundColor(dark: dark))
        let palette = (
            adaptive: Self.srgbColor(InkColor.adaptive.uiColor(dark: dark)),
            red: Self.srgbColor(InkColor.red.uiColor(dark: dark)),
            blue: Self.srgbColor(InkColor.blue.uiColor(dark: dark))
        )
        let border = Self.srgbColor(dark ? UIColor(white: 1, alpha: 0.16) : UIColor(white: 0, alpha: 0.14))

        var visibleBase: [CanvasPDFPage] = []
        var visibleCutouts: [CanvasPDFPage] = []
        for index in pageIndices {
            let rawPage = pages[index]
            let page = overriddenPages[rawPage.id] ?? rawPage
            guard !hiddenPageIDs.contains(page.id), page.frame.intersects(visible) else { continue }
            if page.isCutout {
                visibleCutouts.append(page)
            } else {
                visibleBase.append(page)
            }
        }

        drawPDFPageList(
            visibleBase,
            pipeline: pdfPipeline,
            encoder: encoder,
            uniforms: &uniforms,
            bg: bg,
            inkPalette: palette,
            border: border,
            pdfDocuments: pdfDocuments,
            visibleWorld: visible,
            zoom: zoom,
            displayScale: displayScale,
            allowDetailTiles: true
        )
        drawPDFPageList(
            visibleCutouts,
            pipeline: pdfCutoutPipeline,
            encoder: encoder,
            uniforms: &uniforms,
            bg: bg,
            inkPalette: palette,
            border: border,
            pdfDocuments: pdfDocuments,
            visibleWorld: visible,
            zoom: zoom,
            displayScale: displayScale,
            allowDetailTiles: true
        )
    }

    private func drawPDFPageList(
        _ list: [CanvasPDFPage],
        pipeline: MTLRenderPipelineState,
        encoder: MTLRenderCommandEncoder,
        uniforms: inout CanvasUniforms,
        bg: SIMD4<Float>,
        inkPalette: (adaptive: SIMD4<Float>, red: SIMD4<Float>, blue: SIMD4<Float>),
        border: SIMD4<Float>,
        pdfDocuments: [UUID: Data] = [:],
        visibleWorld: CGRect = .null,
        zoom: CGFloat = 1,
        displayScale: CGFloat = 2,
        allowDetailTiles: Bool = false
    ) {
        guard !list.isEmpty else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(noStencilState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 0)

        for page in list {
            let ink = switch page.color {
            case .adaptive: inkPalette.adaptive
            case .red: inkPalette.red
            case .blue: inkPalette.blue
            }
            let tex = textureCache.texture(for: page)
            let detail: (texture: MTLTexture, uvRect: CGRect)? = allowDetailTiles
                ? detailTileCache.detailTile(
                    for: page,
                    visibleWorldRect: visibleWorld,
                    zoom: zoom,
                    displayScale: displayScale,
                    baseTexSize: (tex.width, tex.height),
                    silhouetteMaskData: page.isCutout ? page.pngData : nil,
                    pdfDocuments: pdfDocuments
                ) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.setNeedsDisplay()
                    }
                }
                : nil

            let uvRect = detail?.uvRect ?? .zero
            let detailTex = detail?.texture ?? textureCache.fallback
            var pdfUniforms = PDFUniforms(
                pageOriginAndSize: SIMD4<Float>(
                    Float(page.frame.minX),
                    Float(page.frame.minY),
                    Float(page.frame.width),
                    Float(page.frame.height)
                ),
                bgColor: bg,
                inkColor: ink,
                borderColor: border,
                detailUVRect: SIMD4<Float>(
                    Float(uvRect.minX),
                    Float(uvRect.minY),
                    Float(uvRect.width),
                    Float(uvRect.height)
                ),
                detailTexSize: SIMD2<Float>(Float(detailTex.width), Float(detailTex.height)),
                quarterTurns: UInt32(page.rotation & 3)
            )
            encoder.setVertexBytes(&pdfUniforms, length: MemoryLayout<PDFUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&pdfUniforms, length: MemoryLayout<PDFUniforms>.stride, index: 1)
            encoder.setFragmentTexture(tex, index: 0)
            encoder.setFragmentTexture(detailTex, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }

    private func drawHighlighters(
        encoder: MTLRenderCommandEncoder,
        uniforms: inout CanvasUniforms,
        frame: CanvasMetalFrame,
        visible: CGRect,
        strokeIndices: [Int],
        stencilTag: inout UInt32
    ) {
        guard !strokeIndices.isEmpty else { return }
        let pipeline = frame.dark ? highlighterScreenPipeline : highlighterMultiplyPipeline
        var didSetPipeline = false

        for index in strokeIndices {
            let stroke = frame.session.strokes[index]
            guard stroke.isHighlighter,
                  let hlColor = stroke.highlighterColor,
                  !frame.hiddenStrokeIDs.contains(stroke.id),
                  stroke.bounds.intersects(visible),
                  let mesh = bufferForHighlighter(stroke, zoom: frame.zoom),
                  mesh.vertexCount >= 3 else {
                continue
            }

            if stencilTag >= 255 {
                resetStencil(encoder: encoder)
                stencilTag = 1
                didSetPipeline = false
            }

            if !didSetPipeline {
                encoder.setRenderPipelineState(pipeline)
                encoder.setDepthStencilState(stencilGuardState)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 1)
                didSetPipeline = true
            }

            var color = Self.srgbColor(hlColor.uiColor(dark: frame.dark))
            encoder.setStencilReferenceValue(stencilTag)
            encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
            encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertexCount)
            stencilTag += 1
        }
    }

    private func drawStaticPenInk(
        encoder: MTLRenderCommandEncoder,
        uniforms: inout CanvasUniforms,
        frame: CanvasMetalFrame,
        visible: CGRect
    ) {
        guard !penBatches.isEmpty else { return }
        let lod = frame.zoom >= 0.42 ? 0 : (frame.zoom >= 0.16 ? 1 : 2)
        var palette = Self.penPalette(dark: frame.dark)
        encoder.setRenderPipelineState(penPipeline)
        encoder.setDepthStencilState(noStencilState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&palette, length: MemoryLayout<PenPalette>.stride, index: 0)

        for batch in penBatches where batch.bounds.intersects(visible) {
            guard let chunk = buffer(for: batch, lod: lod, hiddenIDs: frame.hiddenStrokeIDs),
                  chunk.vertexCount >= 3 else {
                continue
            }
            encoder.setVertexBuffer(chunk.buffer, offset: 0, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: chunk.vertexCount)
        }
    }

    private func drawLiveDraftHighlighter(
        encoder: MTLRenderCommandEncoder,
        uniforms: inout CanvasUniforms,
        draft: StrokeDraft,
        color hlColor: HighlighterColor,
        dark: Bool,
        stencilTag: inout UInt32
    ) {
        drawDynamicHighlighter(
            encoder: encoder,
            uniforms: &uniforms,
            vertices: draft.currentMetalVertices(),
            color: hlColor,
            dark: dark,
            stencilTag: &stencilTag
        )
    }

    private func drawDynamicHighlighter(
        encoder: MTLRenderCommandEncoder,
        uniforms: inout CanvasUniforms,
        vertices: [SIMD2<Float>],
        color hlColor: HighlighterColor,
        dark: Bool,
        stencilTag: inout UInt32
    ) {
        guard vertices.count >= 3 else { return }
        if stencilTag >= 255 {
            resetStencil(encoder: encoder)
            stencilTag = 1
        }
        guard let upload = uploadDynamicVertices(vertices) else { return }
        encoder.setRenderPipelineState(dark ? highlighterScreenPipeline : highlighterMultiplyPipeline)
        encoder.setDepthStencilState(stencilGuardState)
        encoder.setStencilReferenceValue(stencilTag)
        encoder.setVertexBuffer(upload.buffer, offset: upload.offset, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 1)
        var colorVec = Self.srgbColor(hlColor.uiColor(dark: dark))
        encoder.setFragmentBytes(&colorVec, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
        stencilTag += 1
    }

    private func drawLiveDraftPen(
        encoder: MTLRenderCommandEncoder,
        uniforms: inout CanvasUniforms,
        draft: StrokeDraft,
        dark: Bool
    ) {
        let rawVertices = draft.currentMetalVertices()
        let colorIndex = draft.color.metalIndex
        let vertices = rawVertices.map { PenMetalVertex(position: $0, colorIndex: colorIndex) }
        guard vertices.count >= 3, let upload = uploadDynamicVertices(vertices) else { return }
        var palette = Self.penPalette(dark: dark)
        encoder.setRenderPipelineState(penPipeline)
        encoder.setDepthStencilState(noStencilState)
        encoder.setVertexBuffer(upload.buffer, offset: upload.offset, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&palette, length: MemoryLayout<PenPalette>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
    }

    private func drawTransformingSelection(
        encoder: MTLRenderCommandEncoder,
        frame: CanvasMetalFrame,
        visible: CGRect,
        scale: Float,
        transform: CanvasSelectionTransform,
        stencilTag: inout UInt32
    ) {
        var selUniforms = makeUniforms(frame: frame, scale: scale, transform: transform)
        let effectiveZoom = frame.zoom * transform.scale

        if !frame.selectedPageIDs.isEmpty || !frame.floatingCutoutPages.isEmpty {
            let bg = Self.srgbColor(Self.canvasBackgroundColor(dark: frame.dark))
            let palette = (
                adaptive: Self.srgbColor(InkColor.adaptive.uiColor(dark: frame.dark)),
                red: Self.srgbColor(InkColor.red.uiColor(dark: frame.dark)),
                blue: Self.srgbColor(InkColor.blue.uiColor(dark: frame.dark))
            )
            let border = Self.srgbColor(frame.dark ? UIColor(white: 1, alpha: 0.16) : UIColor(white: 0, alpha: 0.14))
            var selectedBase: [CanvasPDFPage] = []
            var selectedCutouts: [CanvasPDFPage] = []
            for page in frame.session.pdfPages where frame.selectedPageIDs.contains(page.id) {
                if page.isCutout { selectedCutouts.append(page) } else { selectedBase.append(page) }
            }
            selectedCutouts.append(contentsOf: frame.floatingCutoutPages)

            drawPDFPageList(
                selectedBase,
                pipeline: pdfPipeline,
                encoder: encoder,
                uniforms: &selUniforms,
                bg: bg,
                inkPalette: palette,
                border: border
            )
            drawPDFPageList(
                selectedCutouts,
                pipeline: pdfCutoutPipeline,
                encoder: encoder,
                uniforms: &selUniforms,
                bg: bg,
                inkPalette: palette,
                border: border
            )
        }

        if !frame.selectedStrokeIDs.isEmpty {
            let hlPipeline = frame.dark ? highlighterScreenPipeline : highlighterMultiplyPipeline
            var setHL = false
            for stroke in frame.session.strokes where stroke.isHighlighter && frame.selectedStrokeIDs.contains(stroke.id) {
                guard let hlColor = stroke.highlighterColor,
                      let mesh = bufferForHighlighter(stroke, zoom: effectiveZoom),
                      mesh.vertexCount >= 3 else { continue }
                if stencilTag >= 255 {
                    resetStencil(encoder: encoder)
                    stencilTag = 1
                    setHL = false
                }
                if !setHL {
                    encoder.setRenderPipelineState(hlPipeline)
                    encoder.setDepthStencilState(stencilGuardState)
                    encoder.setVertexBytes(&selUniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 1)
                    setHL = true
                }
                var color = Self.srgbColor(hlColor.uiColor(dark: frame.dark))
                encoder.setStencilReferenceValue(stencilTag)
                encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
                encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertexCount)
                stencilTag += 1
            }

            var selectedVertices: [PenMetalVertex] = []
            for stroke in frame.session.strokes where !stroke.isHighlighter && frame.selectedStrokeIDs.contains(stroke.id) {
                let colorIndex = stroke.color.metalIndex
                for pos in stroke.metalVertices(forZoom: effectiveZoom) {
                    selectedVertices.append(PenMetalVertex(position: pos, colorIndex: colorIndex))
                }
            }
            if selectedVertices.count >= 3, let upload = uploadDynamicVertices(selectedVertices) {
                var palette = Self.penPalette(dark: frame.dark)
                encoder.setRenderPipelineState(penPipeline)
                encoder.setDepthStencilState(noStencilState)
                encoder.setVertexBytes(&selUniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 1)
                encoder.setVertexBuffer(upload.buffer, offset: upload.offset, index: 0)
                encoder.setFragmentBytes(&palette, length: MemoryLayout<PenPalette>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: selectedVertices.count)
            }
        }
    }

    private func resetStencil(encoder: MTLRenderCommandEncoder) {
        encoder.setRenderPipelineState(stencilClearPipeline)
        encoder.setDepthStencilState(stencilClearState)
        encoder.setStencilReferenceValue(0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    private func bufferForHighlighter(_ stroke: InkStroke, zoom: CGFloat) -> HighlightBuffer? {
        let lod = stroke.metalLODLevel(forZoom: zoom)
        let key = HighlighterKey(instanceID: ObjectIdentifier(stroke), lod: lod)
        if let existing = highlightBuffers[key] {
            return existing.vertexCount >= 3 ? existing : nil
        }
        guard let device else { return nil }
        let vertices = stroke.metalVertices(forZoom: zoom)
        let byteSize = vertices.count * MemoryLayout<SIMD2<Float>>.stride
        guard byteSize > 0,
              let buffer = vertices.withUnsafeBytes({ raw in
                  device.makeBuffer(bytes: raw.baseAddress!, length: byteSize, options: .storageModeShared)
              }) else {
            return nil
        }
        let item = HighlightBuffer(buffer: buffer, vertexCount: vertices.count)
        highlightBuffers[key] = item
        return item
    }

    private func buffer(for batch: PenBatch, lod: Int, hiddenIDs: Set<UUID>) -> PenChunkBuffer? {
        if let cached = batch.buffersByLOD[lod] {
            return cached.vertexCount >= 3 ? cached : nil
        }
        guard let device else { return nil }
        let zoomProxy: CGFloat = lod == 0 ? 1.0 : (lod == 1 ? 0.25 : 0.10)
        var vertices: [PenMetalVertex] = []
        for stroke in batch.strokes where !hiddenIDs.contains(stroke.id) {
            let colorIndex = stroke.color.metalIndex
            for pos in stroke.metalVertices(forZoom: zoomProxy) {
                vertices.append(PenMetalVertex(position: pos, colorIndex: colorIndex))
            }
        }
        guard !vertices.isEmpty else {
            if let dummy = device.makeBuffer(length: 16, options: .storageModeShared) {
                batch.buffersByLOD[lod] = PenChunkBuffer(buffer: dummy, vertexCount: 0)
            }
            return nil
        }
        let byteSize = vertices.count * MemoryLayout<PenMetalVertex>.stride
        guard let buffer = vertices.withUnsafeBytes({ raw in
            device.makeBuffer(bytes: raw.baseAddress!, length: byteSize, options: .storageModeShared)
        }) else {
            return nil
        }
        let chunk = PenChunkBuffer(buffer: buffer, vertexCount: vertices.count)
        batch.buffersByLOD[lod] = chunk
        return chunk
    }

    private func uploadDynamicVertices<T>(_ vertices: [T]) -> (buffer: MTLBuffer, offset: Int)? {
        guard let device, !vertices.isEmpty else { return nil }
        let needed = vertices.count * MemoryLayout<T>.stride
        let aligned = (needed + 15) & ~15

        if stagingBuffers[stagingRingIndex] == nil {
            stagingBuffers[stagingRingIndex] = device.makeBuffer(
                length: max(aligned, 131_072),
                options: .storageModeShared
            )
        } else if stagingCursor == 0, let existing = stagingBuffers[stagingRingIndex], existing.length < aligned {
            stagingBuffers[stagingRingIndex] = device.makeBuffer(
                length: max(aligned, 131_072),
                options: .storageModeShared
            )
        }

        if let activeBuffer = stagingBuffers[stagingRingIndex], stagingCursor + aligned <= activeBuffer.length {
            let offset = stagingCursor
            vertices.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    memcpy(activeBuffer.contents().advanced(by: offset), base, needed)
                }
            }
            stagingCursor += aligned
            return (activeBuffer, offset)
        }

        // Fall back to a one-off buffer without invalidating prior offsets already encoded this frame.
        guard let overflowBuffer = vertices.withUnsafeBytes({ raw -> MTLBuffer? in
            guard let base = raw.baseAddress else { return nil }
            return device.makeBuffer(bytes: base, length: needed, options: .storageModeShared)
        }) else {
            return nil
        }
        return (overflowBuffer, 0)
    }

    private func makeUniforms(
        frame: CanvasMetalFrame,
        scale: Float,
        transform: CanvasSelectionTransform
    ) -> CanvasUniforms {
        CanvasUniforms(
            camera: SIMD2<Float>(Float(frame.camera.x), Float(frame.camera.y)),
            viewSize: SIMD2<Float>(Float(bounds.width), Float(bounds.height)),
            zoom: Float(frame.zoom),
            displayScale: scale,
            transformOrigin: SIMD2<Float>(Float(transform.origin.x), Float(transform.origin.y)),
            transformScale: Float(transform.scale),
            transformOffset: SIMD2<Float>(Float(transform.offset.x), Float(transform.offset.y))
        )
    }

    private static func penPalette(dark: Bool) -> PenPalette {
        PenPalette(
            color0: srgbColor(InkColor.adaptive.uiColor(dark: dark)),
            color1: srgbColor(InkColor.red.uiColor(dark: dark)),
            color2: srgbColor(InkColor.blue.uiColor(dark: dark))
        )
    }

    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func canvasBackgroundColor(dark: Bool) -> UIColor {
        dark ? UIColor(white: 0.10, alpha: 1) : UIColor(red: 0.985, green: 0.980, blue: 0.966, alpha: 1)
    }

    private static func srgbColor(_ color: UIColor) -> SIMD4<Float> {
        let cg = color.cgColor.converted(to: srgbSpace, intent: .defaultIntent, options: nil) ?? color.cgColor
        let comps = cg.components ?? [0, 0, 0, 1]
        if comps.count == 2 {
            return SIMD4<Float>(Float(comps[0]), Float(comps[0]), Float(comps[0]), Float(comps[1]))
        }
        if comps.count >= 4 {
            return SIMD4<Float>(Float(comps[0]), Float(comps[1]), Float(comps[2]), Float(comps[3]))
        }
        return SIMD4<Float>(0, 0, 0, 1)
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct CanvasUniforms {
        float2 camera;
        float2 viewSize;
        float zoom;
        float displayScale;
        float2 transformOrigin;
        float transformScale;
        float _pad0;
        float2 transformOffset;
    };

    struct GridUniforms {
        float4 bgColor;
        float4 dotColor;
        float gridSpacing;
        float dotDiameter;
        float showDots;
        float _pad0;
    };

    struct PDFUniforms {
        float4 pageOriginAndSize;
        float4 bgColor;
        float4 inkColor;
        float4 borderColor;
        float4 detailUVRect;
        float2 detailTexSize;
        uint quarterTurns;
        uint _pad0;
    };

    struct FullscreenOut {
        float4 position [[position]];
        float2 uv;
    };

    struct PDFOut {
        float4 position [[position]];
        float2 texUV;
        float2 boxUV;
    };

    struct StrokeOut {
        float4 position [[position]];
    };

    struct PenVertexIn {
        float2 position;
        uint colorIndex;
        uint _pad;
    };

    struct PenOut {
        float4 position [[position]];
        uint colorIndex [[flat]];
    };

    struct PenPalette {
        float4 colors[3];
    };

    static inline float2 worldToNDC(float2 worldPos, constant CanvasUniforms &u) {
        float2 transformed = u.transformOrigin + (worldPos - u.transformOrigin) * u.transformScale + u.transformOffset;
        float2 screen = (transformed - u.camera) * u.zoom;
        return float2(
            (screen.x / u.viewSize.x) * 2.0 - 1.0,
            1.0 - (screen.y / u.viewSize.y) * 2.0
        );
    }

    vertex FullscreenOut fullscreenVertex(uint vid [[vertex_id]]) {
        constexpr float2 positions[3] = {
            float2(-1.0, -1.0),
            float2( 3.0, -1.0),
            float2(-1.0,  3.0)
        };
        FullscreenOut out;
        float2 pos = positions[vid];
        out.position = float4(pos, 0.0, 1.0);
        out.uv = float2((pos.x + 1.0) * 0.5, (1.0 - pos.y) * 0.5);
        return out;
    }

    fragment float4 gridFragment(
        FullscreenOut in [[stage_in]],
        constant CanvasUniforms &u [[buffer(0)]],
        constant GridUniforms &g [[buffer(1)]]
    ) {
        if (g.showDots < 0.5) {
            return g.bgColor;
        }
        float2 screenPos = in.uv * u.viewSize;
        float2 worldPos = u.camera + screenPos / u.zoom;
        float spacing = g.gridSpacing;
        float2 cellCenter = (floor(worldPos / spacing) + 0.5) * spacing;
        float distScreen = length(worldPos - cellCenter) * u.zoom;
        float radiusScreen = (g.dotDiameter * 0.5) * u.zoom;
        float aa = 0.65 / max(u.displayScale, 1.0);
        float dotMask = 1.0 - smoothstep(radiusScreen - aa, radiusScreen + aa, distScreen);
        float3 rgb = mix(g.bgColor.rgb, g.dotColor.rgb, dotMask * g.dotColor.a);
        return float4(rgb, 1.0);
    }

    fragment float4 stencilClearFragment() {
        return float4(0.0);
    }

    vertex PDFOut pdfVertex(
        uint vid [[vertex_id]],
        constant CanvasUniforms &u [[buffer(0)]],
        constant PDFUniforms &p [[buffer(1)]]
    ) {
        constexpr float2 corners[4] = {
            float2(0.0, 0.0),
            float2(1.0, 0.0),
            float2(0.0, 1.0),
            float2(1.0, 1.0)
        };
        float2 c = corners[vid];
        float2 worldPos = p.pageOriginAndSize.xy + c * p.pageOriginAndSize.zw;
        PDFOut out;
        out.position = float4(worldToNDC(worldPos, u), 0.0, 1.0);
        out.boxUV = c;
        uint turns = p.quarterTurns & 3;
        if (turns == 1) {
            out.texUV = float2(c.y, 1.0 - c.x);
        } else if (turns == 2) {
            out.texUV = float2(1.0 - c.x, 1.0 - c.y);
        } else if (turns == 3) {
            out.texUV = float2(1.0 - c.y, c.x);
        } else {
            out.texUV = c;
        }
        return out;
    }

    fragment float4 pdfFragment(
        PDFOut in [[stage_in]],
        constant CanvasUniforms &u [[buffer(0)]],
        constant PDFUniforms &p [[buffer(1)]],
        texture2d<float> pdfTex [[texture(0)]],
        texture2d<float> detailTex [[texture(1)]]
    ) {
        constexpr sampler pdfSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
        float inkAlpha = pdfTex.sample(pdfSampler, in.texUV).r;
        if (p.detailUVRect.z > 0.0 && p.detailUVRect.w > 0.0) {
            float2 tileUV = (in.texUV - p.detailUVRect.xy) / p.detailUVRect.zw;
            float2 margin = 0.5 / max(p.detailTexSize, float2(1.0));
            if (all(tileUV >= margin) && all(tileUV <= 1.0 - margin)) {
                inkAlpha = detailTex.sample(pdfSampler, tileUV).r;
            }
        }
        float3 pageRGB = mix(p.bgColor.rgb, p.inkColor.rgb, inkAlpha);

        float2 pageSizeScreen = p.pageOriginAndSize.zw * u.zoom * u.transformScale;
        float2 distFromEdge = min(in.boxUV, 1.0 - in.boxUV) * pageSizeScreen;
        float minEdge = min(distFromEdge.x, distFromEdge.y);
        float borderPt = max(0.75 * u.zoom * u.transformScale, 1.0);
        float borderAA = 0.75 / max(u.displayScale, 1.0);
        float borderMask = 1.0 - smoothstep(borderPt - borderAA, borderPt + borderAA, minEdge);
        pageRGB = mix(pageRGB, p.borderColor.rgb, borderMask * p.borderColor.a);
        return float4(pageRGB, 1.0);
    }

    fragment float4 pdfCutoutFragment(
        PDFOut in [[stage_in]],
        constant PDFUniforms &p [[buffer(1)]],
        texture2d<float> pdfTex [[texture(0)]],
        texture2d<float> detailTex [[texture(1)]]
    ) {
        constexpr sampler pdfSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
        float inkAlpha = pdfTex.sample(pdfSampler, in.texUV).r;
        if (p.detailUVRect.z > 0.0 && p.detailUVRect.w > 0.0) {
            float2 tileUV = (in.texUV - p.detailUVRect.xy) / p.detailUVRect.zw;
            float2 margin = 0.5 / max(p.detailTexSize, float2(1.0));
            if (all(tileUV >= margin) && all(tileUV <= 1.0 - margin)) {
                inkAlpha = detailTex.sample(pdfSampler, tileUV).r;
            }
        }
        return float4(p.inkColor.rgb * inkAlpha, inkAlpha);
    }

    vertex StrokeOut strokeVertex(
        uint vid [[vertex_id]],
        const device float2 *vertices [[buffer(0)]],
        constant CanvasUniforms &u [[buffer(1)]]
    ) {
        StrokeOut out;
        out.position = float4(worldToNDC(vertices[vid], u), 0.0, 1.0);
        return out;
    }

    vertex PenOut penVertex(
        uint vid [[vertex_id]],
        const device PenVertexIn *vertices [[buffer(0)]],
        constant CanvasUniforms &u [[buffer(1)]]
    ) {
        PenOut out;
        out.position = float4(worldToNDC(vertices[vid].position, u), 0.0, 1.0);
        out.colorIndex = vertices[vid].colorIndex;
        return out;
    }

    fragment float4 penFragment(
        PenOut in [[stage_in]],
        constant PenPalette &palette [[buffer(0)]]
    ) {
        return palette.colors[min(in.colorIndex, 2u)];
    }

    fragment float4 highlighterMultiplyFragment(constant float4 &color [[buffer(0)]]) {
        return float4(mix(float3(1.0), color.rgb, color.a), 1.0);
    }

    fragment float4 highlighterScreenFragment(constant float4 &color [[buffer(0)]]) {
        return float4(color.rgb * color.a, color.a);
    }
    """
}

private nonisolated final class PDFTextureCache: @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let lock = NSLock()
    private var textures: [ObjectIdentifier: MTLTexture] = [:]
    private var liveEraseTextures: [UUID: (width: Int, height: Int, texture: MTLTexture)] = [:]
    private var inFlight: Set<ObjectIdentifier> = []
    private let fallbackTexture: MTLTexture

    init(device: MTLDevice, commandQueue: MTLCommandQueue) {
        self.device = device
        self.commandQueue = commandQueue
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        let tex = device.makeTexture(descriptor: desc)!
        var zero: UInt8 = 0
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 1)
        self.fallbackTexture = tex
    }

    var fallback: MTLTexture { fallbackTexture }

    func texture(for page: CanvasPDFPage) -> MTLTexture {
        if let live = lock.withLock({ liveEraseTextures[page.id]?.texture }) {
            return live
        }
        return texture(forKey: ObjectIdentifier(page.storage), pngData: page.pngData)
    }

    func texture(forKey key: ObjectIdentifier, pngData: Data) -> MTLTexture {
        if let cached = lock.withLock({ textures[key] }) {
            return cached
        }
        guard let created = buildTexture(from: pngData) else {
            return fallbackTexture
        }
        return lock.withLock {
            let final = textures[key] ?? created
            textures[key] = final
            return final
        }
    }

    func applyLiveErase(patch: PDFImporter.LivePDFErasePatch, pageBytesProvider: () -> [UInt8]) {
        guard patch.width > 0, patch.height > 0 else { return }
        if let existing = lock.withLock({ liveEraseTextures[patch.pageID] }),
           existing.width == patch.width, existing.height == patch.height {
            let bytes = pageBytesProvider()
            guard bytes.count >= patch.width * patch.height,
                  patch.dirtyWidth > 0, patch.dirtyHeight > 0 else { return }
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                let offset = patch.dirtyMinY * patch.width + patch.dirtyMinX
                existing.texture.replace(
                    region: MTLRegionMake2D(patch.dirtyMinX, patch.dirtyMinY, patch.dirtyWidth, patch.dirtyHeight),
                    mipmapLevel: 0,
                    withBytes: base.advanced(by: offset),
                    bytesPerRow: patch.width
                )
            }
            return
        }

        let bytes = pageBytesProvider()
        guard let created = makeGrayscaleTexture(bytes: bytes, width: patch.width, height: patch.height, mipmapped: false) else {
            return
        }
        lock.withLock {
            liveEraseTextures[patch.pageID] = (patch.width, patch.height, created)
        }
    }

    func commitLiveErase(for page: CanvasPDFPage, bytes: [UInt8], width: Int, height: Int) {
        let key = ObjectIdentifier(page.storage)
        let built = makeGrayscaleTexture(bytes: bytes, width: width, height: height, mipmapped: true)
        lock.withLock {
            liveEraseTextures.removeValue(forKey: page.id)
            if let built {
                textures[key] = built
            }
        }
    }

    func clearLiveErases() {
        lock.withLock {
            liveEraseTextures.removeAll()
        }
    }

    func pruneUnused(keeping validKeys: Set<ObjectIdentifier>) {
        lock.withLock {
            textures = textures.filter { validKeys.contains($0.key) }
        }
    }

    func prewarm(pages: [(ObjectIdentifier, Data)]) {
        let items: [(ObjectIdentifier, Data)] = lock.withLock {
            var pending: [(ObjectIdentifier, Data)] = []
            for (key, pngData) in pages {
                if textures[key] == nil && !inFlight.contains(key) {
                    inFlight.insert(key)
                    pending.append((key, pngData))
                }
            }
            return pending
        }
        guard !items.isEmpty else { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            for (key, pngData) in items {
                let built = self.buildTexture(from: pngData)
                self.lock.withLock {
                    if let built, self.textures[key] == nil {
                        self.textures[key] = built
                    }
                    self.inFlight.remove(key)
                }
            }
        }
    }

    private func makeGrayscaleTexture(bytes: [UInt8], width: Int, height: Int, mipmapped: Bool) -> MTLTexture? {
        guard width > 0, height > 0, bytes.count >= width * height else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: width,
            height: height,
            mipmapped: mipmapped
        )
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        bytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                texture.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: width
                )
            }
        }
        if mipmapped, texture.mipmapLevelCount > 1,
           let cmd = commandQueue.makeCommandBuffer(),
           let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            cmd.commit()
        }
        return texture
    }

    private func buildTexture(from pngData: Data) -> MTLTexture? {
        guard let provider = CGDataProvider(data: pngData as CFData),
              let sourceImage = CGImage(
                  pngDataProviderSource: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        let width = sourceImage.width
        let height = sourceImage.height
        guard width > 0, height > 0 else { return nil }

        if sourceImage.bitsPerComponent == 8,
           sourceImage.bitsPerPixel == 8,
           sourceImage.colorSpace?.model == .monochrome,
           let cfData = sourceImage.dataProvider?.data,
           let ptr = CFDataGetBytePtr(cfData),
           CFDataGetLength(cfData) >= sourceImage.bytesPerRow * height {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r8Unorm,
                width: width,
                height: height,
                mipmapped: true
            )
            desc.usage = .shaderRead
            desc.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: desc) else { return nil }
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: ptr,
                bytesPerRow: sourceImage.bytesPerRow
            )
            if texture.mipmapLevelCount > 1,
               let cmd = commandQueue.makeCommandBuffer(),
               let blit = cmd.makeBlitCommandEncoder() {
                blit.generateMipmaps(for: texture)
                blit.endEncoding()
                cmd.commit()
            }
            return texture
        }

        var bytes = [UInt8](repeating: 0, count: width * height)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.draw(sourceImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        return makeGrayscaleTexture(bytes: bytes, width: width, height: height, mipmapped: true)
    }
}

private nonisolated final class PDFDetailTileCache: @unchecked Sendable {
    private static let maxTileDimension: CGFloat = 4096
    private static let maxTilePixels: CGFloat = 12_000_000
    private static let maxCachedPages = 10
    private static let vectorSupersample: CGFloat = 1.40

    private struct CachedEntry {
        let texture: MTLTexture
        let uvRect: CGRect
        let texelsPerUnitU: CGFloat
        let erasedPolygonsCount: Int
        var erasedCutoutsCount: Int
        var stamp: UInt64
    }

    private struct RenderRequest {
        let pageID: UUID
        let sourceDocID: UUID
        let pdfData: Data
        let pageIndex: Int
        let uvRect: CGRect
        let renderUVRect: CGRect
        let silhouettePNGData: Data?
        let pixelSize: (width: Int, height: Int)
        let texelsPerUnitU: CGFloat
        let profile: PDFCleanupProfile
        let erasedPolygons: [[CGPoint]]
        let erasedCutouts: [PDFErasedCutout]
        let onReady: @Sendable () -> Void
    }

    private let device: MTLDevice
    private let renderQueue = DispatchQueue(label: "com.slate.pdf-detail", qos: .userInitiated)
    private let lock = NSLock()
    private var entries: [UUID: CachedEntry] = [:]
    private var pendingLiveCutouts: [UUID: [PDFErasedCutout]] = [:]
    private var pendingRequests: [UUID: RenderRequest] = [:]
    private var activeWorkers: Set<UUID> = []
    private var parsedDocuments: [UUID: (byteCount: Int, doc: PDFDocument)] = [:]
    private var stampCounter: UInt64 = 0

    init(device: MTLDevice) {
        self.device = device
    }

    func detailTile(
        for page: CanvasPDFPage,
        visibleWorldRect: CGRect,
        zoom: CGFloat,
        displayScale: CGFloat,
        baseTexSize: (width: Int, height: Int),
        silhouetteMaskData: Data? = nil,
        pdfDocuments: [UUID: Data],
        onReady: @escaping @Sendable () -> Void
    ) -> (texture: MTLTexture, uvRect: CGRect)? {
        let sourceUV: CGRect? = page.isCutout ? page.sourceUVRect : CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let sourceUV,
              sourceUV.width > 0.0001, sourceUV.height > 0.0001,
              let pageIndex = page.sourcePageIndex,
              let profile = page.cleanupProfile,
              page.frame.width > 1, page.frame.height > 1,
              baseTexSize.width > 0, baseTexSize.height > 0,
              let pdfData = pdfDocuments[page.sourceDocumentID ?? page.documentID] else {
            return nil
        }

        let turns = page.rotation & 3
        let fullTexelsU = (turns.isMultiple(of: 2) ? page.frame.width : page.frame.height) * zoom * displayScale
        let fullTexelsV = (turns.isMultiple(of: 2) ? page.frame.height : page.frame.width) * zoom * displayScale

        guard fullTexelsU > CGFloat(baseTexSize.width) * 1.01
                || fullTexelsV > CGFloat(baseTexSize.height) * 1.01 else {
            return nil
        }

        let intersection = page.frame.intersection(visibleWorldRect)
        guard !intersection.isNull, !intersection.isEmpty else { return nil }

        let bx0 = (intersection.minX - page.frame.minX) / page.frame.width
        let bx1 = (intersection.maxX - page.frame.minX) / page.frame.width
        let by0 = (intersection.minY - page.frame.minY) / page.frame.height
        let by1 = (intersection.maxY - page.frame.minY) / page.frame.height

        let visibleUV: CGRect = switch turns {
        case 1: CGRect(x: by0, y: 1 - bx1, width: by1 - by0, height: bx1 - bx0)
        case 2: CGRect(x: 1 - bx1, y: 1 - by1, width: bx1 - bx0, height: by1 - by0)
        case 3: CGRect(x: 1 - by1, y: bx0, width: by1 - by0, height: bx1 - bx0)
        default: CGRect(x: bx0, y: by0, width: bx1 - bx0, height: by1 - by0)
        }

        let clippedVisibleUV = visibleUV.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clippedVisibleUV.isNull,
              clippedVisibleUV.width > 0.002,
              clippedVisibleUV.height > 0.002 else {
            return nil
        }

        let padU = clippedVisibleUV.width * 0.16
        let padV = clippedVisibleUV.height * 0.16
        let minU = max(0, clippedVisibleUV.minX - padU)
        let maxU = min(1, clippedVisibleUV.maxX + padU)
        let minV = max(0, clippedVisibleUV.minY - padV)
        let maxV = min(1, clippedVisibleUV.maxY + padV)
        let paddedUV = CGRect(x: minU, y: minV, width: maxU - minU, height: maxV - minV)
        let renderUV = CGRect(
            x: sourceUV.minX + paddedUV.minX * sourceUV.width,
            y: sourceUV.minY + paddedUV.minY * sourceUV.height,
            width: paddedUV.width * sourceUV.width,
            height: paddedUV.height * sourceUV.height
        )

        let isPureScanTile = (profile.scannedRegions?.contains(where: {
            !$0.hasOverlappingVectors && $0.uvRect.insetBy(dx: -0.001, dy: -0.001).contains(renderUV)
        }) ?? false)
        let densityFactor: CGFloat = isPureScanTile ? 1.0 : Self.vectorSupersample
        let rawW = paddedUV.width * fullTexelsU * densityFactor
        let rawH = paddedUV.height * fullTexelsV * densityFactor
        let maxSideScale = Self.maxTileDimension / max(rawW, rawH)
        let pixelBudgetScale = sqrt(Self.maxTilePixels / max(rawW * rawH, 1))
        let capScale = min(1.0, min(maxSideScale, pixelBudgetScale))
        let tileW = max(1, Int((rawW * capScale).rounded()))
        let tileH = max(1, Int((rawH * capScale).rounded()))
        let targetDensityU = CGFloat(tileW) / paddedUV.width

        var currentResult: (MTLTexture, CGRect)?
        var shouldDispatchWorker = false

        lock.lock()
        stampCounter += 1
        let nowStamp = stampCounter
        var needsRender = false
        if var cached = entries[page.id] {
            cached.stamp = nowStamp
            if cached.erasedPolygonsCount == page.erasedPolygons.count,
               page.erasedCutouts.count > cached.erasedCutoutsCount {
                patchEntry(&cached, cutouts: Array(page.erasedCutouts[cached.erasedCutoutsCount...]))
                cached.erasedCutoutsCount = page.erasedCutouts.count
            }
            entries[page.id] = cached
            let sameEdits = cached.erasedPolygonsCount == page.erasedPolygons.count
                && cached.erasedCutoutsCount == page.erasedCutouts.count
            if sameEdits, cached.uvRect.intersects(clippedVisibleUV) {
                currentResult = (cached.texture, cached.uvRect)
            }
            if !sameEdits
                || !cached.uvRect.insetBy(dx: -0.0005, dy: -0.0005).contains(clippedVisibleUV)
                || targetDensityU > cached.texelsPerUnitU * 1.12
                || targetDensityU < cached.texelsPerUnitU * 0.65 {
                needsRender = true
            }
        } else {
            needsRender = true
        }

        if needsRender {
            pendingRequests[page.id] = RenderRequest(
                pageID: page.id,
                sourceDocID: page.sourceDocumentID ?? page.documentID,
                pdfData: pdfData,
                pageIndex: pageIndex,
                uvRect: paddedUV,
                renderUVRect: renderUV,
                silhouettePNGData: silhouetteMaskData,
                pixelSize: (tileW, tileH),
                texelsPerUnitU: targetDensityU,
                profile: profile,
                erasedPolygons: page.erasedPolygons,
                erasedCutouts: page.erasedCutouts,
                onReady: onReady
            )
            if !activeWorkers.contains(page.id) {
                activeWorkers.insert(page.id)
                shouldDispatchWorker = true
            }
        }
        lock.unlock()

        if shouldDispatchWorker {
            let pageID = page.id
            renderQueue.async { [weak self] in
                self?.processPendingRequests(for: pageID)
            }
        }

        return currentResult
    }

    private func processPendingRequests(for pageID: UUID) {
        while true {
            let request: RenderRequest? = lock.withLock {
                if let next = pendingRequests.removeValue(forKey: pageID) {
                    return next
                }
                activeWorkers.remove(pageID)
                return nil
            }
            guard let request else { return }

            guard let pdfDoc = document(for: request.sourceDocID, data: request.pdfData),
                  let pdfPage = pdfDoc.page(at: request.pageIndex),
                  let bytes = PDFImporter.renderDetailTile(
                      page: pdfPage,
                      uvRect: request.renderUVRect,
                      pixelSize: request.pixelSize,
                      profile: request.profile,
                      erasedPolygons: request.erasedPolygons,
                      erasedCutouts: request.erasedCutouts,
                      silhouetteMask: request.silhouettePNGData.map { (pngData: $0, uvRect: request.uvRect) }
                  ),
                  let texture = makeGrayscaleTexture(bytes: bytes, width: request.pixelSize.width, height: request.pixelSize.height) else {
                continue
            }

            lock.lock()
            stampCounter += 1
            var newEntry = CachedEntry(
                texture: texture,
                uvRect: request.uvRect,
                texelsPerUnitU: request.texelsPerUnitU,
                erasedPolygonsCount: request.erasedPolygons.count,
                erasedCutoutsCount: request.erasedCutouts.count,
                stamp: stampCounter
            )
            if let liveCutouts = pendingLiveCutouts[request.pageID], !liveCutouts.isEmpty {
                patchEntry(&newEntry, cutouts: liveCutouts)
            }
            entries[request.pageID] = newEntry
            if entries.count > Self.maxCachedPages,
               let oldestKey = entries.min(by: { $0.value.stamp < $1.value.stamp })?.key {
                entries.removeValue(forKey: oldestKey)
            }
            lock.unlock()

            DispatchQueue.main.async {
                request.onReady()
            }
        }
    }

    func patchLiveErase(cutout: PDFErasedCutout, for pageID: UUID) {
        lock.withLock {
            pendingLiveCutouts[pageID, default: []].append(cutout)
            guard var entry = entries[pageID] else { return }
            patchEntry(&entry, cutouts: [cutout])
            entries[pageID] = entry
        }
    }

    func commitLiveErase(for pageID: UUID, committedCutoutCount: Int) {
        lock.withLock {
            pendingLiveCutouts.removeValue(forKey: pageID)
            if var entry = entries[pageID] {
                entry.erasedCutoutsCount = committedCutoutCount
                entries[pageID] = entry
            }
        }
    }

    func clearLiveErases(cancellingPageIDs: Set<UUID>) {
        lock.withLock {
            pendingLiveCutouts.removeAll()
            for id in cancellingPageIDs {
                entries.removeValue(forKey: id)
            }
        }
    }

    private func patchEntry(_ entry: inout CachedEntry, cutouts: [PDFErasedCutout]) {
        let tex = entry.texture
        let texW = tex.width
        let texH = tex.height
        let entryUV = entry.uvRect
        guard texW > 0, texH > 0, entryUV.width > 0.00001, entryUV.height > 0.00001 else { return }

        for cutout in cutouts {
            let expanded = cutout.uvRect.insetBy(dx: -0.002, dy: -0.002)
            let overlap = expanded.intersection(entryUV)
            guard !overlap.isNull, !overlap.isEmpty else { continue }

            let x0 = max(0, Int(floor((overlap.minX - entryUV.minX) / entryUV.width * CGFloat(texW))))
            let x1 = min(texW - 1, Int(ceil((overlap.maxX - entryUV.minX) / entryUV.width * CGFloat(texW))))
            let y0 = max(0, Int(floor((overlap.minY - entryUV.minY) / entryUV.height * CGFloat(texH))))
            let y1 = min(texH - 1, Int(ceil((overlap.maxY - entryUV.minY) / entryUV.height * CGFloat(texH))))
            let patchW = x1 - x0 + 1
            let patchH = y1 - y0 + 1
            guard patchW > 0, patchH > 0 else { continue }

            let patchUV = CGRect(
                x: entryUV.minX + CGFloat(x0) / CGFloat(texW) * entryUV.width,
                y: entryUV.minY + CGFloat(y0) / CGFloat(texH) * entryUV.height,
                width: CGFloat(patchW) / CGFloat(texW) * entryUV.width,
                height: CGFloat(patchH) / CGFloat(texH) * entryUV.height
            )
            var patchBytes = [UInt8](repeating: 0, count: patchW * patchH)
            patchBytes.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                tex.getBytes(
                    base,
                    bytesPerRow: patchW,
                    from: MTLRegionMake2D(x0, y0, patchW, patchH),
                    mipmapLevel: 0
                )
            }
            PDFImporter.applyErasedCutouts([cutout], uvRect: patchUV, width: patchW, height: patchH, to: &patchBytes)
            patchBytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                tex.replace(
                    region: MTLRegionMake2D(x0, y0, patchW, patchH),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: patchW
                )
            }
        }
    }

    private func document(for id: UUID, data: Data) -> PDFDocument? {
        if let cached = parsedDocuments[id], cached.byteCount == data.count {
            return cached.doc
        }
        guard let doc = PDFDocument(data: data) else { return nil }
        parsedDocuments[id] = (data.count, doc)
        if parsedDocuments.count > 8, let firstKey = parsedDocuments.keys.first(where: { $0 != id }) {
            parsedDocuments.removeValue(forKey: firstKey)
        }
        return doc
    }

    private func makeGrayscaleTexture(bytes: [UInt8], width: Int, height: Int) -> MTLTexture? {
        guard width > 0, height > 0, bytes.count >= width * height else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        bytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                texture.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: width
                )
            }
        }
        return texture
    }
}
