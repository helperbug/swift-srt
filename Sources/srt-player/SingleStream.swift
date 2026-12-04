//
//  SingleStream.swift
//  srt-player
//
//  One stream's picture filling the stage. A double click goes full screen.
//

import SwiftUI
import SwiftSrtMedia

struct SingleStream: View {

    let model: PlayerModel
    let stream: SrtPlayerStream

    var body: some View {
        /// The view keeps the layer it was made with, so a new stream needs
        /// a new view: hence the id.
        SrtVideoView(renderer: stream.renderer)
            .id(stream.socketId)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
            .onTapGesture(count: 2, perform: model.toggleFullScreen)
            .accessibilityLabel("Video from \(stream.name)")
    }
}
