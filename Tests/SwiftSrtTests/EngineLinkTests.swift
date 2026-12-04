import XCTest
@testable import SwiftSrt

/// Two socket engines joined by a link that takes time, on a clock the test
/// owns. Nothing sleeps and nothing reads real time. A step is one
/// millisecond: what is due by then is delivered, and every tenth step both
/// engines are ticked.
///
/// What an engine sends is queued with the time it is due and delivered by a
/// later step, never from inside the send. Two engines that keep answering
/// each other then show up as a count that grows, not as a test that hangs.
final class EngineLink {

    enum End {
        case sender
        case receiver
    }

    /// One packet as it left an engine.
    struct Sent {
        let time: UInt32
        let from: End
        let packet: SrtPacket
        let lost: Bool
    }

    let sender: SrtSocketContext
    let receiver: SrtSocketContext

    /// The time both engines are given, in microseconds.
    private(set) var now: UInt32

    /// Asked once for every packet either end sends. True loses it.
    var shouldDrop: (SrtPacket) -> Bool = { _ in false }

    /// Everything either end sent, lost or not, in the order it was sent.
    private(set) var wire: [Sent] = []

    /// What the receiver handed up, in the order it did.
    private(set) var delivered: [Data] = []

    /// How many packets are on their way at this moment. On a link where
    /// nothing answers a packet with another for ever, it stays small.
    var inFlightCount: Int { inFlight.count }

    private let delay: UInt32
    private var inFlight: [(due: UInt32, destination: End, packet: SrtPacket)] = []
    private var steps = 0

    /// `delay` is one way, in microseconds. The sender's first data packet
    /// takes `initialSequence`, and the clock starts at `start`. Both ends
    /// ask for the 120 ms of latency that is the default.
    init(delay: UInt32, initialSequence: UInt32 = 100, start: UInt32 = 0) {
        self.delay = delay
        now = start

        sender = SrtSocketContext(encrypted: false, socketId: 1, peerSocketId: 2, synCookie: 0)
        receiver = SrtSocketContext(encrypted: false, socketId: 2, peerSocketId: 1, synCookie: 0)
        sender.ownInitialSequenceNumber = initialSequence
        sender.initialPacketSequenceNumber = 500
        receiver.ownInitialSequenceNumber = 500
        receiver.initialPacketSequenceNumber = initialSequence

        for engine in [sender, receiver] {
            engine.receiveLatencyMilliseconds = 120
            engine.peerLatencyMilliseconds = 120
            engine.activate(now: start)
        }
    }

    /// Hands the sender one payload at the present time.
    func send(_ payload: Data) {
        run(.send(payload), at: .sender)
    }

    /// One millisecond on. What is due by then is delivered in the order it
    /// was sent, then every tenth step both engines are ticked. Whatever
    /// they send during the step is delivered by a later one.
    func step() {
        now &+= 1_000
        steps += 1

        let due = inFlight.filter { !SrtSequence.timeIsBefore(now, $0.due) }
        inFlight.removeAll { !SrtSequence.timeIsBefore(now, $0.due) }

        for flight in due {
            run(.packet(flight.packet), at: flight.destination)
        }

        if steps.isMultiple(of: 10) {
            run(.tick, at: .sender)
            run(.tick, at: .receiver)
        }
    }

    func run(milliseconds: Int) {
        for _ in 0..<milliseconds {
            step()
        }
    }

    /// Data packets one end sent, first transmissions and retransmissions,
    /// lost or not.
    func dataPackets(from end: End) -> [DataPacketFrame] {
        wire.filter { $0.from == end }.compactMap { DataPacketFrame($0.packet.data) }
    }

    /// Control packets of one type that one end sent.
    func controlPackets(_ type: ControlTypes, from end: End) -> [SrtPacket] {
        wire.filter { $0.from == end && !$0.packet.isData && $0.packet.field1 >> 16 == UInt32(type.rawValue) }
            .map(\.packet)
    }

    private func run(_ event: SrtSocketEvent, at end: End) {
        let engine = end == .sender ? sender : receiver
        let destination: End = end == .sender ? .receiver : .sender

        engine.handle(event: event, now: now, header: .blank,
                      send: { header, body in
                          let packet = onWire(header, body)
                          let lost = shouldDrop(packet)
                          wire.append(Sent(time: now, from: end, packet: packet, lost: lost))
                          if !lost {
                              inFlight.append((due: now &+ delay, destination: destination, packet: packet))
                          }
                      }) { frame in
            if end == .receiver {
                delivered.append(frame.payload)
            }
        }
    }

    /// The datagram as the connection sends it: the 16 bytes of the header,
    /// a control packet stamped with the time it goes out and a data packet
    /// left with the time the engine gave it, and the body, which for a
    /// control packet is filled up to whole words and to four bytes at least.
    private func onWire(_ header: SrtPacket, _ body: Data) -> SrtPacket {
        let stamped = SrtPacket(data: header.data.prefix(16)).stampedForWire(now)

        var body = body
        if !stamped.isData {
            let padded = max(4, (body.count + 3) / 4 * 4)
            body.append(Data(repeating: 0, count: padded - body.count))
        }
        return SrtPacket(data: stamped.data + body)
    }
}

final class EngineLinkTests: XCTestCase {

    // MARK: One clock reading per event

    /// The two readings behind a DROPREQ that went to srt-live-transmit for
    /// a packet 0.2 ms old: the packet was stamped 3_444_081 when it was
    /// sent, and the tick behind it in the queue carried 3_444_000.
    func testElapsedCountsAnOlderReadingAsNoTime() {
        XCTAssertEqual(SrtClock.elapsed(from: 3_444_081, to: 3_444_000), 0)
        XCTAssertEqual(SrtClock.elapsed(from: 3_444_000, to: 3_444_081), 81)
        XCTAssertEqual(SrtClock.elapsed(from: 3_444_000, to: 3_444_000), 0)

        XCTAssertEqual(SrtClock.elapsed(from: UInt32.max - 10, to: 5), 16, "a real gap across the 32-bit wrap")
        XCTAssertEqual(SrtClock.elapsed(from: 5, to: UInt32.max - 10), 0, "and the same two the other way round")
    }

    /// A tick run at the time of a send has nothing to give up on and no
    /// silence to fill. Neither has one that is given a reading from before
    /// the send, which the engine no longer gets from the library and takes
    /// as no time having passed.
    func testTickAtTheTimeOfASendDropsNothing() throws {
        let sendTime: UInt32 = 3_444_081

        for tickTime in [sendTime, 3_444_000] {
            let sender = makeSender(now: 3_000_000)

            let payload = Data(repeating: 0x47, count: 1316)
            let sent = feed(sender, .send(payload), now: sendTime)
            let first = try XCTUnwrap(DataPacketFrame(try XCTUnwrap(sent.first).data))
            XCTAssertEqual(first.timestamp, sendTime)

            let ticked = feed(sender, .tick, now: tickTime)

            /// Nothing sent at all: no DROPREQ, no keep-alive, and no ACK
            /// either, for a socket that has received nothing to acknowledge.
            XCTAssertEqual(types(of: ticked), [], "tick at \(tickTime): no DROPREQ and no keep-alive")
            XCTAssertEqual(sender.statistics.send.dropped, 0, "tick at \(tickTime)")
            XCTAssertEqual(sender.statistics.dropRequestsSent, 0, "tick at \(tickTime)")
            XCTAssertEqual(sender.statistics.keepAlivesSent, 0, "tick at \(tickTime)")

            /// The packet is still held, so a NAK for it is answered with
            /// the packet and not with a DROPREQ.
            let nak = SrtPacket(field1: ControlTypes.negativeAcknowledgement.asField, socketID: 1,
                                contents: Data(first.packetSequenceNumber.bytes))
            let answer = feed(sender, .packet(nak), now: sendTime + 1_000)
            let again = try XCTUnwrap(DataPacketFrame(try XCTUnwrap(answer.first).data))

            XCTAssertEqual(answer.count, 1)
            XCTAssertEqual(again.packetSequenceNumber, 100)
            XCTAssertTrue(again.retransmittedFlag)
            XCTAssertEqual(again.payload, payload)
            XCTAssertEqual(sender.statistics.send.retransmitted, 1)
            XCTAssertEqual(sender.statistics.dropRequestsSent, 0)
        }
    }

    // MARK: Two engines

    /// The receiver times a round trip from its full ACK to the ACKACK that
    /// answers it, which on this link is 20 ms there and 20 ms back.
    func testHundredPacketsArriveInOrderAndRoundTripIsMeasured() {
        let link = EngineLink(delay: 20_000)
        let payloads = (0..<100).map { payload($0) }

        /// 200 a second, then long enough for the last to come due.
        for payload in payloads {
            link.send(payload)
            link.run(milliseconds: 5)
        }
        link.run(milliseconds: 200)

        XCTAssertEqual(link.delivered, payloads, "all of them, in order")
        XCTAssertEqual(Int(link.receiver.statistics.rttMicroseconds), 40_000, accuracy: 1_000)

        XCTAssertEqual(link.sender.statistics.send.acknowledged, 100)
        XCTAssertGreaterThan(link.receiver.statistics.ackAcksReceived, 0)
        XCTAssertEqual(link.receiver.statistics.ackAcksReceived, link.sender.statistics.ackAcksSent)

        XCTAssertEqual(link.receiver.statistics.naksSent, 0)
        XCTAssertEqual(link.sender.statistics.send.retransmitted, 0)
        XCTAssertEqual(link.sender.statistics.send.dropped, 0)
        XCTAssertEqual(link.sender.statistics.dropRequestsSent, 0)
        XCTAssertEqual(link.receiver.statistics.buffer.dropped, 0)
    }

    func testOneLostPacketIsAskedForOnceAndSentAgainOnce() throws {
        let link = EngineLink(delay: 5_000)

        try runLossCase(on: link, initialSequence: 100)
    }

    /// The same loss where both counters wrap. The link idles until 10 ms
    /// before the clock wraps and the stream starts there, so the packet
    /// that is lost carries the last sequence number there is and the last
    /// timestamp there is, and the packet behind it carries sequence
    /// number 0.
    func testOneLostPacketAcrossSequenceAndTimestampWrap() throws {
        let start = UInt32.max - 10_000_000
        let link = EngineLink(delay: 5_000, initialSequence: 0x7FFF_FFFD, start: start)

        link.run(milliseconds: 9_990)
        XCTAssertEqual(link.now, UInt32.max - 10_000)

        try runLossCase(on: link, initialSequence: 0x7FFF_FFFD)

        let sent = link.dataPackets(from: .sender).filter { !$0.retransmittedFlag }
        XCTAssertEqual(sent.prefix(4).map(\.packetSequenceNumber), [0x7FFF_FFFD, 0x7FFF_FFFE, 0x7FFF_FFFF, 0])
        XCTAssertEqual(sent.prefix(4).map(\.timestamp), [UInt32.max - 10_000, UInt32.max - 5_000, UInt32.max, 4_999])
        XCTAssertLessThan(link.now, start, "the clock wrapped during the run")
    }

    // MARK: Too-late drop and retransmission pacing

    /// Both directions go dark for 1.5 s, longer than the latency. The sender
    /// holds its packets for max(latency, 1 s) + 20 ms, as libsrt's
    /// sndDropTooLate, and sends no DROPREQ while it waits. When the link
    /// comes back the receiver's loss list is cleared, it stops asking, and
    /// delivery goes on.
    func testOutageLongerThanLatencyDropsQuietlyAndRecovers() {
        let link = EngineLink(delay: 10_000)
        let outage: ClosedRange<UInt32> = 1_000_000...2_500_000
        link.shouldDrop = { [unowned link] _ in outage.contains(link.now) }

        let payloads = (0..<800).map { payload($0) }
        var next = 0
        func send(until time: UInt32) {
            while link.now < time {
                if next < payloads.count, link.now >= UInt32(next) * 5_000 {
                    link.send(payloads[next])
                    next += 1
                }
                link.step()
            }
        }

        send(until: outage.lowerBound + 950_000)
        XCTAssertEqual(link.sender.statistics.send.dropped, 0, "nothing goes before 1.02 s, although the latency is 120 ms")

        send(until: outage.lowerBound + 1_100_000)
        XCTAssertGreaterThan(link.sender.statistics.send.dropped, 0, "the oldest unacknowledged packets have now gone")

        send(until: 5_500_000)

        let dropRequestsDuringOutage = link.wire.filter {
            $0.from == .sender && outage.contains($0.time) && !$0.packet.isData
                && $0.packet.field1 >> 16 == UInt32(ControlTypes.dropRequest.rawValue)
        }
        XCTAssertTrue(dropRequestsDuringOutage.isEmpty, "the drop itself sends no DROPREQ")

        let lateNaks = link.wire.filter {
            $0.from == .receiver && $0.time > 4_000_000 && !$0.packet.isData
                && $0.packet.field1 >> 16 == UInt32(ControlTypes.negativeAcknowledgement.rawValue)
        }
        XCTAssertTrue(lateNaks.isEmpty, "the loss list emptied; nothing is asked for forever")

        let after = payloads[520...]
        XCTAssertEqual(Array(link.delivered.suffix(after.count)), Array(after), "delivery resumed, in order")
        XCTAssertGreaterThan(link.receiver.statistics.buffer.dropped, 0)
    }

    /// A NAK repeated inside the hold-off sends nothing: not the packets,
    /// which are probably still on their way, and not a DROPREQ for them.
    func testRepeatedNakInsideHoldOffSendsNothing() throws {
        let sender = makeSender(now: 0)
        sender.srtFlags = SrtHandshake.defaultSrtFlags

        for index in 0..<5 {
            _ = feed(sender, .send(payload(index)), now: UInt32(1_000 * (index + 1)))
        }

        /// The peer reports 100 ms of round trip, 5 ms of variance: the
        /// hold-off is 80 ms.
        let ack = acknowledgement(number: 1, sequence: 100, rtt: 100_000, variance: 5_000)
        _ = feed(sender, .packet(ack), now: 8_000)

        let nak = lossReport(from: 100, to: 104)
        XCTAssertEqual(types(of: feed(sender, .packet(nak), now: 10_000)), [nil, nil, nil, nil, nil], "sent again")
        XCTAssertTrue(feed(sender, .packet(nak), now: 50_000).isEmpty, "inside the hold-off: nothing at all")
        XCTAssertEqual(types(of: feed(sender, .packet(nak), now: 100_000)), [nil, nil, nil, nil, nil], "past it: sent again")

        XCTAssertEqual(sender.statistics.send.retransmitted, 10)
        XCTAssertEqual(sender.statistics.send.retransmissionsSuppressed, 5)
        XCTAssertEqual(sender.statistics.dropRequestsSent, 0)
    }

    /// Without periodic NAK from the peer there is no hold-off: libsrt's
    /// checkRexmitRightTime returns true when m_bPeerNakReport is false.
    func testNoHoldOffWithoutPeriodicNak() {
        let sender = makeSender(now: 0)
        sender.srtFlags = SrtHandshake.defaultSrtFlags & ~0x10
        _ = feed(sender, .send(payload(0)), now: 1_000)
        _ = feed(sender, .packet(acknowledgement(number: 1, sequence: 100, rtt: 100_000, variance: 5_000)), now: 2_000)

        let nak = lossReport(from: 100, to: 100)
        XCTAssertEqual(feed(sender, .packet(nak), now: 10_000).count, 1)
        XCTAssertEqual(feed(sender, .packet(nak), now: 11_000).count, 1)
    }

    /// Ten holes whose packets never come back, every packet around them
    /// overdue: one tick delivers all twenty that are held, where it used to
    /// give up on one hole per tick.
    func testTenOverdueHolesClearInOneTick() {
        let receiver = SrtSocketContext(encrypted: false, socketId: 2, peerSocketId: 1, synCookie: 0)
        receiver.initialPacketSequenceNumber = 100
        receiver.ownInitialSequenceNumber = 500
        receiver.receiveLatencyMilliseconds = 120
        receiver.peerLatencyMilliseconds = 120
        receiver.activate(now: 0)
        var delivered: [UInt32] = []
        func run(_ event: SrtSocketEvent, now: UInt32) {
            receiver.handle(event: event, now: now, header: .blank, send: { _, _ in }) {
                delivered.append($0.messageId)
            }
        }

        for offset in UInt32(0)..<30 where offset % 3 != 1 {
            let frame = DataPacketFrame(packetSequenceNumber: 100 + offset, packetPosition: 0b11, orderFlag: false,
                                        encryptionFlags: 0, retransmittedFlag: false, messageNumber: 1 + offset,
                                        timestamp: offset * 1_000, destinationSocketID: 2, payload: payload(Int(offset)),
                                        authenticationTag: Data())
            run(.packet(SrtPacket(data: frame.data)), now: offset * 1_000)
        }
        XCTAssertTrue(delivered.isEmpty, "nothing is due yet")

        run(.tick, now: 29_000 + 120_000 + 1_000)

        XCTAssertEqual(delivered.count, 20, "every held packet in one tick")
        XCTAssertEqual(delivered, (UInt32(0)..<30).filter { $0 % 3 != 1 }.map { 1 + $0 })
        XCTAssertEqual(receiver.statistics.buffer.dropped, 10)
    }

    /// Timers run after every packet, not only on the tick: with no tick at
    /// all, a packet arriving past the latency still drops the hole in front
    /// of it, delivers what waited behind, and sends the full ACK that was due.
    func testTimersRunOnPacketsWithoutTicks() {
        let receiver = SrtSocketContext(encrypted: false, socketId: 2, peerSocketId: 1, synCookie: 0)
        receiver.initialPacketSequenceNumber = 100
        receiver.ownInitialSequenceNumber = 500
        receiver.receiveLatencyMilliseconds = 120
        receiver.peerLatencyMilliseconds = 120
        receiver.activate(now: 0)
        var delivered: [UInt32] = []
        var sent: [SrtPacket] = []
        func arrive(_ sequence: UInt32, at time: UInt32) {
            let frame = DataPacketFrame(packetSequenceNumber: sequence, packetPosition: 0b11, orderFlag: false,
                                        encryptionFlags: 0, retransmittedFlag: false, messageNumber: sequence,
                                        timestamp: time, destinationSocketID: 2, payload: payload(Int(sequence)),
                                        authenticationTag: Data())
            receiver.handle(event: .packet(SrtPacket(data: frame.data)), now: time, header: .blank,
                            send: { header, body in sent.append(SrtPacket(data: header.data.prefix(16) + body)) }) { delivered.append($0.messageId) }
        }

        for (sequence, time) in [(UInt32(100), UInt32(1_000)), (101, 2_000), (103, 4_000), (104, 5_000)] {
            arrive(sequence, at: time)
        }
        XCTAssertTrue(delivered.isEmpty)

        sent.removeAll()
        arrive(105, at: 205_000)

        XCTAssertEqual(delivered, [100, 101, 103, 104], "102 given up on, what waited behind it delivered")
        XCTAssertEqual(receiver.statistics.buffer.dropped, 1)
        XCTAssertEqual(receiver.statistics.ticks, 0)

        let acks = sent.filter { !$0.isData && $0.field1 >> 16 == UInt32(ControlTypes.acknowledgement.rawValue) }
        XCTAssertEqual(acks.count, 1, "the full ACK that was due")
        XCTAssertNotNil(acks.first.flatMap { AcknowledgementFrame($0.data) }, "a full ACK, not a light one")
    }

    // MARK: Keep-alives

    /// libsrt takes a keep-alive and sends nothing (processKeepalive in
    /// core.cpp of 1.5.7 has no sendCtrl in it). An srt-live-transmit
    /// listener answered neither of the two keep-alives srt-send sent it.
    func testKeepAliveIsCountedAndNotAnswered() {
        let engine = makeSender(now: 0)

        /// As libsrt sends it (CPacket::pack in packet.cpp): type 1, then
        /// four bytes of nothing, 20 bytes on the wire.
        let keepAlive = SrtPacket(data: Data([0x80, 0x01, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00,
                                              0x00, 0x0F, 0x42, 0x40,  0x00, 0x00, 0x00, 0x01,
                                              0x00, 0x00, 0x00, 0x00]))

        /// Half a second in, well inside our own one-second keep-alive
        /// timer, which now runs on every event as libsrt's checkTimers does.
        let sent = feed(engine, .packet(keepAlive), now: 500_000)

        XCTAssertTrue(sent.isEmpty, "nothing goes back")
        XCTAssertEqual(engine.statistics.keepAlivesReceived, 1)
        XCTAssertEqual(engine.statistics.keepAlivesSent, 0)
    }

    /// Two ends with nothing to say send a keep-alive a second each, as
    /// libsrt does from checkTimers, and that is all there is on the link.
    /// When each end answered the other's, every keep-alive went round for
    /// good and every second added two more: 276,158 one way in eight
    /// seconds between srt-send and srt-receive.
    func testIdleLinkCarriesOneKeepAliveASecondEachWay() {
        let link = EngineLink(delay: 5_000)

        /// The first tick of each end acknowledges where the stream starts,
        /// and the ACKACKs answer that. After it the link is idle.
        link.run(milliseconds: 100)
        let opening = link.wire.count

        /// The most that were on their way at once, second by second.
        var mostInFlight: [Int] = []

        for _ in 0..<5 {
            var most = 0
            for _ in 0..<1_000 {
                link.step()
                most = max(most, link.inFlightCount)
            }
            mostInFlight.append(most)
        }

        let fromSender = link.controlPackets(.keepAlive, from: .sender)
        let fromReceiver = link.controlPackets(.keepAlive, from: .receiver)

        XCTAssertTrue((4...6).contains(fromSender.count), "\(fromSender.count) keep-alives from the sender in 5 s")
        XCTAssertTrue((4...6).contains(fromReceiver.count), "\(fromReceiver.count) keep-alives from the receiver in 5 s")
        XCTAssertEqual(link.wire.count - opening, fromSender.count + fromReceiver.count, "and nothing else")

        /// One from each end at a time, in the last second as in the first.
        /// With the answers it was 2, 4, 6, 8 and 10.
        XCTAssertEqual(mostInFlight.filter { $0 > 2 }, [], "\(mostInFlight) on their way, second by second")

        XCTAssertEqual(link.sender.statistics.keepAlivesSent, fromSender.count)
        XCTAssertEqual(link.receiver.statistics.keepAlivesSent, fromReceiver.count)
        XCTAssertEqual(link.sender.statistics.keepAlivesReceived, fromReceiver.count)
        XCTAssertEqual(link.receiver.statistics.keepAlivesReceived, fromSender.count)

        /// On the wire as libsrt sends one: 16 bytes of header, the time it
        /// went out, and a body of four bytes.
        let first = fromReceiver.first
        XCTAssertEqual(first?.data.count, 20)
        XCTAssertEqual(first?.data.prefix(8), Data([0x80, 0x01, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00]))
        XCTAssertEqual(first?.destinationSocketID, 1)
    }

    /// A keep-alive fills a silence, and an end that is acknowledging is not
    /// silent. libsrt notes the time of the last send at the end of
    /// sendCtrl, for every control packet it sends. An srt-live-transmit
    /// that received 200 packets a second for 8 s sent no keep-alive in
    /// that time; this library sent one a second.
    func testReceiverThatAcknowledgesSendsNoKeepAlive() {
        let link = EngineLink(delay: 5_000)

        /// 200 a second for 3 s.
        for index in 0..<600 {
            link.send(payload(index))
            link.run(milliseconds: 5)
        }

        XCTAssertEqual(link.controlPackets(.keepAlive, from: .receiver).count, 0)
        XCTAssertEqual(link.controlPackets(.keepAlive, from: .sender).count, 0)
        XCTAssertEqual(link.receiver.statistics.keepAlivesSent, 0)
        XCTAssertEqual(link.sender.statistics.keepAlivesSent, 0)

        XCTAssertGreaterThan(link.receiver.statistics.acksSent, 250, "a full ACK on nearly every tick")
        XCTAssertGreaterThan(link.delivered.count, 500)
    }

    // MARK: Timestamps on the wire

    /// libsrt sends a packet again with the time it was first sent
    /// (packLostData in core.cpp of 1.5.7: setDataPacketTS(w_packet,
    /// tsOrigin)). From srt-live-transmit through a relay that lost every
    /// 50th packet, sequence number 1711558491 left with ts=3782026 and
    /// R=0, and 74 ms later with ts=3782026 and R=1.
    func testRetransmissionCarriesTheTimestampOfTheOriginal() throws {
        let link = EngineLink(delay: 20_000)
        let lostSequence: UInt32 = 102

        link.shouldDrop = { packet in
            guard let data = DataPacketFrame(packet.data) else { return false }
            return data.packetSequenceNumber == lostSequence && !data.retransmittedFlag
        }

        let payloads = (0..<20).map { payload($0) }
        for payload in payloads {
            link.send(payload)
            link.run(milliseconds: 5)
        }
        link.run(milliseconds: 300)

        let copies = link.wire.filter { DataPacketFrame($0.packet.data)?.packetSequenceNumber == lostSequence }
        XCTAssertEqual(copies.count, 2)

        let original = try XCTUnwrap(copies.first)
        let again = try XCTUnwrap(copies.last)
        let originalFrame = try XCTUnwrap(DataPacketFrame(original.packet.data))
        let againFrame = try XCTUnwrap(DataPacketFrame(again.packet.data))

        XCTAssertTrue(original.lost)
        XCTAssertFalse(originalFrame.retransmittedFlag)
        XCTAssertEqual(originalFrame.timestamp, original.time, "first sent with the time it was sent")

        XCTAssertTrue(againFrame.retransmittedFlag, "R=1")
        XCTAssertEqual(againFrame.packetSequenceNumber, originalFrame.packetSequenceNumber)
        XCTAssertEqual(againFrame.timestamp, originalFrame.timestamp, "the same timestamp")
        XCTAssertEqual(againFrame.messageNumber, originalFrame.messageNumber)
        XCTAssertEqual(againFrame.payload, originalFrame.payload)

        /// It went out 40 ms or more after the original: the time to the
        /// receiver for the packet behind it, and back for the NAK.
        XCTAssertGreaterThanOrEqual(SrtClock.elapsed(from: original.time, to: again.time), 40_000)

        /// The two headers differ in the one bit that says sent again.
        XCTAssertEqual(original.packet.field2 ^ again.packet.field2, 0x0400_0000)
        XCTAssertEqual(original.packet.data.prefix(4), again.packet.data.prefix(4))
        XCTAssertEqual(original.packet.data.subdata(in: 8..<16), again.packet.data.subdata(in: 8..<16))

        XCTAssertEqual(link.delivered, payloads, "all of them, in order")
        XCTAssertEqual(link.receiver.statistics.buffer.dropped, 0)
    }

    /// The rule the connection sends by. A data packet leaves with the
    /// timestamp it has; a control packet takes the time it leaves.
    func testStampedForWireKeepsDataTimestampAndRewritesControl() throws {
        let frame = DataPacketFrame(packetSequenceNumber: 100, packetPosition: 0b11, orderFlag: false,
                                    encryptionFlags: 0, retransmittedFlag: true, messageNumber: 1,
                                    timestamp: 3_782_026, destinationSocketID: 2,
                                    payload: Data([0x47, 0x1F, 0xFF, 0x10]), authenticationTag: Data())
        let data = SrtPacket(data: frame.data)

        let dataOnWire = data.stampedForWire(3_856_000)
        XCTAssertTrue(dataOnWire.isData)
        XCTAssertEqual(dataOnWire.timestamp, 3_782_026)
        XCTAssertEqual(dataOnWire.data, data.data, "not a byte of it changed")

        let control = SrtPacket(field1: ControlTypes.keepAlive.asField, timestamp: 0, socketID: 2, contents: Data(count: 4))

        let controlOnWire = control.stampedForWire(3_856_000)
        XCTAssertFalse(controlOnWire.isData)
        XCTAssertEqual(controlOnWire.timestamp, 3_856_000)
        XCTAssertEqual(controlOnWire.data.subdata(in: 8..<12), Data([0x00, 0x3A, 0xD6, 0x80]))
        XCTAssertEqual(controlOnWire.data.prefix(8), control.data.prefix(8))
        XCTAssertEqual(controlOnWire.data.suffix(8), control.data.suffix(8))
    }

    // MARK: One payload, several packets

    /// libsrt cuts a message the same way (CSndBuffer::addBuffer in
    /// buffer_snd.cpp of 1.5.7): every packet but the last is full, the
    /// first is marked PB_FIRST, which is 10, the last PB_LAST, which is 01,
    /// and all of them share one message number and one origin time.
    ///
    /// The packets are taken as the engine hands them over. The connection
    /// sends a data packet with the timestamp it finds in it.
    func testPayloadOfThreeThousandBytesIsSplitInThree() {
        let sender = makeSender(now: 0)
        let payload = Data((0..<3000).map { UInt8(truncatingIfNeeded: $0) })

        let sent = feed(sender, .send(payload), now: 7_000_000)
        let packets = sent.compactMap { DataPacketFrame($0.data) }

        XCTAssertEqual(packets.map(\.payload.count), [1316, 1316, 368])
        XCTAssertEqual(packets.map(\.packetPosition), [0b10, 0b00, 0b01])
        XCTAssertEqual(packets.map(\.packetSequenceNumber), [100, 101, 102])
        XCTAssertEqual(packets.map(\.messageNumber), [1, 1, 1])
        XCTAssertEqual(packets.map(\.timestamp), [7_000_000, 7_000_000, 7_000_000])
        XCTAssertEqual(packets.map(\.payload).reduce(Data(), +), payload)

        /// The second word of each header: PP in the top two bits, then O,
        /// KK and R, all clear, then the message number.
        XCTAssertEqual(sent.map(\.field2), [0x8000_0001, 0x0000_0001, 0x4000_0001])
    }

    // MARK: The tail of a burst

    /// The last packet of a burst is lost. No later packet arrives to show
    /// the receiver the hole, so no NAK can ask for it, and libsrt in live
    /// mode leaves it lost. The sender notices the quiet instead: nothing
    /// new to send and the acknowledgement stuck one short for a round trip
    /// and three SYN intervals, and sends the packet again unasked. It
    /// arrives marked as sent again, and the stream is whole.
    func testLostTailIsSentAgainUnasked() throws {
        let link = EngineLink(delay: 5_000)
        let lastSequence = SrtSequence.increment(100, by: 19)
        link.shouldDrop = { packet in
            guard let data = DataPacketFrame(packet.data) else { return false }
            return data.packetSequenceNumber == lastSequence && !data.retransmittedFlag
        }

        let payloads = (0..<20).map { payload($0) }
        for payload in payloads {
            link.send(payload)
            link.run(milliseconds: 5)
        }
        let lastSent = link.wire.last { $0.packet.isData }?.time ?? 0
        link.run(milliseconds: 500)

        XCTAssertEqual(link.delivered, payloads, "all of them, in order")
        XCTAssertEqual(link.receiver.statistics.naksSent, 0, "the receiver had nothing to report")

        let again = link.wire.filter { DataPacketFrame($0.packet.data)?.retransmittedFlag == true }
        XCTAssertEqual(again.compactMap { DataPacketFrame($0.packet.data)?.packetSequenceNumber }, [lastSequence],
                       "the one packet, once")
        XCTAssertEqual(link.sender.statistics.tailRetransmissions, 1)
        XCTAssertEqual(link.sender.statistics.send.retransmitted, 1)
        XCTAssertEqual(link.sender.statistics.send.acknowledged, 20, "and then acknowledged")
        XCTAssertEqual(link.sender.statistics.send.dropped, 0)

        /// A round trip of 10 ms, whose variance has settled to nothing,
        /// plus three SYN intervals, is 40 ms of quiet; the ACK that stuck
        /// came 15 ms or so after the last send, and the tick runs every
        /// 10 ms.
        let waited = SrtClock.elapsed(from: lastSent, to: again.first?.time ?? lastSent)
        XCTAssertGreaterThanOrEqual(waited, 40_000, "not before the quiet is sure")
        XCTAssertLessThanOrEqual(waited, 100_000, "and not long after")
    }

    /// The ACK that covers the end of a burst is lost. The sender, hearing
    /// nothing, sends the tail again unasked; the receiver holds those
    /// packets already, answers the copies with the ACK again, and the
    /// sender lets them go. Nothing is delivered twice.
    func testLostFinalAckIsRepeatedOnTheCopies() throws {
        let link = EngineLink(delay: 5_000)
        let payloads = (0..<20).map { payload($0) }

        /// The first ACK to say the receiver has everything is lost.
        var lost = 0
        link.shouldDrop = { packet in
            guard !packet.isData, packet.field1 >> 16 == UInt32(ControlTypes.acknowledgement.rawValue),
                  packet.contents.uint32(at: 0) == 120, lost == 0 else { return false }
            lost += 1
            return true
        }

        for payload in payloads {
            link.send(payload)
            link.run(milliseconds: 5)
        }
        link.run(milliseconds: 500)

        XCTAssertEqual(lost, 1)
        XCTAssertEqual(link.delivered, payloads, "all of them, once, in order")
        XCTAssertGreaterThanOrEqual(link.sender.statistics.tailRetransmissions, 1, "the tail went again")
        XCTAssertGreaterThanOrEqual(link.receiver.statistics.buffer.duplicates, 1, "the receiver had it")
        XCTAssertEqual(link.receiver.statistics.acksRepeated, 1, "and said so again")
        XCTAssertEqual(link.sender.statistics.send.acknowledged, 20, "which the sender heard")
        XCTAssertEqual(link.sender.statistics.send.dropped, 0)
        XCTAssertEqual(link.receiver.statistics.naksSent, 0)

        let acks = link.controlPackets(.acknowledgement, from: .receiver).filter { $0.contents.uint32(at: 0) == 120 }
        XCTAssertEqual(acks.count, 2, "the ACK that was lost, and the one that answered the copy")
    }

    /// A tail the peer never acknowledges goes out again at longer and
    /// longer intervals, and stops when sender too-late drop lets go of it
    /// after the peer's latency, or a second, and a little.
    func testUnacknowledgedTailBacksOffAndIsDropped() throws {
        let link = EngineLink(delay: 5_000)
        let lastSequence = SrtSequence.increment(100, by: 19)
        link.shouldDrop = { packet in
            DataPacketFrame(packet.data)?.packetSequenceNumber == lastSequence
        }

        let payloads = (0..<20).map { payload($0) }
        for payload in payloads {
            link.send(payload)
            link.run(milliseconds: 5)
        }
        link.run(milliseconds: 2_000)

        XCTAssertEqual(link.delivered, Array(payloads.dropLast()), "every packet but the last")
        XCTAssertEqual(link.sender.statistics.send.dropped, 1, "let go of in the end")
        XCTAssertEqual(link.sender.statistics.send.acknowledged, 19)

        /// A round is the 10 ms round trip and two SYN intervals: 40 ms of
        /// quiet, then 70 more, 100 more, and so on, each on the next tick.
        /// Seven rounds fit before the drop at 1020 ms; the eighth would
        /// come 250 ms after the seventh, past it.
        let copies = link.wire.filter { DataPacketFrame($0.packet.data)?.retransmittedFlag == true }
        XCTAssertEqual(copies.count, link.sender.statistics.tailRetransmissions)
        XCTAssertTrue((6...8).contains(copies.count), "\(copies.count) rounds")
        let gaps = zip(copies, copies.dropFirst()).map { SrtClock.elapsed(from: $0.time, to: $1.time) }
        XCTAssertEqual(gaps, gaps.sorted(), "each round waits longer: \(gaps)")
        XCTAssertTrue(gaps.allSatisfy { $0 >= 60_000 }, "\(gaps)")
        let lastCopy = copies.last?.time ?? 0
        let firstSend = link.wire.first { $0.packet.isData }?.time ?? 0
        XCTAssertLessThan(SrtClock.elapsed(from: firstSend, to: lastCopy), 1_200_000, "nothing after the drop")
    }

    // MARK: Helpers

    /// Socket 1 with peer 2, as the handshake leaves it, ready at `now`.
    /// Its first data packet takes sequence number 100.
    private func makeSender(now: UInt32) -> SrtSocketContext {
        let sender = SrtSocketContext(encrypted: false, socketId: 1, peerSocketId: 2, synCookie: 0)
        sender.ownInitialSequenceNumber = 100
        sender.initialPacketSequenceNumber = 500
        sender.receiveLatencyMilliseconds = 120
        sender.peerLatencyMilliseconds = 120
        sender.activate(now: now)
        return sender
    }

    /// 100 payloads at 200 a second over a link that loses the first copy
    /// of the third. The link is short, 5 ms each way, so the packet is
    /// back before the receiver's NAK is due a second time.
    private func runLossCase(on link: EngineLink, initialSequence: UInt32,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let payloads = (0..<100).map { payload($0) }
        let lostSequence = SrtSequence.increment(initialSequence, by: 2)

        link.shouldDrop = { packet in
            guard let data = DataPacketFrame(packet.data) else { return false }
            return data.packetSequenceNumber == lostSequence && !data.retransmittedFlag
        }

        for payload in payloads {
            link.send(payload)
            link.run(milliseconds: 5)
        }
        link.run(milliseconds: 200)

        XCTAssertEqual(link.wire.filter(\.lost).count, 1, file: file, line: line)
        XCTAssertEqual(link.delivered, payloads, "all of them, in order", file: file, line: line)

        /// One loss report, which names the packet as libsrt names a lone
        /// one: its sequence number, top bit clear.
        let naks = link.controlPackets(.negativeAcknowledgement, from: .receiver)
        XCTAssertEqual(naks.map(\.contents), [Data(lostSequence.bytes)], file: file, line: line)
        XCTAssertEqual(link.receiver.statistics.naksSent, 1, file: file, line: line)
        XCTAssertEqual(link.sender.statistics.naksReceived, 1, file: file, line: line)

        /// One copy sent again, marked as one.
        let again = link.dataPackets(from: .sender).filter(\.retransmittedFlag)
        XCTAssertEqual(again.map(\.packetSequenceNumber), [lostSequence], file: file, line: line)
        XCTAssertEqual(again.map(\.payload), [payloads[2]], file: file, line: line)
        XCTAssertEqual(link.sender.statistics.send.retransmitted, 1, file: file, line: line)
        XCTAssertEqual(link.receiver.statistics.buffer.retransmitted, 1, file: file, line: line)

        XCTAssertEqual(link.sender.statistics.send.acknowledged, 100, file: file, line: line)
        XCTAssertEqual(link.sender.statistics.send.dropped, 0, file: file, line: line)
        XCTAssertEqual(link.sender.statistics.dropRequestsSent, 0, file: file, line: line)
        XCTAssertEqual(link.receiver.statistics.buffer.dropped, 0, file: file, line: line)
        XCTAssertEqual(link.sender.statistics.tailRetransmissions, 0, "the NAK did the work", file: file, line: line)
        XCTAssertEqual(link.receiver.statistics.acksRepeated, 0, file: file, line: line)
    }

    /// One whole datagram of MPEG-TS size that says which one it is.
    private func payload(_ index: Int) -> Data {
        Data("payload \(index)".utf8) + Data(repeating: UInt8(truncatingIfNeeded: index), count: 1300)
    }

    /// Runs one event through an engine at the time given and returns what
    /// it sent, each packet as header and body together.
    private func feed(_ engine: SrtSocketContext, _ event: SrtSocketEvent, now: UInt32) -> [SrtPacket] {
        var sent: [SrtPacket] = []

        engine.handle(event: event, now: now, header: .blank,
                      send: { packet, body in sent.append(SrtPacket(data: packet.data.prefix(16) + body)) }) { _ in }
        return sent
    }

    /// A full ACK from socket 2, as libsrt lays it out: seven words after the header.
    private func acknowledgement(number: UInt32, sequence: UInt32, rtt: UInt32, variance: UInt32) -> SrtPacket {
        var body = Data()
        for word in [sequence, rtt, variance, 8192, 0, 0, 0] as [UInt32] { body.append(contentsOf: word.bytes) }
        return SrtPacket(data: SrtPacket(field1: ControlTypes.acknowledgement.asField, field2: number,
                                         socketID: 1, contents: Data()).data.prefix(16) + body)
    }

    /// A NAK naming one range, in libsrt's encoding.
    private func lossReport(from first: UInt32, to last: UInt32) -> SrtPacket {
        let words: [UInt32] = first == last ? [first] : [first | 0x8000_0000, last]
        var body = Data()
        for word in words { body.append(contentsOf: word.bytes) }
        return SrtPacket(data: SrtPacket(field1: ControlTypes.negativeAcknowledgement.asField,
                                         socketID: 1, contents: Data()).data.prefix(16) + body)
    }

    /// The control type of each packet; nil for a data packet.
    private func types(of packets: [SrtPacket]) -> [ControlTypes?] {
        packets.map { $0.isData ? nil : ControlTypes(rawValue: UInt16($0.field1 >> 16)) }
    }
}
