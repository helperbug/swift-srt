//
//  SrtSocketContext
//  swift-srt
//
//  Created by Ben Waidhofer on 6/15/2024.
//
//  This source file is part of the swift-srt open source project
//
//  Licensed under the MIT License. You may obtain a copy of the License at
//  https://opensource.org/licenses/MIT
//
//  An independent implementation of the SRT protocol from the IETF
//  Internet-Draft draft-sharabayko-srt-01, verified against libsrt 1.5.7.
//  No libsrt code is included; see README for licensing and trademark.
//

import Foundation

/// Protocol state for one socket. Owned by that socket's receive task and
/// never shared; nothing here is Sendable and nothing needs to be.
///
/// Receive side of SRT: reorders through `ReceiveBuffer`, acknowledges on
/// the 10 ms tick, reports loss immediately and again every NAK interval,
/// measures RTT from ACKACKs, releases packets on TSBPD time, and drops what
/// is too late to matter.
///
/// Send side: holds what went out until it is acknowledged, sends again
/// what a NAK names, and sends the tail of a burst again unasked when the
/// peer has gone quiet on it, since a loss at the tail is one the peer
/// cannot report.
final class SrtSocketContext {

    let id = UUID()

    /// This socket's own ID. The peer puts it in the destination field of every
    /// packet it sends here, so inbound packets are matched on it.
    let socketId: UInt32

    /// The peer's socket ID, used as the destination on everything sent back.
    let peerSocketId: UInt32

    let encrypted: Bool
    let synCookie: UInt32

    // -- negotiated by the handshake --
    /// The peer's ISN: where our receive buffer starts.
    var initialPacketSequenceNumber: UInt32 = 0
    /// Our ISN: where our first data packet starts.
    var ownInitialSequenceNumber: UInt32 = 0
    /// Largest payload per data packet, from the negotiated MSS.
    var payloadSize = 1316
    var srtVersion: UInt32?
    var srtFlags: UInt32?
    /// Latency as the handshake settled it: what we receive with, and what
    /// the peer receives with, in milliseconds.
    var receiveLatencyMilliseconds: UInt16 = NegotiatedLatency.defaultMilliseconds
    var peerLatencyMilliseconds: UInt16 = NegotiatedLatency.defaultMilliseconds
    var streamId: String?

    /// Stream keys from the handshake; nil runs in the clear.
    var encryption: SrtEncryption?

    // -- send state --
    private var sendBuffer: SendBuffer?
    private var peerWindowKnown = false
    var maximumBandwidth: Int?
    private var pacer: PacketPacer?
    var hasPendingOutput: Bool { (pacer?.count ?? 0) > 0 }
    private var lastSent: UInt32 = 0

    /// The round trip as the peer reports it in each full ACK, which is what
    /// the sender paces retransmissions by. libsrt starts at 100 ms and 50 ms.
    private var senderRtt: UInt32 = 100_000
    private var senderRttVariance: UInt32 = 50_000

    /// The tail timer runs from the latest of these three: the last new
    /// packet out, the last ACK that moved the acknowledged edge, and the
    /// last time the tail went out unasked.
    private var lastDataSent: UInt32 = 0
    private var lastAckAdvance: UInt32 = 0
    private var lastUnasked: UInt32 = 0
    /// Rounds the tail has gone out unasked since the edge last moved; each
    /// waits longer than the one before, up to `maximumUnaskedRounds`.
    private var unaskedRounds: UInt32 = 1

    // -- receive state --
    private var buffer: ReceiveBuffer?
    private var rtt = RttEstimator()

    private var acknowledgementNumber: UInt32 = 0
    private var acknowledgementsInFlight: [UInt32: UInt32] = [:]
    private var lastAcknowledgedSequence: UInt32?
    private var lastFullAck: UInt32 = 0
    private var lastTimerCheck: UInt32 = 0
    private var packetsSinceLightAck = 0

    private var rateWindowStart: UInt32 = 0
    private var rateWindowPackets = 0
    private var rateWindowBytes = 0
    private var receiveRatePackets = 0
    private var receiveRateBytes = 0

    private(set) var statistics = SrtSocketStatistics()

    /// Set when the engine finds the socket can go no further; it takes no
    /// more events after that.
    private(set) var closeReason: SrtCloseReason?

    /// Light ACKs go out every this many packets between full ones.
    private static let lightAckEvery = 64
    /// How many un-answered ACKs to keep round-trip timing for.
    private static let maximumAcksInFlight = 256
    /// Anything beyond this is a wrapped or reordered timestamp, not a round trip.
    /// The estimator holds the bound, so there is one of it.
    private static let maximumPlausibleRtt = RttEstimator.maximumSample
    /// Send a keep-alive after this long without sending anything else.
    private static let keepAliveInterval: UInt32 = 1_000_000
    /// The SYN interval: ACK, NAK and the other timers run this often.
    private static let synInterval: UInt32 = 10_000
    /// The ticker's leeway.
    private static let tickLeeway: UInt32 = 1_000
    /// Sender too-late drop, as libsrt's `sndDropTooLate`: a packet is kept
    /// for the peer's latency, but never less than a second -- room for an
    /// I-frame that takes the whole bit budget -- plus two SYN intervals for
    /// the ACK to come back.
    private static let sendDropMinimum: UInt32 = 1_000_000
    private static let sendDropReaction: UInt32 = 20_000
    /// The tail goes out unasked at most this many times, each round waiting
    /// a round longer. Sender too-late drop lets go of it first: sixteen
    /// rounds reach past four seconds even on a link with no round trip.
    private static let maximumUnaskedRounds: UInt32 = 16

    init(encrypted: Bool, socketId: UInt32, peerSocketId: UInt32 = 0, synCookie: UInt32) {
        self.encrypted = encrypted
        self.socketId = socketId
        self.peerSocketId = peerSocketId
        self.synCookie = synCookie
    }

    /// Called once the handshake has filled in the delays and the peer's ISN.
    /// `now` is the connection clock's reading at that moment; every timer
    /// starts from it.
    func activate(now: UInt32) {
        if let maximumBandwidth { pacer = PacketPacer(bytesPerSecond: maximumBandwidth, now: now) }
        let latency = UInt32(receiveLatencyMilliseconds) * 1_000
        buffer = ReceiveBuffer(initialSequence: initialPacketSequenceNumber, latencyMicroseconds: latency)
        sendBuffer = SendBuffer(initialSequence: ownInitialSequenceNumber)
        statistics.latencyMicroseconds = latency
        lastFullAck = now
        lastTimerCheck = now
        /// Nothing to acknowledge until the first packet arrives: libsrt's
        /// setInitialRcvSeq starts its last ACK at the peer's ISN.
        lastAcknowledgedSequence = initialPacketSequenceNumber
        lastSent = now
        lastDataSent = now
        lastAckAdvance = now
        lastUnasked = now
        rateWindowStart = now
    }

    // MARK: Events

    /// The engine reads no clock. `now` is one reading, taken by whoever
    /// runs the event at the moment it is processed, and everything the
    /// event stamps, stores or compares uses it, the way libsrt's
    /// checkTimers takes one `currtime`. Readings from two places are not in
    /// order with each other: a tick stamped when it was queued is older
    /// than a packet sent while it waited, and the sender then gave up on
    /// packets it had only just sent.
    func handle(event: SrtSocketEvent,
                now: UInt32,
                header: UdpHeader,
                send: (SrtPacket, Data) -> Void,
                deliver: (SrtFrame) -> Void) {

        guard closeReason == nil else { return }

        /// Everything the event sends leaves through here, so the time of
        /// the last send is kept in one place and no packet is left out of
        /// it. libsrt does the same at the end of sendCtrl, for every
        /// control packet, and where it packs a data packet. A receiver
        /// that is acknowledging has then said something, and owes the
        /// peer no keep-alive on top of it.
        func output(_ packet: SrtPacket, _ body: Data) {
            var wire = packet
            var payload = body
            if packet.isData, packet.field2 & 0x0400_0000 == 0 {
                if let encryption {
                    // Key rotation follows physical sends, not admission to a
                    // paced backlog. Announcements cannot overtake unsent data.
                    encryption.manageKeys()
                    sendKeyMaterial(now: now, send: send)
                    guard let sealed = encryption.encrypt(body, sequence: packet.field1) else { return }
                    payload = sealed
                    wire = SrtPacket(isData: true, field1: packet.field1,
                                     field2: packet.field2 | (UInt32(encryption.activeKey.rawValue) << 27),
                                     timestamp: packet.timestamp, socketID: peerSocketId, contents: Data())
                    statistics.encryptedPackets += 1
                    statistics.keyRefreshes = encryption.refreshes
                }
                sendBuffer?.didTransmit(DataPacketFrame(Data(wire.data.prefix(16)) + payload)!)
            }
            send(wire, payload)
            lastSent = now
        }

        func emit(_ packet: SrtPacket, _ body: Data) {
            if packet.isData, pacer != nil {
                pacer!.enqueue(packet, body: body)
            } else {
                output(packet, body)
            }
        }

        switch event {
        case .packet(let packet):
            if packet.isData {
                handleData(packet, now: now, header: header, send: emit, deliver: deliver)
            } else {
                handleControl(packet, now: now, send: emit)
            }

        case .tick:
            statistics.ticks += 1

        case .send(let payload):
            transmit(payload, now: now, send: emit)

        case .close, .closed:
            /// SrtSocket handles these; they never reach the engine.
            return
        }

        checkTimers(now: now, header: header, send: emit, deliver: deliver)
        if pacer != nil {
            pacer!.drain(now: now, lifetime: max(1_000, UInt32(peerLatencyMilliseconds) * 1_000)) { packet, body in
                output(packet, body)
            }
            statistics.pacedPacketsSent = pacer!.sent
            statistics.pacingExpired = pacer!.expired
            statistics.pacingRejected = pacer!.rejected
            statistics.pacingQueued = pacer!.count
        }
    }

    // MARK: Sending data

    /// One payload becomes one message, split into packets of at most
    /// `payloadSize` with the position bits marking first/middle/last/only.
    /// Every packet of the message carries the same timestamp, as in libsrt.
    private func transmit(_ payload: Data,
                          now: UInt32,
                          send: (SrtPacket, Data) -> Void) {

        guard sendBuffer != nil, !payload.isEmpty else { return }

        // Reserve the entire message before allocating or emitting its first packet.
        let needed = payload.count / payloadSize + (payload.count % payloadSize == 0 ? 0 : 1)
        let peerFree = peerWindowKnown ? max(0, Int(statistics.peerAvailableBuffer) - sendBuffer!.count) : Int.max
        guard needed <= sendBuffer!.availableCapacity, needed <= peerFree else {
            statistics.flowWindowDrops += 1
            return
        }

        let chunks = stride(from: 0, to: payload.count, by: payloadSize).map { start in
            payload.subdata(in: start..<min(start + payloadSize, payload.count))
        }

        var bytes = 0
        var message: UInt32 = 0

        for (index, chunk) in chunks.enumerated() {
            /// Every packet takes a sequence number; only the first takes a
            /// message number, which the rest of the message shares.
            let allocated = sendBuffer!.allocate(message: index == 0)
            let sequence = allocated.sequence
            if index == 0 { message = allocated.message }
            let position: UInt8 = chunks.count == 1 ? 0b11 : (index == 0 ? 0b10 : (index == chunks.count - 1 ? 0b01 : 0b00))


            let packet = DataPacketFrame(
                packetSequenceNumber: sequence,
                packetPosition: position,
                orderFlag: false,
                encryptionFlags: 0,
                retransmittedFlag: false,
                messageNumber: message,
                timestamp: now,
                destinationSocketID: peerSocketId,
                payload: chunk,
                authenticationTag: Data()
            )

            sendBuffer!.store(packet, sent: now, transmitted: false)
            send(SrtPacket(data: packet.data.prefix(16)), chunk)
            bytes += chunk.count
        }

        lastDataSent = now
        statistics.send = sendBuffer!.statistics
    }

    /// The packet goes again as it is held: marked as sent again, and with
    /// the timestamp of its first transmission. The receiver plays a packet
    /// at the time its timestamp names, and one that came back with the time
    /// it was sent again would be played late, and everything queued behind
    /// it too.
    private func retransmit(_ packet: DataPacketFrame, send: (SrtPacket, Data) -> Void) {
        send(SrtPacket(data: packet.data.prefix(16)), packet.payload)
    }

    // MARK: Data

    private func handleData(_ packet: SrtPacket,
                            now: UInt32,
                            header: UdpHeader,
                            send: (SrtPacket, Data) -> Void,
                            deliver: (SrtFrame) -> Void) {

        guard buffer != nil, let dataPacket = DataPacketFrame(packet.data) else { return }

        let result = buffer!.insert(dataPacket, arrival: now) { packet in
            if packet.encryptionFlags != 0 {
                guard let encryption, let flags = KeyMaterialFrame.KeyFlags(rawValue: packet.encryptionFlags),
                      let plain = encryption.decrypt(packet.payload, sequence: packet.packetSequenceNumber, keyFlags: flags) else {
                    statistics.undecryptablePackets += 1
                    return nil
                }
                statistics.decryptedPackets += 1
                return plain
            }
            guard encryption == nil else {
                statistics.undecryptablePackets += 1
                return nil
            }
            return packet.payload
        }

        /// A packet beyond the whole buffer while it holds nothing: the peer
        /// has jumped so far ahead that nothing between can ever arrive.
        /// libsrt calls this the point of no return and breaks the socket.
        /// With packets held, the far one is dropped and counted instead.
        if result == .overflow {
            statistics.buffer = buffer!.statistics
            if buffer!.isEmpty {
                closeReason = .sequenceDiscrepancy
                return
            }
        }

        /// A copy of a packet already held, or already handed up, says the
        /// peer has not heard that it arrived: it has sent the packet again
        /// without being asked, or asked again before the first copy landed.
        /// The acknowledgement goes again, at most once a SYN interval, so
        /// the peer can let the packet go.
        if result == .duplicate || result == .belated,
           SrtClock.elapsed(from: lastFullAck, to: now) >= Self.synInterval {
            sendFullAck(buffer!.acknowledgeSequence, now: now, send: send)
            statistics.acksRepeated += 1
        }

        guard result == .stored else { return }

        rateWindowPackets += 1
        rateWindowBytes += dataPacket.data.count - 16

        /// Loss is reported the moment it is noticed; the periodic NAK on the
        /// tick covers anything still missing after that.
        let fresh = buffer!.lossesToReport(now: now, interval: UInt32.max)
        if !fresh.isEmpty {
            sendNak(fresh, send: send)
        }

        packetsSinceLightAck += 1
        if packetsSinceLightAck >= Self.lightAckEvery {
            sendLightAck(send: send)
        }
    }

    // MARK: Tick

    /// libsrt runs its timers after every packet it handles (checkTimers, from
    /// the worker in queue.cpp), and the 10 ms tick covers a socket that hears
    /// nothing. Delivery and too-late drop run every time; the rest runs once
    /// per SYN interval.
    private func checkTimers(now: UInt32,
                             header: UdpHeader,
                             send: (SrtPacket, Data) -> Void,
                             deliver: (SrtFrame) -> Void) {

        guard buffer != nil else { return }

        /// Anything whose time has come, then every hole that the packet
        /// behind it has already outwaited, in one pass.
        release(now: now, header: header, deliver: deliver)
        while buffer!.dropExpired(now: now) > 0 {
            release(now: now, header: header, deliver: deliver)
        }

        /// The timer may fire up to its leeway early; that still counts.
        guard SrtClock.elapsed(from: lastTimerCheck, to: now) >= Self.synInterval - Self.tickLeeway else { return }
        lastTimerCheck = now

        /// A full ACK goes out every SYN interval that has something new to
        /// say -- the same rule libsrt applies.
        let ackSequence = buffer!.acknowledgeSequence
        if ackSequence != lastAcknowledgedSequence {
            sendFullAck(ackSequence, now: now, send: send)
        } else {
            statistics.ticksWithNothingToAck += 1
        }

        /// Re-ask for whatever is still missing, paced by the round trip.
        let overdue = buffer!.lossesToReport(now: now, interval: rtt.nakInterval)
        if !overdue.isEmpty {
            sendNak(overdue, send: send)
        }

        /// Sender side: give up on packets the receiver could no longer use.
        /// No DROPREQ goes with them: by then the receiver's own too-late
        /// drop has moved past them, and libsrt sends none either.
        if sendBuffer != nil {
            let latency = UInt32(peerLatencyMilliseconds) * 1_000
            let threshold = max(latency, Self.sendDropMinimum) + Self.sendDropReaction
            if sendBuffer!.dropExpired(now: now, olderThan: threshold) > 0 {
                statistics.send = sendBuffer!.statistics
            }
            resendTail(now: now, send: send)
        }

        /// Keep the flow alive from our side when we have nothing else to say.
        if SrtClock.elapsed(from: lastSent, to: now) >= Self.keepAliveInterval {
            let keepAlive = SrtPacket(field1: ControlTypes.keepAlive.asField, socketID: peerSocketId, contents: Data())
            send(keepAlive, Data())
            statistics.keepAlivesSent += 1
        }

        /// Key material the peer has not echoed yet goes again.
        sendKeyMaterial(now: now, send: send)

        updateRates(now: now)
    }

    // MARK: Key material after the handshake

    /// KMREQ and KMRSP travel as user-defined control packets, subtypes 3 and 4,
    /// with the same haicrypt bytes the handshake extension carries.
    static let keyMaterialRequestSubtype: UInt16 = 3
    static let keyMaterialResponseSubtype: UInt16 = 4

    /// Shorter key periods than libsrt's defaults, for tests and tools.
    func setKeyRefresh(rate: UInt32, preAnnounce: UInt32) {
        encryption?.setRefresh(rate: rate, preAnnounce: preAnnounce)
    }

    private func sendKeyMaterial(now: UInt32,
                                 send: (SrtPacket, Data) -> Void) {
        guard let encryption else { return }
        for material in encryption.keyMaterialToSend(now: now, rttMicroseconds: rtt.rtt) {
            sendKeyMaterial(material, subtype: Self.keyMaterialRequestSubtype, send: send)
            statistics.keyMaterialSent += 1
        }
    }

    private func sendKeyMaterial(_ contents: Data,
                                 subtype: UInt16,
                                 send: (SrtPacket, Data) -> Void) {
        let packet = SrtPacket(field1: ControlTypes.userDefined.asField | UInt32(subtype), socketID: peerSocketId, contents: Data())
        send(packet, contents)
    }

    /// A KMREQ is installed and echoed. One that cannot be installed is
    /// counted and left unanswered: the keys in use stay as they are, and a
    /// refusal would only answer a packet nobody has vouched for. libsrt
    /// does the same, since 1.5.6 for a refresh that fails on a secured
    /// connection, and with enforced encryption, which is the only way this
    /// library runs, for a socket that has no keys at all. A KMRSP settles
    /// an announcement of ours. Either way the stream keeps flowing.
    private func handleKeyMaterial(_ control: ControlPacketFrame,
                                   send: (SrtPacket, Data) -> Void) {
        let body = control.controlInformationField

        switch control.subtype {
        case Self.keyMaterialRequestSubtype:
            statistics.keyMaterialReceived += 1

            guard let encryption, case .success(let echo) = encryption.install(keyMaterial: body) else {
                statistics.keyMaterialRejected += 1
                return
            }
            sendKeyMaterial(echo, subtype: Self.keyMaterialResponseSubtype, send: send)

        case Self.keyMaterialResponseSubtype:
            if body.count == 4 {
                statistics.keyMaterialRejected += 1
            } else {
                encryption?.acknowledge(keyMaterialResponse: body)
            }

        default:
            break
        }
    }

    // MARK: Control

    private func handleControl(_ packet: SrtPacket,
                               now: UInt32,
                               send: (SrtPacket, Data) -> Void) {

        guard let control = ControlPacketFrame(packet.data),
              let type = ControlTypes(rawValue: control.controlType) else { return }

        switch type {
        case .keepAlive:
            /// A keep-alive says the peer is there and asks for nothing.
            /// libsrt sends none back, and two ends that each answered
            /// the other's kept every one of them going round for good.
            statistics.keepAlivesReceived += 1

        case .ackack:
            guard let ackAck = AckAckFrame(packet.data) else { return }
            handleAckAck(ackAck, now: now)

        case .dropRequest:
            guard buffer != nil, let request = MessageDropRequestFrame(packet.data) else { return }
            buffer!.drop(from: request.firstSequenceNumber, to: request.lastSequenceNumber)
            statistics.dropRequestsReceived += 1

        case .acknowledgement:
            handleAck(packet, control: control, now: now, send: send)

        case .negativeAcknowledgement:
            handleNak(packet, now: now, send: send)

        case .userDefined:
            handleKeyMaterial(control, send: send)

        case .congestionWarning, .peerError, .shutdown, .handshake, .none:
            /// Handled by the connection, or not part of live mode.
            break
        }
    }

    /// Full ACKs carry an ACK number to echo back and the peer's view of RTT
    /// and buffer; light ACKs carry only the sequence number.
    ///
    /// Nothing in an ACK is used before the ACK has been checked. One wrong
    /// sequence number releases the send buffer, and every later NAK for
    /// those packets can then only be answered with a DROPREQ.
    private func handleAck(_ packet: SrtPacket,
                           control: ControlPacketFrame,
                           now: UInt32,
                           send: (SrtPacket, Data) -> Void) {

        guard sendBuffer != nil else { return }
        statistics.acksReceived += 1

        /// libsrt takes a body of four bytes, which is a light ACK, or of at
        /// least the sixteen of a small one, and no control body that is not
        /// whole 32-bit words.
        let body = packet.contents
        guard body.count == 4 || (body.count >= 16 && body.count % 4 == 0) else {
            statistics.acksIgnored += 1
            return
        }

        /// Sequence numbers are 31 bits. libsrt ignores an ACK with the top
        /// bit set before it does anything else with it.
        guard let sequence = body.uint32(at: 0), sequence <= SrtSequence.maximum else {
            statistics.acksIgnored += 1
            return
        }

        /// An ACK names the next packet the peer expects, so the furthest a
        /// true one can reach is the next packet we will send. libsrt makes
        /// this check for full and small ACKs only, after it has released
        /// the buffer, and then breaks the connection. We check every ACK
        /// first and ignore the packet.
        guard SrtSequence.compare(sequence, sendBuffer!.nextSequence) <= 0 else {
            statistics.acksIgnored += 1
            return
        }

        let acknowledgedBefore = sendBuffer!.statistics.acknowledged
        sendBuffer!.acknowledge(upTo: sequence)
        if sendBuffer!.statistics.acknowledged != acknowledgedBefore {
            lastAckAdvance = now
            unaskedRounds = 1
        }

        if let full = AcknowledgementFrame(packet.data) {
            statistics.peerRttMicroseconds = full.rtt
            statistics.peerAvailableBuffer = full.availableBufferSize
            peerWindowKnown = true
            if full.rtt > 0, full.rtt <= RttEstimator.maximumSample {
                senderRtt = full.rtt
                senderRttVariance = min(full.rttVariance, RttEstimator.maximumSample)
            }
        }

        statistics.send = sendBuffer!.statistics

        /// A full ACK is answered so the peer can measure the round trip.
        let ackNumber = control.typeSpecificInformation
        if ackNumber != 0 {
            let reply = SrtPacket(field1: ControlTypes.ackack.asField, field2: ackNumber, socketID: peerSocketId, contents: Data())
            send(reply, Data())
            statistics.ackAcksSent += 1
        }
    }

    /// Loss list decoding: a lone sequence as is; a range as first with the
    /// top bit set, then last. Anything we still hold goes out again; anything
    /// we have already given up on gets a DROPREQ so the peer stops waiting.
    ///
    /// An entry that cannot be true ends the list: a range with no end, a
    /// range that runs backwards, or a packet we have not sent yet. What was
    /// decoded before it stays answered. libsrt stops at the same entries and
    /// then breaks the connection; we count the NAK and keep the socket.
    private func handleNak(_ packet: SrtPacket,
                           now: UInt32,
                           send: (SrtPacket, Data) -> Void) {

        guard sendBuffer != nil, let nak = NegativeAckFrame(packet.data) else { return }
        statistics.naksReceived += 1

        let words = nak.lossList
        let newest = SrtSequence.decrement(sendBuffer!.nextSequence)
        var index = 0
        var resent = 0
        var bytes = 0

        /// A loss list may name a packet more than once. libsrt's sender loss
        /// list keeps each sequence once, so one NAK costs at most one copy of
        /// each packet we hold.
        var answered = Set<UInt32>()
        let holdOff = retransmitHoldOff

        while index < words.count {
            let word = words[index]
            let first = word & SrtSequence.maximum
            var last = first

            if word & 0x8000_0000 != 0 {
                guard index + 1 < words.count else {
                    statistics.naksIgnored += 1
                    break
                }
                last = words[index + 1] & SrtSequence.maximum
                index += 2
            } else {
                index += 1
            }

            guard SrtSequence.compare(first, last) <= 0, SrtSequence.compare(last, newest) <= 0 else {
                statistics.naksIgnored += 1
                break
            }

            /// Whatever lies before the oldest packet we hold is gone, and
            /// one DROPREQ says so. The walk covers the rest, so its length
            /// is bounded by the send buffer and not by what the peer wrote.
            guard let oldest = sendBuffer!.oldest, SrtSequence.compare(last, oldest) >= 0 else {
                sendDropRequest(first: first, last: last, message: 0, send: send)
                continue
            }

            var sequence = first
            if SrtSequence.compare(first, oldest) < 0 {
                sendDropRequest(first: first, last: SrtSequence.decrement(oldest), message: 0, send: send)
                sequence = oldest
            }

            var unknownFrom: UInt32?
            func closeUnknown(before sequence: UInt32) {
                guard let from = unknownFrom else { return }
                sendDropRequest(first: from, last: SrtSequence.decrement(sequence), message: 0, send: send)
                unknownFrom = nil
            }

            for _ in 0..<SrtSequence.length(from: sequence, to: last) {
                /// A packet this NAK has already had sent is not sent again,
                /// and it ends a run of unknown ones like any other packet
                /// we hold. Left open, that run would end in a DROPREQ for
                /// packets that have just gone out.
                let outcome: SendBuffer.Retransmission = answered.contains(sequence)
                    ? .inFlight
                    : sendBuffer!.retransmission(of: sequence, now: now, holdOff: holdOff)

                switch outcome {
                case .resend(let again):
                    closeUnknown(before: sequence)
                    answered.insert(sequence)
                    retransmit(again, send: send)
                    resent += 1
                    bytes += again.payload.count
                case .inFlight:
                    closeUnknown(before: sequence)
                case .unknown:
                    if unknownFrom == nil { unknownFrom = sequence }
                }
                sequence = SrtSequence.increment(sequence)
            }

            if let from = unknownFrom {
                sendDropRequest(first: from, last: last, message: 0, send: send)
            }
        }

        statistics.send = sendBuffer!.statistics
    }

    /// A packet lost at the tail of a burst is one the peer cannot ask for:
    /// a loss is noticed when a later packet arrives, and none does. libsrt
    /// in live mode leaves it lost, and its `checkRexmitTimer` carries a
    /// TODO saying so. Here, once nothing new has gone out and nothing has
    /// been acknowledged for a round trip and three SYN intervals, with
    /// more each round, whatever is still held goes out again unasked. While
    /// the stream flows the NAKs do this work and the timer never fires;
    /// a copy the peer already has comes back as a repeated ACK.
    private func resendTail(now: UInt32, send: (SrtPacket, Data) -> Void) {
        guard let oldest = sendBuffer!.oldest else { return }

        let quiet = min(SrtClock.elapsed(from: lastDataSent, to: now),
                        SrtClock.elapsed(from: lastAckAdvance, to: now),
                        SrtClock.elapsed(from: lastUnasked, to: now))
        let round = UInt64(senderRtt) + 4 * UInt64(senderRttVariance) + 2 * UInt64(Self.synInterval)
        let interval = UInt64(unaskedRounds) * round + UInt64(Self.synInterval)
        guard UInt64(quiet) >= interval, unaskedRounds <= Self.maximumUnaskedRounds else { return }

        let newest = SrtSequence.decrement(sendBuffer!.nextSequence)
        let holdOff = retransmitHoldOff
        var sequence = oldest
        for _ in 0..<SrtSequence.length(from: oldest, to: newest) {
            if case .resend(let again) = sendBuffer!.retransmission(of: sequence, now: now, holdOff: holdOff) {
                retransmit(again, send: send)
                statistics.tailRetransmissions += 1
            }
            sequence = SrtSequence.increment(sequence)
        }

        unaskedRounds += 1
        lastUnasked = now
        statistics.send = sendBuffer!.statistics
    }

    /// How long a retransmitted packet waits before it may go out again: the
    /// round trip less four deviations, as libsrt's `checkRexmitRightTime`,
    /// and nothing at all when the peer does not send periodic NAKs.
    private var retransmitHoldOff: UInt32 {
        guard let flags = srtFlags, SrtHandshakeFlags(rawValue: flags).contains(.periodicNak) else { return 0 }
        let margin = 4 * UInt64(senderRttVariance)
        return UInt64(senderRtt) > margin ? senderRtt - UInt32(margin) : 0
    }

    private func sendDropRequest(first: UInt32, last: UInt32, message: UInt32,
                                 send: (SrtPacket, Data) -> Void) {
        var contents = Data(capacity: 8)
        contents.append(contentsOf: first.bytes)
        contents.append(contentsOf: last.bytes)
        let packet = SrtPacket(field1: ControlTypes.dropRequest.asField, field2: message, socketID: peerSocketId, contents: Data())
        send(packet, contents)
        statistics.dropRequestsSent += 1
    }

    private func handleAckAck(_ ackAck: AckAckFrame, now: UInt32) {

        statistics.ackAcksReceived += 1

        guard let sent = acknowledgementsInFlight.removeValue(forKey: ackAck.acknowledgementNumber) else {
            return
        }

        let sample = SrtClock.elapsed(from: sent, to: now)
        guard sample > 0, sample < Self.maximumPlausibleRtt else { return }

        rtt.add(sample: sample)
        statistics.rttMicroseconds = rtt.rtt
        statistics.rttVarianceMicroseconds = rtt.variance

        /// The ACKACK is libsrt's drift sample: the peer stamped it as it
        /// sent it, and the round trip it closes says how much of any change
        /// in its arrival time is the network.
        buffer?.addDriftSample(peerTimestamp: ackAck.timestamp, arrival: now, rttMicroseconds: sample)
    }

    // MARK: Sending

    private func sendFullAck(_ sequence: UInt32,
                             now: UInt32,
                             send: (SrtPacket, Data) -> Void) {

        acknowledgementNumber &+= 1
        if acknowledgementNumber == 0 { acknowledgementNumber = 1 }

        let ack = AcknowledgementFrame(
            isControl: true,
            controlType: .acknowledgement,
            reserved: 0,
            acknowledgementNumber: acknowledgementNumber,
            timestamp: now,
            destinationSocketID: peerSocketId,
            lastAcknowledgedPacketSequenceNumber: sequence,
            rtt: rtt.rtt,
            rttVariance: rtt.variance,
            availableBufferSize: UInt32(buffer?.availableCapacity ?? 0),
            packetsReceivingRate: UInt32(receiveRatePackets),
            estimatedLinkCapacity: UInt32(receiveRatePackets),
            receivingRate: UInt32(receiveRateBytes)
        )

        let packet = SrtPacket(field1: ControlTypes.acknowledgement.asField,
                               field2: acknowledgementNumber,
                               socketID: peerSocketId,
                               contents: Data())
        send(packet, ack.data.dropFirst(16))

        acknowledgementsInFlight[acknowledgementNumber] = now
        if acknowledgementsInFlight.count > Self.maximumAcksInFlight {
            let cutoff = acknowledgementNumber &- UInt32(Self.maximumAcksInFlight)
            acknowledgementsInFlight = acknowledgementsInFlight.filter { SrtSequence.compare($0.key, cutoff) > 0 }
        }

        lastAcknowledgedSequence = sequence
        lastFullAck = now
        packetsSinceLightAck = 0
        statistics.acksSent += 1
    }

    /// A light ACK carries only the sequence number and asks for no ACKACK.
    private func sendLightAck(send: (SrtPacket, Data) -> Void) {

        guard let buffer else { return }

        let packet = SrtPacket(field1: ControlTypes.acknowledgement.asField, field2: 0, socketID: peerSocketId, contents: Data())
        send(packet, Data(buffer.acknowledgeSequence.bytes))

        packetsSinceLightAck = 0
        statistics.lightAcksSent += 1
    }

    /// Loss list encoding: a lone sequence as is; a range as first with the
    /// top bit set, then last.
    private func sendNak(_ ranges: [ReceiveBuffer.LossRange],
                         send: (SrtPacket, Data) -> Void) {

        var list: [UInt32] = []
        for range in ranges {
            if range.first == range.last {
                list.append(range.first)
            } else {
                list.append(range.first | 0x8000_0000)
                list.append(range.last)
            }
            /// Keep each NAK inside one datagram.
            if list.count >= 320 { break }
        }

        var contents = Data(capacity: list.count * 4)
        for value in list { contents.append(contentsOf: value.bytes) }

        let packet = SrtPacket(field1: ControlTypes.negativeAcknowledgement.asField, socketID: peerSocketId, contents: Data())
        send(packet, contents)

        statistics.naksSent += 1
    }

    // MARK: Delivery and rates

    private func release(now: UInt32,
                         header: UdpHeader,
                         deliver: (SrtFrame) -> Void) {

        let ready = buffer!.drain(now: now)
        guard !ready.isEmpty else { return }

        for packet in ready {
            deliver(SrtFrame(header: header, socketId: socketId, messageId: packet.messageNumber, payload: packet.payload))
        }

        statistics.buffer = buffer!.statistics
    }

    private func updateRates(now: UInt32) {
        let elapsed = SrtClock.elapsed(from: rateWindowStart, to: now)
        guard elapsed >= 1_000_000 else { return }
        receiveRatePackets = Int(UInt64(rateWindowPackets) * 1_000_000 / UInt64(elapsed))
        receiveRateBytes = Int(UInt64(rateWindowBytes) * 1_000_000 / UInt64(elapsed))
        statistics.receiveRatePacketsPerSecond = receiveRatePackets
        statistics.receiveRateBytesPerSecond = receiveRateBytes
        statistics.buffer = buffer?.statistics ?? statistics.buffer
        statistics.driftMicroseconds = buffer?.driftMicroseconds ?? 0
        statistics.driftCorrections = buffer?.driftCorrections ?? 0
        rateWindowStart = now
        rateWindowPackets = 0
        rateWindowBytes = 0
    }
}
