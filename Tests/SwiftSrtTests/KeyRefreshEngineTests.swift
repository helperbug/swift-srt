import XCTest
@testable import SwiftSrt

/// Two socket engines wired back to back, so key material travels the way it
/// does on the wire: as user-defined control packets between data packets.
final class KeyRefreshEngineTests: XCTestCase {

    func testKeyMaterialRidesControlPacketsAndDataFollows() throws {
        try exerciseKeyRefresh(latency: 0)
    }

    func testPacketsHeldForPlayoutSurviveReplacementOfBothKeySlots() throws {
        try exerciseKeyRefresh(latency: 1000)
    }

    func testPacedBacklogRotatesKeysWhenPacketsLeave() throws {
        try exerciseKeyRefresh(latency: 1000, paced: true)
    }

    private func exerciseKeyRefresh(latency: Int, paced: Bool = false) throws {
        let passphrase = "correct horse battery"
        let senderKeys = try SrtEncryption(passphrase: passphrase)
        let receiverKeys = try SrtEncryption.respond(toKeyMaterial: senderKeys.keyMaterial, passphrase: passphrase).get()

        /// The time both engines are given. It moves only where the test
        /// moves it.
        var now: UInt32 = 0
        let sender = SrtSocketContext(encrypted: true, socketId: 1, peerSocketId: 2, synCookie: 0)
        let receiver = SrtSocketContext(encrypted: true, socketId: 2, peerSocketId: 1, synCookie: 0)
        sender.encryption = senderKeys
        receiver.encryption = receiverKeys
        sender.ownInitialSequenceNumber = 100; sender.initialPacketSequenceNumber = 500
        receiver.ownInitialSequenceNumber = 500; receiver.initialPacketSequenceNumber = 100
        if paced { sender.maximumBandwidth = 3_200 }
        for engine in [sender, receiver] {
            /// No latency, so a tick releases whatever has arrived.
            engine.receiveLatencyMilliseconds = UInt16(latency)
            engine.peerLatencyMilliseconds = UInt16(latency)
            engine.activate(now: now)
        }
        sender.setKeyRefresh(rate: 20, preAnnounce: 5)
        let header = UdpHeader.blank

        /// Runs one event through an engine, returning what it sent and delivered.
        func pump(_ engine: SrtSocketContext, _ event: SrtSocketEvent) -> (sent: [SrtPacket], delivered: [SrtFrame]) {
            var sent: [SrtPacket] = [], delivered: [SrtFrame] = []
            engine.handle(event: event, now: now, header: header,
                          send: { packet, body in sent.append(SrtPacket(data: packet.data.prefix(16) + body).stampedForWire(now)) }) { delivered.append($0) }
            return (sent, delivered)
        }

        let userDefined: UInt32 = UInt32(ControlTypes.userDefined.rawValue) << 16
        var requests: [Data] = [], responses: [Data] = [], keyBits: [UInt8] = [], delivered: [Data] = []
        var expected: [Data] = []

        var backlog: [SrtPacket] = []
        for index in 0..<60 {
            let plain = Data("payload \(index)".utf8)
            expected.append(plain)

            let emitted = pump(sender, .send(plain)).sent
            if paced { backlog += emitted; continue }
            for packet in emitted {
                if packet.isData {
                    keyBits.append(try XCTUnwrap(DataPacketFrame(packet.data)).encryptionFlags)
                } else if packet.field1 & 0xFFFF_0000 == userDefined {
                    XCTAssertEqual(packet.field1 & 0xFFFF, 3, "KMREQ subtype")
                    requests.append(Data(packet.data.dropFirst(16)))
                }
                /// With no latency the packet is released as it arrives.
                let arrival = pump(receiver, .packet(packet))
                delivered += arrival.delivered.map(\.payload)
                for reply in arrival.sent {
                    if !reply.isData, reply.field1 & 0xFFFF_0000 == userDefined {
                        XCTAssertEqual(reply.field1 & 0xFFFF, 4, "KMRSP subtype")
                        responses.append(Data(reply.data.dropFirst(16)))
                    }
                    _ = pump(sender, .packet(reply))
                }
            }

            /// The receiver's tick releases the packet and acknowledges it.
            now += 10_000
            let tick = pump(receiver, .tick)
            delivered += tick.delivered.map(\.payload)
            for reply in tick.sent { _ = pump(sender, .packet(reply)) }
            _ = pump(sender, .tick)
        }

        if paced {
            for _ in 0..<100 {
                for packet in backlog {
                    let arrival = pump(receiver, .packet(packet))
                    delivered += arrival.delivered.map(\.payload)
                    for reply in arrival.sent { _ = pump(sender, .packet(reply)) }
                }
                now += 10_000
                backlog = pump(sender, .tick).sent
            }
            delivered += pump(receiver, .tick).delivered.map(\.payload)
            XCTAssertEqual(delivered, expected)
            XCTAssertEqual(sender.statistics.keyRefreshes, 2)
            return
        }

        now += UInt32(latency) * 1_000
        delivered += pump(receiver, .tick).delivered.map(\.payload)

        XCTAssertEqual(delivered, expected, "every payload opened, in order, across two key switches")
        XCTAssertEqual(requests.map { $0[3] & 0x03 }, [0b11, 0b10, 0b11, 0b01, 0b11], "both, odd alone, both, even alone, both")
        XCTAssertEqual(requests.map(\.count), [72, 56, 72, 56, 72])
        XCTAssertEqual(responses, requests, "each KMREQ echoed as KMRSP")
        XCTAssertEqual(Array(keyBits[0..<21]), Array(repeating: 1, count: 21), "even key first")
        XCTAssertEqual(Array(keyBits[21..<42]), Array(repeating: 2, count: 21), "odd key after the first switch")
        XCTAssertEqual(keyBits[42], 1, "even again after the second")

        XCTAssertEqual(sender.statistics.keyRefreshes, 2)
        XCTAssertEqual(sender.statistics.keyMaterialSent, 5, "each announcement answered before it could be retried")
        XCTAssertEqual(receiver.statistics.keyMaterialReceived, 5)
        XCTAssertEqual(receiver.statistics.keyMaterialRejected, 0)
        XCTAssertEqual(receiver.statistics.undecryptablePackets, 0)
        XCTAssertEqual(receiver.statistics.decryptedPackets, 60)
    }

    /// A socket with keys takes no clear packets, as libsrt does since 1.5.4:
    /// the packet is dropped and counted with the ones that would not open.
    /// Its sequence number is still acknowledged, so nobody sends it again.
    func testKeyedSocketDropsClearPacket() throws {
        let passphrase = "correct horse battery"
        let senderKeys = try SrtEncryption(passphrase: passphrase)
        let receiverKeys = try SrtEncryption.respond(toKeyMaterial: senderKeys.keyMaterial, passphrase: passphrase).get()

        let receiver = SrtSocketContext(encrypted: true, socketId: 2, peerSocketId: 1, synCookie: 0)
        receiver.encryption = receiverKeys
        receiver.ownInitialSequenceNumber = 500; receiver.initialPacketSequenceNumber = 100
        /// No latency, so a packet is released as it arrives.
        receiver.receiveLatencyMilliseconds = 0
        receiver.peerLatencyMilliseconds = 0
        receiver.activate(now: 0)
        var sent: [SrtPacket] = [], delivered: [Data] = []

        func feed(_ event: SrtSocketEvent, now: UInt32) {
            receiver.handle(event: event, now: now, header: .blank,
                            send: { packet, body in sent.append(SrtPacket(data: packet.data.prefix(16) + body)) }) { delivered.append($0.payload) }
        }

        func dataPacket(sequence: UInt32, keyFlags: UInt8, payload: Data) -> SrtPacket {
            let frame = DataPacketFrame(packetSequenceNumber: sequence, packetPosition: 0b11, orderFlag: false,
                                        encryptionFlags: keyFlags, retransmittedFlag: false,
                                        messageNumber: sequence - 99, timestamp: 1_000,
                                        destinationSocketID: 2, payload: payload, authenticationTag: Data())
            return SrtPacket(data: frame.data)
        }

        let clear = Data("injected in the clear".utf8)
        let plain = Data("sealed payload".utf8)
        let sealed = try XCTUnwrap(senderKeys.encrypt(plain, sequence: 101))

        feed(.packet(dataPacket(sequence: 100, keyFlags: 0, payload: clear)), now: 1_000)
        feed(.packet(dataPacket(sequence: 101, keyFlags: senderKeys.activeKey.rawValue, payload: sealed)), now: 1_000)
        feed(.tick, now: 10_000)

        XCTAssertEqual(delivered, [plain], "only what was sealed reaches the application")
        XCTAssertEqual(receiver.statistics.undecryptablePackets, 1)
        XCTAssertEqual(receiver.statistics.decryptedPackets, 1)

        let acknowledgements = sent.filter { !$0.isData && $0.field1 == ControlTypes.acknowledgement.asField }
        let acknowledgement = try XCTUnwrap(AcknowledgementFrame(try XCTUnwrap(acknowledgements.last).data))
        XCTAssertEqual(acknowledgement.lastAcknowledgedPacketSequenceNumber, 102, "the dropped packet is acknowledged too")
    }

    /// A KMREQ after the handshake that installs is echoed. This is case A of
    /// four sent to an srt-live-transmit 1.5.7 listener with a passphrase: the
    /// handshake's own key material again, answered with a KMRSP of the same
    /// 56 bytes.
    func testKeyRefreshThatInstallsIsEchoed() throws {
        let passphrase = "correct horse battery"
        let senderKeys = try SrtEncryption(passphrase: passphrase)
        let receiver = try makeKeyedReceiver(for: senderKeys, passphrase: passphrase)

        let request = keyMaterialRequest(senderKeys.keyMaterial)
        XCTAssertEqual(request.data.prefix(4), Data([0xFF, 0xFF, 0x00, 0x03]), "user-defined control, subtype 3")
        XCTAssertEqual(request.data.subdata(in: 16..<32),
                       Data([0x12, 0x20, 0x29, 0x01,  0x00, 0x00, 0x00, 0x00,  0x02, 0x00, 0x02, 0x00,  0x00, 0x00, 0x04, 0x04]),
                       "even key, AES-CTR, salt of 16 and key of 16 bytes")

        let sent = feed(receiver, .packet(request))

        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.prefix(4), Data([0xFF, 0xFF, 0x00, 0x04]), "KMRSP")
        XCTAssertEqual(sent.first.map { Data($0.dropFirst(16)) }, senderKeys.keyMaterial)
        XCTAssertEqual(senderKeys.keyMaterial.count, 56)
        XCTAssertEqual(receiver.statistics.keyMaterialReceived, 1)
        XCTAssertEqual(receiver.statistics.keyMaterialRejected, 0)
        XCTAssertEqual(receiver.encryption?.installs, 1)
    }

    /// Cases B, C and D of the same run. libsrt 1.5.7 sent nothing back for
    /// any of them and logged "KMREQ failed to process the request -
    /// ignoring": since 1.5.6 a refresh that fails on a secured connection
    /// is not answered. We used to refuse each in four bytes.
    func testKeyRefreshThatFailsIsNotAnswered() throws {
        let passphrase = "correct horse battery"
        let senderKeys = try SrtEncryption(passphrase: passphrase)
        let receiver = try makeKeyedReceiver(for: senderKeys, passphrase: passphrase)

        /// B: the last byte of the wrapped key changed, so it does not unwrap.
        var damaged = senderKeys.keyMaterial
        damaged[damaged.count - 1] ^= 0xFF

        /// C: a key of 32 bytes on a connection that was set up with 16.
        let otherLength = try SrtEncryption(passphrase: passphrase, keyLength: 32).keyMaterial

        /// D: cut off after 20 bytes.
        let cut = Data(senderKeys.keyMaterial.prefix(20))

        for (index, material) in [damaged, otherLength, cut].enumerated() {
            let sent = feed(receiver, .packet(keyMaterialRequest(material)))

            XCTAssertTrue(sent.isEmpty, "case \(index): nothing goes back")
            XCTAssertEqual(receiver.statistics.keyMaterialReceived, index + 1)
            XCTAssertEqual(receiver.statistics.keyMaterialRejected, index + 1)
        }

        /// A refresh that failed leaves the keys as they were: a packet
        /// sealed under the original key still opens.
        XCTAssertEqual(receiver.encryption?.installs, 0)

        let plain = Data("sealed payload".utf8)
        let sealed = try XCTUnwrap(senderKeys.encrypt(plain, sequence: 100))
        let frame = DataPacketFrame(packetSequenceNumber: 100, packetPosition: 0b11, orderFlag: false,
                                    encryptionFlags: senderKeys.activeKey.rawValue, retransmittedFlag: false,
                                    messageNumber: 1, timestamp: 1_000,
                                    destinationSocketID: 2, payload: sealed, authenticationTag: Data())

        var delivered: [Data] = []
        _ = feed(receiver, .packet(SrtPacket(data: frame.data)), now: 1_000) { delivered.append($0) }
        _ = feed(receiver, .tick, now: 10_000) { delivered.append($0) }

        XCTAssertEqual(delivered, [plain])
        XCTAssertEqual(receiver.statistics.decryptedPackets, 1)
        XCTAssertEqual(receiver.statistics.undecryptablePackets, 0)
    }

    /// A socket with no keys at all has nothing to install the request in,
    /// and leaves it unanswered too. An srt-live-transmit 1.5.7 listener
    /// without a passphrase sent nothing back for this KMREQ and logged
    /// "KMREQ FAILURE: NOSECRET - rejecting per enforced encryption". With
    /// enforced encryption switched off it answered in four bytes, but that
    /// is a mode this library does not have.
    func testUnencryptedPeerRefusesKeyMaterial() throws {
        let receiver = SrtSocketContext(encrypted: false, socketId: 2, peerSocketId: 1, synCookie: 0)
        receiver.activate(now: 0)

        let request = try SrtEncryption(passphrase: "correct horse battery").keyMaterial
        let sent = feed(receiver, .packet(keyMaterialRequest(request)))

        XCTAssertTrue(sent.isEmpty, "nothing goes back")
        XCTAssertEqual(receiver.statistics.keyMaterialReceived, 1)
        XCTAssertEqual(receiver.statistics.keyMaterialRejected, 1)
    }

    // MARK: Helpers

    /// Socket 2 as the handshake leaves it: holding the keys the peer offered.
    private func makeKeyedReceiver(for senderKeys: SrtEncryption, passphrase: String) throws -> SrtSocketContext {
        let receiver = SrtSocketContext(encrypted: true, socketId: 2, peerSocketId: 1, synCookie: 0)
        receiver.encryption = try SrtEncryption.respond(toKeyMaterial: senderKeys.keyMaterial, passphrase: passphrase).get()
        receiver.ownInitialSequenceNumber = 500
        receiver.initialPacketSequenceNumber = 100
        /// No latency, so a packet is released as it arrives.
        receiver.receiveLatencyMilliseconds = 0
        receiver.peerLatencyMilliseconds = 0
        receiver.activate(now: 0)
        return receiver
    }

    /// A KMREQ as it travels after the handshake: a user-defined control
    /// packet of subtype 3 for socket 2, then the key material.
    private func keyMaterialRequest(_ material: Data) -> SrtPacket {
        SrtPacket(field1: ControlTypes.userDefined.asField | 3, socketID: 2, contents: material)
    }

    /// Runs one event through a socket at the time given and returns the
    /// datagrams it sent, each as header and body together.
    private func feed(_ socket: SrtSocketContext, _ event: SrtSocketEvent, now: UInt32 = 0, deliver: (Data) -> Void = { _ in }) -> [Data] {
        var sent: [Data] = []

        socket.handle(event: event, now: now, header: .blank,
                      send: { packet, body in sent.append(packet.data.prefix(16) + body) }) { deliver($0.payload) }
        return sent
    }
}
