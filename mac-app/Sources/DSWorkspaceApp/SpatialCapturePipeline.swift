import CoreGraphics
import CoreMedia
import CoreVideo
import DSWorkspaceCore
import Foundation
import ScreenCaptureKit
import VideoToolbox

/// Captures a macOS display (physical or CGVirtualDisplay) OR an individual macOS window
/// (e.g., a RustDesk remote desktop window) via ScreenCaptureKit, encodes it in real time
/// using Apple Silicon VideoToolbox hardware H.264, and emits Annex-B packets for a 6DoF panel.
final class SpatialCapturePipeline: NSObject, SCStreamOutput, SCStreamDelegate {
    enum Target {
        case display(SCDisplay)
        case window(SCWindow)
    }

    let panelId: UInt8
    let displayName: String
    private(set) var captureWidth: Int
    private(set) var captureHeight: Int
    private(set) var sourceFrame: CGRect

    var onVideoConfig: ((UInt8, Bool, UInt16, UInt16, Data) -> Void)?
    var onVideoFrame: ((UInt8, Bool, Data) -> Void)?
    var onError: ((UInt8, String) -> Void)?

    private var stream: SCStream?
    private var compressionSession: VTCompressionSession?
    private let videoQueue: DispatchQueue
    private let encoderLock = NSLock()
    private var sentConfig = false
    private var lastCSD = Data()
    private var forceNextKeyFrame = true
    private var isStopped = false

    init(panelId: UInt8, displayName: String, width: Int, height: Int, sourceFrame: CGRect) {
        self.panelId = panelId
        self.displayName = displayName
        // Enforce even dimensions <= 1920x1080 for hardware H.264 encoder & low Wi-Fi latency
        let clamped = SpatialCapturePipeline.clampedDimensions(width: width, height: height, maxW: 1920, maxH: 1080)
        self.captureWidth = clamped.0
        self.captureHeight = clamped.1
        self.sourceFrame = sourceFrame
        self.videoQueue = DispatchQueue(label: "dev.dsworkspace.capture.panel\(panelId)", qos: .userInteractive)
        super.init()
    }

    deinit {
        stop()
    }

    static func clampedDimensions(width: Int, height: Int, maxW: Int, maxH: Int) -> (Int, Int) {
        let w = max(320, width)
        let h = max(240, height)
        let scale = min(1.0, min(Double(maxW) / Double(w), Double(maxH) / Double(h)))
        let outW = max(320, Int((Double(w) * scale).rounded()) & ~1)
        let outH = max(240, Int((Double(h) * scale).rounded()) & ~1)
        return (outW, outH)
    }

    func start(target: Target, fps: Int = 60, bitrateMbps: Double = 18.0) async throws {
        stop()
        isStopped = false

        try setupEncoder(width: captureWidth, height: captureHeight, fps: fps, bitrateBps: Int(bitrateMbps * 1_000_000))

        let filter: SCContentFilter
        switch target {
        case .display(let disp):
            filter = SCContentFilter(display: disp, excludingWindows: [])
        case .window(let win):
            filter = SCContentFilter(desktopIndependentWindow: win)
        }

        let cfg = SCStreamConfiguration()
        cfg.width = captureWidth
        cfg.height = captureHeight
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(15, fps)))
        cfg.showsCursor = true
        cfg.queueDepth = 3
        cfg.scalesToFit = true

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try await s.startCapture()
        self.stream = s
    }

    func requestKeyFrame() {
        encoderLock.lock()
        forceNextKeyFrame = true
        sentConfig = false
        encoderLock.unlock()
    }

    func stop() {
        encoderLock.lock()
        isStopped = true
        let s = stream
        stream = nil
        let vt = compressionSession
        compressionSession = nil
        encoderLock.unlock()

        if let s {
            Task { try? await s.stopCapture() }
        }
        if let vt {
            VTCompressionSessionInvalidate(vt)
        }
    }

    // MARK: - VideoToolbox H.264 Realtime Encoder

    private func setupEncoder(width: Int, height: Int, fps: Int, bitrateBps: Int) throws {
        var sessionOut: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOut
        )
        guard status == noErr, let vt = sessionOut else {
            throw NSError(domain: "DSWorkspace.Encoder", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed (\(status))"
            ])
        }

        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        let bytesPerSec = max(400_000, bitrateBps / 8)
        let dataRateLimits: [NSNumber] = [NSNumber(value: Int(Double(bytesPerSec) * 2.5)), NSNumber(value: 1)]
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits as CFArray)

        VTCompressionSessionPrepareToEncodeFrames(vt)

        encoderLock.lock()
        compressionSession = vt
        sentConfig = false
        forceNextKeyFrame = true
        encoderLock.unlock()
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        encoderLock.lock()
        guard !isStopped, let vt = compressionSession else {
            encoderLock.unlock()
            return
        }
        let wantKey = forceNextKeyFrame
        forceNextKeyFrame = false
        encoderLock.unlock()

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let frameProps: CFDictionary? = wantKey
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary)
            : nil

        VTCompressionSessionEncodeFrame(
            vt,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, _, encodedSample in
            guard let self, status == noErr, let encodedSample else { return }
            self.handleEncodedSample(encodedSample)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onError?(self.panelId, error.localizedDescription)
        }
    }

    private func handleEncodedSample(_ sampleBuffer: CMSampleBuffer) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var isKeyFrame = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyFrame = !notSync
        }

        var parameterSets: [Data] = []
        if isKeyFrame, let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var spsPtr: UnsafePointer<UInt8>?
            var spsLen: Int = 0
            var ppsPtr: UnsafePointer<UInt8>?
            var ppsLen: Int = 0
            var count: Int = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmtDesc, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr,
                parameterSetSizeOut: &spsLen, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            ) == noErr, let spsPtr {
                parameterSets.append(Data(bytes: spsPtr, count: spsLen))
            }
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmtDesc, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr,
                parameterSetSizeOut: &ppsLen, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ) == noErr, let ppsPtr {
                parameterSets.append(Data(bytes: ppsPtr, count: ppsLen))
            }

            if !parameterSets.isEmpty {
                let csd = SpatialProtocol.buildAnnexBCSD(parameterSets: parameterSets)
                encoderLock.lock()
                let needSend = !sentConfig || csd != lastCSD
                if needSend {
                    sentConfig = true
                    lastCSD = csd
                }
                encoderLock.unlock()
                if needSend {
                    onVideoConfig?(panelId, false, UInt16(captureWidth), UInt16(captureHeight), csd)
                }
            }
        }

        var totalLen = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
              let dataPtr, totalLen > 0 else {
            return
        }

        let avcc = Data(bytes: dataPtr, count: totalLen)
        let annexB = SpatialProtocol.avccToAnnexB(
            avcc,
            nalLengthFieldSize: 4,
            prefixParameterSets: isKeyFrame ? parameterSets : []
        )
        guard !annexB.isEmpty else { return }
        onVideoFrame?(panelId, isKeyFrame, annexB)
    }
}
