import XCTest
@testable import SwiftSrt

final class SendBufferTests: XCTestCase {

    private func packet(_ sequence: UInt32, message: UInt32 = 1, timestamp: UInt32 = 0) -> DataPacketFrame {
        DataPacketFrame(packetSequenceNumber: sequence, packetPosition: 0b11, orderFlag: false,
                        encryptionFlags: 0, retransmittedFlag: false, messageNumber: message,
                        timestamp: timestamp, destinationSocketID: 1, payload: Data([1, 2, 3]), authenticationTag: Data())
    }

    func testAllocationAdvancesSequenceAndMessage() {
        var buffer = SendBuffer(initialSequence: SrtSequence.maximum)
        let a = buffer.allocate(message: true)
        let b = buffer.allocate(message: false)
        let c = buffer.allocate(message: true)
        XCTAssertEqual(a.sequence, SrtSequence.maximum)
        XCTAssertEqual(b.sequence, 0, "wraps")
        XCTAssertEqual(c.sequence, 1)
        XCTAssertEqual(a.message, 1, "first message")
        XCTAssertEqual(b.message, 2, "not starting a message leaves the counter where it is")
        XCTAssertEqual(c.message, 2, "so the next message takes it")
    }

    func testAcknowledgeReleases() {
        var buffer = SendBuffer(initialSequence: 10)
        for i in 10..<15 { buffer.store(packet(UInt32(i)), sent: 0) }
        XCTAssertEqual(buffer.count, 5)
        buffer.acknowledge(upTo: 13)
        XCTAssertEqual(buffer.count, 2, "13 and 14 still held")
        XCTAssertEqual(buffer.oldest, 13)
        XCTAssertEqual(buffer.statistics.acknowledged, 3)
        buffer.acknowledge(upTo: 15)
        XCTAssertNil(buffer.oldest)
    }

    func testRetransmissionSetsFlagAndCounts() throws {
        var buffer = SendBuffer(initialSequence: 1)
        buffer.store(packet(1), sent: 0)
        let again = try XCTUnwrap(resent(buffer.retransmission(of: 1, now: 10_000)))
        XCTAssertTrue(again.retransmittedFlag)
        XCTAssertEqual(again.packetSequenceNumber, 1)
        XCTAssertTrue(isUnknown(buffer.retransmission(of: 2, now: 10_000)), "never sent")
        XCTAssertEqual(buffer.statistics.retransmitted, 1)
        XCTAssertEqual(buffer.statistics.nakReferencesUnknown, 1)
    }

    /// libsrt's checkRexmitRightTime: a packet already sent again goes out
    /// once more only when the hold-off has passed since that copy. The
    /// time at exactly the hold-off still counts as inside it, since libsrt
    /// refuses when the last copy is at or after `now - holdOff`.
    func testRetransmissionWaitsOutTheHoldOff() {
        var buffer = SendBuffer(initialSequence: 1)
        buffer.store(packet(1), sent: 0)

        XCTAssertNotNil(resent(buffer.retransmission(of: 1, now: 100_000, holdOff: 30_000)), "a: the first request is answered")
        XCTAssertTrue(isInFlight(buffer.retransmission(of: 1, now: 120_000, holdOff: 30_000)), "b: inside the hold-off")
        XCTAssertTrue(isInFlight(buffer.retransmission(of: 1, now: 130_000, holdOff: 30_000)), "b: at its edge")
        XCTAssertNotNil(resent(buffer.retransmission(of: 1, now: 130_001, holdOff: 30_000)), "c: past it")
        XCTAssertNotNil(resent(buffer.retransmission(of: 1, now: 130_001, holdOff: 0)), "d: no hold-off, every request")

        XCTAssertEqual(buffer.statistics.retransmitted, 3)
        XCTAssertEqual(buffer.statistics.retransmissionsSuppressed, 2)
    }

    /// The engine drops at max(latency, 1 s) + 20 ms, libsrt's sndDropTooLate
    /// threshold; at 120 ms of latency that is 1.02 s. A packet half a second
    /// old stays, one 1.03 s old goes, and `oldest` follows.
    func testTooLateDropCountsAndMovesOldest() {
        var buffer = SendBuffer(initialSequence: 1)
        buffer.store(packet(1), sent: 0)
        buffer.store(packet(2), sent: 0)
        buffer.store(packet(3), sent: 530_000)

        XCTAssertEqual(buffer.dropExpired(now: 1_030_000, olderThan: 1_020_000), 2)
        XCTAssertEqual(buffer.count, 1, "the half-second-old packet stays")
        XCTAssertEqual(buffer.oldest, 3)
        XCTAssertEqual(buffer.statistics.dropped, 2)
        XCTAssertTrue(isUnknown(buffer.retransmission(of: 1, now: 1_030_000)))
        XCTAssertNotNil(resent(buffer.retransmission(of: 3, now: 1_030_000)))

        XCTAssertEqual(buffer.dropExpired(now: 1_600_000, olderThan: 1_020_000), 1)
        XCTAssertNil(buffer.oldest)
        XCTAssertEqual(buffer.statistics.dropped, 3)
    }

    /// A reading from before the packet was sent says nothing about its age.
    /// Subtracted unsigned it came out as 71 minutes, and the packet went.
    func testDropExpiredIgnoresReadingOlderThanSend() {
        var buffer = SendBuffer(initialSequence: 1)
        buffer.store(packet(1), sent: 5_000)

        let dropped = buffer.dropExpired(now: 3_000, olderThan: 140_000)

        XCTAssertEqual(dropped, 0)
        XCTAssertEqual(buffer.count, 1)
        XCTAssertEqual(buffer.oldest, 1)
        XCTAssertEqual(buffer.statistics.dropped, 0)
        XCTAssertNotNil(resent(buffer.retransmission(of: 1, now: 3_000)), "still there to send again")
    }

    private func resent(_ outcome: SendBuffer.Retransmission) -> DataPacketFrame? {
        if case .resend(let packet) = outcome { return packet }
        return nil
    }

    private func isInFlight(_ outcome: SendBuffer.Retransmission) -> Bool {
        if case .inFlight = outcome { return true }
        return false
    }

    private func isUnknown(_ outcome: SendBuffer.Retransmission) -> Bool {
        if case .unknown = outcome { return true }
        return false
    }
}
