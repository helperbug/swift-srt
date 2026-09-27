import XCTest
@testable import SwiftSrtMedia

/// Exercises the demuxer against synthetic transport packets, so the expected
/// values are known exactly rather than inferred from a capture.
final class TsDemuxerTests: XCTestCase {

    private let videoPid: UInt16 = 0x0100
    private let audioPid: UInt16 = 0x0101
    private let pmtPid: UInt16 = 0x1000

    /// 2^33: where a PES timestamp wraps.
    private let wrap: UInt64 = 1 << 33

    // MARK: Packet construction helpers

    /// Builds one 188-byte transport packet with the given payload, padding with
    /// an adaptation field when the payload is short.
    private func makePacket(pid: UInt16,
                            payloadUnitStart: Bool,
                            continuityCounter: UInt8,
                            payload: Data) -> Data {

        var packet = Data()
        packet.append(0x47)
        packet.append(UInt8((payloadUnitStart ? 0x40 : 0x00) | UInt8(pid >> 8) & 0x1F))
        packet.append(UInt8(pid & 0xFF))

        let room = TsDemuxer.packetSize - 4
        let stuffing = room - payload.count

        if stuffing > 0 {
            // Adaptation field present, then payload.
            packet.append(0x30 | (continuityCounter & 0x0F))
            packet.append(UInt8(stuffing - 1))
            if stuffing >= 2 {
                packet.append(0x00) // no adaptation flags
                packet.append(contentsOf: repeatElement(UInt8(0xFF), count: stuffing - 2))
            }
        } else {
            packet.append(0x10 | (continuityCounter & 0x0F))
        }

        packet.append(payload)

        XCTAssertEqual(packet.count, TsDemuxer.packetSize, "packet must be exactly 188 bytes")

        return packet
    }

    /// A PAT pointing at one program carried on `pmtPid`.
    private func makePat(continuityCounter: UInt8, edit: (inout Data) -> Void = { _ in }) -> Data {
        var section = Data()
        section.append(0x00)                       // table_id
        section.append(contentsOf: [0xB0, 0x0D])   // section_syntax + length 13
        section.append(contentsOf: [0x00, 0x01])   // transport_stream_id
        section.append(0xC1)                       // version, current
        section.append(0x00)                       // section_number
        section.append(0x00)                       // last_section_number
        section.append(contentsOf: [0x00, 0x01])   // program_number 1
        section.append(UInt8(0xE0 | UInt8(pmtPid >> 8)))
        section.append(UInt8(pmtPid & 0xFF))
        section.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // CRC placeholder

        var payload = Data([0x00]) // pointer_field
        payload.append(section)
        edit(&payload)

        return makePacket(pid: 0x0000, payloadUnitStart: true, continuityCounter: continuityCounter, payload: payload)
    }

    /// A PMT declaring an H.264 stream on `videoPid` and, if asked, AAC on `audioPid`.
    private func makePmt(continuityCounter: UInt8, withAudio: Bool = false, edit: (inout Data) -> Void = { _ in }) -> Data {
        var entries = Data()
        for (type, pid) in [(ElementaryStreamType.h264, videoPid)] + (withAudio ? [(.adtsAac, audioPid)] : []) {
            entries.append(type.rawValue)
            entries.append(UInt8(0xE0 | UInt8(pid >> 8)))
            entries.append(UInt8(pid & 0xFF))
            entries.append(contentsOf: [0xF0, 0x00])   // ES_info_length 0
        }

        var section = Data()
        section.append(0x02)                       // table_id
        let length = 13 + entries.count
        section.append(contentsOf: [0xB0, UInt8(length)])
        section.append(contentsOf: [0x00, 0x01])   // program_number
        section.append(0xC1)
        section.append(0x00)
        section.append(0x00)
        section.append(UInt8(0xE0 | UInt8(videoPid >> 8))) // PCR PID
        section.append(UInt8(videoPid & 0xFF))
        section.append(contentsOf: [0xF0, 0x00])   // program_info_length 0
        section.append(entries)
        section.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // CRC placeholder

        var payload = Data([0x00])
        payload.append(section)
        edit(&payload)

        return makePacket(pid: pmtPid, payloadUnitStart: true, continuityCounter: continuityCounter, payload: payload)
    }

    /// A PES packet carrying `elementary` with an optional PTS and DTS.
    /// PES_packet_length is the true length unless `declaredLength` says
    /// otherwise; 0 means unbounded, as video usually is.
    private func makePes(elementary: Data, pts: UInt64?, dts: UInt64? = nil, declaredLength: Int? = nil) -> Data {
        var pes = Data()
        pes.append(contentsOf: [0x00, 0x00, 0x01]) // start code prefix
        pes.append(0xE0)                           // stream_id: video

        let headerDataLength = pts == nil ? 0 : dts == nil ? 5 : 10
        let packetLength = declaredLength ?? 3 + headerDataLength + elementary.count

        pes.append(UInt8((packetLength >> 8) & 0xFF))
        pes.append(UInt8(packetLength & 0xFF))
        pes.append(0x80)                           // marker bits
        pes.append(pts == nil ? 0x00 : dts == nil ? 0x80 : 0xC0)
        pes.append(UInt8(headerDataLength))

        func timestamp(_ value: UInt64, prefix: UInt8) {
            pes.append(prefix << 4 | UInt8((value >> 29) & 0x0E) | 0x01)
            pes.append(UInt8((value >> 22) & 0xFF))
            pes.append(UInt8(0x01 | ((value >> 14) & 0xFE)))
            pes.append(UInt8((value >> 7) & 0xFF))
            pes.append(UInt8(0x01 | ((value << 1) & 0xFE)))
        }

        if let pts { timestamp(pts, prefix: dts == nil ? 0x2 : 0x3) }
        if pts != nil, let dts { timestamp(dts, prefix: 0x1) }

        pes.append(elementary)

        return pes
    }

    /// Cuts a PES into packets on `pid`, the first with payload-unit-start,
    /// counting continuity per PID across calls.
    private final class Muxer {
        var counters: [UInt16: UInt8] = [:]
        let test: TsDemuxerTests

        init(_ test: TsDemuxerTests) { self.test = test }

        func packets(pid: UInt16, pes: Data) -> [Data] {
            var packets: [Data] = []
            var offset = 0
            while offset < pes.count {
                let take = min(184, pes.count - offset)
                let counter = counters[pid, default: 0]
                counters[pid] = (counter &+ 1) & 0x0F
                packets.append(test.makePacket(pid: pid, payloadUnitStart: offset == 0, continuityCounter: counter,
                                               payload: pes.subdata(in: offset..<(offset + take))))
                offset += take
            }
            return packets
        }
    }

    /// A demuxer that has read the program tables.
    private func makeDemuxer(withAudio: Bool = false, maximumUnitSize: Int = 8 * 1024 * 1024) -> TsDemuxer {
        let demuxer = TsDemuxer(maximumUnitSize: maximumUnitSize)
        _ = demuxer.append(makePat(continuityCounter: 0))
        _ = demuxer.append(makePmt(continuityCounter: 0, withAudio: withAudio))
        return demuxer
    }

    // MARK: Tables and framing

    func testDiscoversStreamsFromProgramTables() throws {
        let demuxer = makeDemuxer(withAudio: true)
        XCTAssertEqual(demuxer.streams[videoPid], .h264)
        XCTAssertEqual(demuxer.streams[audioPid], .adtsAac)
    }

    /// A PES that declares its length is complete as soon as its bytes are
    /// in, and is returned by that append.
    func testExtractsAccessUnitWithTimestamp() throws {
        let demuxer = makeDemuxer()

        let elementary = Data((0..<32).map { UInt8($0) })
        let pes = makePes(elementary: elementary, pts: 900_000)

        let units = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: true, continuityCounter: 0, payload: pes))

        XCTAssertEqual(units.count, 1)
        let unit = try XCTUnwrap(units.first)
        XCTAssertEqual(unit.pid, videoPid)
        XCTAssertEqual(unit.streamType, .h264)
        XCTAssertEqual(unit.presentationTimeStamp, 900_000)
        XCTAssertNil(unit.decodeTimeStamp)
        XCTAssertEqual(unit.data, elementary)
        XCTAssertFalse(unit.followsLoss)
        XCTAssertTrue(demuxer.flush().isEmpty)
    }

    func testReadsPresentationAndDecodeTimes() throws {
        let demuxer = makeDemuxer()
        let pes = makePes(elementary: Data([1, 2, 3]), pts: 906_000, dts: 900_000)
        let unit = try XCTUnwrap(demuxer.append(makePacket(pid: videoPid, payloadUnitStart: true, continuityCounter: 0, payload: pes)).first)
        XCTAssertEqual(unit.presentationTimeStamp, 906_000)
        XCTAssertEqual(unit.decodeTimeStamp, 900_000)
        XCTAssertEqual(unit.data, Data([1, 2, 3]))
    }

    /// A PES payload spanning several transport packets reassembles in
    /// order, and comes out of the append that completes it.
    func testReassemblesAcrossPackets() throws {
        let demuxer = makeDemuxer()

        let elementary = Data((0..<400).map { UInt8($0 % 251) })
        let packets = Muxer(self).packets(pid: videoPid, pes: makePes(elementary: elementary, pts: 450_000))
        XCTAssertEqual(packets.count, 3)

        XCTAssertTrue(demuxer.append(packets[0]).isEmpty)
        XCTAssertTrue(demuxer.append(packets[1]).isEmpty)
        let units = demuxer.append(packets[2])

        XCTAssertEqual(units.count, 1)
        XCTAssertEqual(units.first?.data, elementary, "payload must reassemble byte for byte")
        XCTAssertEqual(units.first?.presentationTimeStamp, 450_000)
        XCTAssertTrue(demuxer.flush().isEmpty)
    }

    /// A PES of length 0 runs to the next start, which returns it.
    func testUnboundedUnitIsEmittedByTheNextStart() throws {
        let demuxer = makeDemuxer()
        let muxer = Muxer(self)

        let first = Data(repeating: 0x11, count: 300)
        for packet in muxer.packets(pid: videoPid, pes: makePes(elementary: first, pts: 3000, declaredLength: 0)) {
            XCTAssertTrue(demuxer.append(packet).isEmpty)
        }
        let units = muxer.packets(pid: videoPid, pes: makePes(elementary: Data([0x22]), pts: 6000, declaredLength: 0))
            .flatMap { demuxer.append($0) }
        XCTAssertEqual(units.map(\.data), [first])

        XCTAssertEqual(demuxer.flush().map(\.data), [Data([0x22])], "the last one waits for flush")
    }

    /// One packet that starts a declared-length unit small enough to fit in
    /// it closes the unbounded one before and completes its own: both come
    /// back from that append.
    func testOnePacketCompletesTwoUnits() throws {
        let demuxer = makeDemuxer()
        let muxer = Muxer(self)

        for packet in muxer.packets(pid: videoPid, pes: makePes(elementary: Data(repeating: 0x11, count: 200), pts: 3000, declaredLength: 0)) {
            _ = demuxer.append(packet)
        }
        let packets = muxer.packets(pid: videoPid, pes: makePes(elementary: Data([0x22, 0x23]), pts: 6000))
        XCTAssertEqual(packets.count, 1)
        let units = demuxer.append(packets[0])
        XCTAssertEqual(units.map(\.presentationTimeStamp), [3000, 6000])
    }

    /// Whatever follows the declared length is stuffing, not payload.
    func testDeclaredLengthTruncatesTrailingBytes() throws {
        let demuxer = makeDemuxer()
        var pes = makePes(elementary: Data([1, 2, 3, 4]), pts: 3000)
        pes.append(contentsOf: [0xFF, 0xFF, 0xFF])
        let units = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: true, continuityCounter: 0, payload: pes))
        XCTAssertEqual(units.map(\.data), [Data([1, 2, 3, 4])])
    }

    /// A unit that grows past the cap is dropped, counted, and nothing is
    /// kept of it; the next start assembles normally.
    func testUnitPastTheSizeCapIsDropped() throws {
        let demuxer = makeDemuxer(maximumUnitSize: 1000)
        let muxer = Muxer(self)

        let units = muxer.packets(pid: videoPid, pes: makePes(elementary: Data(repeating: 0x33, count: 2000), pts: 3000, declaredLength: 0))
            .flatMap { demuxer.append($0) }
        XCTAssertTrue(units.isEmpty)
        XCTAssertEqual(demuxer.oversizedUnits, 1)
        XCTAssertTrue(demuxer.flush().isEmpty)

        let next = muxer.packets(pid: videoPid, pes: makePes(elementary: Data([0x44]), pts: 6000)).flatMap { demuxer.append($0) }
        XCTAssertEqual(next.map(\.data), [Data([0x44])])
    }

    /// A sender that never starts a new unit cannot make the demuxer hold
    /// more than the cap.
    func testEndlessContinuationStaysBounded() throws {
        let demuxer = makeDemuxer(maximumUnitSize: 64 * 1024)
        _ = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: true, continuityCounter: 0,
                                      payload: makePes(elementary: Data(repeating: 1, count: 100), pts: 0, declaredLength: 0)))
        for index in 1..<5_000 {
            let units = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: false, continuityCounter: UInt8(index & 0x0F),
                                                  payload: Data(repeating: 2, count: 184)))
            XCTAssertTrue(units.isEmpty)
        }
        XCTAssertEqual(demuxer.oversizedUnits, 1)
        XCTAssertTrue(demuxer.flush().isEmpty)
    }

    // MARK: Loss

    /// A gap in the continuity counter means loss; the partial unit is unusable.
    func testContinuityGapDropsPartialUnit() throws {
        let demuxer = makeDemuxer()

        let pes = makePes(elementary: Data(repeating: 0xAB, count: 400), pts: 1000)

        _ = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: true, continuityCounter: 0, payload: pes.prefix(184)))
        // Counter jumps from 0 to 5: four packets went missing.
        _ = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: false, continuityCounter: 5, payload: Data(pes.dropFirst(184).prefix(184))))

        XCTAssertEqual(demuxer.discontinuities, 1)
        XCTAssertTrue(demuxer.flush().isEmpty, "a unit with a hole in it must not be emitted")
    }

    /// The first unit completed after a loss says so; the one after it does not.
    func testUnitAfterALossIsMarked() throws {
        let demuxer = makeDemuxer()

        _ = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: true, continuityCounter: 0,
                                      payload: makePes(elementary: Data([1]), pts: 3000)))
        let afterGap = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: true, continuityCounter: 3,
                                                 payload: makePes(elementary: Data([2]), pts: 6000)))
        let next = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: true, continuityCounter: 4,
                                             payload: makePes(elementary: Data([3]), pts: 9000)))
        XCTAssertEqual(afterGap.map(\.followsLoss), [true])
        XCTAssertEqual(next.map(\.followsLoss), [false])
    }

    /// A packet sent twice, same counter, is taken once.
    func testDuplicatePacketIsIgnored() throws {
        let demuxer = makeDemuxer()
        let packets = Muxer(self).packets(pid: videoPid, pes: makePes(elementary: Data(repeating: 7, count: 300), pts: 3000))
        let units = [packets[0], packets[0], packets[1]].flatMap { demuxer.append($0) }
        XCTAssertEqual(units.first?.data, Data(repeating: 7, count: 300))
        XCTAssertEqual(demuxer.discontinuities, 0)
    }

    /// 15 is followed by 0, and an adaptation-only packet carries no counter step.
    func testCounterWrapAndAdaptationOnlyPacketsAreNotLoss() throws {
        let demuxer = makeDemuxer()
        var adaptationOnly = Data([0x47, UInt8(videoPid >> 8), UInt8(videoPid & 0xFF), 0x20 | 15, 183, 0x00])
        adaptationOnly.append(Data(repeating: 0xFF, count: 188 - adaptationOnly.count))

        _ = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: true, continuityCounter: 15,
                                      payload: makePes(elementary: Data([1]), pts: 3000)))
        _ = demuxer.append(adaptationOnly)
        let units = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: true, continuityCounter: 0,
                                              payload: makePes(elementary: Data([2]), pts: 6000)))
        XCTAssertEqual(units.map(\.followsLoss), [false])
        XCTAssertEqual(demuxer.discontinuities, 0)
    }

    // MARK: The 33-bit wrap

    private func times(_ demuxer: TsDemuxer, _ stamps: [(pts: UInt64, dts: UInt64?)], pid: UInt16? = nil,
                       muxer: Muxer? = nil) -> [AccessUnit] {
        let muxer = muxer ?? Muxer(self)
        return stamps.flatMap { stamp in
            muxer.packets(pid: pid ?? videoPid, pes: makePes(elementary: Data([0x09]), pts: stamp.pts, dts: stamp.dts))
                .flatMap { demuxer.append($0) }
        }
    }

    /// a. Presentation times carry on past 2^33 in even steps.
    func testTimesCarryOnPastTheWrap() {
        let units = times(makeDemuxer(), [(wrap - 6000, nil), (wrap - 3000, nil), (0, nil), (3000, nil)])
        let expected: [Int64?] = [Int64(wrap) - 6000, Int64(wrap) - 3000, Int64(wrap), Int64(wrap) + 3000]
        XCTAssertEqual(units.map(\.presentationTimeStamp), expected)
    }

    /// b. B-frames: presentation and decode times straddle the wrap in one
    /// unit, and decode times keep rising.
    func testReorderedFramesAcrossTheWrap() throws {
        let decode: [UInt64] = [wrap - 13_592, wrap - 10_592, wrap - 7_592, wrap - 4_592, wrap - 1_592, 1_408, 4_408]
        let stamps = decode.map { (pts: ($0 + 12_000) % wrap, dts: Optional($0)) }
        let units = times(makeDemuxer(), stamps)

        let dts = units.compactMap(\.decodeTimeStamp)
        XCTAssertEqual(dts.count, decode.count)
        XCTAssertEqual(zip(dts, dts.dropFirst()).filter { $1 - $0 != 3_000 }.count, 0, "decode times rise by 3000")
        let straddling = try XCTUnwrap(units.first { $0.decodeTimeStamp == Int64(wrap) - 7_592 })
        XCTAssertEqual(try XCTUnwrap(straddling.presentationTimeStamp) - Int64(wrap) + 7_592, 12_000)
        XCTAssertEqual(straddling.presentationTimeStamp, Int64(wrap) + 4_408)
    }

    /// c. Audio's first unit just after the wrap lands on video's timeline.
    func testAudioAndVideoShareOneTimeline() throws {
        let demuxer = makeDemuxer(withAudio: true)
        let muxer = Muxer(self)
        let video = times(demuxer, [(wrap - 900, nil)], pid: videoPid, muxer: muxer)
        let audio = times(demuxer, [(900, nil)], pid: audioPid, muxer: muxer)
        let gap = try XCTUnwrap(audio.first?.presentationTimeStamp) - XCTUnwrap(video.first?.presentationTimeStamp)
        XCTAssertEqual(gap, 1_800)
    }

    /// d. A first time just after zero, then one just before the wrap, is a
    /// small step back, not 26.5 hours forward.
    func testSmallStepBackBelowZero() {
        let units = times(makeDemuxer(), [(1_000, nil), (wrap - 500, nil)])
        XCTAssertEqual(units.map(\.presentationTimeStamp), [1_000, -500])
    }

    /// e. A source that restarts a minute back is still a step back.
    func testRestartIsStillAStepBack() {
        let units = times(makeDemuxer(), [(10_000_000, nil), (10_000_000 - 5_400_000, nil)])
        XCTAssertEqual(units.map(\.presentationTimeStamp), [10_000_000, 4_600_000])
    }

    // MARK: Hostile input

    /// The demuxer must recover if it is handed a stream that is not aligned.
    func testResynchronisesOnMisalignedStream() throws {
        let demuxer = TsDemuxer()

        var stream = Data([0x11, 0x22, 0x33]) // junk ahead of the first sync byte
        stream.append(makePat(continuityCounter: 0))
        stream.append(makePmt(continuityCounter: 0))

        _ = demuxer.append(stream)

        XCTAssertEqual(demuxer.streams[videoPid], .h264, "must resync and still read the tables")
    }

    /// Feeding the stream one byte at a time must produce the same result.
    func testHandlesArbitraryChunkBoundaries() throws {
        let demuxer = TsDemuxer()

        var stream = Data()
        stream.append(makePat(continuityCounter: 0))
        stream.append(makePmt(continuityCounter: 0))

        let elementary = Data((0..<100).map { UInt8($0) })
        stream.append(makePacket(pid: videoPid,
                                 payloadUnitStart: true,
                                 continuityCounter: 0,
                                 payload: makePes(elementary: elementary, pts: 90_000)))

        var units: [AccessUnit] = []
        for byte in stream {
            units += demuxer.append(Data([byte]))
        }
        units += demuxer.flush()

        XCTAssertEqual(units.map(\.data), [elementary])
    }

    func testAdaptationFieldLongerThanThePacketIsDropped() {
        let demuxer = makeDemuxer()
        var packet = Data([0x47, 0x40 | UInt8(videoPid >> 8), UInt8(videoPid & 0xFF), 0x30, 255])
        packet.append(Data(repeating: 0, count: 188 - packet.count))
        XCTAssertTrue(demuxer.append(packet).isEmpty)
        XCTAssertTrue(demuxer.flush().isEmpty)
    }

    func testPesHeaderLengthPastTheEndGivesNoUnit() {
        let demuxer = makeDemuxer()
        var pes = makePes(elementary: Data([1, 2]), pts: 3000, declaredLength: 0)
        pes[8] = 255
        _ = demuxer.append(makePacket(pid: videoPid, payloadUnitStart: true, continuityCounter: 0, payload: pes))
        XCTAssertTrue(demuxer.flush().isEmpty)
    }

    /// Lengths in the tables that run past the packet are cut short, not
    /// followed. The payload starts with the pointer field, so a section
    /// byte is one further on.
    func testOversizeTableLengthsDoNotCrash() {
        let demuxer = TsDemuxer()
        _ = demuxer.append(makePat(continuityCounter: 0) { $0[2] |= 0x0F; $0[3] = 0xFF })   // section_length 0xFFF
        _ = demuxer.append(makePat(continuityCounter: 1) { $0[0] = 0xFF })                  // pointer_field past the packet
        XCTAssertNil(demuxer.streams[videoPid])

        let tables = TsDemuxer()
        _ = tables.append(makePat(continuityCounter: 0))
        _ = tables.append(makePmt(continuityCounter: 0) { $0[11] = 0xFF; $0[12] = 0xFF })   // program_info_length 0xFFF
        _ = tables.append(makePmt(continuityCounter: 1) { $0[16] = 0xFF; $0[17] = 0xFF })   // ES_info_length 0xFFF
        _ = tables.append(makePmt(continuityCounter: 2) { $0[2] |= 0x0F; $0[3] = 0xFF })    // section_length 0xFFF
    }

    func testNullPacketsAreIgnored() {
        let demuxer = makeDemuxer()
        let null = makePacket(pid: 0x1FFF, payloadUnitStart: false, continuityCounter: 0, payload: Data(repeating: 0xFF, count: 184))
        XCTAssertTrue(demuxer.append(null).isEmpty)
        XCTAssertEqual(demuxer.discontinuities, 0)
    }

    /// Two thousand packets of noise on the known PIDs, from a fixed seed:
    /// the demuxer takes them and returns.
    func testRandomPacketsDoNotCrash() {
        let demuxer = makeDemuxer(withAudio: true)
        var state: UInt64 = 42
        func next() -> UInt8 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 33)
        }
        let pids: [UInt16] = [0x0000, pmtPid, videoPid, audioPid]
        for _ in 0..<2_000 {
            var packet = Data((0..<188).map { _ in next() })
            let pid = pids[Int(next()) % pids.count]
            packet[0] = 0x47
            packet[1] = packet[1] & 0xE0 | UInt8(pid >> 8)
            packet[2] = UInt8(pid & 0xFF)
            _ = demuxer.append(packet)
        }
        _ = demuxer.flush()
    }
}
