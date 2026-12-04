//
//  StreamGrid.swift
//  srt-player
//
//  Every stream at once, in a mosaic that fits between the toolbar and the
//  controls.
//

import SwiftUI
import SwiftSrtMedia

struct StreamGrid: View {

    let model: PlayerModel

    var body: some View {
        MosaicLayout {
            ForEach(model.streams) { stream in
                StreamTile(model: model, stream: stream, isFocused: stream.socketId == model.focused?.socketId)
            }
        }
        .padding(.horizontal, Theme.tileSpacing)
        .padding(.top, Theme.toolbarHeight + Theme.tileSpacing)
        .padding(.bottom, Theme.controlsReserve)
    }
}
