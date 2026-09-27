//
//  LogServiceProtocol.swift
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

/// How much a log line matters.
public enum LogLevel: Int, Sendable, Comparable {
    case debug
    case info
    case warning
    case error

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Where the library's log lines go. `source` names the part that wrote the
/// line: Connection, Listener, Port Manager. The message is an autoclosure,
/// so a line nobody wants is never built.
public protocol LogServiceProtocol: Sendable {
    func log(_ level: LogLevel, _ source: String, _ message: @autoclosure () -> String)
}
