//
//  PlayerModel.swift
//  srt-player
//
//  What the window shows and what the menus do: the player, which of its
//  streams has the controls, how the streams are laid out, and the sheets
//  and panels that are open. Playback commands go to the focused stream.
//

import Foundation
import Observation
import SwiftSrt
import SwiftSrtMedia
import SwiftUI

@MainActor
@Observable
final class PlayerModel {

    enum Layout: Equatable {
        /// The focused stream fills the window.
        case single
        /// Every stream in a grid; the focused one has the controls.
        case grid
    }

    let player: SrtPlayer
    let launch: Launch

    var focusedId: UInt32?
    var layout: Layout = .single
    var showStats = true
    var showInspector = false
    var controlsVisible = true

    var isOpenSheetShown = false
    var openForm = OpenStreamForm()

    var failure: String?
    var isShowingFailure = false

    var snapshot: PNGDocument?
    var snapshotName = "snapshot.png"
    var isSavingSnapshot = false

    /// Addresses opened before, newest first, without their passphrases.
    private(set) var recents: [String]

    @ObservationIgnored private var hideControls: Task<Void, Never>?
    private static let recentsKey = "recents"

    init(launch: Launch) {
        self.launch = launch
        player = SrtPlayer(rendering: launch.rendering, traceURL: launch.trace)
        recents = UserDefaults.standard.stringArray(forKey: Self.recentsKey) ?? []
        openForm.delayMs = Formatting.milliseconds(launch.rendering.presentationDelay)
        openForm.rewindSeconds = Int(launch.rendering.rewindWindow.components.seconds)
        openForm.lossRecovery = launch.rendering.lossRecovery
        layout = launch.grid ? .grid : .single
    }

    // MARK: Streams

    var streams: [SrtPlayerStream] { player.ordered }

    /// The stream the controls drive: the one chosen, else the newest.
    var focused: SrtPlayerStream? {
        focusedId.flatMap { player.streams[$0] } ?? player.newest
    }

    var renderer: SrtVideoRenderer? { focused?.renderer }

    /// What the grid shows: more than one stream, when asked for.
    var showsGrid: Bool { layout == .grid && streams.count > 1 }

    var title: String {
        if streams.isEmpty { return "swift-srt player — \(status)" }
        if showsGrid { return "swift-srt player — \(streams.count) streams" }
        return "\(focused?.name ?? "") — swift-srt player"
    }

    /// One line on the player's state, for the title and the empty window.
    var status: String {
        switch player.state {
        case .idle: return "nothing open"
        case .listening(let ports): return "listening on " + ports.map { ":\($0)" }.joined(separator: " ")
        case .connecting: return "calling"
        case .playing: return "playing"
        case .ended: return player.ports.isEmpty ? "the stream ended" : "the stream ended; listening on " + player.ports.map { ":\($0)" }.joined(separator: " ")
        case .failed(let reason): return reason
        }
    }

    /// Opens what the command line asked for, then keeps the terminal told.
    func start() async {
        for url in launch.urls {
            await open(url, rendering: launch.rendering, remember: false)
        }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            print("── \(player.summary)")
        }
    }

    func open(_ url: SrtURL, rendering: SrtRenderOptions, remember: Bool = true) async {
        print("srt-player opening \(url.redacted)")
        do {
            if let stream = try await player.open(url, rendering: rendering) {
                focusedId = stream.socketId
            }
            if remember { addRecent(url) }
        } catch {
            print("srt-player: \(url.redacted): \(error)")
            failure = "\(url.redacted)\n\(error)"
            isShowingFailure = true
        }
    }

    func showOpenSheet() {
        isOpenSheetShown = true
    }

    /// The sheet's Open button: the form becomes an address and is opened.
    func submitOpenForm() {
        guard let url = openForm.url else { return }
        let rendering = openForm.rendering
        isOpenSheetShown = false
        Task { await open(url, rendering: rendering) }
    }

    /// Fills the form from a recent address; the passphrase is typed again.
    func useRecent(_ text: String) {
        guard let url = try? SrtURL(text) else { return }
        openForm = OpenStreamForm(url, rendering: openForm.rendering)
    }

    private func addRecent(_ url: SrtURL) {
        var remembered = url
        remembered.options.passphrase = nil
        let text = remembered.description
        recents.removeAll { $0 == text }
        recents.insert(text, at: 0)
        recents = Array(recents.prefix(8))
        UserDefaults.standard.set(recents, forKey: Self.recentsKey)
    }

    func focus(_ stream: SrtPlayerStream) {
        focusedId = stream.socketId
        noteActivity()
    }

    /// ⌘1 to ⌘9: the streams in the order they came up.
    func focus(index: Int) {
        guard streams.indices.contains(index) else { return }
        focusedId = streams[index].socketId
    }

    func close(_ stream: SrtPlayerStream) {
        player.close(stream)
    }

    func closeFocused() {
        guard let focused else { return }
        close(focused)
    }

    func toggleLayout() {
        layout = layout == .single ? .grid : .single
    }

    func toggleStats() {
        showStats.toggle()
    }

    func toggleInspector() {
        showInspector.toggle()
    }

    // MARK: Playback

    func togglePlayback() {
        renderer?.togglePlayback()
        noteActivity()
    }

    func step(_ direction: SrtVideoRenderer.StepDirection) {
        renderer?.step(direction)
        noteActivity()
    }

    func skip(_ seconds: Double) {
        renderer?.skip(by: seconds)
        noteActivity()
    }

    func goLive() {
        renderer?.goLive()
        noteActivity()
    }

    func setRate(_ rate: Double) {
        renderer?.setRate(rate)
        noteActivity()
    }

    /// The next rate down or up the list the renderer offers.
    func changeRate(by steps: Int) {
        guard let renderer else { return }
        let rates = SrtVideoRenderer.rates
        let current = rates.firstIndex(of: renderer.rate) ?? rates.firstIndex(of: 1) ?? 0
        let index = min(max(current + steps, 0), rates.count - 1)
        setRate(rates[index])
    }

    /// Scrubbing: the drag pauses, each move seeks, and the release plays
    /// again if it was playing.
    private var wasPlayingBeforeScrub = false

    func scrubBegan() {
        guard let renderer else { return }
        wasPlayingBeforeScrub = renderer.playback != .paused
        renderer.pause()
        noteActivity()
    }

    func scrub(to seconds: Double) {
        renderer?.seek(to: seconds)
    }

    func scrubEnded() {
        if wasPlayingBeforeScrub { renderer?.play() }
        noteActivity()
    }

    func saveSnapshot() {
        guard let focused else { return }
        guard let data = focused.renderer.snapshotPNG() else {
            failure = "There is no picture to save yet."
            isShowingFailure = true
            return
        }
        let clock = Formatting.clock(focused.renderer.currentTime ?? 0).replacing(":", with: ".")
        snapshotName = "\(focused.name) \(clock).png"
        snapshot = PNGDocument(data: data)
        isSavingSnapshot = true
    }

    func toggleFullScreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
    }

    // MARK: Controls

    /// The pointer moved or a key was pressed: the controls show, and hide
    /// again after a while when the picture is live.
    func noteActivity() {
        controlsVisible = true
        hideControls?.cancel()
        hideControls = Task { [weak self] in
            try? await Task.sleep(for: Theme.controlsHideAfter)
            guard !Task.isCancelled, let self else { return }
            if self.renderer?.playback ?? .live == .live { self.controlsVisible = false }
        }
    }

    func keepControls() {
        hideControls?.cancel()
        controlsVisible = true
    }
}
