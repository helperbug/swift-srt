import XCTest
@testable import SwiftSrt

/// How a socket ends: the idle rule the router applies, and what the inbox
/// reports when its owner falls behind or has gone.
final class SocketCloseTests: XCTestCase {

    private func route(lastHeard: UInt32) -> SocketRoute {
        let (_, continuation) = AsyncStream<SrtSocketEvent>.makeStream()
        return SocketRoute(peerSocketId: 1, lastHeard: lastHeard, peerInitialSequence: 0, handshakeReply: nil,
                           inbox: SocketInbox(continuation))
    }

    func testIdleSocketsAreTheOnesSilentLongerThanTheTimeout() {
        var confined = ConnectionContext.Confined()
        confined.sockets[10] = route(lastHeard: 1_000_000)
        confined.sockets[11] = route(lastHeard: 5_000_000)

        XCTAssertEqual(confined.idleSockets(now: 5_900_000, timeout: 5_000_000), [], "4.9 s: not yet")
        XCTAssertEqual(confined.idleSockets(now: 6_000_001, timeout: 5_000_000), [10], "past 5 s")
        XCTAssertEqual(Set(confined.idleSockets(now: 11_000_001, timeout: 5_000_000)), [10, 11])
    }

    /// The clock is 32 bits of microseconds and wraps every 71.6 minutes.
    func testIdleRuleAcrossTheClockWrap() {
        var confined = ConnectionContext.Confined()
        confined.sockets[10] = route(lastHeard: UInt32.max - 1_000_000)
        XCTAssertEqual(confined.idleSockets(now: 3_000_000, timeout: 5_000_000), [], "4 s later, across the wrap")
        XCTAssertEqual(confined.idleSockets(now: 4_500_000, timeout: 5_000_000), [10], "5.5 s later")
    }

    /// A full stream lets its oldest event go and says so; a finished one
    /// takes nothing.
    func testInboxCountsWhatItDrops() async {
        let (events, continuation) = AsyncStream<SrtSocketEvent>.makeStream(bufferingPolicy: .bufferingNewest(4))
        let inbox = SocketInbox(continuation)

        let results = (0..<7).map { inbox.yield(.send(Data([UInt8($0)]))) }
        XCTAssertEqual(results, [.queued, .queued, .queued, .queued, .overflowed, .overflowed, .overflowed])
        XCTAssertEqual(inbox.droppedCount, 3)

        inbox.close(.localClose)
        XCTAssertEqual(inbox.yield(.tick), .closed)

        var seen: [SrtSocketEvent] = []
        for await event in events { seen.append(event) }
        let payloads = seen.compactMap { if case .send(let data) = $0 { return data.first } else { return nil } }
        XCTAssertEqual(payloads, [4, 5, 6], "the newest kept; the close took the fourth slot")
        guard case .closed(.localClose) = seen.last else { return XCTFail("the reason is the last event") }
    }

    // MARK: A sequence jump past the whole buffer

    func testJumpToTheLastSlotIsStoredAndOnePastOverflows() {
        var buffer = ReceiveBuffer(initialSequence: 100, capacity: 16, latencyMicroseconds: 0)
        XCTAssertEqual(buffer.insert(packet(100 + 15), arrival: 0), .stored, "capacity - 1 ahead")
        var empty = ReceiveBuffer(initialSequence: 100, capacity: 16, latencyMicroseconds: 0)
        XCTAssertEqual(empty.insert(packet(100 + 16), arrival: 0), .overflow, "capacity ahead")
    }

    /// With nothing held, a packet past the whole buffer is libsrt's point of
    /// no return: the engine gives up on the socket and takes nothing more.
    func testOverflowWithAnEmptyBufferEndsTheSocket() {
        let engine = receiver()
        _ = feed(engine, sequence: 500 + 8192)
        XCTAssertEqual(engine.closeReason, .sequenceDiscrepancy)
        XCTAssertEqual(engine.statistics.buffer.overflowed, 1)

        let later = feed(engine, sequence: 500)
        XCTAssertTrue(later.isEmpty, "nothing more is taken")
        XCTAssertEqual(engine.statistics.buffer.received, 0)
    }

    /// With packets held the far one is dropped and counted, and the socket
    /// carries on.
    func testOverflowWithPacketsHeldIsDropped() {
        let engine = receiver()
        _ = feed(engine, sequence: 501)
        _ = feed(engine, sequence: 500 + 8192)
        XCTAssertNil(engine.closeReason)
        XCTAssertEqual(engine.statistics.buffer.overflowed, 1)
    }

    private func packet(_ sequence: UInt32) -> DataPacketFrame {
        DataPacketFrame(packetSequenceNumber: sequence, packetPosition: 0b11, orderFlag: false, encryptionFlags: 0,
                        retransmittedFlag: false, messageNumber: 1, timestamp: 0, destinationSocketID: 2,
                        payload: Data([0x47]), authenticationTag: Data())
    }

    private func receiver() -> SrtSocketContext {
        let engine = SrtSocketContext(encrypted: false, socketId: 2, peerSocketId: 1, synCookie: 0)
        engine.initialPacketSequenceNumber = 500
        engine.ownInitialSequenceNumber = 100
        engine.activate(now: 0)
        return engine
    }

    private func feed(_ engine: SrtSocketContext, sequence: UInt32) -> [SrtPacket] {
        var sent: [SrtPacket] = []
        engine.handle(event: .packet(SrtPacket(data: packet(sequence).data)), now: 1_000, header: .blank,
                      send: { header, _ in sent.append(header) }) { _ in }
        return sent
    }
}
