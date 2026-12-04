//
//  Overlays.swift
//  srt-player
//
//  What sits over the picture: the status pill at the top left, the
//  statistics at the top right, the controls along the bottom. The
//  controls come and go with the pointer.
//

import SwiftUI
import SwiftSrtMedia

struct Overlays: View {

    let model: PlayerModel

    var body: some View {
        VStack {
            if let stream = model.focused {
                HStack(alignment: .top) {
                    StatusPill(stream: stream)
                    Spacer()
                    if model.showStats {
                        StatsOverlay(stream: stream)
                    }
                }
                .padding(.horizontal, Theme.overlayPadding)
                .padding(.top, Theme.overlayTop)
            }

            Spacer()

            if let stream = model.focused, model.controlsVisible || model.showsGrid {
                ControlsBar(model: model, stream: stream)
                    .frame(maxWidth: Theme.barWidth)
                    .padding(.horizontal, Theme.overlayPadding)
                    .padding(.bottom, Theme.overlayPadding + 8)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.controlsVisible)
        .ignoresSafeArea(edges: .top)
    }
}
