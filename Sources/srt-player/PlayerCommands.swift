//
//  PlayerCommands.swift
//  srt-player
//
//  The menus, and with them every keyboard shortcut. Playback keys drive
//  the focused stream and are plain keys, as in QuickTime Player; they
//  stand down while the Open Stream sheet has the keyboard.
//

import SwiftUI
import SwiftSrtMedia

struct PlayerCommands: Commands {

    let model: PlayerModel

    private var hasStream: Bool { model.focused != nil && !model.isOpenSheetShown }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open Stream…", systemImage: "plus", action: model.showOpenSheet)
                .keyboardShortcut("o")
            Button("Close Stream", systemImage: "xmark", action: model.closeFocused)
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(model.focused == nil)
        }

        CommandGroup(replacing: .saveItem) {
            Button("Save Snapshot…", systemImage: "camera", action: model.saveSnapshot)
                .keyboardShortcut("s")
                .disabled(model.focused == nil)
        }

        CommandMenu("Playback") {
            Button(model.renderer?.playback == .paused ? "Play" : "Pause",
                   systemImage: model.renderer?.playback == .paused ? "play.fill" : "pause.fill",
                   action: model.togglePlayback)
                .keyboardShortcut(.space, modifiers: [])
                .disabled(!hasStream)
            Button("Go Live", systemImage: "dot.radiowaves.left.and.right", action: model.goLive)
                .keyboardShortcut("l", modifiers: [])
                .disabled(!hasStream || model.renderer?.playback == .live)

            Divider()

            Button("Previous Frame", systemImage: "backward.frame", action: stepBackward)
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(!hasStream)
            Button("Next Frame", systemImage: "forward.frame", action: stepForward)
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(!hasStream)
            Button("Back 10 Seconds", systemImage: "gobackward.10", action: skipBack)
                .keyboardShortcut(.leftArrow, modifiers: [.shift])
                .disabled(!hasStream)
            Button("Forward 10 Seconds", systemImage: "goforward.10", action: skipForward)
                .keyboardShortcut(.rightArrow, modifiers: [.shift])
                .disabled(!hasStream)

            Divider()

            Button("Slower", systemImage: "tortoise", action: slower)
                .keyboardShortcut("[", modifiers: [])
                .disabled(!hasStream)
            Button("Faster", systemImage: "hare", action: faster)
                .keyboardShortcut("]", modifiers: [])
                .disabled(!hasStream)
            Button("Normal Speed", systemImage: "speedometer", action: normalSpeed)
                .keyboardShortcut("=", modifiers: [])
                .disabled(!hasStream)
        }

        CommandMenu("Streams") {
            Button(model.layout == .grid ? "Show One Stream" : "Show All Streams", systemImage: "square.grid.2x2", action: model.toggleLayout)
                .keyboardShortcut("g")
            Button(model.showStats ? "Hide Statistics" : "Show Statistics", systemImage: "info.circle", action: model.toggleStats)
                .keyboardShortcut("i")
            Button(model.showInspector ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.trailing", action: model.toggleInspector)
                .keyboardShortcut("i", modifiers: [.command, .option])

            Divider()

            ForEach(Array(model.streams.prefix(9).enumerated()), id: \.element.id) { index, stream in
                Button(stream.name) { model.focus(index: index) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            }
        }
    }

    private func stepBackward() { model.step(.backward) }
    private func stepForward() { model.step(.forward) }
    private func skipBack() { model.skip(-10) }
    private func skipForward() { model.skip(10) }
    private func slower() { model.changeRate(by: -1) }
    private func faster() { model.changeRate(by: 1) }
    private func normalSpeed() { model.setRate(1) }
}
