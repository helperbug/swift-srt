//
//  SendBuffer.swift
//  swift-srt
//
//  Holds what we have sent until the peer acknowledges it, hands packets back
//  for retransmission when the peer reports them lost, and gives up on ones
//  too old to matter. The sending half of reliability.
//

import Foundation

struct SendBuffer: Sendable {

    struct Entry: Sendable {
        var packet: DataPacketFrame
        /// Our clock when the packet was first sent.
        let sent: UInt32
        var transmitted: Bool
        var retransmissions = 0
        /// Our clock when it last went out again, for the once-per-round-trip rule.
        var lastRetransmit: UInt32?
    }

    /// What to do about one sequence a NAK names.
    enum Retransmission {
        /// Send this copy, flagged as a retransmission.
        case resend(DataPacketFrame)
        /// Held, but already sent again within the hold-off; the copy is
        /// probably still on its way.
        case inFlight
        /// Not held: acknowledged, dropped, or never sent.
        case unknown
    }

    typealias Statistics = SrtSendStatistics

    /// Next sequence number to assign.
    private(set) var nextSequence: UInt32
    /// Next message number to assign.
    private(set) var nextMessage: UInt32 = 1

    /// Oldest unacknowledged sequence, or nil when everything is acknowledged.
    private(set) var oldest: UInt32?

    /// Newest sequence ever stored; the scans below stop here rather than at
    /// `nextSequence`, so storing without allocating still works.
    private var newest: UInt32?

    private(set) var statistics = Statistics()

    private var entries: [UInt32: Entry] = [:]
    private let capacity: Int

    init(initialSequence: UInt32, capacity: Int = 8192) {
        nextSequence = initialSequence
        self.capacity = capacity
    }

    var count: Int { entries.count }
    var isFull: Bool { entries.count >= capacity }
    var availableCapacity: Int { max(0, capacity - entries.count) }

    /// Assigns the next sequence number, and a message number too when this
    /// packet starts a message.
    mutating func allocate(message startsMessage: Bool = true) -> (sequence: UInt32, message: UInt32) {
        let sequence = nextSequence
        nextSequence = SrtSequence.increment(nextSequence)

        let message = nextMessage
        if startsMessage {
            nextMessage = (nextMessage + 1) & 0x03FF_FFFF
            if nextMessage == 0 { nextMessage = 1 }
        }
        return (sequence, message)
    }

    /// Records a packet that just went out for the first time.
    mutating func store(_ packet: DataPacketFrame, sent: UInt32, transmitted: Bool = true) {
        let sequence = packet.packetSequenceNumber
        entries[sequence] = Entry(packet: packet, sent: sent, transmitted: transmitted)
        if oldest == nil || SrtSequence.compare(sequence, oldest!) < 0 { oldest = sequence }
        if newest == nil || SrtSequence.compare(sequence, newest!) > 0 { newest = sequence }
        if SrtSequence.compare(nextSequence, sequence) <= 0 { nextSequence = SrtSequence.increment(sequence) }
        statistics.sent += 1
        statistics.bytesSent += packet.payload.count
    }

    /// Preserve the exact ciphertext used on the first physical transmission.
    mutating func didTransmit(_ packet: DataPacketFrame) {
        let sequence = packet.packetSequenceNumber
        guard entries[sequence] != nil else { return }
        entries[sequence]!.packet = packet
        entries[sequence]!.transmitted = true
    }

    /// The peer has everything before `sequence`; forget it.
    mutating func acknowledge(upTo sequence: UInt32) {
        guard var cursor = oldest, let newest else { return }
        while SrtSequence.compare(cursor, sequence) < 0, SrtSequence.compare(cursor, newest) <= 0 {
            if entries.removeValue(forKey: cursor) != nil {
                statistics.acknowledged += 1
            }
            cursor = SrtSequence.increment(cursor)
        }
        oldest = entries.isEmpty ? nil : (entries[cursor] != nil ? cursor : entries.keys.min { SrtSequence.compare($0, $1) < 0 })
    }

    /// The packet to send again for a NAKed sequence, with its retransmit flag
    /// set. A packet already sent again less than `holdOff` ago is not sent
    /// once more: libsrt's `checkRexmitRightTime` waits a round trip less four
    /// deviations, so a NAK repeated before the first copy could arrive does
    /// not double the traffic. A hold-off of zero sends every time.
    mutating func retransmission(of sequence: UInt32, now: UInt32, holdOff: UInt32 = 0) -> Retransmission {
        guard var entry = entries[sequence] else {
            statistics.nakReferencesUnknown += 1
            return .unknown
        }
        guard entry.transmitted else { return .inFlight }
        if holdOff > 0, let last = entry.lastRetransmit, SrtClock.elapsed(from: last, to: now) <= holdOff {
            statistics.retransmissionsSuppressed += 1
            return .inFlight
        }
        entry.retransmissions += 1
        entry.lastRetransmit = now
        entries[sequence] = entry
        statistics.retransmitted += 1
        statistics.bytesRetransmitted += entry.packet.payload.count

        return .resend(DataPacketFrame(
            packetSequenceNumber: entry.packet.packetSequenceNumber,
            packetPosition: entry.packet.packetPosition,
            orderFlag: entry.packet.orderFlag,
            encryptionFlags: entry.packet.encryptionFlags,
            retransmittedFlag: true,
            messageNumber: entry.packet.messageNumber,
            timestamp: entry.packet.timestamp,
            destinationSocketID: entry.packet.destinationSocketID,
            payload: entry.packet.payload,
            authenticationTag: Data()
        ))
    }

    /// Sender-side too-late drop: packets first sent more than `olderThan`
    /// ago will never be useful to the receiver, so stop holding them.
    /// Returns how many were dropped.
    @discardableResult
    mutating func dropExpired(now: UInt32, olderThan age: UInt32) -> Int {
        guard var cursor = oldest, let newest else { return 0 }
        var dropped = 0

        while SrtSequence.compare(cursor, newest) <= 0 {
            guard let entry = entries[cursor] else {
                cursor = SrtSequence.increment(cursor)
                continue
            }
            guard SrtClock.elapsed(from: entry.sent, to: now) > age else { break }

            entries[cursor] = nil
            dropped += 1
            cursor = SrtSequence.increment(cursor)
        }

        /// The walk stops on the first packet it keeps, or runs past the
        /// newest when it kept none.
        oldest = entries[cursor] != nil ? cursor : nil
        statistics.dropped += dropped
        return dropped
    }
}
