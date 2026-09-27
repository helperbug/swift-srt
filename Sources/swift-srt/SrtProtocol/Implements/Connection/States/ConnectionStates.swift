//
//  ConnectionStates.swift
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

public enum ConnectionStates: Sendable {
    case setup
    case waiting
    case preparing
    case ready
    case failed
    case cancelled

    public var label: String {
        switch self {
        case .setup:
            return "Setup"
        case .waiting:
            return "Waiting"
        case .preparing:
            return "Preparing"
        case .ready:
            return "Ready"
        case .failed:
            return "Failed"
        case .cancelled:
            return "Cancelled"
        }
    }

    var state: ConnectionState {
        
        switch self {
        case .setup:
            return ConnectionSetupState()
        case .waiting:
            return ConnectionWaitingState()
        case .preparing:
            return ConnectionPreparingState()
        case .ready:
            return ConnectionReadyState()
        case .failed:
            return ConnectionFailedState()
        case .cancelled:
            return ConnectionCancelledState()
        }
        
    }
}
