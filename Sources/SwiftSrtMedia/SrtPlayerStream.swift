//
//  SrtPlayerStream.swift
//  swift-srt
//
//  One socket's picture in a player: its own renderer, so streams never
//  share decoder state or a rewind buffer, and its latest statistics.
//

#if !os(watchOS)

import Foundation
import Network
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

    /// The stream ID the caller gave, or the peer's address for one without.
    public var name: String {
        if let streamId, !streamId.isEmpty { return streamId }
        return peer
    }

    /// The far end, as host:port.
    public var peer: String {
        Self.describe(pipeline.header.remote)
    }

    /// Packets have been decrypted: the stream is encrypted.
    public var isEncrypted: Bool {
        (statistics?.decryptedPackets ?? 0) > 0
    }

    /// What is arriving now, in bits per second.
    public var bitsPerSecond: Int {
        (statistics?.receiveRateBytesPerSecond ?? 0) * 8
    }

    /// New statistics mean a second has passed: time to see whether the
    /// picture has stopped.
    func update(_ statistics: SrtSocketStatistics) {
        self.statistics = statistics
        renderer.checkStalled()
    }

    static func describe(_ endpoint: NWEndpoint) -> String {
        guard case .hostPort(let host, let port) = endpoint else { return "\(endpoint)" }
        switch host {
        case .ipv4(let address): return "\(address):\(port)"
        case .ipv6(let address): return "[\(address)]:\(port)"
        case .name(let name, _): return "\(name):\(port)"
        @unknown default: return "\(host):\(port)"
        }
    }
}

#endif
