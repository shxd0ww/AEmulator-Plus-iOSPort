// Guest screen on the GPU: the engine hands over XRGB8888 scanout, Metal uploads it into a
// bgra8 texture and draws a full-screen quad. Aspect fitting matches the software path.
#if canImport(MetalKit)
import Foundation
import MetalKit
import SwiftUI

final class GuestScreenView: MTKView {
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var texture: MTLTexture?
    private var textureSize = (width: 0, height: 0)
    private var guestAspect: CGFloat = 9.0 / 16.0
    weak var engine: EngineBridge?

    init(engine: EngineBridge) {
        let device = MTLCreateSystemDefaultDevice()
        super.init(frame: .zero, device: device)
        self.engine = engine
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        isOpaque = true
        enableSetNeedsDisplay = false
        isPaused = false
        preferredFramesPerSecond = 60
        delegate = self
        queue = device?.makeCommandQueue()
        pipeline = Self.makePipeline(device: device, pixelFormat: colorPixelFormat)
        clearColor = MTLClearColorMake(0, 0, 0, 1)
    }

    required init(coder: NSCoder) { fatalError("not used") }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 position; float2 uv; };
    vertex Vertex screen_vertex(uint vid [[vertex_id]],
                                constant float2 &scale [[buffer(0)]]) {
        float2 corners[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
        float2 uvs[4] = { float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0) };
        Vertex out;
        out.position = float4(corners[vid] * scale, 0, 1);
        out.uv = uvs[vid];
        return out;
    }
    fragment float4 screen_fragment(Vertex in [[stage_in]],
                                    texture2d<float> tex [[texture(0)]]) {
        constexpr sampler s(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
        return tex.sample(s, in.uv);
    }
    """

    private static func makePipeline(device: MTLDevice?, pixelFormat: MTLPixelFormat) -> MTLRenderPipelineState? {
        guard let device else { return nil }
        guard let library = try? device.makeLibrary(source: shader, options: nil),
              let vertex = library.makeFunction(name: "screen_vertex"),
              let fragment = library.makeFunction(name: "screen_fragment") else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    private func upload(width: Int, height: Int) -> MTLTexture? {
        guard let device else { return nil }
        if texture == nil || textureSize != (width, height) {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            descriptor.usage = .shaderRead
            texture = device.makeTexture(descriptor: descriptor)
            textureSize = (width, height)
            guestAspect = CGFloat(width) / CGFloat(max(height, 1))
        }
        guard let engine, let pixels = engine.gpuPixels() else { return nil }
        texture?.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                         withBytes: pixels, bytesPerRow: width * 4)
        return texture
    }
}

extension GuestScreenView: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let engine, let queue, let pipeline,
              let drawable = currentDrawable,
              let pass = currentRenderPassDescriptor else { return }
        var width = 0
        var height = 0
        guard let size = engine.gpuSize(), size.width > 0 else { return }
        width = size.width
        height = size.height
        guard let texture = upload(width: width, height: height) else { return }

        // Fit the guest scanout inside the drawable without stretching.
        let viewAspect = drawableSize.width / max(drawableSize.height, 1)
        var scale = SIMD2<Float>(1, 1)
        if guestAspect > viewAspect {
            scale.y = Float(viewAspect / guestAspect)
        } else {
            scale.x = Float(guestAspect / viewAspect)
        }

        let command = queue.makeCommandBuffer()
        let encoder = command?.makeRenderCommandEncoder(descriptor: pass)
        encoder?.setRenderPipelineState(pipeline)
        encoder?.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
        encoder?.setFragmentTexture(texture, index: 0)
        encoder?.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder?.endEncoding()
        command?.present(drawable)
        command?.commit()
    }
}

struct MetalScreen: UIViewRepresentable {
    let engine: EngineBridge

    func makeUIView(context: Context) -> GuestScreenView {
        GuestScreenView(engine: engine)
    }

    func updateUIView(_ view: GuestScreenView, context: Context) {
        view.engine = engine
    }

    static var isAvailable: Bool { MTLCreateSystemDefaultDevice() != nil }
}
#endif
