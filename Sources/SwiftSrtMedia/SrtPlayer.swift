//
//  SrtPlayer.swift
//  swift-srt
//
//  Observable model for a receiving player: listens on any number of ports,
//  calls or meets any number of peers, and gives each socket that comes up
//  its own pipeline and renderer.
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
        /// Listening, with no stream up yet.
        case listening(ports: [UInt16])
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

    /// The ports listened on, in the order they were added.
    public private(set) var ports: [UInt16] = []

    /// Every stream up now, in the order they came up.
    public var ordered: [SrtPlayerStream] {
        arrival.compactMap { streams[$0] }
    }

    /// The stream that came up last: what a single-picture player shows.
    public var newest: SrtPlayerStream? {
        arrival.last.flatMap { streams[$0] }
    }

    public let stats = TransportStats()

    @ObservationIgnored public let manager: SrtPortManagerService

    /// How streams are rendered unless a call says otherwise.
    @ObservationIgnored public let rendering: SrtRenderOptions

    private var arrival: [UInt32] = []
    @ObservationIgnored private var consumers: [UInt32: Task<Void, Never>] = [:]
    @ObservationIgnored private var traceURL: URL?

    /// `traceURL`, when given, gets the first stream's per-frame timing.
    public init(rendering: SrtRenderOptions = SrtRenderOptions(), traceURL: URL? = nil,
                logService: LogServiceProtocol = LogService()) {
        self.rendering = rendering
        self.traceURL = traceURL
        manager = SrtPortManagerService(logService: logService)
    }

    public convenience init(presentationDelayMs: Int, lossRecovery: LossRecovery = .waitForKeyframe, traceURL: URL? = nil,
                            logService: LogServiceProtocol = LogService()) {
        self.init(rendering: SrtRenderOptions(presentationDelay: .milliseconds(presentationDelayMs), lossRecovery: lossRecovery),
                  traceURL: traceURL, logService: logService)
    }

    // MARK: Opening streams

    /// Listens on `port` and plays whatever connects, each caller as a
    /// stream of its own. Listening on a port already listened on does
    /// nothing more.
    public func listen(on port: UInt16, localAddress: String? = nil, options: SrtOptions = SrtOptions(),
                       rendering: SrtRenderOptions? = nil) throws {
        guard !ports.contains(port) else { return }
        let stats = self.stats
        let report = reporter()
        let rendering = rendering ?? self.rendering
        try manager.addListener(port: port, localAddress: localAddress, options: options) { [weak self] socket in
            let pipeline = SocketPipeline(socket: socket, stats: stats, report: report)
            Task { @MainActor in self?.play(pipeline, rendering: rendering) }
        }
        ports.append(port)
        if streams.isEmpty { state = .listening(ports: ports) }

        /// A port that cannot be bound is reported by the listener, after the fact.
        if let states = manager.listeners[port]?.states {
            Task { [weak self] in
                for await listenerState in states where listenerState == .error {
                    guard let self, self.ports.contains(port) else { continue }
                    self.ports.removeAll { $0 == port }
                    if self.streams.isEmpty { self.state = .failed("cannot listen on port \(port)") }
                }
            }
        }
    }

    /// Stops listening on `port`; streams that came in on it stay up.
    public func stopListening(on port: UInt16) {
        guard ports.contains(port) else { return }
        ports.removeAll { $0 == port }
        manager.shutdown(port: port)
        if streams.isEmpty { state = ports.isEmpty ? .idle : .listening(ports: ports) }
    }

    /// Calls a listener and plays what it sends. The state says how it went
    /// while no other stream is up; the error is thrown as well.
    @discardableResult
    public func connect(host: String, port: UInt16, options: SrtOptions = SrtOptions(),
                        rendering: SrtRenderOptions? = nil) async throws -> SrtPlayerStream {
        if streams.isEmpty { state = .connecting }
        do {
            let socket = try await manager.connect(host: host, port: port, options: options)
            return play(SocketPipeline(socket: socket, stats: stats, report: reporter()), rendering: rendering ?? self.rendering)
        } catch {
            if streams.isEmpty { state = .failed("\(error)") }
            throw error
        }
    }

    /// Meets a peer that calls us at the same time, from `localPort`, and
    /// plays what it sends.
    @discardableResult
    public func rendezvous(host: String, port: UInt16, localPort: UInt16, options: SrtOptions = SrtOptions(),
                           rendering: SrtRenderOptions? = nil) async throws -> SrtPlayerStream {
        if streams.isEmpty { state = .connecting }
        do {
            let socket = try await manager.rendezvous(host: host, port: port, localPort: localPort, options: options)
            return play(SocketPipeline(socket: socket, stats: stats, report: reporter()), rendering: rendering ?? self.rendering)
        } catch {
            if streams.isEmpty { state = .failed("\(error)") }
            throw error
        }
    }

    /// Opens whatever an srt:// address says: listens, calls or meets. The
    /// stream for a call or a rendezvous; nil for a listener, whose streams
    /// arrive on their own.
    @discardableResult
    public func open(_ url: SrtURL, rendering: SrtRenderOptions? = nil) async throws -> SrtPlayerStream? {
        switch url.mode {
        case .listener:
            try listen(on: url.port, localAddress: url.localAddress, options: url.options, rendering: rendering)
            return nil
        case .caller:
            return try await connect(host: url.host, port: url.port, options: url.options, rendering: rendering)
        case .rendezvous:
            return try await self.rendezvous(host: url.host, port: url.port, localPort: url.localPort ?? url.port,
                                             options: url.options, rendering: rendering)
        }
    }

    // MARK: Streams

    /// A stream of its own for the socket: a renderer, and a task on this
    /// actor that feeds it until the socket closes.
    @discardableResult
    private func play(_ pipeline: SocketPipeline, rendering: SrtRenderOptions) -> SrtPlayerStream {
        let id = pipeline.socketId
        let renderer = SrtVideoRenderer(options: rendering, traceURL: traceURL)
        traceURL = nil
        let stream = SrtPlayerStream(pipeline: pipeline, renderer: renderer)
        streams[id] = stream
        arrival.append(id)
        state = .playing

        let input = renderer.input
        consumers[id] = Task.detached(priority: .userInitiated) { [weak self] in
            for await unit in pipeline.units {
                input.render(unit)
            }
            let reason = await pipeline.finished
            input.finish()
            await self?.remove(id, reason: reason)
        }
        return stream
    }

    private func remove(_ id: UInt32, reason: SrtCloseReason?) {
        /// Gone already: stop() or close() took it.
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

    /// Closes one stream: its peer is told, its picture goes.
    public func close(_ stream: SrtPlayerStream) {
        let id = stream.socketId
        guard streams[id] != nil else { return }
        stream.pipeline.cancel()
        stream.renderer.streamEnded()
        consumers[id]?.cancel()
        consumers[id] = nil
        streams[id] = nil
        arrival.removeAll { $0 == id }
        if streams.isEmpty { state = ports.isEmpty ? .idle : .listening(ports: ports) }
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
        ports.removeAll()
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
