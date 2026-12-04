//
//  SrtRenderOptions.swift
//  swift-srt
//
//  How a stream is turned into a picture: the presentation delay, what to
//  do after loss, and how far back the rewind buffer reaches.
//

import Foundation

public struct SrtRenderOptions: Sendable, Equatable {

    /// How far behind the stream the presentation clock runs. Frames sit in
    /// the renderer's queue for this long, so arrival jitter never reaches
    /// the screen. Zero presents each frame on its own deadline and every
    /// hiccup shows.
    public var presentationDelay: Duration = .milliseconds(150)

    /// What happens to the pictures that follow lost packets.
    public var lossRecovery: LossRecovery = .waitForKeyframe

    /// How far back pause, step and scrub can reach: compressed pictures are
    /// kept for this long behind the live edge.
    public var rewindWindow: Duration = .seconds(60)

    /// The most compressed video the rewind buffer holds, whatever the
    /// window; 4K HEVC at 20 Mb/s fills 150 MB in a minute.
    public var rewindCapacity: Int = 192 << 20

    public init() {}

    public init(presentationDelay: Duration, lossRecovery: LossRecovery = .waitForKeyframe,
                rewindWindow: Duration = .seconds(60), rewindCapacity: Int = 192 << 20) {
        self.presentationDelay = presentationDelay
        self.lossRecovery = lossRecovery
        self.rewindWindow = rewindWindow
        self.rewindCapacity = rewindCapacity
    }
}

extension Duration {
    /// Whole milliseconds, rounded down.
    var wholeMilliseconds: Int64 {
        let parts = components
        return parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
    }

    var seconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
