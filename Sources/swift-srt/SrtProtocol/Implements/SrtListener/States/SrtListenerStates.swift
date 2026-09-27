//
//  SrtListenerStates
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

enum SrtListenerStates {
    case induced
    case inductionResponding
    case inducted
    case conclusionResponding
    case active
    case shutdown
    case error

    var label: String {
        switch self {
        case .induced:
            return "Induced"
        case .inductionResponding:
            return "Induction Responding"
        case .inducted:
            return "Inducted"
        case .conclusionResponding:
            return "Conclusion Responding"
        case .active:
            return "Active"
        case .shutdown:
            return "Shutdown"
        case .error:
            return "Error"
        }
    }

    var instance: SrtListenerState {
        switch self {
        case .induced:
            return SrtListenerInducedState()
        case .inductionResponding:
            return SrtListenerInductionRespondingState()
        case .inducted:
            return SrtListenerInductedState()
        case .conclusionResponding:
            return SrtListenerConclusionRespondingState()
        case .active:
            return SrtListenerActiveState()
        case .shutdown:
            return SrtListenerShutdownState()
        case .error:
            return SrtListenerErrorState()
        }
    }
    
}
