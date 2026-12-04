//
//  StreamRow.swift
//  srt-player
//
//  One line per stream in the inspector: a dot for its state, its name,
//  its picture and rate, and the key that focuses it.
//

import SwiftUI
import SwiftSrtMedia

struct StreamRow: View {

    let stream: SrtPlayerStream
    let index: Int

    private var dot: Color {
        switch stream.renderer.state {
        case .playing: Theme.healthy
        case .waitingForKeyframe, .stalled, .idle: Theme.behind
        case .failed: Theme.live
        }
    }

    private var detail: String {
        var parts: [String] = []
        if let size = stream.renderer.videoSize {
            parts.append("\(Int(size.height))p \(stream.renderer.codec == .hevc ? "HEVC" : "H.264")")
        } else {
            parts.append("waiting for keyframe")
        }
        if let statistics = stream.statistics {
            parts.append(Formatting.bitrate(stream.bitsPerSecond))
            parts.append("rtt \(Formatting.milliseconds(statistics.rttMicroseconds))")
            parts.append("lost \(statistics.buffer.lost)")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(dot)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(stream.name)
                    .font(.callout.bold())
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if index < 9 {
                Text("⌘\(index + 1)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }
}
