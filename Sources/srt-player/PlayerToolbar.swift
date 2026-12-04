//
//  PlayerToolbar.swift
//  srt-player
//
//  The three buttons at the top right: open, grid, inspector.
//

import SwiftUI

struct PlayerToolbar: ToolbarContent {

    @Bindable var model: PlayerModel

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Open Stream", systemImage: "plus", action: model.showOpenSheet)
            Toggle("Show All Streams", systemImage: "square.grid.2x2", isOn: gridShown)
                .disabled(model.streams.count < 2)
            Toggle("Inspector", systemImage: "sidebar.trailing", isOn: $model.showInspector)
        }
    }

    private var gridShown: Binding<Bool> {
        Binding(get: { model.layout == .grid }, set: { model.layout = $0 ? .grid : .single })
    }
}
