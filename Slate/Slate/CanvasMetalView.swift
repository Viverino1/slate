import Metal
import MetalKit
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
    var quarterTurns: UInt32
    var _pad0: UInt32 = 0
    var _pad1: UInt32 = 0
    var _pad2: UInt32 = 0
}

private struct PenChunkKey: Hashable {
    let cell: SpatialCellKey
    let color: InkColor
    let lod: Int
}

private struct HighlighterKey: Hashable {
    let id: UUID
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

final class CanvasMetalView: MTKView, MTKViewDelegate {
    private static let cellSize: CGFloat = 512
    private static let gridSpacing: CGFloat = 28
    private static let gridDotDiameter: CGFloat = 1.6

    private let commandQueue: MTLCommandQueue
    private let gridPipeline: MTLRenderPipelineState
    private let stencilClearPipeline: MTLRenderPipelineState
    private let pdfPipeline: MTLRenderPipelineState
    private let highlighterMultiplyPipeline: MTLRenderPipelineState
    private let highlighterScreenPipeline: MTLRenderPipelineState
    private let penPipeline: MTLRenderPipelineState

    private let noStencilState: MTLDepthStencilState
    private let stencilGuardState: MTLDepthStencilState
    private let stencilClearState: MTLDepthStencilState

    private let textureCache: PDFTextureCache
    private var prewarmedRevision = -1

    private var syncedRevision = -1
    private var syncedHiddenStrokes: Set<UUID> = []
    private var cellBounds: [SpatialCellKey: CGRect] = [:]
    private var cellPenStrokes: [SpatialCellKey: [InkStroke]] = [:]
    private var strokeToCell: [UUID: SpatialCellKey] = [:]
    private var penChunks: [PenChunkKey: PenChunkBuffer] = [:]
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

        let preferredSamples = device.supportsTextureSampleCount(4) ? 4 : 1

        guard let fsVert = library.makeFunction(name: "fullscreenVertex"),
              let gridFrag = library.makeFunction(name: "gridFragment"),
              let clearFrag = library.makeFunction(name: "stencilClearFragment"),
              let pdfVert = library.makeFunction(name: "pdfVertex"),
              let pdfFrag = library.makeFunction(name: "pdfFragment"),
              let strokeVert = library.makeFunction(name: "strokeVertex"),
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

            let penDesc = Self.makePipelineDescriptor(
                vertex: strokeVert,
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
            grid: frame.grid,
            visible: visible,
            hiddenPageIDs: frame.hiddenPageIDs,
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
            let dirty = session.dirtyRegion(since: syncedRevision)
            let activeIDs = Set(session.strokes.lazy.map(\.id))
            highlightBuffers = highlightBuffers.filter { activeIDs.contains($0.key.id) }

            switch dirty {
            case .none:
                break
            case .rect(let rect):
                if cellBounds.isEmpty && !session.strokes.isEmpty {
                    rebuildCellIndex(strokes: session.strokes)
                } else {
                    updateCellIndex(strokes: session.strokes, dirtyRect: rect, deltaHidden: [])
                }
            case .all:
                rebuildCellIndex(strokes: session.strokes)
            }
            syncedRevision = session.revision
        }

        if hiddenChanged {
            let delta = frame.hiddenStrokeIDs.symmetricDifference(syncedHiddenStrokes)
            for id in delta {
                if let cell = strokeToCell[id] {
                    invalidateChunks(in: cell)
                }
            }
            syncedHiddenStrokes = frame.hiddenStrokeIDs
        }
    }

    private func rebuildCellIndex(strokes: [InkStroke]) {
        cellBounds.removeAll(keepingCapacity: true)
        cellPenStrokes.removeAll(keepingCapacity: true)
        strokeToCell.removeAll(keepingCapacity: true)
        penChunks.removeAll(keepingCapacity: true)

        for stroke in strokes where !stroke.isHighlighter {
            let cell = cellForStroke(stroke)
            strokeToCell[stroke.id] = cell
            cellPenStrokes[cell, default: []].append(stroke)
            cellBounds[cell] = (cellBounds[cell] ?? .null).union(stroke.bounds)
        }
    }

    private func updateCellIndex(strokes: [InkStroke], dirtyRect: CGRect, deltaHidden: Set<UUID>) {
        let expanded = dirtyRect.insetBy(dx: -8, dy: -8)
        let minX = Int(floor(expanded.minX / Self.cellSize))
        let maxX = Int(floor(expanded.maxX / Self.cellSize))
        let minY = Int(floor(expanded.minY / Self.cellSize))
        let maxY = Int(floor(expanded.maxY / Self.cellSize))

        var dirtyCells = Set<SpatialCellKey>()
        for cy in minY...maxY {
            for cx in minX...maxX {
                dirtyCells.insert(SpatialCellKey(x: cx, y: cy))
            }
        }
        // Check if any previously indexed strokes inside dirtyCells were removed or added.
        let currentIDs = Set(strokes.lazy.filter { !$0.isHighlighter }.map(\.id))
        for (id, cell) in strokeToCell where !currentIDs.contains(id) {
            dirtyCells.insert(cell)
            strokeToCell.removeValue(forKey: id)
        }
        for stroke in strokes where !stroke.isHighlighter && stroke.bounds.intersects(expanded) {
            let cell = cellForStroke(stroke)
            dirtyCells.insert(cell)
            if let oldCell = strokeToCell[stroke.id], oldCell != cell {
                dirtyCells.insert(oldCell)
            }
        }

        for cell in dirtyCells {
            cellPenStrokes[cell] = nil
            cellBounds[cell] = nil
            invalidateChunks(in: cell)
        }

        for stroke in strokes where !stroke.isHighlighter {
            let cell = cellForStroke(stroke)
            if dirtyCells.contains(cell) {
                strokeToCell[stroke.id] = cell
                cellPenStrokes[cell, default: []].append(stroke)
                cellBounds[cell] = (cellBounds[cell] ?? .null).union(stroke.bounds)
            }
        }
        _ = deltaHidden
    }

    private func invalidateChunks(in cell: SpatialCellKey) {
        penChunks = penChunks.filter { $0.key.cell != cell }
    }

    private func cellForStroke(_ stroke: InkStroke) -> SpatialCellKey {
        SpatialCellKey(
            x: Int(floor(stroke.bounds.midX / Self.cellSize)),
            y: Int(floor(stroke.bounds.midY / Self.cellSize))
        )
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
        grid: SpatialGrid,
        visible: CGRect,
        hiddenPageIDs: Set<UUID>,
        dark: Bool
    ) {
        guard !pages.isEmpty else { return }
        let pageIndices = grid.pageIndices(in: visible)
        guard !pageIndices.isEmpty else { return }

        let bg = Self.srgbColor(Self.canvasBackgroundColor(dark: dark))
        let ink = Self.srgbColor(InkColor.adaptive.uiColor(dark: dark))
        let border = Self.srgbColor(dark ? UIColor(white: 1, alpha: 0.16) : UIColor(white: 0, alpha: 0.14))

        encoder.setRenderPipelineState(pdfPipeline)
        encoder.setDepthStencilState(noStencilState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 0)

        for index in pageIndices {
            let page = pages[index]
            guard !hiddenPageIDs.contains(page.id), page.frame.intersects(visible) else { continue }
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
                quarterTurns: UInt32(page.rotation & 3)
            )
            let tex = textureCache.texture(forKey: ObjectIdentifier(page.storage), pngData: page.pngData)
            encoder.setVertexBytes(&pdfUniforms, length: MemoryLayout<PDFUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&pdfUniforms, length: MemoryLayout<PDFUniforms>.stride, index: 1)
            encoder.setFragmentTexture(tex, index: 0)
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
        guard !cellBounds.isEmpty else { return }
        let lod = frame.zoom >= 0.42 ? 0 : (frame.zoom >= 0.16 ? 1 : 2)
        encoder.setRenderPipelineState(penPipeline)
        encoder.setDepthStencilState(noStencilState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 1)

        var activeColor: InkColor?
        for (cell, boundsRect) in cellBounds where boundsRect.intersects(visible) {
            for color in InkColor.allCases {
                guard let chunk = chunkBuffer(cell: cell, color: color, lod: lod, hiddenIDs: frame.hiddenStrokeIDs),
                      chunk.vertexCount >= 3 else {
                    continue
                }
                if activeColor != color {
                    var vec = Self.srgbColor(color.uiColor(dark: frame.dark))
                    encoder.setFragmentBytes(&vec, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                    activeColor = color
                }
                encoder.setVertexBuffer(chunk.buffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: chunk.vertexCount)
            }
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
        let vertices = draft.currentMetalVertices()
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
        let vertices = draft.currentMetalVertices()
        guard vertices.count >= 3, let upload = uploadDynamicVertices(vertices) else { return }
        encoder.setRenderPipelineState(penPipeline)
        encoder.setDepthStencilState(noStencilState)
        encoder.setVertexBuffer(upload.buffer, offset: upload.offset, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 1)
        var colorVec = Self.srgbColor(draft.color.uiColor(dark: dark))
        encoder.setFragmentBytes(&colorVec, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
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

        if !frame.selectedPageIDs.isEmpty {
            let bg = Self.srgbColor(Self.canvasBackgroundColor(dark: frame.dark))
            let ink = Self.srgbColor(InkColor.adaptive.uiColor(dark: frame.dark))
            let border = Self.srgbColor(frame.dark ? UIColor(white: 1, alpha: 0.16) : UIColor(white: 0, alpha: 0.14))
            encoder.setRenderPipelineState(pdfPipeline)
            encoder.setDepthStencilState(noStencilState)
            encoder.setVertexBytes(&selUniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&selUniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 0)

            for page in frame.session.pdfPages where frame.selectedPageIDs.contains(page.id) {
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
                    quarterTurns: UInt32(page.rotation & 3)
                )
                let tex = textureCache.texture(forKey: ObjectIdentifier(page.storage), pngData: page.pngData)
                encoder.setVertexBytes(&pdfUniforms, length: MemoryLayout<PDFUniforms>.stride, index: 1)
                encoder.setFragmentBytes(&pdfUniforms, length: MemoryLayout<PDFUniforms>.stride, index: 1)
                encoder.setFragmentTexture(tex, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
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

            var groupedPenVertices: [InkColor: [SIMD2<Float>]] = [:]
            for stroke in frame.session.strokes where !stroke.isHighlighter && frame.selectedStrokeIDs.contains(stroke.id) {
                groupedPenVertices[stroke.color, default: []].append(contentsOf: stroke.metalVertices(forZoom: effectiveZoom))
            }
            if !groupedPenVertices.isEmpty {
                encoder.setRenderPipelineState(penPipeline)
                encoder.setDepthStencilState(noStencilState)
                encoder.setVertexBytes(&selUniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 1)
                for color in InkColor.allCases {
                    guard let vertices = groupedPenVertices[color],
                          vertices.count >= 3,
                          let upload = uploadDynamicVertices(vertices) else { continue }
                    var colorVec = Self.srgbColor(color.uiColor(dark: frame.dark))
                    encoder.setVertexBuffer(upload.buffer, offset: upload.offset, index: 0)
                    encoder.setFragmentBytes(&colorVec, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
                }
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
        let key = HighlighterKey(id: stroke.id, lod: lod)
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

    private func chunkBuffer(cell: SpatialCellKey, color: InkColor, lod: Int, hiddenIDs: Set<UUID>) -> PenChunkBuffer? {
        let key = PenChunkKey(cell: cell, color: color, lod: lod)
        if let cached = penChunks[key] {
            return cached.vertexCount >= 3 ? cached : nil
        }
        guard let device, let strokes = cellPenStrokes[cell] else { return nil }
        let zoomProxy: CGFloat = lod == 0 ? 1.0 : (lod == 1 ? 0.25 : 0.10)
        var vertices: [SIMD2<Float>] = []
        for stroke in strokes where stroke.color == color && !hiddenIDs.contains(stroke.id) {
            vertices.append(contentsOf: stroke.metalVertices(forZoom: zoomProxy))
        }
        guard !vertices.isEmpty else {
            // Cache an empty placeholder so hidden/absent color combinations don't re-scan strokes each frame.
            if let dummy = device.makeBuffer(length: 16, options: .storageModeShared) {
                penChunks[key] = PenChunkBuffer(buffer: dummy, vertexCount: 0)
            }
            return nil
        }
        let byteSize = vertices.count * MemoryLayout<SIMD2<Float>>.stride
        guard let buffer = vertices.withUnsafeBytes({ raw in
            device.makeBuffer(bytes: raw.baseAddress!, length: byteSize, options: .storageModeShared)
        }) else {
            return nil
        }
        let chunk = PenChunkBuffer(buffer: buffer, vertexCount: vertices.count)
        penChunks[key] = chunk
        return chunk
    }

    private func uploadDynamicVertices(_ vertices: [SIMD2<Float>]) -> (buffer: MTLBuffer, offset: Int)? {
        guard let device, !vertices.isEmpty else { return nil }
        let needed = vertices.count * MemoryLayout<SIMD2<Float>>.stride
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
        uint quarterTurns;
        uint _pad0;
        uint _pad1;
        uint _pad2;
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
        texture2d<float> pdfTex [[texture(0)]]
    ) {
        constexpr sampler pdfSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
        float inkAlpha = pdfTex.sample(pdfSampler, in.texUV).r;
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

    vertex StrokeOut strokeVertex(
        uint vid [[vertex_id]],
        const device float2 *vertices [[buffer(0)]],
        constant CanvasUniforms &u [[buffer(1)]]
    ) {
        StrokeOut out;
        out.position = float4(worldToNDC(vertices[vid], u), 0.0, 1.0);
        return out;
    }

    fragment float4 penFragment(constant float4 &color [[buffer(0)]]) {
        return color;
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

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: width,
            height: height,
            mipmapped: true
        )
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }

        if sourceImage.bitsPerComponent == 8,
           sourceImage.bitsPerPixel == 8,
           sourceImage.colorSpace?.model == .monochrome,
           let cfData = sourceImage.dataProvider?.data,
           let ptr = CFDataGetBytePtr(cfData),
           CFDataGetLength(cfData) >= sourceImage.bytesPerRow * height {
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: ptr,
                bytesPerRow: sourceImage.bytesPerRow
            )
        } else {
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
        }

        if texture.mipmapLevelCount > 1,
           let cmd = commandQueue.makeCommandBuffer(),
           let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            cmd.commit()
        }

        return texture
    }
}
