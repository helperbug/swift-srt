//
//  TimelineTicks.swift
//  srt-player
//
//  Labels under the track: how far back, in quarters of the window, and
//  LIVE at the end.
//

import SwiftUI

struct TimelineTicks: View {

    let window: Double

    var body: some View {
        HStack {
            ForEach(0..<4) { quarter in
                Text("−\(Int((window * Double(4 - quarter) / 4).rounded())) s")
                if quarter < 3 { Spacer() }
            }
            Spacer()
            Text("LIVE")
                .bold()
                .foregroundStyle(Theme.live)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
    }
}
