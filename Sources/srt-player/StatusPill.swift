//
//  StatusPill.swift
//  srt-player
//
//  LIVE, PAUSED or how far behind live, then the stream's name, whether it
//  is encrypted, and what the picture is.
//

import SwiftUI
import SwiftSrtMedia

struct StatusPill: View {

    let stream: SrtPlayerStream

    var body: some View {
        /// How far behind live changes every frame; read it on a timer.
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            HStack(spacing: 10) {
                PlaybackBadge(renderer: stream.renderer, now: context.date)
                Divider().frame(height: 14)
                Text(stream.name)
                    .font(.callout.bold())
                if stream.isEncrypted {
                    Label("Encrypted", systemImage: "lock.fill")
                        .labelStyle(.iconOnly)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let size = stream.renderer.videoSize {
                    Divider().frame(height: 14)
                    Text("\(Int(size.width))×\(Int(size.height)) · \(stream.renderer.codec == .hevc ? "HEVC" : "H.264")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .glassEffect(.regular, in: .capsule)
        }
    }
}
