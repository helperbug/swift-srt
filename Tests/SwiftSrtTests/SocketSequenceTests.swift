import XCTest
import Synchronization
@testable import SwiftSrt

/// The two ways to drive a socket without writing the events loop:
/// `payloads` for receiving and `run()` for sending. A socket is built here
/// over a stream the test feeds by hand.
final class SocketSequenceTests: XCTestCase {

    /// Payloads come out once each, in order, and the sequence ends when
    /// the socket closes, with the reason kept.
    func testPayloadsArriveInOrderAndEnd() async {
        let (socket, inbox, _) = makeSocket()
        for sequence in UInt32(500)..<505 {
            inbox.yield(.packet(SrtPacket(data: packet(sequence).data)))
        }
        inbox.yield(.tick)
        inbox.close(.peerShutdown)

        var received: [Data] = []
        for await payload in socket.payloads { received.append(payload) }
        XCTAssertEqual(received, (UInt8(0)..<5).map { Data([0x47, $0]) })
        XCTAssertEqual(socket.closeReason, .peerShutdown)
    }

    /// run() packetizes what was queued to send and returns when the
    /// socket closes.
    func testRunSendsAndReturnsWhenTheSocketCloses() async {
        let (socket, inbox, sent) = makeSocket()
        for index in UInt8(0)..<3 {
            XCTAssertEqual(socket.outbound.send(Data([0x47, index])), .queued)
        }
        inbox.close(.localClose)

        await socket.run()
        XCTAssertEqual(sent.packets.filter(\.isData).count, 3, "the three payloads went out")
        XCTAssertEqual(socket.closeReason, .localClose)
    }

    // MARK: Helpers

    /// A socket with no latency, so what arrives is due at once, whose
    /// packets out are kept.
    private func makeSocket() -> (SrtSocket, SocketInbox, Wire) {
        let clock = SrtClock()
        let engine = SrtSocketContext(encrypted: false, socketId: 2, peerSocketId: 1, synCookie: 0)
        engine.initialPacketSequenceNumber = 500
        engine.ownInitialSequenceNumber = 100
        engine.receiveLatencyMilliseconds = 0
        engine.activate(now: clock.now)

        let (events, continuation) = AsyncStream<SrtSocketEvent>.makeStream()
        let inbox = SocketInbox(continuation)
        let sent = Wire()
        let socket = SrtSocket(engine: engine, clock: clock, header: .blank, events: events, inbox: inbox,
                               send: { header, _ in sent.append(header) }, close: {})
        return (socket, inbox, sent)
    }

    private func packet(_ sequence: UInt32) -> DataPacketFrame {
        DataPacketFrame(packetSequenceNumber: sequence, packetPosition: 0b11, orderFlag: false, encryptionFlags: 0,
                        retransmittedFlag: false, messageNumber: sequence, timestamp: 0, destinationSocketID: 2,
                        payload: Data([0x47, UInt8(sequence - 500)]), authenticationTag: Data())
    }
}

/// What a socket put on the wire.
private final class Wire: Sendable {
    private let kept = Mutex<[SrtPacket]>([])
    var packets: [SrtPacket] { kept.withLock { $0 } }
    func append(_ packet: SrtPacket) { kept.withLock { $0.append(packet) } }
}
