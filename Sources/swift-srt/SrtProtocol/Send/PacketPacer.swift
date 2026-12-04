import Foundation

/// A bounded data-only token bucket. Control traffic never enters this queue.
/// Clock and output are injected so loss, wrap and stalls are deterministic.
struct PacketPacer {
    struct Pending {
        let packet: SrtPacket
        let body: Data
        var bytes: Int { 16 + body.count }
    }
    let bytesPerSecond: Int
    let capacity: Int
    private var fresh: [Pending] = []
    private var repairs: [Pending] = []
    private var freshHead = 0
    private var repairHead = 0
    private var sequences: Set<UInt32> = []
    private var credit: Double = 0
    private var previous: UInt32
    private(set) var sent = 0
    private(set) var expired = 0
    private(set) var rejected = 0
    var count: Int { sequences.count }
    // Keep one packet of quantization headroom in addition to 2 ms of credit.
    // Otherwise fractional tokens are lost before the next packet can fit.
    private var burst: Double { Double(1472 + bytesPerSecond / 500) }

    init(bytesPerSecond: Int, now: UInt32, capacity: Int = 8192) {
        self.bytesPerSecond = bytesPerSecond
        self.capacity = capacity
        previous = now
        credit = Double(1472 + bytesPerSecond / 500)
    }

    mutating func enqueue(_ packet: SrtPacket, body: Data) {
        let sequence = packet.field1 & 0x7fff_ffff
        guard !sequences.contains(sequence) else { return }
        guard count < capacity else { rejected += 1; return }
        sequences.insert(sequence)
        let pending = Pending(packet: packet, body: body)
        if packet.field2 & 0x0400_0000 != 0 { repairs.append(pending) }
        else { fresh.append(pending) }
    }

    mutating func drain(now: UInt32, lifetime: UInt32, send: (SrtPacket, Data) -> Void) {
        credit = min(burst, credit + Double(SrtClock.elapsed(from: previous, to: now)) * Double(bytesPerSecond) / 1_000_000)
        previous = now
        while repairHead < repairs.count || freshHead < fresh.count {
            let repairing = repairHead < repairs.count
            let next = repairing ? repairs[repairHead] : fresh[freshHead]
            let stale = SrtClock.elapsed(from: next.packet.timestamp, to: now) > lifetime
            guard stale || Double(next.bytes) <= credit else { break }
            if repairing { repairHead += 1 } else { freshHead += 1 }
            sequences.remove(next.packet.field1 & 0x7fff_ffff)
            if stale { expired += 1 }
            else {
                credit -= Double(next.bytes)
                sent += 1
                send(next.packet, next.body)
            }
        }
        // Release sent payloads even during a sustained, never-empty stream.
        if freshHead > 0 { fresh.removeFirst(freshHead); freshHead = 0 }
        if repairHead > 0 { repairs.removeFirst(repairHead); repairHead = 0 }
    }
}
