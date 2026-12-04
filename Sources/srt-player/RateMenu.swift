//
//  RateMenu.swift
//  srt-player
//
//  The rate behind live, 0.25× to 4×.
//

import SwiftUI
import SwiftSrtMedia

struct RateMenu: View {

    let model: PlayerModel
    let renderer: SrtVideoRenderer

    var body: some View {
        Menu {
            ForEach(SrtVideoRenderer.rates, id: \.self) { rate in
                Button(Formatting.rate(rate)) { model.setRate(rate) }
            }
        } label: {
            Text(Formatting.rate(renderer.rate))
                .font(.callout.monospacedDigit().bold())
                .frame(minWidth: 40)
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .help("Playback speed")
        .accessibilityLabel("Playback speed, \(Formatting.rate(renderer.rate))")
    }
}
