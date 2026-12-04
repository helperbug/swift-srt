//
//  Theme.swift
//  srt-player
//
//  The few measures and colours every view shares, so the player looks of
//  a piece and can be adjusted in one place.
//

import SwiftUI

enum Theme {
    static let overlayPadding = 20.0
    /// The window toolbar, which the picture runs under.
    static let toolbarHeight = 52.0
    static let overlayTop = toolbarHeight + 12.0
    /// What the grid leaves free along the bottom for the controls bar.
    static let controlsReserve = 150.0
    static let barWidth = 1120.0
    static let barRadius = 18.0
    static let pillRadius = 999.0
    static let tileRadius = 8.0
    static let tileSpacing = 6.0
    static let controlsHideAfter = Duration.seconds(2.5)

    static let live = Color.red
    static let behind = Color.orange
    static let focus = Color.accentColor
    static let healthy = Color.green
}
