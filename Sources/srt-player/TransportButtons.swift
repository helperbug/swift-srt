//
//  TransportButtons.swift
//  srt-player
//
//  Frame back, 10 s back, play or pause, 10 s on, frame on.
//

import SwiftUI
import SwiftSrtMedia

struct TransportButtons: View {

    let model: PlayerModel
    let renderer: SrtVideoRenderer

    var body: some View {
        HStack(spacing: 2) {
            BarButton("Previous Frame", systemImage: "backward.frame.fill", action: stepBackward)
            BarButton("Back 10 Seconds", systemImage: "gobackward.10", action: skipBack)
            BarButton(renderer.playback == .paused ? "Play" : "Pause",
                      systemImage: renderer.playback == .paused ? "play.fill" : "pause.fill",
                      size: 52, action: model.togglePlayback)
            BarButton("Forward 10 Seconds", systemImage: "goforward.10", action: skipForward)
            BarButton("Next Frame", systemImage: "forward.frame.fill", action: stepForward)
        }
    }

    private func stepBackward() { model.step(.backward) }
    private func stepForward() { model.step(.forward) }
    private func skipBack() { model.skip(-10) }
    private func skipForward() { model.skip(10) }
}
