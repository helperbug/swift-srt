//
//  SocketPipeline.swift
//  swift-srt
//
//  One transport-and-demux loop per socket, on its own task. Owns the socket
//  and the demuxer, and hands access units out through a stream, so the task
//  running the SRT engine never waits for whoever consumes them.
//

import Foundation
import SwiftSrt

public final class SocketPipeline: Sendable {

    public let socketId: UInt32
    public let streamId: String?
    public let header: UdpHeader

    /// Access units in order. A consumer that falls behind loses the oldest
    /// waiting, and TransportStats counts them.
    public let units: AccessUnitStream

    private let task: Task<SrtCloseReason?, Never>
    private let outbound: SrtSocketOutbound

    public init(socket: sending SrtSocket,
                stats: TransportStats,
                bufferedUnits: Int = 256,
                bufferedBytes: Int = 16 << 20,
                report: (@Sendable (UInt32, SrtSocketStatistics) -> Void)? = nil) {

        self.socketId = socket.socketId
        self.streamId = socket.streamId
        self.header = socket.header
        self.outbound = socket.outbound

        let outbound = socket.outbound
        let units = AccessUnitStream(capacity: bufferedUnits, byteCapacity: bufferedBytes, onCancel: { outbound.close() })
        self.units = units

        task = Task.detached(priority: .userInitiated) {
            let demuxer = TsDemuxer()
            var lastReport = ContinuousClock.now

            for await event in socket.events {
                for frame in socket.process(event) {
                    stats.packetArrived(bytes: frame.payload.count)

                    for unit in demuxer.append(frame.payload) {
                        stats.unitCompleted()
                        for _ in 0..<units.yield(unit) { stats.unitDropped() }
                    }
                }

                if let report, ContinuousClock.now - lastReport > .seconds(1) {
                    lastReport = ContinuousClock.now
                    report(socket.socketId, socket.statistics)
                }
            }
            if socket.closeReason == .peerShutdown || socket.closeReason == .localClose {
                for unit in demuxer.flush() {
                    stats.unitCompleted()
                    for _ in 0..<units.yield(unit) { stats.unitDropped() }
                }
            }
            report?(socket.socketId, socket.statistics)
            units.finish()
            return socket.closeReason
        }
    }

    /// Waits until the socket has closed, and says why.
    public var finished: SrtCloseReason? {
        get async { await task.value }
    }

    /// Closes the socket -- the peer is told -- and the loop ends with it.
    public func cancel() { outbound.close() }
}
