//
//  Stage.swift
//  srt-player
//
//  The picture: one stream filling the window, every stream in a grid, or
//  a word on what the player is waiting for.
//

import SwiftUI
import SwiftSrtMedia

struct Stage: View {

    let model: PlayerModel

    var body: some View {
        if model.streams.isEmpty {
            ContentUnavailableView(model.status, systemImage: "dot.radiowaves.left.and.right",
                                   description: Text("Open a stream with ⌘O, or send one to this player."))
                .foregroundStyle(.white)
        } else if model.showsGrid {
            StreamGrid(model: model)
        } else if let stream = model.focused {
            SingleStream(model: model, stream: stream)
        }
    }
}
