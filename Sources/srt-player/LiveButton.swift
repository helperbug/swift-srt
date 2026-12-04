//
//  LiveButton.swift
//  srt-player
//
//  Filled while the picture is live; GO LIVE, outlined, when it is behind.
//

import SwiftUI
import SwiftSrtMedia

struct LiveButton: View {

    let renderer: SrtVideoRenderer
    let action: () -> Void

    private var isLive: Bool { renderer.playback == .live }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Circle()
                    .fill(isLive ? Theme.live : .clear)
                    .strokeBorder(Theme.live, lineWidth: 1.5)
                    .frame(width: 8, height: 8)
                Text(isLive ? "LIVE" : "GO LIVE")
                    .font(.caption.bold())
                    .kerning(1)
            }
            .foregroundStyle(Theme.live)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(isLive ? Theme.live.opacity(0.18) : .clear, in: .rect(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(Theme.live.opacity(isLive ? 0 : 0.8), lineWidth: 1.5)
            }
        }
        .buttonStyle(.plain)
        .disabled(isLive)
        .help(isLive ? "At the live edge" : "Back to live")
        .accessibilityLabel(isLive ? "Live" : "Go live")
    }
}
