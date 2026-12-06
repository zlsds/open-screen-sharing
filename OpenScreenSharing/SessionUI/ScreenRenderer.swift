import Atomics
import CoreGraphics
import CoreVideo
import Metal
import QuartzCore

final class ScreenRenderer {
    private static let commonShaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct QuadVertex {
            float4 position [[position]];
            float2 textureCoordinate;
            float4 uvBounds [[flat]];
        };

        static float3 sRGBToPQ(float3 encoded) {
            float3 linear = select(pow((encoded + 0.055) / 1.055, 2.4), encoded / 12.92, encoded <= 0.04045);
            float3x3 sRGBToDisplayP3 = float3x3(
                float3(0.82246197, 0.03319420, 0.01708263), float3(0.17753803, 0.96680580, 0.07239744), float3(0, 0, 0.91051993));
            float3 scaled = pow(sRGBToDisplayP3 * linear * 0.01, 0.1593017578125);
            return pow((0.8359375 + 18.8515625 * scaled) / (1 + 18.6875 * scaled), 78.84375);
        }

        static float3 pqToLinear(float3 pq) {
            float3 p = pow(max(pq, 0.0), 1.0 / 78.84375);
            return pow(max(p - 0.8359375, 0.0) / max(18.8515625 - 18.6875 * p, 1e-6), 1.0 / 0.1593017578125);
        }

        static float3 linearToPQ(float3 linear) {
            float3 scaled = pow(max(linear, 0.0), 0.1593017578125);
            return pow((0.8359375 + 18.8515625 * scaled) / (1.0 + 18.6875 * scaled), 78.84375);
        }

        static float3 hlgToLinear10000(float3 hlg, float3 lumaWeights) {
            float3 e = saturate(hlg);
            float3 scene = select((exp((e - 0.55991073) / 0.17883277) + 0.28466892) / 12.0, (e * e) / 3.0, e <= 0.5);
            float ys = max(dot(scene, lumaWeights), 1e-6);
            return scene * pow(ys, 0.2) * 0.1;
        }

        """

    private static let shaderSource =
        commonShaderSource + """

        struct QuadUniforms {
            float4 rect;
            float4 textureRect;
        };

        struct YCbCrUniforms {
            float4 col0;
            float4 col1;
            float4 col2;
            uint4 flags;
        };

        vertex QuadVertex quadVertex(uint vertexID [[vertex_id]], constant QuadUniforms &quad [[buffer(0)]]) {
            float2 corner = float2(vertexID & 1, vertexID >> 1);
            QuadVertex out;
            out.position = float4(mix(quad.rect.xy, quad.rect.zw, corner), 0, 1);
            out.textureCoordinate = mix(quad.textureRect.xy, quad.textureRect.zw, corner);
            out.uvBounds = float4(min(quad.textureRect.xy, quad.textureRect.zw), max(quad.textureRect.xy, quad.textureRect.zw));
            return out;
        }

        static inline float2 clampUV(float2 uv, float4 bounds, float2 texSize) {
            float2 halfTexel = 0.5 / max(texSize, float2(1.0));
            float2 lo = bounds.xy + halfTexel;
            float2 hi = bounds.zw - halfTexel;
            return select(clamp(uv, lo, hi), 0.5 * (bounds.xy + bounds.zw), lo > hi);
        }

        static inline float3 ycbcrToLinearDisplayP3(float y, float2 cbcr, constant YCbCrUniforms &params) {
            float3 rgb = params.col0.xyz * y + params.col1.xyz * cbcr.x + params.col2.xyz * cbcr.y;
            if (params.flags.x == 1u) {
                float3 linear2020 = pqToLinear(saturate(rgb));
                float3x3 bt2020ToDisplayP3 = float3x3(
                    float3(1.34357825, -0.06529745, 0.00282179),
                    float3(-0.28217967, 1.07578792, -0.01959849),
                    float3(-0.06139858, -0.01049046, 1.01677671));
                return max(bt2020ToDisplayP3 * linear2020, 0.0);
            } else if (params.flags.x == 2u) {
                float3 linear2020 = hlgToLinear10000(rgb, float3(0.2627, 0.6780, 0.0593));
                float3x3 bt2020ToDisplayP3 = float3x3(
                    float3(1.34357825, -0.06529745, 0.00282179),
                    float3(-0.28217967, 1.07578792, -0.01959849),
                    float3(-0.06139858, -0.01049046, 1.01677671));
                return max(bt2020ToDisplayP3 * linear2020, 0.0);
            } else {
                float3 linearP3 = hlgToLinear10000(rgb, float3(0.22897456, 0.69173852, 0.07928691));
                return max(linearP3, 0.0);
            }
        }

        fragment float4 screenFragment(QuadVertex in [[stage_in]], texture2d<float> texture [[texture(0)]], sampler textureSampler [[sampler(0)]]) {
            float2 dx = dfdx(in.textureCoordinate);
            float2 dy = dfdy(in.textureCoordinate);
            float2 texSize = float2(texture.get_width(), texture.get_height());
            float footprint = max(length(dx * texSize), length(dy * texSize));
            if (footprint > 1.25) {
                float2 ox = 0.25 * dx;
                float2 oy = 0.25 * dy;
                float2 uv0 = clampUV(in.textureCoordinate - ox - oy, in.uvBounds, texSize);
                float2 uv1 = clampUV(in.textureCoordinate + ox - oy, in.uvBounds, texSize);
                float2 uv2 = clampUV(in.textureCoordinate - ox + oy, in.uvBounds, texSize);
                float2 uv3 = clampUV(in.textureCoordinate + ox + oy, in.uvBounds, texSize);
                float3 rgb = 0.25 * (
                    texture.sample(textureSampler, uv0).rgb +
                    texture.sample(textureSampler, uv1).rgb +
                    texture.sample(textureSampler, uv2).rgb +
                    texture.sample(textureSampler, uv3).rgb
                );
                return float4(rgb, 1);
            }
            return float4(texture.sample(textureSampler, in.textureCoordinate).rgb, 1);
        }

        fragment float4 screenFragmentYCbCr(
            QuadVertex in [[stage_in]],
            texture2d<float> lumaTexture [[texture(0)]],
            texture2d<float> chromaTexture [[texture(1)]],
            sampler lumaSampler [[sampler(0)]],
            sampler chromaSampler [[sampler(1)]],
            constant YCbCrUniforms &params [[buffer(0)]]
        ) {
            if (params.flags.y != 0u) {
                float2 dx = dfdx(in.textureCoordinate);
                float2 dy = dfdy(in.textureCoordinate);
                float2 lumaSize = float2(lumaTexture.get_width(), lumaTexture.get_height());
                float2 ox = 0.25 * dx;
                float2 oy = 0.25 * dy;
                float2 luv0 = clampUV(in.textureCoordinate - ox - oy, in.uvBounds, lumaSize);
                float2 luv1 = clampUV(in.textureCoordinate + ox - oy, in.uvBounds, lumaSize);
                float2 luv2 = clampUV(in.textureCoordinate - ox + oy, in.uvBounds, lumaSize);
                float2 luv3 = clampUV(in.textureCoordinate + ox + oy, in.uvBounds, lumaSize);
                float2 cuv0 = luv0;
                float2 cuv1 = luv1;
                float2 cuv2 = luv2;
                float2 cuv3 = luv3;
                if (params.flags.z != 0u) {
                    float2 chromaSize = float2(chromaTexture.get_width(), chromaTexture.get_height());
                    cuv0 = clampUV(in.textureCoordinate - ox - oy, in.uvBounds, chromaSize);
                    cuv1 = clampUV(in.textureCoordinate + ox - oy, in.uvBounds, chromaSize);
                    cuv2 = clampUV(in.textureCoordinate - ox + oy, in.uvBounds, chromaSize);
                    cuv3 = clampUV(in.textureCoordinate + ox + oy, in.uvBounds, chromaSize);
                }
                float2 chromaOffset = float2(params.col1.w, params.col2.w);
                if (params.flags.x != 0u) {
                    float3 lin0 = ycbcrToLinearDisplayP3(lumaTexture.sample(lumaSampler, luv0).r - params.col0.w, chromaTexture.sample(chromaSampler, cuv0).rg - chromaOffset, params);
                    float3 lin1 = ycbcrToLinearDisplayP3(lumaTexture.sample(lumaSampler, luv1).r - params.col0.w, chromaTexture.sample(chromaSampler, cuv1).rg - chromaOffset, params);
                    float3 lin2 = ycbcrToLinearDisplayP3(lumaTexture.sample(lumaSampler, luv2).r - params.col0.w, chromaTexture.sample(chromaSampler, cuv2).rg - chromaOffset, params);
                    float3 lin3 = ycbcrToLinearDisplayP3(lumaTexture.sample(lumaSampler, luv3).r - params.col0.w, chromaTexture.sample(chromaSampler, cuv3).rg - chromaOffset, params);
                    return float4(linearToPQ(0.25 * (lin0 + lin1 + lin2 + lin3)), 1.0);
                }
                float y = 0.25 * (
                    lumaTexture.sample(lumaSampler, luv0).r +
                    lumaTexture.sample(lumaSampler, luv1).r +
                    lumaTexture.sample(lumaSampler, luv2).r +
                    lumaTexture.sample(lumaSampler, luv3).r
                ) - params.col0.w;
                float2 cbcr = 0.25 * (
                    chromaTexture.sample(chromaSampler, cuv0).rg +
                    chromaTexture.sample(chromaSampler, cuv1).rg +
                    chromaTexture.sample(chromaSampler, cuv2).rg +
                    chromaTexture.sample(chromaSampler, cuv3).rg
                ) - chromaOffset;
                float3 rgb = saturate(params.col0.xyz * y + params.col1.xyz * cbcr.x + params.col2.xyz * cbcr.y);
                return float4(rgb, 1.0);
            }
            float y = lumaTexture.sample(lumaSampler, in.textureCoordinate).r - params.col0.w;
            float2 cbcr = chromaTexture.sample(chromaSampler, in.textureCoordinate).rg - float2(params.col1.w, params.col2.w);
            if (params.flags.x != 0u) {
                return float4(linearToPQ(ycbcrToLinearDisplayP3(y, cbcr, params)), 1.0);
            }
            float3 rgb = saturate(params.col0.xyz * y + params.col1.xyz * cbcr.x + params.col2.xyz * cbcr.y);
            return float4(rgb, 1.0);
        }

        fragment float4 blackFragment(QuadVertex in [[stage_in]]) {
            return float4(0, 0, 0, 1);
        }

        fragment float4 cursorFragment(QuadVertex in [[stage_in]], texture2d<float> texture [[texture(0)]], sampler textureSampler [[sampler(0)]]) {
            return texture.sample(textureSampler, in.textureCoordinate);
        }

        fragment float4 maskedCursorFragment(
            QuadVertex in [[stage_in]], texture2d<float> texture [[texture(0)]], texture2d<float> inversion [[texture(1)]],
            sampler textureSampler [[sampler(0)]]
        ) {
            return texture.sample(textureSampler, in.textureCoordinate) * (1 - inversion.sample(textureSampler, in.textureCoordinate).r);
        }

        fragment float4 cursorInversionFragment(
            QuadVertex in [[stage_in]], texture2d<float> inversion [[texture(1)]], sampler textureSampler [[sampler(0)]]
        ) {
            return float4(inversion.sample(textureSampler, in.textureCoordinate).r);
        }

        fragment float4 cursorFragmentPQ(QuadVertex in [[stage_in]], texture2d<float> texture [[texture(0)]], sampler textureSampler [[sampler(0)]]) {
            float4 color = texture.sample(textureSampler, in.textureCoordinate);
            if (color.a <= 0) {
                return float4(0);
            }
            return float4(sRGBToPQ(color.rgb / color.a) * color.a, color.a);
        }

        fragment float4 pointerFallbackFragment(
            QuadVertex in [[stage_in]], texture2d<float> texture [[texture(0)]], sampler textureSampler [[sampler(0)]]
        ) {
            float2 coverage = texture.sample(textureSampler, in.textureCoordinate).rg;
            float alpha = max(coverage.r, coverage.g) * 0.6;
            return float4(float3(0.5 * alpha), alpha);
        }
        """

    private static let pointerShaderSource =
        commonShaderSource + """
        struct PointerMaterial {
            float4 body[4];
            float4 accessory[4];
        };

        static float3 pointerBackdrop(float3 backdrop, float coverage, constant float4 *matrix) {
            float4 tinted = saturate(matrix[0] * backdrop.r + matrix[1] * backdrop.g + matrix[2] * backdrop.b + matrix[3]);
            return mix(backdrop, tinted.rgb, tinted.a * coverage);
        }

        fragment float4 pointerFragment(
            QuadVertex in [[stage_in]], float4 destination [[color(0)]], texture2d<float> texture [[texture(0)]],
            sampler textureSampler [[sampler(0)]], constant PointerMaterial &material [[buffer(0)]]
        ) {
            float2 coverage = texture.sample(textureSampler, in.textureCoordinate).rg;
            float3 color = pointerBackdrop(destination.rgb, coverage.g, material.accessory);
            return float4(pointerBackdrop(color, coverage.r, material.body), 1);
        }

        fragment float4 pointerFragmentPQ(
            QuadVertex in [[stage_in]], float4 destination [[color(0)]], texture2d<float> texture [[texture(0)]],
            sampler textureSampler [[sampler(0)]], constant PointerMaterial &material [[buffer(0)]]
        ) {
            float2 coverage = texture.sample(textureSampler, in.textureCoordinate).rg;
            if (coverage.r <= 0 && coverage.g <= 0) {
                return destination;
            }
            float3 p = pow(max(destination.rgb, 0), 1 / 78.84375);
            float3 linear = pow(max(p - 0.8359375, 0) / (18.8515625 - 18.6875 * p), 1 / 0.1593017578125) * 100;
            float3x3 displayP3ToSRGB = float3x3(
                float3(1.22494017, -0.04205696, -0.01963755), float3(-0.22494017, 1.04205696, -0.07863604), float3(0, 0, 1.09827360));
            linear = saturate(displayP3ToSRGB * linear);
            float3 backdrop = select(1.055 * pow(linear, 1 / 2.4) - 0.055, linear * 12.92, linear <= 0.0031308);
            float3 color = pointerBackdrop(backdrop, coverage.g, material.accessory);
            return float4(sRGBToPQ(pointerBackdrop(color, coverage.r, material.body)), 1);
        }
        """

    private struct Pipelines {
        var screen: MTLRenderPipelineState
        var screenYCbCr: MTLRenderPipelineState
        var black: MTLRenderPipelineState
        var cursor: MTLRenderPipelineState
        var maskedCursor: MTLRenderPipelineState?
        var cursorInversion: MTLRenderPipelineState?
        var pointer: MTLRenderPipelineState
        var pointerReadsBackdrop: Bool
    }

    private struct QuadUniforms {
        var rect: SIMD4<Float>
        var textureRect: SIMD4<Float>
    }

    private nonisolated struct YCbCrUniforms: Equatable, Sendable {
        var col0: SIMD4<Float>
        var col1: SIMD4<Float>
        var col2: SIMD4<Float>
        var flags: SIMD4<UInt32>
    }

    private nonisolated struct ImageTexture: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let lumaReference: CVMetalTexture
        let lumaTexture: MTLTexture
        let chromaReference: CVMetalTexture?
        let chromaTexture: MTLTexture?
        var ycbcr: YCbCrUniforms?
        let isSubsampledChroma: Bool
    }

    private nonisolated struct ColorAttachments: Equatable {
        var pixelFormat: OSType = 0
        var matrix: CFString?
        var transfer: CFString?
        var primaries: CFString?
        var hasCustomColorAttachments = false

        static func == (lhs: ColorAttachments, rhs: ColorAttachments) -> Bool {
            lhs.pixelFormat == rhs.pixelFormat
                && lhs.hasCustomColorAttachments == rhs.hasCustomColorAttachments
                && cfEqual(lhs.matrix, rhs.matrix)
                && cfEqual(lhs.transfer, rhs.transfer)
                && cfEqual(lhs.primaries, rhs.primaries)
        }

        private static func cfEqual(_ lhs: CFString?, _ rhs: CFString?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): true
            case let (a?, b?): a === b || CFEqual(a, b)
            default: false
            }
        }
    }

    private static let textureCacheFlushInterval = 60
    private static let maxCachedCursorTextures = 16
    private static let fullTexture = SIMD4<Float>(0, 0, 1, 1)
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let displayP3PQ = CGColorSpace(name: CGColorSpace.displayP3_PQ)
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let standardPipelines: Pipelines
    private let hdrPipelines: Pipelines
    private var isHDR = false
    private var colorSpaceName: CFString?
    private var colorSpaceBuffer: CVPixelBuffer?
    private var cachedColorAttachments: ColorAttachments?
    private var cachedYCbCrAttachments: ColorAttachments?
    private var cachedYCbCrUniforms: YCbCrUniforms?
    private var cachedYCbCrFormat: OSType = 0
    private var lastColorConfigEpoch = -1
    private var lastColorConfigFormat: OSType = 0
    private var lastColorConfigWidth = 0
    private var lastColorConfigHeight = 0
    private var didConfigureColorSpace = false
    private let linearSampler: MTLSamplerState
    private let nearestSampler: MTLSamplerState
    private let mipmappedSampler: MTLSamplerState
    private let renderPass = MTLRenderPassDescriptor()
    private var textureCache: CVMetalTextureCache?
    private var textureCacheCreates = 0
    private var lastTextureFormat: OSType = 0
    private var lastTextureWidth = 0
    private var lastTextureHeight = 0
    private var screenTexture: ImageTexture?
    private var stripTextures: [ImageTexture] = []
    private var pointerUniforms: (material: CursorMaterial, lightBody: Bool, bytes: [SIMD4<Float>])?
    private var cursorTextures: [(image: CGImage, texture: MTLTexture)] = []

    init(layer: CAMetalLayer) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw MessageError("MTLCreateSystemDefaultDevice returned no device") }
        guard let commandQueue = device.makeCommandQueue() else { throw MessageError("MTLDevice returned no command queue") }
        let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        self.device = device
        self.commandQueue = commandQueue
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        #if os(iOS)
        layer.maximumDrawableCount = 3
        #elseif os(macOS)
        layer.displaySyncEnabled = true
        #endif

        let pointerLibrary = try? device.makeLibrary(source: Self.pointerShaderSource, options: nil)

        func makePipelines(pixelFormat: MTLPixelFormat, cursorFunction: String, pointerFunction: String, invertsCursor: Bool) throws -> Pipelines {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "quadVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "screenFragment")
            descriptor.colorAttachments[0].pixelFormat = pixelFormat
            let screen = try device.makeRenderPipelineState(descriptor: descriptor)
            descriptor.fragmentFunction = library.makeFunction(name: "screenFragmentYCbCr")
            let screenYCbCr = try device.makeRenderPipelineState(descriptor: descriptor)
            descriptor.fragmentFunction = library.makeFunction(name: "blackFragment")
            let black = try device.makeRenderPipelineState(descriptor: descriptor)
            var backdropPointer: MTLRenderPipelineState?
            if let function = pointerLibrary?.makeFunction(name: pointerFunction) {
                descriptor.fragmentFunction = function
                backdropPointer = try? device.makeRenderPipelineState(descriptor: descriptor)
            }
            descriptor.fragmentFunction = library.makeFunction(name: cursorFunction)
            let attachment = descriptor.colorAttachments[0]!
            attachment.isBlendingEnabled = true
            attachment.sourceRGBBlendFactor = .one
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            let cursor = try device.makeRenderPipelineState(descriptor: descriptor)
            let pointer: MTLRenderPipelineState
            if let backdropPointer {
                pointer = backdropPointer
            } else {
                descriptor.fragmentFunction = library.makeFunction(name: "pointerFallbackFragment")
                pointer = try device.makeRenderPipelineState(descriptor: descriptor)
            }
            var pipelines = Pipelines(
                screen: screen, screenYCbCr: screenYCbCr, black: black, cursor: cursor, pointer: pointer, pointerReadsBackdrop: backdropPointer != nil)
            guard invertsCursor else { return pipelines }
            descriptor.fragmentFunction = library.makeFunction(name: "maskedCursorFragment")
            pipelines.maskedCursor = try device.makeRenderPipelineState(descriptor: descriptor)
            descriptor.fragmentFunction = library.makeFunction(name: "cursorInversionFragment")
            attachment.sourceRGBBlendFactor = .oneMinusDestinationColor
            attachment.destinationRGBBlendFactor = .oneMinusSourceColor
            attachment.sourceAlphaBlendFactor = .zero
            attachment.destinationAlphaBlendFactor = .one
            pipelines.cursorInversion = try device.makeRenderPipelineState(descriptor: descriptor)
            return pipelines
        }
        standardPipelines = try makePipelines(
            pixelFormat: .bgra8Unorm, cursorFunction: "cursorFragment", pointerFunction: "pointerFragment", invertsCursor: true)
        hdrPipelines = try makePipelines(
            pixelFormat: .rgba16Float, cursorFunction: "cursorFragmentPQ", pointerFunction: "pointerFragmentPQ", invertsCursor: false)

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        linearSampler = device.makeSamplerState(descriptor: samplerDescriptor)!
        samplerDescriptor.magFilter = .nearest
        nearestSampler = device.makeSamplerState(descriptor: samplerDescriptor)!
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.mipFilter = .linear
        mipmappedSampler = device.makeSamplerState(descriptor: samplerDescriptor)!
        renderPass.colorAttachments[0].loadAction = .clear
        renderPass.colorAttachments[0].storeAction = .store
        renderPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        let status = CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        guard status == kCVReturnSuccess else { throw MessageError("CVMetalTextureCacheCreate", status: status) }
    }

    struct Frame {
        var pixelBuffer: CVPixelBuffer?
        var framebuffer: Framebuffer?
        var strips: [CVPixelBuffer?]
        var stripHeight: Int
        var canvasHeight: Int
        var imageRect: CGRect
        var cursor: CursorShape?
        var cursorRect: CGRect?
        var cursorShownBySystem: Bool
        var cursorOverDarkBackdrop: Bool?
        var viewSize: CGSize
        var pixelsPerImagePixel: CGFloat
        var pixelsPerCursorPixel: CGFloat
        var loupe: LoupeSpot?
        var presentationEpoch: Int = 0
    }

    func render(
        _ frame: Frame, in layer: CAMetalLayer,
        minimumPresentDuration: CFTimeInterval? = nil,
        presented: (@Sendable (_ time: CFTimeInterval, _ composited: Bool) -> Void)?,
        failed: @escaping @Sendable () -> Void,
        onDrawableWait: ((_ milliseconds: Double) -> Void)? = nil
    ) -> Bool {
        let primaryBuffer = frame.pixelBuffer ?? frame.strips.first.flatMap { $0 }
        var primaryAttachments: ColorAttachments?
        var shouldConfigureLayer = false
        var colorAttachmentsChanged = false
        if let primaryBuffer {
            let fmt = CVPixelBufferGetPixelFormatType(primaryBuffer)
            let w = CVPixelBufferGetWidth(primaryBuffer)
            let h = CVPixelBufferGetHeight(primaryBuffer)
            let metadataChanged =
                !didConfigureColorSpace
                || frame.presentationEpoch != lastColorConfigEpoch
                || fmt != lastColorConfigFormat
                || w != lastColorConfigWidth
                || h != lastColorConfigHeight
            if metadataChanged || primaryBuffer !== colorSpaceBuffer {
                let attachments = Self.readColorAttachments(primaryBuffer)
                primaryAttachments = attachments
                let matchesCached =
                    !metadataChanged
                    && !attachments.hasCustomColorAttachments
                    && CVImageBufferGetColorSpace(primaryBuffer) == nil
                    && cachedColorAttachments == attachments
                if !matchesCached {
                    shouldConfigureLayer = true
                    colorAttachmentsChanged = metadataChanged || cachedColorAttachments != attachments
                }
            }
        } else if !didConfigureColorSpace || colorSpaceBuffer != nil {
            shouldConfigureLayer = true
        }
        guard updateImageTextures(
            for: frame,
            primaryAttachments: primaryAttachments,
            refreshExistingUniforms: colorAttachmentsChanged
        ) else { return false }
        let screenTexture = self.screenTexture
        let stripTextures = self.stripTextures
        if shouldConfigureLayer {
            configure(
                layer,
                for: screenTexture?.buffer ?? stripTextures.first?.buffer,
                epoch: frame.presentationEpoch,
                attachments: primaryAttachments
            )
        } else if let primaryBuffer {
            colorSpaceBuffer = primaryBuffer
        }
        let pipelines = isHDR ? hdrPipelines : standardPipelines
        var drawnCursor: (texture: MTLTexture, inversion: MTLTexture?, rect: CGRect, sampler: MTLSamplerState, material: CursorMaterial?)?
        if let cursor = frame.cursor, let cursorRect = frame.cursorRect, !frame.cursorShownBySystem || frame.loupe != nil {
            let mipmapped = cursor.scale > 1
            guard let texture = texture(for: cursor.image, mipmapped: mipmapped) else { return false }
            var inversion: MTLTexture?
            if let image = cursor.inversion {
                guard let texture = self.texture(for: image, mipmapped: false) else { return false }
                inversion = texture
            }
            drawnCursor = (
                texture, inversion, cursorRect, mipmapped ? mipmappedSampler : sampler(pixelsPerTexel: frame.pixelsPerCursorPixel), cursor.material
            )
        }
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return false }
        let drawableStart = CACurrentMediaTime()
        let drawable = layer.nextDrawable()
        let drawableWaitMs = (CACurrentMediaTime() - drawableStart) * 1000
        onDrawableWait?(drawableWaitMs)
        guard let drawable else { return false }
        let attachment = renderPass.colorAttachments[0]!
        let stripsCoverCanvas =
            !stripTextures.isEmpty
            && frame.canvasHeight > 0
            && frame.stripHeight > 0
            && stripTextures.count * frame.stripHeight >= frame.canvasHeight
        let coversDrawable =
            (screenTexture != nil || stripsCoverCanvas)
            && frame.imageRect.minX <= 0
            && frame.imageRect.minY <= 0
            && frame.imageRect.maxX >= frame.viewSize.width
            && frame.imageRect.maxY >= frame.viewSize.height
        attachment.loadAction = coversDrawable ? .dontCare : .clear
        attachment.texture = drawable.texture
        let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass)
        attachment.texture = nil
        guard let encoder = renderEncoder else { return false }
        let sampler = self.sampler(pixelsPerTexel: frame.pixelsPerImagePixel)
        let drawableScaleX = CGFloat(drawable.texture.width) / frame.viewSize.width
        let drawableScaleY = CGFloat(drawable.texture.height) / frame.viewSize.height
        var boundScreenMode = 0 // 0 = none, 1 = RGB, 2 = YCbCr
        var boundYCbCr: YCbCrUniforms?
        var boundChromaSubsampled: Bool?
        func setQuad(_ rect: CGRect, textureRect: SIMD4<Float> = ScreenRenderer.fullTexture) {
            var quad = QuadUniforms(rect: ndc(rect, in: frame.viewSize), textureRect: textureRect)
            encoder.setVertexBytes(&quad, length: MemoryLayout<QuadUniforms>.size, index: 0)
        }
        func drawImage(_ image: ImageTexture, rect: CGRect, textureRect: SIMD4<Float> = ScreenRenderer.fullTexture) {
            setQuad(rect, textureRect: textureRect)
            if let chromaTexture = image.chromaTexture, var ycbcr = image.ycbcr {
                let quadPixelWidth = max(rect.width * drawableScaleX, 1)
                let quadPixelHeight = max(rect.height * drawableScaleY, 1)
                let footprintX = CGFloat(abs(textureRect.z - textureRect.x)) * CGFloat(image.lumaTexture.width) / quadPixelWidth
                let footprintY = CGFloat(abs(textureRect.w - textureRect.y)) * CGFloat(image.lumaTexture.height) / quadPixelHeight
                ycbcr.flags.y = max(footprintX, footprintY) > 1.25 ? 1 : 0
                ycbcr.flags.z = image.isSubsampledChroma ? 1 : 0
                if boundScreenMode != 2 {
                    encoder.setRenderPipelineState(pipelines.screenYCbCr)
                    encoder.setFragmentSamplerState(sampler, index: 0)
                    boundScreenMode = 2
                    boundChromaSubsampled = nil
                    boundYCbCr = nil
                }
                if boundChromaSubsampled != image.isSubsampledChroma {
                    encoder.setFragmentSamplerState(image.isSubsampledChroma ? linearSampler : sampler, index: 1)
                    boundChromaSubsampled = image.isSubsampledChroma
                }
                if boundYCbCr != ycbcr {
                    encoder.setFragmentBytes(&ycbcr, length: MemoryLayout<YCbCrUniforms>.size, index: 0)
                    boundYCbCr = ycbcr
                }
                encoder.setFragmentTexture(image.lumaTexture, index: 0)
                encoder.setFragmentTexture(chromaTexture, index: 1)
            } else {
                if boundScreenMode != 1 {
                    encoder.setRenderPipelineState(pipelines.screen)
                    encoder.setFragmentSamplerState(sampler, index: 0)
                    boundScreenMode = 1
                }
                encoder.setFragmentTexture(image.lumaTexture, index: 0)
            }
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        func drawContent(dx: CGFloat, dy: CGFloat, drawsCursor: Bool) {
            if let screenTexture {
                drawImage(screenTexture, rect: frame.imageRect.offsetBy(dx: dx, dy: dy))
            } else if !stripTextures.isEmpty {
                let canvasHeight = CGFloat(frame.canvasHeight)
                let stripHeight = CGFloat(frame.stripHeight)
                for (band, strip) in stripTextures.enumerated() {
                    let top = CGFloat(band) * stripHeight
                    let visible = min(stripHeight, canvasHeight - top)
                    guard visible > 0 else { break }
                    let rect = CGRect(
                        x: frame.imageRect.minX + dx,
                        y: frame.imageRect.minY + frame.imageRect.height * top / canvasHeight + dy,
                        width: frame.imageRect.width,
                        height: frame.imageRect.height * visible / canvasHeight
                    )
                    drawImage(strip, rect: rect, textureRect: SIMD4<Float>(0, 0, 1, Float(visible / stripHeight)))
                }
            }
            guard drawsCursor, let drawnCursor else { return }
            boundScreenMode = 0
            setQuad(drawnCursor.rect.offsetBy(dx: dx, dy: dy))
            encoder.setFragmentTexture(drawnCursor.texture, index: 0)
            encoder.setFragmentSamplerState(drawnCursor.sampler, index: 0)
            if let material = drawnCursor.material {
                encoder.setRenderPipelineState(pipelines.pointer)
                if pipelines.pointerReadsBackdrop {
                    let lightBody = frame.cursorOverDarkBackdrop ?? material.isDarkInterface
                    if pointerUniforms?.material != material || pointerUniforms?.lightBody != lightBody {
                        let body = material.matrix(lightPointer: lightBody)
                        let accessory = material.matrix(lightPointer: material.isDarkInterface)
                        pointerUniforms = (material, lightBody, body + accessory)
                    }
                    pointerUniforms?.bytes.withUnsafeBytes {
                        encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0)
                    }
                }
            } else if let inversion = drawnCursor.inversion, let maskedCursor = pipelines.maskedCursor,
                let cursorInversion = pipelines.cursorInversion
            {
                encoder.setFragmentTexture(inversion, index: 1)
                encoder.setRenderPipelineState(maskedCursor)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                encoder.setRenderPipelineState(cursorInversion)
            } else {
                encoder.setRenderPipelineState(pipelines.cursor)
            }
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        drawContent(dx: 0, dy: 0, drawsCursor: !frame.cursorShownBySystem)
        if let loupe = frame.loupe {
            let pixelsPerPoint = CGFloat(drawable.texture.width) / frame.viewSize.width
            encoder.setScissorRect(
                MTLScissorRect(
                    x: Int((loupe.frame.minX * pixelsPerPoint).rounded()), y: Int((loupe.frame.minY * pixelsPerPoint).rounded()),
                    width: Int((loupe.frame.width * pixelsPerPoint).rounded()), height: Int((loupe.frame.height * pixelsPerPoint).rounded())))
            setQuad(loupe.frame)
            boundScreenMode = 0
            encoder.setRenderPipelineState(pipelines.black)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            drawContent(dx: loupe.frame.minX - loupe.source.minX, dy: loupe.frame.minY - loupe.source.minY, drawsCursor: true)
        }
        encoder.endEncoding()
        let containsImage = screenTexture != nil || !stripTextures.isEmpty
        commandBuffer.addCompletedHandler { [screenTexture, stripTextures, framebuffer = frame.framebuffer] buffer in
            // CoreVideo textures and the framebuffer pool's read lease must survive GPU completion.
            withExtendedLifetime((screenTexture, stripTextures, framebuffer)) {}
            if buffer.status == .error {
                failed()
                return
            }
            #if targetEnvironment(simulator)
            if containsImage, let presented {
                presented(CACurrentMediaTime(), false)
            }
            #endif
        }
        #if !targetEnvironment(simulator)
        if let presented {
            drawable.addPresentedHandler { drawable in
                let time = drawable.presentedTime
                #if os(macOS)
                // On a virtual display presentedTime stays 0, and the handler runs about 2 ms after the vsync at
                // which WindowServer composites the drawable; the composite is displayed at the following vsync
                // (observed on Mac14,3, macOS 27.0.1 26A434, against ScreenCaptureKit display times).
                if time == 0 {
                    if containsImage {
                        presented(CACurrentMediaTime(), true)
                    }
                    return
                }
                #endif
                guard time.isFinite, time > 0 else {
                    failed()
                    return
                }
                if containsImage {
                    presented(time, false)
                }
            }
        }
        #endif
        if let minimumPresentDuration, minimumPresentDuration > 0 {
            commandBuffer.present(drawable, afterMinimumDuration: minimumPresentDuration)
        } else {
            commandBuffer.present(drawable)
        }
        commandBuffer.commit()
        return true
    }

    private static func copyAttachmentString(_ pixelBuffer: CVPixelBuffer, key: CFString) -> CFString? {
        guard let value = CVBufferCopyAttachment(pixelBuffer, key, nil),
            CFGetTypeID(value) == CFStringGetTypeID()
        else { return nil }
        return unsafeDowncast(value, to: CFString.self)
    }

    private static func readColorAttachments(_ pixelBuffer: CVPixelBuffer) -> ColorAttachments {
        let hasCustom = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferICCProfileKey, nil) != nil
            || CVBufferCopyAttachment(pixelBuffer, kCVImageBufferGammaLevelKey, nil) != nil
        return ColorAttachments(
            pixelFormat: CVPixelBufferGetPixelFormatType(pixelBuffer),
            matrix: copyAttachmentString(pixelBuffer, key: kCVImageBufferYCbCrMatrixKey),
            transfer: copyAttachmentString(pixelBuffer, key: kCVImageBufferTransferFunctionKey),
            primaries: copyAttachmentString(pixelBuffer, key: kCVImageBufferColorPrimariesKey),
            hasCustomColorAttachments: hasCustom
        )
    }

    private static func isHDR(_ attachments: ColorAttachments) -> Bool {
        if attachments.pixelFormat == kCVPixelFormatType_64RGBAHalf {
            return true
        }
        guard let transfer = attachments.transfer else { return false }
        return CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
            || CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG)
    }

    private func configure(
        _ layer: CAMetalLayer,
        for pixelBuffer: CVPixelBuffer?,
        epoch: Int,
        attachments preloadedAttachments: ColorAttachments?
    ) {
        if let pixelBuffer {
            lastColorConfigEpoch = epoch
            lastColorConfigFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
            lastColorConfigWidth = CVPixelBufferGetWidth(pixelBuffer)
            lastColorConfigHeight = CVPixelBufferGetHeight(pixelBuffer)
        } else {
            lastColorConfigEpoch = epoch
            lastColorConfigFormat = 0
            lastColorConfigWidth = 0
            lastColorConfigHeight = 0
        }
        guard !didConfigureColorSpace || colorSpaceBuffer !== pixelBuffer else { return }
        let attachedColorSpace = pixelBuffer.flatMap { CVImageBufferGetColorSpace($0)?.takeUnretainedValue() }
        let attachments = preloadedAttachments ?? pixelBuffer.map(Self.readColorAttachments)
        if didConfigureColorSpace, attachedColorSpace == nil,
            let attachments, !attachments.hasCustomColorAttachments,
            let cached = cachedColorAttachments, !cached.hasCustomColorAttachments,
            cached == attachments
        {
            colorSpaceBuffer = pixelBuffer
            return
        }
        didConfigureColorSpace = true
        colorSpaceBuffer = pixelBuffer
        cachedColorAttachments = (attachedColorSpace == nil && attachments?.hasCustomColorAttachments == false) ? attachments : nil
        if pixelBuffer == nil {
            cachedYCbCrAttachments = nil
            cachedYCbCrUniforms = nil
            cachedYCbCrFormat = 0
        }
        let hdr = attachments.map(Self.isHDR) ?? false
        if hdr != isHDR {
            isHDR = hdr
            layer.pixelFormat = hdr ? .rgba16Float : .bgra8Unorm
            if #available(iOS 16, *) {
                layer.wantsExtendedDynamicRangeContent = hdr
                layer.edrMetadata = hdr ? CAEDRMetadata.hdr10(minLuminance: 0.0005, maxLuminance: 1000, opticalOutputScale: 100) : nil
            }
        }
        let colorSpace: CGColorSpace?
        if hdr {
            colorSpace = Self.displayP3PQ
        } else if let attachedColorSpace {
            colorSpace = attachedColorSpace
        } else if let pixelBuffer, let rawAttachments = CVBufferCopyAttachments(pixelBuffer, .shouldPropagate),
            let derived = CVImageBufferCreateColorSpaceFromAttachments(rawAttachments)?.takeRetainedValue()
        {
            colorSpace = derived
        } else {
            colorSpace = Self.sRGB
        }
        let name = colorSpace?.name
        if let name, name == colorSpaceName { return }
        if name == nil, layer.colorspace == colorSpace { return }
        colorSpaceName = name
        layer.colorspace = colorSpace
    }

    private func updateImageTextures(
        for frame: Frame,
        primaryAttachments: ColorAttachments?,
        refreshExistingUniforms: Bool
    ) -> Bool {
        if let pixelBuffer = frame.pixelBuffer {
            if screenTexture?.buffer !== pixelBuffer {
                guard let texture = makeTexture(pixelBuffer, stripCount: 1, preloadedAttachments: primaryAttachments) else { return false }
                screenTexture = texture
            } else if refreshExistingUniforms,
                screenTexture?.chromaTexture != nil,
                let format = Self.biPlanarFormat(for: CVPixelBufferGetPixelFormatType(pixelBuffer))
            {
                screenTexture?.ycbcr = ycbcrUniforms(for: pixelBuffer, format: format, preloadedAttachments: primaryAttachments)
            }
            if !stripTextures.isEmpty { stripTextures.removeAll() }
            return true
        }

        screenTexture = nil
        if frame.strips.isEmpty {
            if !stripTextures.isEmpty { stripTextures.removeAll() }
            return true
        }
        guard frame.stripHeight > 0, frame.canvasHeight > 0,
            frame.canvasHeight <= frame.stripHeight * frame.strips.count
        else { return false }
        let stripCount = frame.strips.count
        if stripTextures.count > stripCount {
            stripTextures.removeLast(stripTextures.count - stripCount)
        }
        for (band, buffer) in frame.strips.enumerated() {
            guard let buffer else { return false }
            let attachments = (band == 0 || refreshExistingUniforms) ? primaryAttachments : nil
            if band < stripTextures.count {
                if stripTextures[band].buffer !== buffer {
                    guard let texture = makeTexture(buffer, stripCount: stripCount, preloadedAttachments: attachments) else { return false }
                    stripTextures[band] = texture
                } else if refreshExistingUniforms,
                    stripTextures[band].chromaTexture != nil,
                    let format = Self.biPlanarFormat(for: CVPixelBufferGetPixelFormatType(buffer))
                {
                    stripTextures[band].ycbcr = ycbcrUniforms(for: buffer, format: format, preloadedAttachments: primaryAttachments)
                }
            } else {
                guard let texture = makeTexture(buffer, stripCount: stripCount, preloadedAttachments: attachments) else { return false }
                stripTextures.append(texture)
            }
        }
        return true
    }

    private func sampler(pixelsPerTexel: CGFloat) -> MTLSamplerState {
        pixelsPerTexel >= 2 || abs(pixelsPerTexel - 1) < 0.001 ? nearestSampler : linearSampler
    }

    private func ndc(_ rect: CGRect, in size: CGSize) -> SIMD4<Float> {
        SIMD4<Float>(
            Float(rect.minX / size.width * 2 - 1),
            Float(1 - rect.minY / size.height * 2),
            Float(rect.maxX / size.width * 2 - 1),
            Float(1 - rect.maxY / size.height * 2)
        )
    }

    private struct BiPlanarFormat {
        var lumaFormat: MTLPixelFormat
        var chromaFormat: MTLPixelFormat
        var is10Bit: Bool
        var isFullRange: Bool
    }

    private static func biPlanarFormat(for pixelFormat: OSType) -> BiPlanarFormat? {
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
            return BiPlanarFormat(lumaFormat: .r8Unorm, chromaFormat: .rg8Unorm, is10Bit: false, isFullRange: false)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
            return BiPlanarFormat(lumaFormat: .r8Unorm, chromaFormat: .rg8Unorm, is10Bit: false, isFullRange: true)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
            return BiPlanarFormat(lumaFormat: .r16Unorm, chromaFormat: .rg16Unorm, is10Bit: true, isFullRange: false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
            kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            return BiPlanarFormat(lumaFormat: .r16Unorm, chromaFormat: .rg16Unorm, is10Bit: true, isFullRange: true)
        default:
            return nil
        }
    }

    private static func makeYCbCrUniforms(for attachments: ColorAttachments, format: BiPlanarFormat) -> YCbCrUniforms {
        let yOffset: Float
        let yScale: Float
        let cOffset: Float
        let cScale: Float
        if format.is10Bit {
            cOffset = 32768.0 / 65535.0
            if format.isFullRange {
                yOffset = 0.0
                yScale = 65535.0 / 65472.0
                cScale = 65535.0 / 65472.0
            } else {
                yOffset = 4096.0 / 65535.0
                yScale = 65535.0 / 56064.0
                cScale = 65535.0 / 57344.0
            }
        } else {
            cOffset = 128.0 / 255.0
            if format.isFullRange {
                yOffset = 0.0
                yScale = 1.0
                cScale = 1.0
            } else {
                yOffset = 16.0 / 255.0
                yScale = 255.0 / 219.0
                cScale = 255.0 / 224.0
            }
        }

        let rCr: Float
        let gCb: Float
        let gCr: Float
        let bCb: Float
        if let matrix = attachments.matrix {
            if CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_2020) {
                rCr = 1.4746
                gCb = -0.16455313
                gCr = -0.57135313
                bCb = 1.8814
            } else if CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4) {
                rCr = 1.402
                gCb = -0.34413629
                gCr = -0.71413629
                bCb = 1.772
            } else if CFEqual(matrix, kCVImageBufferYCbCrMatrix_SMPTE_240M_1995) {
                rCr = 1.576
                gCb = -0.22668188
                gCr = -0.47664479
                bCb = 1.826
            } else {
                // ITU-R BT.709 (default)
                rCr = 1.5748
                gCb = -0.18732427
                gCr = -0.46812427
                bCb = 1.8556
            }
        } else {
            rCr = 1.5748
            gCb = -0.18732427
            gCr = -0.46812427
            bCb = 1.8556
        }

        var transferMode: UInt32 = 0
        if let transfer = attachments.transfer {
            let isBT2020 = attachments.primaries.map { CFEqual($0, kCVImageBufferColorPrimaries_ITU_R_2020) } ?? false
            if CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
                transferMode = isBT2020 ? 1 : 0
            } else if CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG) {
                transferMode = isBT2020 ? 2 : 3
            }
        }

        return YCbCrUniforms(
            col0: SIMD4<Float>(yScale, yScale, yScale, yOffset),
            col1: SIMD4<Float>(0, gCb * cScale, bCb * cScale, cOffset),
            col2: SIMD4<Float>(rCr * cScale, gCr * cScale, 0, cOffset),
            flags: SIMD4<UInt32>(transferMode, 0, 0, 0)
        )
    }

    private func ycbcrUniforms(
        for pixelBuffer: CVPixelBuffer,
        format: BiPlanarFormat,
        preloadedAttachments: ColorAttachments?
    ) -> YCbCrUniforms {
        let pixelFormatType = CVPixelBufferGetPixelFormatType(pixelBuffer)
        if let attachments = preloadedAttachments, attachments.pixelFormat == pixelFormatType {
            if cachedYCbCrFormat == pixelFormatType, cachedYCbCrAttachments == attachments, let cached = cachedYCbCrUniforms {
                return cached
            }
            let uniforms = Self.makeYCbCrUniforms(for: attachments, format: format)
            cachedYCbCrAttachments = attachments
            cachedYCbCrUniforms = uniforms
            cachedYCbCrFormat = pixelFormatType
            return uniforms
        }
        if cachedYCbCrFormat == pixelFormatType, let cached = cachedYCbCrUniforms {
            return cached
        }
        let attachments = Self.readColorAttachments(pixelBuffer)
        if cachedYCbCrFormat == pixelFormatType, cachedYCbCrAttachments == attachments, let cached = cachedYCbCrUniforms {
            return cached
        }
        let uniforms = Self.makeYCbCrUniforms(for: attachments, format: format)
        cachedYCbCrAttachments = attachments
        cachedYCbCrUniforms = uniforms
        cachedYCbCrFormat = pixelFormatType
        return uniforms
    }

    private func makeTexture(
        _ pixelBuffer: CVPixelBuffer,
        stripCount: Int,
        preloadedAttachments: ColorAttachments?
    ) -> ImageTexture? {
        guard let textureCache else { return nil }
        let pixelFormatType = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        textureCacheCreates += 1
        let flushThreshold = Self.textureCacheFlushInterval * max(1, stripCount)
        if pixelFormatType != lastTextureFormat || width != lastTextureWidth || height != lastTextureHeight
            || textureCacheCreates >= flushThreshold
        {
            CVMetalTextureCacheFlush(textureCache, 0)
            textureCacheCreates = 0
            lastTextureFormat = pixelFormatType
            lastTextureWidth = width
            lastTextureHeight = height
        }

        if CVPixelBufferGetPlaneCount(pixelBuffer) == 2, let format = Self.biPlanarFormat(for: pixelFormatType) {
            let lumaWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let lumaHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let chromaWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let chromaHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            var lumaRef: CVMetalTexture?
            var chromaRef: CVMetalTexture?
            let lumaStatus = CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, pixelBuffer, nil, format.lumaFormat, lumaWidth, lumaHeight, 0, &lumaRef
            )
            guard lumaStatus == kCVReturnSuccess, let lumaRef, let lumaTexture = CVMetalTextureGetTexture(lumaRef) else { return nil }
            let chromaStatus = CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, pixelBuffer, nil, format.chromaFormat, chromaWidth, chromaHeight, 1, &chromaRef
            )
            guard chromaStatus == kCVReturnSuccess, let chromaRef, let chromaTexture = CVMetalTextureGetTexture(chromaRef) else { return nil }
            let uniforms = ycbcrUniforms(for: pixelBuffer, format: format, preloadedAttachments: preloadedAttachments)
            return ImageTexture(
                buffer: pixelBuffer,
                lumaReference: lumaRef,
                lumaTexture: lumaTexture,
                chromaReference: chromaRef,
                chromaTexture: chromaTexture,
                ycbcr: uniforms,
                isSubsampledChroma: chromaWidth < lumaWidth || chromaHeight < lumaHeight
            )
        }

        let pixelFormat: MTLPixelFormat
        switch pixelFormatType {
        case kCVPixelFormatType_32BGRA: pixelFormat = .bgra8Unorm
        case kCVPixelFormatType_64RGBAHalf: pixelFormat = .rgba16Float
        default: return nil
        }
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, textureCache, pixelBuffer, nil, pixelFormat, width, height, 0, &cvTexture
        )
        guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        return ImageTexture(
            buffer: pixelBuffer,
            lumaReference: cvTexture,
            lumaTexture: texture,
            chromaReference: nil,
            chromaTexture: nil,
            ycbcr: nil,
            isSubsampledChroma: false
        )
    }

    private func texture(for image: CGImage, mipmapped: Bool) -> MTLTexture? {
        if let index = cursorTextures.firstIndex(where: { $0.image === image && (!mipmapped || $0.texture.mipmapLevelCount > 1) }) {
            let entry = cursorTextures[index]
            if index != cursorTextures.count - 1 {
                cursorTextures.remove(at: index)
                cursorTextures.append(entry)
            }
            return entry.texture
        }
        let width = image.width
        let height = image.height
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard
                let context = CGContext(
                    data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                    space: Self.sRGB,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                )
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: mipmapped)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: bytesPerRow)
        if mipmapped {
            guard let commandBuffer = commandQueue.makeCommandBuffer(), let blit = commandBuffer.makeBlitCommandEncoder() else { return nil }
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            commandBuffer.commit()
        }
        if cursorTextures.count >= Self.maxCachedCursorTextures { cursorTextures.removeFirst() }
        cursorTextures.append((image, texture))
        return texture
    }
}

protocol RemoteScreen: AnyObject {
    var bounds: CGRect { get }
    var imageRect: CGRect { get }
    var displayScale: CGFloat { get }
    var isOccluded: Bool { get }
    func drawnCursor(_ shape: CursorShape?, visible: Bool, scale: CGFloat) -> (shape: CursorShape, shownBySystem: Bool)?
    func loupe(for icon: CGRect?) -> LoupeSpot?
    #if os(iOS)
    func cursorDidRender(in rect: CGRect?)
    #endif
}

final class ScreenPresenter {
    private static let backdropSampleSize: CGFloat = 19
    #if os(macOS)
    private static let presentationProbeInterval = 60
    #endif

    private unowned let screen: any RemoteScreen
    private unowned let controller: SessionController
    private let pipeline: DisplayPipeline
    private let layer: CAMetalLayer
    private var renderer: ScreenRenderer?
    private var displayLink: CADisplayLink?
    private var presentationTimer: DispatchSourceTimer?
    private var presentationTimerGeneration: UInt64 = 0
    private var presentationTick: CFTimeInterval = 0
    private var needsRender = true
    private var renderedThisFrame = false
    private var commits = 0
    private var commitsSinceWake = 0
    private var lastCommitTime: CFTimeInterval = 0
    private var lastVideoPresentTarget: CFTimeInterval = 0
    private var lastVideoCommitTime: CFTimeInterval = 0
    private var lastDrawableWaitSeconds: CFTimeInterval = 0
    private var lastCommitWasVideo = false
    private var parityFramesSinceBurstDrain = 2
    private var lastPresentedGeneration: Int?
    private var lastPresentedEpoch = 0
    private nonisolated let lastPresentedVideoTimeBits = ManagedAtomic<UInt64>(0)
    #if os(macOS)
    private var drainedThrough = 0
    private var presentationDepth = 1
    private var excessDepth = 0
    private var lowerDepthStreak = 0
    private var drained = false
    private var drainsNext = false
    #endif
    private var idleFrames = 0
    private var lastSnapshot: DisplayPipeline.Snapshot?
    private var refreshRate = 0
    private var cursorOverDarkBackdrop: Bool?
    #if os(iOS)
    private var lastBackdropSampleTime: CFTimeInterval = 0
    private var lastBackdropCursorTime: CFTimeInterval = 0
    private var lastBackdropCursorPosition = CGPoint.zero
    #endif
    private nonisolated let displayLinkRunning = ManagedAtomic<Bool>(false)
    private nonisolated let wakePending = ManagedAtomic<Bool>(false)
    private nonisolated let pausedForOcclusion = ManagedAtomic<Bool>(false)

    init(screen: any RemoteScreen, controller: SessionController, layer: CAMetalLayer) {
        self.screen = screen
        self.controller = controller
        pipeline = controller.pipeline
        self.layer = layer
        do {
            renderer = try ScreenRenderer(layer: layer)
        } catch {
            DispatchQueue.main.async { [controller] in controller.drawingFailed(error) }
        }
        let displayLinkRunning = self.displayLinkRunning
        let wakePending = self.wakePending
        let pausedForOcclusion = self.pausedForOcclusion
        pipeline.setWakeHandler { [weak self] in
            guard !displayLinkRunning.load(ordering: .sequentiallyConsistent),
                !pausedForOcclusion.load(ordering: .acquiring)
            else { return }
            guard wakePending.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged else { return }
            DispatchQueue.main.async { self?.contentChanged() }
        }
    }

    deinit {
        MainActor.assumeIsolated {
            displayLink?.invalidate()
            displayLinkRunning.store(false, ordering: .releasing)
            presentationTimer?.cancel()
            pipeline.setWakeHandler(nil)
        }
    }

    func start(_ makeLink: (_ target: Any, _ selector: Selector) -> CADisplayLink) {
        let link = makeLink(DisplayLinkTarget(self), #selector(DisplayLinkTarget.tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
        pausedForOcclusion.store(false, ordering: .releasing)
        displayLinkRunning.store(true, ordering: .releasing)
        commitsSinceWake = 0
        refreshRate = 0
        lastVideoPresentTarget = 0
        lastVideoCommitTime = 0
        lastDrawableWaitSeconds = 0
        lastPresentedVideoTimeBits.store(0, ordering: .relaxed)
        lastCommitWasVideo = false
        parityFramesSinceBurstDrain = 2
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkRunning.store(false, ordering: .releasing)
        presentationTimerGeneration &+= 1
        presentationTimer?.cancel()
        presentationTimer = nil
        lastVideoPresentTarget = 0
        lastVideoCommitTime = 0
        lastDrawableWaitSeconds = 0
        lastPresentedVideoTimeBits.store(0, ordering: .relaxed)
        lastCommitWasVideo = false
        parityFramesSinceBurstDrain = 2
    }

    func setRefreshRate(_ rate: Int) {
        guard rate > 0, rate != refreshRate else { return }
        refreshRate = rate
        let maximum = Float(rate)
        let minimum: Float = maximum >= 120 ? maximum : min(60, maximum)
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: minimum, maximum: maximum, preferred: maximum)
        controller.screenRefreshRateDidChange(rate)
    }

    func pause() {
        displayLink?.isPaused = true
        presentationTimerGeneration &+= 1
        presentationTimer?.schedule(deadline: .distantFuture)
        pausedForOcclusion.store(true, ordering: .releasing)
        displayLinkRunning.store(false, ordering: .sequentiallyConsistent)
        lastVideoPresentTarget = 0
        lastVideoCommitTime = 0
        lastDrawableWaitSeconds = 0
        lastPresentedVideoTimeBits.store(0, ordering: .relaxed)
        lastCommitWasVideo = false
        parityFramesSinceBurstDrain = 2
    }

    func setNeedsRender() {
        needsRender = true
        wake()
    }

    private var idleThreshold: Int {
        max(refreshRate / 4, 10)
    }

    private func canBurstDrain(isSmoothPursuit: Bool, parityStreak: Int, scheduledCount: Int) -> Bool {
        if isSmoothPursuit {
            return parityStreak >= 2 || (parityStreak >= 1 && scheduledCount >= 5)
        } else {
            return parityStreak >= 1 || scheduledCount >= 4
        }
    }

    fileprivate func tick() {
        presentationTimerGeneration &+= 1
        renderedThisFrame = false
        guard !screen.isOccluded else {
            pause()
            return
        }
        #if os(macOS)
        if drainsNext {
            drainsNext = false
            presentationTimer?.schedule(deadline: .distantFuture)
            return
        }
        #endif
        if let displayLink, pipeline.isSchedulingPresentation {
            let target = displayLink.targetTimestamp
            let interval = target - displayLink.timestamp
            let duration = interval > 0 ? interval : displayLink.duration
            if duration > 0 && duration <= 0.010 {
                presentationTimer?.schedule(deadline: .distantFuture)
                let now = CACurrentMediaTime()
                if lastVideoPresentTarget > 0, target - lastVideoPresentTarget > 0.1 {
                    lastVideoPresentTarget = 0
                    lastPresentedVideoTimeBits.store(0, ordering: .relaxed)
                    lastCommitWasVideo = false
                    parityFramesSinceBurstDrain = 2
                }
                let sourceInterval = pipeline.sourceFrameInterval
                let cadenceStep: CFTimeInterval = (sourceInterval >= 0.012) ? (2 * duration) : duration
                let pullInTarget = target + duration * 0.45
                let isSmoothPursuit = pipeline.isSmoothPursuitActive
                let isParityTick =
                    lastVideoPresentTarget == 0
                    || (target - lastVideoPresentTarget) >= cadenceStep - duration * 0.40
                let isBurstDrain =
                    !isParityTick
                    && pipeline.hasBurstBacklog(through: pullInTarget)
                    && canBurstDrain(
                        isSmoothPursuit: isSmoothPursuit,
                        parityStreak: parityFramesSinceBurstDrain,
                        scheduledCount: pipeline.scheduledVideoCount
                    )

                if !isParityTick && !isBurstDrain {
                    // Off-parity vsync: never advance a new video frame; only redraw cursor/overlay changes.
                    let overlaySnapshot = pipeline.consumeOverlayOnly()
                    if let overlaySnapshot {
                        lastSnapshot = overlaySnapshot
                    }
                    if lastSnapshot != nil, overlaySnapshot != nil || needsRender {
                        idleFrames = 0
                        renderedThisFrame = true
                        needsRender = !render()
                    } else if pipeline.hasPendingWork {
                        idleFrames = 0
                    } else {
                        idleFrames += 1
                        if idleFrames >= idleThreshold {
                            pauseIfIdle()
                        }
                    }
                    return
                }

                // Parity vsync (or elastic 120Hz burst drain): Pull-In Hysteresis Window (+0.45 * linkDuration ≈ +3.75ms on 120Hz).
                let snapshot = pipeline.consume(through: pullInTarget, now: now)
                if let snapshot {
                    lastSnapshot = snapshot
                }
                guard snapshot != nil || needsRender else {
                    // No video frame ready on this parity tick: stay idle so next arrival adopts the new parity.
                    if pipeline.hasPendingWork {
                        idleFrames = 0
                    } else {
                        idleFrames += 1
                        if idleFrames >= idleThreshold {
                            pauseIfIdle()
                        }
                    }
                    return
                }
                let currentSnapshot = snapshot ?? lastSnapshot
                let isNewVideoFrame: Bool
                if let currentSnapshot,
                    currentSnapshot.framebuffer == nil,
                    currentSnapshot.pixelBuffer != nil || !currentSnapshot.strips.isEmpty,
                    let gen = currentSnapshot.pictureGeneration
                {
                    isNewVideoFrame = gen != lastPresentedGeneration || currentSnapshot.presentationEpoch != lastPresentedEpoch
                } else {
                    isNewVideoFrame = false
                }
                idleFrames = 0
                renderedThisFrame = true
                #if os(iOS)
                let lastPresentedVideoTime = CFTimeInterval(bitPattern: lastPresentedVideoTimeBits.load(ordering: .relaxed))
                let recentVideoTime = max(lastPresentedVideoTime, lastVideoCommitTime)
                let nextParityStreak = isBurstDrain ? 0 : min(parityFramesSinceBurstDrain + 1, 4)
                let willBurstDrainNextTick =
                    pipeline.hasBurstBacklog(through: target + duration * 1.45)
                    && canBurstDrain(
                        isSmoothPursuit: isSmoothPursuit,
                        parityStreak: nextParityStreak,
                        scheduledCount: pipeline.scheduledVideoCount
                    )
                let minDuration: CFTimeInterval?
                if isNewVideoFrame,
                    !isBurstDrain,
                    !willBurstDrainNextTick,
                    lastCommitWasVideo,
                    cadenceStep >= duration * 1.5,
                    lastVideoPresentTarget > 0,
                    recentVideoTime > 0,
                    now - recentVideoTime < 0.06,
                    lastDrawableWaitSeconds < 0.003
                {
                    minDuration = cadenceStep - duration * 0.35
                } else {
                    minDuration = nil
                }
                #else
                let minDuration: CFTimeInterval? = nil
                #endif
                let didRender = render(minimumPresentDuration: minDuration)
                needsRender = !didRender
                if didRender && isNewVideoFrame {
                    lastVideoPresentTarget = target
                    if isBurstDrain {
                        parityFramesSinceBurstDrain = 0
                    } else {
                        parityFramesSinceBurstDrain = min(parityFramesSinceBurstDrain + 1, 4)
                    }
                }
                return
            }
            lastVideoPresentTarget = 0
            lastVideoCommitTime = 0
            lastPresentedVideoTimeBits.store(0, ordering: .relaxed)
            lastCommitWasVideo = false
            parityFramesSinceBurstDrain = 2
            let immediateCutoff = displayLink.timestamp + min(duration * 0.35, 0.004)
            if pipeline.hasDueFrame(through: immediateCutoff) || needsRender {
                presentationTimer?.schedule(deadline: .distantFuture)
                let snapshot = pipeline.consume(through: target, now: CACurrentMediaTime())
                if let snapshot {
                    lastSnapshot = snapshot
                }
                guard snapshot != nil || needsRender else {
                    idleFrames += 1
                    if idleFrames >= idleThreshold {
                        pauseIfIdle()
                    }
                    return
                }
                idleFrames = 0
                renderedThisFrame = true
                needsRender = !render()
                return
            }

            let nextDue = pipeline.nextDueTime()
            if let nextDue, nextDue > target {
                presentationTimer?.schedule(deadline: .distantFuture)
                idleFrames = 0
                return
            }

            let timer: DispatchSourceTimer
            if let existing = presentationTimer {
                timer = existing
            } else {
                let created = DispatchSource.makeTimerSource(queue: .main)
                created.activate()
                presentationTimer = created
                timer = created
            }
            let generation = presentationTimerGeneration
            timer.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.presentScheduledFrames(generation: generation) }
            }
            presentationTick = target
            let now = CACurrentMediaTime()
            let midpoint = (displayLink.timestamp + target) / 2
            let delay: TimeInterval
            if let nextDue {
                delay = min(max(nextDue - now, 0), max(midpoint - now, 0))
            } else {
                delay = max(midpoint - now, 0)
            }
            timer.schedule(deadline: .now() + delay, leeway: .microseconds(100))
            return
        }
        let now = CACurrentMediaTime()
        let snapshot = pipeline.consume(through: displayLink?.timestamp ?? now, now: now)
        if let snapshot {
            lastSnapshot = snapshot
        }
        guard snapshot != nil || needsRender else {
            idleFrames += 1
            if idleFrames >= idleThreshold { pauseIfIdle() }
            return
        }
        idleFrames = 0
        renderedThisFrame = true
        needsRender = !render()
    }

    private func presentScheduledFrames(generation: UInt64) {
        guard generation == presentationTimerGeneration else { return }
        guard !renderedThisFrame else { return }
        guard !screen.isOccluded else {
            pause()
            return
        }
        #if os(macOS)
        if drainsNext {
            drainsNext = false
            return
        }
        #endif
        let snapshot = pipeline.consume(through: presentationTick, now: CACurrentMediaTime())
        if let snapshot {
            lastSnapshot = snapshot
        }
        guard snapshot != nil || needsRender else {
            idleFrames += 1
            if idleFrames >= idleThreshold { pauseIfIdle() }
            return
        }
        idleFrames = 0
        renderedThisFrame = true
        needsRender = !render()
    }

    private func pauseIfIdle() {
        displayLink?.isPaused = true
        presentationTimerGeneration &+= 1
        presentationTimer?.schedule(deadline: .distantFuture)
        displayLinkRunning.store(false, ordering: .sequentiallyConsistent)
        lastVideoPresentTarget = 0
        lastVideoCommitTime = 0
        lastDrawableWaitSeconds = 0
        lastPresentedVideoTimeBits.store(0, ordering: .relaxed)
        lastCommitWasVideo = false
        parityFramesSinceBurstDrain = 2
        if pipeline.hasPendingWork {
            wake()
        }
    }

    private func contentChanged() {
        wake()
        wakePending.store(false, ordering: .sequentiallyConsistent)
        if !displayLinkRunning.load(ordering: .relaxed), !pausedForOcclusion.load(ordering: .relaxed),
            displayLink != nil, !screen.isOccluded, pipeline.hasPendingWork
        {
            wake()
        }
        guard !pipeline.isSchedulingPresentation else { return }
        guard !renderedThisFrame, !screen.isOccluded else { return }
        let now = CACurrentMediaTime()
        let linkDuration: CFTimeInterval
        if let displayLink {
            let interval = displayLink.targetTimestamp - displayLink.timestamp
            linkDuration = interval > 0 ? interval : displayLink.duration
        } else {
            linkDuration = 0
        }
        if lastCommitTime > 0, linkDuration > 0, now - lastCommitTime < linkDuration * 0.75 {
            return
        }
        #if os(macOS)
        if drainsNext {
            drainsNext = false
            return
        }
        #endif
        guard let snapshot = pipeline.consume(through: now, now: now) else { return }
        presentationTimerGeneration &+= 1
        presentationTimer?.schedule(deadline: .distantFuture)
        lastSnapshot = snapshot
        idleFrames = 0
        renderedThisFrame = true
        needsRender = !render()
    }

    private func wake() {
        guard !screen.isOccluded else {
            pausedForOcclusion.store(true, ordering: .releasing)
            return
        }
        pausedForOcclusion.store(false, ordering: .releasing)
        idleFrames = 0
        if let displayLink {
            if displayLink.isPaused {
                commitsSinceWake = 0
            }
            displayLink.isPaused = false
            displayLinkRunning.store(true, ordering: .releasing)
        }
    }

    #if os(macOS)
    // Core Animation shows the drawables presented to a CAMetalLayer one per refresh, oldest first, so a second
    // drawable within one refresh delays every later one by a refresh for as long as one is presented each refresh
    // (observed on Mac14,3, macOS 27.0.1 26A434).
    private func drawablePresented(
        _ commit: Int, committed: CFTimeInterval, commitTimestamp: CFTimeInterval, commitDuration: CFTimeInterval, at time: CFTimeInterval
    ) {
        guard commit > drainedThrough, commitDuration > 0 else { return }
        let latched = commitTimestamp + ((committed - commitTimestamp) / commitDuration).rounded(.up) * commitDuration
        guard latched - committed > commitDuration / 4 else { return }
        let depth = Int(((time - latched) / commitDuration).rounded())
        if depth < presentationDepth {
            excessDepth = 0
            drained = false
            lowerDepthStreak += 1
            if lowerDepthStreak >= 3 {
                presentationDepth = depth
                lowerDepthStreak = 0
            }
            return
        }
        lowerDepthStreak = 0
        if depth == presentationDepth {
            excessDepth = 0
            drained = false
            return
        }
        excessDepth += 1
        guard excessDepth >= 3 else { return }
        excessDepth = 0
        if drained {
            presentationDepth = depth
            drained = false
            return
        }
        drained = true
        drainsNext = true
        drainedThrough = commits
    }
    #endif

    private func render(minimumPresentDuration: CFTimeInterval? = nil) -> Bool {
        #if os(macOS)
        if drainsNext {
            drainsNext = false
            return false
        }
        #endif
        let viewSize = screen.bounds.size
        guard let renderer, viewSize.width > 0, viewSize.height > 0 else { return false }
        let snapshot = lastSnapshot ?? pipeline.snapshot()
        lastSnapshot = snapshot
        let epoch = snapshot.presentationEpoch
        let generation = snapshot.pictureGeneration
        let run = controller.debugInfo.presentationRun
        guard CGSize(width: snapshot.width, height: snapshot.height) == controller.imageSize, pipeline.isCurrentPresentation(epoch: epoch)
        else { return false }
        let imageRect = screen.imageRect
        let scale = screen.displayScale
        let resolutionScale = controller.pictureMatchesWindow ? controller.resolutionScale : 1
        let cursorScale = max(
            scale * controller.info.framebufferPixelsPerCursorPixel, 1 / (controller.info.cursorPixelsPerPoint * resolutionScale))
        let cursor = screen.drawnCursor(snapshot.cursor, visible: snapshot.cursorVisible, scale: cursorScale)
        let cursorPosition = controller.pointerPosition
        var cursorRect: CGRect?
        if let cursor = cursor?.shape, snapshot.cursorVisible, controller.phase == .connected {
            let origin = CGPoint(
                x: imageRect.minX + cursorPosition.x * scale - cursor.hotspot.x * cursorScale,
                y: imageRect.minY + cursorPosition.y * scale - cursor.hotspot.y * cursorScale
            )
            cursorRect = CGRect(
                origin: origin,
                size: CGSize(
                    width: CGFloat(cursor.image.width) / cursor.scale * cursorScale,
                    height: CGFloat(cursor.image.height) / cursor.scale * cursorScale))
        }
        let loupe = screen.loupe(for: cursorRect)
        #if os(iOS)
        screen.cursorDidRender(in: cursor?.shownBySystem == false ? cursorRect : nil)
        // pointeruid tracks the luma behind the pointer with a 19 x 19 pt _UILumaTrackingBackdropView, which turns the
        // pointer light at luma <= 0.45 and dark at >= 0.55, and splits a first sample in between at 0.5; Core
        // Animation takes the luma as 0.2126 R + 0.7152 G + 0.0722 B of the mean encoded backdrop colour (pointeruid
        // 172, iPadOS 27.2 24B5110a, UUID DC5440B7-2A3E-3CB1-BFC8-F86EEB565E5C,
        // -[PUIDSystemPointerRootViewController viewDidLoad] 0x10001e6ec..0x10001e714, sub_100007328
        // 0x100007360..0x100007374; UIKitCore 9127.1.13.1.106, UUID 56EB6C8F-D489-378F-AABA-81975A6D213E,
        // -[_UILumaTrackingBackdropView backdropLayer:didChangeLuma:] 0x184b9654c..0x184b966c8; QuartzCore 1223.10.19,
        // UUID 2F6224C2-91DC-30A3-A132-806F887DD1D8, CA::OGL::MetalContext::calculate_average_luma block
        // 0x18460876c..0x1846087b8).
        if !controller.isPointerLocked,
            !pipeline.isSmoothPursuitActive,
            snapshot.cursorVisible,
            let cursor, cursor.shape.material != nil,
            !cursor.shownBySystem || loupe != nil
        {
            let now = CACurrentMediaTime()
            let moveDistance = hypot(
                cursorPosition.x - lastBackdropCursorPosition.x,
                cursorPosition.y - lastBackdropCursorPosition.y
            )
            let moveInterval = lastBackdropCursorTime > 0 ? max(now - lastBackdropCursorTime, 0.001) : 1.0
            let isMovingRapidly =
                lastBackdropCursorTime > 0 && (moveDistance > 3.0 || (moveDistance / moveInterval) > 120.0)
            lastBackdropCursorPosition = cursorPosition
            lastBackdropCursorTime = now
            let shouldSample = !isMovingRapidly && (cursorOverDarkBackdrop == nil || now - lastBackdropSampleTime >= 0.50)
            if shouldSample,
                let brightness = Self.brightness(of: snapshot, around: cursorPosition, radius: Self.backdropSampleSize / 2 / scale)
            {
                lastBackdropSampleTime = now
                if brightness >= 0.55 {
                    cursorOverDarkBackdrop = false
                } else if brightness <= 0.45 {
                    cursorOverDarkBackdrop = true
                } else if cursorOverDarkBackdrop == nil {
                    cursorOverDarkBackdrop = brightness < 0.5
                }
            }
        }
        #endif
        let committed = CACurrentMediaTime()
        let commit = commits &+ 1
        let isVideoSnapshot = snapshot.framebuffer == nil && (snapshot.pixelBuffer != nil || !snapshot.strips.isEmpty)
        let isNewPicture = generation != nil && (generation != lastPresentedGeneration || epoch != lastPresentedEpoch)
        let isNewVideo = isVideoSnapshot && isNewPicture
        let wantsTelemetry = run != nil && generation != nil
        #if os(macOS)
        let commitTimestamp = displayLink?.timestamp ?? committed
        let commitDuration = displayLink?.duration ?? 0
        let shortCommitInterval = commitDuration > 0 && lastCommitTime > 0 && (committed - lastCommitTime) < commitDuration * 0.75
        let wantsDepthProbe =
            excessDepth > 0 || lowerDepthStreak > 0 || drained || commitsSinceWake < 4 || shortCommitInterval
            || (commit % Self.presentationProbeInterval == 0)
        let wantsPresentedTime = false
        #else
        let wantsDepthProbe = false
        let wantsPresentedTime = isNewVideo && pipeline.isSchedulingPresentation
        #endif
        let presentedHandler: (@Sendable (_ time: CFTimeInterval, _ composited: Bool) -> Void)?
        if wantsTelemetry || wantsDepthProbe || wantsPresentedTime {
            #if os(macOS)
            if wantsDepthProbe {
                presentedHandler = { [weak self, pipeline, debugInfo = controller.debugInfo] time, composited in
                    if composited {
                        DispatchQueue.main.async {
                            guard let link = self?.displayLink, link.duration > 0 else { return }
                            let adjusted = link.timestamp + ((time - link.timestamp) / link.duration).rounded(.up) * link.duration
                            self?.drawablePresented(
                                commit, committed: committed, commitTimestamp: commitTimestamp, commitDuration: commitDuration, at: adjusted)
                            guard let generation, let run, pipeline.isCurrentPresentation(epoch: epoch) else { return }
                            debugInfo.picturePresented(generation, at: adjusted, run: run)
                        }
                    } else {
                        if let generation, let run, pipeline.isCurrentPresentation(epoch: epoch) {
                            debugInfo.picturePresented(generation, at: time, run: run)
                        }
                        DispatchQueue.main.async {
                            self?.drawablePresented(
                                commit, committed: committed, commitTimestamp: commitTimestamp, commitDuration: commitDuration, at: time)
                        }
                    }
                }
            } else {
                presentedHandler = { [weak self, pipeline, debugInfo = controller.debugInfo] time, composited in
                    if composited {
                        DispatchQueue.main.async {
                            guard let link = self?.displayLink, link.duration > 0 else { return }
                            let adjusted = link.timestamp + ((time - link.timestamp) / link.duration).rounded(.up) * link.duration
                            guard let generation, let run, pipeline.isCurrentPresentation(epoch: epoch) else { return }
                            debugInfo.picturePresented(generation, at: adjusted, run: run)
                        }
                    } else if let generation, let run, pipeline.isCurrentPresentation(epoch: epoch) {
                        debugInfo.picturePresented(generation, at: time, run: run)
                    }
                }
            }
            #else
            let lastPresentedVideoTimeBits = self.lastPresentedVideoTimeBits
            presentedHandler = { [pipeline, debugInfo = controller.debugInfo] time, _ in
                guard pipeline.isCurrentPresentation(epoch: epoch) else { return }
                if isNewVideo {
                    lastPresentedVideoTimeBits.store(time.bitPattern, ordering: .relaxed)
                }
                if let generation, let run {
                    debugInfo.picturePresented(generation, at: time, run: run)
                }
            }
            #endif
        } else {
            presentedHandler = nil
        }
        let rendered = renderer.render(
            ScreenRenderer.Frame(
                pixelBuffer: snapshot.pixelBuffer,
                framebuffer: snapshot.framebuffer,
                strips: snapshot.strips,
                stripHeight: snapshot.stripHeight,
                canvasHeight: snapshot.canvasHeight,
                imageRect: imageRect,
                cursor: cursor?.shape,
                cursorRect: cursorRect,
                cursorShownBySystem: cursor?.shownBySystem ?? false,
                cursorOverDarkBackdrop: cursorOverDarkBackdrop,
                viewSize: viewSize,
                pixelsPerImagePixel: scale * layer.contentsScale,
                pixelsPerCursorPixel: cursorScale * layer.contentsScale,
                loupe: loupe,
                presentationEpoch: epoch
            ),
            in: layer,
            minimumPresentDuration: minimumPresentDuration,
            presented: presentedHandler,
            failed: { [weak self, pipeline] in
                DispatchQueue.main.async {
                    guard let self, pipeline.isCurrentPresentation(epoch: epoch) else { return }
                    self.setNeedsRender()
                }
            },
            onDrawableWait: { [weak self, pipeline] milliseconds in
                pipeline.recordDrawableWait(milliseconds: milliseconds)
                self?.lastDrawableWaitSeconds = milliseconds / 1000.0
            }
        )
        if rendered {
            commits = commit
            commitsSinceWake &+= 1
            lastCommitTime = committed
            if isNewVideo {
                lastCommitWasVideo = true
                lastVideoCommitTime = committed
                lastPresentedGeneration = generation
                lastPresentedEpoch = epoch
            } else {
                lastCommitWasVideo = false
                if isNewPicture {
                    lastPresentedGeneration = generation
                    lastPresentedEpoch = epoch
                }
            }
        }
        return rendered
    }
}

#if os(iOS)
extension ScreenPresenter {
    fileprivate static func brightness(of snapshot: DisplayPipeline.Snapshot, around center: CGPoint, radius: CGFloat) -> CGFloat? {
        var locked: CVPixelBuffer?
        defer {
            if let locked { CVPixelBufferUnlockBaseAddress(locked, .readOnly) }
        }
        func linearFromPQ(_ value: CGFloat) -> CGFloat {
            let p = pow(max(value, 0), 1 / 78.84375)
            return pow(max(p - 0.8359375, 0) / max(18.8515625 - 18.6875 * p, 1e-6), 1 / 0.1593017578125) * 100
        }
        func linearFromHLG(_ value: CGFloat) -> CGFloat {
            let e = min(max(value, 0), 1)
            let scene: CGFloat = e <= 0.5 ? (e * e) / 3 : (exp((e - 0.55991073) / 0.17883277) + 0.28466892) / 12
            return scene * pow(max(scene, 1e-6), 0.2) * 10
        }
        func encodeSRGB(_ linear: CGFloat) -> CGFloat {
            let value = min(max(linear, 0), 1)
            return value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
        }
        enum LumaTransfer {
            case sdr
            case pq
            case hlg
        }
        func lumaTransfer(for buffer: CVPixelBuffer) -> LumaTransfer {
            guard let raw = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil),
                CFGetTypeID(raw) == CFStringGetTypeID()
            else { return .sdr }
            let transfer = unsafeDowncast(raw, to: CFString.self)
            if CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) { return .pq }
            if CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG) { return .hlg }
            return .sdr
        }
        var total: CGFloat = 0
        var count = 0
        var cachedTransfer = LumaTransfer.sdr
        for row in 0..<7 {
            let sampleY = Int((center.y + radius * (CGFloat(row) / 3 - 1)).rounded(.down))
            guard sampleY >= 0, sampleY < snapshot.height else { continue }
            var buffer = snapshot.pixelBuffer
            var y = sampleY
            if buffer == nil, snapshot.stripHeight > 0, y / snapshot.stripHeight < snapshot.strips.count {
                buffer = snapshot.strips[y / snapshot.stripHeight]
                y %= snapshot.stripHeight
            }
            guard let buffer, y < CVPixelBufferGetHeight(buffer) else { continue }
            if locked !== buffer {
                if let locked { CVPixelBufferUnlockBaseAddress(locked, .readOnly) }
                locked = nil
                guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { continue }
                locked = buffer
                cachedTransfer = lumaTransfer(for: buffer)
            }
            let format = CVPixelBufferGetPixelFormatType(buffer)
            if CVPixelBufferGetPlaneCount(buffer) >= 2 {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), y < CVPixelBufferGetHeightOfPlane(buffer, 0) else { continue }
                let line = base + y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
                let width = min(snapshot.width, CVPixelBufferGetWidthOfPlane(buffer, 0))
                for column in 0..<7 {
                    let x = Int((center.x + radius * (CGFloat(column) / 3 - 1)).rounded(.down))
                    guard x >= 0, x < width else { continue }
                    let yNorm: CGFloat
                    switch format {
                    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                        kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
                        kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
                        let sample = line.advanced(by: x).assumingMemoryBound(to: UInt8.self).pointee
                        yNorm = min(max((CGFloat(sample) - 16) / 219, 0), 1)
                    case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                        kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
                        kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
                        let sample = line.advanced(by: x).assumingMemoryBound(to: UInt8.self).pointee
                        yNorm = CGFloat(sample) / 255
                    case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
                        kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
                        let sample = line.advanced(by: x * 2).assumingMemoryBound(to: UInt16.self).pointee
                        yNorm = min(max((CGFloat(sample) - 4096) / 56064, 0), 1)
                    case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                        kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
                        let sample = line.advanced(by: x * 2).assumingMemoryBound(to: UInt16.self).pointee
                        yNorm = min(max(CGFloat(sample) / 65472, 0), 1)
                    default:
                        continue
                    }
                    switch cachedTransfer {
                    case .sdr:
                        total += yNorm
                    case .pq:
                        total += encodeSRGB(linearFromPQ(yNorm))
                    case .hlg:
                        total += encodeSRGB(linearFromHLG(yNorm))
                    }
                    count += 1
                }
                continue
            }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { continue }
            let line = base + y * CVPixelBufferGetBytesPerRow(buffer)
            let width = min(snapshot.width, CVPixelBufferGetWidth(buffer))
            for column in 0..<7 {
                let x = Int((center.x + radius * (CGFloat(column) / 3 - 1)).rounded(.down))
                guard x >= 0, x < width else { continue }
                switch format {
                case kCVPixelFormatType_32BGRA:
                    let pixel = line.advanced(by: x * 4).assumingMemoryBound(to: UInt8.self)
                    total += (0.0722 * CGFloat(pixel[0]) + 0.7152 * CGFloat(pixel[1]) + 0.2126 * CGFloat(pixel[2])) / 255
                case kCVPixelFormatType_64RGBAHalf:
                    let pixel = line.advanced(by: x * 8).assumingMemoryBound(to: Float16.self)
                    let r = linearFromPQ(CGFloat(pixel[0]))
                    let g = linearFromPQ(CGFloat(pixel[1]))
                    let b = linearFromPQ(CGFloat(pixel[2]))
                    total +=
                        0.2126 * encodeSRGB(1.22494017 * r - 0.22494017 * g)
                        + 0.7152 * encodeSRGB(-0.04205696 * r + 1.04205696 * g)
                        + 0.0722 * encodeSRGB(-0.01963755 * r - 0.07863604 * g + 1.09827360 * b)
                default:
                    continue
                }
                count += 1
            }
        }
        return count > 0 ? total / CGFloat(count) : nil
    }
}
#endif

private final class DisplayLinkTarget {
    weak var presenter: ScreenPresenter?

    init(_ presenter: ScreenPresenter) {
        self.presenter = presenter
    }

    @objc func tick() {
        presenter?.tick()
    }
}
