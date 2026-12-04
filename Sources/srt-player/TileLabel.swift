//
//  TileLabel.swift
//  srt-player
//
//  The name strip in a tile's corner: a dot for how the stream is doing,
//  its name, its rate and round trip.
//

import SwiftUI
import SwiftSrtMedia

struct TileLabel: View {

    let stream: SrtPlayerStream

    private var dot: Color {
        switch stream.renderer.state {
        case .playing: stream.renderer.playback == .live ? Theme.live : Theme.behind
        case .waitingForKeyframe, .stalled: Theme.behind
        case .failed: Theme.live
        case .idle: .secondary
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(dot)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(stream.name)
                .font(.caption.bold())
            if let statistics = stream.statistics {
                Text("\(Formatting.bitrate(stream.bitsPerSecond)) · \(Formatting.milliseconds(statistics.rttMicroseconds))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: .capsule)
    }
}
