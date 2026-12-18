//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2021 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import NIOIMAPCore

extension ClientStateMachine {
    struct Authentication: Hashable {
        enum State: Hashable {
            /// The client has sent the authentication command
            /// and is now waiting for either a server challenge
            /// or for the server to confirm authentication is
            /// complete.
            case waitingForServer

            /// We've received a server challenge, and now the client
            /// needs to respond.
            case waitingForChallengeResponse

            /// We've received a tagged response from the
            /// server, signalling that authentication is
            /// finished.
            case finished
        }

        private(set) var state: State = .waitingForServer

        /// - Returns: `true` if the response completes authentication, `false` if authentication
        ///   is still in progress.
        mutating func receiveResponse(_ response: Response) throws -> Bool {
            switch self.state {
            case .finished:
                throw UnexpectedResponse(kind: .authenticationFinished)
            case .waitingForChallengeResponse:
                // Untagged responses are allowed at any time during authentication, even
                // between the server's challenge and the client's response.
                guard case .untagged = response else {
                    throw UnexpectedResponse(kind: .authenticationWaitingForChallengeResponse)
                }
            case .waitingForServer:
                break
            }

            // Note the `authenticationChallenge` case below.
            // An authenticationChallenge is really a continuationRequest,
            // not a response. The only reason we have it in the
            // response enum is that Johannes wanted continuations
            // to be completely hidden from the end user (I agree
            // with him), however this obviously isn't possible for
            // authentication. The solution we came up with was to consume
            // an authentication continuation request and deliver it as
            // a response, meaning we don't need to expose the words
            // "continuation request" to the user.

            // The previous implementation took in this faux
            // authenticationChallenge response case and treated
            // it as a continuation request, however after
            // reconsidering I figured it's probably nicer to
            // just handle it as a continuation request, so I added
            // the function below.

            switch response {
            case .fetch, .fatal, .idleStarted, .authenticationChallenge:
                throw UnexpectedResponse(kind: .authentication)
            case .untagged:
                // Untagged responses are allowed at any time during authentication and do not
                // change the authentication state.
                return false
            case .tagged:
                self.state = .finished
                return true
            }
        }

        mutating func receiveContinuationRequest(_: ContinuationRequest) throws {
            switch self.state {
            case .finished, .waitingForChallengeResponse:
                throw UnexpectedContinuationRequest(kind: .authentication)
            case .waitingForServer:
                break
            }

            self.state = .waitingForChallengeResponse
        }

        mutating func sendCommand(_ command: CommandStreamPart) throws {
            switch self.state {
            case .finished, .waitingForServer:
                // No challenge to answer, for example a second response before the next challenge.
                throw InvalidCommandForState(command)
            case .waitingForChallengeResponse:
                break
            }

            // the only reason to send a command when authenticating
            // is to respond to a challenge
            switch command {
            case .idleDone, .tagged, .append:
                throw InvalidCommandForState(command)
            case .continuationResponse:
                self.state = .waitingForServer
            }
        }
    }
}
