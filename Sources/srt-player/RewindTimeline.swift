//
//  RewindTimeline.swift
//  srt-player
//
//  The rewind buffer as a track: the window back from live, what is
//  buffered of it, the playhead, and a red mark at the live edge. Drag
//  anywhere on it to scrub; a tag over the thumb says where.
//

import SwiftUI
import SwiftSrtMedia

struct RewindTimeline: View {

    let timeline: SrtVideoRenderer.Timeline?
    /// The tick that asked for this drawing; see PlaybackBadge.
    let now: Date
    let onScrubBegan: () -> Void
    let onScrub: (Double) -> Void
    let onScrubEnded: () -> Void

    @State private var isScrubbing = false
    @State private var scrubFraction = 1.0

    /// Where the window starts: the live edge less the window.
    private var domainStart: Double { (timeline?.end ?? 0) - (timeline?.window ?? 60) }
    private var window: Double { max(timeline?.window ?? 60, 0.001) }

    private func fraction(of seconds: Double) -> Double {
        min(max((seconds - domainStart) / window, 0), 1)
    }

    private var playhead: Double {
        isScrubbing ? scrubFraction : fraction(of: timeline?.position ?? domainStart)
    }

    private var buffered: Double { fraction(of: timeline?.start ?? domainStart) }

    var body: some View {
        /// The track's width is what a drag position means; the reader is
        /// the one way to have it.
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .topLeading) {
                Capsule()
                    .fill(.quaternary)
                    .frame(height: 6)
                    .offset(y: 4)
                Capsule()
                    .fill(.secondary)
                    .frame(width: max(0, (playhead - buffered) * width), height: 6)
                    .offset(x: buffered * width, y: 4)
                if timeline?.isLive == false {
                    Capsule()
                        .fill(Theme.behind.opacity(0.35))
                        .frame(width: max(0, (1 - playhead) * width), height: 6)
                        .offset(x: playhead * width, y: 4)
                }
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Theme.live)
                    .frame(width: 3, height: 12)
                    .offset(x: width - 1, y: 1)

                Circle()
                    .fill(.white)
                    .frame(width: 14, height: 14)
                    .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
                    .overlay {
                        Circle().strokeBorder(Theme.live, lineWidth: timeline?.isLive ?? true ? 3 : 0)
                    }
                    .offset(x: playhead * width - 7)

                TimelineTicks(window: window)
                    .offset(y: 16)

                if isScrubbing, let timeline {
                    ScrubTag(seconds: domainStart + scrubFraction * window, behind: timeline.end - (domainStart + scrubFraction * window))
                        .offset(x: min(max(playhead * width - 96, 0), width - 192), y: -46)
                }
            }
            .contentShape(.rect)
            .gesture(drag(width: width))
        }
        .accessibilityElement()
        .accessibilityLabel("Rewind timeline")
        .accessibilityValue(timeline.map { Formatting.behind($0.behindLive) + " behind live" } ?? "")
    }

    private func drag(width: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard timeline != nil else { return }
                if !isScrubbing {
                    isScrubbing = true
                    onScrubBegan()
                }
                scrubFraction = min(max(value.location.x / width, 0), 1)
                onScrub(domainStart + scrubFraction * window)
            }
            .onEnded { _ in
                guard isScrubbing else { return }
                isScrubbing = false
                onScrubEnded()
            }
    }
}
