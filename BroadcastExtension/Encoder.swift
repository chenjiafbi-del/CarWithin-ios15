//
//  Encoder.swift
//  DashCastExtension
//
//  H.264 hardware encoder (VideoToolbox). Produces Annex-B access units, converts
//  them to AVCC payloads for the receiver, and emits a ConfigMessage whenever the
//  SPS/PPS change so late joiners can decode from the next keyframe.
//
import Foundation
import VideoToolbox
import CoreMedia

final class VideoEncoder {
    struct Configuration {
        var width: Int32
        var height: Int32
        var fps: Int
        var bitrate: Int

        static let fallback = Configuration(width: 1920, height: 1080, fps: 30, bitrate: 4_000_000)
    }

    var onFrame: ((MediaFrame) -> Void)?
    var onFormat: ((FormatMessage) -> Void)?
    var onConfig: ((ConfigMessage) -> Void)?
    var onError: ((String) -> Void)?
    var onStats: ((Double, Double) -> Void)?

    private var session: VTCompressionSession?
    private var configuration: Configuration = .fallback
    private var sequence: UInt32 = 0
    private var lastConfig: Data?
    private var frameCount = 0
    private var windowStart = Date()
    private var windowBytes = 0
    private var wantKeyframe = false

    deinit { invalidate() }

    func configure(_ configuration: Configuration) throws {
        invalidate()
        self.configuration = configuration
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
                                                width: configuration.width,
                                                height: configuration.height,
                                                codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: nil,
                                                imageBufferAttributes: nil,
                                                compressedDataAllocator: nil,
                                                outputCallback: encoderOutputCallback,
                                                refcon: Unmanaged.passUnretained(self).toOpaque(),
                                                compressionSessionOut: &session)
        guard status == noErr, let session else {
            throw DashCastError.invalidMessage("VTCompressionSessionCreate failed: \(status)")
        }
        self.session = session

        let properties: [String: Any] = [
            kVTCompressionPropertyKey_RealTime as String: true,
            kVTCompressionPropertyKey_AllowFrameReordering as String: false,
            kVTCompressionPropertyKey_ProfileLevel as String: kVTProfileLevel_H264_Main_AutoLevel,
            kVTCompressionPropertyKey_MaxKeyFrameInterval as String: configuration.fps * 2,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration as String: 2,
            kVTCompressionPropertyKey_ExpectedFrameRate as String: configuration.fps,
            kVTCompressionPropertyKey_AverageBitRate as String: configuration.bitrate,
            kVTCompressionPropertyKey_DataRateLimits as String: [configuration.bitrate / 8, 1],
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String: true
        ]
        for (key, value) in properties {
            VTSessionSetProperty(session, key: key as CFString, value: value as CFTypeRef)
        }
        VTCompressionSessionPrepareToEncodeFrames(session)

        onFormat?(FormatMessage(w: Int(configuration.width), h: Int(configuration.height),
                               fps: configuration.fps, bitrate: configuration.bitrate))
        windowStart = Date()
        frameCount = 0
        windowBytes = 0
    }

    func encode(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime, duration: CMTime) {
        guard let session else { return }
        var frameProperties: [String: Any]?
        if wantKeyframe {
            wantKeyframe = false
            frameProperties = [kVTCompressionPropertyKey_ForceKeyFrame as String: true]
        }
        let status = VTCompressionSessionEncodeFrame(session,
                                                    imageBuffer: pixelBuffer,
                                                    presentationTimeStamp: presentationTime,
                                                    duration: duration,
                                                    frameProperties: frameProperties as CFDictionary?,
                                                    sourceFrameRefcon: nil,
                                                    infoFlagsOut: nil)
        if status != noErr {
            onError?("编码失败：\(status)")
        }
    }

    /// Asks for an IDR at the next submitted frame (browser requested a keyframe).
    func forceKeyframe() {
        wantKeyframe = true
    }

    func invalidate() {
        if let session {
            VTCompressionSessionInvalidate(session)
        }
        session = nil
    }

    // MARK: - Output

    fileprivate func handleOutput(_ sampleBuffer: CMSampleBuffer, status: OSStatus) {
        guard status == noErr, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]] else {
            return
        }
        let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let isKeyframe = !notSync

        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
              let pointer else { return }
        let annexB = Data(bytes: pointer, count: length)
        guard let accessUnit = AVCC.lengthPrefixed(annexB: annexB) else { return }

        publishParameterSetsIfNeeded(sampleBuffer)

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let millis = UInt32(truncatingIfNeeded: Int(CMTimeGetSeconds(pts) * 1000))
        var flags: FrameFlags = []
        if isKeyframe { flags.insert(.keyframe) }
        let frame = MediaFrame(kind: .video, flags: flags, seq: sequence, ptsMillis: millis, payload: accessUnit)
        sequence &+= 1
        frameCount += 1
        windowBytes += accessUnit.count
        onFrame?(frame)

        let now = Date()
        let elapsed = now.timeIntervalSince(windowStart)
        if elapsed >= 1.0 {
            onStats?(Double(frameCount) / elapsed, Double(windowBytes) * 8 / 1000 / elapsed)
            windowStart = now
            frameCount = 0
            windowBytes = 0
        }
    }

    private func publishParameterSetsIfNeeded(_ sampleBuffer: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let avcC = VideoEncoder.avcCRecord(from: format) else { return }
        guard avcC != lastConfig else { return }
        lastConfig = avcC
        let sets = AVCC.parameterSets(avcC: avcC) ?? (sps: [], pps: [])
        let sps = AVCC.lengthPrefixed(sets.sps)
        let pps = AVCC.lengthPrefixed(sets.pps)
        onConfig?(ConfigMessage(sps: sps, pps: pps, avcC: avcC))
    }

    static func avcCRecord(from format: CMFormatDescription) -> Data? {
        var count = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
                                                                 parameterSetPointerOut: nil,
                                                                 parameterSetSizeOut: nil,
                                                                 parameterSetCountOut: &count,
                                                                 nalUnitHeaderLengthOut: nil) == noErr,
              count >= 2 else { return nil }
        var sps: [Data] = []
        var pps: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                                                                     parameterSetPointerOut: &pointer,
                                                                     parameterSetSizeOut: &size,
                                                                     parameterSetCountOut: nil,
                                                                     nalUnitHeaderLengthOut: nil) == noErr,
                  let pointer, size > 0 else { continue }
            let data = Data(bytes: pointer, count: size)
            if data.first.map({ $0 & 0x1F == 7 }) == true {
                sps.append(data)
            } else {
                pps.append(data)
            }
        }
        guard !sps.isEmpty, !pps.isEmpty else { return nil }
        return AVCC.avcC(sps: sps, pps: pps)
    }
}

/// C-compatible output callback: `sourceFrameRefCon` carries the encoder instance.
private let encoderOutputCallback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
    guard let refcon, let sampleBuffer else { return }
    let encoder = Unmanaged<VideoEncoder>.fromOpaque(refcon).takeUnretainedValue()
    encoder.handleOutput(sampleBuffer, status: status)
}
