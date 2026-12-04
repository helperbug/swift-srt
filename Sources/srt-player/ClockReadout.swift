//
//  ClockReadout.swift
//  srt-player
//
//  The stream's clock at the playhead, and a word on where that is.
//

import SwiftUI
import SwiftSrtMedia

struct ClockReadout: View {

    let renderer: SrtVideoRenderer
    let timeline: SrtVideoRenderer.Timeline?
    /// The tick that asked for this drawing; see PlaybackBadge.
    let now: Date

    private var caption: String {
        guard let timeline else { return "waiting for the first picture" }
        switch timeline.playback {
        case .live: return "at the live edge · \(Formatting.milliseconds(renderer.options.presentationDelay)) ms presentation delay"
        case .paused: return "paused · \(Formatting.behind(timeline.behindLive)) behind live · ← → steps one frame"
        case .timeshift(let rate): return "\(Formatting.behind(timeline.behindLive)) behind live" + (rate == 1 ? "" : " · \(Formatting.rate(rate))")
        }
    }

    var body: some View {
        VStack(spacing: 3) {
            Text(Formatting.clock(timeline?.position ?? 0))
                .font(.title3.monospacedDigit().bold())
            Text(caption)
                .font(.caption)
                .foregroundStyle(timeline?.isLive ?? true ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.behind))
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}
