import AppKit
import CoreText
import Metal
import simd

/// Draws the numbered frames, and copies them to the window. Safe to use from several threads.
nonisolated final class FrameRenderer: @unchecked Sendable {
    enum Failure: LocalizedError {
        case unavailable(String)

        var errorDescription: String? {
            switch self {
            case .unavailable(let what): "Metal could not create \(what)."
            }
        }
    }

    /// Gets the time the GPU finished copying a frame to the window (0 if it did not), and an error text.
    typealias CopyCompletion = @Sendable (Double, String?) -> Void

    /// One rectangle, laid out as the shader expects it.
    private struct Quad {
        var frame: SIMD4<Float>                 // x, y, width, height in frame pixels
        var uv = SIMD4<Float>(0, 0, 1, 1)       // x, y, width, height in the texture
        var style: SIMD4<Float>                 // x: brightness, y: 0 plain, 1 digits, 2 label
    }

    private struct Text {
        let texture: any MTLTexture
        let size: SIMD2<Float>
    }

    private let framePipeline: any MTLRenderPipelineState
    private let screenPipeline: any MTLRenderPipelineState
    private let generatorQueue: any MTLCommandQueue
    private let displayQueue: any MTLCommandQueue
    private let digits: Text
    private let label: Text

    init(device: any MTLDevice, screenFormat: MTLPixelFormat) throws {
        // Compiled at start from source, so building needs no separate Metal toolchain.
        let library = try device.makeLibrary(source: Self.shaders, options: nil)

        func pipeline(_ vertex: String, _ fragment: String, _ format: MTLPixelFormat) throws -> any MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = format
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        framePipeline = try pipeline("frameVertex", "frameFragment", .r8Unorm)
        screenPipeline = try pipeline("screenVertex", "screenFragment", screenFormat)

        guard let generatorQueue = device.makeCommandQueue(), let displayQueue = device.makeCommandQueue() else {
            throw Failure.unavailable("a command queue")
        }
        self.generatorQueue = generatorQueue
        self.displayQueue = displayQueue

        digits = try Self.makeText("0123456789", size: 360, device: device)
        label = try Self.makeText("frame:", size: 130, device: device)
    }

    // MARK: Generating

    /// Draws one frame. `completion` gets an error text, or nil, once the GPU has finished.
    func generate(_ frame: FrameBuffer.Frame, row: CodeRow, completion: @escaping @Sendable (String?) -> Void) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = frame.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store

        guard let commands = generatorQueue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            completion("Metal could not start drawing frame \(frame.number).")
            return
        }

        let quads = quads(number: frame.number, row: row)
        encoder.setRenderPipelineState(framePipeline)
        encoder.setVertexBytes(quads, length: MemoryLayout<Quad>.stride * quads.count, index: 0)
        encoder.setFragmentTexture(digits.texture, index: 0)
        encoder.setFragmentTexture(label.texture, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: quads.count)
        encoder.endEncoding()

        commands.addCompletedHandler { commands in
            completion(commands.error.map { "The GPU failed on a frame: \($0.localizedDescription)" })
        }
        commands.commit()
    }

    private func quads(number: Int, row: CodeRow) -> [Quad] {
        let white = SIMD4<Float>(1, 0, 0, 0)
        let black = SIMD4<Float>(0, 0, 0, 0)
        let width = Float(FrameLayout.width)
        var quads: [Quad] = []

        // "frame:" at the top.
        quads.append(Quad(frame: SIMD4((width - label.size.x) / 2, FrameLayout.labelTop, label.size.x, label.size.y),
                          style: SIMD4(1, 2, 0, 0)))

        // The number.
        let text = Array(String(number).utf8)
        let digitWidth = digits.size.x / 10
        let scale = min(1, (width - 160) / (digitWidth * Float(text.count)))
        let size = SIMD2(digitWidth, digits.size.y) * scale
        let left = (width - size.x * Float(text.count)) / 2
        let top = FrameLayout.numberCentre(row) - size.y / 2
        for (index, character) in text.enumerated() {
            quads.append(Quad(frame: SIMD4(left + size.x * Float(index), top, size.x, size.y),
                              uv: SIMD4(Float(character - 48) / 10, 0, 0.1, 1),
                              style: SIMD4(1, 1, 0, 0)))
        }

        // The row of squares.
        let square = FrameLayout.square
        let rowTop = FrameLayout.rowTop(row)
        let rowLeft = (width - square * Float(FrameCode.squareCount)) / 2
        for (index, isWhite) in FrameCode.squares(for: number).enumerated() where isWhite {
            quads.append(Quad(frame: SIMD4(rowLeft + square * Float(index), rowTop, square, square), style: white))
        }

        // A marker at both ends: a white square, a black one inside it, a white one inside that.
        let centreY = rowTop + square / 2
        for centreX in [rowLeft / 2, width - rowLeft / 2] {
            for (side, style) in [(FrameLayout.marker, white), (FrameLayout.marker * 2 / 3, black), (FrameLayout.marker / 3, white)] {
                quads.append(Quad(frame: SIMD4(centreX - side / 2, centreY - side / 2, side, side), style: style))
            }
        }
        return quads
    }

    // MARK: Displaying

    /// Copies a frame to the window, with its proportions kept, and presents it.
    func show(_ texture: any MTLTexture, on drawable: any CAMetalDrawable, completion: @escaping CopyCompletion) {
        let black = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        present(on: drawable, clear: black, completion: completion) { encoder in
            let target = SIMD2(Double(drawable.texture.width), Double(drawable.texture.height))
            let source = SIMD2(Double(FrameLayout.width), Double(FrameLayout.height))
            let scale = min(target.x / source.x, target.y / source.y)
            let size = SIMD2((source.x * scale).rounded(), (source.y * scale).rounded())
            encoder.setViewport(MTLViewport(originX: ((target.x - size.x) / 2).rounded(.down),
                                            originY: ((target.y - size.y) / 2).rounded(.down),
                                            width: size.x, height: size.y, znear: 0, zfar: 1))
            encoder.setRenderPipelineState(self.screenPipeline)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }

    /// The error screen.
    func showRed(on drawable: any CAMetalDrawable) {
        present(on: drawable, clear: MTLClearColor(red: 1, green: 0, blue: 0, alpha: 1), completion: { _, _ in }, draw: { _ in })
    }

    private func present(on drawable: any CAMetalDrawable, clear: MTLClearColor,
                         completion: @escaping CopyCompletion,
                         draw: (any MTLRenderCommandEncoder) -> Void) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = clear
        pass.colorAttachments[0].storeAction = .store

        guard let commands = displayQueue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            completion(0, "Metal could not start copying the frame to the window")
            return
        }
        draw(encoder)
        encoder.endEncoding()
        commands.addCompletedHandler { commands in
            let error = commands.error.map { "the GPU failed to copy it to the window: \($0.localizedDescription)" }
            completion(error == nil ? commands.gpuEndTime : 0, error)
        }
        commands.present(drawable)
        commands.commit()
    }

    // MARK: Text

    /// Draws a text once into a texture, white on black, cut to the height of the digits.
    private static func makeText(_ string: String, size: CGFloat, device: any MTLDevice) throws -> Text {
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .bold)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: string, attributes: [.font: font, .foregroundColor: NSColor.white]))
        let padding = (size * 0.08).rounded(.up)
        let width = Int(CTLineGetTypographicBounds(line, nil, nil, nil).rounded(.up))
        let height = Int((font.capHeight + padding * 2).rounded(.up))

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let texture = device.makeTexture(descriptor: descriptor) else {
            throw Failure.unavailable("the text of the frames")
        }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.textPosition = CGPoint(x: 0, y: padding)
        CTLineDraw(line, context)
        guard let pixels = context.data else { throw Failure.unavailable("the text of the frames") }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: pixels, bytesPerRow: context.bytesPerRow)
        return Text(texture: texture, size: SIMD2(Float(width), Float(height)))
    }

    // MARK: Shaders

    private static let shaders = """
    #include <metal_stdlib>
    using namespace metal;

    constexpr sampler smooth(filter::linear, address::clamp_to_edge);

    struct Quad { float4 frame; float4 uv; float4 style; };
    struct FramePoint { float4 position [[position]]; float2 uv; float4 style [[flat]]; };

    vertex FramePoint frameVertex(uint corner [[vertex_id]], uint index [[instance_id]],
                                  constant Quad *quads [[buffer(0)]]) {
        Quad quad = quads[index];
        float2 unit = float2(corner & 1, corner >> 1);
        float2 pixel = quad.frame.xy + unit * quad.frame.zw;
        FramePoint out;
        out.position = float4(pixel.x / \(FrameLayout.width).0 * 2 - 1, 1 - pixel.y / \(FrameLayout.height).0 * 2, 0, 1);
        out.uv = quad.uv.xy + unit * quad.uv.zw;
        out.style = quad.style;
        return out;
    }

    fragment float4 frameFragment(FramePoint in [[stage_in]],
                                  texture2d<float> digits [[texture(0)]],
                                  texture2d<float> label [[texture(1)]]) {
        float value = in.style.x;
        if (in.style.y == 1) { value *= digits.sample(smooth, in.uv).r; }
        if (in.style.y == 2) { value *= label.sample(smooth, in.uv).r; }
        return float4(value, value, value, 1);
    }

    struct ScreenPoint { float4 position [[position]]; float2 uv; };

    vertex ScreenPoint screenVertex(uint corner [[vertex_id]]) {
        float2 unit = float2(corner & 1, corner >> 1);
        ScreenPoint out;
        out.position = float4(unit.x * 2 - 1, 1 - unit.y * 2, 0, 1);
        out.uv = unit;
        return out;
    }

    fragment float4 screenFragment(ScreenPoint in [[stage_in]], texture2d<float> frame [[texture(0)]]) {
        float value = frame.sample(smooth, in.uv).r;
        return float4(value, value, value, 1);
    }
    """
}
