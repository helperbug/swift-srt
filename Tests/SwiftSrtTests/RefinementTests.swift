import XCTest
import Synchronization
import Observation
@testable import SwiftSrt
@testable import SwiftSrtMedia

final class RefinementTests: XCTestCase {
    private final class ObservationFlag: Sendable { let value = Mutex(false) }

    @MainActor
    func testStatisticsTicksDoNotInvalidateStableVideoPresentation() async throws {
        let renderer = SrtVideoRenderer()
        let changed = ObservationFlag()
        withObservationTracking { _ = renderer.state; _ = renderer.videoSize } onChange: {
            changed.value.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(renderer.state, .idle)
        XCTAssertFalse(changed.value.withLock { $0 }, "unchanged video tiles should not be invalidated by statistics ticks")
    }

    func testWireWordsAcceptUnalignedSlicesAndRejectOverflowingOffsets() {
        let bytes = Data([0xff, 0x12, 0x34, 0x56, 0x78, 0x9a])
        let slice = bytes.dropFirst()
        XCTAssertEqual(slice.uint32(at: 0), 0x12345678)
        XCTAssertEqual(slice.uint16(at: 1), 0x3456)
        XCTAssertNil(slice.uint32(at: Int.max))
        XCTAssertNil(slice.uint16(at: Int.max))
        XCTAssertNil(slice.uint32(at: -1))
    }

    func testInboxReservesCloseAndCoalescesTicks() async {
        let (events, continuation) = AsyncStream<SrtSocketEvent>.makeStream()
        let inbox = SocketInbox(continuation, capacity: 1, byteCapacity: 3, maximumMessageSize: 3)
        XCTAssertEqual(inbox.yield(.send(Data([1, 2, 3]))), .queued)
        XCTAssertEqual(inbox.yield(.send(Data([4]))), .overflowed)
        for _ in 0..<100 { inbox.yield(.tick) }
        XCTAssertEqual(inbox.yield(.close), .queued)
        XCTAssertEqual(inbox.yield(.send(Data([5]))), .closed)
        inbox.close(.localClose)
        var ticks = 0, closes = 0, sent = 0
        for await event in events {
            switch event { case .tick: ticks += 1; case .close: closes += 1; case .send: sent += 1; default: break }
        }
        XCTAssertEqual(ticks, 1)
        XCTAssertEqual(closes, 1)
        XCTAssertEqual(sent, 1)
    }

    func testInboxByteBudgetIsReleasedByProcessing() async {
        let (events, continuation) = AsyncStream<SrtSocketEvent>.makeStream()
        let inbox = SocketInbox(continuation, capacity: 4, byteCapacity: 4, maximumMessageSize: 4)
        XCTAssertEqual(inbox.yield(.send(Data(repeating: 1, count: 5))), .overflowed)
        XCTAssertEqual(inbox.yield(.send(Data(repeating: 1, count: 4))), .queued)
        XCTAssertEqual(inbox.yield(.send(Data([2]))), .overflowed)
        var iterator = events.makeAsyncIterator()
        if let event = await iterator.next() { inbox.processed(event) }
        XCTAssertEqual(inbox.yield(.send(Data(repeating: 2, count: 4))), .queued)
        inbox.close(.localClose)
    }

    func testFragmentedMessageCannotCrossSendCapacity() {
        let engine = SrtSocketContext(encrypted: false, socketId: 1, peerSocketId: 2, synCookie: 0)
        engine.payloadSize = 1
        engine.ownInitialSequenceNumber = 100
        engine.activate(now: 0)
        var sent: [SrtPacket] = []
        engine.handle(event: .send(Data(repeating: 1, count: 8193)), now: 0, header: .blank,
                      send: { packet, _ in sent.append(packet) }, deliver: { _ in })
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(engine.statistics.flowWindowDrops, 1)
        engine.handle(event: .send(Data([1])), now: 0, header: .blank,
                      send: { packet, _ in sent.append(packet) }, deliver: { _ in })
        XCTAssertEqual(sent.first?.field1, 100, "rejection consumes no sequence numbers")
    }

    func testKnownZeroPeerWindowRejectsNewData() {
        let engine = SrtSocketContext(encrypted: false, socketId: 1, peerSocketId: 2, synCookie: 0)
        engine.ownInitialSequenceNumber = 100
        engine.activate(now: 0)
        let words: [UInt32] = [100, 1000, 500, 0, 0, 0, 0]
        let body = Data(words.flatMap { $0.bytes })
        let ack = SrtPacket(field1: ControlTypes.acknowledgement.asField, field2: 1, socketID: 1, contents: body)
        engine.handle(event: .packet(ack), now: 1000, header: .blank, send: { _, _ in }, deliver: { _ in })
        var dataPackets = 0
        engine.handle(event: .send(Data([1])), now: 1000, header: .blank,
                      send: { packet, _ in if packet.isData { dataPackets += 1 } }, deliver: { _ in })
        XCTAssertEqual(dataPackets, 0)
        XCTAssertEqual(engine.statistics.flowWindowDrops, 1)
    }

    func testPacingAndAdmissionOptionsRejectInvalidBudgets() {
        var options = SrtOptions()
        options.maximumBandwidth = 0
        XCTAssertThrowsError(try options.validate())
        options.maximumBandwidth = 1_000_000
        options.maximumMessageSize = options.sendQueueBytes + 1
        XCTAssertThrowsError(try options.validate())
        options.maximumMessageSize = 4096
        XCTAssertNoThrow(try options.validate())
        let url = SrtURL(mode: .caller, host: "example.test", port: 9000, options: options)
        XCTAssertEqual(try SrtURL(url.description).options, options)
    }

    func testPacerBoundsBurstsAndSurvivesClockWrap() {
        let start = UInt32.max - 999
        var pacer = PacketPacer(bytesPerSecond: 1_472_000, now: start)
        let payload = Data(repeating: 1, count: 1456)
        for seq in UInt32(0)..<10 {
            pacer.enqueue(SrtPacket(isData: true, field1: seq, timestamp: start, socketID: 2, contents: Data()), body: payload)
        }
        var seen = 0
        pacer.drain(now: start, lifetime: 1_000_000) { _, _ in seen += 1 }
        XCTAssertEqual(seen, 3, "two milliseconds plus one packet of quantization headroom")
        pacer.drain(now: 0, lifetime: 1_000_000) { _, _ in seen += 1 }
        XCTAssertEqual(seen, 4)
        pacer.drain(now: 100_000, lifetime: 1_000_000) { _, _ in seen += 1 }
        XCTAssertEqual(seen, 7, "a stalled owner cannot accumulate a catch-up burst")
    }

    func testPacerMaintainsConfiguredRateAtFractionalPacketIntervals() {
        var pacer = PacketPacer(bytesPerSecond: 850_000, now: 0)
        for sequence in UInt32(0)..<1000 {
            pacer.enqueue(SrtPacket(isData: true, field1: sequence, timestamp: 0, socketID: 2, contents: Data()),
                          body: Data(repeating: 1, count: 1316))
        }
        var bytes = 0
        for now in stride(from: UInt32(0), through: 1_000_000, by: 2_000) {
            pacer.drain(now: now, lifetime: 2_000_000) { _, body in bytes += 16 + body.count }
        }
        XCTAssertGreaterThanOrEqual(bytes, 849_000)
        XCTAssertLessThanOrEqual(bytes, 854_000)
    }

    func testPacerDeduplicatesRepairsAndExpiresBacklog() {
        var pacer = PacketPacer(bytesPerSecond: 1, now: 0, capacity: 2)
        let packet = SrtPacket(isData: true, field1: 1, timestamp: 0, socketID: 2, contents: Data())
        pacer.enqueue(packet, body: Data(repeating: 1, count: 1456))
        pacer.enqueue(packet, body: Data(repeating: 1, count: 1456))
        XCTAssertEqual(pacer.count, 1)
        pacer.drain(now: 200_000, lifetime: 120_000) { _, _ in XCTFail("expired packets must not leave") }
        XCTAssertEqual(pacer.expired, 1)
        XCTAssertEqual(pacer.count, 0)
    }

    func testPacedEngineDoesNotDelayControl() {
        let engine = SrtSocketContext(encrypted: false, socketId: 1, peerSocketId: 2, synCookie: 0)
        engine.maximumBandwidth = 1
        engine.activate(now: 0)
        engine.handle(event: .send(Data(repeating: 1, count: 4000)), now: 0, header: .blank, send: { _, _ in }, deliver: { _ in })
        XCTAssertGreaterThan(engine.statistics.pacingQueued, 0)
        var controls = 0
        engine.handle(event: .tick, now: 1_100_000, header: .blank,
                      send: { packet, _ in if !packet.isData { controls += 1 } }, deliver: { _ in })
        XCTAssertGreaterThan(controls, 0)
        XCTAssertEqual(engine.statistics.pacingQueued, 0)
    }

    private func unit(_ n: UInt8, pid: UInt16 = 256, bytes: Int = 2) -> AccessUnit {
        AccessUnit(pid: pid, streamType: .h264, presentationTimeStamp: Int64(n) * 3000,
                   decodeTimeStamp: nil, data: Data(repeating: n, count: bytes))
    }

    func testLocalOverflowMarksFirstRetainedUnitPerPID() async {
        let stream = AccessUnitStream(capacity: 3, byteCapacity: 6)
        stream.yield(unit(0))
        stream.yield(unit(1, pid: 257))
        stream.yield(unit(2))
        XCTAssertEqual(stream.yield(unit(3, pid: 257)), 1)
        XCTAssertEqual(stream.bufferedBytes, 6)
        stream.finish()
        var seen: [AccessUnit] = []
        for await unit in stream { seen.append(unit) }
        XCTAssertEqual(seen.map { $0.data.first! }, [1, 2, 3])
        XCTAssertEqual(seen.map(\.followsLoss), [false, true, false])
    }

    func testOversizedUnitMarksFutureNotEarlierMedia() async {
        let stream = AccessUnitStream(capacity: 4, byteCapacity: 6)
        stream.yield(unit(0))
        XCTAssertEqual(stream.yield(unit(1, bytes: 7)), 1)
        stream.yield(unit(2))
        stream.finish()
        var losses: [Bool] = []
        for await unit in stream { losses.append(unit.followsLoss) }
        XCTAssertEqual(losses, [false, true])
    }

    func testRewindHardCapEvenWithoutAnotherKeyframe() {
        var rewind = RewindBuffer(capacity: 32)
        func picture(_ frame: Int, key: Bool) -> AccessUnit {
            AccessUnit(pid: 256, streamType: .h264, presentationTimeStamp: Int64(frame) * 3000,
                       decodeTimeStamp: nil, data: Data([0, 0, 1, key ? 0x65 : 0x41] + Array(repeating: 1, count: 12)))
        }
        rewind.append(picture(0, key: true))
        for frame in 1..<100 {
            rewind.append(picture(frame, key: false))
            XCTAssertLessThanOrEqual(rewind.bytes, 32)
        }
        XCTAssertTrue(rewind.isEmpty)
        rewind.append(picture(100, key: true))
        XCTAssertEqual(rewind.count, 1)
        XCTAssertEqual(rewind.generation, 0, "memory pressure does not restart the source timeline")
    }

    @MainActor
    func testMediaInputCanRunWhileMainActorIsBlocked() async throws {
        let renderer = SrtVideoRenderer()
        let input = renderer.input
        let path = try XCTUnwrap(Bundle.module.url(forResource: "clock-ipp", withExtension: "ts", subdirectory: "Fixtures"))
        let demuxer = TsDemuxer()
        let units = demuxer.append(try Data(contentsOf: path)) + demuxer.flush()
        let completed = DispatchSemaphore(value: 0)
        Task.detached {
            for unit in units.prefix(30) { input.render(unit) }
            completed.signal()
        }
        XCTAssertEqual(completed.wait(timeout: .now() + 2), .success)
        XCTAssertGreaterThan(renderer.framesPresented, 0)
        renderer.streamEnded()
    }
}
