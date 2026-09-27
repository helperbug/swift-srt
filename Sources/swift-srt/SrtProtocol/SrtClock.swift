//
//  SrtClock.swift
//  swift-srt
//
//  SRT timestamps are microseconds since the socket came up, in 32 bits, so
//  they wrap every 71 minutes. Every timestamp a connection sends is a reading
//  of one of these: a control packet carries the time it is sent, a data
//  packet the time it was first sent, on that transmission and on every
//  retransmission. Every RTT it measures is a difference of two readings.
//

import Foundation

final class SrtClock: Sendable {

    private let start: ContinuousClock.Instant

    init() {
        start = ContinuousClock.now
    }

    /// Microseconds since the clock started, wrapped to 32 bits.
    var now: UInt32 {
        let elapsed = ContinuousClock.now - start
        let components = elapsed.components
        let microseconds = UInt64(components.seconds) &* 1_000_000 &+ UInt64(components.attoseconds / 1_000_000_000_000)
        return UInt32(truncatingIfNeeded: microseconds)
    }

    /// Elapsed between two readings, wrap-aware. Only meaningful when the true
    /// gap is under about 35 minutes, which every use here is: they measure
    /// seconds at most.
    ///
    /// When `later` is in fact the older reading, the answer is zero. An
    /// unsigned difference made it 71 minutes, and the sender took a packet
    /// it had sent 81 microseconds before for one long expired.
    static func elapsed(from earlier: UInt32, to later: UInt32) -> UInt32 {
        let difference = Int32(bitPattern: later &- earlier)
        return difference < 0 ? 0 : UInt32(difference)
    }
}
