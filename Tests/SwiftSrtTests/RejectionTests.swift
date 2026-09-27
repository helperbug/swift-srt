import XCTest
@testable import SwiftSrt

/// Refusals on the wire: a handshake type of 1000 plus the reason, as libsrt
/// sends them (handshake.h, URQFailure), and every role failing through them.
final class RejectionTests: XCTestCase {

    private let ip = "10.0.0.1".ipStringToData!

    func testRefusalTypesParse() throws {
        let refusal = SrtHandshake.makeRejection(reason: .unsecure, srtSocketID: 7, synCookie: 9, peerIpAddress: ip)
        XCTAssertEqual(refusal.data.count, 48, "a bare handshake, no extensions")
        XCTAssertEqual(Array(refusal.data.subdata(in: 20..<24)), [0x00, 0x00, 0x03, 0xF3], "type 1011")
        XCTAssertEqual(try XCTUnwrap(SrtHandshake(data: refusal.data)).rejectReason, .unsecure)

        let application = SrtRejectReason(rawValue: 1403)
        let custom = SrtHandshake.makeRejection(reason: application, srtSocketID: 7, synCookie: 9, peerIpAddress: ip)
        XCTAssertEqual(Array(custom.data.subdata(in: 20..<24)), [0x00, 0x00, 0x09, 0x63], "type 2403")
        XCTAssertEqual(try XCTUnwrap(SrtHandshake(data: custom.data)).rejectReason, application)

        var unknown = refusal.data
        unknown.replaceSubrange(20..<24, with: [0, 0, 0, 7])
        XCTAssertNil(SrtHandshake(data: unknown), "neither a handshake type nor a refusal")
    }

    func testCallerRefusedAtInductionFailsAndSendsNothing() {
        let caller = makeCaller()
        _ = caller.start()

        let actions = caller.handleHandshake(handshake: .makeRejection(reason: .badSecret, srtSocketID: 1, synCookie: 0, peerIpAddress: ip))
        XCTAssertEqual(actions.failures, [.badSecret])
        XCTAssertTrue(actions.sent.isEmpty)
        XCTAssertEqual(caller.state, .shutdown)
    }

    func testCallerRefusedAtConclusionFails() {
        let caller = makeCaller()
        _ = caller.start()
        let induction = SrtHandshake.makeInductionResponse(srtSocketID: 1, initialPacketSequenceNumber: 0, synCookie: 5, peerIpAddress: ip)
        XCTAssertEqual(caller.handleHandshake(handshake: induction).sent.count, 1, "the conclusion request")

        let actions = caller.handleHandshake(handshake: .makeRejection(reason: .unsecure, srtSocketID: 1, synCookie: 0, peerIpAddress: ip))
        XCTAssertEqual(actions.failures, [.unsecure])
        XCTAssertTrue(actions.sockets.isEmpty)
    }

    /// A caller whose key the listener cannot unwrap is refused on the wire,
    /// as libsrt's enforced encryption refuses it: a handshake of type 1010,
    /// addressed to the caller's socket. Then the listener fails.
    func testListenerRefusalAnswersThenFails() throws {
        let offered = try SrtEncryption(passphrase: "not the passphrase")
        let listener = SrtListenerContext(srtSocketID: 2, peerSocketID: 1, initialPacketSequenceNumber: 0, synCookie: 5,
                                          peerIpAddress: ip, encrypted: true, passphrase: "correct horse battery")
        _ = listener.start()
        let hsreq = HandshakeExtensionMessage(srtVersion: SrtHandshake.srtLibraryVersion, srtFlags: SrtHandshake.defaultSrtFlags,
                                              receiverTsbpdDelay: 120, senderTsbpdDelay: 120)
        let request = SrtHandshake.makeConclusionRequest(srtSocketID: 1, initialPacketSequenceNumber: 0, synCookie: 5, peerIpAddress: ip,
                                                         extensions: [.handshakeRequest: hsreq.data, .keyMaterialRequest: offered.keyMaterial],
                                                         encryptionField: 2)
        let actions = listener.handleHandshake(handshake: request)

        let refusal = try XCTUnwrap(actions.sent.first)
        XCTAssertEqual(refusal.handshake.rejectReason, .badSecret)
        XCTAssertEqual(refusal.handshake.handshakeType.rawValue, 1010)
        XCTAssertEqual(refusal.destinationSocketID, 1, "to the caller's socket")
        XCTAssertEqual(actions.failures, [.badSecret])
        XCTAssertTrue(actions.sockets.isEmpty)
        XCTAssertEqual(listener.state, .shutdown)
    }

    func testRendezvousRefusedWhileWavingFails() {
        let rendezvous = SrtRendezvousContext(srtSocketID: 1, initialPacketSequenceNumber: 0, peerIpAddress: ip)
        _ = rendezvous.start()
        let actions = rendezvous.handleHandshake(handshake: .makeRejection(reason: .rendezvousCookie, srtSocketID: 2, synCookie: 0, peerIpAddress: ip))
        XCTAssertEqual(actions.failures, [.rendezvousCookie])
        XCTAssertEqual(rendezvous.state, .shutdown)
    }

    func testKeyExchangeFailuresMapAsLibsrtReportsThem() {
        XCTAssertEqual(SrtRejectReason(.badSecret), .badSecret)
        XCTAssertEqual(SrtRejectReason(.noSecret), .unsecure)
        XCTAssertEqual(SrtRejectReason(.peerRejected(.noSecret)), .unsecure)
        XCTAssertEqual(SrtRejectReason(.peerRejected(.badSecret)), .badSecret)
    }

    // MARK: What we refuse, and how

    func testListenerRequiringKeysRefusesACallerWithout() throws {
        let listener = makeListener(passphrase: "correct horse battery")
        let actions = listener.handleHandshake(handshake: conclusion())
        XCTAssertEqual(actions.count, 2)
        guard case .send(let packet, let body) = actions[0] else { return XCTFail("a send first") }
        XCTAssertEqual(body.count, 48)
        XCTAssertEqual(try XCTUnwrap(SrtHandshake(data: body)).handshakeType.rawValue, 1011)
        XCTAssertEqual(packet.destinationSocketID, 1, "to the caller's socket")
        XCTAssertEqual(actions.failures, [.unsecure])
    }

    func testListenerWithoutKeysRefusesACallerOfferingThem() throws {
        let offered = try SrtEncryption(passphrase: "correct horse battery")
        let actions = makeListener().handleHandshake(handshake: conclusion(keys: offered.keyMaterial))
        XCTAssertEqual(actions.sent.first?.handshake.rejectReason, .unsecure)
        XCTAssertEqual(actions.failures, [.unsecure])
    }

    /// A conclusion with the wrong cookie is a stray or a forgery: libsrt
    /// answers it with nothing.
    func testWrongCookieGetsNothing() {
        let actions = makeListener(passphrase: "correct horse battery").handleHandshake(handshake: conclusion(cookie: 6))
        XCTAssertTrue(actions.isEmpty)
    }

    /// A caller refusing the listener's answer tells it with one SHUTDOWN to
    /// the socket the listener made, as libsrt's startConnect does.
    func testCallerRefusingAnAnswerSendsShutdown() throws {
        let caller = SrtCallerContext(srtSocketID: 1, initialPacketSequenceNumber: 0, synCookie: 0, peerIpAddress: ip,
                                      encrypted: true, passphrase: "correct horse battery")
        _ = caller.start()
        _ = caller.handleHandshake(handshake: .makeInductionResponse(srtSocketID: 2, initialPacketSequenceNumber: 0, synCookie: 5, peerIpAddress: ip))
        let answer = SrtHandshake.makeConclusionResponse(srtSocketID: 0x0A0B0C0D, initialPacketSequenceNumber: 0, synCookie: 0, peerIpAddress: ip,
                                                         latency: NegotiatedLatency(own: 120), keyMaterialResponse: Data([4, 0, 0, 0]))
        let actions = caller.handleHandshake(handshake: answer)

        guard case .send(let packet, _) = try XCTUnwrap(actions.first) else { return XCTFail("a send first") }
        XCTAssertFalse(packet.isData)
        XCTAssertEqual(packet.field1 >> 16, UInt32(ControlTypes.shutdown.rawValue))
        XCTAssertEqual(packet.destinationSocketID, 0x0A0B0C0D)
        XCTAssertEqual(actions.failures, [.badSecret])
        XCTAssertTrue(actions.sockets.isEmpty)
    }

    /// libsrt's checks on the peer's HSREQ or HSRSP, in its order.
    func testPeerValidation() {
        XCTAssertNil(conclusion().refusal(expecting: .handshakeRequest), "a plain live peer")
        XCTAssertEqual(SrtHandshake.defaultSrtFlags, 0xbf, "what libsrt 1.5.7 sends in live mode")

        XCTAssertEqual(conclusion().refusal(expecting: .handshakeResponse), .rogue, "the block that must be there is not")
        XCTAssertEqual(conclusion(version: 0x010200).refusal(expecting: .handshakeRequest), .rogue, "older than 1.3.0")
        XCTAssertEqual(conclusion(flags: SrtHandshake.defaultSrtFlags | 0x40).refusal(expecting: .handshakeRequest), .messageApi, "stream mode")
        XCTAssertEqual(conclusion(extra: [.congestionControl: wordReversed("file")]).refusal(expecting: .handshakeRequest), .congestion)
        XCTAssertNil(conclusion(extra: [.congestionControl: wordReversed("live")]).refusal(expecting: .handshakeRequest))
        XCTAssertEqual(conclusion(extra: [.filterControl: wordReversed("fec,cols:10")]).refusal(expecting: .handshakeRequest), .filter)
        XCTAssertEqual(conclusion(extra: [.groupControl: Data(repeating: 0, count: 8)]).refusal(expecting: .handshakeRequest), .group)
    }

    /// A file-transfer caller -- stream mode, the "file" controller, as
    /// srt-live-transmit sends with transtype=file -- is refused, and no
    /// socket is made.
    func testFileModeCallerIsRefused() {
        let actions = makeListener().handleHandshake(handshake: conclusion(flags: SrtHandshake.defaultSrtFlags | 0x40,
                                                                           extra: [.congestionControl: wordReversed("file")]))
        XCTAssertTrue(actions.sockets.isEmpty)
        XCTAssertEqual(actions.sent.first?.handshake.rejectReason, .messageApi)
    }

    private func makeListener(passphrase: String? = nil) -> SrtListenerContext {
        let listener = SrtListenerContext(srtSocketID: 2, peerSocketID: 1, initialPacketSequenceNumber: 0, synCookie: 5,
                                          peerIpAddress: ip, encrypted: passphrase != nil, passphrase: passphrase)
        _ = listener.start()
        return listener
    }

    private func conclusion(cookie: UInt32 = 5, version: UInt32 = SrtHandshake.srtLibraryVersion, flags: UInt32 = SrtHandshake.defaultSrtFlags,
                            keys: Data? = nil, extra: [HandshakeExtensionTypes: Data] = [:]) -> SrtHandshake {
        let hsreq = HandshakeExtensionMessage(srtVersion: version, srtFlags: flags, receiverTsbpdDelay: 120, senderTsbpdDelay: 120)
        var extensions = extra
        extensions[.handshakeRequest] = hsreq.data
        if let keys { extensions[.keyMaterialRequest] = keys }
        return SrtHandshake.makeConclusionRequest(srtSocketID: 1, initialPacketSequenceNumber: 0, synCookie: cookie, peerIpAddress: ip,
                                                  extensions: extensions, encryptionField: keys == nil ? 0 : 2)
    }

    /// Text as libsrt carries it in an extension: words with their bytes reversed.
    private func wordReversed(_ text: String) -> Data {
        SrtCallerInductedState.encodeStreamId(text)
    }

    private func makeCaller() -> SrtCallerContext {
        SrtCallerContext(srtSocketID: 1, initialPacketSequenceNumber: 0, synCookie: 0, peerIpAddress: ip, encrypted: false)
    }
}
