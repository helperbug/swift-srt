//
//  SrtPlayer.swift
//  swift-srt
//
//  Observable model for a receiving player: listens or calls, and gives each
//  socket that comes up its own pipeline and renderer.
//

#if !os(watchOS)

import Foundation
import Network
import Observation
import SwiftSrt

@MainActor
@Observable
public final class SrtPlayer {

    /// What the player is doing, for a UI to show.
    public enum State: Sendable, Equatable {
        case idle
        case listening(port: UInt16)
        case connecting
        case playing
        /// The last stream ended: its peer closed it or went silent.
        case ended
        /// Listening or calling failed, or the last stream broke; why.
        case failed(String)
    }

    public private(set) var state: State = .idle

    /// Every stream up now, by socket ID.
    public private(set) var streams: [UInt32: SrtPlayerStream] = [:]

    /// The stream that came up last: what a single-picture player shows.
    public var newest: SrtPlayerStream? {
        arrival.last.flatMap { streams[$0] }
    }

    public let stats = TransportStats()

    @ObservationIgnored public let manager: SrtPortManagerService

    public private(set) var port: UInt16?

    private var arrival: [UInt32] = []
    @ObservationIgnored private var consumers: [UInt32: Task<Void, Never>] = [:]
    @ObservationIgnored private let presentationDelayMs: Int
    @ObservationIgnored private let lossRecovery: LossRecovery
    @ObservationIgnored private var traceURL: URL?

    /// `traceURL`, when given, gets the first stream's per-frame timing.
    public init(presentationDelayMs: Int = 150, lossRecovery: LossRecovery = .waitForKeyframe, traceURL: URL? = nil,
                logService: LogServiceProtocol = LogService()) {
        self.presentationDelayMs = presentationDelayMs
        self.lossRecovery = lossRecovery
        self.traceURL = traceURL
        manager = SrtPortManagerService(logService: logService)
    }

    /// Listens on `port` and plays whatever connects.
    public func listen(on port: UInt16, options: SrtOptions = SrtOptions()) throws {
        /// Already listening there: a second window or a second call is harmless.
        guard self.port != port else { return }
        let stats = self.stats
        let report = reporter()
        try manager.addListener(port: port, options: options) { [weak self] socket in
            let pipeline = SocketPipeline(socket: socket, stats: stats, report: report)
            Task { @MainActor in self?.play(pipeline) }
        }
        self.port = port
        state = .listening(port: port)

        /// A port that cannot be bound is reported by the listener, after the fact.
        if let states = manager.listeners[port]?.states {
            Task { [weak self] in
                for await listenerState in states where listenerState == .error {
                    guard let self, self.port == port, self.streams.isEmpty else { continue }
                    self.state = .failed("cannot listen on port \(port)")
                }
            }
        }
    }

    /// Calls a listener and plays what it sends. The state says how it went;
    /// the error is thrown as well.
    public func connect(host: String, port: UInt16, options: SrtOptions = SrtOptions()) async throws {
        state = .connecting
        do {
            let socket = try await manager.connect(host: host, port: port, options: options)
            play(SocketPipeline(socket: socket, stats: stats, report: reporter()))
        } catch {
            state = .failed("\(error)")
            throw error
        }
    }

    /// A stream of its own for the socket: a renderer, and a task on this
    /// actor that feeds it until the socket closes.
    private func play(_ pipeline: SocketPipeline) {
        let id = pipeline.socketId
        let renderer = SrtVideoRenderer(presentationDelayMs: presentationDelayMs, lossRecovery: lossRecovery, traceURL: traceURL)
        traceURL = nil
        streams[id] = SrtPlayerStream(pipeline: pipeline, renderer: renderer)
        arrival.append(id)
        state = .playing

        consumers[id] = Task { [weak self] in
            for await unit in pipeline.units {
                renderer.render(unit)
            }
            let reason = await pipeline.finished
            renderer.streamEnded()
            self?.remove(id, reason: reason)
        }
    }

    private func remove(_ id: UInt32, reason: SrtCloseReason?) {
        /// Gone already: stop() took it.
        guard streams.removeValue(forKey: id) != nil else { return }
        arrival.removeAll { $0 == id }
        consumers[id] = nil
        guard streams.isEmpty else { return }

        switch reason {
        case .transportFailed(let error): state = .failed("transport failed: \(error)")
        case .sequenceDiscrepancy: state = .failed("sequence discrepancy")
        case .peerShutdown, .peerIdleTimeout, .localClose, nil: state = .ended
        }
    }

    /// Where a pipeline's statistics land, on the main actor.
    private func reporter() -> @Sendable (UInt32, SrtSocketStatistics) -> Void {
        { [weak self] id, statistics in
            Task { @MainActor in self?.streams[id]?.update(statistics) }
        }
    }

    /// Closes every stream -- each peer is told -- and every listener.
    public func stop() {
        for stream in streams.values {
            stream.pipeline.cancel()
            stream.renderer.streamEnded()
        }
        for consumer in consumers.values { consumer.cancel() }
        streams.removeAll()
        arrival.removeAll()
        consumers.removeAll()
        manager.shutdown()
        port = nil
        state = .idle
    }

    /// One line for a status bar or a log.
    public var summary: String {
        let transport = stats.snapshot
        var line = "\(state)  streams \(streams.count)  bytes \(transport.bytes)  units dropped \(transport.unitsDropped)"
        if let newest { line += "  \(newest.renderer.summary)" }
        return line
    }
}

#endif
