import Foundation

public struct SASAudioHeader: Equatable {
    /// Media timestamp in 48 kHz samples (48 bits on the wire).
    public var timestamp: Int64
    public var streamId: UInt32
    public var frameUnits: UInt8
    public var flags: UInt8

    public var frameSamples: Int { Int(frameUnits) << 4 }
    public var hasAudio: Bool { flags & 0x01 != 0 }
    /// The mobile receiver drops multi-plane payloads.
    public var isMultiPlane: Bool { flags & 0x02 != 0 }
    public var isSilenceMarker: Bool { flags & 0x04 != 0 }
    /// A change of mode resets the stream, as a stream id change does.
    public var mode: Int {
        isMultiPlane ? (hasAudio ? 2 : 1) : (hasAudio ? 4 : 3)
    }
}

public struct SASSyncEntry: Equatable {
    public static let notSynchronised: Int64 = -(1 << 47)

    /// Sender timestamp minus receiver output sample index.
    public var offset: Int64
    /// Clock-rate correction in 0.1 ppm.
    public var rate: Int16
    public var receiverId: UInt8

    public var isValid: Bool { offset != Self.notSynchronised }
}

public struct SASFecHeader: Equatable {
    public var format: UInt8
    public var offsets: [UInt8]
    /// Newest packet number in the combination.
    public var newest: UInt32
    public var payload: [UInt8]

    public var coefficients: [(packet: UInt32, coefficient: UInt8)] {
        SASFec.coefficients(newest: newest, offsets: offsets, format: format)
    }

    public static func == (lhs: SASFecHeader, rhs: SASFecHeader) -> Bool {
        lhs.format == rhs.format && lhs.offsets == rhs.offsets && lhs.newest == rhs.newest && lhs.payload == rhs.payload
    }
}

/// A TV-to-receiver datagram.
public struct SASDataPacket {
    public enum Path { case direct, group, uncoded }

    public var version: UInt8
    public var linkSeq: UInt32
    public var audioNo: UInt32
    public var ids: [Int]
    public var path: Path
    public var audioHeader: SASAudioHeader?
    public var payload: [UInt8]?
    public var sync: [SASSyncEntry] = []
    public var directFec: SASFecHeader?
    public var groupFec: SASFecHeader?
    /// Length of the FEC-protected prefix, for packets that carry audio.
    public var systematicLength: Int?

    public var fec: SASFecHeader? { directFec ?? groupFec }

    /// `recovered` parses a prefix rebuilt by the FEC decoder: the listed sync and
    /// FEC headers were cut off, so the parse stops cleanly at the end of the bytes.
    public init(_ bytes: [UInt8], recovered: Bool = false) throws {
        guard bytes.count >= 10 else { throw SASParseError.tooShort }
        guard (SAS.minVersion ... SAS.maxVersion).contains(bytes[0]) else {
            throw SASParseError.badVersion(bytes[0])
        }
        var r = SASByteReader(bytes)
        version = try r.u8()
        linkSeq = UInt32(try r.uint(4))
        audioNo = UInt32(try r.uint(4))
        ids = try r.idSet()

        let idSet = Set(ids)
        if idSet.contains(SAS.DataID.directFec) {
            path = .direct
        } else if idSet.contains(SAS.DataID.groupFec) {
            path = .group
        } else {
            path = .uncoded
        }

        var cut: Int?
        for id in ids {
            if recovered, id >= SAS.DataID.syncHeader { break }
            if r.remaining == 0, recovered { break }
            let tlvStart = r.offset
            let length: Int
            if id == SAS.DataID.audioPayload || id == SAS.DataID.sfxPayload {
                guard let l = try? r.uint(2) else { throw SASParseError.truncated(id: id) }
                length = Int(l)
            } else {
                guard let l = try? r.varint() else { throw SASParseError.truncated(id: id) }
                length = l
            }
            guard let body = try? r.take(length) else { throw SASParseError.truncated(id: id) }
            if cut == nil, id == SAS.DataID.syncHeader || id == SAS.DataID.sfxSyncHeader || id == SAS.DataID.directFec {
                cut = tlvStart
            }
            switch id {
            case SAS.DataID.audioHeader:
                audioHeader = try Self.parseAudioHeader(body)
            case SAS.DataID.audioPayload:
                payload = body
            case SAS.DataID.syncHeader:
                sync = try Self.parseSync(body)
            case SAS.DataID.directFec where length > 0:
                guard body.count >= 9 else { throw SASParseError.truncated(id: id) }
                var b = SASByteReader(body)
                let format = try b.u8()
                let offsets = try b.take(4)
                let newest = UInt32(try b.uint(4))
                directFec = SASFecHeader(format: format, offsets: offsets, newest: newest, payload: try b.take(b.remaining))
            case SAS.DataID.groupFec where length > 0:
                guard body.count >= 5 else { throw SASParseError.truncated(id: id) }
                groupFec = SASFecHeader(
                    format: body[0], offsets: Array(body[1 ..< 5]), newest: audioNo, payload: Array(body[5...])
                )
            default:
                break
            }
        }

        switch path {
        case .direct:
            if audioHeader != nil || idSet.contains(SAS.DataID.sfxHeader) {
                systematicLength = cut ?? bytes.count
            }
        case .group:
            systematicLength = nil
        case .uncoded:
            systematicLength = bytes.count
        }
    }

    private static func parseAudioHeader(_ body: [UInt8]) throws -> SASAudioHeader {
        guard body.count >= 11, body[10] == 0x1E else { throw SASParseError.badAudioHeader }
        var r = SASByteReader(body)
        let ts = Int64(try r.uint(6))
        let stream = UInt32(try r.uint(4))
        return SASAudioHeader(timestamp: ts, streamId: stream, frameUnits: body[10], flags: body.count > 11 ? body[11] : 0)
    }

    private static func parseSync(_ body: [UInt8]) throws -> [SASSyncEntry] {
        guard body.count <= 53 else { throw SASParseError.badSyncHeader }
        var r = SASByteReader(body)
        var entries: [SASSyncEntry] = []
        for _ in 0 ..< min(body.count / 9, 5) {
            let offset = Int64(int48: try r.uint(6))
            let rate = Int16(bitPattern: UInt16(try r.uint(2)))
            entries.append(SASSyncEntry(offset: offset, rate: rate, receiverId: try r.u8()))
        }
        return entries
    }
}

/// Receiver-to-TV status or keepalive datagram.
public struct SASStatusPacket: Equatable {
    public struct AudioStatus: Equatable {
        public var streamId: UInt32
        public var a: UInt32
        public var b: UInt16
        public var c: UInt16
        public var d: UInt16
    }

    public struct AudioTiming: Equatable {
        /// Resampler correction in 1/100 sample (48 bits on the wire).
        public var resamplerOffset: Int64
        /// Output position when the referenced link packet arrived, or -1.
        public var playoutPositionAtRx: Int64
        public var ageSamples: UInt32
        public var refLinkSeq: UInt32
    }

    public struct FecRetry: Equatable {
        public var base: UInt32
        /// 80 bits, LSB first: bit `i` asks for audio packet `base + i`.
        public var bitmap: [UInt8]

        public var packets: [UInt32] {
            (0 ..< 80).compactMap { i in bitmap[i / 8] >> (i % 8) & 1 == 1 ? base &+ UInt32(i) : nil }
        }
    }

    public var version: UInt8
    public var link: SASAckWindow
    public var audio: SASAckWindow
    public var audioStatus: AudioStatus?
    public var audioTiming: AudioTiming?
    public var fecStatus: [UInt16]?
    public var fecRetry: FecRetry?

    public func serialize() -> [UInt8] {
        var w = SASByteWriter()
        w.u8(version)
        w.u64(link.mask)
        w.u32(link.highest)
        w.u64(audio.mask)
        w.u32(audio.highest)
        var ids: [Int] = []
        if audioStatus != nil { ids.append(SAS.StatusID.audioStatus) }
        if audioTiming != nil { ids.append(SAS.StatusID.audioTiming) }
        if fecStatus != nil { ids.append(SAS.StatusID.fecStatus) }
        if fecRetry != nil { ids.append(SAS.StatusID.fecRetry) }
        w.idSet(ids)
        if let s = audioStatus {
            w.u8(14)
            w.u32(s.streamId)
            w.u32(s.a)
            w.u16(s.b)
            w.u16(s.c)
            w.u16(s.d)
        }
        if let t = audioTiming {
            w.u8(38)
            w.i48(t.resamplerOffset)
            w.i64(t.playoutPositionAtRx)
            w.u64(0)
            w.u64(0)
            w.u32(t.ageSamples)
            w.u32(t.refLinkSeq)
        }
        if let f = fecStatus {
            w.u8(10)
            for i in 0 ..< 5 {
                w.u16(i < f.count ? f[i] : 0)
            }
        }
        if let retry = fecRetry {
            w.u8(14)
            w.u32(retry.base)
            w.append(Array((retry.bitmap + [UInt8](repeating: 0, count: 10)).prefix(10)))
        }
        return w.bytes
    }

    public init(
        version: UInt8, link: SASAckWindow, audio: SASAckWindow, audioStatus: AudioStatus? = nil,
        audioTiming: AudioTiming? = nil, fecStatus: [UInt16]? = nil, fecRetry: FecRetry? = nil
    ) {
        self.version = version
        self.link = link
        self.audio = audio
        self.audioStatus = audioStatus
        self.audioTiming = audioTiming
        self.fecStatus = fecStatus
        self.fecRetry = fecRetry
    }

    public init(_ bytes: [UInt8]) throws {
        var r = SASByteReader(bytes)
        version = try r.u8()
        link = SASAckWindow(mask: try r.uint(8), highest: UInt32(try r.uint(4)))
        audio = SASAckWindow(mask: try r.uint(8), highest: UInt32(try r.uint(4)))
        for id in try r.idSet() {
            let length = Int(try r.u8())
            var b = SASByteReader(try r.take(length))
            switch id {
            case SAS.StatusID.audioStatus:
                audioStatus = AudioStatus(
                    streamId: UInt32(try b.uint(4)), a: UInt32(try b.uint(4)),
                    b: UInt16(try b.uint(2)), c: UInt16(try b.uint(2)), d: UInt16(try b.uint(2))
                )
            case SAS.StatusID.audioTiming:
                let offset = Int64(int48: try b.uint(6))
                let position = Int64(bitPattern: try b.uint(8))
                _ = try b.take(16)
                audioTiming = AudioTiming(
                    resamplerOffset: offset, playoutPositionAtRx: position,
                    ageSamples: UInt32(try b.uint(4)), refLinkSeq: UInt32(try b.uint(4))
                )
            case SAS.StatusID.fecStatus:
                fecStatus = try (0 ..< 5).map { _ in UInt16(try b.uint(2)) }
            case SAS.StatusID.fecRetry:
                fecRetry = FecRetry(base: UInt32(try b.uint(4)), bitmap: try b.take(10))
            default:
                break
            }
        }
        guard r.remaining == 0 else { throw SASParseError.tooShort }
    }
}
