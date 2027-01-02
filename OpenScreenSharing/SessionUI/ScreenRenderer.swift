import Atomics
import CoreGraphics
import CoreVideo
import Metal
import QuartzCore
#if os(iOS)
import UIKit
#endif

nonisolated struct RenderDiagnosticCounters: Equatable, Sendable {
    var semaphoreTimeouts: UInt64 = 0
    var drawableUnavailable: UInt64 = 0
    var renderRetries: UInt64 = 0
    var maxDrawableWaitMs: Double = 0
}

nonisolated final class ScreenMetalContext: @unchecked Sendable {
    nonisolated struct Pipelines: @unchecked Sendable {
        var screen1Tap: MTLRenderPipelineState
        var screen1TapSharpen: MTLRenderPipelineState
        var screen4Tap: MTLRenderPipelineState
        var screen4TapSharpen: MTLRenderPipelineState
        var defaultScreenYCbCr: MTLRenderPipelineState
        var black: MTLRenderPipelineState
        var cursor: MTLRenderPipelineState
        var maskedCursor: MTLRenderPipelineState?
        var cursorInversion: MTLRenderPipelineState?
        var pointer: MTLRenderPipelineState
        var pointerReadsBackdrop: Bool
    }

    nonisolated struct YCbCrPipelineKey: Hashable, Sendable {
        var isHDR: Bool
        var is4Tap: Bool
        var is4TapChroma: Bool
        var isSubsampledChroma: Bool
        var transferMode: UInt32
        var isSharpened: Bool
    }

    private static let sharedState = LockedState<ScreenMetalContext?>(initialState: nil)
    private static let prewarmQueue = DispatchQueue(label: "io.nekohasekai.screensharing.metal-prewarm", qos: .utility)

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let library: MTLLibrary
    let pointerLibrary: MTLLibrary?
    let quadVertexFunction: MTLFunction
    let standardPipelines: Pipelines
    let linearSampler: MTLSamplerState
    let nearestSampler: MTLSamplerState
    let mipmappedSampler: MTLSamplerState

    private let screen1TapFunction: MTLFunction
    private let screen1TapSharpenFunction: MTLFunction
    private let screen4TapFunction: MTLFunction
    private let screen4TapSharpenFunction: MTLFunction
    private let defaultYCbCrFunction: MTLFunction
    private let pipelineCondition = NSCondition()
    private var hdrPipelinesResult: Result<Pipelines, any Error>?
    private var hdrBuildInFlight = false
    private var ycbcrPipelines: [YCbCrPipelineKey: MTLRenderPipelineState] = [:]
    private var ycbcrInFlight: Set<YCbCrPipelineKey> = []
    private var ycbcrFailedKeys: Set<YCbCrPipelineKey> = []
    #if DEBUG
    private var testHDRPipelineBuilder: (@Sendable () throws -> Pipelines)?
    private var testYCbCrPipelineBuilder: (@Sendable (YCbCrPipelineKey) throws -> MTLRenderPipelineState)?
    #endif
    private let hdrPrewarmed = ManagedAtomic<Bool>(false)
    let pipelineCacheGeneration = ManagedAtomic<UInt64>(0)

    static func shared() throws -> ScreenMetalContext {
        try sharedState.withLock { state in
            if let existing = state {
                return existing
            }
            let created = try ScreenMetalContext()
            state = created
            created.prewarmCommonSDRPipelines()
            return created
        }
    }

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw MessageError("MTLCreateSystemDefaultDevice returned no device") }
        guard let commandQueue = device.makeCommandQueue() else { throw MessageError("MTLDevice returned no command queue") }
        let library = try device.makeLibrary(source: ScreenRenderer.shaderSource, options: nil)
        guard let quadVertexFunction = library.makeFunction(name: "quadVertex") else {
            throw MessageError("Metal shader missing quadVertex")
        }
        let pointerLibrary = try? device.makeLibrary(source: ScreenRenderer.pointerShaderSource, options: nil)

        func makeScreenFunction(is4Tap: Bool, isSharpened: Bool) throws -> MTLFunction {
            let constants = MTLFunctionConstantValues()
            var is4TapValue = is4Tap
            var isSharpenedValue = isSharpened
            constants.setConstantValue(&is4TapValue, type: .bool, index: 0)
            constants.setConstantValue(&isSharpenedValue, type: .bool, index: 3)
            return try library.makeFunction(name: "screenFragment", constantValues: constants)
        }

        func makeDefaultYCbCrFunction() throws -> MTLFunction {
            let constants = MTLFunctionConstantValues()
            var is4TapValue = false
            var isSubsampledValue = false
            var transferModeValue: UInt32 = 0
            var isSharpenedValue = false
            var is4TapChromaValue = false
            constants.setConstantValue(&is4TapValue, type: .bool, index: 0)
            constants.setConstantValue(&isSubsampledValue, type: .bool, index: 1)
            constants.setConstantValue(&transferModeValue, type: .uint, index: 2)
            constants.setConstantValue(&isSharpenedValue, type: .bool, index: 3)
            constants.setConstantValue(&is4TapChromaValue, type: .bool, index: 4)
            return try library.makeFunction(name: "screenFragmentYCbCr", constantValues: constants)
        }

        let screen1TapFunction = try makeScreenFunction(is4Tap: false, isSharpened: false)
        let screen1TapSharpenFunction = try makeScreenFunction(is4Tap: false, isSharpened: true)
        let screen4TapFunction = try makeScreenFunction(is4Tap: true, isSharpened: false)
        let screen4TapSharpenFunction = try makeScreenFunction(is4Tap: true, isSharpened: true)
        let defaultYCbCrFunction = try makeDefaultYCbCrFunction()

        self.device = device
        self.commandQueue = commandQueue
        self.library = library
        self.pointerLibrary = pointerLibrary
        self.quadVertexFunction = quadVertexFunction
        self.screen1TapFunction = screen1TapFunction
        self.screen1TapSharpenFunction = screen1TapSharpenFunction
        self.screen4TapFunction = screen4TapFunction
        self.screen4TapSharpenFunction = screen4TapSharpenFunction
        self.defaultYCbCrFunction = defaultYCbCrFunction

        let standardPipelines = try Self.makePipelines(
            device: device,
            library: library,
            pointerLibrary: pointerLibrary,
            quadVertexFunction: quadVertexFunction,
            screen1TapFunction: screen1TapFunction,
            screen1TapSharpenFunction: screen1TapSharpenFunction,
            screen4TapFunction: screen4TapFunction,
            screen4TapSharpenFunction: screen4TapSharpenFunction,
            defaultYCbCrFunction: defaultYCbCrFunction,
            pixelFormat: .bgra8Unorm,
            cursorFunction: "cursorFragment",
            pointerFunction: "pointerFragment",
            invertsCursor: true
        )
        self.standardPipelines = standardPipelines

        self.ycbcrPipelines[
            YCbCrPipelineKey(
                isHDR: false,
                is4Tap: false,
                is4TapChroma: false,
                isSubsampledChroma: false,
                transferMode: 0,
                isSharpened: false
            )
        ] = standardPipelines.defaultScreenYCbCr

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
    }

    private static func makePipelines(
        device: MTLDevice,
        library: MTLLibrary,
        pointerLibrary: MTLLibrary?,
        quadVertexFunction: MTLFunction,
        screen1TapFunction: MTLFunction,
        screen1TapSharpenFunction: MTLFunction,
        screen4TapFunction: MTLFunction,
        screen4TapSharpenFunction: MTLFunction,
        defaultYCbCrFunction: MTLFunction,
        pixelFormat: MTLPixelFormat,
        cursorFunction: String,
        pointerFunction: String,
        invertsCursor: Bool
    ) throws -> Pipelines {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = quadVertexFunction
        descriptor.fragmentFunction = screen1TapFunction
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        let screen1Tap = try device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.fragmentFunction = screen1TapSharpenFunction
        let screen1TapSharpen = try device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.fragmentFunction = screen4TapFunction
        let screen4Tap = try device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.fragmentFunction = screen4TapSharpenFunction
        let screen4TapSharpen = try device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.fragmentFunction = defaultYCbCrFunction
        let defaultScreenYCbCr = try device.makeRenderPipelineState(descriptor: descriptor)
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
            screen1Tap: screen1Tap,
            screen1TapSharpen: screen1TapSharpen,
            screen4Tap: screen4Tap,
            screen4TapSharpen: screen4TapSharpen,
            defaultScreenYCbCr: defaultScreenYCbCr,
            black: black,
            cursor: cursor,
            pointer: pointer,
            pointerReadsBackdrop: backdropPointer != nil
        )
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

    #if DEBUG
    func setTestPipelineBuilders(
        hdr: (@Sendable () throws -> Pipelines)? = nil,
        ycbcr: (@Sendable (YCbCrPipelineKey) throws -> MTLRenderPipelineState)? = nil,
        clearCache: Bool = false
    ) {
        pipelineCondition.lock()
        while hdrBuildInFlight || !ycbcrInFlight.isEmpty {
            pipelineCondition.wait()
        }
        testHDRPipelineBuilder = hdr
        testYCbCrPipelineBuilder = ycbcr
        if clearCache {
            hdrPipelinesResult = nil
            ycbcrPipelines.removeAll(keepingCapacity: true)
            ycbcrFailedKeys.removeAll(keepingCapacity: true)
            ycbcrPipelines[
                YCbCrPipelineKey(
                    isHDR: false,
                    is4Tap: false,
                    is4TapChroma: false,
                    isSubsampledChroma: false,
                    transferMode: 0,
                    isSharpened: false
                )
            ] = standardPipelines.defaultScreenYCbCr
            pipelineCacheGeneration.wrappingIncrement(ordering: .releasing)
        }
        pipelineCondition.unlock()
    }
    #endif

    func hdrPipelines() -> Result<Pipelines, any Error> {
        pipelineCondition.lock()
        while hdrPipelinesResult == nil && hdrBuildInFlight {
            pipelineCondition.wait()
        }
        if let cached = hdrPipelinesResult {
            pipelineCondition.unlock()
            return cached
        }
        hdrBuildInFlight = true
        #if DEBUG
        let customBuilder = testHDRPipelineBuilder
        #endif
        pipelineCondition.unlock()

        let result: Result<Pipelines, any Error>
        do {
            let built: Pipelines
            #if DEBUG
            if let customBuilder {
                built = try customBuilder()
            } else {
                built = try Self.makePipelines(
                    device: device,
                    library: library,
                    pointerLibrary: pointerLibrary,
                    quadVertexFunction: quadVertexFunction,
                    screen1TapFunction: screen1TapFunction,
                    screen1TapSharpenFunction: screen1TapSharpenFunction,
                    screen4TapFunction: screen4TapFunction,
                    screen4TapSharpenFunction: screen4TapSharpenFunction,
                    defaultYCbCrFunction: defaultYCbCrFunction,
                    pixelFormat: .rgba16Float,
                    cursorFunction: "cursorFragmentPQ",
                    pointerFunction: "pointerFragmentPQ",
                    invertsCursor: false
                )
            }
            #else
            built = try Self.makePipelines(
                device: device,
                library: library,
                pointerLibrary: pointerLibrary,
                quadVertexFunction: quadVertexFunction,
                screen1TapFunction: screen1TapFunction,
                screen1TapSharpenFunction: screen1TapSharpenFunction,
                screen4TapFunction: screen4TapFunction,
                screen4TapSharpenFunction: screen4TapSharpenFunction,
                defaultYCbCrFunction: defaultYCbCrFunction,
                pixelFormat: .rgba16Float,
                cursorFunction: "cursorFragmentPQ",
                pointerFunction: "pointerFragmentPQ",
                invertsCursor: false
            )
            #endif
            result = .success(built)
        } catch {
            result = .failure(error)
        }

        pipelineCondition.lock()
        let published: Result<Pipelines, any Error>
        if let existing = hdrPipelinesResult {
            published = existing
        } else {
            hdrPipelinesResult = result
            published = result
            if case .success(let built) = result {
                let defaultKey = YCbCrPipelineKey(
                    isHDR: true,
                    is4Tap: false,
                    is4TapChroma: false,
                    isSubsampledChroma: false,
                    transferMode: 0,
                    isSharpened: false
                )
                if ycbcrPipelines[defaultKey] == nil {
                    ycbcrPipelines[defaultKey] = built.defaultScreenYCbCr
                }
            }
        }
        hdrBuildInFlight = false
        pipelineCondition.broadcast()
        pipelineCondition.unlock()
        return published
    }

    func prewarmHDRIfNeeded() {
        guard !hdrPrewarmed.load(ordering: .relaxed) else { return }
        guard hdrPrewarmed.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged else { return }
        Self.prewarmQueue.async { [self] in
            guard case .success = self.hdrPipelines() else { return }
            let keys: [YCbCrPipelineKey] = [
                YCbCrPipelineKey(isHDR: true, is4Tap: false, is4TapChroma: false, isSubsampledChroma: false, transferMode: 1, isSharpened: false),
                YCbCrPipelineKey(isHDR: true, is4Tap: true, is4TapChroma: true, isSubsampledChroma: false, transferMode: 0, isSharpened: false),
                YCbCrPipelineKey(isHDR: true, is4Tap: true, is4TapChroma: true, isSubsampledChroma: false, transferMode: 1, isSharpened: false),
                YCbCrPipelineKey(isHDR: true, is4Tap: true, is4TapChroma: false, isSubsampledChroma: true, transferMode: 0, isSharpened: false),
                YCbCrPipelineKey(isHDR: true, is4Tap: true, is4TapChroma: false, isSubsampledChroma: true, transferMode: 1, isSharpened: false),
            ]
            for key in keys {
                _ = self.ycbcrPipeline(for: key)
            }
        }
    }

    private func prewarmCommonSDRPipelines() {
        let keys: [YCbCrPipelineKey] = [
            YCbCrPipelineKey(isHDR: false, is4Tap: false, is4TapChroma: false, isSubsampledChroma: false, transferMode: 0, isSharpened: true),
            YCbCrPipelineKey(isHDR: false, is4Tap: true, is4TapChroma: false, isSubsampledChroma: true, transferMode: 0, isSharpened: false),
            YCbCrPipelineKey(isHDR: false, is4Tap: true, is4TapChroma: false, isSubsampledChroma: true, transferMode: 0, isSharpened: true),
            YCbCrPipelineKey(isHDR: false, is4Tap: true, is4TapChroma: true, isSubsampledChroma: true, transferMode: 0, isSharpened: false),
            YCbCrPipelineKey(isHDR: false, is4Tap: true, is4TapChroma: true, isSubsampledChroma: true, transferMode: 0, isSharpened: true),
            YCbCrPipelineKey(isHDR: false, is4Tap: true, is4TapChroma: true, isSubsampledChroma: false, transferMode: 0, isSharpened: false),
            YCbCrPipelineKey(isHDR: false, is4Tap: true, is4TapChroma: true, isSubsampledChroma: false, transferMode: 0, isSharpened: true),
        ]
        Self.prewarmQueue.async { [self] in
            for key in keys {
                _ = self.ycbcrPipeline(for: key)
            }
        }
    }

    func ycbcrPipeline(
        isHDR: Bool,
        is4Tap: Bool,
        is4TapChroma: Bool,
        isSubsampledChroma: Bool,
        transferMode: UInt32,
        isSharpened: Bool
    ) -> MTLRenderPipelineState? {
        let key = YCbCrPipelineKey(
            isHDR: isHDR,
            is4Tap: is4Tap,
            is4TapChroma: is4Tap ? is4TapChroma : false,
            isSubsampledChroma: is4Tap ? isSubsampledChroma : false,
            transferMode: transferMode,
            isSharpened: isSharpened
        )
        return ycbcrPipeline(for: key)
    }

    func ycbcrPipeline(for key: YCbCrPipelineKey) -> MTLRenderPipelineState? {
        pipelineCondition.lock()
        while ycbcrPipelines[key] == nil && ycbcrInFlight.contains(key) {
            pipelineCondition.wait()
        }
        if let cached = ycbcrPipelines[key] {
            pipelineCondition.unlock()
            return cached
        }
        if ycbcrFailedKeys.contains(key) {
            pipelineCondition.unlock()
            return fallbackYCbCrPipeline(isHDR: key.isHDR)
        }
        ycbcrInFlight.insert(key)
        #if DEBUG
        let customBuilder = testYCbCrPipelineBuilder
        #endif
        pipelineCondition.unlock()

        let built: MTLRenderPipelineState?
        #if DEBUG
        if let customBuilder {
            built = try? customBuilder(key)
        } else {
            let constants = MTLFunctionConstantValues()
            var is4TapValue = key.is4Tap
            var isSubsampledValue = key.isSubsampledChroma
            var transferModeValue = key.transferMode
            var isSharpenedValue = key.isSharpened
            var is4TapChromaValue = key.is4TapChroma
            constants.setConstantValue(&is4TapValue, type: .bool, index: 0)
            constants.setConstantValue(&isSubsampledValue, type: .bool, index: 1)
            constants.setConstantValue(&transferModeValue, type: .uint, index: 2)
            constants.setConstantValue(&isSharpenedValue, type: .bool, index: 3)
            constants.setConstantValue(&is4TapChromaValue, type: .bool, index: 4)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = quadVertexFunction
            descriptor.colorAttachments[0].pixelFormat = key.isHDR ? .rgba16Float : .bgra8Unorm
            if let function = try? library.makeFunction(name: "screenFragmentYCbCr", constantValues: constants) {
                descriptor.fragmentFunction = function
                built = try? device.makeRenderPipelineState(descriptor: descriptor)
            } else {
                built = nil
            }
        }
        #else
        let constants = MTLFunctionConstantValues()
        var is4TapValue = key.is4Tap
        var isSubsampledValue = key.isSubsampledChroma
        var transferModeValue = key.transferMode
        var isSharpenedValue = key.isSharpened
        var is4TapChromaValue = key.is4TapChroma
        constants.setConstantValue(&is4TapValue, type: .bool, index: 0)
        constants.setConstantValue(&isSubsampledValue, type: .bool, index: 1)
        constants.setConstantValue(&transferModeValue, type: .uint, index: 2)
        constants.setConstantValue(&isSharpenedValue, type: .bool, index: 3)
        constants.setConstantValue(&is4TapChromaValue, type: .bool, index: 4)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = quadVertexFunction
        descriptor.colorAttachments[0].pixelFormat = key.isHDR ? .rgba16Float : .bgra8Unorm
        if let function = try? library.makeFunction(name: "screenFragmentYCbCr", constantValues: constants) {
            descriptor.fragmentFunction = function
            built = try? device.makeRenderPipelineState(descriptor: descriptor)
        } else {
            built = nil
        }
        #endif

        pipelineCondition.lock()
        let published: MTLRenderPipelineState?
        if let existing = ycbcrPipelines[key] {
            published = existing
        } else if let built {
            ycbcrPipelines[key] = built
            published = built
        } else {
            ycbcrFailedKeys.insert(key)
            published = nil
        }
        ycbcrInFlight.remove(key)
        pipelineCondition.broadcast()
        pipelineCondition.unlock()

        if let published {
            return published
        }
        return fallbackYCbCrPipeline(isHDR: key.isHDR)
    }

    private func fallbackYCbCrPipeline(isHDR: Bool) -> MTLRenderPipelineState? {
        if isHDR {
            if case .success(let hdr) = hdrPipelines() {
                return hdr.defaultScreenYCbCr
            }
            return nil
        }
        return standardPipelines.defaultScreenYCbCr
    }
}

final class ScreenRenderer {
    fileprivate nonisolated static let commonShaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct QuadVertex {
            float4 position [[position]];
            float2 textureCoordinate;
        };

        static float3 sRGBToPQ(float3 encoded) {
            float3 linear = select(pow((encoded + 0.055) / 1.055, 2.4), encoded / 12.92, encoded <= 0.04045);
            float3x3 sRGBToDisplayP3 = float3x3(
                float3(0.82246197, 0.03319420, 0.01708263), float3(0.17753803, 0.96680580, 0.07239744), float3(0, 0, 0.91051993));
            float3 scaled = pow(sRGBToDisplayP3 * linear * 0.01, 0.1593017578125);
            return pow((0.8359375 + 18.8515625 * scaled) / (1 + 18.6875 * scaled), 78.84375);
        }

        static inline float3 pqToLinear(float3 pq) {
            float3 p = select(fast::powr(max(pq, 1e-30f), 1.0f / 78.84375f), 0.0f, pq <= 0.0f);
            float3 num = max(p - 0.8359375f, 0.0f);
            float3 ratio = num / max(18.8515625f - 18.6875f * p, 1e-6f);
            return select(fast::powr(max(ratio, 1e-30f), 1.0f / 0.1593017578125f), 0.0f, num <= 0.0f);
        }

        static inline float3 linearToPQ(float3 linear) {
            float3 scaled = select(fast::powr(max(linear, 1e-30f), 0.1593017578125f), 0.0f, linear <= 0.0f);
            float3 base = (0.8359375f + 18.8515625f * scaled) / (1.0f + 18.6875f * scaled);
            return fast::powr(base, 78.84375f);
        }

        static float3 hlgToLinear10000(float3 hlg, float3 lumaWeights) {
            float3 e = saturate(hlg);
            float3 scene = select((exp((e - 0.55991073) / 0.17883277) + 0.28466892) / 12.0, (e * e) / 3.0, e <= 0.5);
            float ys = max(dot(scene, lumaWeights), 1e-6);
            return scene * fast::powr(ys, 0.2f) * 0.1f;
        }

        """

    fileprivate nonisolated static let shaderSource =
        commonShaderSource + """

        constant bool kIs4Tap [[function_constant(0)]];
        constant bool kIsSubsampledChroma [[function_constant(1)]];
        constant uint kTransferMode [[function_constant(2)]];
        constant bool kSharpen [[function_constant(3)]];
        constant bool kIs4TapChroma [[function_constant(4)]];

        struct QuadUniforms {
            float4 rect;
            float4 textureRect;
        };

        struct Screen4TapUniforms {
            float4 uvBounds;
            float4 sampleStep;
        };

        struct ScreenSharpenUniforms {
            float4 uvBounds;
            float4 texelStep;
        };

        struct YCbCrUniforms {
            float4 col0;
            float4 col1;
            float4 col2;
            float4 lumaBounds;
            float4 chromaBounds;
            float4 sampleStep;
        };

        static inline float3 applyRCAS(
            float3 center,
            texture2d<float> texture,
            sampler textureSampler,
            float2 uv,
            constant ScreenSharpenUniforms &sharpen
        ) {
            float2 ox = float2(sharpen.texelStep.x, 0.0f);
            float2 oy = float2(0.0f, sharpen.texelStep.y);
            float2 lo = sharpen.uvBounds.xy;
            float2 hi = sharpen.uvBounds.zw;
            float3 north = texture.sample(textureSampler, clamp(uv - oy, lo, hi)).rgb;
            float3 south = texture.sample(textureSampler, clamp(uv + oy, lo, hi)).rgb;
            float3 west = texture.sample(textureSampler, clamp(uv - ox, lo, hi)).rgb;
            float3 east = texture.sample(textureSampler, clamp(uv + ox, lo, hi)).rgb;
            const float3 lumaWeights = float3(0.2126f, 0.7152f, 0.0722f);
            float cL = dot(center, lumaWeights);
            float nL = dot(north, lumaWeights);
            float sL = dot(south, lumaWeights);
            float wL = dot(west, lumaWeights);
            float eL = dot(east, lumaWeights);
            float minL = min(cL, min(min(nL, sL), min(wL, eL)));
            float maxL = max(cL, max(max(nL, sL), max(wL, eL)));
            float contrast = max(maxL - minL, 0.0f);
            if (contrast <= 1e-4f) {
                return center;
            }
            float3 minC = min(center, min(min(north, south), min(west, east)));
            float3 maxC = max(center, max(max(north, south), max(west, east)));
            float strength = clamp(sharpen.texelStep.z, 0.0f, 1.0f);
            float noiseGate = smoothstep(0.01f, 0.08f, contrast);
            float lobe = -0.18f * strength * noiseGate;
            float denom = 1.0f + 4.0f * lobe;
            float deltaL = (cL + lobe * (nL + sL + wL + eL)) / max(denom, 1e-4f) - cL;
            return saturate(clamp(center + deltaL, minC, maxC));
        }

        static inline float applyRCASLuma(
            float centerY,
            texture2d<float> lumaTexture,
            sampler lumaSampler,
            float2 uv,
            constant ScreenSharpenUniforms &sharpen,
            float yOffset,
            float yScale
        ) {
            float2 ox = float2(sharpen.texelStep.x, 0.0f);
            float2 oy = float2(0.0f, sharpen.texelStep.y);
            float2 lo = sharpen.uvBounds.xy;
            float2 hi = sharpen.uvBounds.zw;
            float cN = saturate((centerY - yOffset) * yScale);
            float nN = saturate((lumaTexture.sample(lumaSampler, clamp(uv - oy, lo, hi)).r - yOffset) * yScale);
            float sN = saturate((lumaTexture.sample(lumaSampler, clamp(uv + oy, lo, hi)).r - yOffset) * yScale);
            float wN = saturate((lumaTexture.sample(lumaSampler, clamp(uv - ox, lo, hi)).r - yOffset) * yScale);
            float eN = saturate((lumaTexture.sample(lumaSampler, clamp(uv + ox, lo, hi)).r - yOffset) * yScale);
            float minY = min(cN, min(min(nN, sN), min(wN, eN)));
            float maxY = max(cN, max(max(nN, sN), max(wN, eN)));
            float contrast = max(maxY - minY, 0.0f);
            if (contrast <= 1e-4f) {
                return centerY;
            }
            float strength = clamp(sharpen.texelStep.z, 0.0f, 1.0f);
            float noiseGate = smoothstep(0.01f, 0.08f, contrast);
            float lobe = -0.18f * strength * noiseGate;
            float denom = 1.0f + 4.0f * lobe;
            float sharpenedNorm = clamp((cN + lobe * (nN + sN + wN + eN)) / max(denom, 1e-4f), minY, maxY);
            return yOffset + saturate(sharpenedNorm) / max(yScale, 1e-4f);
        }

        vertex QuadVertex quadVertex(uint vertexID [[vertex_id]], constant QuadUniforms &quad [[buffer(0)]]) {
            float2 corner = float2(vertexID & 1, vertexID >> 1);
            QuadVertex out;
            out.position = float4(mix(quad.rect.xy, quad.rect.zw, corner), 0, 1);
            out.textureCoordinate = mix(quad.textureRect.xy, quad.textureRect.zw, corner);
            return out;
        }

        static inline float3 ycbcrToLinearSource(float y, float2 cbcr, constant YCbCrUniforms &params) {
            float3 rgb = params.col0.xyz * y + params.col1.xyz * cbcr.x + params.col2.xyz * cbcr.y;
            if (kTransferMode == 1u) {
                return pqToLinear(saturate(rgb));
            } else if (kTransferMode == 2u) {
                return hlgToLinear10000(rgb, float3(0.2627f, 0.6780f, 0.0593f));
            } else {
                return hlgToLinear10000(rgb, float3(0.22897456f, 0.69173852f, 0.07928691f));
            }
        }

        static inline float3 linearSourceToDisplayP3(float3 linear) {
            if (kTransferMode == 1u || kTransferMode == 2u) {
                const float3x3 bt2020ToDisplayP3 = float3x3(
                    float3(1.34357825f, -0.06529745f, 0.00282179f),
                    float3(-0.28217967f, 1.07578792f, -0.01959849f),
                    float3(-0.06139858f, -0.01049046f, 1.01677671f));
                return max(bt2020ToDisplayP3 * linear, 0.0f);
            }
            return max(linear, 0.0f);
        }

        fragment float4 screenFragment(
            QuadVertex in [[stage_in]],
            texture2d<float> texture [[texture(0)]],
            sampler textureSampler [[sampler(0)]],
            constant Screen4TapUniforms &params [[buffer(0), function_constant(kIs4Tap)]],
            constant ScreenSharpenUniforms &sharpen [[buffer(1), function_constant(kSharpen)]]
        ) {
            float3 rgb;
            if (kIs4Tap) {
                float2 ox = float2(params.sampleStep.x, 0.0f);
                float2 oy = float2(0.0f, params.sampleStep.y);
                float2 lo = params.uvBounds.xy;
                float2 hi = params.uvBounds.zw;
                float2 uv0 = clamp(in.textureCoordinate - ox - oy, lo, hi);
                float2 uv1 = clamp(in.textureCoordinate + ox - oy, lo, hi);
                float2 uv2 = clamp(in.textureCoordinate - ox + oy, lo, hi);
                float2 uv3 = clamp(in.textureCoordinate + ox + oy, lo, hi);
                rgb = 0.25f * (
                    texture.sample(textureSampler, uv0).rgb +
                    texture.sample(textureSampler, uv1).rgb +
                    texture.sample(textureSampler, uv2).rgb +
                    texture.sample(textureSampler, uv3).rgb
                );
            } else {
                rgb = texture.sample(textureSampler, in.textureCoordinate).rgb;
            }
            if (kSharpen) {
                rgb = applyRCAS(rgb, texture, textureSampler, in.textureCoordinate, sharpen);
            }
            return float4(rgb, 1.0f);
        }

        fragment float4 screenFragmentYCbCr(
            QuadVertex in [[stage_in]],
            texture2d<float> lumaTexture [[texture(0)]],
            texture2d<float> chromaTexture [[texture(1)]],
            sampler lumaSampler [[sampler(0)]],
            sampler chromaSampler [[sampler(1)]],
            constant YCbCrUniforms &params [[buffer(0)]],
            constant ScreenSharpenUniforms &sharpen [[buffer(1), function_constant(kSharpen)]]
        ) {
            if (kIs4Tap) {
                float2 ox = float2(params.sampleStep.x, 0.0f);
                float2 oy = float2(0.0f, params.sampleStep.y);
                float2 lLo = params.lumaBounds.xy;
                float2 lHi = params.lumaBounds.zw;
                float2 luv0 = clamp(in.textureCoordinate - ox - oy, lLo, lHi);
                float2 luv1 = clamp(in.textureCoordinate + ox - oy, lLo, lHi);
                float2 luv2 = clamp(in.textureCoordinate - ox + oy, lLo, lHi);
                float2 luv3 = clamp(in.textureCoordinate + ox + oy, lLo, lHi);
                float2 chromaOffset = float2(params.col1.w, params.col2.w);
                if (kTransferMode != 0u) {
                    float l0 = lumaTexture.sample(lumaSampler, luv0).r;
                    float l1 = lumaTexture.sample(lumaSampler, luv1).r;
                    float l2 = lumaTexture.sample(lumaSampler, luv2).r;
                    float l3 = lumaTexture.sample(lumaSampler, luv3).r;
                    if (kSharpen) {
                        float yAvg = 0.25f * (l0 + l1 + l2 + l3);
                        float yDelta = applyRCASLuma(yAvg, lumaTexture, lumaSampler, in.textureCoordinate, sharpen, params.col0.w, params.col0.x) - yAvg;
                        float yMax = min(1.0f, params.col0.w + 1.0f / max(params.col0.x, 1e-4f));
                        l0 = clamp(l0 + yDelta, params.col0.w, yMax);
                        l1 = clamp(l1 + yDelta, params.col0.w, yMax);
                        l2 = clamp(l2 + yDelta, params.col0.w, yMax);
                        l3 = clamp(l3 + yDelta, params.col0.w, yMax);
                    }
                    float2 cbcr0;
                    float2 cbcr1;
                    float2 cbcr2;
                    float2 cbcr3;
                    if (kIs4TapChroma) {
                        float2 cuv0 = luv0;
                        float2 cuv1 = luv1;
                        float2 cuv2 = luv2;
                        float2 cuv3 = luv3;
                        if (kIsSubsampledChroma) {
                            float2 cLo = params.chromaBounds.xy;
                            float2 cHi = params.chromaBounds.zw;
                            cuv0 = clamp(in.textureCoordinate - ox - oy, cLo, cHi);
                            cuv1 = clamp(in.textureCoordinate + ox - oy, cLo, cHi);
                            cuv2 = clamp(in.textureCoordinate - ox + oy, cLo, cHi);
                            cuv3 = clamp(in.textureCoordinate + ox + oy, cLo, cHi);
                        }
                        cbcr0 = chromaTexture.sample(chromaSampler, cuv0).rg - chromaOffset;
                        cbcr1 = chromaTexture.sample(chromaSampler, cuv1).rg - chromaOffset;
                        cbcr2 = chromaTexture.sample(chromaSampler, cuv2).rg - chromaOffset;
                        cbcr3 = chromaTexture.sample(chromaSampler, cuv3).rg - chromaOffset;
                    } else {
                        float2 cuv = kIsSubsampledChroma
                            ? clamp(in.textureCoordinate, params.chromaBounds.xy, params.chromaBounds.zw)
                            : in.textureCoordinate;
                        float2 cbcr = chromaTexture.sample(chromaSampler, cuv).rg - chromaOffset;
                        cbcr0 = cbcr;
                        cbcr1 = cbcr;
                        cbcr2 = cbcr;
                        cbcr3 = cbcr;
                    }
                    float3 p3_0 = linearSourceToDisplayP3(ycbcrToLinearSource(l0 - params.col0.w, cbcr0, params));
                    float3 p3_1 = linearSourceToDisplayP3(ycbcrToLinearSource(l1 - params.col0.w, cbcr1, params));
                    float3 p3_2 = linearSourceToDisplayP3(ycbcrToLinearSource(l2 - params.col0.w, cbcr2, params));
                    float3 p3_3 = linearSourceToDisplayP3(ycbcrToLinearSource(l3 - params.col0.w, cbcr3, params));
                    return float4(linearToPQ(0.25f * (p3_0 + p3_1 + p3_2 + p3_3)), 1.0f);
                }
                float yRaw = 0.25f * (
                    lumaTexture.sample(lumaSampler, luv0).r +
                    lumaTexture.sample(lumaSampler, luv1).r +
                    lumaTexture.sample(lumaSampler, luv2).r +
                    lumaTexture.sample(lumaSampler, luv3).r
                );
                if (kSharpen) {
                    yRaw = applyRCASLuma(yRaw, lumaTexture, lumaSampler, in.textureCoordinate, sharpen, params.col0.w, params.col0.x);
                }
                float y = yRaw - params.col0.w;
                float2 cbcr;
                if (kIs4TapChroma) {
                    float2 cuv0 = luv0;
                    float2 cuv1 = luv1;
                    float2 cuv2 = luv2;
                    float2 cuv3 = luv3;
                    if (kIsSubsampledChroma) {
                        float2 cLo = params.chromaBounds.xy;
                        float2 cHi = params.chromaBounds.zw;
                        cuv0 = clamp(in.textureCoordinate - ox - oy, cLo, cHi);
                        cuv1 = clamp(in.textureCoordinate + ox - oy, cLo, cHi);
                        cuv2 = clamp(in.textureCoordinate - ox + oy, cLo, cHi);
                        cuv3 = clamp(in.textureCoordinate + ox + oy, cLo, cHi);
                    }
                    cbcr = 0.25f * (
                        chromaTexture.sample(chromaSampler, cuv0).rg +
                        chromaTexture.sample(chromaSampler, cuv1).rg +
                        chromaTexture.sample(chromaSampler, cuv2).rg +
                        chromaTexture.sample(chromaSampler, cuv3).rg
                    ) - chromaOffset;
                } else {
                    float2 cuv = kIsSubsampledChroma
                        ? clamp(in.textureCoordinate, params.chromaBounds.xy, params.chromaBounds.zw)
                        : in.textureCoordinate;
                    cbcr = chromaTexture.sample(chromaSampler, cuv).rg - chromaOffset;
                }
                float3 rgb = saturate(params.col0.xyz * y + params.col1.xyz * cbcr.x + params.col2.xyz * cbcr.y);
                return float4(rgb, 1.0f);
            }
            float yRaw = lumaTexture.sample(lumaSampler, in.textureCoordinate).r;
            if (kSharpen) {
                yRaw = applyRCASLuma(yRaw, lumaTexture, lumaSampler, in.textureCoordinate, sharpen, params.col0.w, params.col0.x);
            }
            float y = yRaw - params.col0.w;
            float2 cbcr = chromaTexture.sample(chromaSampler, in.textureCoordinate).rg - float2(params.col1.w, params.col2.w);
            if (kTransferMode != 0u) {
                return float4(linearToPQ(linearSourceToDisplayP3(ycbcrToLinearSource(y, cbcr, params))), 1.0f);
            }
            float3 rgb = saturate(params.col0.xyz * y + params.col1.xyz * cbcr.x + params.col2.xyz * cbcr.y);
            return float4(rgb, 1.0f);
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

    fileprivate nonisolated static let pointerShaderSource =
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
            float3 linear = pqToLinear(saturate(destination.rgb)) * 100.0f;
            float3x3 displayP3ToSRGB = float3x3(
                float3(1.22494017, -0.04205696, -0.01963755), float3(-0.22494017, 1.04205696, -0.07863604), float3(0, 0, 1.09827360));
            linear = saturate(displayP3ToSRGB * linear);
            float3 backdrop = select(1.055 * pow(linear, 1 / 2.4) - 0.055, linear * 12.92, linear <= 0.0031308);
            float3 color = pointerBackdrop(backdrop, coverage.g, material.accessory);
            return float4(sRGBToPQ(pointerBackdrop(color, coverage.r, material.body)), 1);
        }
        """

    private struct QuadUniforms {
        var rect: SIMD4<Float>
        var textureRect: SIMD4<Float>
    }

    private struct Screen4TapUniforms: Equatable {
        var uvBounds: SIMD4<Float>
        var sampleStep: SIMD4<Float>
    }

    private struct ScreenSharpenUniforms: Equatable {
        var uvBounds: SIMD4<Float>
        var texelStep: SIMD4<Float>
    }

    private nonisolated struct YCbCrColorParams: Equatable, Sendable {
        var col0: SIMD4<Float>
        var col1: SIMD4<Float>
        var col2: SIMD4<Float>
        var transferMode: UInt32
    }

    private nonisolated struct YCbCrUniforms: Equatable, Sendable {
        var col0: SIMD4<Float>
        var col1: SIMD4<Float>
        var col2: SIMD4<Float>
        var lumaBounds: SIMD4<Float>
        var chromaBounds: SIMD4<Float>
        var sampleStep: SIMD4<Float>
    }

    private nonisolated struct ImageTexture: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let lumaReference: CVMetalTexture
        let lumaTexture: MTLTexture
        let chromaReference: CVMetalTexture?
        let chromaTexture: MTLTexture?
        var ycbcr: YCbCrColorParams?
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

    private static let textureCacheFlushInterval = 300
    private static let maxCachedCursorTextures = 16
    private static let fullTexture = SIMD4<Float>(0, 0, 1, 1)
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let displayP3PQ = CGColorSpace(name: CGColorSpace.displayP3_PQ)
    private let context: ScreenMetalContext
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let inFlightSemaphore = DispatchSemaphore(value: 3)
    private nonisolated let diagnosticCounters = LockedState(initialState: RenderDiagnosticCounters())
    private nonisolated let diagnosticCountersDirty = ManagedAtomic<Bool>(true)
    private var cachedPipelineGeneration: UInt64 = 0
    private var cachedHDRPipelines: ScreenMetalContext.Pipelines?
    private var lastYCbCrPipelineKey: ScreenMetalContext.YCbCrPipelineKey?
    private var lastYCbCrPipelineState: MTLRenderPipelineState?
    private var isHDR = false
    private var didReportHDRPipelineFailure = false
    private(set) var lastRenderAbortedForHDRFailure = false
    var isHDRForTesting: Bool { isHDR }
    private var colorSpaceName: CFString?
    private var colorSpaceBuffer: CVPixelBuffer?
    private var cachedColorAttachments: ColorAttachments?
    private var cachedAttachedColorSpaceName: CFString?
    private var cachedYCbCrAttachments: ColorAttachments?
    private var cachedYCbCrParams: YCbCrColorParams?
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
    private var cursorTextures: [(image: CGImage, texture: MTLTexture, mipmapsGenerated: Bool)] = []

    init(layer: CAMetalLayer, context: ScreenMetalContext? = nil) throws {
        let context = try context ?? ScreenMetalContext.shared()
        self.context = context
        self.device = context.device
        self.commandQueue = context.commandQueue
        self.linearSampler = context.linearSampler
        self.nearestSampler = context.nearestSampler
        self.mipmappedSampler = context.mipmappedSampler
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        #if os(iOS)
        layer.maximumDrawableCount = 3
        #elseif os(macOS)
        layer.displaySyncEnabled = true
        #endif
        renderPass.colorAttachments[0].loadAction = .clear
        renderPass.colorAttachments[0].storeAction = .store
        renderPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        let status = CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        guard status == kCVReturnSuccess else { throw MessageError("CVMetalTextureCacheCreate", status: status) }
    }

    nonisolated var diagnosticCountersSnapshot: RenderDiagnosticCounters {
        diagnosticCounters.withLock { $0 }
    }

    nonisolated func consumeDiagnosticCountersIfDirty() -> RenderDiagnosticCounters? {
        guard diagnosticCountersDirty.exchange(false, ordering: .acquiringAndReleasing) else { return nil }
        return diagnosticCounters.withLock { $0 }
    }

    nonisolated func resetDiagnosticCounters() {
        diagnosticCounters.withLock { $0 = RenderDiagnosticCounters() }
        diagnosticCountersDirty.store(true, ordering: .releasing)
    }

    nonisolated func recordRenderRetry() {
        diagnosticCounters.withLock { $0.renderRetries &+= 1 }
        diagnosticCountersDirty.store(true, ordering: .releasing)
    }

    private func recordSemaphoreTimeout() {
        diagnosticCounters.withLock { $0.semaphoreTimeouts &+= 1 }
        diagnosticCountersDirty.store(true, ordering: .releasing)
    }

    private func recordDrawableUnavailable() {
        diagnosticCounters.withLock { $0.drawableUnavailable &+= 1 }
        diagnosticCountersDirty.store(true, ordering: .releasing)
    }

    private func recordDrawableWait(_ milliseconds: Double) {
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        let updated = diagnosticCounters.withLock { counters -> Bool in
            guard milliseconds > counters.maxDrawableWaitMs else { return false }
            counters.maxDrawableWaitMs = milliseconds
            return true
        }
        if updated {
            diagnosticCountersDirty.store(true, ordering: .releasing)
        }
    }

    func prewarmHDRIfNeeded() {
        context.prewarmHDRIfNeeded()
    }

    struct Frame {
        var pixelBuffer: CVPixelBuffer?
        var framebuffer: Framebuffer?
        var strips: [CVPixelBuffer]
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
        var sharpenText: Bool = false
    }

    func flushCache(releaseBuffers: Bool) {
        if releaseBuffers {
            screenTexture = nil
            stripTextures.removeAll(keepingCapacity: false)
            colorSpaceBuffer = nil
            didConfigureColorSpace = false
            lastColorConfigEpoch = -1
            lastColorConfigFormat = 0
            lastColorConfigWidth = 0
            lastColorConfigHeight = 0
            cachedColorAttachments = nil
            cachedAttachedColorSpaceName = nil
            cachedHDRPipelines = nil
            lastYCbCrPipelineKey = nil
            lastYCbCrPipelineState = nil
            cursorTextures.removeAll(keepingCapacity: false)
            resetDiagnosticCounters()
        }
        if let textureCache {
            CVMetalTextureCacheFlush(textureCache, 0)
            textureCacheCreates = 0
        }
    }

    private func syncLocalPipelineCache() {
        let gen = context.pipelineCacheGeneration.load(ordering: .acquiring)
        if gen != cachedPipelineGeneration {
            cachedPipelineGeneration = gen
            cachedHDRPipelines = nil
            lastYCbCrPipelineKey = nil
            lastYCbCrPipelineState = nil
        }
    }

    private func resolvedHDRPipelines() -> Result<ScreenMetalContext.Pipelines, any Error> {
        syncLocalPipelineCache()
        if let cachedHDRPipelines {
            return .success(cachedHDRPipelines)
        }
        let result = context.hdrPipelines()
        if case .success(let built) = result {
            cachedHDRPipelines = built
        }
        return result
    }

    private func ycbcrPipeline(
        isHDR: Bool,
        is4Tap: Bool,
        is4TapChroma: Bool,
        isSubsampledChroma: Bool,
        transferMode: UInt32,
        isSharpened: Bool
    ) -> MTLRenderPipelineState? {
        syncLocalPipelineCache()
        let key = ScreenMetalContext.YCbCrPipelineKey(
            isHDR: isHDR,
            is4Tap: is4Tap,
            is4TapChroma: is4Tap ? is4TapChroma : false,
            isSubsampledChroma: is4Tap ? isSubsampledChroma : false,
            transferMode: transferMode,
            isSharpened: isSharpened
        )
        if key == lastYCbCrPipelineKey, let cached = lastYCbCrPipelineState {
            return cached
        }
        let resolved = context.ycbcrPipeline(for: key)
        if let resolved {
            lastYCbCrPipelineKey = key
            lastYCbCrPipelineState = resolved
        }
        return resolved
    }

    private func reportHDRPipelineFailureOnce(
        _ error: any Error,
        onFailure: ((_ error: any Error) -> Void)?,
        failed: @escaping @Sendable (_ error: (any Error)?) -> Void
    ) {
        guard !didReportHDRPipelineFailure else { return }
        didReportHDRPipelineFailure = true
        if let onFailure {
            onFailure(error)
        } else {
            failed(error)
        }
    }

    private static func clampedUVBounds(textureRect: SIMD4<Float>, width: Int, height: Int) -> SIMD4<Float> {
        let minU = min(textureRect.x, textureRect.z)
        let minV = min(textureRect.y, textureRect.w)
        let maxU = max(textureRect.x, textureRect.z)
        let maxV = max(textureRect.y, textureRect.w)
        let halfTexelX = 0.5 / Float(max(width, 1))
        let halfTexelY = 0.5 / Float(max(height, 1))
        var loX = minU + halfTexelX
        var hiX = maxU - halfTexelX
        if loX > hiX {
            let mid = 0.5 * (minU + maxU)
            loX = mid
            hiX = mid
        }
        var loY = minV + halfTexelY
        var hiY = maxV - halfTexelY
        if loY > hiY {
            let mid = 0.5 * (minV + maxV)
            loY = mid
            hiY = mid
        }
        return SIMD4<Float>(loX, loY, hiX, hiY)
    }

    func render(
        _ frame: Frame, in layer: CAMetalLayer,
        presented: (@Sendable (_ time: CFTimeInterval, _ composited: Bool) -> Void)?,
        succeeded: (@Sendable () -> Void)? = nil,
        failed: @escaping @Sendable (_ error: (any Error)?) -> Void,
        onFailure: ((_ error: any Error) -> Void)? = nil,
        onDrawableWait: ((_ milliseconds: Double) -> Void)? = nil
    ) -> Bool {
        lastRenderAbortedForHDRFailure = false
        guard frame.viewSize.width > 0, frame.viewSize.height > 0 else { return false }
        let primaryBuffer = frame.pixelBuffer ?? frame.strips.first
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
            if metadataChanged {
                let attachments = Self.readColorAttachments(primaryBuffer)
                primaryAttachments = attachments
                shouldConfigureLayer = true
                colorAttachmentsChanged = cachedColorAttachments != attachments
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
            switch configure(
                layer,
                for: screenTexture?.buffer ?? stripTextures.first?.buffer,
                epoch: frame.presentationEpoch,
                attachments: primaryAttachments
            ) {
            case .success:
                break
            case .failure(let error):
                lastRenderAbortedForHDRFailure = true
                reportHDRPipelineFailureOnce(error, onFailure: onFailure, failed: failed)
                return false
            }
        } else if let primaryBuffer {
            colorSpaceBuffer = primaryBuffer
        }
        let pipelines: ScreenMetalContext.Pipelines
        if isHDR {
            switch resolvedHDRPipelines() {
            case .success(let hdr):
                pipelines = hdr
            case .failure(let error):
                lastRenderAbortedForHDRFailure = true
                reportHDRPipelineFailureOnce(error, onFailure: onFailure, failed: failed)
                return false
            }
        } else {
            pipelines = context.standardPipelines
        }
        var drawnCursor: (texture: MTLTexture, inversion: MTLTexture?, rect: CGRect, sampler: MTLSamplerState, material: CursorMaterial?)?
        var pendingMipmapTexture: MTLTexture?
        if let cursor = frame.cursor, let cursorRect = frame.cursorRect, !frame.cursorShownBySystem || frame.loupe != nil {
            let mipmapped = cursor.scale > 1
            guard let entry = texture(for: cursor.image, mipmapped: mipmapped) else { return false }
            if entry.needsMipmaps {
                pendingMipmapTexture = entry.texture
            }
            var inversion: MTLTexture?
            if let image = cursor.inversion {
                guard let entry = self.texture(for: image, mipmapped: false) else { return false }
                inversion = entry.texture
            }
            drawnCursor = (
                entry.texture, inversion, cursorRect, mipmapped ? mipmappedSampler : sampler(pixelsPerTexel: frame.pixelsPerCursorPixel), cursor.material
            )
        }
        guard !Self.isPresentationProhibited(for: layer) else { return false }
        guard inFlightSemaphore.wait(timeout: .now() + .milliseconds(1)) == .success else {
            recordSemaphoreTimeout()
            return false
        }
        var semaphoreOwnedByCommandBuffer = false
        defer {
            if !semaphoreOwnedByCommandBuffer {
                inFlightSemaphore.signal()
            }
        }
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return false }
        let drawableStart = CACurrentMediaTime()
        let drawable = layer.nextDrawable()
        let drawableWaitMs = (CACurrentMediaTime() - drawableStart) * 1000
        recordDrawableWait(drawableWaitMs)
        onDrawableWait?(drawableWaitMs)
        guard let drawable else {
            recordDrawableUnavailable()
            return false
        }
        if let pendingMipmapTexture {
            guard let blit = commandBuffer.makeBlitCommandEncoder() else { return false }
            blit.generateMipmaps(for: pendingMipmapTexture)
            blit.endEncoding()
        }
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
        var boundPipeline: ObjectIdentifier?
        var boundLumaSampler: ObjectIdentifier?
        var boundChromaSampler: ObjectIdentifier?
        var boundYCbCr: YCbCrUniforms?
        var boundScreen4Tap: Screen4TapUniforms?
        var boundSharpen: ScreenSharpenUniforms?
        var drawAborted = false
        func setQuad(_ rect: CGRect, textureRect: SIMD4<Float> = ScreenRenderer.fullTexture) {
            var quad = QuadUniforms(rect: ndc(rect, in: frame.viewSize), textureRect: textureRect)
            encoder.setVertexBytes(&quad, length: MemoryLayout<QuadUniforms>.size, index: 0)
        }
        func drawImage(_ image: ImageTexture, rect: CGRect, textureRect: SIMD4<Float> = ScreenRenderer.fullTexture) {
            setQuad(rect, textureRect: textureRect)
            let quadPixelWidth = max(rect.width * drawableScaleX, 1)
            let quadPixelHeight = max(rect.height * drawableScaleY, 1)
            let du = CGFloat(abs(textureRect.z - textureRect.x))
            let dv = CGFloat(abs(textureRect.w - textureRect.y))
            let footprintX = du * CGFloat(image.lumaTexture.width) / quadPixelWidth
            let footprintY = dv * CGFloat(image.lumaTexture.height) / quadPixelHeight
            let is4Tap = max(footprintX, footprintY) > 1.25
            let isScaled = abs(frame.pixelsPerImagePixel - 1.0) > 0.02
            let shouldSharpen = frame.sharpenText && isScaled && frame.pixelsPerImagePixel < 2
            let lumaSamplerID = ObjectIdentifier(sampler)
            if boundLumaSampler != lumaSamplerID {
                encoder.setFragmentSamplerState(sampler, index: 0)
                boundLumaSampler = lumaSamplerID
            }
            if let chromaTexture = image.chromaTexture, let ycbcrParams = image.ycbcr {
                let shouldSharpenYCbCr = shouldSharpen && !isHDR
                let chromaFootprintX = du * CGFloat(chromaTexture.width) / quadPixelWidth
                let chromaFootprintY = dv * CGFloat(chromaTexture.height) / quadPixelHeight
                let is4TapChroma = is4Tap && max(chromaFootprintX, chromaFootprintY) > 1.25
                guard let pso = ycbcrPipeline(
                    isHDR: isHDR,
                    is4Tap: is4Tap,
                    is4TapChroma: is4TapChroma,
                    isSubsampledChroma: image.isSubsampledChroma,
                    transferMode: ycbcrParams.transferMode,
                    isSharpened: shouldSharpenYCbCr
                ) else {
                    drawAborted = true
                    return
                }
                let psoID = ObjectIdentifier(pso)
                if boundPipeline != psoID {
                    encoder.setRenderPipelineState(pso)
                    boundPipeline = psoID
                    boundScreen4Tap = nil
                    boundSharpen = nil
                }
                let chromaSampler = image.isSubsampledChroma ? linearSampler : sampler
                let chromaSamplerID = ObjectIdentifier(chromaSampler)
                if boundChromaSampler != chromaSamplerID {
                    encoder.setFragmentSamplerState(chromaSampler, index: 1)
                    boundChromaSampler = chromaSamplerID
                }
                var uniforms = YCbCrUniforms(
                    col0: ycbcrParams.col0,
                    col1: ycbcrParams.col1,
                    col2: ycbcrParams.col2,
                    lumaBounds: .zero,
                    chromaBounds: .zero,
                    sampleStep: .zero
                )
                if is4Tap {
                    uniforms.lumaBounds = Self.clampedUVBounds(
                        textureRect: textureRect, width: image.lumaTexture.width, height: image.lumaTexture.height)
                    if image.isSubsampledChroma {
                        uniforms.chromaBounds = Self.clampedUVBounds(
                            textureRect: textureRect, width: chromaTexture.width, height: chromaTexture.height)
                    }
                    uniforms.sampleStep = SIMD4<Float>(
                        Float(0.25 * du / quadPixelWidth),
                        Float(0.25 * dv / quadPixelHeight),
                        0,
                        0
                    )
                }
                if boundYCbCr != uniforms {
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<YCbCrUniforms>.size, index: 0)
                    boundYCbCr = uniforms
                }
                if shouldSharpenYCbCr {
                    let invLumaWidth = 1.0 / Float(max(image.lumaTexture.width, 1))
                    let invLumaHeight = 1.0 / Float(max(image.lumaTexture.height, 1))
                    let sharpenStepX = is4Tap ? max(Float(du / quadPixelWidth), invLumaWidth) : invLumaWidth
                    let sharpenStepY = is4Tap ? max(Float(dv / quadPixelHeight), invLumaHeight) : invLumaHeight
                    var sharpenUniforms = ScreenSharpenUniforms(
                        uvBounds: Self.clampedUVBounds(
                            textureRect: textureRect, width: image.lumaTexture.width, height: image.lumaTexture.height),
                        texelStep: SIMD4<Float>(
                            sharpenStepX,
                            sharpenStepY,
                            is4Tap ? 0.30 : 0.38,
                            0.0
                        )
                    )
                    if boundSharpen != sharpenUniforms {
                        encoder.setFragmentBytes(&sharpenUniforms, length: MemoryLayout<ScreenSharpenUniforms>.size, index: 1)
                        boundSharpen = sharpenUniforms
                    }
                }
                encoder.setFragmentTexture(image.lumaTexture, index: 0)
                encoder.setFragmentTexture(chromaTexture, index: 1)
            } else {
                let shouldSharpenRGB = shouldSharpen && !isHDR
                let pso =
                    if is4Tap {
                        shouldSharpenRGB ? pipelines.screen4TapSharpen : pipelines.screen4Tap
                    } else {
                        shouldSharpenRGB ? pipelines.screen1TapSharpen : pipelines.screen1Tap
                    }
                let psoID = ObjectIdentifier(pso)
                if boundPipeline != psoID {
                    encoder.setRenderPipelineState(pso)
                    boundPipeline = psoID
                    boundYCbCr = nil
                    boundSharpen = nil
                }
                if is4Tap {
                    var screenParams = Screen4TapUniforms(
                        uvBounds: Self.clampedUVBounds(
                            textureRect: textureRect, width: image.lumaTexture.width, height: image.lumaTexture.height),
                        sampleStep: SIMD4<Float>(
                            Float(0.25 * du / quadPixelWidth),
                            Float(0.25 * dv / quadPixelHeight),
                            0,
                            0
                        )
                    )
                    if boundScreen4Tap != screenParams {
                        encoder.setFragmentBytes(&screenParams, length: MemoryLayout<Screen4TapUniforms>.size, index: 0)
                        boundScreen4Tap = screenParams
                    }
                }
                if shouldSharpenRGB {
                    let invLumaWidth = 1.0 / Float(max(image.lumaTexture.width, 1))
                    let invLumaHeight = 1.0 / Float(max(image.lumaTexture.height, 1))
                    let sharpenStepX = is4Tap ? max(Float(du / quadPixelWidth), invLumaWidth) : invLumaWidth
                    let sharpenStepY = is4Tap ? max(Float(dv / quadPixelHeight), invLumaHeight) : invLumaHeight
                    var sharpenUniforms = ScreenSharpenUniforms(
                        uvBounds: Self.clampedUVBounds(
                            textureRect: textureRect, width: image.lumaTexture.width, height: image.lumaTexture.height),
                        texelStep: SIMD4<Float>(
                            sharpenStepX,
                            sharpenStepY,
                            is4Tap ? 0.30 : 0.38,
                            0.0
                        )
                    )
                    if boundSharpen != sharpenUniforms {
                        encoder.setFragmentBytes(&sharpenUniforms, length: MemoryLayout<ScreenSharpenUniforms>.size, index: 1)
                        boundSharpen = sharpenUniforms
                    }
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
                    if drawAborted { return }
                }
            }
            guard !drawAborted, drawsCursor, let drawnCursor else { return }
            boundPipeline = nil
            boundLumaSampler = nil
            boundYCbCr = nil
            boundScreen4Tap = nil
            boundSharpen = nil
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
        if !drawAborted, let loupe = frame.loupe {
            let texW = drawable.texture.width
            let texH = drawable.texture.height
            let rawX0 = loupe.frame.minX * drawableScaleX
            let rawY0 = loupe.frame.minY * drawableScaleY
            let rawX1 = loupe.frame.maxX * drawableScaleX
            let rawY1 = loupe.frame.maxY * drawableScaleY
            if rawX0.isFinite && rawY0.isFinite && rawX1.isFinite && rawY1.isFinite {
                let x0 = min(max(Int(rawX0.rounded()), 0), texW)
                let y0 = min(max(Int(rawY0.rounded()), 0), texH)
                let x1 = min(max(Int(rawX1.rounded()), 0), texW)
                let y1 = min(max(Int(rawY1.rounded()), 0), texH)
                if x1 > x0 && y1 > y0 {
                    encoder.setScissorRect(MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
                    setQuad(loupe.frame)
                    boundPipeline = nil
                    boundYCbCr = nil
                    boundScreen4Tap = nil
                    boundSharpen = nil
                    encoder.setRenderPipelineState(pipelines.black)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    drawContent(dx: loupe.frame.minX - loupe.source.minX, dy: loupe.frame.minY - loupe.source.minY, drawsCursor: true)
                }
            }
        }
        encoder.endEncoding()
        if drawAborted {
            if isHDR, case .failure(let error) = context.hdrPipelines() {
                lastRenderAbortedForHDRFailure = true
                reportHDRPipelineFailureOnce(error, onFailure: onFailure, failed: failed)
            }
            return false
        }
        let containsImage = screenTexture != nil || !stripTextures.isEmpty
        let semaphore = inFlightSemaphore
        commandBuffer.addCompletedHandler { [screenTexture, stripTextures, framebuffer = frame.framebuffer, semaphore] buffer in
            semaphore.signal()
            // CoreVideo textures and the framebuffer pool's read lease must survive GPU completion.
            withExtendedLifetime((screenTexture, stripTextures, framebuffer)) {}
            if buffer.status == .error {
                if let nsError = buffer.error as NSError?,
                    nsError.domain == MTLCommandBufferErrorDomain,
                    nsError.code == MTLCommandBufferError.notPermitted.rawValue
                {
                    return
                }
                failed(buffer.error)
                return
            }
            succeeded?()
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
                    failed(nil)
                    return
                }
                if containsImage {
                    presented(time, false)
                }
            }
        }
        #endif
        if let pendingMipmapTexture, let index = cursorTextures.firstIndex(where: { $0.texture === pendingMipmapTexture }) {
            cursorTextures[index].mipmapsGenerated = true
        }
        commandBuffer.present(drawable)
        semaphoreOwnedByCommandBuffer = true
        commandBuffer.commit()
        return true
    }

    fileprivate static func isPresentationProhibited(for layer: CAMetalLayer) -> Bool {
        #if os(iOS)
        let app = UIApplication.shared
        if !app.isProtectedDataAvailable || app.applicationState == .background {
            return true
        }
        if let scene = (layer.delegate as? UIView)?.window?.windowScene,
            scene.activationState == .background
        {
            return true
        }
        return false
        #else
        return false
        #endif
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

    private func matchesCachedColorConfig(_ pixelBuffer: CVPixelBuffer, attachments: ColorAttachments) -> Bool {
        guard !attachments.hasCustomColorAttachments,
            let cached = cachedColorAttachments,
            !cached.hasCustomColorAttachments,
            cached == attachments
        else { return false }
        if isHDR {
            return true
        }
        guard let attached = CVImageBufferGetColorSpace(pixelBuffer)?.takeUnretainedValue() else {
            return cachedAttachedColorSpaceName == nil
        }
        guard let name = attached.name, let cachedName = cachedAttachedColorSpaceName else {
            return false
        }
        return name === cachedName || CFEqual(name, cachedName)
    }

    private func configure(
        _ layer: CAMetalLayer,
        for pixelBuffer: CVPixelBuffer?,
        epoch: Int,
        attachments preloadedAttachments: ColorAttachments?
    ) -> Result<Void, any Error> {
        let attachments = preloadedAttachments ?? pixelBuffer.map(Self.readColorAttachments)
        let hdr = attachments.map(Self.isHDR) ?? false
        if hdr {
            if case .failure(let error) = context.hdrPipelines() {
                if isHDR {
                    isHDR = false
                    layer.pixelFormat = .bgra8Unorm
                    if #available(iOS 16, *) {
                        layer.wantsExtendedDynamicRangeContent = false
                        layer.edrMetadata = nil
                    }
                }
                return .failure(error)
            }
        }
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
        guard !didConfigureColorSpace || colorSpaceBuffer !== pixelBuffer else { return .success(()) }
        let attachedColorSpace = pixelBuffer.flatMap { CVImageBufferGetColorSpace($0)?.takeUnretainedValue() }
        if didConfigureColorSpace, let pixelBuffer, let attachments, matchesCachedColorConfig(pixelBuffer, attachments: attachments) {
            colorSpaceBuffer = pixelBuffer
            return .success(())
        }
        didConfigureColorSpace = true
        colorSpaceBuffer = pixelBuffer
        if let attachments, !attachments.hasCustomColorAttachments {
            if hdr || attachedColorSpace == nil {
                cachedColorAttachments = attachments
                cachedAttachedColorSpaceName = nil
            } else if let attachedName = attachedColorSpace?.name {
                cachedColorAttachments = attachments
                cachedAttachedColorSpaceName = attachedName
            } else {
                cachedColorAttachments = nil
                cachedAttachedColorSpaceName = nil
            }
        } else {
            cachedColorAttachments = nil
            cachedAttachedColorSpaceName = nil
        }
        if pixelBuffer == nil {
            cachedYCbCrAttachments = nil
            cachedYCbCrParams = nil
            cachedYCbCrFormat = 0
        }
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
        if let name, name == colorSpaceName { return .success(()) }
        if name == nil, layer.colorspace == colorSpace { return .success(()) }
        colorSpaceName = name
        layer.colorspace = colorSpace
        return .success(())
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
                screenTexture?.ycbcr = ycbcrParams(for: pixelBuffer, format: format, preloadedAttachments: primaryAttachments)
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
            let attachments = (band == 0 || refreshExistingUniforms) ? primaryAttachments : nil
            if band < stripTextures.count {
                if stripTextures[band].buffer !== buffer {
                    guard let texture = makeTexture(buffer, stripCount: stripCount, preloadedAttachments: attachments) else { return false }
                    stripTextures[band] = texture
                } else if refreshExistingUniforms,
                    stripTextures[band].chromaTexture != nil,
                    let format = Self.biPlanarFormat(for: CVPixelBufferGetPixelFormatType(buffer))
                {
                    stripTextures[band].ycbcr = ycbcrParams(for: buffer, format: format, preloadedAttachments: primaryAttachments)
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

    private static func makeYCbCrParams(for attachments: ColorAttachments, format: BiPlanarFormat) -> YCbCrColorParams {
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

        return YCbCrColorParams(
            col0: SIMD4<Float>(yScale, yScale, yScale, yOffset),
            col1: SIMD4<Float>(0, gCb * cScale, bCb * cScale, cOffset),
            col2: SIMD4<Float>(rCr * cScale, gCr * cScale, 0, cOffset),
            transferMode: transferMode
        )
    }

    private func ycbcrParams(
        for pixelBuffer: CVPixelBuffer,
        format: BiPlanarFormat,
        preloadedAttachments: ColorAttachments?
    ) -> YCbCrColorParams {
        let pixelFormatType = CVPixelBufferGetPixelFormatType(pixelBuffer)
        if let attachments = preloadedAttachments, attachments.pixelFormat == pixelFormatType {
            if cachedYCbCrFormat == pixelFormatType, cachedYCbCrAttachments == attachments, let cached = cachedYCbCrParams {
                return cached
            }
            let params = Self.makeYCbCrParams(for: attachments, format: format)
            cachedYCbCrAttachments = attachments
            cachedYCbCrParams = params
            cachedYCbCrFormat = pixelFormatType
            return params
        }
        if cachedYCbCrFormat == pixelFormatType, let cached = cachedYCbCrParams {
            return cached
        }
        let attachments = Self.readColorAttachments(pixelBuffer)
        if cachedYCbCrFormat == pixelFormatType, cachedYCbCrAttachments == attachments, let cached = cachedYCbCrParams {
            return cached
        }
        let params = Self.makeYCbCrParams(for: attachments, format: format)
        cachedYCbCrAttachments = attachments
        cachedYCbCrParams = params
        cachedYCbCrFormat = pixelFormatType
        return params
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
            let params = ycbcrParams(for: pixelBuffer, format: format, preloadedAttachments: preloadedAttachments)
            return ImageTexture(
                buffer: pixelBuffer,
                lumaReference: lumaRef,
                lumaTexture: lumaTexture,
                chromaReference: chromaRef,
                chromaTexture: chromaTexture,
                ycbcr: params,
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

    private func texture(for image: CGImage, mipmapped: Bool) -> (texture: MTLTexture, needsMipmaps: Bool)? {
        if let index = cursorTextures.firstIndex(where: { $0.image === image && (!mipmapped || $0.texture.mipmapLevelCount > 1) }) {
            let entry = cursorTextures[index]
            if index != cursorTextures.count - 1 {
                cursorTextures.remove(at: index)
                cursorTextures.append(entry)
            }
            return (entry.texture, mipmapped && !entry.mipmapsGenerated)
        }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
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
        if let existingIndex = cursorTextures.firstIndex(where: { $0.image === image }) {
            cursorTextures.remove(at: existingIndex)
        } else if cursorTextures.count >= Self.maxCachedCursorTextures {
            cursorTextures.removeFirst()
        }
        cursorTextures.append((image, texture, false))
        return (texture, mipmapped)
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
    private static let maxConsecutiveGPUErrors = 5
    #if os(macOS)
    private static let presentationProbeInterval = 60
    #endif

    private enum RenderResult {
        case rendered
        case retry
        case deferUntilChanged
    }

    private enum FrameRateTier: Equatable {
        case high
        case low
    }

    private static let lowCadenceInterval: CFTimeInterval = 1.0 / 15.0
    private static let lowCadenceStepDownStreak = 3

    private unowned let screen: any RemoteScreen
    private unowned let controller: SessionController
    private let pipeline: DisplayPipeline
    private let layer: CAMetalLayer
    private var renderer: ScreenRenderer?
    private var displayLink: CADisplayLink?
    private var presentationTimer: DispatchSourceTimer?
    private var presentationTimerGeneration: UInt64 = 0
    private var scheduledTimerGeneration: UInt64 = 0
    private var presentationTick: CFTimeInterval = 0
    private var needsRender = true
    private var renderedThisFrame = false
    private var commits = 0
    private var commitsSinceWake = 0
    private var lastCommitTime: CFTimeInterval = 0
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
    private var frameRateTier: FrameRateTier = .high
    private var lastRenderTime: CFTimeInterval = 0
    private var lastArrivalTime: CFTimeInterval = 0
    private var lastArrivalInterval: CFTimeInterval = .infinity
    private var lastPictureGeneration: Int?
    private var lowCadenceStreak = 0
    private var cursorOverDarkBackdrop: Bool?
    private var sharpenText = AppSettings.shared.sharpenText
    private nonisolated(unsafe) var sharpenTextObserver: (any NSObjectProtocol)?
    #if os(iOS)
    private static let doubleBufferStallThresholdMs: Double = 6.0
    private static let doubleBufferStallStreakLimit = 3
    private static let doubleBufferFallbackDuration: CFTimeInterval = 10.0
    private var currentMaximumDrawableCount = 3
    private var doubleBufferStallStreak = 0
    private var doubleBufferFallbackUntil: CFTimeInterval = 0
    private let backdropSampleQueue = DispatchQueue(label: "io.nekohasekai.screensharing.backdrop-luma", qos: .utility)
    private var backdropSampleInFlight = false
    private var lastBackdropSampleTime: CFTimeInterval = 0
    private var lastBackdropCursorTime: CFTimeInterval = 0
    private var lastBackdropCursorPosition = CGPoint.zero
    #endif
    private nonisolated let displayLinkRunning = ManagedAtomic<Bool>(false)
    private nonisolated let lowFrameRateTier = ManagedAtomic<Bool>(false)
    private nonisolated let wakePending = ManagedAtomic<Bool>(false)
    private nonisolated let pausedForOcclusion = ManagedAtomic<Bool>(false)
    private nonisolated let gpuErrorPendingReset = ManagedAtomic<Bool>(false)
    private var consecutiveCommandBufferErrors = 0
    private var lastGPUErrorEpoch = -1

    var isLowFrameRateTierForTesting: Bool {
        frameRateTier == .low
    }

    init(screen: any RemoteScreen, controller: SessionController, layer: CAMetalLayer, context: ScreenMetalContext? = nil) {
        self.screen = screen
        self.controller = controller
        pipeline = controller.pipeline
        self.layer = layer
        do {
            renderer = try ScreenRenderer(layer: layer, context: context)
            #if os(iOS)
            currentMaximumDrawableCount = layer.maximumDrawableCount
            #endif
            if controller.displaySupportsHDR {
                renderer?.prewarmHDRIfNeeded()
            }
        } catch {
            DispatchQueue.main.async { [controller] in controller.drawingFailed(error) }
        }
        let displayLinkRunning = self.displayLinkRunning
        let lowFrameRateTier = self.lowFrameRateTier
        let wakePending = self.wakePending
        let pausedForOcclusion = self.pausedForOcclusion
        pipeline.setWakeHandler { [weak self] in
            let isLowTier = lowFrameRateTier.load(ordering: .acquiring)
            guard isLowTier || !displayLinkRunning.load(ordering: .sequentiallyConsistent),
                !pausedForOcclusion.load(ordering: .acquiring)
            else { return }
            guard wakePending.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged else { return }
            DispatchQueue.main.async { self?.contentChanged() }
        }
    }

    deinit {
        if let sharpenTextObserver {
            NotificationCenter.default.removeObserver(sharpenTextObserver)
        }
        MainActor.assumeIsolated {
            displayLink?.invalidate()
            displayLinkRunning.store(false, ordering: .releasing)
            presentationTimer?.cancel()
            pipeline.setWakeHandler(nil)
        }
    }

    func start(_ makeLink: (_ target: Any, _ selector: Selector) -> CADisplayLink) {
        if let sharpenTextObserver {
            NotificationCenter.default.removeObserver(sharpenTextObserver)
            self.sharpenTextObserver = nil
        }
        sharpenText = AppSettings.shared.sharpenText
        sharpenTextObserver = NotificationCenter.default.addObserver(
            forName: AppSettings.sharpenTextDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sharpenText = AppSettings.shared.sharpenText
                self.setNeedsRender()
            }
        }
        let link = makeLink(DisplayLinkTarget(self), #selector(DisplayLinkTarget.tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
        pausedForOcclusion.store(false, ordering: .releasing)
        displayLinkRunning.store(true, ordering: .releasing)
        consecutiveCommandBufferErrors = 0
        lastGPUErrorEpoch = -1
        gpuErrorPendingReset.store(false, ordering: .releasing)
        commitsSinceWake = 0
        refreshRate = 0
        frameRateTier = .high
        lowFrameRateTier.store(false, ordering: .releasing)
        lastRenderTime = 0
        lastArrivalTime = 0
        lastArrivalInterval = .infinity
        lastPictureGeneration = nil
        lowCadenceStreak = 0
        #if os(iOS)
        currentMaximumDrawableCount = layer.maximumDrawableCount
        doubleBufferStallStreak = 0
        doubleBufferFallbackUntil = 0
        updateMaximumDrawableCountIfNeeded()
        #endif
        renderer?.resetDiagnosticCounters()
        syncRenderDiagnosticCounters()
        if controller.displaySupportsHDR {
            renderer?.prewarmHDRIfNeeded()
        }
    }

    func stop() {
        if let sharpenTextObserver {
            NotificationCenter.default.removeObserver(sharpenTextObserver)
            self.sharpenTextObserver = nil
        }
        displayLink?.invalidate()
        displayLink = nil
        displayLinkRunning.store(false, ordering: .releasing)
        presentationTimerGeneration &+= 1
        scheduledTimerGeneration = 0
        presentationTimer?.cancel()
        presentationTimer = nil
        lastSnapshot = nil
        frameRateTier = .high
        lowFrameRateTier.store(false, ordering: .releasing)
        lastRenderTime = 0
        lastArrivalTime = 0
        lastArrivalInterval = .infinity
        lastPictureGeneration = nil
        lowCadenceStreak = 0
        consecutiveCommandBufferErrors = 0
        lastGPUErrorEpoch = -1
        gpuErrorPendingReset.store(false, ordering: .releasing)
        #if os(iOS)
        doubleBufferStallStreak = 0
        doubleBufferFallbackUntil = 0
        if currentMaximumDrawableCount != 3 {
            layer.maximumDrawableCount = 3
            currentMaximumDrawableCount = 3
        }
        #endif
        renderer?.flushCache(releaseBuffers: true)
        syncRenderDiagnosticCounters()
    }

    func setRefreshRate(_ rate: Int) {
        guard rate > 0, rate != refreshRate else { return }
        refreshRate = rate
        applyFrameRateRange()
        controller.screenRefreshRateDidChange(rate)
    }

    private func applyFrameRateRange() {
        guard refreshRate > 0 else { return }
        let maximum = Float(refreshRate)
        switch frameRateTier {
        case .high:
            let minimum = min(Float(60), maximum)
            displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: minimum, maximum: maximum, preferred: maximum)
        case .low:
            let cap = min(Float(60), maximum)
            let minimum = min(Float(10), cap)
            let preferred = min(Float(30), cap)
            displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: minimum, maximum: cap, preferred: preferred)
        }
    }

    private func setFrameRateTier(_ tier: FrameRateTier) {
        guard tier != frameRateTier else { return }
        frameRateTier = tier
        lowFrameRateTier.store(tier == .low, ordering: .releasing)
        applyFrameRateRange()
    }

    private func recordArrival(at time: CFTimeInterval = CACurrentMediaTime()) {
        if lastArrivalTime > 0, time >= lastArrivalTime {
            lastArrivalInterval = time - lastArrivalTime
        }
        lastArrivalTime = time
        if pipeline.isSmoothPursuitActive
            || pipeline.hasPendingWork
            || lastArrivalInterval <= Self.lowCadenceInterval
        {
            lowCadenceStreak = 0
            setFrameRateTier(.high)
        }
    }

    private func updateCadence(at time: CFTimeInterval, pictureGeneration: Int? = nil) {
        let generationDelta: Int
        if let pictureGeneration {
            if let lastPictureGeneration, pictureGeneration >= lastPictureGeneration {
                generationDelta = max(pictureGeneration - lastPictureGeneration, 1)
            } else {
                generationDelta = 1
            }
            lastPictureGeneration = pictureGeneration
        } else {
            generationDelta = 1
        }
        let hasRecentFastArrival =
            lastArrivalTime > 0
            && time >= lastArrivalTime
            && (time - lastArrivalTime) <= Self.lowCadenceInterval
            && lastArrivalInterval <= Self.lowCadenceInterval
        if pipeline.isSmoothPursuitActive || pipeline.hasPendingWork || hasRecentFastArrival {
            lowCadenceStreak = 0
            setFrameRateTier(.high)
            lastRenderTime = time
            return
        }
        if lastRenderTime > 0 {
            let interval = time - lastRenderTime
            let effectiveInterval = interval / Double(generationDelta)
            if interval <= Self.lowCadenceInterval || effectiveInterval <= Self.lowCadenceInterval {
                lowCadenceStreak = 0
                setFrameRateTier(.high)
            } else {
                lowCadenceStreak += 1
                if lowCadenceStreak >= Self.lowCadenceStepDownStreak {
                    setFrameRateTier(.low)
                }
            }
        }
        lastRenderTime = time
    }

    func recordArrivalForTesting(at time: CFTimeInterval) {
        recordArrival(at: time)
    }

    func updateCadenceForTesting(at time: CFTimeInterval, pictureGeneration: Int? = nil) {
        updateCadence(at: time, pictureGeneration: pictureGeneration)
    }

    func renderOnceForTesting() -> Bool {
        if case .rendered = render() {
            return true
        }
        return false
    }

    func pause() {
        displayLink?.isPaused = true
        presentationTimerGeneration &+= 1
        scheduledTimerGeneration = 0
        presentationTimer?.schedule(deadline: .distantFuture)
        pausedForOcclusion.store(true, ordering: .releasing)
        displayLinkRunning.store(false, ordering: .sequentiallyConsistent)
        lastSnapshot = nil
        renderer?.flushCache(releaseBuffers: true)
        syncRenderDiagnosticCounters()
    }

    func setNeedsRender() {
        needsRender = true
        wake()
    }

    private var idleThreshold: Int {
        if !pipeline.hasPendingWork {
            return max(refreshRate / 12, 4)
        }
        return max(refreshRate / 4, 10)
    }

    private func performRender() {
        switch render() {
        case .rendered:
            idleFrames = 0
            renderedThisFrame = true
            needsRender = false
        case .retry:
            idleFrames = 0
            renderedThisFrame = true
            needsRender = true
        case .deferUntilChanged:
            renderedThisFrame = false
            needsRender = false
            idleFrames += 1
            if idleFrames >= idleThreshold {
                pauseIfIdle()
            }
        }
    }

    fileprivate func tick() {
        presentationTimerGeneration &+= 1
        scheduledTimerGeneration = 0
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
        let now = CACurrentMediaTime()
        if let displayLink {
            let target = displayLink.targetTimestamp
            let timestamp = displayLink.timestamp
            let interval = target - timestamp
            let duration = interval > 0 ? interval : displayLink.duration
            let highRefreshRate = duration > 0 && duration <= 0.010
            let immediateCutoff = timestamp + min(duration * 0.35, 0.004)
            let result = pipeline.pollForRender(
                timestamp: timestamp,
                target: target,
                vsyncDuration: duration,
                immediateCutoff: immediateCutoff,
                highRefreshRate: highRefreshRate,
                needsRender: needsRender,
                now: now
            )
            switch result {
            case .consume(let snapshot):
                presentationTimer?.schedule(deadline: .distantFuture)
                lastSnapshot = snapshot
                performRender()
            case .renderCurrent:
                presentationTimer?.schedule(deadline: .distantFuture)
                performRender()
            case .waitNextVSync:
                presentationTimer?.schedule(deadline: .distantFuture)
                idleFrames = 0
            case .idle:
                presentationTimer?.schedule(deadline: .distantFuture)
                idleFrames += 1
                if idleFrames >= idleThreshold {
                    pauseIfIdle()
                }
            case .scheduleTimer(let nextDue):
                let timer: DispatchSourceTimer
                if let existing = presentationTimer {
                    timer = existing
                } else {
                    let created = DispatchSource.makeTimerSource(queue: .main)
                    created.setEventHandler { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.presentScheduledFrames(generation: self.scheduledTimerGeneration)
                        }
                    }
                    created.activate()
                    presentationTimer = created
                    timer = created
                }
                scheduledTimerGeneration = presentationTimerGeneration
                presentationTick = target
                let midpoint = (timestamp + target) / 2
                let delay: TimeInterval
                if let nextDue {
                    delay = min(max(nextDue - now, 0), max(midpoint - now, 0))
                } else {
                    delay = max(midpoint - now, 0)
                }
                timer.schedule(deadline: .now() + delay, leeway: .microseconds(100))
            }
            return
        }
        present(through: now, now: now)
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
        present(through: presentationTick, now: CACurrentMediaTime())
    }

    private func present(through time: CFTimeInterval, now: CFTimeInterval) {
        let snapshot = pipeline.consume(through: time, now: now)
        if let snapshot {
            lastSnapshot = snapshot
        }
        guard snapshot != nil || needsRender else {
            idleFrames += 1
            if idleFrames >= idleThreshold { pauseIfIdle() }
            return
        }
        performRender()
    }

    private func pauseIfIdle() {
        displayLink?.isPaused = true
        presentationTimerGeneration &+= 1
        scheduledTimerGeneration = 0
        presentationTimer?.schedule(deadline: .distantFuture)
        displayLinkRunning.store(false, ordering: .sequentiallyConsistent)
        if pipeline.hasPendingWork {
            wake(recordArrival: false)
        }
    }

    private func contentChanged() {
        let now = CACurrentMediaTime()
        let wasDisplayLinkPaused = displayLink?.isPaused ?? true
        recordArrival(at: now)
        wake(recordArrival: false)
        wakePending.store(false, ordering: .sequentiallyConsistent)
        if !displayLinkRunning.load(ordering: .relaxed), !pausedForOcclusion.load(ordering: .relaxed),
            displayLink != nil, !screen.isOccluded, pipeline.hasPendingWork
        {
            wake(recordArrival: false)
        }
        guard !renderedThisFrame, !screen.isOccluded else { return }
        if pipeline.isSchedulingPresentation {
            // While CADisplayLink is already running, let tick() own scheduled video cadence
            // on the exact VSync grid instead of committing off-VSync during low-tier wakeups.
            guard displayLink == nil || wasDisplayLinkPaused else { return }
            guard pipeline.hasDueFrame(through: now) else { return }
        }
        let linkDuration: CFTimeInterval
        if let displayLink {
            let interval = displayLink.targetTimestamp - displayLink.timestamp
            let duration = interval > 0 ? interval : displayLink.duration
            linkDuration = duration > 0 ? duration : (refreshRate > 0 ? 1.0 / Double(refreshRate) : 0)
        } else {
            linkDuration = refreshRate > 0 ? 1.0 / Double(refreshRate) : 0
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
        scheduledTimerGeneration = 0
        presentationTimer?.schedule(deadline: .distantFuture)
        lastSnapshot = snapshot
        performRender()
    }

    private func wake(recordArrival shouldRecordArrival: Bool = true) {
        guard !screen.isOccluded else {
            pausedForOcclusion.store(true, ordering: .releasing)
            return
        }
        pausedForOcclusion.store(false, ordering: .releasing)
        idleFrames = 0
        if shouldRecordArrival {
            recordArrival()
        } else if pipeline.isSmoothPursuitActive || pipeline.hasPendingWork {
            lowCadenceStreak = 0
            setFrameRateTier(.high)
        }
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
        guard commit > drainedThrough,
            commitDuration.isFinite, commitDuration > 0,
            committed.isFinite, commitTimestamp.isFinite, time.isFinite
        else { return }
        let latched = commitTimestamp + ((committed - commitTimestamp) / commitDuration).rounded(.up) * commitDuration
        guard latched.isFinite, latched - committed > commitDuration / 4 else { return }
        let rawDepth = ((time - latched) / commitDuration).rounded()
        guard rawDepth.isFinite, rawDepth >= -100, rawDepth <= 100 else { return }
        let depth = Int(rawDepth)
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

    private func syncRenderDiagnosticCounters(force: Bool = false) {
        guard let renderer else { return }
        if force {
            _ = renderer.consumeDiagnosticCountersIfDirty()
            controller.debugInfo.updateRenderDiagnosticCounters(renderer.diagnosticCountersSnapshot)
        } else if let counters = renderer.consumeDiagnosticCountersIfDirty() {
            controller.debugInfo.updateRenderDiagnosticCounters(counters)
        }
    }

    #if os(iOS)
    private func updateMaximumDrawableCountIfNeeded(now: CFTimeInterval = CACurrentMediaTime()) {
        let desired = (pipeline.prefersDoubleBuffering && now >= doubleBufferFallbackUntil) ? 2 : 3
        guard desired != currentMaximumDrawableCount else { return }
        layer.maximumDrawableCount = desired
        currentMaximumDrawableCount = desired
        if desired == 2 {
            doubleBufferStallStreak = 0
        }
    }

    private func noteDrawableWaitForDoubleBuffering(_ milliseconds: Double, now: CFTimeInterval = CACurrentMediaTime()) {
        guard currentMaximumDrawableCount == 2 else { return }
        if milliseconds >= Self.doubleBufferStallThresholdMs {
            doubleBufferStallStreak += 1
            if doubleBufferStallStreak >= Self.doubleBufferStallStreakLimit {
                doubleBufferStallStreak = 0
                doubleBufferFallbackUntil = now + Self.doubleBufferFallbackDuration
                updateMaximumDrawableCountIfNeeded(now: now)
            }
        } else if milliseconds < 3.0 {
            doubleBufferStallStreak = 0
        }
    }
    #endif

    private func retryRender() -> RenderResult {
        renderer?.recordRenderRetry()
        syncRenderDiagnosticCounters()
        return .retry
    }

    private func render() -> RenderResult {
        #if os(macOS)
        if drainsNext {
            drainsNext = false
            return retryRender()
        }
        #endif
        guard !ScreenRenderer.isPresentationProhibited(for: layer) else {
            return .deferUntilChanged
        }
        let viewSize = screen.bounds.size
        guard let renderer, viewSize.width > 0, viewSize.height > 0 else { return .deferUntilChanged }
        #if os(iOS)
        updateMaximumDrawableCountIfNeeded()
        #endif
        if controller.displaySupportsHDR {
            renderer.prewarmHDRIfNeeded()
        }
        let snapshot: DisplayPipeline.Snapshot
        if let cached = lastSnapshot, pipeline.isCurrentPresentation(epoch: cached.presentationEpoch) {
            snapshot = cached
        } else {
            snapshot = pipeline.snapshot()
            lastSnapshot = snapshot
        }
        let epoch = snapshot.presentationEpoch
        let generation = snapshot.pictureGeneration
        let run = controller.debugInfo.presentationRun
        guard CGSize(width: snapshot.width, height: snapshot.height) == controller.imageSize else {
            return retryRender()
        }
        guard pipeline.isCurrentPresentation(epoch: epoch) else {
            return retryRender()
        }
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
            if shouldSample && !backdropSampleInFlight && scale > 0 {
                backdropSampleInFlight = true
                lastBackdropSampleTime = now
                let sampleSnapshot = snapshot
                let samplePosition = cursorPosition
                let sampleRadius = Self.backdropSampleSize / 2 / scale
                let sampleEpoch = epoch
                backdropSampleQueue.async { [weak self, pipeline] in
                    let brightness = ScreenPresenter.brightness(of: sampleSnapshot, around: samplePosition, radius: sampleRadius)
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.backdropSampleInFlight = false
                        guard pipeline.isCurrentPresentation(epoch: sampleEpoch), let brightness else { return }
                        let previous = self.cursorOverDarkBackdrop
                        if brightness >= 0.55 {
                            self.cursorOverDarkBackdrop = false
                        } else if brightness <= 0.45 {
                            self.cursorOverDarkBackdrop = true
                        } else if self.cursorOverDarkBackdrop == nil {
                            self.cursorOverDarkBackdrop = brightness < 0.5
                        }
                        if self.cursorOverDarkBackdrop != previous {
                            self.setNeedsRender()
                        }
                    }
                }
            }
        }
        #endif
        let committed = CACurrentMediaTime()
        let commit = commits &+ 1
        let wantsTelemetry = run != nil && generation != nil
        #if os(macOS)
        let commitTimestamp = displayLink?.timestamp ?? committed
        let commitDuration = displayLink?.duration ?? 0
        let shortCommitInterval = commitDuration > 0 && lastCommitTime > 0 && (committed - lastCommitTime) < commitDuration * 0.75
        let wantsDepthProbe =
            excessDepth > 0 || lowerDepthStreak > 0 || drained || commitsSinceWake < 4 || shortCommitInterval
            || (commit % Self.presentationProbeInterval == 0)
        #else
        let wantsDepthProbe = false
        #endif
        let presentedHandler: (@Sendable (_ time: CFTimeInterval, _ composited: Bool) -> Void)?
        if wantsTelemetry || wantsDepthProbe {
            #if os(macOS)
            if wantsDepthProbe {
                presentedHandler = { [weak self, pipeline, debugInfo = controller.debugInfo] time, composited in
                    if composited {
                        DispatchQueue.main.async {
                            guard let link = self?.displayLink, link.duration.isFinite, link.duration > 0,
                                time.isFinite, link.timestamp.isFinite
                            else { return }
                            let adjusted = link.timestamp + ((time - link.timestamp) / link.duration).rounded(.up) * link.duration
                            guard adjusted.isFinite else { return }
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
                            guard let link = self?.displayLink, link.duration.isFinite, link.duration > 0,
                                time.isFinite, link.timestamp.isFinite
                            else { return }
                            let adjusted = link.timestamp + ((time - link.timestamp) / link.duration).rounded(.up) * link.duration
                            guard adjusted.isFinite else { return }
                            guard let generation, let run, pipeline.isCurrentPresentation(epoch: epoch) else { return }
                            debugInfo.picturePresented(generation, at: adjusted, run: run)
                        }
                    } else if let generation, let run, pipeline.isCurrentPresentation(epoch: epoch) {
                        debugInfo.picturePresented(generation, at: time, run: run)
                    }
                }
            }
            #else
            presentedHandler = { [pipeline, debugInfo = controller.debugInfo] time, _ in
                guard pipeline.isCurrentPresentation(epoch: epoch) else { return }
                if let generation, let run {
                    debugInfo.picturePresented(generation, at: time, run: run)
                }
            }
            #endif
        } else {
            presentedHandler = nil
        }
        var fatalPipelineError: (any Error)?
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
                presentationEpoch: epoch,
                sharpenText: sharpenText
            ),
            in: layer,
            presented: presentedHandler,
            succeeded: { [weak self, pipeline, gpuErrorPendingReset] in
                guard gpuErrorPendingReset.load(ordering: .relaxed) else { return }
                DispatchQueue.main.async {
                    guard let self, pipeline.isCurrentPresentation(epoch: epoch) else { return }
                    self.consecutiveCommandBufferErrors = 0
                    gpuErrorPendingReset.store(false, ordering: .releasing)
                }
            },
            failed: { [weak self, pipeline, gpuErrorPendingReset] error in
                DispatchQueue.main.async {
                    guard let self, pipeline.isCurrentPresentation(epoch: epoch) else { return }
                    guard let error else {
                        self.setNeedsRender()
                        return
                    }
                    if self.lastGPUErrorEpoch != epoch {
                        self.lastGPUErrorEpoch = epoch
                        self.consecutiveCommandBufferErrors = 0
                    }
                    self.consecutiveCommandBufferErrors += 1
                    gpuErrorPendingReset.store(true, ordering: .releasing)
                    if self.consecutiveCommandBufferErrors >= Self.maxConsecutiveGPUErrors {
                        self.pause()
                        self.controller.drawingFailed(error)
                        return
                    }
                    self.setNeedsRender()
                }
            },
            onFailure: { error in
                fatalPipelineError = error
            },
            onDrawableWait: { [pipeline] milliseconds in
                pipeline.recordDrawableWait(milliseconds: milliseconds)
                #if os(iOS)
                self.noteDrawableWaitForDoubleBuffering(milliseconds)
                #endif
            }
        )
        if let fatalPipelineError {
            syncRenderDiagnosticCounters()
            pause()
            controller.drawingFailed(fatalPipelineError)
            return .deferUntilChanged
        }
        if rendered {
            if let generation {
                pipeline.noteFrameCommitted(generation: generation)
            }
            commits = commit
            commitsSinceWake &+= 1
            lastCommitTime = committed
            updateCadence(at: committed, pictureGeneration: generation)
            syncRenderDiagnosticCounters()
            return .rendered
        }
        if renderer.lastRenderAbortedForHDRFailure {
            syncRenderDiagnosticCounters()
            return .deferUntilChanged
        }
        return retryRender()
    }
}

#if os(iOS)
extension ScreenPresenter {
    fileprivate nonisolated static func brightness(of snapshot: DisplayPipeline.Snapshot, around center: CGPoint, radius: CGFloat) -> CGFloat? {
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
