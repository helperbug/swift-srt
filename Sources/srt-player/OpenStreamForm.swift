//
//  OpenStreamForm.swift
//  srt-player
//
//  What the Open Stream sheet edits: the address and its options, and how
//  the picture is rendered.
//

import Foundation
import SwiftSrt
import SwiftSrtMedia

struct OpenStreamForm: Equatable {

    var mode: SrtURL.Mode = .caller
    var host = ""
    var port = 9000
    var localPort = 9001
    var streamId = ""
    var passphrase = ""
    var keyLength: SrtKeyLength?
    var latencyMs = 120
    var delayMs = 150
    var lossRecovery: LossRecovery = .waitForKeyframe
    var rewindSeconds = 60

    init() {}

    init(_ url: SrtURL, rendering: SrtRenderOptions) {
        mode = url.mode
        host = url.host
        port = Int(url.port)
        localPort = Int(url.localPort ?? url.port)
        streamId = url.options.streamId ?? ""
        passphrase = url.options.passphrase ?? ""
        keyLength = url.options.keyLength
        latencyMs = Formatting.milliseconds(url.options.latency)
        delayMs = Formatting.milliseconds(rendering.presentationDelay)
        lossRecovery = rendering.lossRecovery
        rewindSeconds = Int(rendering.rewindWindow.components.seconds)
    }

    /// Nil while the form cannot make an address: no host for a call, or a
    /// port out of range.
    var url: SrtURL? {
        guard (1...65_535).contains(port) else { return nil }
        guard mode == .listener || !host.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        var options = SrtOptions()
        options.streamId = streamId.isEmpty ? nil : streamId
        options.passphrase = passphrase.isEmpty ? nil : passphrase
        options.keyLength = keyLength
        options.latency = .milliseconds(Int64(latencyMs))
        return SrtURL(mode: mode,
                      host: mode == .listener ? "" : host.trimmingCharacters(in: .whitespaces),
                      port: UInt16(port),
                      localPort: mode == .rendezvous && (1...65_535).contains(localPort) ? UInt16(localPort) : nil,
                      options: options)
    }

    var rendering: SrtRenderOptions {
        SrtRenderOptions(presentationDelay: .milliseconds(Int64(max(0, delayMs))),
                         lossRecovery: lossRecovery,
                         rewindWindow: .seconds(max(1, rewindSeconds)))
    }

    /// Something a passphrase has to be before the transport takes it.
    var passphraseProblem: String? {
        let count = passphrase.utf8.count
        guard count > 0, !(10...80).contains(count) else { return nil }
        return "10 to 80 bytes"
    }
}
