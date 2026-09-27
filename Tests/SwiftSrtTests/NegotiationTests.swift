import XCTest
@testable import SwiftSrt

/// What the handshake settles: latency each way, key length, MSS. The values
/// differ on purpose, so a swapped RCV and SND cannot pass.
final class NegotiationTests: XCTestCase {

    private let cookie: UInt32 = 0x1A2B3C4D
    private let passphrase = "correct horse battery"

    // MARK: Latency

    /// libsrt's processSrtMsg_HSREQ: we receive with max(ours, its SND), it
    /// receives with max(ours, its RCV), and HSRSP says so, RCV then SND.
    func testListenerTakesTheLargerLatencyEachWay() throws {
        let listener = makeListener(latency: 120)
        let socket = try XCTUnwrap(conclude(listener, request: conclusionRequest(receive: 500, send: 0)).socket)
        let response = try XCTUnwrap(conclude(makeListener(latency: 120), request: conclusionRequest(receive: 500, send: 0)).response)

        XCTAssertEqual(socket.receiveLatencyMilliseconds, 120, "our 120 against its SND of 0")
        XCTAssertEqual(socket.peerLatencyMilliseconds, 500, "its RCV of 500 against our 120")
        XCTAssertEqual(response.receiverTsbpdDelay, 120)
        XCTAssertEqual(response.senderTsbpdDelay, 500)
    }

    func testListenerLatencyAboveTheCallersWins() throws {
        let result = conclude(makeListener(latency: 300), request: conclusionRequest(receive: 120, send: 120))
        let socket = try XCTUnwrap(result.socket)
        XCTAssertEqual(socket.receiveLatencyMilliseconds, 300)
        XCTAssertEqual(socket.peerLatencyMilliseconds, 300)
        XCTAssertEqual(result.response?.receiverTsbpdDelay, 300)
        XCTAssertEqual(result.response?.senderTsbpdDelay, 300)
    }

    /// processSrtMsg_HSRSP: the listener's RCV is what it receives with, our
    /// peer latency; its SND is what we receive with.
    func testCallerTakesTheListenersAnswer() throws {
        let caller = makeCaller(latency: 120)
        let request = try XCTUnwrap(inducted(caller))
        XCTAssertEqual(request.receiverTsbpdDelay, 120, "HSREQ declares our latency both ways")
        XCTAssertEqual(request.senderTsbpdDelay, 120)

        let socket = try XCTUnwrap(caller.handleHandshake(handshake: conclusionResponse(receive: 400, send: 250)).sockets.first)
        XCTAssertEqual(socket.peerLatencyMilliseconds, 400)
        XCTAssertEqual(socket.receiveLatencyMilliseconds, 250)
    }

    /// The same two rules through rendezvous: the side with the larger cookie
    /// initiates and takes the answer; the other responds and takes the maximum.
    func testRendezvousNegotiatesLikeCallerAndListener() throws {
        let a = SrtRendezvousContext(srtSocketID: 1, initialPacketSequenceNumber: 100, peerIpAddress: "10.0.0.2".ipStringToData!, latency: 500)
        let b = SrtRendezvousContext(srtSocketID: 2, initialPacketSequenceNumber: 200, peerIpAddress: "10.0.0.1".ipStringToData!, latency: 200)

        let (aSocket, bSocket) = try pumpRendezvous(a, b)
        XCTAssertEqual(aSocket.receiveLatencyMilliseconds, 500)
        XCTAssertEqual(aSocket.peerLatencyMilliseconds, 500)
        XCTAssertEqual(bSocket.receiveLatencyMilliseconds, 500)
        XCTAssertEqual(bSocket.peerLatencyMilliseconds, 500)
        XCTAssertNotEqual(a.role, b.role)
    }

    // MARK: Key length

    /// libsrt advertises a key length in the induction response only when one
    /// is configured; an unset one is 0 even with a passphrase.
    func testListenerAdvertisesOnlyAConfiguredKeyLength() throws {
        let unset = makeListener(passphrase: passphrase)
        XCTAssertEqual(unset.start().sent.first?.handshake.encryptionField, 0)

        let aes256 = makeListener(passphrase: passphrase, keyLength: .aes256)
        XCTAssertEqual(aes256.start().sent.first?.handshake.encryptionField, 4)
    }

    /// An initiator with no length of its own adopts the advertised one; one
    /// with its own keeps it (libsrt's checkUpdateCryptoKeyLen).
    func testCallerAdoptsAnAdvertisedKeyLengthUnlessItHasOne() throws {
        for (advertised, expected) in [(UInt16(3), 24), (4, 32), (0, 16)] {
            let caller = makeCaller(passphrase: passphrase)
            let request = try XCTUnwrap(inducted(caller, advertising: advertised))
            let material = try XCTUnwrap(KeyMaterialFrame(try XCTUnwrap(request.keyMaterialRequest)))
            XCTAssertEqual(material.keyLength, expected, "advertised \(advertised)")
            XCTAssertEqual(SrtKeyLength(encryptionField: request.encryptionField)?.rawValue, expected)
        }

        let own = makeCaller(passphrase: passphrase, keyLength: .aes128)
        let request = try XCTUnwrap(inducted(own, advertising: 4))
        XCTAssertEqual(KeyMaterialFrame(try XCTUnwrap(request.keyMaterialRequest))?.keyLength, 16, "its own setting stands")
    }

    func testKeyLengthEncryptionField() {
        XCTAssertEqual(SrtKeyLength.allCases.map(\.encryptionField), [2, 3, 4])
        XCTAssertEqual([0, 1, 2, 3, 4, 5].map { SrtKeyLength(encryptionField: $0) }, [nil, nil, .aes128, .aes192, .aes256, nil])
    }

    // MARK: MSS

    /// The smaller MSS of the two ends is used, and the payload shrinks to fit.
    func testSmallerMssIsUsed() throws {
        let result = conclude(makeListener(), request: conclusionRequest(receive: 120, send: 120, mss: 1200))
        XCTAssertEqual(result.response?.maximumTransmissionUnitSize, 1200)
        XCTAssertEqual(result.socket?.payloadSize, 1156)

        let defaults = conclude(makeListener(), request: conclusionRequest(receive: 120, send: 120))
        XCTAssertEqual(defaults.socket?.payloadSize, 1316, "1500 leaves room for the full 1316")
    }

    // MARK: Helpers

    private func makeListener(latency: UInt16 = 120, passphrase: String? = nil, keyLength: SrtKeyLength? = nil) -> SrtListenerContext {
        SrtListenerContext(srtSocketID: 0x0A0B0C0D, peerSocketID: 0x11223344, initialPacketSequenceNumber: 500,
                           synCookie: cookie, peerIpAddress: "10.0.0.9".ipStringToData!, encrypted: passphrase != nil,
                           passphrase: passphrase, latency: latency, keyLength: keyLength)
    }

    private func makeCaller(latency: UInt16 = 120, passphrase: String? = nil, keyLength: SrtKeyLength? = nil) -> SrtCallerContext {
        SrtCallerContext(srtSocketID: 0x11223344, initialPacketSequenceNumber: 100, synCookie: 0,
                         peerIpAddress: "10.0.0.1".ipStringToData!, encrypted: passphrase != nil,
                         passphrase: passphrase, latency: latency, keyLength: keyLength)
    }

    /// A caller's conclusion request with HSREQ declaring RCV `receive` and SND `send`.
    private func conclusionRequest(receive: UInt16, send: UInt16, mss: UInt32 = 1500) -> SrtHandshake {
        let hsreq = HandshakeExtensionMessage(srtVersion: SrtHandshake.srtLibraryVersion, srtFlags: SrtHandshake.defaultSrtFlags,
                                              receiverTsbpdDelay: receive, senderTsbpdDelay: send)
        let request = SrtHandshake.makeConclusionRequest(srtSocketID: 0x11223344, initialPacketSequenceNumber: 100, synCookie: cookie,
                                                         peerIpAddress: "10.0.0.1".ipStringToData!, extensions: [.handshakeRequest: hsreq.data])
        return withMss(request, mss)
    }

    /// A listener's conclusion response with HSRSP carrying RCV `receive` and SND `send`.
    private func conclusionResponse(receive: UInt16, send: UInt16) -> SrtHandshake {
        SrtHandshake.makeConclusionResponse(srtSocketID: 0x0A0B0C0D, initialPacketSequenceNumber: 500, synCookie: 0,
                                            peerIpAddress: "10.0.0.9".ipStringToData!,
                                            latency: NegotiatedLatency(receive: receive, peer: send))
    }

    private func withMss(_ handshake: SrtHandshake, _ mss: UInt32) -> SrtHandshake {
        SrtHandshake(hsVersion: handshake.hsVersion, encryptionField: handshake.encryptionField, extensionField: handshake.extensionField,
                     initialPacketSequenceNumber: handshake.initialPacketSequenceNumber, maximumTransmissionUnitSize: mss,
                     maximumFlowWindowSize: handshake.maximumFlowWindowSize, handshakeType: handshake.handshakeType,
                     srtSocketID: handshake.srtSocketID, synCookie: handshake.synCookie, peerIPAddress: handshake.peerIPAddress, extensions: handshake.extensions)
    }

    /// Runs a listener through induction and one conclusion request.
    private func conclude(_ listener: SrtListenerContext, request: SrtHandshake) -> (socket: SrtSocketContext?, response: SrtHandshake?) {
        _ = listener.start()
        let actions = listener.handleHandshake(handshake: request)
        return (actions.sockets.first, actions.sent.first?.handshake)
    }

    /// Runs a caller through induction, the listener advertising `advertising`,
    /// and returns the conclusion request it sends.
    private func inducted(_ caller: SrtCallerContext, advertising field: UInt16 = 0) -> SrtHandshake? {
        _ = caller.start()
        let response = SrtHandshake.makeInductionResponse(srtSocketID: 0x0A0B0C0D, initialPacketSequenceNumber: 500, synCookie: cookie,
                                                          peerIpAddress: "10.0.0.9".ipStringToData!, encryptionField: field)
        return caller.handleHandshake(handshake: response).sent.first?.handshake
    }

    private func pumpRendezvous(_ a: SrtRendezvousContext, _ b: SrtRendezvousContext) throws -> (SrtSocketContext, SrtSocketContext) {
        var toB = a.start().sent.map(\.handshake), toA = b.start().sent.map(\.handshake)
        var aSocket: SrtSocketContext?, bSocket: SrtSocketContext?
        for _ in 0..<6 {
            var nextA: [SrtHandshake] = [], nextB: [SrtHandshake] = []
            for handshake in toB { let actions = b.handleHandshake(handshake: handshake); bSocket = bSocket ?? actions.sockets.first; nextA += actions.sent.map(\.handshake) }
            for handshake in toA { let actions = a.handleHandshake(handshake: handshake); aSocket = aSocket ?? actions.sockets.first; nextB += actions.sent.map(\.handshake) }
            toA = nextA; toB = nextB
        }
        return (try XCTUnwrap(aSocket), try XCTUnwrap(bSocket))
    }
}
