//
//  AudioTap.swift
//  DashCastExtension
//
//  Converts whatever PCM ReplayKit hands us into the protocol's canonical
//  pcm-s16le / 48 kHz / mono stream. Only microphone audio reaches a third-party
//  broadcast extension (iOS does not expose other apps' output to extensions),
//  which is why the UI labels this as "麦克风".
//
import Foundation
import AVFoundation
import CoreMedia
import DashCastCore

final class AudioTap {
    var onFrame: ((MediaFrame) -> Void)?
    var onError: ((String) -> Void)?

    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private let outputFormat: AVAudioFormat
    private var sequence: UInt32 = 0
    private var enabled = false

    init() {
        var description = AudioStreamBasicDescription()
        description.mSampleRate = Double(DashCastProtocol.audioSampleRate)
        description.mFormatID = kAudioFormatLinearPCM
        description.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked
        description.mBitsPerChannel = 16
        description.mChannelsPerFrame = UInt32(DashCastProtocol.audioChannels)
        description.mBytesPerFrame = 2 * UInt32(DashCastProtocol.audioChannels)
        description.mFramesPerPacket = 1
        description.mBytesPerPacket = description.mBytesPerFrame
        outputFormat = AVAudioFormat(streamDescription: &description) ?? AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        guard enabled, let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)
        guard let description, let sourceFormat = AVAudioFormat(streamDescription: description) else { return }
        if converter == nil || inputFormat != sourceFormat {
            converter = AVAudioConverter(from: sourceFormat, to: outputFormat)
            inputFormat = sourceFormat
            converter?.primeMethod = .none
        }
        guard let converter else { return }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frames) else { return }
        input.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0,
                                                           frameCount: Int32(frames),
                                                           into: input.mutableAudioBufferList) == noErr else { return }
        let ratio = outputFormat.sampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(frames) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }

        var delivered = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if delivered {
                status.pointee = .noDataNow
                return nil
            }
            delivered = true
            status.pointee = .haveData
            return input
        }
        if let error {
            onError?("音频重采样失败：\(error.localizedDescription)")
            return
        }
        guard output.frameLength > 0, let channel = output.int16ChannelData?[0] else { return }
        let byteCount = Int(output.frameLength) * MemoryLayout<Int16>.size
        let payload = Data(bytes: channel, count: byteCount)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let millis = UInt32(truncatingIfNeeded: Int(CMTimeGetSeconds(pts) * 1000))
        onFrame?(MediaFrame(kind: .audio, seq: sequence, ptsMillis: millis, payload: payload))
        sequence &+= 1
    }

    func reset() {
        converter = nil
        inputFormat = nil
        sequence = 0
    }
}