//
//  BarButton.swift
//  srt-player
//
//  A square icon button for the controls bar, 44 points unless told
//  otherwise, its name kept for VoiceOver and the help tag.
//

import SwiftUI

struct BarButton: View {

    let title: String
    let systemImage: String
    var size = 44.0
    var isOn = false
    let action: () -> Void

    init(_ title: String, systemImage: String, size: Double = 44, isOn: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.size = size
        self.isOn = isOn
        self.action = action
    }

    var body: some View {
        Button(title, systemImage: systemImage, action: action)
            .labelStyle(.iconOnly)
            .font(.system(size: size * 0.42))
            .frame(width: size, height: size)
            .background(isOn ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: size * 0.25))
            .contentShape(.rect)
            .buttonStyle(.plain)
            .help(title)
    }
}
