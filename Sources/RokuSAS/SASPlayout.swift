import Foundation

/// Decodes one 10 ms frame to 480 interleaved stereo float frames (960 floats).
public protocol SASFrameDecoder: AnyObject {
    func decode(_ payload: [UInt8]) -> [Float]?
    /// Packet loss concealment for one frame.
    func conceal() -> [Float]
    func reset()
}

/// Where decoded audio goes, addressed by absolute output sample index.
public protocol SASOutputSink: AnyObject {
    func write(_ interleaved: ArraySlice<Float>, at position: Int64)
}

/// Jitter ring, TV-driven playout and concealment (LibSAS `ReceiverStreamHandler`,
/// `AudioHandler` and the output state machine). The TV says which sender
/// timestamp belongs at each output sample: `ts = W + syncOffset + delay`.
public final class SASPlayout {
    public struct Entry {
        public var audioNo: UInt32
        public var timestamp: Int64
        public var flags: UInt8
        public var payload: [UInt8]?
        /// Decoded once and kept, because the playout position can move back over it.
        var pcm: [Float]?
    }

    public struct Stats: Equatable {
        public var framesInserted = 0
        public var framesDecoded = 0
        public var framesConcealed = 0
        public var silentFrames = 0
        public var latePackets = 0
        public var staleStreamPackets = 0
        public var streamResets = 0
        public var playoutRestarts = 0
        public var playoutStarts = 0
        public var underruns = 0
        /// Samples made up for audio that never came. Pauses in the programme do not count.
        public var concealedSamples = 0
        /// Every sample written without a packet behind it, pauses included.
        public var fillerSamples = 0
        public var droppedOverflow = 0
        /// Splices made while catching up with a move of the TV's position.
        public var stretchSplices = 0
        /// How alike the two sides of the worst of them were, from 0 to 1.
        public var worstStretchMatch: Float = 1
        /// Moves too large to stretch, made at once.
        public var immediateMoves = 0
    }

    /// One moment of catching up with a move of the TV's position.
    public struct CatchUpPoint: Sendable {
        /// Output time of the audio being written, which is heard a little later.
        public var ms: Int
        /// Distance from the position the TV asked for, positive when playing ahead of it.
        public var differenceMs: Double
        /// The same distance as the controller wants it.
        public var targetMs: Double
        /// Playback speed relative to normal, so 5 is 5 % faster.
        public var speedPercent: Double
    }

    /// A whole correction, from the first move until playout settles.
    public struct CatchUp: Sendable {
        public var startMs = 0
        public var durationMs = 0
        public var moves = 0
        public var maxDifferenceMs = 0.0
        public var maxSpeedPercent = 0.0
        /// Largest change of speed, in percentage points per second.
        public var maxSpeedChangePercent = 0.0
        public var splices = 0
        public var worstMatch: Float = 1
        /// A large move or a new stream cut it short.
        public var isCutShort = false
    }

    public static let ringCapacity = 150
    public static let fillTarget: Int64 = 960
    public static let refillTarget: Int64 = 1344
    /// How far ahead packets that have already arrived are written, to cover
    /// output stalls and late timers. Concealment still waits for the fill target.
    /// Stays below the output ring's 20480 samples with room for a 4096-frame callback.
    public static let readAhead: Int64 = 14400
    /// Crossfade between the old and new timelines when the playout position moves.
    static let spliceLength: Int64 = 960
    /// Moves are made up by playing slightly faster or slower while no more than
    /// this is outstanding. Larger ones, which come with a change of headphones,
    /// happen at once.
    static let slewLimit: Int64 = 12000
    /// Playout strays this far from the controller before a splice brings it back, and
    /// may end this far from the TV's position. 5 ms cannot be seen or heard.
    static let slewTolerance: Int64 = 240
    static let slewShortestStep: Int64 = 120
    /// A splice first waits for a near perfect place, and settles for less as time goes on.
    static let slewBestMatch: Float = 0.97
    static let slewLongestWait: Int64 = 19200
    /// In loud audio even a fair match can be heard, so there the bar drops this much a second.
    static let slewLoudRelaxation: Float = 0.1
    static let slewLoudLevel: Float = 0.03
    /// Most that one splice moves, and the least audio between two of them. Splices
    /// packed together are heard as roughness.
    static let slewLongestStep: Int64 = 1200
    static let slewSpacing: Int64 = 1920
    /// Audio past the crossfade that has to match too, so that no sharp sound is heard twice.
    static let slewLookahead: Int64 = 480
    /// Earlier packets decoded, and discarded, to settle the decoder after a jump.
    static let primingFrames = 3
    /// Matches the 0x4680-sample write ceiling LibSAS applies per pass.
    public static let maxWritePerPass: Int64 = 18048
    /// LibSAS reports its resampler's filter delay of 16 samples in AudioTiming.
    public static let resamplerBaseOffset: Int64 = -1600

    private let decoder: SASFrameDecoder
    public private(set) var stats = Stats()

    public private(set) var currentStreamId: UInt32?
    private var previousStreamId: UInt32?
    private var currentMode: Int?
    private var lastTimestamp: Int64 = -1
    private var lastAudioNo: UInt32 = 0
    public private(set) var ring: [Entry] = []

    public private(set) var syncOffset: Int64?
    public private(set) var rate: Int16 = 0
    /// Target samples to play early, for output and headset latency.
    public var algorithmicDelay: Int64 = 0 {
        didSet {
            if minimumHeadroom <= 0 {
                appliedDelay = algorithmicDelay
            } else if isRunning {
                clampAppliedDelay(using: min(writeCursor, lastRenderPosition + Self.fillTarget))
            }
        }
    }
    /// Minimum ring headroom (in samples) to preserve when clamping
    /// `algorithmicDelay` against the TV's actual packet arrival lead.
    /// Zero disables clamping.
    public var minimumHeadroom: Int64 = 0
    /// Effective early-play samples in use after headroom clamping.
    public private(set) var appliedDelay: Int64 = 0

    public private(set) var isRunning = false
    public private(set) var writeCursor: Int64 = 0
    private var lastRenderPosition: Int64 = 0
    private var target = SASPlayout.fillTarget
    /// Input samples consumed minus output samples written, from the TV's rate.
    private var driftSamples: Double = 0
    private var concealCount = 0
    private var decoderActive = false
    /// The TV sends only sparse markers while the programme is silent.
    private var inSilence = false
    private var lastDecodedTimestamp: Int64?
    /// Sender timestamp minus output position for the last sample written.
    private var timeline: Int64?
    /// How far playout still is from the position the TV asked for.
    private var slew: Int64 = 0
    private var slewController = SlewController()
    private var slewWaitingSince: Int64?
    private var lastSlewSplice: Int64?
    private var catchUp: CatchUp?
    private var catchUpPoints: [CatchUpPoint] = []
    private var finishedCatchUps: [CatchUp] = []
    private var spliceMatch: Float = 0
    private var spliceFrom: Int64 = 0
    private var spliceRemaining: Int64 = 0
    private var consecutiveStarve = 0

    public init(decoder: SASFrameDecoder) {
        self.decoder = decoder
    }

    /// Reported as AudioTiming field 0, in 1/100 sample.
    public var resamplerOffset: Int64 {
        Self.resamplerBaseOffset - Int64((driftSamples * 100).rounded())
    }

    /// The next sender timestamp that will be written.
    public var playTimestamp: Int64? {
        guard let syncOffset, isRunning else { return nil }
        return writeCursor + syncOffset + appliedDelay + slew + Int64(driftSamples.rounded(.down))
    }

    /// Returns false if the packet was dropped or arrived after its playout time.
    @discardableResult
    public func receive(audioNo: UInt32, header: SASAudioHeader, sync: SASSyncEntry?, payload: [UInt8]?) -> Bool {
        if let previousStreamId, header.streamId == previousStreamId, header.streamId != currentStreamId {
            stats.staleStreamPackets += 1
            return false
        }
        let backwards = header.timestamp < lastTimestamp && audioNo > lastAudioNo
        if header.streamId != currentStreamId || header.mode != currentMode || backwards {
            resetStream(streamId: header.streamId, mode: header.mode)
        }
        lastTimestamp = max(lastTimestamp, header.timestamp)
        lastAudioNo = max(lastAudioNo, audioNo)

        if let sync {
            if !sync.isValid {
                if syncOffset != nil {
                    syncOffset = nil
                    isRunning = false
                }
            } else if sync.offset != syncOffset {
                if syncOffset != nil {
                    stats.playoutRestarts += 1
                }
                move(to: sync.offset)
            }
            rate = Int16(clamping: max(-10000, min(10000, Int(sync.rate))))
        }

        if let play = playTimestamp, header.timestamp + Int64(header.frameSamples) <= play {
            stats.latePackets += 1
            return false
        }

        var stored = payload
        if !header.hasAudio || header.isMultiPlane || header.isSilenceMarker || (payload?.isEmpty ?? true) {
            stored = nil
        }
        insert(Entry(audioNo: audioNo, timestamp: header.timestamp, flags: header.flags, payload: stored))
        return true
    }

    private func move(to offset: Int64) {
        let before = (syncOffset ?? 0) + appliedDelay
        let canSlew = syncOffset != nil && isRunning && timeline != nil
        syncOffset = offset
        if canSlew {
            clampAppliedDelay(using: min(writeCursor, lastRenderPosition + Self.fillTarget))
            let distance = before - offset - appliedDelay
            if abs(slew + distance) <= Self.slewLimit {
                slew += distance
                slewController.add(Double(distance))
                if catchUp == nil {
                    catchUp = CatchUp(startMs: Self.milliseconds(writeCursor))
                }
                catchUp?.moves += 1
                recordCatchUp(speedChange: 0, always: true)
                return
            }
        }
        stats.immediateMoves += 1
        endSlew()
        isRunning = false
    }

    /// Points and finished corrections since the last call.
    public func takeCatchUps() -> (points: [CatchUpPoint], finished: [CatchUp]) {
        defer {
            catchUpPoints.removeAll()
            finishedCatchUps.removeAll()
        }
        return (catchUpPoints, finishedCatchUps)
    }

    private static func milliseconds(_ samples: Int64) -> Int {
        Int(samples * 1000 / Int64(SAS.sampleRate))
    }

    private func recordCatchUp(speedChange: Double, always: Bool = false) {
        guard var current = catchUp else { return }
        let ms = Self.milliseconds(writeCursor)
        let difference = Double(slew) * 1000 / Double(SAS.sampleRate)
        let percent = 100 / Double(SAS.sampleRate)
        current.durationMs = ms - current.startMs
        current.maxDifferenceMs = max(current.maxDifferenceMs, abs(difference))
        current.maxSpeedPercent = max(current.maxSpeedPercent, abs(slewController.speed) * percent)
        current.maxSpeedChangePercent = max(current.maxSpeedChangePercent, abs(speedChange) * percent)
        catchUp = current
        let isDone = !slewController.isMoving && abs(slew) < Self.slewTolerance
        let isDue = catchUpPoints.last.map { ms - $0.ms >= 50 } ?? true
        if always || isDone || isDue, catchUpPoints.count < 400 {
            catchUpPoints.append(CatchUpPoint(
                ms: ms, differenceMs: difference, targetMs: slewController.error * 1000 / Double(SAS.sampleRate),
                speedPercent: slewController.speed * percent
            ))
        }
        if isDone {
            finishCatchUp(cutShort: false)
        }
    }

    private func finishCatchUp(cutShort: Bool) {
        guard var current = catchUp else { return }
        current.isCutShort = cutShort
        catchUp = nil
        if finishedCatchUps.count < 20 {
            finishedCatchUps.append(current)
        }
    }

    private func endSlew() {
        finishCatchUp(cutShort: true)
        slew = 0
        slewController = SlewController()
        slewWaitingSince = nil
        lastSlewSplice = nil
    }

    /// Keeps playout with the controller the way podcast players change speed: by leaving
    /// out or repeating a stretch between two places where the waveform matches,
    /// which leaves the pitch alone.
    private func followSlew() {
        guard slew != 0 || slewController.isMoving, spliceRemaining == 0, let play = playTimestamp else { return }
        let debt = slew - Int64(slewController.error.rounded())
        guard abs(debt) >= Self.slewTolerance else {
            slewWaitingSince = nil
            return
        }
        let since = slewWaitingSince ?? writeCursor
        slewWaitingSince = since
        if let lastSlewSplice, writeCursor - lastSlewSplice < Self.spliceLength + Self.slewSpacing { return }
        let longest = min(abs(debt) + Self.slewTolerance, Self.slewLongestStep)
        guard let (step, match, level) = bestStep(from: play, towards: debt > 0 ? -1 : 1, longest: longest) else { return }
        let waited = Float(writeCursor - since)
        let needed = level > Self.slewLoudLevel
            ? Self.slewBestMatch - Self.slewLoudRelaxation * waited / Float(SAS.sampleRate)
            : Self.slewBestMatch * (1 - waited / Float(Self.slewLongestWait))
        guard match >= needed else { return }
        lastSlewSplice = writeCursor
        slew += step
        spliceMatch = min(1, max(0, match))
        slewWaitingSince = nil
        stats.stretchSplices += 1
        stats.worstStretchMatch = min(stats.worstStretchMatch, match)
        if var current = catchUp {
            current.splices += 1
            current.worstMatch = min(current.worstMatch, match)
            catchUp = current
        }
    }

    /// The signed step whose audio is most like what would have played, and how alike they are.
    private func bestStep(from play: Int64, towards direction: Int64, longest: Int64) -> (step: Int64, match: Float, level: Float)? {
        let length = Int(Self.spliceLength + Self.slewLookahead)
        let shortest = Self.slewShortestStep
        guard let old = mono(from: play, count: Int64(length)),
              let new = mono(from: play + (direction > 0 ? shortest : -longest), count: Int64(length) + longest - shortest)
        else { return nil }

        func similarity(_ step: Int64, every stride: Int) -> Float {
            let start = Int(direction > 0 ? step - shortest : longest - step)
            // Quieter than -70 dB counts as silence, where any two places match.
            let floor = Float(length / stride) * 4e-7
            var (product, oldEnergy, newEnergy) = (floor, floor, floor)
            for i in Swift.stride(from: 0, to: length, by: stride) {
                product += old[i] * new[start + i]
                oldEnergy += old[i] * old[i]
                newEnergy += new[start + i] * new[start + i]
            }
            return product / (oldEnergy * newEnergy).squareRoot()
        }

        func best(_ steps: [Int64], every stride: Int) -> (step: Int64, match: Float) {
            steps.map { ($0, similarity($0, every: stride)) }.max { $0.1 < $1.1 }!
        }

        let rough = best(Array(stride(from: shortest, through: longest, by: 4)), every: 4).step
        let fine = best(Array(max(shortest, rough - 3) ... min(longest, rough + 3)), every: 1)
        let level = (old.reduce(0) { $0 + $1 * $1 } / Float(length)).squareRoot() / 2
        return (direction * fine.step, fine.match, level)
    }

    /// The left and right sum for a run of packets, or nil if any is missing.
    private func mono(from ts: Int64, count: Int64) -> [Float]? {
        var out: [Float] = []
        out.reserveCapacity(Int(count))
        while out.count < Int(count) {
            let at = ts + Int64(out.count)
            guard let index = entryIndex(containing: at) else { return nil }
            let pcm = pcmFor(index)
            for i in Int(at - ring[index].timestamp) ..< min(SAS.frameSamples, Int(at - ring[index].timestamp) + Int(count) - out.count) {
                out.append(pcm[i * SAS.channels] + pcm[i * SAS.channels + 1])
            }
        }
        return out
    }

    /// Writes audio ahead of `renderPosition`, the output's current sample index.
    public func fill(renderPosition: Int64, into sink: SASOutputSink) {
        guard syncOffset != nil else { return }
        lastRenderPosition = renderPosition
        if !isRunning {
            isRunning = true
            stats.playoutStarts += 1
            // Audio already written for the old position covers the first frame,
            // so the splice does not race the output.
            let covered = timeline != nil && writeCursor > renderPosition + Int64(SAS.frameSamples) + Self.spliceLength
            writeCursor = renderPosition + (covered ? Int64(SAS.frameSamples) : 0)
            target = Self.fillTarget
            consecutiveStarve = 0
            clampAppliedDelay(using: renderPosition)
        } else {
            let buffered = writeCursor - renderPosition
            if buffered <= Int64(SAS.frameSamples) {
                stats.underruns += 1
                target = Self.refillTarget
                if buffered < 0 {
                    writeCursor = renderPosition
                }
            } else if buffered <= Self.fillTarget {
                target = Self.refillTarget
            } else {
                target = Self.fillTarget
            }
        }
        var written: Int64 = 0
        while writeCursor < renderPosition + target, written < Self.maxWritePerPass {
            let count = writeOne(into: sink)
            written += count
        }
        while writeCursor < renderPosition + Self.readAhead, written < Self.maxWritePerPass,
              let play = playTimestamp, entryIndex(containing: play) != nil {
            written += writeOne(into: sink)
        }
    }

    private func writeOne(into sink: SASOutputSink) -> Int64 {
        followSlew()
        // Playing ahead of the TV's position has used up the packets there are.
        if slew > 0, let play = playTimestamp, lastTimestamp >= 0, play >= lastTimestamp + Int64(SAS.frameSamples) {
            endSlew()
        }
        guard let play = playTimestamp else { return Int64(SAS.frameSamples) }
        let frame = Int64(SAS.frameSamples)
        // The TV's rate moves the timeline a sample at a time, which needs no splice.
        if let timeline, abs(play - writeCursor - timeline) > 4 {
            spliceFrom = timeline
            spliceRemaining = Self.spliceLength
        } else if spliceRemaining == 0 {
            spliceMatch = 0
        }
        timeline = play - writeCursor
        let count: Int64
        if let index = entryIndex(containing: play) {
            let start = Int(play - ring[index].timestamp)
            let pcm = pcmFor(index)
            count = frame - Int64(start)
            write(pcm[(start * SAS.channels)...], into: sink)
            consecutiveStarve = 0
        } else {
            let next = ring.first { $0.timestamp > play }?.timestamp
            if next == nil, minimumHeadroom > 0, lastTimestamp >= 0, play >= lastTimestamp + frame {
                consecutiveStarve += 1
                if consecutiveStarve >= 2 {
                    clampAppliedDelay(using: writeCursor)
                    consecutiveStarve = 0
                }
            } else {
                consecutiveStarve = 0
            }
            count = next.map { min(frame, $0 - play) } ?? frame
            let pcm = concealment()
            write(pcm[0 ..< Int(count) * SAS.channels], into: sink)
            stats.fillerSamples += Int(count)
            stats.concealedSamples += inSilence ? 0 : Int(count)
        }
        writeCursor += count
        let speed = slewController.speed
        slewController.advance(samples: count)
        if count > 0 {
            recordCatchUp(speedChange: (slewController.speed - speed) * Double(SAS.sampleRate) / Double(count))
        }
        driftSamples += Double(count) * (1e7 / (1e7 + Double(rate)) - 1)
        return count
    }

    /// Writes at the cursor, blending in what the old timeline would have played
    /// while a splice is under way.
    private func write(_ new: ArraySlice<Float>, into sink: SASOutputSink) {
        guard spliceRemaining > 0 else {
            sink.write(new, at: writeCursor)
            return
        }
        var pcm = Array(new)
        let frames = min(Int(spliceRemaining), pcm.count / SAS.channels)
        var index: Int?
        for i in 0 ..< frames {
            let ts = writeCursor + Int64(i) + spliceFrom
            if index.map({ ts >= ring[$0].timestamp + Int64(SAS.frameSamples) }) ?? true {
                index = entryIndex(containing: ts)
            }
            let gain = 0.5 + 0.5 * cos(.pi * Float(spliceRemaining - Int64(i)) / Float(Self.spliceLength))
            // Keeps the level steady however alike the two sides are.
            let level = (gain * gain + (1 - gain) * (1 - gain) + 2 * gain * (1 - gain) * spliceMatch).squareRoot()
            for channel in 0 ..< SAS.channels {
                let old = index.flatMap { ring[$0].pcm?[Int(ts - ring[$0].timestamp) * SAS.channels + channel] } ?? 0
                pcm[i * SAS.channels + channel] = pcm[i * SAS.channels + channel] * gain / level + old * (1 - gain) / level
            }
        }
        spliceRemaining -= Int64(frames)
        sink.write(pcm[...], at: writeCursor)
    }

    private func pcmFor(_ index: Int) -> [Float] {
        let entry = ring[index]
        if let pcm = entry.pcm {
            return pcm
        }
        inSilence = entry.payload == nil
        let pcm: [Float]
        if let payload = entry.payload {
            primeDecoder(before: index)
            if let decoded = decoder.decode(payload), decoded.count == SAS.frameSamples * SAS.channels {
                pcm = decoded
                stats.framesDecoded += 1
                concealCount = 0
                decoderActive = true
            } else {
                pcm = concealment()
            }
            lastDecodedTimestamp = entry.timestamp
        } else if decoderActive {
            // A silence marker ends the talk spurt with one faded concealment frame.
            concealCount = 2
            pcm = concealment()
        } else {
            stats.silentFrames += 1
            pcm = Self.silence
        }
        ring[index].pcm = pcm
        return pcm
    }

    /// Each Opus frame builds on the one before it, so a jump first replays the
    /// packets leading up to it.
    private func primeDecoder(before index: Int) {
        let frame = Int64(SAS.frameSamples)
        guard let lastDecodedTimestamp, lastDecodedTimestamp != ring[index].timestamp - frame else { return }
        var first = index
        while first > 0, index - first < Self.primingFrames,
              ring[first - 1].timestamp == ring[first].timestamp - frame, ring[first - 1].payload != nil {
            first -= 1
        }
        for i in first ..< index {
            _ = ring[i].payload.flatMap(decoder.decode)
        }
    }

    private static let silence = [Float](repeating: 0, count: SAS.frameSamples * SAS.channels)

    /// libopus PLC for two frames, a linear fade on the third, then silence.
    private func concealment() -> [Float] {
        guard decoderActive else { return Self.silence }
        concealCount += 1
        stats.framesConcealed += 1
        if concealCount <= 2 {
            return decoder.conceal()
        }
        var pcm = decoder.conceal()
        let n = SAS.frameSamples
        for i in 0 ..< n {
            let gain = 1 - Float(i + 1) / Float(n)
            pcm[2 * i] *= gain
            pcm[2 * i + 1] *= gain
        }
        decoder.reset()
        decoderActive = false
        return pcm
    }

    private func entryIndex(containing ts: Int64) -> Int? {
        var lo = 0
        var hi = ring.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if ring[mid].timestamp <= ts { lo = mid + 1 } else { hi = mid }
        }
        let index = lo - 1
        guard index >= 0, ts < ring[index].timestamp + Int64(SAS.frameSamples) else { return nil }
        return index
    }

    private func insert(_ entry: Entry) {
        var index = ring.count
        while index > 0, ring[index - 1].timestamp > entry.timestamp {
            index -= 1
        }
        ring.insert(entry, at: index)
        stats.framesInserted += 1
        if ring.count > Self.ringCapacity {
            ring.removeFirst(ring.count - Self.ringCapacity)
            stats.droppedOverflow += 1
        }
    }

    private func clampAppliedDelay(using cursor: Int64) {
        guard minimumHeadroom > 0 else {
            appliedDelay = algorithmicDelay
            return
        }
        guard let syncOffset, lastTimestamp >= 0 else {
            appliedDelay = algorithmicDelay
            return
        }
        let basePlay = cursor + syncOffset + Int64(driftSamples.rounded(.down))
        let rawLead = (lastTimestamp + Int64(SAS.frameSamples)) - basePlay
        let maxSafe = max(0, rawLead - minimumHeadroom)
        appliedDelay = min(algorithmicDelay, maxSafe)
    }

    private func resetStream(streamId: UInt32, mode: Int) {
        if currentStreamId != nil {
            stats.streamResets += 1
        }
        if currentStreamId != streamId {
            previousStreamId = currentStreamId
        }
        currentStreamId = streamId
        currentMode = mode
        ring.removeAll()
        lastTimestamp = -1
        lastAudioNo = 0
        syncOffset = nil
        isRunning = false
        driftSamples = 0
        lastDecodedTimestamp = nil
        timeline = nil
        endSlew()
        spliceRemaining = 0
        concealCount = 0
        consecutiveStarve = 0
        inSilence = false
        decoderActive = false
        decoder.reset()
    }
}

/// Decides how fast to play while catching up with moves of the TV's position.
///
/// A feedback loop on the error, the speed and the acceleration, tuned to settle
/// without overshooting. Speed and acceleration both start from zero, so a move
/// ramps in and out, and moves that arrive meanwhile only add to the error. There
/// is no integral term: the error is known exactly, and one would overshoot.
struct SlewController {
    /// Samples still to make up.
    private(set) var error = 0.0
    /// Samples per second, positive towards a larger error.
    private(set) var speed = 0.0
    private var acceleration = 0.0

    /// A 125 ms move is within 5 ms after about 3 seconds.
    private static let stiffness = 2.3
    /// Playback runs at most this much faster or slower.
    static let fastest = 0.1 * Double(SAS.sampleRate)

    var isMoving: Bool { error != 0 || speed != 0 }

    mutating func add(_ distance: Double) {
        error += distance
    }

    mutating func advance(samples: Int64) {
        guard isMoving else { return }
        let dt = Double(samples) / Double(SAS.sampleRate)
        let k = Self.stiffness
        acceleration -= (3 * k * acceleration + 3 * k * k * speed + k * k * k * error) * dt
        let wanted = speed + acceleration * dt
        speed = min(Self.fastest, max(-Self.fastest, wanted))
        if speed != wanted {
            acceleration = 0
        }
        error += speed * dt
        if abs(error) < 1, abs(speed) < 48 {
            self = SlewController()
        }
    }
}
