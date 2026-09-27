import XCTest
import Synchronization
@testable import SwiftSrt

/// A listener's say over each caller, as libsrt's srt_listen_callback gives it.
final class AcceptTests: XCTestCase {

    private let ip = "10.0.0.9".ipStringToData!

    func testClosureSeesTheStreamIdAndAccepts() throws {
        let seen = Mutex<[SrtConnectionRequest]>([])
        let listener = makeListener { request in
            seen.withLock { $0.append(request) }
            return .accept(passphrase: nil)
        }
        let actions = listener.handleHandshake(handshake: conclusion(streamId: "cam1"))

        XCTAssertEqual(actions.sockets.count, 1)
        XCTAssertEqual(seen.withLock { $0 }, [SrtConnectionRequest(streamId: "cam1", remoteEndpoint: .hostPort(host: "10.0.0.9", port: 51000))])
    }

    /// Each stream its own passphrase: the caller with the right one gets in,
    /// one with another stream's is refused as a bad secret, 1010.
    func testPassphrasePerStream() throws {
        let secrets = ["cam1": "cam1-secret-passphrase", "cam2": "cam2-secret-passphrase"]
        let decide: @Sendable (SrtConnectionRequest) -> SrtAcceptDecision = { request in
            guard let id = request.streamId, let secret = secrets[id] else { return .reject(.forbidden) }
            return .accept(passphrase: secret)
        }
        let cam1Keys = try SrtEncryption(passphrase: "cam1-secret-passphrase")

        let right = makeListener(decide).handleHandshake(handshake: conclusion(streamId: "cam1", keys: cam1Keys.keyMaterial))
        XCTAssertEqual(right.sockets.count, 1)
        XCTAssertNotNil(right.sockets.first?.encryption)

        let wrong = makeListener(decide).handleHandshake(handshake: conclusion(streamId: "cam2", keys: cam1Keys.keyMaterial))
        XCTAssertTrue(wrong.sockets.isEmpty)
        XCTAssertEqual(wrong.sent.first?.handshake.handshakeType.rawValue, 1010)
        XCTAssertEqual(wrong.failures, [.badSecret])
    }

    /// A refusal goes on the wire as 1000 plus the code: 2403 for forbidden.
    func testRejectSendsTheCode() throws {
        let listener = makeListener { _ in .reject(.forbidden) }
        let actions = listener.handleHandshake(handshake: conclusion(streamId: "unknown"))

        XCTAssertTrue(actions.sockets.isEmpty)
        guard case .send(let packet, let body) = try XCTUnwrap(actions.first) else { return XCTFail("a refusal first") }
        XCTAssertEqual(body.count, 48)
        XCTAssertEqual(try XCTUnwrap(SrtHandshake(data: body)).handshakeType.rawValue, 2403)
        XCTAssertEqual(packet.destinationSocketID, 1)
        XCTAssertEqual(actions.failures, [.forbidden])
    }

    func testNoClosureAcceptsAsBefore() {
        let actions = makeListener(nil).handleHandshake(handshake: conclusion(streamId: "anything"))
        XCTAssertEqual(actions.sockets.count, 1)
    }

    private func makeListener(_ accept: (@Sendable (SrtConnectionRequest) -> SrtAcceptDecision)?) -> SrtListenerContext {
        let listener = SrtListenerContext(srtSocketID: 2, peerSocketID: 1, initialPacketSequenceNumber: 500, synCookie: 5,
                                          peerIpAddress: ip, encrypted: false, accept: accept,
                                          remoteEndpoint: .hostPort(host: "10.0.0.9", port: 51000))
        _ = listener.start()
        return listener
    }

    private func conclusion(streamId: String, keys: Data? = nil) -> SrtHandshake {
        let hsreq = HandshakeExtensionMessage(srtVersion: SrtHandshake.srtLibraryVersion, srtFlags: SrtHandshake.defaultSrtFlags,
                                              receiverTsbpdDelay: 120, senderTsbpdDelay: 120)
        var extensions: [HandshakeExtensionTypes: Data] = [.handshakeRequest: hsreq.data,
                                                           .streamId: SrtCallerInductedState.encodeStreamId(streamId)]
        if let keys { extensions[.keyMaterialRequest] = keys }
        return SrtHandshake.makeConclusionRequest(srtSocketID: 1, initialPacketSequenceNumber: 100, synCookie: 5,
                                                  peerIpAddress: "10.0.0.1".ipStringToData!, extensions: extensions,
                                                  encryptionField: keys == nil ? 0 : 2)
    }
}
