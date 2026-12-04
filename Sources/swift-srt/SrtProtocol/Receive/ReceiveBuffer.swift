//
//  ReceiveBuffer.swift
//  swift-srt
//
//  Holds data packets by sequence number, notices what is missing, and
//  releases packets in order when their delivery time comes. This is the
//  reordering and TSBPD half of reliability; the loss list it keeps is what
//  the NAKs are built from.
//

import Foundation

struct ReceiveBuffer: Sendable {

    struct Entry: Sendable {
        let packet: DataPacketFrame
        /// Local clock reading when the packet arrived.
        let arrival: UInt32
        let wirePayloadBytes: Int
        let deliverable: Bool
    }

    enum InsertResult: Sendable, Equatable {
        case stored
        case duplicate
        /// Before the delivery point; it was already dropped or delivered.
        case belated
        /// Further ahead than the buffer can hold.
        case overflow
    }

    struct LossRange: Sendable, Equatable {
        let first: UInt32
        let last: UInt32
        /// Local clock when the range was first noticed, for NAK pacing.
        var reported: UInt32
    }

    typealias Statistics = SrtReceiveStatistics

    /// Next sequence number to deliver. Everything before it is gone.
    private(set) var deliveryPoint: UInt32

    /// Highest sequence number seen so far, or nil until the first packet.
    private(set) var highest: UInt32?

    private(set) var statistics = Statistics()

    /// Missing packets between the delivery point and the highest received.
    private(set) var lossList: [LossRange] = []

    private var entries: [UInt32: Entry] = [:]
    private let capacity: Int

    /// TSBPD state: the peer's timestamp for the first packet, our clock when
    /// it arrived, and the latency to hold everything back by. Zero latency
    /// delivers whatever is contiguous.
    private var peerTimestampBase: UInt32?
    private var arrivalBase: UInt32?
    let latencyMicroseconds: UInt32

    /// Drift tracing. The peer's clock and ours tick at slightly different
    /// rates; left alone, the delivery times walk away from the arrivals and
    /// either latency grows or packets go late. Every `driftSampleCount`
    /// samples the average error is folded back into the arrival base.
    private var driftAccumulator: Int64 = 0
    private var firstRtt: UInt32?
    private var driftSamples = 0
    private(set) var driftMicroseconds: Int32 = 0
    private(set) var driftCorrections = 0
    private static let driftSampleCount = 1000

    init(initialSequence: UInt32, capacity: Int = 8192, latencyMicroseconds: UInt32) {
        deliveryPoint = initialSequence
        self.capacity = capacity
        self.latencyMicroseconds = latencyMicroseconds
    }

    var isEmpty: Bool { entries.isEmpty }
    var count: Int { entries.count }

    // MARK: Insert

    /// Prepare an admitted payload before holding it for TSBPD. In particular,
    /// a crypto key may rotate while this packet waits for its delivery time.
    /// A nil payload still occupies its sequence number and is acknowledged.
    mutating func insert(_ packet: DataPacketFrame, arrival: UInt32,
                         preparePayload: (DataPacketFrame) -> Data? = { $0.payload }) -> InsertResult {

        let sequence = packet.packetSequenceNumber

        if SrtSequence.compare(sequence, deliveryPoint) < 0 {
            statistics.belated += 1
            return .belated
        }

        let ahead = SrtSequence.offset(from: deliveryPoint, to: sequence)
        guard ahead < capacity else {
            statistics.overflowed += 1
            return .overflow
        }

        if entries[sequence] != nil {
            statistics.duplicates += 1
            return .duplicate
        }

        if peerTimestampBase == nil {
            peerTimestampBase = packet.timestamp
            arrivalBase = arrival
        }

        let payload = preparePayload(packet)
        let prepared = DataPacketFrame(Data(packet.data.prefix(16)) + (payload ?? Data()))!
        entries[sequence] = Entry(packet: prepared, arrival: arrival,
                                  wirePayloadBytes: packet.data.count - 16, deliverable: payload != nil)
        statistics.received += 1
        statistics.bytesReceived += packet.data.count - 16
        if packet.retransmittedFlag {
            statistics.retransmitted += 1
        }

        /// A jump past the highest so far opens a hole; a fill closes part of one.
        if let previous = highest {
            if SrtSequence.compare(sequence, previous) > 0 {
                /// A DROPREQ can move the delivery point past the highest
                /// packet seen; nothing before the delivery point is a loss.
                let next = SrtSequence.increment(previous)
                let expected = SrtSequence.compare(next, deliveryPoint) < 0 ? deliveryPoint : next
                if SrtSequence.compare(sequence, expected) > 0 {
                    let gap = SrtSequence.length(from: expected, to: SrtSequence.decrement(sequence))
                    statistics.lost += gap
                    lossList.append(LossRange(first: expected, last: SrtSequence.decrement(sequence), reported: 0))
                }
                highest = sequence
            } else {
                removeFromLoss(sequence)
            }
        } else {
            highest = sequence
            /// First packet after the handshake's ISN may itself be late.
            if SrtSequence.compare(sequence, deliveryPoint) > 0 {
                let gap = SrtSequence.length(from: deliveryPoint, to: SrtSequence.decrement(sequence))
                statistics.lost += gap
                lossList.append(LossRange(first: deliveryPoint, last: SrtSequence.decrement(sequence), reported: 0))
            }
        }

        return .stored
    }

    /// One drift sample, as libsrt's CTsbpdTime::addDriftSample takes them
    /// from each ACKACK: when the peer sent it, on its clock, against when it
    /// reached us, on ours. Half of any change in the round trip since the
    /// first sample is the network, not the clocks, and comes off. At one
    /// ACKACK per 10 ms, 1000 samples are about ten seconds, long enough that
    /// jitter averages out and the timeline follows only the clocks.
    mutating func addDriftSample(peerTimestamp: UInt32, arrival: UInt32, rttMicroseconds: UInt32) {
        guard let peerTimestampBase, let arrivalBase else { return }

        let firstRtt = self.firstRtt ?? rttMicroseconds
        self.firstRtt = firstRtt

        let expected = arrivalBase &+ (peerTimestamp &- peerTimestampBase)
        let networkChange = (Int64(rttMicroseconds) - Int64(firstRtt)) / 2
        driftAccumulator += Int64(Int32(bitPattern: arrival &- expected)) - networkChange
        driftSamples += 1

        guard driftSamples >= Self.driftSampleCount else { return }

        let average = Int32(clamping: driftAccumulator / Int64(driftSamples))
        driftMicroseconds = average
        self.arrivalBase = arrivalBase &+ UInt32(bitPattern: average)
        driftCorrections += 1
        driftAccumulator = 0
        driftSamples = 0
    }

    // MARK: Delivery

    /// When `sequence` is due to be handed up, on our clock. Nil before the
    /// first packet has anchored the timeline.
    func deliveryTime(of packet: DataPacketFrame) -> UInt32? {
        guard let peerTimestampBase, let arrivalBase else { return nil }
        let sincePeerBase = packet.timestamp &- peerTimestampBase
        return arrivalBase &+ sincePeerBase &+ latencyMicroseconds
    }

    /// In-order packets whose delivery time has passed. Stops at the first
    /// hole; see `dropExpired` for what happens when a hole is not filled.
    mutating func drain(now: UInt32) -> [DataPacketFrame] {

        var delivered: [DataPacketFrame] = []

        while let entry = entries[deliveryPoint] {

            if latencyMicroseconds > 0, let due = deliveryTime(of: entry.packet),
               SrtSequence.timeIsBefore(now, due) {
                break
            }

            if entry.deliverable { delivered.append(entry.packet) }
            entries[deliveryPoint] = nil
            statistics.delivered += 1
            statistics.bytesDelivered += entry.wirePayloadBytes
            deliveryPoint = SrtSequence.increment(deliveryPoint)
        }

        return delivered
    }

    /// Too-late packet drop: if the delivery point is a hole and the packet
    /// after it is already overdue, give up on the hole so playback continues.
    /// Returns how many sequence numbers were skipped.
    @discardableResult
    mutating func dropExpired(now: UInt32) -> Int {

        guard entries[deliveryPoint] == nil, let highest else { return 0 }
        guard SrtSequence.compare(deliveryPoint, highest) <= 0 else { return 0 }

        /// Find the next packet we do have.
        var candidate = deliveryPoint
        while entries[candidate] == nil {
            if SrtSequence.compare(candidate, highest) >= 0 { return 0 }
            candidate = SrtSequence.increment(candidate)
        }

        guard let next = entries[candidate], let due = deliveryTime(of: next.packet),
              !SrtSequence.timeIsBefore(now, due) else {
            return 0
        }

        let skipped = SrtSequence.offset(from: deliveryPoint, to: candidate)
        removeFromLoss(from: deliveryPoint, to: SrtSequence.decrement(candidate))
        deliveryPoint = candidate
        statistics.dropped += skipped
        return skipped
    }

    /// The sender asked us to forget a range (DROPREQ). Packets already held
    /// stay and are delivered; only the missing ones are given up on.
    ///
    /// As libsrt's `CRcvBuffer::dropMessage`, a range wholly behind the
    /// delivery point, or starting beyond what the buffer can hold, is
    /// ignored, and one reaching past the buffer is cut at its end.
    mutating func drop(from first: UInt32, to last: UInt32) {
        guard SrtSequence.compare(first, last) <= 0,
              SrtSequence.compare(last, deliveryPoint) >= 0 else { return }

        let start = SrtSequence.compare(first, deliveryPoint) < 0 ? deliveryPoint : first
        guard SrtSequence.offset(from: deliveryPoint, to: start) < capacity else { return }
        let end = SrtSequence.offset(from: deliveryPoint, to: last) < capacity
            ? last
            : SrtSequence.increment(deliveryPoint, by: capacity - 1)

        removeFromLoss(from: start, to: end)

        /// A range reaching past the newest packet seen moves that mark, so
        /// the next arrival does not report the range as a fresh gap.
        let seen = highest ?? SrtSequence.decrement(deliveryPoint)
        let reachesPastSeen = SrtSequence.compare(start, SrtSequence.increment(seen)) <= 0
            && SrtSequence.compare(end, seen) > 0

        /// Skip the hole at the delivery point, stopping at a packet we hold.
        /// Nothing is held beyond `seen`, so the walk ends there.
        if start == deliveryPoint {
            let from = deliveryPoint
            let ceiling = SrtSequence.compare(end, seen) < 0 ? end : seen
            while SrtSequence.compare(deliveryPoint, ceiling) <= 0, entries[deliveryPoint] == nil {
                deliveryPoint = SrtSequence.increment(deliveryPoint)
            }
            if SrtSequence.compare(deliveryPoint, seen) > 0, reachesPastSeen {
                deliveryPoint = SrtSequence.increment(end)
            }
            statistics.dropped += SrtSequence.offset(from: from, to: deliveryPoint)
        }

        if reachesPastSeen, highest != nil { highest = end }
    }

    // MARK: ACK support

    /// First sequence number not yet received in order: what an ACK reports.
    var acknowledgeSequence: UInt32 {
        var sequence = deliveryPoint
        while entries[sequence] != nil {
            sequence = SrtSequence.increment(sequence)
        }
        return sequence
    }

    /// Packets we could still take before overflowing.
    var availableCapacity: Int {
        guard let highest else { return capacity }
        return max(0, capacity - SrtSequence.offset(from: deliveryPoint, to: highest) - 1)
    }

    // MARK: Loss list

    /// Ranges not reported within `interval` of `now`, marked as reported.
    mutating func lossesToReport(now: UInt32, interval: UInt32) -> [LossRange] {
        var due: [LossRange] = []
        for index in lossList.indices {
            let range = lossList[index]
            if range.reported == 0 || SrtClock.elapsed(from: range.reported, to: now) >= interval {
                lossList[index].reported = now
                due.append(lossList[index])
            }
        }
        return due
    }

    /// Forgets every loss record inside `first...last`, trimming ranges that
    /// straddle an end.
    private mutating func removeFromLoss(from first: UInt32, to last: UInt32) {
        var kept: [LossRange] = []
        for range in lossList {
            if SrtSequence.compare(range.last, first) < 0 || SrtSequence.compare(range.first, last) > 0 {
                kept.append(range)
                continue
            }
            if SrtSequence.compare(range.first, first) < 0 {
                kept.append(LossRange(first: range.first, last: SrtSequence.decrement(first), reported: range.reported))
            }
            if SrtSequence.compare(range.last, last) > 0 {
                kept.append(LossRange(first: SrtSequence.increment(last), last: range.last, reported: range.reported))
            }
        }
        lossList = kept
    }

    private mutating func removeFromLoss(_ sequence: UInt32) {
        guard let index = lossList.firstIndex(where: {
            SrtSequence.compare(sequence, $0.first) >= 0 && SrtSequence.compare(sequence, $0.last) <= 0
        }) else { return }

        let range = lossList.remove(at: index)

        if SrtSequence.compare(range.first, sequence) < 0 {
            lossList.insert(LossRange(first: range.first, last: SrtSequence.decrement(sequence), reported: range.reported), at: index)
        }
        if SrtSequence.compare(sequence, range.last) < 0 {
            let after = LossRange(first: SrtSequence.increment(sequence), last: range.last, reported: range.reported)
            let position = SrtSequence.compare(range.first, sequence) < 0 ? index + 1 : index
            lossList.insert(after, at: position)
        }
    }
}

extension SrtSequence {
    /// Wrap-aware "is `now` before `deadline`" on the 32-bit microsecond clock.
    static func timeIsBefore(_ now: UInt32, _ deadline: UInt32) -> Bool {
        Int32(bitPattern: now &- deadline) < 0
    }
}
