import XCTest
@testable import SwiftSrt

/// One lost or repeated datagram must not end a handshake: the caller sends
/// its last request again until it is answered, and ignores what is not the
/// answer.
final class HandshakeRetryTests: XCTestCase {

    private let ip = "10.0.0.1".ipStringToData!

    /// The same bytes each time -- a rebuilt conclusion would carry a new
    /// stream key -- and nothing once the handshake is over.
    func testRetryReplaysTheLastRequestUntilAnswered() throws {
        let caller = SrtCallerContext(srtSocketID: 0x11223344, initialPacketSequenceNumber: 100, synCookie: 0, peerIpAddress: ip,
                                      encrypted: true, passphrase: "correct horse battery")
        let induction = try XCTUnwrap(caller.start().sent.first?.handshake)
        XCTAssertEqual(caller.retry().sent.first?.handshake.data, induction.data)
        XCTAssertEqual(caller.retry().sent.first?.handshake.data, induction.data)

        let response = SrtHandshake.makeInductionResponse(srtSocketID: 0x0A0B0C0D, initialPacketSequenceNumber: 500, synCookie: 5, peerIpAddress: ip)
        let conclusion = try XCTUnwrap(caller.handleHandshake(handshake: response).sent.first?.handshake)
        let again = try XCTUnwrap(caller.retry().sent.first?.handshake)
        XCTAssertEqual(again.data, conclusion.data, "the same conclusion")
        XCTAssertEqual(again.keyMaterialRequest, conclusion.keyMaterialRequest, "the same key material")

        _ = caller.handleHandshake(handshake: .makeRejection(reason: .badSecret, srtSocketID: 0x0A0B0C0D, synCookie: 0, peerIpAddress: ip))
        XCTAssertTrue(caller.retry().isEmpty, "nothing once it has failed")
    }

    func testNoRetryOnceConnected() throws {
        let caller = SrtCallerContext(srtSocketID: 1, initialPacketSequenceNumber: 100, synCookie: 0, peerIpAddress: ip, encrypted: false)
        _ = caller.start()
        _ = caller.handleHandshake(handshake: .makeInductionResponse(srtSocketID: 2, initialPacketSequenceNumber: 500, synCookie: 5, peerIpAddress: ip))
        let answer = SrtHandshake.makeConclusionResponse(srtSocketID: 2, initialPacketSequenceNumber: 500, synCookie: 0, peerIpAddress: ip,
                                                         latency: NegotiatedLatency(own: 120))
        XCTAssertEqual(caller.handleHandshake(handshake: answer).sockets.count, 1)
        XCTAssertTrue(caller.retry().isEmpty)
    }

    /// A duplicated induction response arriving after the conclusion went out
    /// is dropped; the real answer still makes one socket.
    func testDuplicateInductionResponseIsIgnored() {
        let caller = SrtCallerContext(srtSocketID: 1, initialPacketSequenceNumber: 100, synCookie: 0, peerIpAddress: ip, encrypted: false)
        _ = caller.start()
        let induction = SrtHandshake.makeInductionResponse(srtSocketID: 2, initialPacketSequenceNumber: 500, synCookie: 5, peerIpAddress: ip)
        _ = caller.handleHandshake(handshake: induction)
        XCTAssertEqual(caller.state, .conclusionRequesting)

        let duplicate = caller.handleHandshake(handshake: induction)
        XCTAssertTrue(duplicate.isEmpty, "no send, no failure")
        XCTAssertEqual(caller.state, .conclusionRequesting)

        let answer = SrtHandshake.makeConclusionResponse(srtSocketID: 2, initialPacketSequenceNumber: 500, synCookie: 0, peerIpAddress: ip,
                                                         latency: NegotiatedLatency(own: 120))
        XCTAssertEqual(caller.handleHandshake(handshake: answer).sockets.count, 1)
    }

    /// The listener's conclusion response goes out with the socket, so the
    /// connection can keep it and give it again.
    func testListenerHandsItsResponseOverWithTheSocket() throws {
        let listener = SrtListenerContext(srtSocketID: 2, peerSocketID: 1, initialPacketSequenceNumber: 500, synCookie: 5,
                                          peerIpAddress: ip, encrypted: false)
        _ = listener.start()
        let hsreq = HandshakeExtensionMessage(srtVersion: SrtHandshake.srtLibraryVersion, srtFlags: SrtHandshake.defaultSrtFlags,
                                              receiverTsbpdDelay: 120, senderTsbpdDelay: 120)
        let request = SrtHandshake.makeConclusionRequest(srtSocketID: 1, initialPacketSequenceNumber: 100, synCookie: 5, peerIpAddress: ip,
                                                         extensions: [.handshakeRequest: hsreq.data])
        let actions = listener.handleHandshake(handshake: request)
        guard case .socketCreated(_, let reply?) = try XCTUnwrap(actions.last) else { return XCTFail("the socket carries its reply") }
        XCTAssertTrue(try XCTUnwrap(SrtHandshake(data: reply.1)).isConclusionResponse)
        XCTAssertEqual(actions.count, 1, "the reply is not sent a second time on its own")
    }
}
