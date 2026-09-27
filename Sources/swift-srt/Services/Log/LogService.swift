//
//  LogService.swift
//  swift-srt
//
//  Created by Ben Waidhofer on 6/15/2024.
//
//  This source file is part of the swift-srt open source project
//
//  Licensed under the MIT License. You may obtain a copy of the License at
//  https://opensource.org/licenses/MIT
//
//  An independent implementation of the SRT protocol from the IETF
//  Internet-Draft draft-sharabayko-srt-01, verified against libsrt 1.5.7.
//  No libsrt code is included; see README for licensing and trademark.
//

import Foundation
import os

/// Writes to the unified log -- subsystem `swift-srt`, one category per
/// source, readable in Console or with `log stream` -- or to a sink of your
/// own. Lines below `minimumLevel` cost nothing.
public final class LogService: LogServiceProtocol {

    public let minimumLevel: LogLevel
    private let sink: (@Sendable (LogLevel, String, String) -> Void)?

    public init(minimumLevel: LogLevel = .info, sink: (@Sendable (LogLevel, String, String) -> Void)? = nil) {
        self.minimumLevel = minimumLevel
        self.sink = sink
    }

    public func log(_ level: LogLevel, _ source: String, _ message: @autoclosure () -> String) {
        guard level >= minimumLevel else { return }
        let text = message()

        if let sink {
            sink(level, source, text)
            return
        }

        let logger = Logger(subsystem: "swift-srt", category: source)
        switch level {
        case .debug: logger.debug("\(text, privacy: .public)")
        case .info: logger.info("\(text, privacy: .public)")
        case .warning: logger.warning("\(text, privacy: .public)")
        case .error: logger.error("\(text, privacy: .public)")
        }
    }
}
