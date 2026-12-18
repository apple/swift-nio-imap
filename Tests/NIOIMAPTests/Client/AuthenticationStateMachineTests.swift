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

import Foundation
@testable import NIOIMAP
import Testing

@Suite struct AuthenticationStateMachineTests {
    @Test("normal workflow")
    func normalWorkflow() throws {
        var stateMachine = ClientStateMachine.Authentication()

        // send and respond to a couple of challenges
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("challenge1")) }
        try stateMachine.sendCommand(.continuationResponse("response1"))
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("challenge2")) }
        try stateMachine.sendCommand(.continuationResponse("response2"))
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("challenge3")) }
        try stateMachine.sendCommand(.continuationResponse("response3"))
        #expect(stateMachine.state == .waitingForServer)

        // finish
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(code: nil, text: "OK")))))
        }
        #expect(stateMachine.state == .finished)
    }

    @Test("receiving untagged during authentication")
    func receivingUntaggedDuringAuthentication() throws {
        var stateMachine = ClientStateMachine.Authentication()

        // send and respond to a couple of challenges
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("challenge1")) }
        try stateMachine.sendCommand(.continuationResponse("response1"))
        #expect(throws: Never.self) { try stateMachine.receiveResponse(.untagged(.capabilityData([.imap4rev1]))) }
        #expect(stateMachine.state == .waitingForServer)

        // finish
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(code: nil, text: "OK")))))
        }
        #expect(stateMachine.state == .finished)
    }

    @Test("duplicate challenge throws")
    func duplicateChallengeThrows() throws {
        var stateMachine = ClientStateMachine.Authentication()
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("c1")) }

        #expect(throws: UnexpectedResponse.self) {
            try stateMachine.receiveResponse(.authenticationChallenge("c2"))
        }
    }

    @Test("untagged response while waiting for a challenge response is ignored")
    func untaggedWhileWaitingForChallengeResponse() throws {
        var stateMachine = ClientStateMachine.Authentication()
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("challenge1")) }
        #expect(stateMachine.state == .waitingForChallengeResponse)

        // Untagged responses are allowed at any time, including after a challenge
        // and before the client has sent its response.
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.untagged(.capabilityData([.imap4rev1])))
        }
        #expect(stateMachine.state == .waitingForChallengeResponse)

        // The challenge can still be answered and authentication completed.
        try stateMachine.sendCommand(.continuationResponse("response1"))
        #expect(stateMachine.state == .waitingForServer)
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(code: nil, text: "OK")))))
        }
        #expect(stateMachine.state == .finished)
    }

    @Test("tagged response while waiting for a challenge response still throws")
    func taggedWhileWaitingForChallengeResponseThrows() throws {
        var stateMachine = ClientStateMachine.Authentication()
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("challenge1")) }

        #expect(throws: UnexpectedResponse.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(code: nil, text: "OK")))))
        }
        #expect(stateMachine.state == .waitingForChallengeResponse)
    }
}
