@preconcurrency import AVFoundation
import Foundation
import os

/// Opus decoder at 48 kHz stereo, float output, backed by AudioToolbox's
/// `kAudioFormatOpus` codec.
public final class SASOpusDecoder: SASFrameDecoder {
    private static let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(SAS.sampleRate),
        channels: AVAudioChannelCount(SAS.channels),
        interleaved: true
    )!

    private static let opusFormat: AVAudioFormat = {
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(SAS.sampleRate),
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(SAS.frameSamples),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(SAS.channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        return AVAudioFormat(streamDescription: &description)!
    }()

    private let converter: AVAudioConverter
    private let pcmBuffer: AVAudioPCMBuffer
    private var compressedBuffer: AVAudioCompressedBuffer
    private var pcm = [Float](repeating: 0, count: SAS.frameSamples * SAS.channels)

    public init?() {
        guard let converter = AVAudioConverter(from: Self.opusFormat, to: Self.pcmFormat),
              let pcmBuffer = AVAudioPCMBuffer(
                  pcmFormat: Self.pcmFormat,
                  frameCapacity: AVAudioFrameCount(SAS.frameSamples)
              )
        else {
            return nil
        }
        self.converter = converter
        self.pcmBuffer = pcmBuffer
        compressedBuffer = AVAudioCompressedBuffer(
            format: Self.opusFormat,
            packetCapacity: 1,
            maximumPacketSize: 1500
        )
        // Core Audio withholds Opus's 120-sample (2.5 ms) MDCT overlap on the
        // first decode call. Priming once with an empty PLC packet drains that
        // lead-in so the first real packet returns all 480 frames.
        _ = decodePacket(nil)
    }

    public func decode(_ payload: [UInt8]) -> [Float]? {
        guard !payload.isEmpty else { return nil }
        return decodePacket(payload) ? pcm : nil
    }

    public func conceal() -> [Float] {
        decodePacket(nil) ? pcm : [Float](repeating: 0, count: pcm.count)
    }

    public func reset() {
        converter.reset()
    }

    private func decodePacket(_ payload: [UInt8]?) -> Bool {
        if let payload, payload.count > compressedBuffer.maximumPacketSize {
            compressedBuffer = AVAudioCompressedBuffer(
                format: Self.opusFormat,
                packetCapacity: 1,
                maximumPacketSize: payload.count
            )
        }
        compressedBuffer.packetCount = 1
        if let payload {
            payload.withUnsafeBytes { bytes in
                if let base = bytes.baseAddress {
                    compressedBuffer.data.copyMemory(from: base, byteCount: payload.count)
                }
            }
            compressedBuffer.byteLength = UInt32(payload.count)
            compressedBuffer.packetDescriptions?[0] = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(payload.count)
            )
        } else {
            compressedBuffer.byteLength = 0
            compressedBuffer.packetDescriptions?[0] = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: 0
            )
        }

        pcmBuffer.frameLength = 0
        nonisolated(unsafe) var provided = false
        let input = compressedBuffer
        var error: NSError?
        _ = converter.convert(to: pcmBuffer, error: &error) { _, status in
            if !provided {
                provided = true
                status.pointee = .haveData
                return input
            }
            status.pointee = .noDataNow
            return nil
        }
        guard error == nil,
              Int(pcmBuffer.frameLength) == SAS.frameSamples,
              let channelData = pcmBuffer.floatChannelData
        else {
            return false
        }
        let samples = channelData[0]
        pcm.withUnsafeMutableBufferPointer { dst in
            dst.baseAddress!.update(from: samples, count: dst.count)
        }
        return true
    }
}

/// Smooths the render position over uneven output callbacks. Bluetooth output
/// can pause and then catch up in a burst, and the TV moves its sync offset,
/// which skips audio, once the reported position is about 48 ms off. A shift
/// that lasts longer than `hold` is real and is passed on in one step.
struct SASRenderClock {
    static let hold: Double = 0.5
    /// Errors up to this many samples are averaged away.
    static let tolerance: Double = 960
    private static let slowestGain: Double = 0.02

    private var anchorTicks: UInt64?
    private var anchorPosition: Double = 0
    private var lastTicks: UInt64 = 0
    private var divergedAt: UInt64?
    private var observations: Double = 0
    private let ticksPerSample: Double

    init(ticksPerSecond: Double) {
        ticksPerSample = ticksPerSecond / Double(SAS.sampleRate)
    }

    private func samples(from start: UInt64, to end: UInt64) -> Double {
        end > start ? Double(end - start) / ticksPerSample : 0
    }

    mutating func observe(_ position: Int64, atTicks ticks: UInt64) {
        guard let anchorTicks else {
            restart(at: position, ticks: ticks)
            return
        }
        lastTicks = ticks
        let predicted = anchorPosition + samples(from: anchorTicks, to: ticks)
        let error = Double(position) - predicted
        guard abs(error) > Self.tolerance else {
            observations += 1
            self.anchorTicks = ticks
            anchorPosition = predicted + error * max(Self.slowestGain, 1 / observations)
            divergedAt = nil
            return
        }
        if let divergedAt {
            if samples(from: divergedAt, to: ticks) >= Self.hold * Double(SAS.sampleRate) {
                restart(at: position, ticks: ticks)
            }
        } else {
            divergedAt = ticks
        }
    }

    /// Runs on for at most `hold` after the last callback.
    func position(atTicks ticks: UInt64) -> Int64? {
        guard let anchorTicks else { return nil }
        let sinceAnchor = samples(from: anchorTicks, to: ticks)
        let limit = samples(from: anchorTicks, to: lastTicks) + Self.hold * Double(SAS.sampleRate)
        return Int64((anchorPosition + min(sinceAnchor, limit)).rounded())
    }

    private mutating func restart(at position: Int64, ticks: UInt64) {
        anchorTicks = ticks
        anchorPosition = Double(position)
        lastTicks = ticks
        divergedAt = nil
        observations = 1
    }
}

/// A 20480-frame ring indexed by absolute 48 kHz output sample position
/// (LibSAS `EventDrivenAudioOutput`). The render side zero-fills anything
/// that has not been written.
public final class SASOutputRing: SASOutputSink, @unchecked Sendable {
    public static let capacity = 20480

    /// What the output device was handed, in frames.
    public struct Stats: Equatable, Sendable {
        public var renderedFrames: Int64 = 0
        /// Frames played as silence because nothing had been written for them yet,
        /// counted from the first write on.
        public var unfilledFrames: Int64 = 0
        /// Separate runs of unfilled frames.
        public var gaps = 0
        /// Frames in the last callback.
        public var callbackFrames = 0
    }

    public init() {}

    public var stats: Stats { state.withLock { $0.stats } }

    private struct State {
        var stats = Stats()
        var inGap = false
        var samples = [Float](repeating: 0, count: SASOutputRing.capacity * SAS.channels)
        var writtenEnd: Int64 = 0
        var renderPosition: Int64 = 0
        var lastRenderTicks: UInt64?
        var clock = SASRenderClock(ticksPerSecond: SASOutputRing.ticksPerSecond)
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private static let ticksPerSecond: Double = {
        var info = mach_timebase_info()
        mach_timebase_info(&info)
        return 1e9 * Double(info.denom) / Double(info.numer)
    }()

    public func write(_ interleaved: ArraySlice<Float>, at position: Int64) {
        let frames = interleaved.count / SAS.channels
        state.withLock { s in
            var src = interleaved.startIndex
            for i in 0 ..< frames {
                let slot = Int((position + Int64(i)) % Int64(Self.capacity)) * SAS.channels
                s.samples[slot] = interleaved[src]
                s.samples[slot + 1] = interleaved[src + 1]
                src += 2
            }
            s.writtenEnd = max(s.writtenEnd, position + Int64(frames))
        }
    }

    /// Pulls `frames` frames for the output device and advances the render position.
    public func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, ticks: UInt64) {
        state.withLockUnchecked { s in
            let start = s.renderPosition
            var unfilled: Int64 = 0
            for i in 0 ..< frames {
                let p = start + Int64(i)
                if p < s.writtenEnd, p >= s.writtenEnd - Int64(Self.capacity) {
                    let slot = Int(p % Int64(Self.capacity)) * SAS.channels
                    left[i] = s.samples[slot]
                    right[i] = s.samples[slot + 1]
                } else {
                    left[i] = 0
                    right[i] = 0
                    unfilled += s.writtenEnd > 0 ? 1 : 0
                }
            }
            s.renderPosition = start + Int64(frames)
            s.lastRenderTicks = ticks
            s.clock.observe(s.renderPosition, atTicks: ticks)
            s.stats.callbackFrames = frames
            s.stats.renderedFrames += Int64(frames)
            s.stats.unfilledFrames += unfilled
            if unfilled > 0, !s.inGap {
                s.stats.gaps += 1
            }
            // The ring runs dry at the end of a callback, so only that end says whether the gap goes on.
            s.inGap = s.writtenEnd > 0 && s.renderPosition > s.writtenEnd
        }
    }

    /// Render position extrapolated to `ticks`, at most 1920 samples or one
    /// callback plus a frame past the last callback. A lower cap starves the
    /// 4096-frame callbacks iOS uses while the screen is locked. Nil until the
    /// output has rendered once.
    public func renderPosition(atTicks ticks: UInt64) -> Int64? {
        let (position, last, frames) = state.withLock { ($0.renderPosition, $0.lastRenderTicks, Int64($0.stats.callbackFrames)) }
        guard let last else { return nil }
        let elapsed = ticks > last ? Double(ticks - last) / Self.ticksPerSecond : 0
        let limit = max(1920, frames + Int64(SAS.frameSamples))
        return position + min(limit, Int64(elapsed * Double(SAS.sampleRate)))
    }

    /// The render position with callback jitter smoothed out, for reporting to
    /// the TV. Use `renderPosition(atTicks:)` to decide what still has to be written.
    public func reportedPosition(atTicks ticks: UInt64) -> Int64? {
        state.withLock { $0.clock.position(atTicks: ticks) }
    }

    public func reset() {
        state.withLock { $0 = State() }
    }
}

public protocol SASAudioOutputDevice: AnyObject, Sendable {
    var ring: SASOutputRing { get }
    /// Output path latency in seconds, played early through the algorithmic delay.
    var latency: TimeInterval { get }
    func start() throws
    func stop()
}

/// Pulls from the ring through an `AVAudioSourceNode` at 48 kHz; the engine
/// converts to whatever the device runs at.
public final class SASEngineOutput: SASAudioOutputDevice, @unchecked Sendable {
    public init() {}

    public let ring = SASOutputRing()
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var configurationObserver: NSObjectProtocol?

    public var latency: TimeInterval {
        #if os(macOS)
            engine.outputNode.presentationLatency
        #else
            AVAudioSession.sharedInstance().outputLatency + AVAudioSession.sharedInstance().ioBufferDuration
        #endif
    }

    public func start() throws {
        // On watchOS WatchPrivateListening owns the session and its long-form
        // policy, which setting the category here would drop.
        #if !os(macOS) && !os(watchOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        #endif
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(SAS.sampleRate), channels: AVAudioChannelCount(SAS.channels))!
        let ring = ring
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }
            ring.render(left: left, right: right, frames: Int(frameCount), ticks: mach_absolute_time())
            return noErr
        }
        source = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            try? self?.engine.start()
        }
        try engine.start()
    }

    public func stop() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        engine.stop()
        if let source {
            engine.detach(source)
        }
        source = nil
    }
}
