//
//  RttEstimator.swift
//  swift-srt
//
//  Smoothed round-trip time, as the spec has it: each sample moves RTT by
//  an eighth and its variance by a quarter.
//

import Foundation

struct RttEstimator: Sendable {

    /// Microseconds.
    private(set) var rtt: UInt32
    private(set) var variance: UInt32
    private(set) var samples = 0

    /// Ten seconds. Anything beyond this is a wrapped or reordered timestamp,
    /// or a peer making numbers up, not a round trip. Held to this, none of the
    /// sums below can leave 32 bits.
    static let maximumSample: UInt32 = 10_000_000

    init(initialRtt: UInt32 = 100_000, initialVariance: UInt32 = 50_000) {
        rtt = initialRtt
        variance = initialVariance
    }

    mutating func add(sample: UInt32) {
        guard sample > 0, sample <= Self.maximumSample else { return }

        samples += 1

        if samples == 1 {
            rtt = sample
            variance = sample / 2
            return
        }

        let deviation = rtt > sample ? rtt - sample : sample - rtt
        variance = (variance * 3 + deviation) / 4
        rtt = (rtt * 7 + sample) / 8
    }

    /// How long to wait before asking again for something already asked for.
    /// Half of RTT + 4 RTTVar, floored so a fast link does not NAK-storm.
    var nakInterval: UInt32 {
        max(20_000, (rtt + 4 * variance) / 2)
    }
}
