//
//  PlayerWindow.swift
//  srt-player
//
//  The window: the picture under everything, the status and statistics
//  over it, the controls along the bottom, and the inspector and sheets.
//

import SwiftUI
import SwiftSrtMedia

struct PlayerWindow: View {

    @Bindable var model: PlayerModel

    var body: some View {
        ZStack {
            /// The picture runs under the toolbar, and stops at the inspector.
            Stage(model: model)
                .ignoresSafeArea(edges: .top)

            Overlays(model: model)
        }
        .background(.black)
        .navigationTitle(model.title)
        .toolbar { PlayerToolbar(model: model) }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .inspector(isPresented: $model.showInspector) {
            InspectorView(model: model)
                .inspectorColumnWidth(min: 260, ideal: 300, max: 440)
        }
        .sheet(isPresented: $model.isOpenSheetShown) {
            OpenStreamSheet(model: model)
        }
        .alert("Stream failed", isPresented: $model.isShowingFailure) { } message: {
            Text(model.failure ?? "")
        }
        .fileExporter(isPresented: $model.isSavingSnapshot, document: model.snapshot, contentType: .png,
                      defaultFilename: model.snapshotName, onCompletion: snapshotSaved)
        .onContinuousHover(perform: pointerMoved)
        .task { await model.start() }
    }

    private func pointerMoved(_ phase: HoverPhase) {
        if case .active = phase { model.noteActivity() }
    }

    private func snapshotSaved(_ result: Result<URL, any Error>) {
        if case .failure(let error) = result {
            model.failure = "The snapshot was not saved: \(error.localizedDescription)"
            model.isShowingFailure = true
        }
    }
}
