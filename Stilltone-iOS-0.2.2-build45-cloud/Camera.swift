import SwiftUI
import Combine
import AVFoundation
import CoreImage
import MetalKit
import Photos
import PhotosUI
import ImageIO
import Vision
import UniformTypeIdentifiers
import CoreMotion
import OSLog

private struct HandheldPoseFilter {
    private var candidate: UIDeviceOrientation?, since = 0.0
    private var lastTime = -Double.infinity
    private var settled: UIDeviceOrientation?

    mutating func sample(x:Double,y:Double,z:Double,time:Double) -> UIDeviceOrientation? {
        // Only trust a roughly 1g reading with a dominant in-plane axis.
        let force = x*x + y*y + z*z, horizontal = abs(x), vertical = abs(y)
        if time <= lastTime || time - lastTime > 0.45 { candidate = nil }
        lastTime = time
        guard (0.68...1.38).contains(force), max(horizontal,vertical) >= 0.52,
              abs(horizontal-vertical) >= 0.16 else { candidate = nil; return nil }
        let pose: UIDeviceOrientation
        if horizontal > vertical { pose = x < 0 ? .landscapeLeft : .landscapeRight }
        else { pose = y < 0 ? .portrait : .portraitUpsideDown }
        guard pose != settled else { candidate = nil; return nil }
        guard candidate == pose else { candidate = pose; since = time; return nil }
        guard time - since >= 0.15 else { return nil }
        settled = pose; candidate = nil
        return pose
    }
}

// The still keeps its ImageIO metadata; the movie keeps the source audio and timed metadata tracks.
private enum LiveRender {
    enum Failure: Error { case image, movie, pairing }
    static func still(_ data: Data, recipe: Recipe, destination: URL) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData,nil),
              let original = CGImageSourceCreateImageAtIndex(source,0,nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source,0,nil),
              let writer = CGImageDestinationCreateWithURL(destination as CFURL,UTType.heic.identifier as CFString,1,nil)
        else { throw Failure.image }
        let renderer = Renderer()
        let image = try renderer.image(CIImage(cgImage:original),recipe)
        guard let frame = renderer.context.createCGImage(image,from:image.extent) else { throw Failure.image }
        CGImageDestinationAddImage(writer,frame,properties)
        guard CGImageDestinationFinalize(writer) else { throw Failure.image }
        return try Data(contentsOf:destination)
    }

    static func movie(_ url: URL, recipe: Recipe, work: URL) async throws -> URL {
        let original = AVURLAsset(url:url)
        let temporaryVideo = work.appendingPathComponent("color.mov")
        let final = work.appendingPathComponent("paired.mov")
        let renderer = Renderer(), renderLock = NSLock()
        guard let color = AVAssetExportSession(asset:original,presetName:AVAssetExportPresetHighestQuality) else { throw Failure.movie }
        color.videoComposition = AVVideoComposition(asset:original, applyingCIFiltersWithHandler:{ request in
            renderLock.lock()
            defer { renderLock.unlock() }
            do {
                let image = try renderer.image(request.sourceImage,recipe)
                request.finish(with:image.cropped(to:request.sourceImage.extent),context:renderer.context)
            } catch { request.finish(with:error) }
        })
        try await export(color,to:temporaryVideo)
        let composition = AVMutableComposition()
        let colored = AVURLAsset(url:temporaryVideo)
        guard let video = try await colored.loadTracks(withMediaType:.video).first else { throw Failure.movie }
        let videoOut = try await insert(video, into:composition)
        videoOut.preferredTransform = try await video.load(.preferredTransform)
        let metadataTracks = try await original.loadTracks(withMediaType:.metadata)
        guard !metadataTracks.isEmpty else { throw Failure.pairing }
        for track in metadataTracks { _ = try await insert(track,into:composition) }
        let audioTracks = try await original.loadTracks(withMediaType:.audio)
        for track in audioTracks { _ = try await insert(track,into:composition) }
        guard let mux = AVAssetExportSession(asset:composition,presetName:AVAssetExportPresetPassthrough) else { throw Failure.movie }
        mux.metadata = try await original.load(.metadata)
        try await export(mux,to:final)
        return final
    }
    private static func insert(_ track: AVAssetTrack, into composition: AVMutableComposition) async throws -> AVMutableCompositionTrack {
        guard let output = composition.addMutableTrack(withMediaType:track.mediaType,preferredTrackID:kCMPersistentTrackID_Invalid) else { throw Failure.movie }
        let range = try await track.load(.timeRange)
        try output.insertTimeRange(range,of:track,at:range.start)
        return output
    }
    private static func export(_ session: AVAssetExportSession, to url: URL) async throws {
        guard session.supportedFileTypes.contains(.mov) else { throw Failure.movie }
        session.outputURL = url; session.outputFileType = .mov
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void,Error>) in
            session.exportAsynchronously {
                if session.status == .completed { resume.resume(returning:()) }
                else { resume.resume(throwing:session.error ?? Failure.movie) }
            }
        }
    }
    static func validate(still: URL, movie: URL) async throws {
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void,Error>) in
            PHLivePhoto.request(withResourceFileURLs:[still,movie],placeholderImage:nil,targetSize:CGSize(width:320,height:320),contentMode:.aspectFit) { photo,info in
                if info[PHLivePhotoInfoIsDegradedKey] as? Bool == true { return }
                if let error = info[PHLivePhotoInfoErrorKey] as? Error { resume.resume(throwing:error) }
                else if photo != nil { resume.resume(returning:()) }
                else { resume.resume(throwing:Failure.pairing) }
            }
        }
    }
}

func rearWideZoomBase(wideIndex: Int?, switchOverFactors: [NSNumber], displayMultiplier: CGFloat) -> CGFloat {
    // AVFoundation orders the constituents by field of view. Each switch factor
    // matches the full field of view of the next lens in that order.
    if let wideIndex {
        if wideIndex == 0 { return 1 }
        if wideIndex > 0, wideIndex <= switchOverFactors.count {
            let factor = CGFloat(switchOverFactors[wideIndex - 1].doubleValue)
            if factor.isFinite && factor >= 1 { return factor }
        }
    }
    return displayMultiplier.isFinite && displayMultiplier > 0 ? 1 / displayMultiplier : 1
}

struct PresetZoomMotion {
    static let duration = 0.30
    let started: Double
    let initial: CGFloat
    let target: CGFloat
    let base: CGFloat
    let revision: Int
    var needsMacroRestore = false
    var endpointWriteTime: Double?
    var requestID: Int?
    var lastReported: CGFloat?
    var rate: Float { Float(abs(log2(Double(target/initial))) / Self.duration) }
}

struct PresentedZoomFrame {
    let zoom: Double
    let inputRevision: Int
    let zoomRequestID: Int
    let settled: Bool
}

private struct ZoomFrameTimeline {
    let inputRevision: Int
    let requestID: Int
    let target: Double
    let started: Double
    var samples: [(time:Double, zoom:Double)]
    var ended: Double?

    mutating func frame(at pts: Double, now: Double, actual: Double, ramping: Bool) -> PresentedZoomFrame? {
        guard actual.isFinite, actual > 0, now >= started else { return nil }
        if ended == nil, !ramping, abs(actual-target) <= target*0.0001 { ended = now }
        samples.append((now,actual))
        guard pts >= started else { return nil }
        // Device reads arrive with the output callback. Reconstruct the logarithmic
        // ramp at exposure time, which can precede that callback by several frames.
        while samples.count > 1 && samples[1].time <= pts { samples.removeFirst() }
        let a = samples[0]
        var zoom = a.zoom
        if samples.count > 1 {
            let b = samples[1]
            let t = min(1,max(0,(pts-a.time)/max(0.000001,b.time-a.time)))
            zoom = exp(log(a.zoom) + (log(b.zoom)-log(a.zoom))*t)
        }
        return PresentedZoomFrame(zoom:zoom,inputRevision:inputRevision,zoomRequestID:requestID,
                                  settled:ended.map { pts >= $0 } ?? false)
    }
}

enum Look: String, CaseIterable {
    case original, FL2, FL3, positive = "GR-Positive", negative = "Classic-Negative", nostalgic = "Nostalgic-Negative", chrome = "Classic-Chrome"
    case cineG = "GR4-CineG", cineY = "GR4-CineY"
    case HABL1, HABL2, HACI1, HACI2, HAFM2, HSST2, HSST3
    case astia = "Fuji-Astia", eterna = "Fuji-Eterna", eternaBypass = "Fuji-Eterna-Bypass", nos = "Fuji-NOS"
    case proNegHi = "Fuji-ProNeg-Hi", proNegStd = "Fuji-ProNeg-Std", provia = "Fuji-Provia", velvia = "Fuji-Velvia"
    case leicaBWB = "Leica-M-BW-B", leicaBWY = "Leica-M-BW-Y", leicaSmoothV2 = "Leica-M-Smooth-V2"
    case leicaTone = "Leica-M-Tone", leicaToneV2 = "Leica-M-Tone-V2", leicaVivid = "Leica-M-Vivid", leicaVividV2 = "Leica-M-Vivid-V2"
    var title: String {
        switch self {
        case .original: return "原图"
        case .positive: return "理光 GR3"
        case .negative: return "富士NC"
        case .nostalgic: return "富士NN"
        case .chrome: return "富士 CC"
        case .astia: return "ASTIA"
        case .eterna: return "ETERNA"
        case .eternaBypass: return "ETERNA Bypass"
        case .nos: return "NOS"
        case .proNegHi: return "PRO Neg. Hi"
        case .proNegStd: return "PRO Neg. Std"
        case .provia: return "PROVIA"
        case .velvia: return "Velvia"
        case .leicaBWB, .leicaBWY, .leicaSmoothV2, .leicaTone, .leicaToneV2, .leicaVivid, .leicaVividV2:
            return rawValue.dropFirst("Leica-".count).replacingOccurrences(of:"-", with:" ")
        default: return rawValue
        }
    }
    var cubeDimension: Int {
        switch self {
        case .chrome, .negative, .astia, .eterna, .eternaBypass, .nos, .proNegHi, .proNegStd, .provia, .velvia: return 65
        default: return 33
        }
    }
}

enum LookBrand: String, CaseIterable {
    case sony = "索尼", fuji = "富士", ricoh = "理光", hasselblad = "哈苏", leica = "徕卡"
    var looks: [Look] {
        switch self {
        case .sony: return [.original,.FL2,.FL3]
        case .fuji: return [.original,.chrome,.negative,.nostalgic,.astia,.eterna,.eternaBypass,.nos,.proNegHi,.proNegStd,.provia,.velvia]
        case .ricoh: return [.original,.positive,.cineG,.cineY]
        case .hasselblad: return [.original,.HABL1,.HABL2,.HACI1,.HACI2,.HAFM2,.HSST2,.HSST3]
        case .leica: return [.original,.leicaBWB,.leicaBWY,.leicaSmoothV2,.leicaTone,.leicaToneV2,.leicaVivid,.leicaVividV2]
        }
    }
}

struct Recipe {
    var aspect = "原始"
    var look = Look.original
    var strength = 1.0
    var ev = 0.0
    var requiresRenderedPreview: Bool { (look != .original && strength > 0) || ev != 0 }
}

enum PhotoFormat: String, CaseIterable { case heif = "HEIF", jpeg = "JPEG", raw = "RAW" }
struct FileSettings {
    var live = false
    var night = false
    var autoFlash = false
    var autoNight = false
    var format = PhotoFormat.heif
    var quality = 0.9
    var megapixels = 12
}

// Keep one sensor-shaped backing surface while the visible viewport is cropped.
struct ViewfinderViewport {
    static func surface(in window: CGSize, sourceLongToShort: CGFloat) -> CGSize {
        let short = min(window.width, window.height)
        let long = min(max(window.width, window.height), short * 16 / 9)
        let across = max(short, long / sourceLongToShort)
        let along = across * sourceLongToShort
        return window.height >= window.width ? CGSize(width:across,height:along) : CGSize(width:along,height:across)
    }

    static func fillScale(surface: CGSize, viewport: CGSize) -> CGFloat {
        guard surface.width > 0, surface.height > 0 else { return 1 }
        return max(viewport.width / surface.width, viewport.height / surface.height)
    }

    static func surfacePoint(_ point: CGPoint, viewport: CGSize, surface: CGRect) -> CGPoint {
        let scale = fillScale(surface:surface.size, viewport:viewport)
        return CGPoint(x:surface.midX + (point.x - viewport.width / 2) / scale,
                       y:surface.midY + (point.y - viewport.height / 2) / scale)
    }
}

// Core Video's clean aperture and Core Image share a lower-left origin.
// The same visible pixels must drive both the drawable and tap-to-focus.
struct PreviewFraming {
    let crop: CGRect
    let target: CGSize

    init?(clean: CGRect, display: CGSize, target: CGSize) {
        guard clean.width > 0, clean.height > 0, display.width > 0, display.height > 0,
              target.width > 0, target.height > 0 else { return nil }
        let fill = max(target.width / display.width, target.height / display.height)
        let width = min(clean.width, clean.width * target.width / (display.width * fill))
        let height = min(clean.height, clean.height * target.height / (display.height * fill))
        crop = CGRect(x:clean.midX - width / 2, y:clean.midY - height / 2, width:width, height:height)
        self.target = target
    }
    init?(buffer: CVPixelBuffer, target: CGSize, outputRect: CGRect? = nil) {
        let encoded = CGRect(x:0, y:0, width:CVPixelBufferGetWidth(buffer), height:CVPixelBufferGetHeight(buffer))
        let aperture = CVImageBufferGetCleanRect(buffer).intersection(encoded)
        let clean = aperture.isEmpty ? encoded : aperture
        if let rect = outputRect, !rect.isNull, !rect.isInfinite, !rect.isEmpty, target.width > 0, target.height > 0 {
            // AVFoundation output coordinates start at the top left. Core Image starts at the bottom left.
            let visible = CGRect(x:rect.minX,y:encoded.height-rect.maxY,width:rect.width,height:rect.height).intersection(clean)
            if !visible.isEmpty && !visible.isNull {
                self.init(clean:visible,display:visible.size,target:target)
                return
            }
        }
        let display = CVImageBufferGetDisplaySize(buffer)
        self.init(clean:clean, display:display.width > 0 && display.height > 0 ? display : clean.size, target:target)
    }
    func frame(_ image: CIImage) -> CIImage {
        image.cropped(to:crop)
            .transformed(by:CGAffineTransform(translationX:-crop.minX,y:-crop.minY))
            .transformed(by:CGAffineTransform(scaleX:target.width/crop.width,y:target.height/crop.height))
            .cropped(to:CGRect(origin:.zero,size:target))
    }
    func outputPoint(_ unit: CGPoint, encodedHeight: CGFloat) -> CGPoint {
        CGPoint(x:crop.minX + unit.x * crop.width, y:encodedHeight - crop.maxY + unit.y * crop.height)
    }
}

final class Renderer {
    private let gpu: MTLDevice?
    init(gpu: MTLDevice? = nil) { self.gpu = gpu }
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    lazy var context: CIContext = {
        let options: [CIContextOption: Any] = [.workingColorSpace: space, .outputColorSpace: space, .cacheIntermediates: false]
        if let gpu { return CIContext(mtlDevice: gpu, options: options) }; return CIContext(options: options)
    }()
    private var tables = [Look: Data]()
    func viewfinder(_ source: CIImage, framing: PreviewFraming, recipe: Recipe) -> CIImage {
        let framed = framing.frame(source)
        var color = recipe
        color.aspect = "原始"
        return (try? image(framed,color)) ?? framed
    }
    func image(_ source: CIImage, _ recipe: Recipe) throws -> CIImage {
        var source = source
        if recipe.aspect != "原始" {
            let bounds = source.extent, landscape = bounds.width >= bounds.height
            let ratio: CGFloat = recipe.aspect == "1:1" ? 1 : recipe.aspect == "16:9" ? (landscape ? 16.0/9 : 9.0/16) : (landscape ? 4.0/3 : 3.0/4)
            let width = min(bounds.width,bounds.height*ratio), height = width/ratio
            let crop = CGRect(x:floor(bounds.midX-width/2),y:floor(bounds.midY-height/2),width:floor(width),height:floor(height))
            source = source.cropped(to:crop).transformed(by:CGAffineTransform(translationX:-crop.minX,y:-crop.minY))
        }
        let base = recipe.ev == 0 ? source : source.applyingFilter("CIColorMatrix", parameters: Dictionary(uniqueKeysWithValues: ["inputRVector", "inputGVector", "inputBVector"].enumerated().map { index, key in
            let gain = CGFloat(pow(2.0, recipe.ev / 2.2))
            return (key, CIVector(x: index == 0 ? gain : 0, y: index == 1 ? gain : 0, z: index == 2 ? gain : 0, w: 0))
        }))
        guard recipe.look != .original, recipe.strength > 0 else { return base }
        let dimension = recipe.look.cubeDimension
        if tables[recipe.look] == nil {
            guard let url = Bundle.main.url(forResource: recipe.look.rawValue, withExtension: "rgba"),
                  let data = try? Data(contentsOf:url, options:.mappedIfSafe),
                  data.count == dimension*dimension*dimension*4*MemoryLayout<Float>.stride else { throw CocoaError(.fileReadCorruptFile) }
            tables[recipe.look] = data
        }
        let filtered = base.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": dimension, "inputCubeData": tables[recipe.look]!])
        return recipe.strength == 1 ? filtered : base.applyingFilter("CIDissolveTransition", parameters: ["inputTargetImage": filtered, "inputTime": recipe.strength]).cropped(to: base.extent)
    }
}

final class Camera: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate {
    @Published private(set) var previewSourceAspect: CGFloat = 4.0 / 3.0

    private func previewAspect(of format: AVCaptureDevice.Format) -> CGFloat {
        let size = CMVideoFormatDescriptionGetPresentationDimensions(format.formatDescription,usePixelAspectRatio:true,useCleanAperture:true)
        return min(size.width,size.height) > 0 ? max(size.width,size.height) / min(size.width,size.height) : 4.0 / 3.0
    }

    @Published private(set) var videoMode = false
    @Published private(set) var videoChoices: [String:[Int]] = [:]
    @Published private(set) var videoResolution = "HD"
    @Published private(set) var videoFPS = 60
    @Published private(set) var videoState = "idle"
    @Published private(set) var videoElapsed: Double = 0
    @Published private(set) var videoTorch = false
    @Published private(set) var videoTorchAvailable = false
    @Published private(set) var videoMotion = false
    @Published private(set) var videoMotionAvailable = false
    private typealias VideoFormat = (name:String, fps:Int, format:AVCaptureDevice.Format)
    private struct ParkedPhoto {
        let input: AVCaptureDeviceInput
        let format: AVCaptureDevice.Format
        let color: AVCaptureColorSpace
        let minDuration: CMTime
        let maxDuration: CMTime
        let stabilization: AVCaptureVideoStabilizationMode
        let preset: AVCaptureSession.Preset
        let high: Bool
        let zoom: Double
        let automaticColor: Bool
    }
    private var parkedPhoto: ParkedPhoto?
    private var movieFormat: VideoFormat?
    private var moviePhase = "idle", movieMotion = false
    private var movieGeneration: UInt64 = 0
    private var movieZoomCeiling: CGFloat = 15
    private let audioOutput = AVCaptureAudioDataOutput()
    private var microphoneInput: AVCaptureDeviceInput?
    private var movieTimer: DispatchSourceTimer?
    private var movieWriter: MovieRecorder?      // capture queue
    private var frameWriter: MovieRecorder?      // protected by lock
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var videoRearZoom = 1.0
    private var recoveringMovies = false
    private var movieInputs = [AVCaptureDeviceInput]()
    private var movieOptionsCache = [String:[VideoFormat]]()
    private var rearMovieSettings: (name:String,fps:Int,motion:Bool)?
    @Published var lenses: [Double] = [1]
    @Published private(set) var zoomRange: [Double] = [1,1]
    @Published private(set) var opticalZoomStops: [Double] = [1]
    private var rearLensPresets: [Double] = []
    @Published var lens: Double = 1
    @Published private(set) var zoomTarget = 1.0
    @Published private(set) var zoomRequestID = 0
    @Published private(set) var zoomSettling = false
    private var presetZoom: PresetZoomMotion?
    private var presetTimer: DispatchSourceTimer?
    private static let zoomLog = Logger(subsystem:Bundle.main.bundleIdentifier ?? "Stilltone",category:"Zoom")
    private func logPreset(_ event:String, _ motion:PresetZoomMotion, _ device:AVCaptureDevice) {
        let primary = (device.activePrimaryConstituent ?? device).deviceType.rawValue
        let requested = Double(motion.target/motion.base), actual = Double(device.videoZoomFactor/motion.base)
        Self.zoomLog.info("preset \(event,privacy:.public) id=\(motion.requestID ?? -1) input=\(motion.revision) device=\(device.deviceType.rawValue,privacy:.public) primary=\(primary,privacy:.public) requested=\(requested) actual=\(actual)")
    }
    private func cancelPresetZoom() {
        presetTimer?.cancel()
        presetTimer = nil
        presetZoom = nil
    }
    private func zoomUptime() -> Double { ProcessInfo.processInfo.systemUptime }
    private func startPresetTicks() {
        let timer = DispatchSource.makeTimerSource(queue:capture)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.stepPresetZoom(at:self.zoomUptime())
        }
        timer.schedule(deadline:.now(),repeating:.milliseconds(33),leeway:.milliseconds(4))
        presetTimer = timer
        timer.resume()
    }
    private func stepPresetZoom(at now: Double) {
        guard let motion = presetZoom else { return }
        guard active, motion.revision == currentInputRevision, let device = input?.device else {
            cancelPresetZoom(); return
        }
        let actual = device.videoZoomFactor
        if motion.needsMacroRestore && actual >= motion.base {
            do {
                try device.lockForConfiguration()
                setFallbackLenses(device,displayZoom:Double(device.videoZoomFactor/motion.base))
                device.unlockForConfiguration()
                presetZoom?.needsMacroRestore = false
            } catch { report(error.localizedDescription) }
        }
        if !device.isRampingVideoZoom && abs(actual-motion.target) <= motion.target*0.0001 &&
            (actual >= motion.base) == (motion.target >= motion.base) {
            finishPresetZoom(device,base:motion.base)
            return
        }
        if actual != (motion.lastReported ?? motion.initial) {
            presetZoom?.lastReported = actual
            let displayed = Double(actual/motion.base)
            DispatchQueue.main.async {
                guard self.zoomSettling, self.inputRevision == motion.revision,
                      motion.requestID == nil || self.zoomRequestID == motion.requestID else { return }
                self.lens = displayed
            }
        }
        if let written = motion.endpointWriteTime {
            if now-written >= 0.20 { finishPresetZoom(device,base:motion.base) }
            return
        }
        // A stalled or interrupted hardware ramp can stop short. Issue the
        // endpoint once and wait for readback before publishing its result.
        let elapsed = now-motion.started
        guard elapsed >= 2 || (!device.isRampingVideoZoom && elapsed >= PresetZoomMotion.duration+0.15) else { return }
        do {
            try device.lockForConfiguration()
            if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
            applyZoomFactor(motion.target,on:device,base:motion.base,target:Double(motion.target/motion.base))
            device.unlockForConfiguration()
            presetZoom?.endpointWriteTime = now
        } catch { report(error.localizedDescription); finishPresetZoom(device,base:motion.base) }
    }
    private func finishPresetZoom(_ device: AVCaptureDevice, base: CGFloat, event:String = "settled") {
        if let motion = presetZoom { logPreset(event,motion,device) }
        let restore = presetZoom?.needsMacroRestore == true
        cancelPresetZoom()
        let actual = Double(device.videoZoomFactor/base)
        if restore || (requestedDisplayZoom >= 1) != (actual >= 1) {
            do {
                try device.lockForConfiguration()
                setFallbackLenses(device,displayZoom:actual)
                device.unlockForConfiguration()
            } catch { report(error.localizedDescription) }
        }
        requestedDisplayZoom = actual
        refreshMacroState(device)
        DispatchQueue.main.async { self.lens = actual; self.zoomTarget = actual; self.zoomSettling = false }
    }
    private func interruptPresetZoom() {
        guard let motion = presetZoom, let device = input?.device else { return }
        do {
            try device.lockForConfiguration()
            device.cancelVideoZoomRamp()
            device.unlockForConfiguration()
        } catch { report(error.localizedDescription) }
        finishPresetZoom(device,base:motion.base,event:"interrupted")
    }
    @Published private(set) var inputRevision = 0
    private var currentInputRevision = 0
    private var requestedDisplayZoom = 1.0
    private var pinchZoom: (id: Int, revision: Int, device: ObjectIdentifier, base: Double)?
    private var parkedRear: (input: AVCaptureDeviceInput, zoom: Double, highResolution: Bool)?
    @Published private(set) var macroVisible = false
    @Published private(set) var macroEnabled = true
    private var autoMacroEnabled = true // capture queue
    private var macroObservation: NSKeyValueObservation?
    @Published private(set) var focusLocked = false
    @Published private(set) var biasLimits: [Float] = [0,0]
    @Published private(set) var supportsAutoFlash = false
    private var focusGeneration = 0
    private var requestedBias: Float = 0
    func setHardwareBias(_ value: Double) {
        guard value.isFinite else { return }
        capture.async {
            self.requestedBias = Float(max(-8,min(8,value)))
            if let device = self.input?.device { self.applyBias(on:device) }
        }
    }
    private func applyBias(on device: AVCaptureDevice) {
        let value = max(device.minExposureTargetBias,min(device.maxExposureTargetBias,requestedBias))
        do {
            try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
            device.setExposureTargetBias(value, completionHandler:nil)
        } catch { report(error.localizedDescription) }
    }
    private func resetMetering(on device: AVCaptureDevice) {
        focusGeneration += 1
        do {
            try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
            if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = CGPoint(x:0.5,y:0.5) }
            if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = CGPoint(x:0.5,y:0.5) }
            if device.isSmoothAutoFocusSupported { device.isSmoothAutoFocusEnabled = false }
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        } catch { report(error.localizedDescription) }
        let limits = [device.minExposureTargetBias,device.maxExposureTargetBias]
        applyBias(on:device)
        DispatchQueue.main.async { self.focusLocked = false; self.biasLimits = limits }
    }
    @Published var still: UIImage?
    @Published var ready = false
    @Published var busy = false
    @Published var message: String?
    @Published var flashAvailable = false
    @Published var jpegAvailable = false
    @Published private(set) var saveIssue: String?
    @Published private(set) var lastSavedID = ""
    private(set) var latestThumbJPEG: String?
    private var shotID: Int64?
    private var processedPhoto: Data?
    private var processingError: Error?
    private var committedPending = false
    private var saveInProgress = false
    private var pending: PendingPhoto?
    private var inspectedPending = false
    private struct PendingPhoto {
        let data: Data
        let suffix: String
        var movie: URL?
        let thumbnail: UIImage?
        let id: UUID
        var alternateRAW: Data? = nil
    }
    private var pendingFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PendingCapture", isDirectory: true)
    }
    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(interrupted), name: AVCaptureSession.wasInterruptedNotification, object: session)
        center.addObserver(self, selector: #selector(resumeAfterInterruption), name: AVCaptureSession.interruptionEndedNotification, object: session)
        center.addObserver(self, selector: #selector(runtimeError(_:)), name: AVCaptureSession.runtimeErrorNotification, object: session)
    }
    @objc private func interrupted() {
        capture.async {
            self.endMovieForInterruption()
            self.suspendPreviewFrames()
            DispatchQueue.main.async { self.ready = false; self.macroVisible = false }
        }
    }
    @objc private func resumeAfterInterruption() { capture.async { if self.active { self.authorize() } } }
    @objc private func runtimeError(_ notification: Notification) {
        let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError
        capture.async {
            self.endMovieForInterruption()
            self.suspendPreviewFrames()
            DispatchQueue.main.async { self.ready = false }
            if self.active && error?.code == .mediaServicesWereReset { self.authorize() }
            else if self.active { self.report(error?.localizedDescription ?? "相机会话已中断，请重新进入拍摄页面。") }
        }
    }
    @Published var rawAvailable = false
    @Published private(set) var alternate48Available = false
    @Published private(set) var normalSizesWhenReturning: [Int] = []
    private var lastStandardRearSizes: [Int] = []
    private var usingDedicatedWide = false
    @Published private(set) var highResolutionActive = false
    @Published var liveAvailable = false
    @Published private(set) var liveSuspended = false
    private var nightRequested = false
    private var nightFrames = [Data]()
    private var nightTemplate: AVCapturePhotoSettings?
    private var nightAttempts = 0
    func setNight(_ enabled: Bool) { capture.async { self.nightRequested = enabled; self.applyLowLightBoost() } }
    private func applyLowLightBoost() {
        guard let device = input?.device, device.isLowLightBoostSupported else { return }
        do { try device.lockForConfiguration(); defer { device.unlockForConfiguration() }; device.automaticallyEnablesLowLightBoostWhenAvailable = nightRequested } catch { report(error.localizedDescription) }
    }
    private var liveURL: URL?, liveError: Error?
    private var flashObservation: NSKeyValueObservation?
    private var liveObservation: NSKeyValueObservation?
    @Published var heifAvailable = false
    @Published var sizesMP: [Int] = []
    private func mp(_ size: CMVideoDimensions) -> Int { let pixels = Double(size.width) * Double(size.height) / 1_000_000; return (47...50).contains(pixels) ? 48 : Int(pixels.rounded()) }
    let session = AVCaptureSession()
    private let capture = DispatchQueue(label: "fl.capture")
    private let frames = DispatchQueue(label: "fl.frames")
    private let processing = DispatchQueue(label: "fl.photo")
    private let stillRenderer = Renderer()
    private let photos = AVCapturePhotoOutput(), video = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private var selected = Recipe(), shot = Recipe()
    private var shotFile = FileSettings()
    @Published var thumbnails = [Look:UIImage]()
    private var capturePose: AVCaptureVideoOrientation = .portrait
    private var physicalPose: AVCaptureVideoOrientation?
    private var rotationCoordinator: AnyObject?
    @Published private(set) var controlRotation = 0
    private let poseMotion = CMMotionManager()
    private var handheldPose = HandheldPoseFilter()
    private enum PoseSource { case stopped, accelerometer, device }
    private var poseSource = PoseSource.stopped
    private var poseGeneration: UInt64 = 0

    @MainActor func startPoseTracking() {
        guard poseSource == .stopped else { return }
        guard poseMotion.isAccelerometerAvailable else { startDevicePoseFallback(); return }
        poseSource = .accelerometer
        handheldPose = HandheldPoseFilter()
        let generation = poseGeneration
        poseMotion.accelerometerUpdateInterval = 0.1
        poseMotion.startAccelerometerUpdates(to:.main) { [weak self] sample,error in
            MainActor.assumeIsolated {
                guard let self, self.poseGeneration == generation, self.poseSource == .accelerometer else { return }
                guard error == nil, let sample else {
                    self.poseMotion.stopAccelerometerUpdates()
                    self.startDevicePoseFallback(); return
                }
                let a = sample.acceleration
                if let pose = self.handheldPose.sample(x:a.x,y:a.y,z:a.z,time:sample.timestamp) {
                    self.updatePhysicalPose(pose)
                }
            }
        }
    }
    @MainActor private func startDevicePoseFallback() {
        poseSource = .device
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        refreshFallbackPose()
    }
    @MainActor func refreshFallbackPose() {
        if poseSource == .device { updatePhysicalPose(UIDevice.current.orientation) }
    }
    @MainActor func stopPoseTracking() {
        switch poseSource {
        case .stopped: return
        case .accelerometer: poseMotion.stopAccelerometerUpdates()
        case .device: UIDevice.current.endGeneratingDeviceOrientationNotifications()
        }
        poseSource = .stopped; poseGeneration &+= 1
    }
    func updatePhysicalPose(_ pose: UIDeviceOrientation) {
        let videoPose: AVCaptureVideoOrientation, degrees: Int
        switch pose {
        case .portrait: videoPose = .portrait; degrees = 0
        case .landscapeLeft: videoPose = .landscapeRight; degrees = 90
        case .landscapeRight: videoPose = .landscapeLeft; degrees = -90
        case .portraitUpsideDown: videoPose = .portraitUpsideDown; degrees = 180
        default: return
        }
        capture.async { self.physicalPose = videoPose }
        DispatchQueue.main.async {
            // Continue from the displayed angle when crossing the upside-down position.
            let delta = (degrees - self.controlRotation % 360 + 540) % 360 - 180
            if delta != 0 { self.controlRotation += delta }
        }
    }
    private func orientPhotoForShutter() {
        guard let connection = photos.connection(with: .video) else { return }
        if #available(iOS 17.0, *), let coordinator = rotationCoordinator as? AVCaptureDevice.RotationCoordinator {
            let angle = coordinator.videoRotationAngleForHorizonLevelCapture
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
                return
            }
        }
        if connection.isVideoOrientationSupported { connection.videoOrientation = physicalPose ?? capturePose }
    }
    func setPose(_ pose: UIDeviceOrientation) { capture.async {
        guard self.movieWriter == nil else { return }
        switch pose { case .portrait: self.capturePose = .portrait; case .portraitUpsideDown: self.capturePose = .portraitUpsideDown; case .landscapeLeft: self.capturePose = .landscapeRight; case .landscapeRight: self.capturePose = .landscapeLeft; default: return }
        if let connection = self.video.connection(with:.video), connection.isVideoOrientationSupported { connection.videoOrientation = self.capturePose }
    } }
    // The active rail requests the displayed backing-pixel size with each frame.
    private var requestedThumbnailEdge: CGFloat = 224
    private let thumbnailQueue = DispatchQueue(label:"fl.thumbnails", qos:.userInitiated), thumbnailRenderer = Renderer()
    // Under lock: the native rail is continuous; the Web rail grants one frame at a time.
    private var nativeThumbnails = false, thumbnailRendering = false
    private var nativeThumbnailLooks: [Look] = []
    private var requestedThumbnailLooks: [Look] = []
    private var atlasRequest: ((String?) -> Void)?
    private var thumbnailGeneration: UInt64 = 0
    private var nextThumbnailTime = 0.0
    private var lastThumbnailPTS = CMTime.invalid
    func setNativeThumbnailLooks(_ looks: [Look]) {
        lock.lock(); defer { lock.unlock() }
        let enabled = !looks.isEmpty
        guard looks != nativeThumbnailLooks || nativeThumbnails != enabled else { return }
        nativeThumbnailLooks = looks; nativeThumbnails = enabled; thumbnailGeneration &+= 1
    }
    func requestThumbnailAtlas(edge: Int, looks: [Look], useLatest: Bool = false, _ completion: @escaping (String?) -> Void) {
        lock.lock(); defer { lock.unlock() }
        requestedThumbnailEdge = CGFloat(min(384, max(96, edge)))
        requestedThumbnailLooks = looks
        atlasRequest = completion
        let now = CACurrentMediaTime()
        guard useLatest, acceptingPreviewFrames, expectedPreviewPosition == nil,
              let buffer = lastDisplayBuffer, lastDisplayPTS.isNumeric, now - lastDisplayTime <= 0.12 else { return }
        scheduleThumbnailsLocked(buffer, pts:lastDisplayPTS, now:now)
    }
    func cancelThumbnailAtlas() {
        lock.lock(); defer { lock.unlock() }
        atlasRequest = nil; thumbnailGeneration &+= 1
        // A running worker keeps its slot until it returns; rail toggles cannot queue more workers.
    }
    private func makeThumbnailAtlas(_ buffer: CVPixelBuffer, recipe: Recipe, edge: CGFloat, looks: [Look]) -> CIImage? {
        let source = CIImage(cvPixelBuffer:buffer)
        let tile = CGRect(x:0, y:0, width:edge, height:edge)
        guard !looks.isEmpty, let framing = PreviewFraming(buffer:buffer,target:tile.size) else { return nil }
        let small = framing.frame(source)
        let strip = CGRect(x:0, y:0, width:edge*CGFloat(looks.count), height:edge)
        var atlas = CIImage(color:.black).cropped(to:strip)
        for (index, look) in looks.enumerated() {
            var variant = recipe; variant.aspect = "1:1"; variant.look = look
            guard let image = try? thumbnailRenderer.image(small, variant) else { return nil }
            let position = CGAffineTransform(translationX:CGFloat(index)*edge, y:0)
            atlas = image.cropped(to:tile).transformed(by:position).composited(over:atlas)
        }
        return atlas
    }
    private func renderThumbnailBatch(_ buffer: CVPixelBuffer, recipe: Recipe, generation: UInt64, source: UInt64, edge: CGFloat, looks: [Look], forWeb: Bool) -> (jpeg: String?, tiles: [Look:UIImage]) {
        func isCurrent() -> Bool { lock.lock(); defer { lock.unlock() }; return generation == thumbnailGeneration && source == previewSourceGeneration }
        guard isCurrent(), let image = makeThumbnailAtlas(buffer, recipe:recipe, edge:edge, looks:looks), isCurrent() else { return (nil, [:]) }
        if forWeb {
            let options = [CIImageRepresentationOption(rawValue:kCGImageDestinationLossyCompressionQuality as String):0.88]
            let jpeg = thumbnailRenderer.context.jpegRepresentation(of:image,colorSpace:thumbnailRenderer.space,options:options)
            return (jpeg?.base64EncodedString(), [:])
        }
        guard let atlas = thumbnailRenderer.context.createCGImage(image,from:image.extent) else { return (nil, [:]) }
        var tiles = [Look:UIImage]()

        for (index, look) in looks.enumerated() {
            let rect = CGRect(x:CGFloat(index)*edge, y:0, width:edge, height:edge)
            if let tile = atlas.cropping(to:rect) { tiles[look] = UIImage(cgImage:tile) }
        }
        return (nil, tiles)
    }
    private var latest: CVPixelBuffer?
    private var latestZoomFrame: PresentedZoomFrame?
    private var frameTracking: (device:AVCaptureDevice, base:CGFloat, clock:CMClock, timeline:ZoomFrameTimeline)?
    private var lastZoomPresentation = -Double.infinity
    let zoomFramePresented = PassthroughSubject<(frame:PresentedZoomFrame,time:Double),Never>()
    private func cancelZoomFrames() {
        lock.lock()
        frameTracking = nil; latestZoomFrame = nil
        lock.unlock()
    }
    private func beginZoomFrames(_ device: AVCaptureDevice, base: CGFloat, target: Double, requestID: Int) {
        let clock = session.masterClock ?? CMClockGetHostTimeClock()
        let time = CMClockGetTime(clock).seconds, start = Double(device.videoZoomFactor/base)
        let timeline = ZoomFrameTimeline(inputRevision:currentInputRevision,requestID:requestID,target:target,
                                         started:time,samples:[(time,start)])
        lock.lock()
        frameTracking = (device,base,clock,timeline); latestZoomFrame = nil
        lastZoomPresentation = -.infinity
        lock.unlock()
    }
    // Called under lock on the serial video delegate queue. Sample only for an
    // outstanding preset. Video data output has no universal per-frame zoom tag.
    private func zoomFrameLocked(at pts: CMTime) -> PresentedZoomFrame? {
        guard let track = frameTracking else { return nil }
        let now = CMClockGetTime(track.clock).seconds
        guard now.isFinite, now - track.timeline.started <= 1.5 else { frameTracking=nil; return nil }
        let actual = Double(track.device.videoZoomFactor/track.base)
        return frameTracking?.timeline.frame(at:pts.isNumeric ? pts.seconds : now,now:now,
                                             actual:actual,ramping:track.device.isRampingVideoZoom)
    }
    @MainActor func didPresentZoomFrame(_ frame: PresentedZoomFrame, at time: Double) {
        lock.lock()
        guard let track = frameTracking, track.timeline.requestID == frame.zoomRequestID,
              track.timeline.inputRevision == frame.inputRevision, time > lastZoomPresentation else {
            lock.unlock(); return
        }
        lastZoomPresentation = time
        if frame.settled { frameTracking = nil }
        lock.unlock()
        zoomFramePresented.send((frame,time))
    }
    private var lastDisplayBuffer: CVPixelBuffer?, waitingForPreview: UUID?
    private var lastDisplayTime = -Double.infinity, lastDisplayPTS = CMTime.invalid
    private var previewSourceGeneration: UInt64 = 0
    private var expectedPreviewPosition: AVCaptureDevice.Position?
    private var earliestPreviewTime = CMTime.invalid
    @Published private(set) var transitionImage: UIImage?
    private var visibleTransition: UUID? // main queue
    private lazy var transitionRenderer = Renderer() // capture queue
    private let lock = NSLock()
    func pendingPreviewSource() -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        return acceptingPreviewFrames && latest != nil ? previewSourceGeneration : nil
    }
    func previewFrame(for source: UInt64) -> (CVPixelBuffer, Recipe, PresentedZoomFrame?)? {
        lock.lock(); defer { lock.unlock() }
        guard acceptingPreviewFrames, source == previewSourceGeneration, let latest else { return nil }
        self.latest = nil
        return (latest, selected, latestZoomFrame)
    }
    func isPreviewSourceCurrent(_ source: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return acceptingPreviewFrames && source == previewSourceGeneration
    }
    private var active = false
    private var acceptingPreviewFrames = false // protected by lock
    private var hiddenStopGeneration: UInt64 = 0
    private var captureInFlight = false
    func update(_ recipe: Recipe) { lock.lock(); selected = recipe; lock.unlock() }
    private func current() -> Recipe { lock.lock(); defer { lock.unlock() }; return selected }
    private func report(_ text: String) { DispatchQueue.main.async { self.message = text } }
    func start() {
        capture.async {
            guard !self.active else { return }
            self.restorePending()
            self.recoverSavedMovies()
            self.active = true
            self.hiddenStopGeneration &+= 1
            self.authorize()
        }
    }
    private func authorize() {
        guard active else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            if input == nil { configure() }
            guard let device = input?.device else { return }
            if !session.isRunning {
                resetMetering(on:device)
                // A foreground restart returns to 1×. Republish its sizes too, not the
                // previous 2×/tele list. Set output capabilities before starting video.
                if let choice = movieFormat {
                    resetZoom(device,displayZoom:requestedDisplayZoom); publishMovieOptions(device,choice)
                } else { updatePhotoCapabilities(restoringZoom:requestedDisplayZoom) }
                session.startRunning()
            }
            let running = session.isRunning && !session.isInterrupted
            if running { resumePreviewFrames(device,cover:nil) }
            refreshMacroState(device)
            DispatchQueue.main.async { self.ready = running }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { _ in self.capture.async { self.authorize() } }
        default: report("未获得相机权限。请在设置中允许访问相机，或从相册导入照片。")
        }
    }
    func stop() { capture.async {
        guard self.active else { return }
        self.endMovieForInterruption()
        self.interruptPresetZoom()
        self.cancelZoomFrames()
        self.active = false
        self.hiddenStopGeneration &+= 1
        self.lock.lock()
        self.acceptingPreviewFrames = false; self.latest = nil; self.lastDisplayBuffer = nil; self.waitingForPreview = nil
        self.previewSourceGeneration &+= 1
        self.nativeThumbnails = false; self.atlasRequest = nil; self.thumbnailGeneration &+= 1
        self.lock.unlock()
        DispatchQueue.main.async {
            self.ready = false; self.macroVisible = false; self.transitionImage = nil; self.visibleTransition = nil
        }
        guard let id = self.shotID else { self.stopSessionIfHidden(); return }
        // Live Photos can still be collecting their motion tail when the page closes.
        // The final callback normally stops the session; bound that wait if it is lost.
        let generation = self.hiddenStopGeneration
        self.capture.asyncAfter(deadline:.now() + 5) {
            guard !self.active, self.hiddenStopGeneration == generation, self.shotID == id else { return }
            self.stopSessionIfHidden()
        }
    } }
    private func stopSessionIfHidden() {
        if !active && session.isRunning { session.stopRunning() }
    }
    private func deviceInput(_ position: AVCaptureDevice.Position, type: AVCaptureDevice.DeviceType = .builtInWideAngleCamera) -> AVCaptureDeviceInput? {
        guard let device = AVCaptureDevice.default(type, for: .video, position: position) else { return nil }
        return try? AVCaptureDeviceInput(device: device)
    }
    private func wideFactor(_ device: AVCaptureDevice) -> CGFloat {
        guard device.isVirtualDevice else { return 1 }
        var multiplier: CGFloat = 0
        if #available(iOS 18.0, *) { multiplier = device.displayVideoZoomFactorMultiplier }
        if device.position != .back && multiplier.isFinite && multiplier > 0 { return 1 / multiplier }
        let wide = device.constituentDevices.firstIndex { $0.deviceType == .builtInWideAngleCamera }
        return rearWideZoomBase(wideIndex:wide,switchOverFactors:device.virtualDeviceSwitchOverVideoZoomFactors,displayMultiplier:multiplier)
    }
    private func resetZoom(_ device: AVCaptureDevice, displayZoom: Double = 1) {
        cancelPresetZoom()
        cancelZoomFrames()
        pinchZoom = nil
        let base = wideFactor(device)
        do {
            try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
            if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
            let factor = boundedZoomFactor(CGFloat(displayZoom)*base,on:device,base:base)
            setFallbackLenses(device,displayZoom:min(Double(device.videoZoomFactor/base),Double(factor/base)))
            applyZoomFactor(factor,on:device,base:base,target:Double(factor/base))
            let actual = Double(device.videoZoomFactor/base)
            requestedDisplayZoom = actual
            DispatchQueue.main.async {
                self.lens = actual; self.zoomTarget = actual; self.zoomSettling = false
            }
        } catch { report(error.localizedDescription) }
    }
    // These methods are called under the device configuration lock. The
    // ultrawide remains the native primary for its own field of view.
    private func boundedZoomFactor(_ factor: CGFloat, on device: AVCaptureDevice, base: CGFloat) -> CGFloat {
        min(device.maxAvailableVideoZoomFactor,max(device.minAvailableVideoZoomFactor,min(movieZoomCeiling*base,factor)))
    }
    private func applyZoomFactor(_ factor: CGFloat, on device: AVCaptureDevice, base: CGFloat, target: Double) {
        let before = device.videoZoomFactor
        let bounded = boundedZoomFactor(factor,on:device,base:base)
        if before >= base && bounded < base { setFallbackLenses(device,displayZoom:Double(bounded/base)) }
        device.videoZoomFactor = bounded
        if before < base && device.videoZoomFactor >= base && target >= 1 {
            setFallbackLenses(device,displayZoom:Double(device.videoZoomFactor/base))
        }
    }
    private func setFallbackLenses(_ device: AVCaptureDevice, displayZoom: Double) {
        guard device.isVirtualDevice, device.position == .back, !usingDedicatedWide else { return }
        let allowed = device.supportedFallbackPrimaryConstituentDevices.filter {
            $0.deviceType != .builtInUltraWideCamera || (autoMacroEnabled && displayZoom >= 1)
        }
        if device.fallbackPrimaryConstituentDevices != allowed { device.fallbackPrimaryConstituentDevices = allowed }
    }
    private func macroAvailable(_ device: AVCaptureDevice) -> Bool {
        active && session.isRunning && !session.isInterrupted && !usingDedicatedWide &&
            device.isVirtualDevice && device.position == .back && presetZoom == nil && !device.isRampingVideoZoom &&
            device.videoZoomFactor >= wideFactor(device) && requestedDisplayZoom >= 1 &&
            device.supportedFallbackPrimaryConstituentDevices.contains {
                $0.deviceType == .builtInUltraWideCamera && $0.isFocusModeSupported(.continuousAutoFocus)
            }
    }
    private func macroControlVisible(_ device: AVCaptureDevice) -> Bool {
        // Turning macro off removes its own proximity signal; retain the
        // restore button while that device and focal length still qualify.
        macroAvailable(device) && (!autoMacroEnabled || device.activePrimaryConstituent?.deviceType == .builtInUltraWideCamera)
    }
    private func refreshMacroState(_ device: AVCaptureDevice) {
        let enabled = autoMacroEnabled, visible = macroControlVisible(device)
        DispatchQueue.main.async {
            if self.macroEnabled != enabled { self.macroEnabled = enabled }
            if self.macroVisible != visible { self.macroVisible = visible }
        }
    }
    func setAutoMacro(_ enabled: Bool, inputRevision: Int? = nil) {
        capture.async {
            guard inputRevision == nil || inputRevision == self.currentInputRevision,
                  let device = self.input?.device, self.macroControlVisible(device),
                  !self.captureInFlight, self.autoMacroEnabled != enabled else { return }
            do {
                try device.lockForConfiguration()
                self.autoMacroEnabled = enabled
                self.setFallbackLenses(device,displayZoom:Double(device.videoZoomFactor/self.wideFactor(device)))
                device.unlockForConfiguration()
                self.refreshMacroState(device)
            } catch { self.report(error.localizedDescription) }
        }
    }
    private func rearInput() -> AVCaptureDeviceInput? {
        // AVFoundation can switch constituent lenses without replacing a virtual input.
        for type: AVCaptureDevice.DeviceType in [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera] {
            if let candidate = deviceInput(.back, type:type) { return candidate }
        }
        return nil
    }
    private func replaceBackInput(with next: AVCaptureDeviceInput, high: Bool, zoom:Double = 1) -> Bool {
        guard let old = input, old.device.position == .back else { return false }
        let oldMode = usingDedicatedWide, oldFormat = old.device.activeFormat
        session.beginConfiguration()
        session.removeInput(old)
        var accepted = false
        if session.canAddInput(next) {
            session.addInput(next); input = next; usingDedicatedWide = high
            preparePhotoFormat(next.device)
            accepted = !directSizes(next.device.activeFormat.supportedMaxPhotoDimensions).isEmpty
            if !accepted { session.removeInput(next) }
        }
        if !accepted {
            session.addInput(old); input = old; usingDedicatedWide = oldMode
            if old.device.activeFormat !== oldFormat {
                do { try old.device.lockForConfiguration(); old.device.activeFormat = oldFormat; old.device.unlockForConfiguration() }
                catch { report(error.localizedDescription) }
            }
        }
        orient()
        session.commitConfiguration()
        updatePhotoCapabilities(restoringZoom:accepted ? zoom : requestedDisplayZoom)
        if accepted { advanceInputRevision() }
        return accepted
    }
    private func advanceInputRevision() {
        cancelPresetZoom()
        cancelZoomFrames()
        pinchZoom = nil
        currentInputRevision += 1
        let revision = currentInputRevision
        DispatchQueue.main.async { self.inputRevision = revision }
    }
    private func beginPreviewTransition() -> UUID? {
        lock.lock(); let buffer = lastDisplayBuffer, recipe = selected; lock.unlock()
        guard let buffer else { return nil }
        let source = CIImage(cvPixelBuffer:buffer), scale = min(1,360/max(source.extent.width,source.extent.height))
        let small = source.transformed(by:CGAffineTransform(scaleX:scale,y:scale))
        let styled = (try? transitionRenderer.image(small,recipe)) ?? small
        let blurred = styled.clampedToExtent().applyingGaussianBlur(sigma:8).cropped(to:styled.extent)
        guard let cg = transitionRenderer.context.createCGImage(blurred,from:blurred.extent) else { return nil }
        let id = UUID()
        DispatchQueue.main.async { self.visibleTransition = id; self.transitionImage = UIImage(cgImage:cg) }
        return id
    }
    private func clearPreviewTransition(_ id: UUID, after delay: Double) {
        DispatchQueue.main.asyncAfter(deadline:.now()+delay) {
            guard self.visibleTransition == id else { return }
            self.visibleTransition = nil; self.transitionImage = nil
        }
    }
    private func suspendPreviewFrames() {
        interruptPresetZoom()
        cancelZoomFrames()
        lock.lock()
        acceptingPreviewFrames = false; latest = nil; lastDisplayBuffer = nil; waitingForPreview = nil
        previewSourceGeneration &+= 1
        lock.unlock()
    }
    private func resumePreviewFrames(_ device: AVCaptureDevice, cover: UUID?) {
        let time = session.masterClock.map { CMClockGetTime($0) } ?? .invalid
        lock.lock()
        earliestPreviewTime = time; expectedPreviewPosition = device.position
        waitingForPreview = cover; acceptingPreviewFrames = active
        lock.unlock()
        if let cover { clearPreviewTransition(cover,after:1.5) }
    }
    func setHighResolution(_ enabled: Bool, completion: @escaping (Bool) -> Void) {
        capture.async {
            guard self.parkedPhoto == nil else { DispatchQueue.main.async { completion(false) }; return }
            guard self.active, !self.captureInFlight, let current=self.input, current.device.position == .back,
                  self.presetZoom == nil, !current.device.isRampingVideoZoom else { DispatchQueue.main.async { completion(false) }; return }
            if self.usingDedicatedWide == enabled { DispatchQueue.main.async { completion(true) }; return }
            let candidate = enabled ? self.deviceInput(.back) : self.rearInput()
            guard let next=candidate, !enabled || next.device.formats.contains(where:{$0.supportedMaxPhotoDimensions.contains(where:{self.mp($0)==48})}) else {
                DispatchQueue.main.async { completion(false) }; return
            }
            let transition = self.beginPreviewTransition()
            self.suspendPreviewFrames()
            let previousZoom = self.requestedDisplayZoom
            let switched = self.replaceBackInput(with:next,high:enabled)
            let ready = switched && !self.captureSizes(next.device).isEmpty
            if switched && !ready {
                _ = self.replaceBackInput(with:current,high:!enabled,zoom:previousZoom)
            }
            self.resumePreviewFrames(self.input?.device ?? current.device,cover:transition)
            DispatchQueue.main.async { completion(ready) }
        }
    }
    private func movieOptions(_ device: AVCaptureDevice) -> [VideoFormat] {
        if let existing = movieOptionsCache[device.uniqueID] { return existing }
        var available: [VideoFormat] = []
        let tenBit = [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr10BiPlanarFullRange]
        for format in device.formats where format.supportedColorSpaces.contains(.HLG_BT2020) &&
            tenBit.contains(CMFormatDescriptionGetMediaSubType(format.formatDescription)) {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let name: String
            switch (size.width,size.height) {
            case (1920,1080): name = "HD"
            case (3840,2160): name = "4K"
            default: continue
            }
            for rate in [24,30,60] where format.videoSupportedFrameRateRanges.contains(where:{
                $0.minFrameRate <= Double(rate)+0.0001 && $0.maxFrameRate >= Double(rate)-0.0001
            }) { available.append((name,rate,format)) }
        }
        movieOptionsCache[device.uniqueID] = available
        return available
    }
    private func movieCameras(_ position: AVCaptureDevice.Position, reusing current:AVCaptureDeviceInput?) -> [AVCaptureDeviceInput] {
        let types: [AVCaptureDevice.DeviceType] = position == .back ?
            [.builtInTripleCamera,.builtInDualWideCamera,.builtInDualCamera,.builtInWideAngleCamera] :
            [.builtInWideAngleCamera,.builtInTrueDepthCamera]
        return types.compactMap { type in
            if let current, current.device.position == position, current.device.deviceType == type { return current }
            return deviceInput(position,type:type)
        }
    }
    private func movieSource(in cameras:[AVCaptureDeviceInput], name:String, fps:Int, motion:Bool) -> (AVCaptureDeviceInput,VideoFormat)? {
        for camera in cameras {
            if let choice = movieChoice(camera.device,name:name,fps:fps,motion:motion) { return (camera,choice) }
        }
        return nil
    }
    private func initialMovieSource(in cameras:[AVCaptureDeviceInput], name:String, fps:Int, motion:Bool) -> (AVCaptureDeviceInput,VideoFormat,Bool)? {
        for stabilize in motion ? [true,false] : [false] {
            for resolution in [name,name == "HD" ? "4K" : "HD"] {
                for rate in [fps,30,24,60] {
                    if let (input,choice) = movieSource(in:cameras,name:resolution,fps:rate,motion:stabilize) {
                        return (input,choice,stabilize)
                    }
                }
            }
        }
        return nil
    }
    private func movieZoomLimit(_ device: AVCaptureDevice) -> CGFloat {
        let factors = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
        let longest = max(1,(factors.last ?? 1)/wideFactor(device))
        if device.position != .back { return  min(3,device.maxAvailableVideoZoomFactor/wideFactor(device)) }
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of:&system.machine) { bytes in
            String(decoding:bytes.prefix(while:{ $0 != 0 }),as:UTF8.self)
        }
        return Self.rearMovieZoomLimit(model:machine,opticalReach:longest)
    }
    private static func rearMovieZoomLimit(model:String, opticalReach:CGFloat) -> CGFloat {
        switch model {
        case "iPhone15,2","iPhone15,3","iPhone14,2","iPhone14,3","iPhone16,1": return 9
        case "iPhone13,4": return 7
        case "iPhone12,3","iPhone12,5","iPhone13,3","iPhone15,4","iPhone15,5","iPhone17,3","iPhone17,4","iPhone17,5","iPhone18,3","iPhone18,4": return 6
        case "iPhone16,2","iPhone17,1","iPhone17,2","iPhone18,1","iPhone18,2": return 15
        default: return max(3,opticalReach*3)
        }
    }
    private func preferredMovieStabilization(_ format: AVCaptureDevice.Format) -> AVCaptureVideoStabilizationMode? {
        [.cinematicExtended,.cinematic,.standard].first(where:format.isVideoStabilizationModeSupported)
    }
    private func movieChoice(_ device: AVCaptureDevice, name:String, fps:Int, motion:Bool) -> VideoFormat? {
        let choices = movieOptions(device).filter { $0.name == name && $0.fps == fps &&
            (!motion || preferredMovieStabilization($0.format) != nil) }
        return choices.max { $0.format.videoFieldOfView < $1.format.videoFieldOfView }
    }
    private func setMoviePhase(_ value:String) {
        moviePhase = value
        DispatchQueue.main.async { self.videoState = value }
    }
    private func setFrameDurations(minimum:CMTime, maximum:CMTime, on device:AVCaptureDevice) {
        // Preserve a valid range when lengthening the frame period from a fixed high FPS.
        if minimum.isNumeric && device.activeVideoMaxFrameDuration.isNumeric &&
            CMTimeCompare(minimum,device.activeVideoMaxFrameDuration) > 0 {
            device.activeVideoMaxFrameDuration = maximum
            device.activeVideoMinFrameDuration = minimum
        } else {
            device.activeVideoMinFrameDuration = minimum
            device.activeVideoMaxFrameDuration = maximum
        }
    }
    private func applyMovieHardware(_ choice:VideoFormat, on device:AVCaptureDevice, motion:Bool) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = choice.format
        device.activeColorSpace = .HLG_BT2020
        let duration = CMTime(value:1,timescale:Int32(choice.fps))
        setFrameDurations(minimum:duration,maximum:duration,on:device)
        let type = CMFormatDescriptionGetMediaSubType(choice.format.formatDescription)
        guard video.availableVideoPixelFormatTypes.contains(type) else { throw movieError("此镜头无法输出所选的 10 位 HDR 视频格式。") }
        video.automaticallyConfiguresOutputBufferDimensions = false
        video.deliversPreviewSizedOutputBuffers = false
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:type]
        if let connection = video.connection(with:.video) {
            if connection.isVideoOrientationSupported { connection.videoOrientation = capturePose }
            if connection.isVideoMirroringSupported { connection.automaticallyAdjustsVideoMirroring = false; connection.isVideoMirrored = device.position == .front }
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = motion ? (preferredMovieStabilization(choice.format) ?? .off) : .off
            } else if motion { throw movieError("当前录像组合无法启用运动防抖。") }
        }
    }
    private func movieError(_ text:String) -> NSError {
        NSError(domain:"Stilltone.Video",code:1,userInfo:[NSLocalizedDescriptionKey:text])
    }
    private func publishMovieOptions(_ device:AVCaptureDevice, _ choice:VideoFormat) {
        let sourceAspect = previewAspect(of:choice.format)
        let all = movieInputs.flatMap { movieOptions($0.device) }
        var choices: [String:[Int]] = [:]
        for name in ["HD","4K"] {
            let rates = Set(all.filter { $0.name == name && (!movieMotion || preferredMovieStabilization($0.format) != nil) }.map { $0.fps }).sorted()
            if !rates.isEmpty { choices[name] = rates }
        }
        let motionAvailable = all.contains { $0.name == choice.name && $0.fps == choice.fps && preferredMovieStabilization($0.format) != nil }
        let motion = movieMotion, torch = device.isTorchActive, hasTorch = device.hasTorch && device.isTorchAvailable
        let zoom = zoomCapabilities(device)
        observeZoomCompletion(on:device); refreshMacroState(device)
        DispatchQueue.main.async {
            self.previewSourceAspect = sourceAspect
            self.videoMode = true; self.videoChoices = choices; self.videoResolution = choice.name; self.videoFPS = choice.fps
            self.videoMotion = motion; self.videoMotionAvailable = motionAvailable; self.videoTorch = torch; self.videoTorchAvailable = hasTorch
            self.lenses = zoom.stops; self.opticalZoomStops = zoom.optical; self.zoomRange = zoom.range
        }
    }
    func setVideoMode(_ enabled:Bool) { capture.async {
        guard self.active, !self.captureInFlight, self.pending == nil, self.moviePhase == "idle",
              (self.parkedPhoto != nil) != enabled, let current = self.input else { return }
        if !enabled {
            self.leaveMovieMode()
            return
        }
        let candidates = self.movieCameras(current.device.position,reusing:current)
        let preferredName = UserDefaults.standard.string(forKey:"movie.resolution") ?? "HD"
        let savedRate = UserDefaults.standard.integer(forKey:"movie.fps")
        guard let (next,choice,_) = self.initialMovieSource(in:candidates,name:preferredName,fps:savedRate == 0 ? 60 : savedRate,motion:false) else {
            self.report("此镜头没有可用的杜比视界录像格式。"); return
        }
        self.interruptPresetZoom()
        let parked = ParkedPhoto(input:current,format:current.device.activeFormat,color:current.device.activeColorSpace,
                                 minDuration:current.device.activeVideoMinFrameDuration,maxDuration:current.device.activeVideoMaxFrameDuration,
                                 stabilization:self.video.connection(with:.video)?.preferredVideoStabilizationMode ?? .off,preset:self.session.sessionPreset,
                                 high:self.usingDedicatedWide,zoom:self.requestedDisplayZoom,automaticColor:self.session.automaticallyConfiguresCaptureDeviceForWideColor)
        self.parkedPhoto = parked
        let cover = self.beginPreviewTransition()
        self.suspendPreviewFrames()
        self.session.beginConfiguration()
        self.session.automaticallyConfiguresCaptureDeviceForWideColor = false
        self.session.removeOutput(self.photos)
        self.session.sessionPreset = .inputPriority
        do {
            if next !== current {
                self.session.removeInput(current)
                guard self.session.canAddInput(next) else { throw self.movieError("无法连接录像镜头。") }
                self.session.addInput(next); self.input = next
            }
            try self.applyMovieHardware(choice,on:next.device,motion:false)
            self.session.commitConfiguration()
            self.movieInputs = candidates; self.rearMovieSettings = nil
            self.usingDedicatedWide = false; self.movieMotion = false; self.movieFormat = choice
            self.movieZoomCeiling = self.movieZoomLimit(next.device); self.videoRearZoom = parked.zoom
            self.advanceInputRevision(); self.resetZoom(next.device,displayZoom:parked.zoom)
            self.resumePreviewFrames(next.device,cover:cover); self.publishMovieOptions(next.device,choice)
        } catch {
            self.session.commitConfiguration(); self.leaveMovieMode(); self.report(error.localizedDescription)
        }
    } }
    private func leaveMovieMode() {
        guard let stored = parkedPhoto else { return }
        let cover = beginPreviewTransition()
        suspendPreviewFrames(); turnMovieTorchOff()
        session.beginConfiguration()
        if input !== stored.input || !session.inputs.contains(where:{$0 === stored.input}) {
            if let old = input, session.inputs.contains(where:{$0 === old}) { session.removeInput(old) }
            guard session.canAddInput(stored.input) else {
                session.commitConfiguration(); report("无法恢复拍照镜头。请重新打开相机。"); return
            }
            session.addInput(stored.input); input = stored.input
        }
        if session.canSetSessionPreset(stored.preset) { session.sessionPreset = stored.preset }
        if !session.outputs.contains(where:{$0 === photos}), session.canAddOutput(photos) { session.addOutput(photos) }
        let device = stored.input.device
        do {
            try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
            if device.activeFormat !== stored.format { device.activeFormat = stored.format }
            if stored.format.supportedColorSpaces.contains(stored.color) { device.activeColorSpace = stored.color }
            setFrameDurations(minimum:stored.minDuration,maximum:stored.maxDuration,on:device)
        } catch { report(error.localizedDescription) }
        session.automaticallyConfiguresCaptureDeviceForWideColor = stored.automaticColor
        video.automaticallyConfiguresOutputBufferDimensions = true
        usingDedicatedWide = stored.high; parkedPhoto = nil; movieFormat = nil; movieMotion = false; movieZoomCeiling = 15
        movieInputs = []; rearMovieSettings = nil
        if let output = video.connection(with:.video), output.isVideoStabilizationSupported {
            output.preferredVideoStabilizationMode = stored.stabilization
        }
        preparePhotoFormat(device); orient(); session.commitConfiguration()
        advanceInputRevision(); updatePhotoCapabilities(restoringZoom:stored.zoom)
        resumePreviewFrames(device,cover:cover)
        DispatchQueue.main.async { self.videoMode = false; self.videoTorch = false; self.videoMotion = false; self.videoElapsed = 0 }
    }
    func setVideoFormat(_ resolution:String, fps:Int) { capture.async {
        self.changeMovieFormat(resolution,fps:fps,motion:self.movieMotion,remember:true)
    } }
    func setVideoMotion(_ enabled:Bool) { capture.async {
        guard let current = self.movieFormat else { return }
        self.changeMovieFormat(current.name,fps:current.fps,motion:enabled,remember:false)
    } }
    private func changeMovieFormat(_ name:String,fps:Int,motion:Bool,remember:Bool) {
        guard active, moviePhase == "idle", let old = movieFormat, let original = input else { return }
        guard let (nextInput,next) = movieSource(in:movieInputs,name:name,fps:fps,motion:motion) else {
            report("此镜头不支持所选的分辨率、帧率和防抖组合。"); return
        }
        let cover = beginPreviewTransition(), currentZoom = requestedDisplayZoom
        suspendPreviewFrames(); session.beginConfiguration()
        do {
            if nextInput !== original {
                turnMovieTorchOff()
                session.removeInput(original)
                guard session.canAddInput(nextInput) else { throw movieError("无法连接所选录像镜头。") }
                session.addInput(nextInput); input = nextInput
            }
            try applyMovieHardware(next,on:nextInput.device,motion:motion)
            movieFormat = next; movieMotion = motion
            if remember {
                UserDefaults.standard.set(name,forKey:"movie.resolution")
                UserDefaults.standard.set(fps,forKey:"movie.fps")
            }
        } catch {
            if nextInput !== original {
                if session.inputs.contains(where:{$0 === nextInput}) { session.removeInput(nextInput) }
                if session.canAddInput(original) { session.addInput(original) }
                input = original
            }
            do { try applyMovieHardware(old,on:original.device,motion:movieMotion) } catch { report(error.localizedDescription) }
            report(error.localizedDescription)
        }
        session.commitConfiguration()
        let device = (input ?? original).device
        movieZoomCeiling = movieZoomLimit(device)
        advanceInputRevision(); resetZoom(device,displayZoom:currentZoom)
        resumePreviewFrames(device,cover:cover); publishMovieOptions(device,movieFormat ?? old)
    }
    private func flipMovieInput() {
        guard active, moviePhase == "idle", let old = input, let original = movieFormat else { return }
        let front = old.device.position == .back
        let candidates = movieCameras(front ? .front : .back,reusing:parkedPhoto?.input)
        let currentSettings = (name:original.name,fps:original.fps,motion:movieMotion)
        let preferred = front ? currentSettings : (rearMovieSettings ?? currentSettings)
        guard let (next,choice,motion) = initialMovieSource(in:candidates,name:preferred.name,fps:preferred.fps,motion:preferred.motion) else {
            report("另一侧摄像头没有可用的杜比视界录像格式。"); return
        }
        let zoom = requestedDisplayZoom, cover = beginPreviewTransition()
        suspendPreviewFrames(); turnMovieTorchOff()
        session.beginConfiguration(); session.removeInput(old)
        do {
            guard session.canAddInput(next) else { throw movieError("无法切换录像镜头。") }
            session.addInput(next); input = next
            try applyMovieHardware(choice,on:next.device,motion:motion)
            session.commitConfiguration(); movieFormat = choice; movieMotion = motion; movieInputs = candidates
            if front { videoRearZoom = zoom; rearMovieSettings = currentSettings }
            movieZoomCeiling = movieZoomLimit(next.device)
            advanceInputRevision(); resetZoom(next.device,displayZoom:front ? 1 : videoRearZoom)
            resumePreviewFrames(next.device,cover:cover); publishMovieOptions(next.device,choice)
        } catch {
            if session.inputs.contains(where:{$0 === next}) { session.removeInput(next) }
            if session.canAddInput(old) { session.addInput(old) }
            input = old
            try? applyMovieHardware(original,on:old.device,motion:movieMotion)
            session.commitConfiguration(); resetZoom(old.device,displayZoom:zoom)
            resumePreviewFrames(old.device,cover:cover); publishMovieOptions(old.device,original)
            report(error.localizedDescription)
        }
    }
    private func turnMovieTorchOff() {
        guard let device = input?.device, device.hasTorch, device.torchMode != .off else { return }
        do { try device.lockForConfiguration(); device.torchMode = .off; device.unlockForConfiguration() }
        catch { report(error.localizedDescription) }
        DispatchQueue.main.async { self.videoTorch = false }
    }
    func setVideoTorch(_ enabled:Bool) { capture.async {
        guard self.parkedPhoto != nil, self.moviePhase == "idle", let device = self.input?.device,
              device.isTorchAvailable, device.isTorchModeSupported(enabled ? .on : .off) else { return }
        do {
            try device.lockForConfiguration(); device.torchMode = enabled ? .on : .off; device.unlockForConfiguration()
            DispatchQueue.main.async { self.videoTorch = enabled }
        } catch { self.report(error.localizedDescription) }
    } }
    private func addMovieMicrophone() throws {
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized,
              let mic = AVCaptureDevice.default(for:.audio) else { throw movieError("录像需要麦克风，请在设置中允许访问麦克风。") }
        let source = try AVCaptureDeviceInput(device:mic)
        session.beginConfiguration(); defer { session.commitConfiguration() }
        guard session.canAddInput(source) else { throw movieError("无法连接麦克风。") }
        session.addInput(source)
        guard session.canAddOutput(audioOutput) else { session.removeInput(source); throw movieError("无法建立录像音轨。") }
        session.addOutput(audioOutput)
        audioOutput.setSampleBufferDelegate(self,queue:frames)
        microphoneInput = source
    }
    private func detachMovieMicrophone() {
        guard let mic = microphoneInput else { return }
        session.beginConfiguration()
        audioOutput.setSampleBufferDelegate(nil,queue:nil)
        session.removeOutput(audioOutput); session.removeInput(mic)
        session.commitConfiguration(); microphoneInput = nil
    }
    func startVideo() { capture.async {
        guard self.active, self.parkedPhoto != nil, self.moviePhase == "idle", self.session.isRunning,
              !self.session.isInterrupted, !self.captureInFlight else { return }
        self.movieGeneration &+= 1
        let generation = self.movieGeneration
        self.setMoviePhase("authorizing")
        switch AVCaptureDevice.authorizationStatus(for:.audio) {
        case .authorized: self.beginAuthorizedMovie(generation)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for:.audio) { _ in self.capture.async { self.beginAuthorizedMovie(generation) } }
        default: self.beginAuthorizedMovie(generation)
        }
    } }
    private func beginAuthorizedMovie(_ generation:UInt64) {
        guard movieGeneration == generation, moviePhase == "authorizing" else { return }
        guard active, session.isRunning, !session.isInterrupted,
              let choice = movieFormat, let connection = video.connection(with:.video) else {
            setMoviePhase("idle"); return
        }
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
            setMoviePhase("idle"); report("必须允许麦克风才能录像。请在系统设置中开启麦克风权限。"); return
        }
        beginMovieRecording(choice,connection:connection,generation:generation)
    }
    private func beginMovieRecording(_ choice:VideoFormat,connection:AVCaptureConnection,generation:UInt64) {
        do {
            try addMovieMicrophone()
            guard session.isRunning, !session.isInterrupted, audioOutput.connection(with:.audio) != nil else {
                throw movieError("相机或麦克风暂时不可用。")
            }
            let dimensions = CMVideoFormatDescriptionGetDimensions(choice.format.formatDescription)
            let sourcePose = connection.videoOrientation
            let portrait = sourcePose == .portrait || sourcePose == .portraitUpsideDown
            let width = Int(portrait ? dimensions.height : dimensions.width)
            let height = Int(portrait ? dimensions.width : dimensions.height)
            func angle(_ pose:AVCaptureVideoOrientation) -> CGFloat {
                switch pose { case .portrait: return .pi/2; case .portraitUpsideDown:return -.pi/2
                case .landscapeLeft:return .pi; default:return 0 }
            }
            var delta = angle(physicalPose ?? capturePose)-angle(sourcePose)
            if connection.isVideoMirrored { delta = -delta }
            let rotation = CGAffineTransform(rotationAngle:delta)
            let rect = CGRect(x:0,y:0,width:width,height:height).applying(rotation)
            let transform = rotation.concatenating(CGAffineTransform(translationX:-rect.minX,y:-rect.minY))
            var recipe = current(); recipe.aspect = "16:9"
            let writer = try MovieRecorder(width:width,height:height,fps:choice.fps,recipe:recipe,transform:transform) { [weak self] _ in
                self?.capture.async { [weak self] in
                    guard let self, self.movieGeneration == generation else { return }
                    self.finishMovie()
                }
            }
            movieWriter = writer
            lock.lock(); frameWriter = writer; lock.unlock()
            setMoviePhase("recording")
            DispatchQueue.main.async { self.videoElapsed = 0 }
            let timer = DispatchSource.makeTimerSource(queue:capture)
            timer.setEventHandler { [weak self, weak writer] in
                guard let self, let writer, self.movieWriter === writer else { return }
                let seconds = writer.elapsed
                DispatchQueue.main.async { self.videoElapsed = seconds }
            }
            timer.schedule(deadline:.now(),repeating:.milliseconds(250),leeway:.milliseconds(50))
            movieTimer = timer; timer.resume()
        } catch { detachMovieMicrophone(); setMoviePhase("idle"); report(error.localizedDescription) }
    }
    private func feedMovieWriter(_ output:AVCaptureOutput,_ sample:CMSampleBuffer) {
        lock.lock(); let writer = frameWriter; lock.unlock()
        guard let writer else { return }
        if output === audioOutput { writer.appendAudio(sample) }
        else if output === video { writer.appendVideo(sample) }
    }
    func pauseVideo(_ paused:Bool) { capture.async {
        guard self.moviePhase == (paused ? "recording" : "paused"), let writer = self.movieWriter else { return }
        writer.setPaused(paused); self.setMoviePhase(paused ? "paused" : "recording")
    } }
    func stopVideo() { capture.async { self.finishMovie() } }
    private func endMovieForInterruption() {
        if moviePhase == "authorizing" { movieGeneration &+= 1; setMoviePhase("idle") }
        if movieWriter != nil { finishMovie() }
        if parkedPhoto != nil { turnMovieTorchOff() }
    }
    private func finishMovie() {
        guard let writer = movieWriter else { return }
        lock.lock(); frameWriter = nil; lock.unlock()
        movieWriter = nil; movieTimer?.cancel(); movieTimer = nil; setMoviePhase("saving")
        DispatchQueue.main.async {
            self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName:"StilltoneMovieSave") { [weak self] in
                DispatchQueue.main.async { self?.endMovieBackgroundTask() }
            }
        }
        detachMovieMicrophone()
        writer.requestThumbnail { image in
            writer.stop { result in
                self.capture.async {
                    switch result {
                    case .success(let id): self.publishMovieAsset(id,thumbnail:image.map { UIImage(cgImage:$0) })
                    case .failure(let error): self.report(error.localizedDescription)
                    }
                    self.setMoviePhase("idle")
                    DispatchQueue.main.async { self.videoElapsed = 0; self.endMovieBackgroundTask() }
                }
            }
        }
    }
    @MainActor private func endMovieBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        let id = backgroundTask; backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }
    func snapshotVideo() { capture.async {
        guard ["recording","paused"].contains(self.moviePhase), let writer = self.movieWriter else { return }
        writer.requestThumbnail { image in
            writer.snapshot { result in
                switch result {
                case .success(let id): self.publishMovieAsset(id,thumbnail:image.map { UIImage(cgImage:$0) })
                case .failure(let error): self.report(error.localizedDescription)
                }
            }
        }
    } }
    private func recoverSavedMovies() {
        let status = PHPhotoLibrary.authorizationStatus(for:.addOnly)
        guard !recoveringMovies, moviePhase == "idle", status == .authorized || status == .limited else { return }
        recoveringMovies = true
        MovieRecorder.retryPendingSaves { result in
            self.capture.async {
                self.recoveringMovies = false
                switch result {
                case .success(let ids):
                    if let last = ids.last { self.publishMovieAsset(last) }
                case .failure(let error): self.report(error.localizedDescription)
                }
            }
        }
    }
    private func publishMovieAsset(_ id:String, thumbnail:UIImage? = nil) {
        func publish(_ image:UIImage?) {
            let jpeg = image?.jpegData(compressionQuality:0.8)?.base64EncodedString()
            DispatchQueue.main.async {
                self.still = image; self.latestThumbJPEG = jpeg; self.lastSavedID = id
            }
        }
        if let thumbnail { publish(thumbnail); return }
        let status = PHPhotoLibrary.authorizationStatus(for:.readWrite)
        guard status == .authorized || status == .limited,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers:[id],options:nil).firstObject else { publish(nil); return }
        let options = PHImageRequestOptions(); options.deliveryMode = .highQualityFormat
        PHImageManager.default().requestImage(for:asset,targetSize:CGSize(width:180,height:180),contentMode:.aspectFill,options:options) { image,info in
            guard (info?[PHImageResultIsDegradedKey] as? Bool) != true else { return }
            publish(image)
        }
    }
    private func configure() {
        guard let newInput = rearInput() ?? deviceInput(.front) else { report("此设备没有可用摄像头。"); return }
        session.beginConfiguration(); defer { session.commitConfiguration() }
        session.sessionPreset = .photo
        guard session.canAddInput(newInput) else { report("无法打开摄像头。"); return }; session.addInput(newInput)
        guard session.canAddOutput(photos) else { session.removeInput(newInput); report("无法启动照片输出。"); return }; session.addOutput(photos)
        guard session.canAddOutput(video) else { session.removeInput(newInput); session.removeOutput(photos); report("无法启动取景。"); return }
        video.alwaysDiscardsLateVideoFrames = true
        session.addOutput(video); video.setSampleBufferDelegate(self, queue: frames)
        photos.maxPhotoQualityPrioritization = .quality
        input = newInput; preparePhotoFormat(newInput.device); orient()
    }
    private func preparePhotoFormat(_ device: AVCaptureDevice) {
        let current = device.activeFormat
        if !directSizes(current.supportedMaxPhotoDimensions).isEmpty { return }
        let preview = CMVideoFormatDescriptionGetDimensions(current.formatDescription)
        var chosen: AVCaptureDevice.Format?
        var best = (Int.min, Int.min, Int64.min)
        for candidate in device.formats {
            let sizes = directSizes(candidate.supportedMaxPhotoDimensions)
            guard !sizes.isEmpty else { continue }
            let dimensions = CMVideoFormatDescriptionGetDimensions(candidate.formatDescription)
            let samePreview = dimensions.width == preview.width && dimensions.height == preview.height
            let distance = abs(Int64(dimensions.width)*Int64(dimensions.height) - Int64(preview.width)*Int64(preview.height))
            let rank = (sizes.contains(where:{mp($0)==12}) ? 1 : 0, samePreview ? 1 : 0, -distance)
            if rank > best { chosen = candidate; best = rank }
        }
        guard let format = chosen else { return }
        do { try device.lockForConfiguration(); defer { device.unlockForConfiguration() };device.activeFormat = format } catch { report(error.localizedDescription) }
    }
    private func directSizes(_ sizes: [CMVideoDimensions], within limit: CMVideoDimensions? = nil) -> [CMVideoDimensions] {
        sizes.filter { size in
            let count = mp(size)
            // 24 MP requires the deferred proxy/PhotoKit capture path.
            guard size.width > 0, size.height > 0, count > 0, count != 24,
                  (count == 48) == usingDedicatedWide else { return false }
            guard let limit else { return true }
            return size.width <= limit.width && size.height <= limit.height
        }.sorted {
            (Int64($0.width)*Int64($0.height),$0.width) < (Int64($1.width)*Int64($1.height),$1.width)
        }
    }
    private func captureSizes(_ device: AVCaptureDevice) -> [CMVideoDimensions] {
        directSizes(device.activeFormat.supportedMaxPhotoDimensions,within:photos.maxPhotoDimensions)
    }
    private func mainZoom(_ device: AVCaptureDevice)->Bool {
        device.position == .back && (device.isVirtualDevice || device.deviceType == .builtInWideAngleCamera)
            && abs(device.videoZoomFactor / wideFactor(device) - 1) < 0.01
    }
    private func sizeChoices(_ device: AVCaptureDevice, highResolution _: Bool) -> [Int] {
        Set(captureSizes(device).map(mp)).sorted()
    }
    private var zoomObservation: NSKeyValueObservation?
    private weak var observedZoomDevice: AVCaptureDevice?
    private func observeZoomCompletion(on device: AVCaptureDevice) {
        guard observedZoomDevice !== device else { return }
        zoomObservation?.invalidate(); zoomObservation = nil; observedZoomDevice = device
        macroObservation?.invalidate(); macroObservation = nil
        if device.isVirtualDevice && device.position == .back {
            macroObservation = device.observe(\.activePrimaryConstituent, options:[.new]) { [weak self] changed, _ in
                guard let self else { return }
                self.capture.async {
                    guard self.input?.device === changed else { return }
                    self.refreshMacroState(changed)
                }
            }
        }
        flashObservation = device.observe(\.isFlashAvailable, options:[.new]) { [weak self] changed, _ in
            guard let self else { return }
            self.capture.async {
                guard self.input?.device === changed else { return }
                let available = changed.isFlashAvailable && self.photos.supportedFlashModes.contains(.on)
                DispatchQueue.main.async { self.flashAvailable = available }
            }
        }
        if liveObservation == nil {
            liveObservation = photos.observe(\.isLivePhotoCaptureSuspended, options:[.new]) { [weak self] output, _ in
                guard let self else { return }
                self.capture.async {
                    let live = output.availablePhotoCodecTypes.contains(.hevc) && output.isLivePhotoCaptureEnabled && !output.isLivePhotoCaptureSuspended
                    let suspended = output.isLivePhotoCaptureSuspended
                    DispatchQueue.main.async { self.liveSuspended = suspended; self.liveAvailable = live }
                }
            }
        }
        // Observe physical zoom ramps as well as virtual-camera switchovers.
        zoomObservation = device.observe(\.isRampingVideoZoom, options: [.new]) { [weak self] changed, _ in
            guard let self else { return }
            self.capture.async {
                guard self.input?.device === changed else { return }
                self.refreshMacroState(changed)
                if self.presetZoom != nil {
                    self.stepPresetZoom(at:self.zoomUptime())
                    return
                }
                guard !changed.isRampingVideoZoom else { return }
                let actual = Double(changed.videoZoomFactor / self.wideFactor(changed))
                self.requestedDisplayZoom = actual
                let choices = self.parkedPhoto == nil ? self.sizeChoices(changed, highResolution:self.mainZoom(changed)) : nil
                DispatchQueue.main.async { self.zoomSettling = false; self.lens = actual; self.zoomTarget = actual; if let choices { self.sizesMP = choices } }
            }
        }
    }
    private func orient() {
        // Core Image samples camera Y'CbCr buffers directly in the GPU render pass.
        if let format = input?.device.activeFormat.formatDescription {
            let available = video.availableVideoPixelFormatTypes
            let native = CMFormatDescriptionGetMediaSubType(format)
            let planar = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            let type = planar.contains(native) && available.contains(native) ? native : planar.first(where:available.contains)
            if let type = type ?? (available.contains(kCVPixelFormatType_32BGRA) ? kCVPixelFormatType_32BGRA : nil) {
                video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:type]
            } else {
                video.videoSettings = nil
            }
        }
        if #available(iOS 17.0, *), let device = input?.device {
            rotationCoordinator = AVCaptureDevice.RotationCoordinator(device:device,previewLayer:nil)
        }
        capture.async { self.applyLowLightBoost() }
        if let device = input?.device { capture.async { if self.input?.device === device { self.resetMetering(on:device) } } }
        let front = input?.device.position == .front
        for output in [video as AVCaptureOutput, photos as AVCaptureOutput] {
            guard let connection = output.connection(with: .video) else { continue }
            if connection.isVideoOrientationSupported { connection.videoOrientation = capturePose }
            if connection.isVideoMirroringSupported { connection.automaticallyAdjustsVideoMirroring = false; connection.isVideoMirrored = front }
        }
    }
    private func zoomCapabilities(_ device: AVCaptureDevice) -> (stops:[Double], optical:[Double], range:[Double]) {
        let base = Double(wideFactor(device))
        let lower = Double(device.minAvailableVideoZoomFactor)/base
        let upper = Double(boundedZoomFactor(device.maxAvailableVideoZoomFactor,on:device,base:CGFloat(base)))/base
        let switches = [1.0] + device.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue)
        let optical = switches.map { $0/base }.filter { $0 >= lower && $0 <= upper }
        var stops = optical
        // Dedicated high resolution keeps the main sensor. Its extra presets
        // match the rear rig's focal lengths but are explicitly digital crops.
        let extra = [lower,1,2] + (usingDedicatedWide ? rearLensPresets : [])
        for value in extra where value >= lower && value <= upper {
            if !stops.contains(where:{ abs($0-value) < 0.001 }) { stops.append(value) }
        }
        return (stops.sorted(),optical,[lower,upper])
    }

    private func updatePhotoCapabilities(restoringZoom: Double? = nil) {
        guard let device = input?.device else { return }
        let sourceAspect = previewAspect(of:device.activeFormat)
        if photos.isAppleProRAWSupported && !photos.isAppleProRAWEnabled { photos.isAppleProRAWEnabled = true }
        if photos.isLivePhotoCaptureSupported && !photos.isLivePhotoCaptureEnabled { photos.isLivePhotoCaptureEnabled = true }
        let supported = device.activeFormat.supportedMaxPhotoDimensions
        if let largest = directSizes(supported).last,
           largest.width != photos.maxPhotoDimensions.width || largest.height != photos.maxPhotoDimensions.height {
            photos.maxPhotoDimensions = largest
        }
        if let restoringZoom { resetZoom(device,displayZoom:restoringZoom) }
        let zoom = zoomCapabilities(device)
        if device.isVirtualDevice && device.position == .back { rearLensPresets = zoom.optical }
        observeZoomCompletion(on: device)
        refreshMacroState(device)
        let choices = sizeChoices(device, highResolution: mainZoom(device))
        if device.position == .back && !usingDedicatedWide { lastStandardRearSizes = choices }
        let returnSizes = usingDedicatedWide ? lastStandardRearSizes : []
        let wide48 = device.position == .back && !usingDedicatedWide && !choices.isEmpty &&
            AVCaptureDevice.default(.builtInWideAngleCamera,for:.video,position:.back)?.formats.contains(where:{ $0.supportedMaxPhotoDimensions.contains(where:{self.mp($0)==48}) }) == true
        let high = usingDedicatedWide
        DispatchQueue.main.async { self.alternate48Available = wide48; self.highResolutionActive = high; self.normalSizesWhenReturning = returnSizes }
        let raw = !photos.availableRawPhotoPixelFormatTypes.isEmpty
        let heif = photos.availablePhotoCodecTypes.contains(.hevc)
        let jpeg = photos.availablePhotoCodecTypes.contains(.jpeg)
        let suspended = photos.isLivePhotoCaptureSuspended
        let live = heif && photos.isLivePhotoCaptureSupported && photos.isLivePhotoCaptureEnabled && !photos.isLivePhotoCaptureSuspended
        let flash = device.isFlashAvailable && photos.supportedFlashModes.contains(.on)
        let autoFlash = photos.supportedFlashModes.contains(.auto)
        DispatchQueue.main.async {
            self.lenses = zoom.stops; self.opticalZoomStops = zoom.optical; self.zoomRange = zoom.range
            self.previewSourceAspect = sourceAspect
            self.sizesMP = choices; self.rawAvailable = raw; self.heifAvailable = heif
            self.jpegAvailable = jpeg; self.liveSuspended = suspended; self.liveAvailable = live; self.flashAvailable = flash
            self.supportsAutoFlash = autoFlash
        }
    }
    func selectLens(_ requested: Double, inputRevision: Int? = nil, requestID: Int? = nil,
                    pinchID: Int? = nil, pinchScale: Double? = nil) { capture.async {
        guard inputRevision == nil || inputRevision == self.currentInputRevision else { return }
        self.cancelZoomFrames()
        func acknowledge(_ target: Double, actual: Double, settling: Bool) {
            DispatchQueue.main.async {
                self.lens = actual; self.zoomTarget = target; self.zoomSettling = settling
                if let requestID { self.zoomRequestID = requestID }
            }
        }
        guard let device = self.input?.device else {
            acknowledge(self.requestedDisplayZoom,actual:self.requestedDisplayZoom,settling:false); return
        }
        let base = self.wideFactor(device)
        func acknowledgeDevice() {
            let actual = Double(device.videoZoomFactor / base)
            let moving = self.presetZoom != nil || device.isRampingVideoZoom
            acknowledge(moving ? self.requestedDisplayZoom : actual,actual:actual,settling:moving)
        }
        guard self.active, requested.isFinite, !self.captureInFlight else { acknowledgeDevice(); return }
        let displayZoom: Double
        if let id = pinchID, let scale = pinchScale {
            guard scale.isFinite && scale > 0 else { acknowledgeDevice(); return }
            let identity = ObjectIdentifier(device)
            if let gesture = self.pinchZoom, gesture.id == id, gesture.device == identity,
               gesture.revision == self.currentInputRevision {
                displayZoom = gesture.base * scale
            } else {
                // The first delivered move samples the live ramp, before it is retargeted.
                let start = Double(device.videoZoomFactor / base)
                self.pinchZoom = (id,self.currentInputRevision,identity,start)
                displayZoom = start * scale
            }
        } else {
            guard pinchID == nil && pinchScale == nil else { acknowledgeDevice(); return }
            self.pinchZoom = nil
            displayZoom = requested
        }
        let factor = self.boundedZoomFactor(CGFloat(displayZoom)*base,on:device,base:base)
        let target = Double(factor/base)
        if let requestID, pinchID == nil {
            self.beginZoomFrames(device,base:base,target:target,requestID:requestID)
        }
        let ramping = self.presetZoom != nil || device.isRampingVideoZoom
        let accepted = ramping ? self.requestedDisplayZoom : Double(device.videoZoomFactor/base)
        if abs(target-accepted)<0.0001 && (accepted >= 1) == (target >= 1) && !(ramping && pinchID != nil) {
            if let requestID { self.presetZoom?.requestID = requestID }
            acknowledgeDevice()
            return
        }
        self.cancelPresetZoom()
        do {
            try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
            let current = Double(device.videoZoomFactor/base)
            if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
            if (self.requestedDisplayZoom >= 1) != (target >= 1) {
                self.setFallbackLenses(device,displayZoom:min(current,target))
            }
            if pinchID != nil {
                // The gesture supplies an absolute factor for this frame.
                self.applyZoomFactor(factor,on:device,base:base,target:target)
            } else if abs(target-current) >= 0.0001 || (target >= 1) != (current >= 1) {
                let motion = PresetZoomMotion(started:self.zoomUptime(),initial:device.videoZoomFactor,target:factor,
                                              base:base,revision:self.currentInputRevision,needsMacroRestore:current<1 && target>=1,
                                              requestID:requestID)
                self.presetZoom = motion
                self.logPreset("accepted",motion,device)
                device.ramp(toVideoZoomFactor:factor,withRate:motion.rate)
                self.startPresetTicks()
            }
            self.requestedDisplayZoom = target
            if self.presetZoom != nil || (current >= 1) != (target >= 1) { self.refreshMacroState(device) }
            let actual = Double(device.videoZoomFactor/base), settling = self.presetZoom != nil
            acknowledge(target,actual:actual,settling:settling)
        } catch { self.cancelZoomFrames(); acknowledgeDevice(); self.report(error.localizedDescription) }
    } }
    func flip(inputRevision: Int? = nil) { capture.async {
        guard self.active, !self.captureInFlight, let old = self.input,
              inputRevision == nil || inputRevision == self.currentInputRevision else { return }
        if self.parkedPhoto != nil { self.flipMovieInput(); return }
        let toFront = old.device.position == .back
        let restore = toFront ? nil : self.parkedRear
        guard let next = toFront ? self.deviceInput(.front) : (restore?.input ?? self.rearInput()) else {
            self.report("无法切换摄像头。"); return
        }
        let previousZoom = self.requestedDisplayZoom
        let cover = self.beginPreviewTransition()
        self.suspendPreviewFrames()
        self.session.beginConfiguration()
        self.session.removeInput(old)
        guard self.session.canAddInput(next) else {
            self.session.addInput(old); self.orient(); self.session.commitConfiguration()
            self.updatePhotoCapabilities(restoringZoom:previousZoom)
            self.resumePreviewFrames(old.device,cover:cover)
            self.report("当前无法切换摄像头，已恢复原镜头。"); return
        }
        if toFront { self.parkedRear = (old,previousZoom,self.usingDedicatedWide) }
        else { self.parkedRear = nil }
        self.usingDedicatedWide = restore?.highResolution ?? false
        self.session.addInput(next); self.input = next
        self.preparePhotoFormat(next.device); self.orient(); self.session.commitConfiguration()
        self.updatePhotoCapabilities(restoringZoom:restore?.zoom ?? 1)
        self.resumePreviewFrames(next.device,cover:cover)
        self.advanceInputRevision()
    } }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        feedMovieWriter(output, sampleBuffer)
        if output is AVCaptureAudioDataOutput { return }
        receiveVideoSample(sampleBuffer, from:connection)
    }
    private func receiveVideoSample(_ sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection?) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock()
        guard acceptingPreviewFrames else { lock.unlock(); return }
        if let position = expectedPreviewPosition {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let matchesInput = connection?.inputPorts.contains { $0.mediaType == .video && ($0.sourceDevicePosition == position || $0.sourceDevicePosition == .unspecified) } == true
            guard matchesInput, !earliestPreviewTime.isNumeric || !pts.isNumeric || CMTimeCompare(pts,earliestPreviewTime) >= 0 else { lock.unlock(); return }
            expectedPreviewPosition = nil; earliestPreviewTime = .invalid
        }
        let now = CACurrentMediaTime(), pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        latestZoomFrame = zoomFrameLocked(at:pts)
        latest = buffer; lastDisplayBuffer = buffer; lastDisplayTime = now; lastDisplayPTS = pts
        if let id=waitingForPreview { waitingForPreview=nil; clearPreviewTransition(id,after:0.12) }
        scheduleThumbnailsLocked(buffer, pts:pts, now:now)
        lock.unlock()
    }
    // The opening request and capture delegate reserve the same single worker under lock.
    private func scheduleThumbnailsLocked(_ buffer: CVPixelBuffer, pts: CMTime, now: Double) {
        guard !thumbnailRendering, nativeThumbnails || atlasRequest != nil, now >= nextThumbnailTime,
              !pts.isNumeric || !lastThumbnailPTS.isNumeric || CMTimeCompare(pts,lastThumbnailPTS) != 0 else { return }
        let recipe = selected, generation = thumbnailGeneration, source = previewSourceGeneration, deliver = atlasRequest
        let edge: CGFloat = deliver == nil ? 224 : requestedThumbnailEdge
        let looks = deliver == nil ? nativeThumbnailLooks : requestedThumbnailLooks
        let thermal = ProcessInfo.processInfo.thermalState
        let fps: Double = thermal == .serious || thermal == .critical ? 12 : 30
        atlasRequest = nil; thumbnailRendering = true; lastThumbnailPTS = pts; nextThumbnailTime = now + 1.0/fps - 0.002
        thumbnailQueue.async { autoreleasepool {
            let batch = self.renderThumbnailBatch(buffer, recipe:recipe, generation:generation, source:source, edge:edge, looks:looks, forWeb:deliver != nil)
            DispatchQueue.main.async {
                self.lock.lock(); self.thumbnailRendering = false
                let current = generation == self.thumbnailGeneration, sameSource = source == self.previewSourceGeneration
                self.lock.unlock()
                guard current else { return }
                guard sameSource else { deliver?(nil); return }
                if let deliver { deliver(batch.jpeg) } else if !batch.tiles.isEmpty { self.thumbnails = batch.tiles }
            }
        } }
    }
    // The AVFoundation fallback has its own coordinate conversion.
    @MainActor weak var focusPreviewLayer: AVCaptureVideoPreviewLayer?
    @MainActor func visibleVideoOutputRect() -> CGRect? {
        guard let layer = focusPreviewLayer, layer.connection?.isActive == true,
              !layer.bounds.isEmpty, video.connection(with:.video)?.isActive == true else { return nil }
        let metadataRect = layer.metadataOutputRectConverted(fromLayerRect:layer.bounds)
        guard !metadataRect.isEmpty, !metadataRect.isInfinite, !metadataRect.isNull else { return nil }
        return video.outputRectConverted(fromMetadataOutputRect:metadataRect)
    }
    @MainActor func focus(at point: CGPoint, in size: CGSize, lockExposure: Bool = false) {
        guard size.width > 0, size.height > 0 else { return }
        let u = point.x / size.width, v = point.y / size.height
        guard (0...1).contains(u), (0...1).contains(v) else { return }
        if let layer = focusPreviewLayer, !layer.bounds.isEmpty, layer.connection != nil {
            let position = ViewfinderViewport.surfacePoint(point,viewport:size,surface:layer.bounds)
            let target = layer.captureDevicePointConverted(fromLayerPoint:position)
            capture.async { self.setFocusPoint(target,lockExposure:lockExposure) }
            return
        }
        capture.async {
            self.lock.lock()
            let buffer = self.acceptingPreviewFrames ? self.lastDisplayBuffer : nil
            self.lock.unlock()
            guard let buffer, let frame = PreviewFraming(buffer:buffer,target:size) else { return }
            let pixel = frame.outputPoint(CGPoint(x:u,y:v),encodedHeight:CGFloat(CVPixelBufferGetHeight(buffer)))
            let sample = CGRect(x:pixel.x - 0.5,y:pixel.y - 0.5,width:1,height:1)
            let mapped = self.video.metadataOutputRectConverted(fromOutputRect:sample)
            guard !mapped.isNull, !mapped.isEmpty else { return }
            self.setFocusPoint(CGPoint(x:mapped.midX,y:mapped.midY),lockExposure:lockExposure)
        }
    }
    private func setFocusPoint(_ target: CGPoint, lockExposure: Bool) {
        guard self.active, let device = self.input?.device,
              (0...1).contains(target.x), (0...1).contains(target.y) else { return }
        self.focusGeneration += 1
        let generation = self.focusGeneration
        do {
            try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = target
                if device.isSmoothAutoFocusSupported { device.isSmoothAutoFocusEnabled = false }
                if device.isFocusModeSupported(.autoFocus) { device.focusMode = .autoFocus }
                else if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            }
            if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = target }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        } catch { self.report(error.localizedDescription); return }
        DispatchQueue.main.async { self.focusLocked = false }
        if lockExposure { self.finishFocusLock(device,generation:generation,attempt:0) }
    }
    private func finishFocusLock(_ device: AVCaptureDevice, generation: Int, attempt: Int) {
        capture.asyncAfter(deadline:.now() + 0.1) {
            guard self.active, self.input?.device === device, self.focusGeneration == generation else { return }
            if device.isAdjustingFocus || device.isAdjustingExposure {
                if attempt < 20 { self.finishFocusLock(device,generation:generation,attempt:attempt+1) }
                else { self.report("当前光线下对焦或测光尚未稳定。") }
                return
            }
            guard device.isExposureModeSupported(.locked), device.isFocusModeSupported(.locked) else {
                self.report("当前镜头无法同时锁定曝光和对焦。"); return
            }
            do {
                try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
                device.focusMode = .locked; device.exposureMode = .locked
                DispatchQueue.main.async { self.focusLocked = true }
            } catch { self.report(error.localizedDescription) }
        }
    }
    func take(_ flash: Bool, file: FileSettings) {
        guard ready, !busy, !videoMode, saveIssue == nil else { return }; busy = true
        let shutterRecipe = current()
        capture.async {
            guard self.parkedPhoto == nil, self.active, self.session.isRunning, !self.session.isInterrupted, !self.captureInFlight, self.pending == nil else {
                DispatchQueue.main.async { self.busy = false }; return
            }
            guard self.presetZoom == nil, self.input?.device.isRampingVideoZoom != true else {
                self.finish("镜头正在变焦，请在倍率稳定后拍摄。"); return
            }
            self.captureInFlight = true; self.shot = shutterRecipe; self.shotFile = file
            let settings: AVCapturePhotoSettings
            switch file.format {
            case .raw:
                guard [12,48].contains(file.megapixels) else { self.finish("当前 RAW 只提供 12 或 48 MP。"); return }
                let formats = self.photos.availableRawPhotoPixelFormatTypes
                guard let pixelFormat = formats.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }) ?? formats.first else { self.finish("当前镜头不支持 RAW"); return }
                settings = AVCapturePhotoSettings(rawPixelFormatType: pixelFormat)
                if !AVCapturePhotoOutput.isAppleProRAWPixelFormat(pixelFormat) { settings.photoQualityPrioritization = .speed }
            case .heif:
                guard self.photos.availablePhotoCodecTypes.contains(.hevc) else { self.finish("当前镜头不支持 HEIF"); return }
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            case .jpeg: self.finish("请选择 HEIF 或 RAW"); return
            }
            if flash {
                guard self.input?.device.isFlashAvailable == true, self.photos.supportedFlashModes.contains(.on) else { self.finish("当前镜头或拍摄配置暂不支持闪光，请关闭闪光后重试"); return }
                settings.flashMode = .on
            } else if file.autoFlash && self.input?.device.isFlashAvailable == true && self.photos.supportedFlashModes.contains(.auto) {
                settings.flashMode = .auto
            } else if self.photos.supportedFlashModes.contains(.off) { settings.flashMode = .off }
            guard let device = self.input?.device, let size = self.captureSizes(device).last(where: { self.mp($0) == file.megapixels }) else { self.finish("镜头能力已变化，请重新选择分辨率"); return }
            settings.maxPhotoDimensions = size
            let exposureSeconds = CMTimeGetSeconds(device.exposureDuration)
            let lowLight = exposureSeconds.isFinite && exposureSeconds >= 1.0/35 && device.iso >= 400
            if file.night || (file.autoNight && lowLight) {
                guard !file.live, file.format != .raw, !flash else { self.finish("低光拍摄不支持实况、RAW 或闪光灯"); return }
                settings.photoQualityPrioritization = self.photos.maxPhotoQualityPrioritization
                self.nightFrames.removeAll(); self.nightAttempts = 1
                self.nightTemplate = AVCapturePhotoSettings(from: settings)
            }
            if file.live {
                guard file.format == .heif, file.megapixels == 12, !self.usingDedicatedWide, self.photos.isLivePhotoCaptureEnabled, !self.photos.isLivePhotoCaptureSuspended, self.shot.ev == 0, self.shot.aspect == "4:3" else { self.finish("当前配置无法拍摄所选分辨率的 HEIF 实况。"); return }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
                self.liveError = nil; self.liveURL = url; settings.livePhotoMovieFileURL = url
            }
            self.orientPhotoForShutter()
            self.startExposure(settings)
        }
    }
    private func startExposure(_ settings: AVCapturePhotoSettings) {
        shotID = settings.uniqueID
        processedPhoto = nil
        processingError = nil
        photos.capturePhoto(with: settings, delegate: self)
    }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let id = photo.resolvedSettings.uniqueID, data = photo.fileDataRepresentation()
        capture.async {
            guard self.shotID == id else { return }
            self.processedPhoto = data
            self.processingError = error
        }
    }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime, resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        capture.async {
            guard self.shotID == resolvedSettings.uniqueID else { return }
            self.liveError = error
        }
    }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        capture.async {
            guard self.shotID == resolvedSettings.uniqueID else { return }
            self.shotID = nil
            let data = self.processedPhoto, failure = error ?? self.processingError
            self.processedPhoto = nil; self.processingError = nil
            if let template = self.nightTemplate {
                if failure == nil, let data { self.nightFrames.append(data) }
                if failure == nil && self.nightAttempts < 3 && self.active && self.session.isRunning && !self.session.isInterrupted {
                    self.nightAttempts += 1
                    self.startExposure(AVCapturePhotoSettings(from: template))
                    return
                }
                let frames = self.nightFrames
                self.nightTemplate = nil; self.nightFrames.removeAll()
                self.stopSessionIfHidden()
                guard let first = frames.first else { self.finish("夜景采集失败，请重试"); return }
                self.process(first, recipe: self.shot, file: self.shotFile, additional: Array(frames.dropFirst()))
                return
            }
            self.stopSessionIfHidden()
            let movie = self.liveURL; self.liveURL = nil
            if failure == nil, self.shotFile.megapixels == 48, self.mp(resolvedSettings.photoDimensions) != 48 {
                self.report("系统以 \(self.mp(resolvedSettings.photoDimensions)) MP 完成本次拍摄。")
            }
            guard failure == nil, let data else {
                if let movie { try? FileManager.default.removeItem(at: movie) }
                self.finish(failure?.localizedDescription ?? "未收到照片数据"); return
            }
            if let movie {
                guard self.liveError == nil, let source = CGImageSourceCreateWithData(data as CFData,nil),
                      let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
                      type.conforms(to:.heif) || type.conforms(to:.heic),
                      (try? movie.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0 > 0 else {
                    try? FileManager.default.removeItem(at: movie)
                    self.report("实况视频未完成，将尝试保留静态照片。")
                    self.process(data,recipe:self.shot,file:self.shotFile)
                    return
                }
                let recipe = self.shot
                if recipe.look == .original || recipe.strength == 0 {
                    self.save(data, suffix:"heic", thumbnail:nil, movie:movie)
                } else {
                    self.renderLive(data,movie:movie,recipe:recipe)
                }
            } else if self.shotFile.format == .raw {
                self.saveRAW(data,recipe:self.shot)
            } else { self.process(data, recipe:self.shot, file:self.shotFile) }
        }
    }
    func importPhoto(_ data: Data, recipe: Recipe, file: FileSettings) {
        guard !busy, saveIssue == nil else { return }; busy = true; process(data, recipe:recipe, file:file)
    }
    func editorPreview(_ data: Data, recipe: Recipe) async -> UIImage? {
        await withCheckedContinuation { continuation in processing.async { autoreleasepool {
            guard let source = CIImage(data:data,options:[.applyOrientationProperty:true]) else { continuation.resume(returning:nil); return }
            let ratio = min(1,1000/max(source.extent.width,source.extent.height))
            guard let image = try? self.stillRenderer.image(source.transformed(by:CGAffineTransform(scaleX:ratio,y:ratio)),recipe), let cg = self.stillRenderer.context.createCGImage(image,from:image.extent) else { continuation.resume(returning:nil); return }
            continuation.resume(returning:UIImage(cgImage:cg))
        } } }
    }
    private func fuseNight(_ reference: CIImage, additional: [Data]) -> CIImage {
        let bounds = reference.extent, scale = min(1, 768 / max(bounds.width,bounds.height))
        let shrink = CGAffineTransform(scaleX:scale,y:scale)
        let target = reference.transformed(by:shrink)
        var result = reference, accepted = 1
        for data in additional {
            guard let frame = CIImage(data:data, options:[.applyOrientationProperty:true]), frame.extent == bounds else { continue }
            let request = VNTranslationalImageRegistrationRequest(targetedCIImage:frame.transformed(by:shrink), options:[:])
            do { try VNImageRequestHandler(ciImage:target, options:[:]).perform([request]) } catch { continue }
            guard let observation = request.results?.first as? VNImageTranslationAlignmentObservation else { continue }
            let shift = observation.alignmentTransform, dx = shift.tx/scale, dy = shift.ty/scale
            guard abs(dx)<bounds.width*0.04, abs(dy)<bounds.height*0.04 else { continue }
            let moved = frame.transformed(by:CGAffineTransform(translationX:dx,y:dy)).composited(over:reference).cropped(to:bounds)
            let difference = moved.applyingFilter("CIDifferenceBlendMode",parameters:[kCIInputBackgroundImageKey:reference])
            let weight = CGFloat(1)/CGFloat(accepted+1), slope = -8*weight
            let coefficients = CIVector(x:slope*0.25,y:slope*0.5,z:slope*0.25,w:0)
            let mask = difference.applyingFilter("CIColorMatrix",parameters:["inputRVector":coefficients,"inputGVector":coefficients,"inputBVector":coefficients,"inputBiasVector":CIVector(x:weight,y:weight,z:weight,w:0)]).applyingFilter("CIColorClamp")
            result = moved.applyingFilter("CIBlendWithMask",parameters:[kCIInputBackgroundImageKey:result,kCIInputMaskImageKey:mask]).cropped(to:bounds); accepted += 1
        }
        return result
    }
    private func process(_ data: Data, recipe: Recipe, file: FileSettings, additional: [Data] = []) { processing.async { autoreleasepool {
        guard let source = CIImage(data: data, options: [.applyOrientationProperty: true]) else { self.finish("系统不能解码此照片。"); return }
        if additional.isEmpty, !file.night, recipe.ev == 0, recipe.look == .original || recipe.strength == 0 {
            let w = source.extent.width, h = source.extent.height
            let nativeFrame = recipe.aspect == "原始" || (recipe.aspect == "4:3" && abs(max(w,h)*3-min(w,h)*4) <= 4)
            if nativeFrame, let ref = CGImageSourceCreateWithData(data as CFData,nil),
               let identifier = CGImageSourceGetType(ref), let type = UTType(identifier as String),
               (file.format == .jpeg && type.conforms(to:.jpeg)) || (file.format == .heif && (type.conforms(to:.heic) || type.conforms(to:.heif))) {
                self.save(data,suffix:file.format == .jpeg ? "jpg" : "heic",thumbnail:nil)
                return
            }
        }
        do {
            let merged = additional.isEmpty ? source : self.fuseNight(source, additional:additional)
            let image = try self.stillRenderer.image(merged, recipe)
            let options: [CIImageRepresentationOption: Any] = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): file.quality]
            let heif = file.format == .heif
            let encoded = heif ? self.stillRenderer.context.heifRepresentation(of: image, format: .RGBA8, colorSpace: self.stillRenderer.space, options: options) : self.stillRenderer.context.jpegRepresentation(of: image, colorSpace: self.stillRenderer.space, options: options)
            guard let encoded else { self.finish("无法生成所选格式"); return }
            self.save(encoded, suffix: heif ? "heic" : "jpg", thumbnail: UIImage(data: encoded)?.preparingThumbnail(of: CGSize(width: 480,height: 640)))
        } catch { self.finish(error.localizedDescription) }
    } } }
    private func renderLive(_ data: Data, movie: URL, recipe: Recipe) {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        Task {
            defer { try? FileManager.default.removeItem(at:work) }
            do {
                try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true)
                var frameRecipe = recipe; frameRecipe.aspect = "原始"
                let still = work.appendingPathComponent("key.heic")
                let rendered = try await Task.detached {
                    try LiveRender.still(data, recipe:frameRecipe, destination:still)
                }.value
                let pair = try await LiveRender.movie(movie,recipe:frameRecipe,work:work)
                try await LiveRender.validate(still:still,movie:pair)
                // The capture queue takes ownership; the intermediate folder can now be removed.
                let finished = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
                try FileManager.default.moveItem(at:pair,to:finished)
                save(rendered,suffix:"heic",thumbnail:nil,movie:finished)
                try? FileManager.default.removeItem(at:movie)
            } catch {
                capture.async {
                    self.pending = PendingPhoto(data:data,suffix:"heic",movie:movie,thumbnail:nil,id:UUID())
                    self.persistPending()
                    let durable = FileManager.default.fileExists(atPath:self.pendingFolder.path)
                    DispatchQueue.main.async {
                        self.saveIssue = "滤镜实况未能生成。点“重试保存”将保存原始实况。" + (durable ? "" : " 当前仅在内存保留，请勿退出应用。")
                    }
                    self.finish(nil)
                }
            }
        }
    }
    private func saveRAW(_ data: Data, recipe: Recipe) {
        guard recipe.look != .original, recipe.strength > 0 else { save(data,suffix:"dng",thumbnail:nil); return }
        processing.async { autoreleasepool {
            do {
                guard let source = CIImage(data:data,options:[.applyOrientationProperty:true]) else { throw CocoaError(.fileReadCorruptFile) }
                let image = try self.stillRenderer.image(source,recipe)
                guard let heif = self.stillRenderer.context.heifRepresentation(of:image,format:.RGBA8,colorSpace:self.stillRenderer.space,options:[:]) else { throw CocoaError(.fileWriteUnknown) }
                self.save(heif,suffix:"heic",thumbnail:nil,alternateRAW:data)
            } catch {
                self.report("滤镜显示图生成失败，将保留 DNG 原片。")
                self.save(data,suffix:"dng",thumbnail:nil)
            }
        } }
    }
    private func save(_ data: Data, suffix: String, thumbnail: UIImage?, movie: URL? = nil, alternateRAW: Data? = nil) {
        capture.async {
            self.pending = PendingPhoto(data:data, suffix:suffix, movie:movie, thumbnail:thumbnail, id:UUID(),alternateRAW:alternateRAW)
            self.persistPending()
            self.writePending()
        }
    }
    // Publish a complete directory so a partial Live pair is never offered for recovery.
    private func persistPending() {
        guard var photo = pending else { return }
        let fm = FileManager.default, destination = pendingFolder
        let staging = destination.deletingLastPathComponent().appendingPathComponent("Capture-" + photo.id.uuidString)
        do {
            try fm.createDirectory(at:staging, withIntermediateDirectories:true)
            try photo.data.write(to:staging.appendingPathComponent("still." + photo.suffix))
            try photo.id.uuidString.write(to:staging.appendingPathComponent("id"), atomically:true, encoding:.utf8)
            if let raw = photo.alternateRAW { try raw.write(to:staging.appendingPathComponent("alternate.dng")) }
            if let movie = photo.movie { try fm.copyItem(at:movie, to:staging.appendingPathComponent("pair.mov")) }
            try fm.moveItem(at:staging, to:destination)
            if let movie = photo.movie {
                photo.movie = destination.appendingPathComponent("pair.mov"); pending = photo
                try? fm.removeItem(at:movie)
            }
        } catch {
            try? fm.removeItem(at:staging)
            // Keep the in-memory original and any temporary movie until the user retries.
        }
    }
    private func restorePending() {
        guard !inspectedPending else { return }; inspectedPending = true
        let fm = FileManager.default, folder = pendingFolder
        guard fm.fileExists(atPath:folder.path) else { return }
        do {
            if fm.fileExists(atPath:folder.appendingPathComponent("committed").path) {
                committedPending = true
                try clearPending()
                return
            }
            guard let still = try fm.contentsOfDirectory(at:folder, includingPropertiesForKeys:nil)
                .first(where: { $0.lastPathComponent.hasPrefix("still.") }) else { throw CocoaError(.fileReadCorruptFile) }
            let movie = folder.appendingPathComponent("pair.mov")
            let rawURL = folder.appendingPathComponent("alternate.dng")
            let raw = fm.fileExists(atPath:rawURL.path) ? try Data(contentsOf:rawURL,options:.mappedIfSafe) : nil
            pending = PendingPhoto(data:try Data(contentsOf:still, options:.mappedIfSafe), suffix:still.pathExtension,
                                   movie:fm.fileExists(atPath:movie.path) ? movie : nil, thumbnail:nil, id:(try? String(contentsOf:folder.appendingPathComponent("id"),encoding:.utf8)).flatMap(UUID.init(uuidString:)) ?? UUID(),alternateRAW:raw)
            DispatchQueue.main.async { self.saveIssue = "上次拍摄的照片尚待确认，请先在相册核对。" }
        } catch { DispatchQueue.main.async { self.saveIssue = "无法读取待保存照片。请重试或放弃此项。" } }
    }
    func retrySave() {
        capture.async {
            guard !self.saveInProgress else { return }
            if self.committedPending {
                do { try self.clearPending(); DispatchQueue.main.async { self.saveIssue = nil } }
                catch { self.report("清理缓存失败：" + error.localizedDescription) }
                return
            }
            if self.pending == nil { self.inspectedPending = false; self.restorePending() }
            guard self.pending != nil else { return }
            DispatchQueue.main.async { self.busy = true }
            self.writePending()
        }
    }
    func discardPending() { capture.async {
        guard !self.saveInProgress else { return }
        do { try self.clearPending(); DispatchQueue.main.async { self.saveIssue = nil } }
        catch { self.report(error.localizedDescription) }
    } }
    private func clearPending() throws {
        let fm = FileManager.default
        if let movie = pending?.movie, movie.deletingLastPathComponent().standardizedFileURL != pendingFolder.standardizedFileURL,
           fm.fileExists(atPath:movie.path) { try fm.removeItem(at:movie) }
        if fm.fileExists(atPath:pendingFolder.path) { try fm.removeItem(at:pendingFolder) }
        pending = nil; committedPending = false
    }
    private func writePending() {
        guard !saveInProgress, let photo = pending else { return }
        saveInProgress = true
        PHPhotoLibrary.requestAuthorization(for:.addOnly) { status in
            guard status == .authorized || status == .limited else {
                self.saveFailed("请在系统设置中允许添加照片，然后重试。"); return
            }
            self.importPending(photo, originalOnly:false)
        }
    }
    private func importPending(_ photo: PendingPhoto, originalOnly: Bool) {
            let rawOnly = originalOnly || photo.suffix == "dng"
            let primary = originalOnly ? (photo.alternateRAW ?? photo.data) : photo.data
            let ext = rawOnly ? "dng" : photo.suffix
            let rawType = AVFileType.dng.rawValue
            let folder = pendingFolder
            let persisted = (try? String(contentsOf:folder.appendingPathComponent("id"),encoding:.utf8)) == photo.id.uuidString
            func attach(_ request:PHAssetCreationRequest, _ resource:PHAssetResourceType, _ data:Data, _ filename:String, _ suffix:String, _ type:String?) {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = "FL-" + photo.id.uuidString + "." + suffix
                options.uniformTypeIdentifier = type
                let url = folder.appendingPathComponent(filename)
                if persisted && FileManager.default.fileExists(atPath:url.path) {
                    request.addResource(with:resource,fileURL:url,options:options)
                } else { request.addResource(with:resource,data:data,options:options) }
            }
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                attach(request,.photo,primary,originalOnly ? "alternate.dng" : "still."+ext,ext,rawOnly ? rawType : (ext == "heic" ? AVFileType.heic.rawValue : nil))
                if !originalOnly, let raw = photo.alternateRAW {
                    attach(request,.alternatePhoto,raw,"alternate.dng","dng",rawType)
                }
                if let movie = photo.movie { request.addResource(with:.pairedVideo, fileURL:movie, options:nil) }
            }) { ok, error in
                guard ok else {
                    if !originalOnly, photo.alternateRAW != nil {
                        self.importPending(photo,originalOnly:true)
                    } else {
                        let details = error.map { e in let ns = e as NSError; return "\(ns.localizedDescription)（\(ns.domain) \(ns.code)）" }
                        self.saveFailed(details ?? "系统相册暂时无法写入。")
                    }
                    return
                }
                self.capture.async {
                    self.saveInProgress = false
                    self.committedPending = true
                    _ = FileManager.default.createFile(atPath:self.pendingFolder.appendingPathComponent("committed").path,contents:Data())
                    let cleanupIssue: String?
                    do { try self.clearPending(); cleanupIssue = nil }
                    catch { cleanupIssue = "照片已保存。点重试清理本地缓存。" }
                    let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                        kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:160]
                    let thumb = CGImageSourceCreateWithData(primary as CFData,nil).flatMap {
                        CGImageSourceCreateThumbnailAtIndex($0,0,options as CFDictionary)
                    }.map { UIImage(cgImage:$0) } ?? photo.thumbnail
                    let jpeg = thumb?.jpegData(compressionQuality:0.8)?.base64EncodedString()
                    DispatchQueue.main.async {
                        self.still = thumb; self.latestThumbJPEG = jpeg
                        self.lastSavedID = photo.id.uuidString; self.saveIssue = cleanupIssue
                    }
                    self.finish(originalOnly ? "相册已保存 DNG 原片，滤镜显示图未能一并写入。" : nil)
                }
            }
    }
    private func saveFailed(_ reason: String) {
        capture.async {
            self.saveInProgress = false
            let durable = FileManager.default.fileExists(atPath:self.pendingFolder.path)
            DispatchQueue.main.async { self.saveIssue = reason + (durable ? "" : " 当前仅在内存保留，请勿退出应用。") }
            self.finish(nil)
        }
    }
    private func finish(_ error: String?) {
        capture.async {
            self.captureInFlight = false
            DispatchQueue.main.async { self.busy = false; if let error { self.message = error } }
        }
    }
}
