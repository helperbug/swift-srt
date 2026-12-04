//
//  TileNotice.swift
//  srt-player
//
//  A word in the middle of a tile whose picture is not moving.
//

import SwiftUI
import SwiftSrtMedia

struct TileNotice: View {

    let renderer: SrtVideoRenderer

    private var text: String {
        switch renderer.state {
        case .idle: "No picture yet"
        case .waitingForKeyframe: "Waiting for a keyframe"
        case .stalled: "Stalled"
        case .failed(let reason): "Decoder failed: \(reason)"
        case .playing: ""
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            if renderer.state == .waitingForKeyframe || renderer.state == .idle {
                ProgressView()
                    .controlSize(.small)
            }
            Text(text)
                .font(.callout.bold())
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.6))
    }
}
