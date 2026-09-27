//
//  SrtPlayerStream.swift
//  swift-srt
//
//  One socket's picture in a player: its own renderer, so streams never
//  share decoder state, and its latest statistics.
//

#if !os(watchOS)

import Foundation
import Observation
import SwiftSrt

@MainActor
@Observable
public final class SrtPlayerStream: Identifiable {

    public let socketId: UInt32
    public let streamId: String?
    public let renderer: SrtVideoRenderer

    /// The socket's protocol statistics, refreshed about once a second.
    public private(set) var statistics: SrtSocketStatistics?

    @ObservationIgnored public let pipeline: SocketPipeline

    public nonisolated var id: UInt32 { socketId }

    init(pipeline: SocketPipeline, renderer: SrtVideoRenderer) {
        self.socketId = pipeline.socketId
        self.streamId = pipeline.streamId
        self.pipeline = pipeline
        self.renderer = renderer
    }

    /// New statistics mean a second has passed: time to see whether the
    /// picture has stopped.
    func update(_ statistics: SrtSocketStatistics) {
        self.statistics = statistics
        renderer.checkStalled()
    }
}

#endif
