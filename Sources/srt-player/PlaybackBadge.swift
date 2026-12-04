//
//  PlaybackBadge.swift
//  srt-player
//
//  A red dot and LIVE, or PAUSED, or the seconds behind live.
//

import SwiftUI
import SwiftSrtMedia

struct PlaybackBadge: View {

    let renderer: SrtVideoRenderer
    /// The tick that asked for this drawing: how far behind live changes
    /// with no observable property changing, so the date is what changes.
    let now: Date

    var body: some View {
        switch renderer.playback {
        case .live:
            HStack(spacing: 6) {
                Circle().fill(Theme.live).frame(width: 8, height: 8)
                Text("LIVE")
            }
            .font(.caption.bold())
            .foregroundStyle(Theme.live)
            .accessibilityElement(children: .combine)
        case .paused:
            HStack(spacing: 6) {
                Image(systemName: "pause.fill")
                Text("PAUSED")
                if let timeline = renderer.timeline {
                    Text("· \(Formatting.behind(timeline.behindLive)) behind")
                        .monospacedDigit()
                }
            }
            .font(.caption.bold())
            .foregroundStyle(Theme.behind)
            .accessibilityElement(children: .combine)
        case .timeshift(let rate):
            HStack(spacing: 6) {
                Image(systemName: "play.fill")
                if let timeline = renderer.timeline {
                    Text("\(Formatting.behind(timeline.behindLive)) behind")
                        .monospacedDigit()
                }
                if rate != 1 {
                    Text(Formatting.rate(rate))
                }
            }
            .font(.caption.bold())
            .foregroundStyle(Theme.behind)
            .accessibilityElement(children: .combine)
        }
    }
}
