//
//  Formatting.swift
//  srt-player
//
//  The stream's clock, rates and bit rates as text, the same way everywhere.
//

import Foundation

enum Formatting {

    /// Seconds of the stream's clock as mm:ss.mmm, with hours once there are any.
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "--:--.---" }
        let whole = max(0, seconds)
        let pattern: Duration.TimeFormatStyle.Pattern = whole >= 3_600
            ? .hourMinuteSecond(padHourToLength: 1, fractionalSecondsLength: 3)
            : .minuteSecond(padMinuteToLength: 2, fractionalSecondsLength: 3)
        return Duration.seconds(whole).formatted(.time(pattern: pattern))
    }

    /// Seconds behind live, as "12.4 s".
    static func behind(_ seconds: Double) -> String {
        seconds.formatted(.number.precision(.fractionLength(1))) + " s"
    }

    static func rate(_ rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    /// Bits per second as kb/s or Mb/s.
    static func bitrate(_ bitsPerSecond: Int) -> String {
        if bitsPerSecond >= 1_000_000 {
            return (Double(bitsPerSecond) / 1_000_000).formatted(.number.precision(.fractionLength(1...2))) + " Mb/s"
        }
        return (Double(bitsPerSecond) / 1_000).formatted(.number.precision(.fractionLength(0))) + " kb/s"
    }

    static func milliseconds(_ microseconds: UInt32) -> String {
        (Double(microseconds) / 1_000).formatted(.number.precision(.fractionLength(1))) + " ms"
    }

    static func bytes(_ count: Int) -> String {
        ByteCountFormatStyle(style: .file).format(Int64(count))
    }

    static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    static func milliseconds(_ duration: Duration) -> Int {
        Int((seconds(duration) * 1_000).rounded())
    }
}
