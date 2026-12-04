//
//  StreamDetails.swift
//  srt-player
//
//  The focused stream's numbers: the link, the receive buffer, the
//  picture, the rewind buffer, and buttons to snapshot, copy its address
//  or close it.
//

import SwiftUI
import SwiftSrtMedia

struct StreamDetails: View {

    let model: PlayerModel
    let stream: SrtPlayerStream

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let renderer = stream.renderer
            let statistics = stream.statistics
            VStack(alignment: .leading, spacing: 10) {
                /// The tick that asked for this drawing; see PlaybackBadge.
                let _ = context.date
                HStack {
                    Text(stream.name)
                        .font(.headline)
                    Spacer()
                    if stream.isEncrypted {
                        Label("Encrypted", systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                    StatRow("peer", stream.peer)
                    StatRow("socket", "\(stream.socketId)")
                    StatRow("latency", "\(Int((statistics?.latencyMicroseconds ?? 0) / 1_000)) ms · rtt \(Formatting.milliseconds(statistics?.rttMicroseconds ?? 0))")
                    StatRow("received", "\(statistics?.buffer.received ?? 0) pkts · \(Formatting.bytes(statistics?.buffer.bytesReceived ?? 0))")
                    StatRow("lost", "\(statistics?.buffer.lost ?? 0) · retransmitted \(statistics?.buffer.retransmitted ?? 0)")
                    StatRow("dropped", "\(statistics?.buffer.dropped ?? 0) too late · \(statistics?.undecryptablePackets ?? 0) undecryptable")
                    StatRow("frames", "\(renderer.framesPresented) · late \(renderer.framesLate) · not ready \(renderer.framesNotReady)")
                    StatRow("clock", "\(Formatting.rate(renderer.clockRate)) · \(renderer.reanchors) reanchors · \(renderer.seeks) seeks")
                    StatRow("rewind", "\(Formatting.behind(Formatting.seconds(renderer.rewind.duration))) of \(Int(renderer.options.rewindWindow.components.seconds)) s · \(Formatting.bytes(renderer.rewind.bytes))")
                    StatRow("key", "\(statistics?.keyRefreshes ?? 0) refreshes")
                }
                .font(.caption.monospaced())

                HStack {
                    Button("Snapshot", action: model.saveSnapshot)
                    Button("Copy Address", action: copyAddress)
                    Spacer()
                    Button("Close", role: .destructive, action: close)
                }
                .controlSize(.small)
            }
        }
    }

    private func copyAddress() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("srt://\(stream.peer)" + (stream.streamId.map { "?streamid=\($0)" } ?? ""), forType: .string)
    }

    private func close() {
        model.close(stream)
    }
}
