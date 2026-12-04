//
//  TsDemuxer.swift
//  swift-srt
//
//  Demultiplexes an MPEG-TS byte stream into elementary stream access units.
//
//  SRT carries MPEG-TS, so this is the first stage of turning received bytes
//  back into something a decoder can play.
//

import Foundation

/// Stream types carried in a PMT that this package demultiplexes. Video is
/// presented; audio is handed over as raw PES payload.
public enum ElementaryStreamType: UInt8, Sendable {
    case h264 = 0x1B
    case hevc = 0x24
    case adtsAac = 0x0F
    case latmAac = 0x11

    public var isVideo: Bool {
        self == .h264 || self == .hevc
    }

    public var isAudio: Bool {
        self == .adtsAac || self == .latmAac
    }
}

/// One complete PES payload with its presentation timing.
public struct AccessUnit: Sendable {
    public let pid: UInt16
    public let streamType: ElementaryStreamType
    /// Presentation timestamp in 90 kHz ticks, if the PES header carried one.
    /// The first is as sent; later ones carry on past the 33-bit wrap, every
    /// 26.5 hours, instead of starting again at zero.
    public let presentationTimeStamp: Int64?
    /// Decode timestamp in 90 kHz ticks, if the PES header carried one, on
    /// the same timeline.
    public let decodeTimeStamp: Int64?
    public let data: Data
    /// True for the first unit completed on its PID after packets were lost.
    /// The picture it belongs to, or one it refers to, may be damaged.
    public let followsLoss: Bool

    public init(pid: UInt16, streamType: ElementaryStreamType, presentationTimeStamp: Int64?, decodeTimeStamp: Int64?,
                data: Data, followsLoss: Bool = false) {
        self.pid = pid
        self.streamType = streamType
        self.presentationTimeStamp = presentationTimeStamp
        self.decodeTimeStamp = decodeTimeStamp
        self.data = data
        self.followsLoss = followsLoss
    }
}

/// Turns a stream of 188-byte transport packets into access units.
///
/// Feed it whatever arrives, in whatever sized chunks; it buffers across calls
/// and resynchronises on the 0x47 sync byte if the stream is interrupted.
public final class TsDemuxer {

    public static let packetSize = 188
    public static let syncByte: UInt8 = 0x47

    private static let patPid: UInt16 = 0x0000
    private static let nullPid: UInt16 = 0x1FFF

    /// Bytes not yet forming a whole packet, consumed via `cursor` rather than
    /// by removing from the front: appending to the end while removing from the
    /// front makes the backing store walk forward and never release.
    private var buffer = Data()

    /// How far into `buffer` has been consumed.
    private var cursor = 0

    /// Compact once this much has been consumed, amortising the memmove.
    private static let compactionThreshold = 64 * 1024

    /// PID carrying the PMT, learned from the PAT.
    private var pmtPid: UInt16?

    /// Elementary stream PIDs and their types, learned from the PMT.
    private(set) public var streams: [UInt16: ElementaryStreamType] = [:]

    /// Partially assembled PES payloads, keyed by PID.
    private var pending: [UInt16: Data] = [:]

    /// Last continuity counter seen per PID, for discontinuity detection.
    private var continuity: [UInt16: UInt8] = [:]

    /// PIDs that lost packets since their last completed unit.
    private var lossPending: Set<UInt16> = []

    /// The last decode time handed out, on the extended timeline. One for
    /// the whole demuxer, so audio and video stay on the same timeline when
    /// the wrap falls between them.
    private var timeReference: Int64?

    /// The largest PES payload assembled; a longer one is dropped.
    public let maximumUnitSize: Int

    /// Number of packets dropped because the continuity counter jumped.
    private(set) public var discontinuities = 0

    /// Number of units dropped for growing past `maximumUnitSize`.
    private(set) public var oversizedUnits = 0

    /// Number of transport packets consumed.
    private(set) public var packetsProcessed = 0

    /// 8 MB is room for a 4K keyframe; a sender that never starts a new
    /// unit cannot make the receiver hold more than this per PID.
    public init(maximumUnitSize: Int = 8 * 1024 * 1024) {
        self.maximumUnitSize = maximumUnitSize
    }

    /// Feeds bytes in and returns any access units they completed.
    public func append(_ data: Data) -> [AccessUnit] {

        buffer.append(data)

        var units: [AccessUnit] = []

        while let packet = nextPacket() {
            // Borrow the aligned packet in place. No Data/Array allocation for
            // each 188-byte TS packet, including null packets and unknown PIDs.
            let completed = buffer.withUnsafeBytes { raw in
                process(packet: UnsafeRawBufferPointer(rebasing: raw[packet]))
            }
            units.append(contentsOf: completed)
        }

        compact()

        return units
    }

    /// Drops the consumed prefix. Clearing outright when everything has been
    /// consumed keeps the allocation for reuse without letting it grow.
    private func compact() {

        guard cursor > 0 else { return }

        if cursor >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            cursor = 0
        } else if cursor >= Self.compactionThreshold {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + cursor))
            cursor = 0
        }
    }

    /// Flushes any PES payload still being assembled. A unit with a declared
    /// length completes as soon as it has that many bytes; one with length 0,
    /// which is usual for video, only when the next one starts, so the tail
    /// of a stream needs an explicit flush.
    public func flush() -> [AccessUnit] {

        var units: [AccessUnit] = []

        for (pid, payload) in pending {
            if let streamType = streams[pid], let unit = makeAccessUnit(pid: pid, streamType: streamType, pes: payload) {
                units.append(unit)
            }
        }

        pending.removeAll()

        return units
    }

    // MARK: Packet framing

    /// Pulls one aligned 188-byte packet out of the buffer, resynchronising if
    /// the stream does not start on a sync byte.
    private func nextPacket() -> Range<Int>? {

        while buffer.count - cursor >= Self.packetSize {

            let start = buffer.startIndex + cursor

            if buffer[start] == Self.syncByte {
                cursor += Self.packetSize
                packetsProcessed += 1
                return (cursor - Self.packetSize)..<cursor
            }

            /// Lost alignment. Step forward looking for the next sync byte.
            cursor += 1
        }

        return nil
    }

    // MARK: Transport layer

    private func process(packet: UnsafeRawBufferPointer) -> [AccessUnit] {

        let bytes = packet.bindMemory(to: UInt8.self)

        let payloadUnitStart = bytes[1] & 0x40 != 0
        let pid = (UInt16(bytes[1] & 0x1F) << 8) | UInt16(bytes[2])
        let adaptationControl = (bytes[3] & 0x30) >> 4
        let counter = bytes[3] & 0x0F

        guard pid != Self.nullPid else { return [] }

        /// Work out where the payload starts, stepping over any adaptation field.
        var offset = 4

        if adaptationControl == 0b10 || adaptationControl == 0b11 {
            guard offset < bytes.count else { return [] }
            let adaptationLength = Int(bytes[offset])
            offset += 1 + adaptationLength
        }

        /// 0b10 is adaptation only, so there is nothing further to read.
        guard adaptationControl == 0b01 || adaptationControl == 0b11,
              offset < bytes.count else {
            return []
        }

        /// A repeated counter is a duplicate packet; a jump means loss. Only
        /// packets carrying payload increment it.
        if let previous = continuity[pid] {
            let expected = (previous &+ 1) & 0x0F
            if counter == previous {
                return []
            }
            if counter != expected {
                discontinuities += 1
                /// Drop whatever was half assembled: it is now incomplete,
                /// and the next unit on this PID is marked.
                pending[pid] = nil
                lossPending.insert(pid)
            }
        }
        continuity[pid] = counter

        let payload = Data(bytes: bytes.baseAddress!.advanced(by: offset), count: bytes.count - offset)

        if pid == Self.patPid {
            parsePat(payload: payload, payloadUnitStart: payloadUnitStart)
            return []
        }

        if let pmtPid, pid == pmtPid {
            parsePmt(payload: payload, payloadUnitStart: payloadUnitStart)
            return []
        }

        guard let streamType = streams[pid] else { return [] }

        return assemble(pid: pid,
                        streamType: streamType,
                        payload: payload,
                        payloadUnitStart: payloadUnitStart)
    }

    // MARK: Program tables

    /// Strips the pointer field that precedes a section in a packet with PUSI set.
    private func sectionBody(_ payload: Data, payloadUnitStart: Bool) -> Data? {

        guard payloadUnitStart, let pointer = payload.first else { return nil }

        let start = payload.index(payload.startIndex, offsetBy: 1 + Int(pointer), limitedBy: payload.endIndex)

        guard let start, start < payload.endIndex else { return nil }

        return Data(payload[start...])
    }

    private func parsePat(payload: Data, payloadUnitStart: Bool) {

        guard let section = sectionBody(payload, payloadUnitStart: payloadUnitStart) else { return }

        let bytes = [UInt8](section)

        guard bytes.count >= 8, bytes[0] == 0x00 else { return }

        let sectionLength = Int(UInt16(bytes[1] & 0x0F) << 8 | UInt16(bytes[2]))

        /// Entries start after the 8 byte section header and stop before the CRC.
        let entriesStart = 8
        let entriesEnd = min(3 + sectionLength - 4, bytes.count)

        var index = entriesStart

        while index + 4 <= entriesEnd {
            let programNumber = UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])
            let pid = (UInt16(bytes[index + 2] & 0x1F) << 8) | UInt16(bytes[index + 3])

            /// Program 0 is the network PID, not a program map.
            if programNumber != 0 {
                pmtPid = pid
                return
            }

            index += 4
        }
    }

    private func parsePmt(payload: Data, payloadUnitStart: Bool) {

        guard let section = sectionBody(payload, payloadUnitStart: payloadUnitStart) else { return }

        let bytes = [UInt8](section)

        guard bytes.count >= 12, bytes[0] == 0x02 else { return }

        let sectionLength = Int(UInt16(bytes[1] & 0x0F) << 8 | UInt16(bytes[2]))
        let programInfoLength = Int(UInt16(bytes[10] & 0x0F) << 8 | UInt16(bytes[11]))

        var index = 12 + programInfoLength
        let end = min(3 + sectionLength - 4, bytes.count)

        var discovered: [UInt16: ElementaryStreamType] = [:]

        while index + 5 <= end {
            let rawType = bytes[index]
            let pid = (UInt16(bytes[index + 1] & 0x1F) << 8) | UInt16(bytes[index + 2])
            let esInfoLength = Int(UInt16(bytes[index + 3] & 0x0F) << 8 | UInt16(bytes[index + 4]))

            if let streamType = ElementaryStreamType(rawValue: rawType) {
                discovered[pid] = streamType
            }

            index += 5 + esInfoLength
        }

        if !discovered.isEmpty {
            streams = discovered
        }
    }

    // MARK: PES assembly

    /// A unit that declares its length is complete once it has that many
    /// bytes. One that declares 0 runs to the next payload-unit-start, so a
    /// new start emits the previous unit and begins the next. One packet can
    /// do both.
    private func assemble(pid: UInt16,
                          streamType: ElementaryStreamType,
                          payload: Data,
                          payloadUnitStart: Bool) -> [AccessUnit] {

        var completed: [AccessUnit] = []

        if payloadUnitStart {

            if let previous = pending[pid], let unit = makeAccessUnit(pid: pid, streamType: streamType, pes: previous) {
                completed.append(unit)
            }

            pending[pid] = payload

        } else {

            /// Read the count, not the value, so the append below does not
            /// copy the whole unit.
            guard let count = pending[pid]?.count else { return [] }

            guard count + payload.count <= maximumUnitSize else {
                pending[pid] = nil
                oversizedUnits += 1
                return []
            }

            pending[pid]?.append(payload)
        }

        if let pes = pending[pid], let length = Self.declaredLength(of: pes), pes.count >= 6 + length {
            pending[pid] = nil
            /// Whatever follows the declared length is stuffing.
            if let unit = makeAccessUnit(pid: pid, streamType: streamType, pes: pes.prefix(6 + length)) {
                completed.append(unit)
            }
        }

        return completed
    }

    /// PES_packet_length, when the unit starts with a PES header and it is
    /// not 0.
    private static func declaredLength(of pes: Data) -> Int? {
        guard pes.count >= 6 else { return nil }
        let start = pes.startIndex
        guard pes[start] == 0x00, pes[start + 1] == 0x00, pes[start + 2] == 0x01 else { return nil }
        let length = Int(pes[start + 4]) << 8 | Int(pes[start + 5])
        return length == 0 ? nil : length
    }

    /// Parses the PES header off the front and returns the elementary bytes.
    private func makeAccessUnit(pid: UInt16, streamType: ElementaryStreamType, pes: Data) -> AccessUnit? {

        let bytes = [UInt8](pes)

        /// packet_start_code_prefix is 0x000001.
        guard bytes.count >= 9,
              bytes[0] == 0x00, bytes[1] == 0x00, bytes[2] == 0x01 else {
            return nil
        }

        let flags = bytes[7]
        let headerLength = Int(bytes[8])
        let payloadStart = 9 + headerLength

        guard payloadStart <= bytes.count else { return nil }

        /// A timestamp is read only from inside the header that declares it.
        let rawPts = flags & 0x80 != 0 && headerLength >= 5 ? Self.readTimeStamp(bytes, at: 9) : nil
        let rawDts = flags & 0xC0 == 0xC0 && headerLength >= 10 ? Self.readTimeStamp(bytes, at: 14) : nil

        var pts: Int64?
        var dts: Int64?

        /// The decode time is extended from the last one handed out, and the
        /// presentation time from its own unit's decode time, so a B-frame
        /// whose two times straddle the wrap stays consistent.
        if let rawDecode = rawDts ?? rawPts {
            let decode = Self.extend(rawDecode, from: timeReference ?? Int64(rawDecode))
            timeReference = decode
            if rawDts != nil { dts = decode }
            pts = rawPts.map { Self.extend($0, from: decode) }
        }

        return AccessUnit(
            pid: pid,
            streamType: streamType,
            presentationTimeStamp: pts,
            decodeTimeStamp: dts,
            data: Data(bytes[payloadStart...]),
            followsLoss: lossPending.remove(pid) != nil
        )
    }

    /// Places a 33-bit timestamp on the extended timeline: the value nearest
    /// `reference` that it can stand for. Steps of up to 13 hours either way
    /// are taken as they are; the wrap is not a step back of 26.5 hours.
    static func extend(_ raw: UInt64, from reference: Int64) -> Int64 {
        let period: Int64 = 1 << 33
        var delta = (Int64(raw) - reference) % period
        if delta < 0 { delta += period }
        if delta >= period / 2 { delta -= period }
        return reference + delta
    }

    /// A PES timestamp is 33 bits split across five bytes with marker bits between.
    private static func readTimeStamp(_ bytes: [UInt8], at offset: Int) -> UInt64? {

        guard offset + 5 <= bytes.count else { return nil }

        let b0 = UInt64(bytes[offset])
        let b1 = UInt64(bytes[offset + 1])
        let b2 = UInt64(bytes[offset + 2])
        let b3 = UInt64(bytes[offset + 3])
        let b4 = UInt64(bytes[offset + 4])

        return ((b0 & 0x0E) << 29)
             | (b1 << 22)
             | ((b2 & 0xFE) << 14)
             | (b3 << 7)
             | ((b4 & 0xFE) >> 1)
    }
}
