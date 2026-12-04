//
//  StatsOverlay.swift
//  srt-player
//
//  The numbers that say how the link and the picture are doing, in a
//  corner, refreshed with the statistics about once a second.
//

import SwiftUI
import SwiftSrtMedia

struct StatsOverlay: View {

    let stream: SrtPlayerStream

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            StatsTable(stream: stream, now: context.date)
        }
    }
}

struct StatsTable: View {

    let stream: SrtPlayerStream
    /// The tick that asked for this drawing; see PlaybackBadge.
    let now: Date

    var body: some View {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 2) {
                let renderer = stream.renderer
                let statistics = stream.statistics
                StatRow("bitrate", Formatting.bitrate(stream.bitsPerSecond))
                StatRow("rtt", Formatting.milliseconds(statistics?.rttMicroseconds ?? 0))
                StatRow("latency", "\(Int((statistics?.latencyMicroseconds ?? 0) / 1_000)) ms")
                StatRow("lost · retrans · dropped",
                        "\(statistics?.buffer.lost ?? 0) · \(statistics?.buffer.retransmitted ?? 0) · \(statistics?.buffer.dropped ?? 0)")
                StatRow("frames · late", "\(renderer.framesPresented) · \(renderer.framesLate)")
                StatRow("rewind", "\(Formatting.behind(Formatting.seconds(renderer.rewind.duration))) of \(Int(renderer.options.rewindWindow.components.seconds)) s · \(Formatting.bytes(renderer.rewind.bytes))")
                StatRow("clock", Formatting.rate(renderer.clockRate))
            }
            .font(.caption.monospaced())
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
    }
}

struct StatRow: View {

    let label: String
    let value: String

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
        }
    }
}
