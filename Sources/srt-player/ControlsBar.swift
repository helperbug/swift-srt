//
//  ControlsBar.swift
//  srt-player
//
//  The transport: the rewind timeline over a row of frame, skip and
//  play buttons, the clock, the rate, LIVE, snapshot, statistics and full
//  screen. Everything acts on the focused stream.
//

import SwiftUI
import SwiftSrtMedia

struct ControlsBar: View {

    let model: PlayerModel
    let stream: SrtPlayerStream

    var body: some View {
        /// The playhead moves every frame: redraw ten times a second.
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            let renderer = stream.renderer
            let timeline = renderer.timeline
            VStack(spacing: 6) {
                RewindTimeline(timeline: timeline, now: context.date,
                               onScrubBegan: model.scrubBegan, onScrub: model.scrub, onScrubEnded: model.scrubEnded)
                    .frame(height: 36)

                HStack(spacing: 0) {
                    TransportButtons(model: model, renderer: renderer)
                    Spacer(minLength: 16)
                    ClockReadout(renderer: renderer, timeline: timeline, now: context.date)
                    Spacer(minLength: 16)
                    RightButtons(model: model, renderer: renderer)
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 14)
            .padding(.bottom, 8)
            .glassEffect(.regular, in: .rect(cornerRadius: Theme.barRadius))
            .onHover(perform: hovering)
        }
    }

    private func hovering(_ inside: Bool) {
        if inside { model.keepControls() } else { model.noteActivity() }
    }
}
