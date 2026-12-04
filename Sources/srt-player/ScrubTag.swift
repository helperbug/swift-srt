//
//  ScrubTag.swift
//  srt-player
//
//  Over the thumb while scrubbing: how far behind live, and the clock.
//

import SwiftUI

struct ScrubTag: View {

    let seconds: Double
    let behind: Double

    var body: some View {
        HStack(spacing: 8) {
            Text("−\(Formatting.behind(max(0, behind)))")
                .foregroundStyle(Theme.behind)
            Text("·").foregroundStyle(.tertiary)
            Text(Formatting.clock(seconds))
        }
        .font(.caption.monospacedDigit().bold())
        .padding(.horizontal, 12)
        .frame(width: 192, height: 34)
        .glassEffect(.regular, in: .rect(cornerRadius: 9))
        .accessibilityHidden(true)
    }
}
