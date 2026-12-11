import AVFoundation
import CoreImage
import CoreVideo
import Metal
import VideoToolbox
import os

/// Something that draws in-between frames for a pair of decoded frames.
///
/// Koda for Android draws them with its own GPU engine (a port of open-svpflow over its own block
/// motion search). On iPhone, Apple's VideoToolbox frame processor does the same job on the Neural
/// Engine and GPU, so that is used instead of a port: `VTLowLatencyFrameInterpolation` first (made
/// for real-time playback), then `VTFrameRateConversion` (heavier, any phase). Neither exists in the
/// Simulator, where a plain GPU cross-fade stands in so the pipeline can be seen working; on an
/// iPhone without either processor Smooth motion says it's unsupported, like Android's
/// "no fallback engine" rule.
nonisolated protocol SmoothMotionEngine: AnyObject, Sendable {
    /// A short name for logs and the diagnostics line.
    var name: String { get }
    /// Pixel buffer attributes to ask `AVPlayerItemVideoOutput` for, so frames need no conversion.
    var sourceAttributes: [String: any Sendable] { get }
    /// The phases this engine can really draw, for the ones wanted.
    func drawablePhases(for wanted: [Double]) -> [Double]
    /// Draws `b`'s predecessor `a` moved towards `b` at each phase (0 is `a`, 1 is `b`), in order.
    @concurrent func interpolate(_ a: CVPixelBuffer, _ b: CVPixelBuffer, phases: [Double]) async throws -> [CVPixelBuffer]
}

/// Hands a processor frames laid out as it asks (pixel format, and the padding rows below the
/// picture that `sourcePixelBufferAttributes` names, which depend on the frame height): the frame
/// itself when it already is, otherwise a GPU copy. The last copy is kept, because each frame is
/// the later frame of one pair and the earlier frame of the next.
nonisolated final class SourceConformer: @unchecked Sendable {
    private var attributes: [String: Any] = [:]
    private var pool: CVPixelBufferPool?
    private var transfer: VTPixelTransferSession?
    private var last: (original: CVPixelBuffer, copy: CVPixelBuffer)?

    /// New requirements (a new session): forget the pool and the cached copy.
    func reset(_ attributes: [String: Any]) {
        self.attributes = attributes
        pool = nil
        last = nil
    }

    func conform(_ buffer: CVPixelBuffer) throws -> CVPixelBuffer {
        let format = attributes[kCVPixelBufferPixelFormatTypeKey as String] as? OSType
        let bottom = attributes[kCVPixelBufferExtendedPixelsBottomKey as String] as? Int ?? 0
        let right = attributes[kCVPixelBufferExtendedPixelsRightKey as String] as? Int ?? 0
        var l = 0, r = 0, t = 0, b = 0
        CVPixelBufferGetExtendedPixels(buffer, &l, &r, &t, &b)
        let isIOSurface = CVPixelBufferGetIOSurface(buffer) != nil
        if (format == nil || CVPixelBufferGetPixelFormatType(buffer) == format) && b >= bottom && r >= right && isIOSurface {
            return buffer
        }
        if let last, last.original === buffer { return last.copy }
        if pool == nil {
            var attrs = attributes
            attrs[kCVPixelBufferWidthKey as String] = CVPixelBufferGetWidth(buffer)
            attrs[kCVPixelBufferHeightKey as String] = CVPixelBufferGetHeight(buffer)
            attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary, attrs as CFDictionary, &pool)
        }
        if transfer == nil { VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) }
        guard let pool, let transfer else { throw SmoothMotionEngineError.pool }
        let copy = try SmoothMotionEngines.buffer(from: pool)
        CVBufferPropagateAttachments(buffer, copy)
        let status = VTPixelTransferSessionTransferImage(transfer, from: buffer, to: copy)
        guard status == noErr else { throw SmoothMotionEngineError.processor("transfer \(status)") }
        last = (buffer, copy)
        return copy
    }
}

nonisolated enum SmoothMotionEngineError: Error {
    case unsupportedSize
    case pool
    case processor(String)
}

nonisolated enum SmoothMotionEngines {
    static let log = Logger(subsystem: "app.koda", category: "SmoothMotion")

    /// Whether this device can run Smooth motion at all.
    static var isSupported: Bool {
        #if targetEnvironment(simulator)
        return MTLCreateSystemDefaultDevice() != nil
        #else
        return VTLowLatencyFrameInterpolationConfiguration.isSupported || VTFrameRateConversionConfiguration.isSupported
        #endif
    }

    /// The best engine this device has, or nil.
    static func make() -> (any SmoothMotionEngine)? {
        #if targetEnvironment(simulator)
        return BlendMotionEngine()
        #else
        if VTLowLatencyFrameInterpolationConfiguration.isSupported { return LowLatencyMotionEngine() }
        if VTFrameRateConversionConfiguration.isSupported { return FrameRateConversionMotionEngine() }
        return nil
        #endif
    }

    /// A pool of IOSurface-backed buffers of one size and format, merged with a processor's own needs.
    static func makePool(width: Int, height: Int, format: OSType, extra: [String: Any] = [:]) -> CVPixelBufferPool? {
        var attrs = extra
        attrs[kCVPixelBufferWidthKey as String] = width
        attrs[kCVPixelBufferHeightKey as String] = height
        if attrs[kCVPixelBufferPixelFormatTypeKey as String] == nil { attrs[kCVPixelBufferPixelFormatTypeKey as String] = format }
        attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary, attrs as CFDictionary, &pool)
        return pool
    }

    static func buffer(from pool: CVPixelBufferPool) throws -> CVPixelBuffer {
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { throw SmoothMotionEngineError.pool }
        return out
    }
}

// MARK: - Plain cross-fade (Simulator, and the test harness)

/// A GPU cross-fade of the two frames (Core Image on Metal). It isn't motion-compensated, so it is
/// only used where VideoToolbox's processors don't exist: the Simulator and tests.
nonisolated final class BlendMotionEngine: SmoothMotionEngine, @unchecked Sendable {
    let name = "blend"
    private let context: CIContext
    private let lock = NSLock()
    private var pool: CVPixelBufferPool?
    private var poolKey: (Int, Int, OSType) = (0, 0, 0)

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            // No colour management: the mix is of the stored values, as a video player's would be.
            context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
        } else {
            context = CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: NSNull()])
        }
    }

    var sourceAttributes: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
         kCVPixelBufferMetalCompatibilityKey as String: true,
         kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()]
    }

    func drawablePhases(for wanted: [Double]) -> [Double] { wanted }

    @concurrent func interpolate(_ a: CVPixelBuffer, _ b: CVPixelBuffer, phases: [Double]) async throws -> [CVPixelBuffer] {
        let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
        let format = CVPixelBufferGetPixelFormatType(a)
        guard CVPixelBufferGetWidth(b) == w, CVPixelBufferGetHeight(b) == h else { throw SmoothMotionEngineError.unsupportedSize }
        let pool: CVPixelBufferPool = try lock.withLock {
            if let pool = self.pool, poolKey == (w, h, format) { return pool }
            guard let made = SmoothMotionEngines.makePool(width: w, height: h, format: format) else { throw SmoothMotionEngineError.pool }
            self.pool = made; poolKey = (w, h, format)
            return made
        }
        let imageA = CIImage(cvPixelBuffer: a), imageB = CIImage(cvPixelBuffer: b)
        return try phases.map { phase in
            let out = try SmoothMotionEngines.buffer(from: pool)
            let mixed = imageA.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: imageB,
                kCIInputTimeKey: phase,
            ])
            context.render(mixed, to: out, bounds: imageA.extent, colorSpace: nil)
            return out
        }
    }
}

#if !targetEnvironment(simulator)

// MARK: - VideoToolbox low-latency frame interpolation (iOS 26+)

/// Apple's real-time frame interpolation. It draws only on a binary grid of phases (j / 2^n), so
/// the wanted phases are snapped to it; the session is rebuilt when the frame size or the grid changes.
nonisolated final class LowLatencyMotionEngine: SmoothMotionEngine, @unchecked Sendable {
    let name = "VTLowLatencyFrameInterpolation"
    private let lock = NSLock()
    private var processor: VTFrameProcessor?
    private var config: VTLowLatencyFrameInterpolationConfiguration?
    private var pool: CVPixelBufferPool?
    private var key = (w: 0, h: 0, frames: 0)
    private let conformer = SourceConformer()

    let sourceAttributes: [String: any Sendable]

    init() {
        let probe = VTLowLatencyFrameInterpolationConfiguration(frameWidth: 1920, frameHeight: 1080, numberOfInterpolatedFrames: 2)
        var attrs = probe?.sourcePixelBufferAttributes ?? [:]
        // Size and padding depend on the stream; `SourceConformer` pads per session when needed.
        for key in [kCVPixelBufferWidthKey, kCVPixelBufferHeightKey, kCVPixelBufferExtendedPixelsBottomKey, kCVPixelBufferExtendedPixelsRightKey] {
            attrs.removeValue(forKey: key as String)
        }
        if let formats = probe?.supportedPixelFormats, !formats.isEmpty {
            // Prefer the video decoder's own 4:2:0 so AVFoundation hands frames over unconverted.
            let preferred = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            let format = preferred.first(where: formats.contains) ?? formats[0]
            attrs[kCVPixelBufferPixelFormatTypeKey as String] = format
        }
        attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: String]()
        sourceAttributes = attrs
    }

    func drawablePhases(for wanted: [Double]) -> [Double] { SmoothMotionTiming.binaryGrid(for: wanted).phases }

    /// Frames this size or larger are passed through (the processor's limit, iOS 27+).
    static func fits(width: Int, height: Int) -> Bool {
        if #available(iOS 27.0, *) {
            let dim = VTLowLatencyFrameInterpolationConfiguration.maximumDimension(forSpatialScaleFactor: 1) ?? 0
            let count = VTLowLatencyFrameInterpolationConfiguration.maximumPixelCount(forSpatialScaleFactor: 1) ?? 0
            if dim > 0, count > 0 { return max(width, height) <= dim && width * height <= count }
        }
        return width * height <= 1920 * 1080
    }

    @concurrent func interpolate(_ a: CVPixelBuffer, _ b: CVPixelBuffer, phases: [Double]) async throws -> [CVPixelBuffer] {
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        guard Self.fits(width: w, height: h), CVPixelBufferGetWidth(a) == w, CVPixelBufferGetHeight(a) == h else {
            throw SmoothMotionEngineError.unsupportedSize
        }
        let grid = SmoothMotionTiming.binaryGrid(for: phases)
        let (processor, pool): (VTFrameProcessor, CVPixelBufferPool) = try lock.withLock {
            if let p = self.processor, let pool = self.pool, key == (w, h, grid.frames) { return (p, pool) }
            self.processor?.endSession()
            self.processor = nil
            guard let config = VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h, numberOfInterpolatedFrames: grid.frames) else {
                throw SmoothMotionEngineError.unsupportedSize
            }
            let p = VTFrameProcessor()
            try p.startSession(configuration: config)
            let format = CVPixelBufferGetPixelFormatType(b)
            guard let pool = SmoothMotionEngines.makePool(width: w, height: h, format: format, extra: config.destinationPixelBufferAttributes) else {
                throw SmoothMotionEngineError.pool
            }
            conformer.reset(config.sourcePixelBufferAttributes)
            self.processor = p; self.config = config; self.pool = pool; key = (w, h, grid.frames)
            SmoothMotionEngines.log.info("low-latency session \(w)x\(h), \(grid.frames) interpolated frames")
            return (p, pool)
        }
        let (a, b) = try lock.withLock { (try conformer.conform(a), try conformer.conform(b)) }
        let outputs = try grid.phases.map { _ in try SmoothMotionEngines.buffer(from: pool) }
        guard let previous = VTFrameProcessorFrame(buffer: a, presentationTimeStamp: .zero),
              let source = VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: 1, timescale: 30)) else {
            throw SmoothMotionEngineError.processor("frame")
        }
        let destinations = try outputs.enumerated().map { i, buffer in
            guard let f = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: CMTime(seconds: grid.phases[i] / 30, preferredTimescale: 600)) else {
                throw SmoothMotionEngineError.processor("destination")
            }
            return f
        }
        guard let parameters = VTLowLatencyFrameInterpolationParameters(sourceFrame: source, previousFrame: previous,
                                                                        interpolationPhase: grid.phases.map { Float($0) },
                                                                        destinationFrames: destinations) else {
            throw SmoothMotionEngineError.processor("parameters")
        }
        try await processor.process(parameters: parameters)
        // Phases the grid merged come back as the nearest drawn one.
        return phases.map { wanted in
            let snapped = SmoothMotionTiming.binaryGrid(for: [wanted]).phases.first ?? wanted
            let index = grid.phases.enumerated().min { abs($0.element - snapped) < abs($1.element - snapped) }?.offset ?? 0
            return outputs[index]
        }
    }

    deinit { processor?.endSession() }
}

// MARK: - VideoToolbox frame-rate conversion (iOS 26+)

/// Apple's offline-quality frame-rate conversion, used only where the low-latency processor isn't
/// supported. Any phase, normal quality, sequential submissions.
nonisolated final class FrameRateConversionMotionEngine: SmoothMotionEngine, @unchecked Sendable {
    let name = "VTFrameRateConversion"
    private let lock = NSLock()
    private var processor: VTFrameProcessor?
    private var pool: CVPixelBufferPool?
    private var key = (w: 0, h: 0)
    private var lastB: CVPixelBuffer?
    private let conformer = SourceConformer()

    let sourceAttributes: [String: any Sendable]

    init() {
        let probe = VTFrameRateConversionConfiguration(frameWidth: 1920, frameHeight: 1080, usePrecomputedFlow: false,
                                                       qualityPrioritization: .normal, revision: VTFrameRateConversionConfiguration.defaultRevision)
        var attrs = probe?.sourcePixelBufferAttributes ?? [:]
        for key in [kCVPixelBufferWidthKey, kCVPixelBufferHeightKey, kCVPixelBufferExtendedPixelsBottomKey, kCVPixelBufferExtendedPixelsRightKey] {
            attrs.removeValue(forKey: key as String)
        }
        if let formats = probe?.supportedPixelFormats, let first = formats.first {
            let preferred = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            attrs[kCVPixelBufferPixelFormatTypeKey as String] = preferred.first(where: formats.contains) ?? first
        }
        attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: String]()
        sourceAttributes = attrs
    }

    func drawablePhases(for wanted: [Double]) -> [Double] { wanted }

    @concurrent func interpolate(_ a: CVPixelBuffer, _ b: CVPixelBuffer, phases: [Double]) async throws -> [CVPixelBuffer] {
        let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
        guard w <= 4096, h <= 2160, CVPixelBufferGetWidth(b) == w, CVPixelBufferGetHeight(b) == h else { throw SmoothMotionEngineError.unsupportedSize }
        let (processor, pool, sequential): (VTFrameProcessor, CVPixelBufferPool, Bool) = try lock.withLock {
            let sequential = lastB.map { $0 === a } ?? false
            lastB = b
            if let p = self.processor, let pool = self.pool, key == (w, h) { return (p, pool, sequential) }
            self.processor?.endSession()
            self.processor = nil
            guard let config = VTFrameRateConversionConfiguration(frameWidth: w, frameHeight: h, usePrecomputedFlow: false,
                                                                  qualityPrioritization: .normal, revision: VTFrameRateConversionConfiguration.defaultRevision) else {
                throw SmoothMotionEngineError.unsupportedSize
            }
            let p = VTFrameProcessor()
            try p.startSession(configuration: config)
            guard let pool = SmoothMotionEngines.makePool(width: w, height: h, format: CVPixelBufferGetPixelFormatType(a), extra: config.destinationPixelBufferAttributes) else {
                throw SmoothMotionEngineError.pool
            }
            conformer.reset(config.sourcePixelBufferAttributes)
            self.processor = p; self.pool = pool; key = (w, h)
            return (p, pool, false)
        }
        let (a, b) = try lock.withLock { (try conformer.conform(a), try conformer.conform(b)) }
        let outputs = try phases.map { _ in try SmoothMotionEngines.buffer(from: pool) }
        guard let source = VTFrameProcessorFrame(buffer: a, presentationTimeStamp: .zero),
              let next = VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: 1, timescale: 30)) else {
            throw SmoothMotionEngineError.processor("frame")
        }
        let destinations = try outputs.enumerated().map { i, buffer in
            guard let f = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: CMTime(seconds: phases[i] / 30, preferredTimescale: 600)) else {
                throw SmoothMotionEngineError.processor("destination")
            }
            return f
        }
        guard let parameters = VTFrameRateConversionParameters(sourceFrame: source, nextFrame: next, opticalFlow: nil,
                                                               interpolationPhase: phases.map { Float($0) },
                                                               submissionMode: sequential ? .sequential : .random,
                                                               destinationFrames: destinations) else {
            throw SmoothMotionEngineError.processor("parameters")
        }
        try await processor.process(parameters: parameters)
        return outputs
    }

    deinit { processor?.endSession() }
}

#endif
