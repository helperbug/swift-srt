//
//  StreamTile.swift
//  srt-player
//
//  One stream in the grid: its picture, its name and rate, a ring when it
//  has the controls, and a way to close it.
//

import SwiftUI
import SwiftSrtMedia

struct StreamTile: View {

    let model: PlayerModel
    let stream: SrtPlayerStream
    let isFocused: Bool

    @State private var isHovering = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            SrtVideoView(renderer: stream.renderer)
                .id(stream.socketId)

            if stream.renderer.state != .playing {
                TileNotice(renderer: stream.renderer)
            }

            TileLabel(stream: stream)
                .padding(10)
        }
        .overlay(alignment: .topTrailing) {
            if isHovering || isFocused {
                Button("Close \(stream.name)", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .font(.caption.bold())
                    .frame(width: 26, height: 26)
                    .glassEffect(.regular, in: .circle)
                    .buttonStyle(.plain)
                    .padding(8)
            }
        }
        .clipShape(.rect(cornerRadius: Theme.tileRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.tileRadius)
                .strokeBorder(Theme.focus, lineWidth: isFocused ? 2 : 0)
        }
        .contentShape(.rect)
        .onTapGesture(count: 2, perform: showAlone)
        .onTapGesture(perform: focus)
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(stream.name)\(isFocused ? ", focused" : "")")
        .accessibilityAddTraits(.isButton)
    }

    private func focus() {
        model.focus(stream)
    }

    private func showAlone() {
        model.focus(stream)
        model.layout = .single
    }

    private func close() {
        model.close(stream)
    }
}
