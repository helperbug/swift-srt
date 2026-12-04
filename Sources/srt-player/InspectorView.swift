//
//  InspectorView.swift
//  srt-player
//
//  Every stream in a list, the focused one's numbers below it, and what
//  the player is listening on at the bottom.
//

import SwiftUI
import SwiftSrtMedia

struct InspectorView: View {

    @Bindable var model: PlayerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            List(model.streams, selection: $model.focusedId) { stream in
                StreamRow(stream: stream, index: model.streams.firstIndex { $0.id == stream.id } ?? 0)
                    .tag(stream.id)
            }
            .listStyle(.sidebar)
            .frame(minHeight: 160)

            Divider()

            if let stream = model.focused {
                StreamDetails(model: model, stream: stream)
                    .padding()
            } else {
                ContentUnavailableView("No streams", systemImage: "dot.radiowaves.left.and.right",
                                       description: Text("Open one with ⌘O."))
            }

            Spacer(minLength: 0)

            Text(model.status)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .padding()
        }
        .navigationTitle("Streams")
    }
}
