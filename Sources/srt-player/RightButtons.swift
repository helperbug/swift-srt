//
//  RightButtons.swift
//  srt-player
//
//  Rate, LIVE, snapshot, statistics, full screen.
//

import SwiftUI
import SwiftSrtMedia

struct RightButtons: View {

    let model: PlayerModel
    let renderer: SrtVideoRenderer

    var body: some View {
        HStack(spacing: 4) {
            RateMenu(model: model, renderer: renderer)
            LiveButton(renderer: renderer, action: model.goLive)
                .padding(.horizontal, 6)
            BarButton("Save Snapshot", systemImage: "camera", action: model.saveSnapshot)
            BarButton(model.showStats ? "Hide Statistics" : "Show Statistics", systemImage: "info.circle",
                      isOn: model.showStats, action: model.toggleStats)
            BarButton("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right", action: model.toggleFullScreen)
        }
    }
}
