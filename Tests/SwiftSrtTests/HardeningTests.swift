import XCTest
@testable import SwiftSrt

/// Covers the hardening classes libsrt addressed in 1.5.5 to 1.5.7, checked
/// against this implementation: KM length validation, minimum MSS and the other
/// handshake fields libsrt checks, DROPREQ range validation, ACK and NAK
/// validation in the frame and in the engine, and handshake state rollback
/// from late or forged packets.
///
/// The engine tests feed a socket the datagram as it arrives on the wire and
/// look at what it sends back. What they expect is what libsrt 1.5.7 does with
/// the same bytes, read from its source or measured against srt-live-transmit;
/// where this implementation is stricter than libsrt the test says so.
final class HardeningTests: XCTestCase {

    private let peerIp = "10.0.0.9"

    // MARK: Handshake state rollback

    /// A duplicate or replayed conclusion request must not crash an established
    /// listener, and must not roll it back out of the active state.
    func testLateConclusionRequestDoesNotDisturbActiveListener() throws {
        let synCookie: UInt32 = 0x1A2B3C4D

        let listener = SrtListenerContext(
            srtSocketID: 0x0A0B0C0D,
            peerSocketID: 0x11223344,
            initialPacketSequenceNumber: 0,
            synCookie: synCookie,
            peerIpAddress: peerIp.ipStringToData!,
            encrypted: false
        )

        _ = listener.start()

        let conclusion = SrtHandshake.makeConclusionRequest(
            srtSocketID: 0x11223344,
            initialPacketSequenceNumber: 0,
            synCookie: synCookie,
            peerIpAddress: peerIp.ipStringToData!,
            extensions: [.handshakeRequest: hsreq()]
        )

        let first = listener.handleHandshake(handshake: conclusion)
        XCTAssertEqual(listener.state, .active)
        XCTAssertEqual(first.sockets.count, 1)

        // A replay of the same packet must be absorbed, not acted on twice.
        let replay = listener.handleHandshake(handshake: conclusion) + listener.handleHandshake(handshake: conclusion)

        XCTAssertEqual(listener.state, .active, "an established listener must not roll back")
        XCTAssertTrue(replay.sockets.isEmpty, "a replayed conclusion must not create a second socket")
    }

    /// A late induction request arriving after the connection is up must not
    /// restart the handshake.
    func testLateInductionRequestDoesNotRollBackListener() throws {
        let synCookie: UInt32 = 0x1A2B3C4D

        let listener = SrtListenerContext(
            srtSocketID: 0x0A0B0C0D,
            peerSocketID: 0x11223344,
            initialPacketSequenceNumber: 0,
            synCookie: synCookie,
            peerIpAddress: peerIp.ipStringToData!,
            encrypted: false
        )

        _ = listener.start()
        let established = listener.handleHandshake(handshake: SrtHandshake.makeConclusionRequest(
            srtSocketID: 0x11223344,
            initialPacketSequenceNumber: 0,
            synCookie: synCookie,
            peerIpAddress: peerIp.ipStringToData!,
            extensions: [.handshakeRequest: hsreq()]
        ))

        XCTAssertEqual(listener.state, .active)
        XCTAssertEqual(established.sockets.count, 1)

        let late = listener.handleHandshake(handshake: SrtHandshake.makeInductionRequest(
            srtSocketID: 0x11223344,
            serverIpAddress: peerIp.ipStringToData!
        ))

        XCTAssertEqual(listener.state, .active, "a late induction must not reopen the handshake")
        XCTAssertTrue(late.sockets.isEmpty)
    }

    /// The caller must likewise absorb a duplicated conclusion response.
    func testLateConclusionResponseDoesNotDisturbActiveCaller() throws {
        let caller = SrtCallerContext(
            srtSocketID: 0x11223344,
            initialPacketSequenceNumber: 0,
            synCookie: 0,
            peerIpAddress: "10.0.0.1".ipStringToData!,
            encrypted: false
        )

        _ = caller.start()

        _ = caller.handleHandshake(handshake: SrtHandshake.makeInductionResponse(
            srtSocketID: 0x0A0B0C0D,
            initialPacketSequenceNumber: 0,
            synCookie: 0x1A2B3C4D,
            peerIpAddress: "10.0.0.1".ipStringToData!
        ))

        let response = SrtHandshake.makeConclusionResponse(
            srtSocketID: 0x0A0B0C0D,
            initialPacketSequenceNumber: 0,
            synCookie: 0,
            peerIpAddress: "10.0.0.1".ipStringToData!, latency: NegotiatedLatency(own: 120)
        )

        let first = caller.handleHandshake(handshake: response)
        XCTAssertEqual(caller.state, .active)
        XCTAssertEqual(first.sockets.count, 1)

        let replay = caller.handleHandshake(handshake: response)

        XCTAssertEqual(caller.state, .active, "an established caller must not roll back")
        XCTAssertTrue(replay.sockets.isEmpty, "a replayed response must not create a second socket")
    }

    /// libsrt's induction response carries the caller's own ID in the SRT Socket
    /// ID field; the listener's real ID arrives with the conclusion response and
    /// must be the one the socket addresses.
    func testCallerTakesPeerIdFromConclusionResponse() throws {
        let caller = SrtCallerContext(
            srtSocketID: 0x11223344,
            initialPacketSequenceNumber: 0,
            synCookie: 0,
            peerIpAddress: "10.0.0.1".ipStringToData!,
            encrypted: false
        )

        _ = caller.start()

        _ = caller.handleHandshake(handshake: SrtHandshake.makeInductionResponse(
            srtSocketID: 0x11223344, // libsrt echoes the caller's ID here
            initialPacketSequenceNumber: 0,
            synCookie: 0x1A2B3C4D,
            peerIpAddress: "10.0.0.1".ipStringToData!
        ))

        let established = caller.handleHandshake(handshake: SrtHandshake.makeConclusionResponse(
            srtSocketID: 0x0A0B0C0D, // the accepted socket's real ID
            initialPacketSequenceNumber: 0,
            synCookie: 0,
            peerIpAddress: "10.0.0.1".ipStringToData!, latency: NegotiatedLatency(own: 120)
        ))

        let socket = try XCTUnwrap(established.sockets.first)
        XCTAssertEqual(socket.socketId, 0x11223344)
        XCTAssertEqual(socket.peerSocketId, 0x0A0B0C0D, "replies must go to the accepted socket, not to ourselves")
    }

    // MARK: Minimum MSS

    /// An undersized MTU would size payload buffers to nothing. Reject it at the
    /// handshake rather than carrying it into buffer allocation.
    func testUndersizedMtuIsRejected() throws {
        for mtu: UInt32 in [0, 1, 63, SrtHandshake.minimumTransmissionUnitSize - 1] {
            let handshake = SrtHandshake(
                hsVersion: .version5,
                encryptionField: 0,
                extensionField: 1,
                initialPacketSequenceNumber: 1,
                maximumTransmissionUnitSize: mtu,
                maximumFlowWindowSize: 8192,
                handshakeType: .conclusion,
                srtSocketID: 0x11223344,
                synCookie: 1,
                peerIPAddress: peerIp.ipStringToData!
            )

            XCTAssertFalse(handshake.hasUsableTransmissionParameters, "MTU \(mtu) must be rejected")
        }
    }

    func testTypicalMtuIsAccepted() throws {
        let handshake = SrtHandshake.makeConclusionRequest(
            srtSocketID: 0x11223344,
            initialPacketSequenceNumber: 1,
            synCookie: 1,
            peerIpAddress: peerIp.ipStringToData!,
            extensions: [.handshakeRequest: hsreq()]
        )

        XCTAssertTrue(handshake.hasUsableTransmissionParameters)
    }

    /// A listener must not establish a connection on an unusable MTU.
    func testListenerRejectsUndersizedMtu() throws {
        let synCookie: UInt32 = 0x1A2B3C4D

        let listener = SrtListenerContext(
            srtSocketID: 0x0A0B0C0D,
            peerSocketID: 0x11223344,
            initialPacketSequenceNumber: 0,
            synCookie: synCookie,
            peerIpAddress: peerIp.ipStringToData!,
            encrypted: false
        )

        _ = listener.start()

        let outcome = listener.handleHandshake(handshake: SrtHandshake(
            hsVersion: .version5,
            encryptionField: 0,
            extensionField: 1,
            initialPacketSequenceNumber: 0,
            maximumTransmissionUnitSize: 16, // far below a usable payload
            maximumFlowWindowSize: 8192,
            handshakeType: .conclusion,
            srtSocketID: 0x11223344,
            synCookie: synCookie,
            peerIPAddress: peerIp.ipStringToData!,
            extensions: [.handshakeRequest: hsreq()]
        ))

        XCTAssertTrue(outcome.sockets.isEmpty, "an unusable MTU must not establish a connection")
    }

    // MARK: Initial sequence number and flow window

    /// libsrt's CHandShake::valid() refuses an initial sequence number that is
    /// negative as a signed number, which is any value with the top bit set,
    /// and one equal to 0x7FFFFFFF, its m_iMaxSeqNo, as well.
    func testInitialSequenceNumberOutOfRangeIsRejected() throws {
        for isn: UInt32 in [0x8000_0005, 0xFFFF_FFFF, 0x7FFF_FFFF] {
            let handshake = try XCTUnwrap(SrtHandshake(data: conclusionRequest(isn: isn, flowWindow: 8192, cookie: 1)))
            XCTAssertEqual(handshake.initialPacketSequenceNumber, isn)
            XCTAssertFalse(handshake.hasUsableTransmissionParameters, "ISN \(String(isn, radix: 16)) must be rejected")
        }

        for isn: UInt32 in [0, 0x3039, 0x7FFF_FFFE] {
            let handshake = try XCTUnwrap(SrtHandshake(data: conclusionRequest(isn: isn, flowWindow: 8192, cookie: 1)))
            XCTAssertTrue(handshake.hasUsableTransmissionParameters, "ISN \(String(isn, radix: 16)) must be accepted")
        }
    }

    /// The same function refuses a flow window of fewer than two packets.
    func testFlowWindowBelowTwoIsRejected() throws {
        for window: UInt32 in [0, 1] {
            let handshake = try XCTUnwrap(SrtHandshake(data: conclusionRequest(isn: 0x3039, flowWindow: window, cookie: 1)))
            XCTAssertFalse(handshake.hasUsableTransmissionParameters, "flow window \(window) must be rejected")
        }

        for window: UInt32 in [2, 8192] {
            let handshake = try XCTUnwrap(SrtHandshake(data: conclusionRequest(isn: 0x3039, flowWindow: window, cookie: 1)))
            XCTAssertTrue(handshake.hasUsableTransmissionParameters, "flow window \(window) must be accepted")
        }
    }

    /// srt-live-transmit 1.5.7 sends nothing back for these and accepts
    /// nothing; its log says ROGUE HS RECEIVED. A socket built on such a
    /// sequence number never delivers a packet, and its ACKs and NAKs carry
    /// values outside the sequence space.
    func testListenerIgnoresConclusionWithUnusableSequenceOrWindow() throws {
        let synCookie: UInt32 = 0x1A2B3C4D

        for (isn, window): (UInt32, UInt32) in [(0x8000_0005, 8192), (0x7FFF_FFFF, 8192), (0x3039, 1)] {
            let listener = SrtListenerContext(
                srtSocketID: 0x0A0B0C0D,
                peerSocketID: 0x0BADF00D,
                initialPacketSequenceNumber: 0,
                synCookie: synCookie,
                peerIpAddress: peerIp.ipStringToData!,
                encrypted: false
            )

            _ = listener.start()

            let request = try XCTUnwrap(SrtHandshake(data: conclusionRequest(isn: isn, flowWindow: window, cookie: synCookie)))
            let outcome = listener.handleHandshake(handshake: request)

            XCTAssertTrue(outcome.isEmpty, "ISN \(String(isn, radix: 16)), window \(window): no answer and no socket")
            XCTAssertEqual(listener.state, .inductionResponding, "and the listener still waits for a conclusion it can use")
        }

        /// The same bytes with values libsrt accepts, so the cases above are
        /// refused for the field they change and for nothing else.
        let listener = SrtListenerContext(
            srtSocketID: 0x0A0B0C0D,
            peerSocketID: 0x0BADF00D,
            initialPacketSequenceNumber: 0,
            synCookie: synCookie,
            peerIpAddress: peerIp.ipStringToData!,
            encrypted: false
        )

        _ = listener.start()

        let request = try XCTUnwrap(SrtHandshake(data: conclusionRequest(isn: 0x3039, flowWindow: 8192, cookie: synCookie)))
        let outcome = listener.handleHandshake(handshake: request)

        XCTAssertEqual(outcome.sockets.count, 1)
        XCTAssertEqual(outcome.sockets.first?.initialPacketSequenceNumber, 0x3039)
    }

    // MARK: Key material length validation

    /// Every KM length is peer supplied. None of them may drive an unchecked read.
    func testKeyMaterialRejectsOversizedLengths() throws {
        // A 16 byte buffer that claims a 255-word salt and a 255-word key.
        var bytes = Data(repeating: 0, count: 16)
        bytes[13] = 0xFF // salt length in four-byte words
        bytes[14] = 0xFF // key length in four-byte words
        bytes[3] = 0x03  // KK = both keys

        XCTAssertNil(KeyMaterialFrame(bytes), "a KM message must not outrun its buffer")
    }

    func testKeyMaterialRejectsTruncatedBuffer() throws {
        for count in 0..<15 {
            XCTAssertNil(KeyMaterialFrame(Data(repeating: 0, count: count)), "count \(count)")
        }
    }

    /// Whatever a peer sends, reading the fields must not trap or over-read.
    func testKeyMaterialSurvivesArbitraryInput() throws {
        for seed in 0..<256 {
            var bytes = Data(repeating: UInt8(seed), count: 32)
            bytes[13] = UInt8(seed)
            bytes[14] = UInt8((seed &* 7) & 0xFF)

            if let frame = KeyMaterialFrame(bytes) {
                // Accessing every variable-length field must stay in bounds.
                XCTAssertLessThanOrEqual(frame.salt.count + frame.wrappedKey.count, bytes.count)
            }
        }
    }

    // MARK: DROPREQ ranges

    func testDropRequestRejectsReversedRange() throws {
        let reversed = makeDropRequest(first: 5000, last: 100)
        XCTAssertNil(MessageDropRequestFrame(reversed), "a reversed range must be rejected")
    }

    func testDropRequestRejectsImplausibleDistance() throws {
        let absurd = makeDropRequest(first: 0, last: 0x7FFFFFFE)
        XCTAssertNil(MessageDropRequestFrame(absurd), "an oversized range must be rejected")
    }

    func testDropRequestAcceptsOrderedRange() throws {
        let ordered = makeDropRequest(first: 100, last: 164)
        let frame = try XCTUnwrap(MessageDropRequestFrame(ordered))

        XCTAssertEqual(frame.firstSequenceNumber, 100)
        XCTAssertEqual(frame.lastSequenceNumber, 164)
    }

    /// Sequence numbers wrap at 0x7FFFFFFF, so a range from 0x7FFFFFFE to 2
    /// runs forwards and is five packets long. libsrt judges the range with
    /// CSeqNo::seqoff, which knows about the wrap (core.cpp, processCtrlDropReq).
    func testDropRequestAcceptsRangeAcrossSequenceWrap() throws {
        let request = hex("80070000 00000000 00000000 00000002 7ffffffe 00000002")
        XCTAssertEqual(request, makeDropRequest(first: 0x7FFF_FFFE, last: 2, message: 0, destination: 2))

        let frame = try XCTUnwrap(MessageDropRequestFrame(request))

        XCTAssertEqual(frame.firstSequenceNumber, 0x7FFF_FFFE)
        XCTAssertEqual(frame.lastSequenceNumber, 2)
    }

    func testDropRequestRejectsReversedRangeAcrossSequenceWrap() throws {
        let reversed = makeDropRequest(first: 2, last: 0x7FFF_FFFE)
        XCTAssertNil(MessageDropRequestFrame(reversed), "from 2 back to 0x7FFFFFFE is four packets backwards")
    }

    /// The bound on the length of a range is ours and tighter than libsrt's,
    /// because the receiver buffer walks the range.
    func testDropRequestRangeIsBounded() throws {
        let longest = makeDropRequest(first: 0, last: 1 << 20)
        XCTAssertNotNil(MessageDropRequestFrame(longest))

        let tooLong = makeDropRequest(first: 0, last: (1 << 20) + 1)
        XCTAssertNil(MessageDropRequestFrame(tooLong), "an oversized range must be rejected")

        let acrossWrap = makeDropRequest(first: 0x7FFF_FFFE, last: (1 << 20) + 1)
        XCTAssertNil(MessageDropRequestFrame(acrossWrap), "and so must one that is oversized across the wrap")
    }

    /// libsrt takes any body of eight bytes or more and reads the first two
    /// words of it.
    func testDropRequestSizes() throws {
        let longer = makeDropRequest(first: 114, last: 118) + Data(repeating: 0, count: 4)
        let frame = try XCTUnwrap(MessageDropRequestFrame(longer), "28 bytes")

        XCTAssertEqual(frame.firstSequenceNumber, 114)
        XCTAssertEqual(frame.lastSequenceNumber, 118)

        XCTAssertNil(MessageDropRequestFrame(makeDropRequest(first: 114, last: 118).prefix(23)), "23 bytes")
    }

    /// The whole path, which is where this went wrong: the buffer handled the
    /// wrap and the parser in front of it did not, so the request never
    /// reached the buffer and the receiver kept asking.
    func testDropRequestAcrossSequenceWrapStopsTheNak() throws {
        let receiver = SrtSocketContext(encrypted: false, socketId: 2, peerSocketId: 1, synCookie: 0)
        receiver.initialPacketSequenceNumber = 0x7FFF_FFF0
        receiver.ownInitialSequenceNumber = 500
        /// Long enough that nothing here is dropped as too late.
        receiver.receiveLatencyMilliseconds = 2000
        receiver.peerLatencyMilliseconds = 2000
        receiver.activate(now: 0)

        var sent: [Data] = []
        for sequence in UInt32(0x7FFF_FFF0)...UInt32(0x7FFF_FFFD) {
            sent += feed(receiver, .packet(dataPacket(sequence)))
        }

        /// 0x7FFFFFFE, 0x7FFFFFFF, 0, 1 and 2 are lost.
        sent += feed(receiver, .packet(dataPacket(3)))

        XCTAssertEqual(bodies(of: .negativeAcknowledgement, in: sent), [hex("fffffffe 00000002")])

        /// The sender's answer for packets it no longer holds.
        let request = hex("80070000 00000000 00000000 00000002 7ffffffe 00000002")
        _ = feed(receiver, .packet(SrtPacket(data: request)))

        XCTAssertEqual(receiver.statistics.dropRequestsReceived, 1)

        /// Well past the NAK interval, when anything still on the loss list
        /// is asked for again.
        let later = feed(receiver, .tick, now: 500_000) + feed(receiver, .tick, now: 1_000_000)

        XCTAssertTrue(bodies(of: .negativeAcknowledgement, in: later).isEmpty, "nothing is left to ask for")
        XCTAssertEqual(receiver.statistics.naksSent, 1)
    }

    // MARK: ACK validation

    func testAcknowledgementRejectsTruncatedBuffer() throws {
        for count in stride(from: 0, to: 44, by: 4) {
            XCTAssertNil(AcknowledgementFrame(Data(repeating: 0, count: count)), "count \(count)")
        }
    }

    /// A sequence number with the top bit set is out of the valid 31-bit range.
    func testAcknowledgementRejectsOutOfRangeSequenceNumber() throws {
        var bytes = Data(repeating: 0, count: 44)
        bytes[0] = 0x80
        bytes[1] = 0x02 // acknowledgement control type
        // Last acknowledged packet sequence number, bytes 16..20, top bit set.
        bytes[16] = 0xFF
        bytes[17] = 0xFF
        bytes[18] = 0xFF
        bytes[19] = 0xFF

        XCTAssertNil(AcknowledgementFrame(bytes), "a 32-bit sequence number is out of range")
    }

    // MARK: ACK validation in the engine

    /// The two tests above show the frame refusing an ACK. The engine has to
    /// refuse it too: it used to read the sequence number for itself whenever
    /// the frame would not parse, top bit masked off, and release the send
    /// buffer on it. In each test below the sender holds 500...509.
    ///
    /// libsrt ignores an ACK whose sequence number has the top bit set before
    /// it does anything else with it, full or light (core.cpp, processCtrlAck).
    func testAckWithSequenceOutOfRangeIsIgnored() throws {
        let acks = [
            "80020000 00000001 00000000 00000002 800001f9 000003e8 000001f4 00002000 00000000 00000000 00000000",
            "80020000 00000000 00000000 00000002 800001f9"
        ]

        for ack in acks {
            let sender = makeSender()
            let sent = feed(sender, .packet(SrtPacket(data: hex(ack))))

            XCTAssertEqual(sender.statistics.send.acknowledged, 0, ack)
            XCTAssertEqual(sender.statistics.acksReceived, 1, ack)
            XCTAssertEqual(sender.statistics.acksIgnored, 1, ack)
            XCTAssertTrue(sent.isEmpty, "an ACK that is not taken gets no ACKACK: \(ack)")
        }
    }

    /// libsrt takes an ACK body of four bytes or of sixteen and more, and no
    /// control body that is not whole words.
    func testAckOfUnknownSizeIsIgnored() throws {
        let acks = [
            "80020000 00000000 00000000 00000002 000001f9 00000000",
            "80020000 00000000 00000000 00000002 000001f9 000003e8 000001f4",
            "80020000 00000003 00000000 00000002 000001f9 000003e8 000001f4 00002000 00"
        ]

        for ack in acks {
            let sender = makeSender()
            let sent = feed(sender, .packet(SrtPacket(data: hex(ack))))

            XCTAssertEqual(sender.statistics.send.acknowledged, 0, ack)
            XCTAssertEqual(sender.statistics.acksIgnored, 1, ack)
            XCTAssertTrue(sent.isEmpty, ack)
        }
    }

    /// Stricter than libsrt, which makes this check for full and small ACKs
    /// only, after it has released the buffer, and then breaks the
    /// connection. Here an ACK for 8192 when the next packet to send is 510
    /// is left alone, whatever its size, and the socket stays up.
    func testAckBeyondWhatWasSentIsLeftAlone() throws {
        let acks = [
            "80020000 00000000 00000000 00000002 00002000",
            "80020000 00000007 00000000 00000002 00002000 000003e8 000001f4 00002000 00000000 00000000 00000000",
            "80020000 00000000 00000000 00000002 000001ff"
        ]

        for ack in acks {
            let sender = makeSender()
            let sent = feed(sender, .packet(SrtPacket(data: hex(ack))))

            XCTAssertEqual(sender.statistics.send.acknowledged, 0, ack)
            XCTAssertEqual(sender.statistics.acksIgnored, 1, ack)
            XCTAssertEqual(sender.statistics.peerAvailableBuffer, 0, "nothing else in it is taken either: \(ack)")
            XCTAssertTrue(sent.isEmpty, ack)

            /// The packets are still there to send again.
            let again = feed(sender, .packet(SrtPacket(data: hex("80030000 00000000 00000000 00000002 800001f4 000001fd"))))
            XCTAssertEqual(dataPackets(in: again).map(\.packetSequenceNumber), Array(500...509), ack)
        }
    }

    /// The three kinds of ACK libsrt sends must all still be taken: the rules
    /// above are no use if they refuse a real one.
    func testLightSmallAndFullAcksAreApplied() throws {
        /// Light: the sequence number alone, no ACK number, no answer.
        let light = makeSender()
        let afterLight = feed(light, .packet(SrtPacket(data: hex("80020000 00000000 00000000 00000002 000001f9"))))

        XCTAssertEqual(light.statistics.send.acknowledged, 5)
        XCTAssertEqual(light.statistics.acksIgnored, 0)
        XCTAssertTrue(afterLight.isEmpty)

        /// Small: the first four fields. libsrt gives it an ACK number and
        /// expects the ACKACK.
        let small = makeSender()
        let afterSmall = feed(small, .packet(SrtPacket(data: hex("80020000 00000003 00000000 00000002 000001f9 000003e8 000001f4 00002000"))))

        XCTAssertEqual(small.statistics.send.acknowledged, 5)
        XCTAssertEqual(small.statistics.acksIgnored, 0)
        XCTAssertEqual(afterSmall.count, 1)
        XCTAssertEqual(afterSmall.first?.prefix(8), hex("80060000 00000003"), "one ACKACK carrying the ACK number")

        /// Full, and for exactly the next sequence to send, which is the
        /// furthest a true ACK can reach.
        let full = makeSender()
        let afterFull = feed(full, .packet(SrtPacket(data: hex("80020000 00000004 00000000 00000002 000001fe 000003e8 000001f4 00002000 00000000 00000000 00000000"))))

        XCTAssertEqual(full.statistics.send.acknowledged, 10)
        XCTAssertEqual(full.statistics.acksIgnored, 0)
        XCTAssertEqual(full.statistics.peerRttMicroseconds, 1000)
        XCTAssertEqual(full.statistics.peerAvailableBuffer, 8192)
        XCTAssertEqual(afterFull.first?.prefix(8), hex("80060000 00000004"))
    }

    /// Ten packets from 0x7FFFFFFD end at 6, so the ACK that covers them all
    /// names 7, which as a plain number is far below the first of them.
    func testAckAcrossSequenceWrapIsApplied() throws {
        let sender = makeSender(initialSequence: 0x7FFF_FFFD)
        _ = feed(sender, .packet(SrtPacket(data: hex("80020000 00000000 00000000 00000002 00000007"))))

        XCTAssertEqual(sender.statistics.send.acknowledged, 10)
        XCTAssertEqual(sender.statistics.acksIgnored, 0)

        let beyond = makeSender(initialSequence: 0x7FFF_FFFD)
        _ = feed(beyond, .packet(SrtPacket(data: hex("80020000 00000000 00000000 00000002 00000008"))))

        XCTAssertEqual(beyond.statistics.send.acknowledged, 0)
        XCTAssertEqual(beyond.statistics.acksIgnored, 1)
    }

    // MARK: NAK validation in the engine

    /// One NAK naming 500...509 over and over: 182 times fills the largest
    /// datagram the connection passes on, and 185 times is what the engine
    /// was first probed with. libsrt's sender loss list keeps a sequence once
    /// however often it is named (list.cpp, CSndLossList::insert), and
    /// srt-live-transmit 1.5.7 answered a NAK naming 60 packets 182 times
    /// with 60 packets. Each mention used to be sent again: 1850 packets for
    /// the ten held here.
    func testPacketsNamedManyTimesInOneNakAreSentOnce() throws {
        for (times, size) in [(182, 1472), (185, 1496)] {
            let sender = makeSender()

            var nak = hex("80030000 00000000 00000000 00000002")
            for _ in 0..<times {
                nak += hex("800001f4 000001fd")
            }
            XCTAssertEqual(nak.count, size)

            let sent = feed(sender, .packet(SrtPacket(data: nak)))
            let packets = dataPackets(in: sent)

            XCTAssertEqual(sent.count, 10, "ten data packets and nothing else")
            XCTAssertEqual(packets.map(\.packetSequenceNumber), Array(500...509))
            XCTAssertTrue(packets.allSatisfy(\.retransmittedFlag))
            XCTAssertEqual(sender.statistics.send.retransmitted, 10)
            XCTAssertEqual(sender.statistics.dropRequestsSent, 0)
            XCTAssertEqual(sender.statistics.naksIgnored, 0)
        }
    }

    func testOverlappingRangesInOneNakAreSentOnce() throws {
        let sender = makeSender()
        let nak = hex("80030000 00000000 00000000 00000002 800001f4 000001f8 800001f7 000001fd")

        let packets = dataPackets(in: feed(sender, .packet(SrtPacket(data: nak))))

        XCTAssertEqual(packets.map(\.packetSequenceNumber), Array(500...509), "500...504, then what 503...509 adds")
        XCTAssertEqual(sender.statistics.send.retransmitted, 10)
    }

    /// The sender has let go of 500...504 and holds 505...514. A NAK naming
    /// 500...514 twice must not end in a DROPREQ that covers packets the first
    /// mention has just sent again, or the receiver throws them away.
    func testRepeatedRangeDoesNotDropWhatWasJustSent() throws {
        let sender = makeSender(packets: 15)
        _ = feed(sender, .packet(SrtPacket(data: hex("80020000 00000000 00000000 00000002 000001f9"))))
        XCTAssertEqual(sender.statistics.send.acknowledged, 5)

        let nak = hex("80030000 00000000 00000000 00000002 800001f4 00000202 800001f4 00000202")
        let sent = feed(sender, .packet(SrtPacket(data: nak)))

        XCTAssertEqual(dataPackets(in: sent).map(\.packetSequenceNumber), Array(505...514))
        XCTAssertEqual(sender.statistics.send.retransmitted, 10)

        let dropped = bodies(of: .dropRequest, in: sent)
        XCTAssertFalse(dropped.isEmpty)
        for body in dropped {
            XCTAssertEqual(body, hex("000001f4 000001f8"), "each DROPREQ is for 500...504 and nothing more")
        }
    }

    /// The rule is for one NAK. The next NAK for the same packets is a new
    /// request, and libsrt answers it as well.
    func testPacketsNamedInTwoNaksAreSentTwice() throws {
        let sender = makeSender()
        let nak = hex("80030000 00000000 00000000 00000002 800001f4 000001fd")

        let first = dataPackets(in: feed(sender, .packet(SrtPacket(data: nak))))
        let second = dataPackets(in: feed(sender, .packet(SrtPacket(data: nak))))

        XCTAssertEqual(first.map(\.packetSequenceNumber), Array(500...509))
        XCTAssertEqual(second.map(\.packetSequenceNumber), Array(500...509))
        XCTAssertEqual(sender.statistics.send.retransmitted, 20)
    }

    /// libsrt takes none of these three: a range beyond the last packet sent,
    /// a range marker that is the last word of the list, and a range that
    /// runs backwards (core.cpp, processCtrlLossReport). It then breaks the
    /// connection; this socket counts the NAK and stays up. The first used to
    /// be answered with a DROPREQ for packets that did not exist yet, the
    /// second with a retransmission of 501.
    func testNakThatCannotBeTrueIsIgnored() throws {
        let naks = [
            "80030000 00000000 00000000 00000002 80000258 000002bc",
            "80030000 00000000 00000000 00000002 800001f5",
            "80030000 00000000 00000000 00000002 800001fc 000001f6"
        ]

        for nak in naks {
            let sender = makeSender()
            let sent = feed(sender, .packet(SrtPacket(data: hex(nak))))

            XCTAssertTrue(sent.isEmpty, nak)
            XCTAssertEqual(sender.statistics.naksReceived, 1, nak)
            XCTAssertEqual(sender.statistics.naksIgnored, 1, nak)
            XCTAssertEqual(sender.statistics.send.retransmitted, 0, nak)
            XCTAssertEqual(sender.statistics.dropRequestsSent, 0, nak)
        }
    }

    /// The newest packet sent is 509. That one can be lost; 510 cannot.
    func testNakReachesAsFarAsTheNewestPacketSent() throws {
        let sender = makeSender()
        let beyond = feed(sender, .packet(SrtPacket(data: hex("80030000 00000000 00000000 00000002 000001fe"))))

        XCTAssertTrue(beyond.isEmpty)
        XCTAssertEqual(sender.statistics.naksIgnored, 1)

        let newest = feed(sender, .packet(SrtPacket(data: hex("80030000 00000000 00000000 00000002 000001fd"))))

        XCTAssertEqual(dataPackets(in: newest).map(\.packetSequenceNumber), [509])
        XCTAssertEqual(newest.count, 1)
        XCTAssertEqual(sender.statistics.naksIgnored, 1, "still the one from before")
    }

    /// A range that starts before the send buffer does: 495...499 are from
    /// before this socket's first packet, 500...504 are held. libsrt answers
    /// the part before its last ACK with one DROPREQ and queues the rest.
    func testNakRangeStartingBeforeTheBufferIsSplit() throws {
        let sender = makeSender()
        let sent = feed(sender, .packet(SrtPacket(data: hex("80030000 00000000 00000000 00000002 800001ef 000001f8"))))

        XCTAssertEqual(bodies(of: .dropRequest, in: sent), [hex("000001ef 000001f3")])
        XCTAssertEqual(dataPackets(in: sent).map(\.packetSequenceNumber), Array(500...504))
        XCTAssertEqual(sent.count, 6)
        XCTAssertEqual(sender.statistics.naksIgnored, 0)

        /// The DROPREQ as it goes out: no message number, then the range.
        XCTAssertEqual(sent.first?.prefix(8), hex("80070000 00000000"))
    }

    /// Packets the sender gave up on before the NAK came are answered with a
    /// DROPREQ, as libsrt does, and without a walk through the range.
    func testNakForPacketsNoLongerHeldIsAnsweredWithDropRequest() throws {
        let sender = makeSender()
        _ = feed(sender, .packet(SrtPacket(data: hex("80020000 00000000 00000000 00000002 000001fe"))))
        XCTAssertEqual(sender.statistics.send.acknowledged, 10)

        let sent = feed(sender, .packet(SrtPacket(data: hex("80030000 00000000 00000000 00000002 800001f4 000001fd"))))

        XCTAssertEqual(bodies(of: .dropRequest, in: sent), [hex("000001f4 000001fd")])
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sender.statistics.naksIgnored, 0)
    }

    /// What was decoded before the entry that cannot be true stays answered;
    /// libsrt leaves its loop at that entry and keeps what it had queued.
    func testNakIsAnsweredUpToTheEntryThatCannotBeTrue() throws {
        let sender = makeSender()
        let nak = hex("80030000 00000000 00000000 00000002 000001f6 80000258 000002bc 000001f7")
        let sent = feed(sender, .packet(SrtPacket(data: nak)))

        XCTAssertEqual(dataPackets(in: sent).map(\.packetSequenceNumber), [502])
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sender.statistics.naksIgnored, 1)
    }

    /// 185 ranges of 8192 packets each, none of them sent, as the engine
    /// was first probed with. It used to cost a walk of a million and a half
    /// sequence numbers and 185 DROPREQs.
    func testNakFullOfRangesNeverSentCostsNothing() throws {
        let sender = makeSender()

        var nak = hex("80030000 00000000 00000000 00000002")
        for index in 0..<185 {
            let first = UInt32(10_000 + index * 8192)
            nak.append(contentsOf: (first | 0x8000_0000).bytes)
            nak.append(contentsOf: (first + 8191).bytes)
        }
        XCTAssertEqual(nak.count, 1496)

        let sent = feed(sender, .packet(SrtPacket(data: nak)))

        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(sender.statistics.naksIgnored, 1)
        XCTAssertEqual(sender.statistics.send.nakReferencesUnknown, 0, "nothing was looked up")
    }

    /// Before its first packet a socket has sent nothing that can be lost.
    /// libsrt starts with its last sent sequence one before the first.
    func testNakOnSocketThatHasSentNothingIsIgnored() throws {
        let naks = [
            "80030000 00000000 00000000 00000002 000001f4",
            "80030000 00000000 00000000 00000002 800001f4 000001fd"
        ]

        for nak in naks {
            let sender = makeSender(packets: 0)
            let sent = feed(sender, .packet(SrtPacket(data: hex(nak))))

            XCTAssertTrue(sent.isEmpty, nak)
            XCTAssertEqual(sender.statistics.naksIgnored, 1, nak)
        }
    }

    /// Ten packets from 0x7FFFFFFD are 0x7FFFFFFD, 0x7FFFFFFE, 0x7FFFFFFF and
    /// 0...6. A range across the wrap is a forward range.
    func testNakAcrossSequenceWrap() throws {
        let sender = makeSender(initialSequence: 0x7FFF_FFFD)
        let sent = feed(sender, .packet(SrtPacket(data: hex("80030000 00000000 00000000 00000002 fffffffe 00000002"))))

        XCTAssertEqual(dataPackets(in: sent).map(\.packetSequenceNumber), [0x7FFF_FFFE, 0x7FFF_FFFF, 0, 1, 2])
        XCTAssertEqual(sent.count, 5)
        XCTAssertEqual(sender.statistics.naksIgnored, 0)

        /// 6 is the newest, so 7 has not been sent, and neither has a range
        /// that ends there.
        for nak in ["80030000 00000000 00000000 00000002 00000007",
                    "80030000 00000000 00000000 00000002 fffffffe 00000007"] {
            let other = makeSender(initialSequence: 0x7FFF_FFFD)
            let ignored = feed(other, .packet(SrtPacket(data: hex(nak))))

            XCTAssertTrue(ignored.isEmpty, nak)
            XCTAssertEqual(other.statistics.naksIgnored, 1, nak)
        }
    }

    /// A NAK with one byte after its header. The loss list is read in whole
    /// words, so there is nothing in it and nothing to answer.
    func testNakWithPartOfAWordIsEmpty() throws {
        let nak = hex("80030000 00000000 00000000 00000002 aa")
        XCTAssertEqual(NegativeAckFrame(nak)?.lossList, [])

        let sender = makeSender()
        let sent = feed(sender, .packet(SrtPacket(data: nak)))

        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(sender.statistics.naksReceived, 1)
        XCTAssertEqual(sender.statistics.send.retransmitted, 0)
    }

    // MARK: Frames read from a slice

    /// A slice keeps the indices of the buffer it was cut from. Every frame
    /// reads its fields at offsets counted from zero, so handed the last part
    /// of a larger buffer seven of these trapped and the NAK frame returned a
    /// loss list made of the timestamp, the socket ID and the first entry.
    func testFramesParseFromASlice() throws {

        /// Eight bytes that belong to something else, then the frame.
        func slice(_ frame: Data) -> Data {
            let cut = (Data(repeating: 0xEE, count: 8) + frame).dropFirst(8)
            XCTAssertEqual(cut.startIndex, 8, "a slice that starts at zero would prove nothing")
            XCTAssertEqual(cut.count, frame.count)
            return cut
        }

        let ackAck = hex("80060000 00000005 00000000 00000002 00000000")
        let ackAckFrame = try XCTUnwrap(AckAckFrame(slice(ackAck)))
        XCTAssertTrue(ackAckFrame.isControl)
        XCTAssertEqual(ackAckFrame.controlType, 6)
        XCTAssertEqual(ackAckFrame.reserved, 0)
        XCTAssertEqual(ackAckFrame.acknowledgementNumber, 5)
        XCTAssertEqual(ackAckFrame.timestamp, 0)
        XCTAssertEqual(ackAckFrame.destinationSocketID, 2)
        XCTAssertEqual(ackAckFrame.data, ackAck)

        let ack = hex("80020000 00000004 0000c350 00000002 000001fe 000003e8 000001f4 00002000 00000019 0000001a 0000001b")
        let ackFrame = try XCTUnwrap(AcknowledgementFrame(slice(ack)))
        XCTAssertTrue(ackFrame.isControl)
        XCTAssertEqual(ackFrame.controlType, .acknowledgement)
        XCTAssertEqual(ackFrame.acknowledgementNumber, 4)
        XCTAssertEqual(ackFrame.timestamp, 50_000)
        XCTAssertEqual(ackFrame.destinationSocketID, 2)
        XCTAssertEqual(ackFrame.lastAcknowledgedPacketSequenceNumber, 510)
        XCTAssertEqual(ackFrame.rtt, 1000)
        XCTAssertEqual(ackFrame.rttVariance, 500)
        XCTAssertEqual(ackFrame.availableBufferSize, 8192)
        XCTAssertEqual(ackFrame.packetsReceivingRate, 25)
        XCTAssertEqual(ackFrame.estimatedLinkCapacity, 26)
        XCTAssertEqual(ackFrame.receivingRate, 27)

        let nak = hex("80030000 00000000 00000009 00000002 80000005 00000009 00000014")
        let nakFrame = try XCTUnwrap(NegativeAckFrame(slice(nak)))
        XCTAssertTrue(nakFrame.isControl)
        XCTAssertEqual(nakFrame.controlType, 3)
        XCTAssertEqual(nakFrame.timestamp, 9)
        XCTAssertEqual(nakFrame.destinationSocketID, 2)
        XCTAssertEqual(nakFrame.lossList, [0x8000_0005, 9, 20])

        let dropRequest = hex("80070000 00000001 00000000 00000002 00000064 000000a4")
        let dropFrame = try XCTUnwrap(MessageDropRequestFrame(slice(dropRequest)))
        XCTAssertEqual(dropFrame.controlType, 7)
        XCTAssertEqual(dropFrame.messageNumber, 1)
        XCTAssertEqual(dropFrame.destinationSocketID, 2)
        XCTAssertEqual(dropFrame.firstSequenceNumber, 100)
        XCTAssertEqual(dropFrame.lastSequenceNumber, 164)

        /// Sequence 500, a whole message, even key, sent again, message 7.
        let data = hex("000001f4 cc000007 00001388 00000002") + Data(repeating: 0x47, count: 188)
        let dataFrame = try XCTUnwrap(DataPacketFrame(slice(data)))
        XCTAssertTrue(dataFrame.isData)
        XCTAssertEqual(dataFrame.packetSequenceNumber, 500)
        XCTAssertEqual(dataFrame.packetPosition, 0b11)
        XCTAssertFalse(dataFrame.orderFlag)
        XCTAssertEqual(dataFrame.encryptionFlags, 0b01)
        XCTAssertTrue(dataFrame.retransmittedFlag)
        XCTAssertEqual(dataFrame.messageNumber, 7)
        XCTAssertEqual(dataFrame.timestamp, 5000)
        XCTAssertEqual(dataFrame.destinationSocketID, 2)
        XCTAssertEqual(dataFrame.payload, Data(repeating: 0x47, count: 188))

        let control = hex("ffff0003 00000011 00000022 00000002 12202901 00000000")
        let controlFrame = try XCTUnwrap(ControlPacketFrame(slice(control)))
        XCTAssertEqual(controlFrame.controlPacketType, .userDefined)
        XCTAssertEqual(controlFrame.controlType, 0x7FFF)
        XCTAssertEqual(controlFrame.subtype, 3)
        XCTAssertEqual(controlFrame.typeSpecificInformation, 0x11)
        XCTAssertEqual(controlFrame.timestamp, 0x22)
        XCTAssertEqual(controlFrame.destinationSocketID, 2)
        XCTAssertEqual(controlFrame.controlInformationField, hex("12202901 00000000"))

        let handshakeExtension = hex("00010507 000000bf 0078 00c8")
        let extensionFrame = try XCTUnwrap(HandshakeExtensionMessage(slice(handshakeExtension)))
        XCTAssertEqual(extensionFrame.srtVersion, 0x0001_0507)
        XCTAssertEqual(extensionFrame.srtFlags, 0xBF)
        XCTAssertEqual(extensionFrame.receiverTsbpdDelay, 120)
        XCTAssertEqual(extensionFrame.senderTsbpdDelay, 200)

        let packet = SrtPacket(data: slice(ack))
        XCTAssertFalse(packet.isData)
        XCTAssertEqual(packet.field1, 0x0002_0000)
        XCTAssertEqual(packet.field2, 4)
        XCTAssertEqual(packet.timestamp, 50_000)
        XCTAssertEqual(packet.destinationSocketID, 2)
        XCTAssertEqual(packet.contents, Data(ack.dropFirst(16)))

        let stamped = packet.stamped(0x0102_0304)
        XCTAssertEqual(stamped.timestamp, 0x0102_0304)
        XCTAssertEqual(stamped.data.prefix(8), ack.prefix(8))
        XCTAssertEqual(stamped.data.subdata(in: 8..<12), hex("01020304"))
        XCTAssertEqual(stamped.contents, Data(ack.dropFirst(16)))
    }

    // MARK: Handshake length

    /// libsrt refuses a handshake shorter than its 48 fixed bytes before it
    /// reads any of them (CHandShake::load_from). Nothing ahead of the parser
    /// checks the length, so a short one has to come back nil; reading a field
    /// past the end traps and takes every stream in the process with it.
    func testHandshakeRejectsTruncatedBuffer() throws {
        XCTAssertEqual(SrtHandshake.fixedSize, 48, "libsrt's CHandShake::m_iContentSize")

        for fill in [UInt8(0x00), UInt8(0xFF)] {
            for count in 0..<48 {
                XCTAssertNil(SrtHandshake(data: Data(repeating: fill, count: count)), "fill \(fill), count \(count)")
            }

            /// With the fixed part present the answer depends on what follows
            /// it. The point here is that the parser returns.
            for count in 48..<64 {
                _ = SrtHandshake(data: Data(repeating: fill, count: count))
            }
        }

        /// An induction request as srt-live-transmit 1.5.7 put it on the wire:
        /// the 16-byte header, then exactly 48 bytes. Dropping the header
        /// leaves a slice, and a slice keeps its parent's indices, so its first
        /// byte is not at zero.
        let datagram: [UInt8] = [
            0x80, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x38,  0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x04,  0x00, 0x00, 0x00, 0x02,  0x60, 0x11, 0xF0, 0x66,  0x00, 0x00, 0x05, 0xDC,
            0x00, 0x00, 0x20, 0x00,  0x00, 0x00, 0x00, 0x01,  0x03, 0x16, 0xB7, 0xC8,  0x00, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x00, 0x7F,  0x00, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00
        ]
        let body = Data(datagram).dropFirst(16)

        XCTAssertEqual(body.count, 48)
        XCTAssertEqual(body.startIndex, 16)

        let parsed = try XCTUnwrap(SrtHandshake(data: body))
        XCTAssertTrue(parsed.isInductionRequest)
        XCTAssertEqual(parsed.initialPacketSequenceNumber, 0x6011F066)
        XCTAssertEqual(parsed.maximumTransmissionUnitSize, 1500)
        XCTAssertEqual(parsed.maximumFlowWindowSize, 8192)
        XCTAssertEqual(parsed.srtSocketID, 0x0316B7C8)
        XCTAssertEqual(parsed.peerIPAddress, "127.0.0.1".ipStringToData)
        XCTAssertTrue(parsed.extensions.isEmpty)
    }

    /// Every prefix of a conclusion request is something a path can hand us.
    /// Short of the fixed part it is refused; past it the parser may keep the
    /// extensions that are whole or refuse the lot, but it always returns.
    func testTruncatedConclusionNeverTraps() throws {
        let extensions: [HandshakeExtensionTypes: Data] = [
            .handshakeRequest: hsreq(),
            .keyMaterialRequest: try SrtEncryption(passphrase: "correct horse battery").keyMaterial,
            .streamId: SrtCallerInductedState.encodeStreamId("input/live/test")
        ]

        let full = SrtHandshake.makeConclusionRequest(
            srtSocketID: 0x11223344,
            initialPacketSequenceNumber: 1,
            synCookie: 0x1A2B3C4D,
            peerIpAddress: peerIp.ipStringToData!,
            extensions: extensions
        ).data

        for count in 0..<full.count {
            let parsed = SrtHandshake(data: full.prefix(count))

            if count < 48 {
                XCTAssertNil(parsed, "count \(count)")
            }
        }

        let whole = try XCTUnwrap(SrtHandshake(data: full))
        XCTAssertEqual(whole.extensions, extensions)
    }

    // MARK: RTT range

    /// The smoothing is 32-bit arithmetic that traps on overflow, where libsrt
    /// does the same sums in a plain int. A sample has to be a believable round
    /// trip before it goes in.
    func testRttEstimatorIgnoresImplausibleSamples() throws {
        var rtt = RttEstimator()
        rtt.add(sample: 40_000)

        for sample: UInt32 in [0, RttEstimator.maximumSample + 1, 700_000_000, UInt32.max] {
            rtt.add(sample: sample)
        }

        XCTAssertEqual(rtt.rtt, 40_000)
        XCTAssertEqual(rtt.variance, 20_000)
        XCTAssertEqual(rtt.samples, 1, "a refused sample does not count as one")

        rtt.add(sample: 80_000)

        XCTAssertEqual(rtt.rtt, 45_000)
        XCTAssertEqual(rtt.variance, 25_000)
        XCTAssertEqual(rtt.nakInterval, 72_500)

        /// The largest sample still taken leaves room for every sum.
        var slowest = RttEstimator()
        for _ in 0..<4 {
            slowest.add(sample: RttEstimator.maximumSample)
        }
        slowest.add(sample: 1)

        XCTAssertEqual(slowest.samples, 5)
        XCTAssertLessThanOrEqual(slowest.rtt, RttEstimator.maximumSample)
        XCTAssertLessThanOrEqual(slowest.nakInterval, 25_000_000)
    }

    /// The RTT in an ACK is whatever the peer wrote there. Two ACKs were enough:
    /// one to seed the estimate with 700 s, and any other to multiply it by seven.
    func testPeerAckWithHugeRttDoesNotTrap() throws {
        let socket = SrtSocketContext(encrypted: false, socketId: 2, peerSocketId: 1, synCookie: 0)
        socket.initialPacketSequenceNumber = 100
        socket.ownInitialSequenceNumber = 500
        socket.activate(now: 0)
        var replies: [SrtPacket] = []

        for (number, rtt) in [(UInt32(1), UInt32(700_000_000)), (UInt32(2), UInt32(1_000))] {
            let ack = SrtPacket(data: makeAcknowledgement(number: number, sequence: 500, rtt: rtt))
            socket.handle(event: .packet(ack), now: 0, header: .blank,
                          send: { packet, _ in replies.append(packet) }) { _ in }
        }

        XCTAssertEqual(socket.statistics.acksReceived, 2)
        XCTAssertEqual(socket.statistics.peerRttMicroseconds, 1_000, "the peer's figure is still reported as it came")
        XCTAssertEqual(replies.map(\.field2), [1, 2], "both ACKs answered with an ACKACK")
    }

    // MARK: Helpers

    private func hsreq() -> Data {
        HandshakeExtensionMessage(
            srtVersion: SrtHandshake.srtLibraryVersion,
            srtFlags: SrtHandshake.defaultSrtFlags,
            receiverTsbpdDelay: 120,
            senderTsbpdDelay: 120
        ).data
    }

    /// A DROPREQ as libsrt lays it out: the message number in the header's
    /// second word, then the first and the last sequence number.
    private func makeDropRequest(first: UInt32, last: UInt32, message: UInt32 = 1, destination: UInt32 = 0xAABBCCDD) -> Data {
        var bytes = Data(capacity: 24)
        bytes.append(contentsOf: (UInt16(0x8000 | 7)).bytes) // control bit + DROPREQ
        bytes.append(contentsOf: UInt16(0).bytes)
        bytes.append(contentsOf: message.bytes)    // message number
        bytes.append(contentsOf: UInt32(0).bytes)  // timestamp
        bytes.append(contentsOf: destination.bytes)
        bytes.append(contentsOf: first.bytes)
        bytes.append(contentsOf: last.bytes)
        return bytes
    }

    /// A full ACK as libsrt lays it out: the header, then seven 32-bit fields
    /// with the RTT second (ACKD_RTT = 1).
    private func makeAcknowledgement(number: UInt32, sequence: UInt32, rtt: UInt32) -> Data {
        var bytes = Data(capacity: 44)
        bytes.append(contentsOf: (UInt16(0x8000 | 2)).bytes) // control bit + ACK
        bytes.append(contentsOf: UInt16(0).bytes)
        bytes.append(contentsOf: number.bytes)     // ACK number, echoed by the ACKACK
        bytes.append(contentsOf: UInt32(0).bytes)  // timestamp
        bytes.append(contentsOf: UInt32(2).bytes)  // destination socket
        bytes.append(contentsOf: sequence.bytes)   // last acknowledged sequence
        bytes.append(contentsOf: rtt.bytes)
        bytes.append(contentsOf: UInt32(0).bytes)     // RTT variance
        bytes.append(contentsOf: UInt32(8192).bytes)  // available buffer
        bytes.append(contentsOf: UInt32(0).bytes)     // packets receiving rate
        bytes.append(contentsOf: UInt32(0).bytes)     // estimated link capacity
        bytes.append(contentsOf: UInt32(0).bytes)     // receiving rate
        return bytes
    }

    /// A datagram written the way libsrt's logs and a packet capture show it,
    /// in hexadecimal with spaces wherever they help the eye.
    private func hex(_ text: String) -> Data {
        let digits = Array(text.filter { !$0.isWhitespace })
        precondition(digits.count % 2 == 0, "an odd number of digits is a typing error")

        var data = Data(capacity: digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            data.append(UInt8(String(digits[index...index + 1]), radix: 16)!)
        }
        return data
    }

    /// The conclusion request of a version 5 caller with the fields libsrt
    /// checks left open: socket 0x0BADF00D at 127.0.0.1, MTU 1500, and an
    /// HSREQ for 1.5.7 with a latency of 120 ms. The handshake body only, as
    /// it follows the 16-byte header.
    private func conclusionRequest(isn: UInt32, flowWindow: UInt32, cookie: UInt32) -> Data {
        var body = hex("00000005 0000 0001")
        body.append(contentsOf: isn.bytes)
        body.append(hex("000005dc"))
        body.append(contentsOf: flowWindow.bytes)
        body.append(hex("ffffffff 0badf00d"))
        body.append(contentsOf: cookie.bytes)
        body.append(hex("0100007f 00000000 00000000 00000000"))
        body.append(hex("0001 0003 00010507 000000bf 0078 0078"))
        return body
    }

    /// Socket 2 with peer 1, which has sent `packets` payloads of 188 bytes
    /// starting at `initialSequence` and holds them all.
    private func makeSender(initialSequence: UInt32 = 500, packets: Int = 10) -> SrtSocketContext {
        let sender = SrtSocketContext(encrypted: false, socketId: 2, peerSocketId: 1, synCookie: 0)
        sender.initialPacketSequenceNumber = 100
        sender.ownInitialSequenceNumber = initialSequence
        sender.receiveLatencyMilliseconds = 120
        sender.peerLatencyMilliseconds = 120
        sender.activate(now: 0)

        for _ in 0..<packets {
            _ = feed(sender, .send(Data(repeating: 0x47, count: 188)))
        }
        return sender
    }

    /// One data packet for socket 2, a whole message of 188 bytes.
    private func dataPacket(_ sequence: UInt32) -> SrtPacket {
        var packet = Data(sequence.bytes)
        packet.append(hex("c0000001 00000000 00000002"))
        packet.append(Data(repeating: 0x47, count: 188))
        return SrtPacket(data: packet)
    }

    /// Runs one event through a socket at the time given and returns the
    /// datagrams it sent, each as header and body together.
    private func feed(_ socket: SrtSocketContext, _ event: SrtSocketEvent, now: UInt32 = 0) -> [Data] {
        var sent: [Data] = []

        socket.handle(event: event, now: now, header: .blank,
                      send: { packet, body in sent.append(packet.data.prefix(16) + body) }) { _ in }
        return sent
    }

    private func dataPackets(in sent: [Data]) -> [DataPacketFrame] {
        sent.compactMap { DataPacketFrame($0) }
    }

    /// What follows the header in each control packet of one type.
    private func bodies(of type: ControlTypes, in sent: [Data]) -> [Data] {
        sent.filter { $0.prefix(2) == Data((0x8000 | type.rawValue).bytes) }
            .map { Data($0.dropFirst(16)) }
    }
}
