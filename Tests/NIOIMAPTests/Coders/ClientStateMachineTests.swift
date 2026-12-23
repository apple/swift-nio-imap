//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2020 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import NIO
@testable import NIOIMAP
@_spi(NIOIMAPInternal) @testable import NIOIMAPCore
import Testing

private func makeStateMachine() -> ClientStateMachine {
    ClientStateMachine(encodingOptions: .fixed(.rfc3501))
}

struct ClientStateMachineTests {
    @Test("normal workflow")
    func normalWorkflow() {
        var stateMachine = makeStateMachine()
        // NOOP
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))) }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK")))))
        }

        // LOGIN one continuation
        #expect(throws: Never.self) {
            try stateMachine.sendCommand(
                .tagged(.init(tag: "A3", command: .login(username: "å", password: "hey")))
            )
        }
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("OK")) }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A3", state: .no(.init(text: "Invalid")))))
        }

        // LOGIN two continuations
        #expect(throws: Never.self) {
            try stateMachine.sendCommand(
                .tagged(.init(tag: "A3", command: .login(username: "å", password: "ß")))
            )
        }
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("OK")) }
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("OK")) }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A3", state: .no(.init(text: "Invalid")))))
        }

        // IDLE
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .idleStart))) }
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.responseText(.init(text: "OK"))) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.idleDone) }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: .ok(.init(text: "OK")))))
        }

        // SELECT
        #expect(throws: Never.self) {
            try stateMachine.sendCommand(.tagged(.init(tag: "A5", command: .select(.inbox, []))))
        }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A5", state: .ok(.init(text: "OK")))))
        }

        // APPEND
        #expect(throws: Never.self) { try stateMachine.sendCommand(.append(.start(tag: "A4", appendingTo: .inbox))) }
        #expect(throws: Never.self) {
            try stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 10))))
            )
        }
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("OK")) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.append(.messageBytes("0123456789"))) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.append(.endMessage)) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.append(.finish)) }
    }

    // send a command that requires chunking
    // so make sure the action we get back from
    // the state machine is telling us to chunk
    @Test("chunking")
    func chunking() {
        var stateMachine = makeStateMachine()
        let command = TaggedCommand(tag: "A1", command: .login(username: "å", password: "ß"))

        // send the command, the state machine should tell us to send the first chunk
        var result: OutgoingChunk?
        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.tagged(command))?.chunk }
        #expect(result?.bytes == "A1 LOGIN {2}\r\n")

        // receive a continuation, we should then send another chunk
        var action: ClientStateMachine.ContinuationRequestAction!
        #expect(throws: Never.self) { action = try stateMachine.receiveContinuationRequest(.data("OK")) }
        #expect(action == .sendChunks([.init(bytes: "å {2}\r\n", promise: nil, shouldSucceedPromise: false)]))

        // receive a continuation again
        #expect(throws: Never.self) { action = try stateMachine.receiveContinuationRequest(.data("OK")) }
        #expect(action == .sendChunks([.init(bytes: "ß\r\n", promise: nil, shouldSucceedPromise: true)]))

        // this time we expect a tagged response, so let's send one
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK")))))
        }
    }

    @Test("chunking multiple commands")
    func chunkingMultipleCommands() throws {
        var stateMachine = makeStateMachine()
        let command = TaggedCommand(tag: "A1", command: .login(username: "å", password: "pass"))

        var result1: OutgoingChunk?
        #expect(throws: Never.self) { result1 = try stateMachine.sendCommand(.tagged(command))?.chunk }
        #expect(result1!.bytes == "A1 LOGIN {2}\r\n")

        // We haven't yet continued the first command
        // so we shouldn't get anything back here.
        var result2: OutgoingChunk?
        #expect(throws: Never.self) {
            result2 = try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)))?.chunk
        }
        #expect(result2 == nil)
        #expect(try stateMachine.flush() == [])

        var result3: ClientStateMachine.ContinuationRequestAction!
        #expect(throws: Never.self) { result3 = try stateMachine.receiveContinuationRequest(.data("OK")) }
        #expect(
            result3
                == .sendChunks([
                    .init(bytes: "å \"pass\"\r\n", promise: nil, shouldSucceedPromise: true),
                    .init(bytes: "A2 NOOP\r\n", promise: nil, shouldSucceedPromise: true),
                ])
        )
    }

    @Test("multiple commands can run concurrently")
    func multipleCommandsCanRunConcurrently() {
        var stateMachine = makeStateMachine()
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop))) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A3", command: .noop))) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A4", command: .noop))) }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: .ok(.init(text: "OK")))))
        }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A4", state: .ok(.init(text: "OK")))))
        }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK")))))
        }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A3", state: .ok(.init(text: "OK")))))
        }
    }

    @Test("duplicate tag throws")
    func duplicateTagThrows() {
        var stateMachine = makeStateMachine()
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))) }
        #expect(throws: DuplicateCommandTag.self) {
            try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop)))
        }
    }

    @Test("receiving untagged while expecting literal continuation request")
    func receivingUntaggedWhileExpectingLiteralContinuationRequest() {
        var stateMachine = makeStateMachine()
        let command = TaggedCommand(tag: "A1", command: .select(MailboxName("äÿ"), []))

        var result1: OutgoingChunk?
        #expect(throws: Never.self) { result1 = try stateMachine.sendCommand(.tagged(command))?.chunk }
        #expect(result1!.bytes == "A1 SELECT {4}\r\n")

        // At this point, we're waiting for a Continuation Request from the server.
        // But we may end up getting an untagged response first.
        // ```
        // C: A1 SELECT {4}
        // S: * 3 EXPUNGE
        // S: + Ready for literal data
        // C: äÿ
        // ```

        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.untagged(.messageData(.expunge(3))))
        }
        var resultAction: ClientStateMachine.ContinuationRequestAction!
        #expect(throws: Never.self) {
            resultAction = try stateMachine.receiveContinuationRequest(.data("Ready for literal data"))
        }
        #expect(
            resultAction
                == .sendChunks([
                    .init(bytes: "äÿ\r\n", promise: nil, shouldSucceedPromise: true)
                ])
        )
    }

    @Test("receiving tagged while expecting literal continuation request")
    func receivingTaggedWhileExpectingLiteralContinuationRequest() {
        var stateMachine = makeStateMachine()
        var result: OutgoingChunk?

        // Send a command that we can complete later:
        #expect(throws: Never.self) {
            result = try stateMachine.sendCommand(.tagged(.init(tag: "B2", command: .expunge)))?.chunk
        }
        #expect(result!.bytes == "B2 EXPUNGE\r\n")

        // Now send a command that will drop us into "expecting literal Continuation Request":
        let command = TaggedCommand(tag: "A1", command: .select(MailboxName("äÿ"), []))
        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.tagged(command))?.chunk }
        #expect(result!.bytes == "A1 SELECT {4}\r\n")

        // At this point, we're waiting for a Continuation Request from the server.
        // But we may end up getting a (tagged) command completion first:
        // ```
        // C: A1 SELECT {4}
        // S: B2 OK EXPUNGE completed
        // S: + Ready for literal data
        // C: äÿ
        // ```

        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(
                .tagged(.init(tag: "B2", state: .ok(.init(text: "EXPUNGE completed"))))
            )
        }
        var resultAction: ClientStateMachine.ContinuationRequestAction!
        #expect(throws: Never.self) {
            resultAction = try stateMachine.receiveContinuationRequest(.data("Ready for literal data"))
        }
        #expect(
            resultAction
                == .sendChunks([
                    .init(bytes: "äÿ\r\n", promise: nil, shouldSucceedPromise: true)
                ])
        )
    }

    @Test("receiving tagged for current command while expecting literal continuation request")
    func receivingTaggedForCurrentCommandWhileExpectingLiteralContinuationRequest() {
        var stateMachine = makeStateMachine()
        var result: OutgoingChunk?

        // Send a command that will drop us into "expecting literal Continuation Request":
        let command = TaggedCommand(tag: "A1", command: .select(MailboxName("äÿ"), []))
        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.tagged(command))?.chunk }
        #expect(result!.bytes == "A1 SELECT {4}\r\n")

        // If we receive a (tagged) completion for the current command, we need to throw an error:
        // ```
        // C: A1 SELECT {4}
        // S: A1 OK Completed
        // ```

        #expect(throws: (any Error).self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "Completed")))))
        }
    }
}

// MARK: - IDLE

extension ClientStateMachineTests {
    @Test("idle workflow normal")
    func idleWorkflowNormal() {
        var stateMachine = makeStateMachine()
        // set up the state machine, show we can send a command
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))) }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK")))))
        }

        // 1. start idle
        // 2. server confirms idle
        // 3. end idle
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .idleStart))) }
        #expect(throws: Never.self) {
            try stateMachine.receiveContinuationRequest(.responseText(.init(text: "IDLE started")))
        }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.idleDone) }

        // state machine should have reset, so we can send a normal command again
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A3", command: .noop))) }
    }

    @Test("a tagged response after the IDLE confirmation is an error")
    func taggedResponseWhileIdlingIsAnError() {
        var stateMachine = makeStateMachine()
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }
        #expect(throws: Never.self) {
            try stateMachine.receiveContinuationRequest(.responseText(.init(text: "idling")))
        }

        // After its `+`, the server must wait for DONE (RFC 2177 §3).
        #expect(throws: UnexpectedResponse.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "IDLE terminated")))))
        }
        #expect(stateMachine.state == .error)
    }

    @Test("a fatal response during IDLE is handled like BYE")
    func fatalWhileIdlingIsBye() throws {
        var stateMachine = makeStateMachine()
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }
        #expect(throws: Never.self) {
            try stateMachine.receiveContinuationRequest(.responseText(.init(text: "idling")))
        }

        #expect(try stateMachine.receiveResponse(.fatal(.init(text: "Autologout"))) == [])
        guard case .byeReceived = stateMachine.state else {
            Issue.record("BYE should be recorded, not \(stateMachine.state)")
            return
        }
        #expect(throws: ServerSentBye.self) { try stateMachine.sendCommand(.idleDone) }
    }

    @Test(
        "a rejected IDLE absorbs one DONE",
        arguments: [
            TaggedResponse.State.no(.init(text: "IDLE not permitted")),
            .bad(.init(text: "IDLE not permitted")),
        ]
    )
    func rejectedIdleAbsorbsOneDone(rejection: TaggedResponse.State) throws {
        var stateMachine = makeStateMachine()
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }

        #expect(try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: rejection))) == [])
        #expect(stateMachine.state == .idleRejected)

        // The server never sent `+`, so it isn't waiting for DONE: nothing to write.
        let loop = EmbeddedEventLoop()
        let done = loop.makePromise(of: Void.self)
        #expect(try stateMachine.sendCommand(.idleDone, promise: done) == .succeed(done))
        #expect(stateMachine.state == .expectingNormalResponse)
        done.succeed()

        #expect(throws: InvalidCommandForState.self) { try stateMachine.sendCommand(.idleDone) }
    }

    @Test(
        "a command after a rejected IDLE ends the tolerance for a late DONE",
        arguments: [
            CommandStreamPart.tagged(.init(tag: "A2", command: .noop)),
            .append(.start(tag: "A2", appendingTo: .inbox)),
        ]
    )
    func commandAfterRejectedIdleEndsDoneTolerance(command: CommandStreamPart) throws {
        var stateMachine = makeStateMachine()
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }
        _ = try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "IDLE not permitted")))))
        #expect(stateMachine.state == .idleRejected)

        #expect(try stateMachine.sendCommand(command)?.chunk != nil)
        #expect(stateMachine.state != .idleRejected)
    }

    @Test("a continuation request after a rejected IDLE is an error")
    func continuationAfterRejectedIdleIsAnError() throws {
        var stateMachine = makeStateMachine()
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }
        _ = try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "IDLE not permitted")))))

        #expect(throws: UnexpectedContinuationRequest.self) {
            try stateMachine.receiveContinuationRequest(.responseText(.init(text: "idling")))
        }
        #expect(stateMachine.state == .error)
    }

    @Test("DONE sent before the IDLE confirmation is held until it arrives")
    func doneBeforeConfirmationIsHeld() throws {
        var stateMachine = makeStateMachine()
        let loop = EmbeddedEventLoop()
        let done = loop.makePromise(of: Void.self)
        let noop = loop.makePromise(of: Void.self)
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }

        // DONE answers the server's `+`, so it — and anything behind it — has to wait.
        #expect(try stateMachine.sendCommand(.idleDone, promise: done) == nil)
        #expect(try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: noop) == nil)
        #expect(try stateMachine.flush() == [])

        #expect(
            try stateMachine.receiveContinuationRequest(.responseText(.init(text: "idling")))
                == .fireIdleStarted([
                    .init(bytes: "DONE\r\n", promise: done, shouldSucceedPromise: true),
                    .init(bytes: "A2 NOOP\r\n", promise: noop, shouldSucceedPromise: true),
                ])
        )
        #expect(stateMachine.state == .expectingNormalResponse)
        done.succeed()
        noop.succeed()

        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "IDLE terminated")))))
        }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: .ok(.init(text: "NOOP completed")))))
        }
    }

    @Test("an unflushed DONE queued behind an IDLE that is then rejected is dropped")
    func unflushedDoneForRejectedIdleIsDropped() throws {
        var stateMachine = makeStateMachine()
        let loop = EmbeddedEventLoop()
        let done = loop.makePromise(of: Void.self)
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }

        // No `flush()`: the DONE sits behind the mark.
        #expect(try stateMachine.sendCommand(.idleDone, promise: done) == nil)

        // Dropped all the same: its promise succeeds and nothing is written.
        #expect(
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "IDLE not permitted")))))
                == [.succeed(done)]
        )
        #expect(stateMachine.state == .expectingNormalResponse)
        done.succeed()
        #expect(try stateMachine.flush() == [])
    }

    @Test("channelInactive after a rejected IDLE returns the pending promises")
    func channelInactiveAfterRejectedIdleReturnsPendingPromises() throws {
        var stateMachine = makeStateMachine()
        let loop = EmbeddedEventLoop()
        let noop = loop.makePromise(of: Void.self)
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }

        // Unflushed, so it is still queued when the rejection arrives.
        #expect(try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: noop) == nil)
        #expect(
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "IDLE not permitted")))))
                == []
        )
        #expect(stateMachine.state == .idleRejected)

        #expect(stateMachine.channelInactive() == [noop])
        #expect(stateMachine.state == .error)
        noop.succeed()
    }

    @Test("DONE held for an IDLE that is then rejected is dropped")
    func heldDoneForRejectedIdleIsDropped() throws {
        var stateMachine = makeStateMachine()
        let loop = EmbeddedEventLoop()
        let done = loop.makePromise(of: Void.self)
        let noop = loop.makePromise(of: Void.self)
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }
        #expect(try stateMachine.sendCommand(.idleDone, promise: done) == nil)
        #expect(try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: noop) == nil)
        #expect(try stateMachine.flush() == [])

        // The held DONE is done with; the command behind it goes out.
        #expect(
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "IDLE not permitted")))))
                == [
                    .succeed(done),
                    .write(.init(bytes: "A2 NOOP\r\n", promise: noop, shouldSucceedPromise: true)),
                ]
        )
        #expect(stateMachine.state == .expectingNormalResponse)
        done.succeed()
        noop.succeed()

        // The held DONE was the one DONE a rejected IDLE absorbs.
        #expect(throws: InvalidCommandForState.self) { try stateMachine.sendCommand(.idleDone) }
    }

    @Test("a second DONE after a client-ended idle is still out of context")
    func secondDoneAfterClientEndedIdleThrows() {
        var stateMachine = makeStateMachine()
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }
        #expect(throws: Never.self) {
            try stateMachine.receiveContinuationRequest(.responseText(.init(text: "IDLE started")))
        }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.idleDone) }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "IDLE terminated")))))
        }

        // Only a rejected IDLE absorbs a DONE.
        #expect(throws: InvalidCommandForState.self) { try stateMachine.sendCommand(.idleDone) }
    }

    @Test("idle workflow with notifications before the confirmation")
    func idleWorkflowUntaggedBeforeConfirmation() {
        var stateMachine = makeStateMachine()
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }
        #expect(throws: Never.self) { try stateMachine.receiveResponse(.untagged(.mailboxData(.exists(3)))) }
        #expect(throws: Never.self) {
            try stateMachine.receiveContinuationRequest(.responseText(.init(text: "IDLE started")))
        }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.idleDone) }
        #expect(stateMachine.state == .expectingNormalResponse)
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "IDLE terminated")))))
        }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop))) }
    }

    @Test("idle workflow multiple continuation requests")
    func idleWorkflowMultipleContinuationRequests() {
        var stateMachine = makeStateMachine()
        // set up the state machine to idle
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))) }
        #expect(throws: Never.self) {
            try stateMachine.receiveContinuationRequest(.responseText(.init(text: "IDLE started")))
        }

        // machine is idle, so sending a different command should throw
        #expect(throws: UnexpectedContinuationRequest.self) {
            try stateMachine.receiveContinuationRequest(.responseText(.init(text: "IDLE started")))
        }
    }
}

// MARK: - Authentication

extension ClientStateMachineTests {
    @Test("authentication workflow normal")
    func authenticationWorkflowNormal() {
        var stateMachine = makeStateMachine()
        // set up the state machine, show we can send a command
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))) }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK")))))
        }

        // 1. start authenticating
        // 2. a couple of challenges back and forth
        #expect(throws: Never.self) {
            try stateMachine.sendCommand(
                .tagged(.init(tag: "A2", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
            )
        }
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("c1")) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.continuationResponse("r1")) }
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("c2")) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.continuationResponse("r2")) }

        // finish authenticating
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: .ok(.init(code: nil, text: "OK")))))
        }

        // state machine should have reset, so we can send a normal command again
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A3", command: .noop))) }
    }

    @Test("authentication workflow normal no challenges")
    func authenticationWorkflowNormalNoChallenges() {
        var stateMachine = makeStateMachine()
        // set up the state machine, show we can send a command
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))) }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK")))))
        }

        // 1. start authenticating
        // 2. server immediately confirms
        #expect(throws: Never.self) {
            try stateMachine.sendCommand(
                .tagged(.init(tag: "A2", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
            )
        }
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: .ok(.init(code: nil, text: "OK")))))
        }

        // state machine should have reset, so we can send a normal command again
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A3", command: .noop))) }
    }

    @Test("authentication workflow untagged")
    func authenticationWorkflowUntagged() {
        var stateMachine = makeStateMachine()
        // set up the state machine to authenticate
        #expect(throws: Never.self) {
            try stateMachine.sendCommand(
                .tagged(.init(tag: "A1", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
            )
        }

        // machine is authenticating, so sending an untagged response should be ignored
        #expect(throws: Never.self) { try stateMachine.receiveResponse(.untagged(.enableData([.metadata]))) }
    }

    @Test("authentication workflow unexpected response")
    func authenticationWorkflowUnexpectedResponse() {
        var stateMachine = makeStateMachine()
        // set up the state machine to authenticate
        #expect(throws: Never.self) {
            try stateMachine.sendCommand(
                .tagged(.init(tag: "A1", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
            )
        }

        // machine is authenticating, so sending idle started should throw
        #expect(throws: UnexpectedResponse.self) {
            try stateMachine.receiveResponse(.idleStarted)
        }
    }

    @Test("sending a continuation response while expecting a normal response throws instead of crashing")
    func sendingContinuationResponseWhileExpectingNormalResponseThrows() {
        // A spurious `.continuationResponse` (e.g. one forwarded after being misparsed from
        // untrusted bytes) must not crash the process. A fresh state machine is in
        // `.expectingNormalResponse`, where this command is invalid.
        var stateMachine = makeStateMachine()
        #expect(throws: InvalidCommandForState.self) {
            try stateMachine.sendCommand(.continuationResponse("spurious"))
        }
    }

    @Test("sending idleDone while expecting a normal response throws instead of crashing")
    func sendingIdleDoneWhileExpectingNormalResponseThrows() {
        // Likewise, an out-of-context `.idleDone` must throw rather than hit a precondition.
        var stateMachine = makeStateMachine()
        #expect(throws: InvalidCommandForState.self) {
            try stateMachine.sendCommand(.idleDone)
        }
    }
}

// MARK: - Append

private func expectOutgoingChunk(
    _ expected: OutgoingChunk,
    _ closure: @autoclosure () throws -> OutboundAction?,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    var result: OutgoingChunk?
    #expect(throws: Never.self) { result = try closure()?.chunk }

    #expect(expected.promise?.futureResult === result?.promise?.futureResult, sourceLocation: sourceLocation)
    #expect(expected.bytes == result?.bytes, sourceLocation: sourceLocation)
    #expect(expected.shouldSucceedPromise == result?.shouldSucceedPromise, sourceLocation: sourceLocation)
}

extension ClientStateMachineTests {
    @Test("append workflow normal")
    func appendWorkflowNormal() {
        var stateMachine = makeStateMachine()
        // start the append command
        expectOutgoingChunk(
            .init(bytes: "A1 APPEND \"INBOX\"", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
        )

        // append a message
        expectOutgoingChunk(
            .init(bytes: " {10}\r\n", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 10))))
            )
        )
        var action: ClientStateMachine.ContinuationRequestAction!
        #expect(throws: Never.self) {
            action = try stateMachine.receiveContinuationRequest(.data("ready2"))
        }
        #expect(action == .sendChunks([]))
        expectOutgoingChunk(
            .init(bytes: "01234", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.messageBytes("01234")))
        )
        expectOutgoingChunk(
            .init(bytes: "56789", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.messageBytes("56789")))
        )
        expectOutgoingChunk(
            .init(bytes: "", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.endMessage))
        )

        // catenate some urls and a message
        expectOutgoingChunk(
            .init(bytes: " CATENATE (", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.beginCatenate(options: .init())))
        )
        expectOutgoingChunk(
            .init(bytes: "URL \"url1\"", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.catenateURL("url1")))
        )
        expectOutgoingChunk(
            .init(bytes: " URL \"url2\"", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.catenateURL("url2")))
        )
        expectOutgoingChunk(
            .init(bytes: " TEXT {10}\r\n", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.catenateData(.begin(size: 10))))
        )
        #expect(throws: Never.self) { try stateMachine.receiveContinuationRequest(.data("ready2")) }
        expectOutgoingChunk(
            .init(bytes: "01234", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.catenateData(.bytes("01234"))))
        )
        expectOutgoingChunk(
            .init(bytes: "56789", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.catenateData(.bytes("56789"))))
        )
        expectOutgoingChunk(
            .init(bytes: "", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.catenateData(.end)))
        )
        expectOutgoingChunk(
            .init(bytes: ")", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.endCatenate))
        )

        // show that we can finish the append command, and then send another different command
        expectOutgoingChunk(
            .init(bytes: "\r\n", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.finish))
        )
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(code: nil, text: "OK")))))
        }
        expectOutgoingChunk(
            .init(bytes: "A2 NOOP\r\n", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)))
        )
    }

    @Test("append workflow receiving untagged responses")
    func appendWorkflowReceivingUntaggedResponses() throws {
        var stateMachine = makeStateMachine()
        // start the append command
        expectOutgoingChunk(
            .init(bytes: "A1 APPEND \"INBOX\"", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
        )

        // append a message
        expectOutgoingChunk(
            .init(bytes: " {10}\r\n", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 10))))
            )
        )
        var action: ClientStateMachine.ContinuationRequestAction!
        #expect(throws: Never.self) {
            action = try stateMachine.receiveContinuationRequest(.data("ready2"))
        }
        #expect(action == .sendChunks([]))
        expectOutgoingChunk(
            .init(bytes: "0123456789", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.messageBytes("0123456789")))
        )
        expectOutgoingChunk(
            .init(bytes: "", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.endMessage))
        )

        // Send an untagged EXISTS:
        _ = try stateMachine.receiveResponse(.untagged(.mailboxData(.exists(5_732))))

        // Finish the append command, and then send another different command
        expectOutgoingChunk(
            .init(bytes: "\r\n", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.append(.finish))
        )

        // Send an untagged RECENT:
        _ = try stateMachine.receiveResponse(.untagged(.mailboxData(.recent(0))))

        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(code: nil, text: "OK")))))
        }
        expectOutgoingChunk(
            .init(bytes: "A2 NOOP\r\n", promise: nil, shouldSucceedPromise: true),
            try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)))
        )
    }

    @Test("append preloading")
    func appendPreloading() throws {
        var stateMachine = makeStateMachine()
        var result: OutgoingChunk?
        #expect(throws: Never.self) {
            result = try stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))?.chunk
        }
        #expect(result == .init(bytes: "A1 APPEND \"INBOX\"", promise: nil, shouldSucceedPromise: true))

        #expect(throws: Never.self) {
            result = try stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .none, data: .init(byteCount: 5))))
            )?.chunk
        }
        #expect(result == .init(bytes: " {5}\r\n", promise: nil, shouldSucceedPromise: true))

        // We'll now enqueue a lot of CommandStreamPart that can't be sent onto the wire, yet,
        // because we're still waiting for the Continuation Request from the server:
        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.messageBytes("0")))?.chunk }
        #expect(result == nil)
        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.messageBytes("1")))?.chunk }
        #expect(result == nil)
        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.messageBytes("2")))?.chunk }
        #expect(result == nil)
        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.messageBytes("3")))?.chunk }
        #expect(result == nil)
        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.messageBytes("4")))?.chunk }
        #expect(result == nil)
        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.endMessage))?.chunk }
        #expect(result == nil)
        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.finish))?.chunk }
        #expect(result == nil)
        #expect(try stateMachine.flush() == [])

        // Now the Continuation Request comes in:
        var resultAction: ClientStateMachine.ContinuationRequestAction!
        #expect(throws: Never.self) { resultAction = try stateMachine.receiveContinuationRequest(.data("OK")) }

        // We should send the pending chunks at this point:
        #expect(
            resultAction
                == .sendChunks([
                    .init(bytes: "0", promise: nil, shouldSucceedPromise: true),
                    .init(bytes: "1", promise: nil, shouldSucceedPromise: true),
                    .init(bytes: "2", promise: nil, shouldSucceedPromise: true),
                    .init(bytes: "3", promise: nil, shouldSucceedPromise: true),
                    .init(bytes: "4", promise: nil, shouldSucceedPromise: true),
                    .init(bytes: "", promise: nil, shouldSucceedPromise: true),
                    .init(bytes: "\r\n", promise: nil, shouldSucceedPromise: true),
                ])
        )

        // Complete the APPEND command:
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "")))))
        }

        guard
            case .expectingNormalResponse = stateMachine.state
        else {
            Issue.record("\(stateMachine.state)")
            return
        }
    }

    @Test("append receiving untagged while waiting for continuation request")
    func appendReceivingUntaggedWhileWaitingForContinuationRequest() {
        var stateMachine = makeStateMachine()
        var result: OutgoingChunk?
        #expect(throws: Never.self) {
            result = try stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))?.chunk
        }
        #expect(result == .init(bytes: "A1 APPEND \"INBOX\"", promise: nil, shouldSucceedPromise: true))

        #expect(throws: Never.self) {
            result = try stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .none, data: .init(byteCount: 6))))
            )?.chunk
        }
        #expect(result == .init(bytes: " {6}\r\n", promise: nil, shouldSucceedPromise: true))

        // At this point, we're waiting for a Continuation Request from the server.
        // But we may end up getting an untagged response first.
        // ```
        // C: A003 APPEND saved-messages (\Seen) {5}
        // S: * 3 EXPUNGE
        // S: + Ready for literal data
        // C: foobar
        // ```

        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.untagged(.messageData(.expunge(3))))
        }
        var resultAction: ClientStateMachine.ContinuationRequestAction!
        #expect(throws: Never.self) {
            resultAction = try stateMachine.receiveContinuationRequest(.data("Ready for literal data"))
        }
        #expect(resultAction == .sendChunks([]))

        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.messageBytes("foobar")))?.chunk }
        #expect(result == .init(bytes: "foobar", promise: nil, shouldSucceedPromise: true))

        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.endMessage))?.chunk }
        #expect(result == .init(bytes: "", promise: nil, shouldSucceedPromise: true))

        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.finish))?.chunk }
        #expect(result == .init(bytes: "\r\n", promise: nil, shouldSucceedPromise: true))

        // Complete the APPEND command:
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "")))))
        }

        guard
            case .expectingNormalResponse = stateMachine.state
        else {
            Issue.record("\(stateMachine.state)")
            return
        }
    }

    @Test("append receiving ttagged while waiting for continuation request")
    func appendReceivingTtaggedWhileWaitingForContinuationRequest() {
        var stateMachine = makeStateMachine()
        var result: OutgoingChunk?

        // Send a command that we can complete later:
        #expect(throws: Never.self) {
            result = try stateMachine.sendCommand(.tagged(.init(tag: "B2", command: .expunge)))?.chunk
        }
        #expect(result!.bytes == "B2 EXPUNGE\r\n")

        // Now send the APPEND:
        #expect(throws: Never.self) {
            result = try stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))?.chunk
        }
        #expect(result == .init(bytes: "A1 APPEND \"INBOX\"", promise: nil, shouldSucceedPromise: true))

        #expect(throws: Never.self) {
            result = try stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .none, data: .init(byteCount: 6))))
            )?.chunk
        }
        #expect(result == .init(bytes: " {6}\r\n", promise: nil, shouldSucceedPromise: true))

        // At this point, we're waiting for a Continuation Request from the server.
        // But we may end up getting an untagged response first.
        // ```
        // C: A003 APPEND saved-messages (\Seen) {5}
        // S: B2 OK EXPUNGE completed
        // S: + Ready for literal data
        // C: foobar
        // ```

        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(
                .tagged(.init(tag: "B2", state: .ok(.init(text: "EXPUNGE completed"))))
            )
        }
        var resultAction: ClientStateMachine.ContinuationRequestAction!
        #expect(throws: Never.self) {
            resultAction = try stateMachine.receiveContinuationRequest(.data("Ready for literal data"))
        }
        #expect(resultAction == .sendChunks([]))

        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.messageBytes("foobar")))?.chunk }
        #expect(result == .init(bytes: "foobar", promise: nil, shouldSucceedPromise: true))

        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.endMessage))?.chunk }
        #expect(result == .init(bytes: "", promise: nil, shouldSucceedPromise: true))

        #expect(throws: Never.self) { result = try stateMachine.sendCommand(.append(.finish))?.chunk }
        #expect(result == .init(bytes: "\r\n", promise: nil, shouldSucceedPromise: true))

        // Complete the APPEND command:
        #expect(throws: Never.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "")))))
        }

        guard
            case .expectingNormalResponse = stateMachine.state
        else {
            Issue.record("\(stateMachine.state)")
            return
        }
    }

    @Test("sending an authentication challenge when unexpected throws")
    func sendingAnAuthenticationChallengeWhenUnexpectedThrows() {
        var stateMachine = makeStateMachine()
        #expect(throws: UnexpectedResponse.self) {
            try stateMachine.receiveResponse(.authenticationChallenge("challenge"))
        }
    }

    @Test("sending idle started when unexpected throws")
    func sendingIdleStartedWhenUnexpectedThrows() {
        var stateMachine = makeStateMachine()
        #expect(throws: UnexpectedResponse.self) {
            try stateMachine.receiveResponse(.idleStarted)
        }
    }
}

// MARK: - InvalidCommandForState PII redaction

extension ClientStateMachineTests {
    @Test("InvalidCommandForState redacts continuation-response PII")
    func invalidCommandForStateRedactsContinuationResponsePII() {
        // A continuation response can carry credentials (e.g. a SASL exchange), so neither the
        // raw bytes nor a plain rendering of them may appear in the error's description.
        let error = InvalidCommandForState(.continuationResponse("topsecretcredentials"))

        #expect("\(error)" == "InvalidCommandForState([28 bytes]\r\n)")
        #expect(String(reflecting: error) == "InvalidCommandForState([28 bytes]\r\n)")
    }

    @Test("InvalidCommandForState redacts LOGIN credentials")
    func invalidCommandForStateRedactsLoginCredentials() {
        // LOGIN carries a username and password; neither may leak via the description.
        let error = InvalidCommandForState(
            .tagged(.init(tag: "A1", command: .login(username: "alice", password: "hunter2hunter2")))
        )

        #expect("\(error)" == "InvalidCommandForState(A1 LOGIN \"∅\" \"∅\"\r\n)")
    }
}

// MARK: - Out-of-context commands

// The state machine rejects a command part that's invalid for the current state with
// `InvalidCommandForState` instead of trapping: a proxy forwards parts from untrusted peers. When
// `sendCommand` rejects a part, the state machine drops it, releases its tag, and carries on as if
// it had never been sent. When a continuation request or `flush()` releases a part and the state
// machine rejects it then, the connection fails.
extension ClientStateMachineTests {
    private static let ok = TaggedResponse.State.ok(.init(text: "OK"))
    private static let idleStarted = ContinuationRequest.responseText(.init(text: "idling"))

    @Test(
        "IDLE or AUTHENTICATE pipelined behind a running command throws",
        arguments: [
            Command.idleStart,
            .authenticate(mechanism: .gssAPI, initialResponse: nil),
        ]
    )
    func exclusiveCommandBehindRunningCommandThrows(command: Command) throws {
        var stateMachine = makeStateMachine()
        _ = try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop)))
        #expect(throws: InvalidCommandForState.self) {
            try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: command)))
        }
        #expect(stateMachine.state == .expectingNormalResponse)

        #expect(try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: Self.ok))) == [])
        #expect(stateMachine.state == .expectingNormalResponse)
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: command))) }
    }

    @Test(
        "a command other than DONE during IDLE throws",
        arguments: [
            CommandStreamPart.tagged(.init(tag: "A2", command: .noop)),
            .tagged(.init(tag: "A2", command: .idleStart)),
            .append(.start(tag: "A2", appendingTo: .inbox)),
            .continuationResponse("r1"),
        ]
    )
    func nonDoneDuringIdleThrows(part: CommandStreamPart) throws {
        var stateMachine = makeStateMachine()
        _ = try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart)))
        _ = try stateMachine.receiveContinuationRequest(Self.idleStarted)
        #expect(throws: InvalidCommandForState.self) { try stateMachine.sendCommand(part) }

        #expect(throws: Never.self) { try stateMachine.sendCommand(.idleDone) }
        #expect(try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: Self.ok))) == [])
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop))) }
    }

    @Test(
        "a command other than a challenge response while authenticating throws",
        arguments: [
            CommandStreamPart.tagged(.init(tag: "A2", command: .noop)),
            .append(.start(tag: "A2", appendingTo: .inbox)),
            .idleDone,
        ]
    )
    func nonChallengeResponseWhileAuthenticatingThrows(part: CommandStreamPart) throws {
        var stateMachine = makeStateMachine()
        _ = try stateMachine.sendCommand(
            .tagged(.init(tag: "A1", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
        )
        _ = try stateMachine.receiveContinuationRequest(.data("c1"))
        #expect(throws: InvalidCommandForState.self) { try stateMachine.sendCommand(part) }

        #expect(throws: Never.self) { try stateMachine.sendCommand(.continuationResponse("r1")) }
        #expect(try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: Self.ok))) == [])
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop))) }
    }

    @Test("a challenge response before the server's challenge throws")
    func challengeResponseBeforeChallengeThrows() throws {
        var stateMachine = makeStateMachine()
        _ = try stateMachine.sendCommand(
            .tagged(.init(tag: "A1", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
        )
        #expect(throws: InvalidCommandForState.self) { try stateMachine.sendCommand(.continuationResponse("r1")) }

        _ = try stateMachine.receiveContinuationRequest(.data("c1"))
        #expect(throws: Never.self) { try stateMachine.sendCommand(.continuationResponse("r1")) }
        // Answered once; a second response before the next challenge is out of context too.
        #expect(throws: InvalidCommandForState.self) { try stateMachine.sendCommand(.continuationResponse("r2")) }
    }

    @Test(
        "a part invalid for the APPEND's progress throws",
        arguments: [
            CommandStreamPart.tagged(.init(tag: "A2", command: .noop)),
            .idleDone,
            .continuationResponse("r1"),
            .append(.start(tag: "A2", appendingTo: .inbox)),
            .append(.messageBytes("0123")),
            .append(.endMessage),
            .append(.catenateURL("url1")),
            .append(.endCatenate),
            .append(.finish),  // nothing appended yet
        ]
    )
    func invalidPartWhileAppendingThrows(part: CommandStreamPart) throws {
        var stateMachine = makeStateMachine()
        _ = try stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
        #expect(throws: InvalidCommandForState.self) { try stateMachine.sendCommand(part) }

        #expect(throws: Never.self) { try stateMachine.sendCommand(.append(.beginCatenate(options: .init()))) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.append(.catenateURL("url1"))) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.append(.endCatenate)) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.append(.finish)) }
        #expect(try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: Self.ok))) == [])
        #expect(throws: Never.self) { try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop))) }
    }

    @Test(
        "a part invalid while streaming APPEND bytes throws",
        arguments: [
            AppendCommand.beginMessage(message: .init(options: .init(), data: .init(byteCount: 4))),
            .beginCatenate(options: .init()),
            .catenateURL("url1"),
            .finish,
        ]
    )
    func invalidPartWhileStreamingMessageThrows(part: AppendCommand) throws {
        var stateMachine = makeStateMachine()
        _ = try stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
        _ = try stateMachine.sendCommand(
            .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 4))))
        )
        _ = try stateMachine.receiveContinuationRequest(.data("ready"))
        #expect(throws: InvalidCommandForState.self) { try stateMachine.sendCommand(.append(part)) }

        #expect(throws: Never.self) { try stateMachine.sendCommand(.append(.messageBytes("0123"))) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.append(.endMessage)) }
        #expect(throws: Never.self) { try stateMachine.sendCommand(.append(.finish)) }
    }

    @Test("an APPEND part after FINISH throws")
    func appendPartAfterFinishThrows() throws {
        var stateMachine = makeStateMachine()
        _ = try stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
        _ = try stateMachine.sendCommand(.append(.beginCatenate(options: .init())))
        _ = try stateMachine.sendCommand(.append(.catenateURL("url1")))
        _ = try stateMachine.sendCommand(.append(.endCatenate))
        _ = try stateMachine.sendCommand(.append(.finish))
        #expect(throws: InvalidCommandForState.self) { try stateMachine.sendCommand(.append(.finish)) }

        #expect(try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: Self.ok))) == [])
    }

    @Test("a rejected tag isn't running: a response for it is unexpected")
    func responseForRejectedTagIsUnexpected() throws {
        var stateMachine = makeStateMachine()
        _ = try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop)))
        #expect(throws: InvalidCommandForState.self) {
            try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .idleStart)))
        }
        #expect(throws: UnexpectedResponse.self) {
            try stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: Self.ok)))
        }
    }

    @Test("a part rejected after a rejected IDLE keeps the tolerance for a late DONE")
    func rejectedPartAfterRejectedIdleKeepsDoneTolerance() throws {
        var stateMachine = makeStateMachine()
        _ = try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart)))
        _ = try stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "no")))))
        #expect(throws: InvalidCommandForState.self) { try stateMachine.sendCommand(.continuationResponse("r1")) }
        #expect(stateMachine.state == .idleRejected)

        #expect(try stateMachine.sendCommand(.idleDone) == .succeed(nil))
        #expect(stateMachine.state == .expectingNormalResponse)
    }

    @Test("a part queued behind IDLE and rejected when the confirmation releases it fails the connection")
    func queuedPartRejectedOnContinuationFailsConnection() throws {
        var stateMachine = makeStateMachine()
        _ = try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart)))
        // Held: IDLE awaits its `+`.
        #expect(try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop))) == nil)
        #expect(try stateMachine.flush() == [])

        #expect(throws: InvalidCommandForState.self) { try stateMachine.receiveContinuationRequest(Self.idleStarted) }
        #expect(stateMachine.state == .error)
    }
}

// MARK: - BYE

// After `* BYE` the client writes nothing more (RFC 3501 §7.1.5): parts not fully written fail with
// `ServerSentBye`, and so does any part written later. Responses are still accepted, e.g. LOGOUT's
// tagged OK (RFC 3501 §6.1.3).
extension ClientStateMachineTests {
    private static let byeText = ResponseText(text: "shutting down")
    private static let bye = Response.untagged(.conditionalState(.bye(byeText)))
    private static let serverSentBye = ServerSentBye(text: byeText)
    private static let continuation = ContinuationRequest.responseText(.init(text: "go ahead"))

    private static func tagged(_ tag: Command.Tag) -> Response {
        .tagged(.init(tag: tag, state: .ok(.init(text: "done"))))
    }

    /// What `A1` is doing when BYE arrives.
    enum ByeSetup: CaseIterable, Sendable {
        /// `A1 LOGOUT`, nothing else pending.
        case logout
        /// `A1 IDLE`, before its `+`.
        case idleWaitingForConfirmation
        /// `A1 IDLE`, after its `+`.
        case idling
        /// `A1 AUTHENTICATE`, before its first challenge.
        case authenticating
        /// `A1 APPEND`, its message literal header sent, before its `+`.
        case appendingMessage
        /// `A1 APPEND` to a mailbox sent as a literal, before its `+`.
        case appendingLiteral
        /// `A1 LOGIN` with a literal, before its `+`.
        case literalContinuation

        func makeStateMachine() throws -> ClientStateMachine {
            var stateMachine = ClientStateMachine(encodingOptions: .fixed(.rfc3501))
            switch self {
            case .logout:
                _ = try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .logout)))
            case .idleWaitingForConfirmation:
                _ = try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart)))
            case .idling:
                _ = try stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart)))
                _ = try stateMachine.receiveContinuationRequest(ClientStateMachineTests.continuation)
            case .authenticating:
                _ = try stateMachine.sendCommand(
                    .tagged(.init(tag: "A1", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
                )
            case .appendingMessage:
                _ = try stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
                _ = try stateMachine.sendCommand(
                    .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 5))))
                )
            case .appendingLiteral:
                _ = try stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .init("å"))))
            case .literalContinuation:
                _ = try stateMachine.sendCommand(
                    .tagged(.init(tag: "A1", command: .login(username: "å", password: "x")))
                )
            }
            return stateMachine
        }
    }

    @Test("+ after BYE is an error", arguments: ByeSetup.allCases)
    func continuationAfterByeIsAnError(setup: ByeSetup) throws {
        var stateMachine = try setup.makeStateMachine()

        #expect(try stateMachine.receiveResponse(Self.bye) == [])
        guard case .byeReceived = stateMachine.state else {
            Issue.record("BYE should be recorded, not \(stateMachine.state)")
            return
        }
        let error = #expect(throws: UnexpectedContinuationRequest.self) {
            try stateMachine.receiveContinuationRequest(Self.continuation)
        }
        #expect(error?.kind == .afterBye)
        #expect(stateMachine.state == .error)
    }

    @Test("after BYE, A1's tagged response is accepted and nothing more is sent", arguments: ByeSetup.allCases)
    func taggedResponseAfterByeIsAccepted(setup: ByeSetup) throws {
        var stateMachine = try setup.makeStateMachine()

        #expect(try stateMachine.receiveResponse(Self.bye) == [])
        #expect(try stateMachine.receiveResponse(Self.tagged("A1")) == [])
        #expect(try stateMachine.receiveResponse(Self.bye) == [])

        let error = #expect(throws: ServerSentBye.self) {
            try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)))
        }
        #expect(error == Self.serverSentBye)
        #expect(try stateMachine.flush() == [])
        #expect(!stateMachine.isWaitingForContinuationRequest)
    }

    @Test("a fatal response is handled like BYE", arguments: ByeSetup.allCases)
    func fatalIsBye(setup: ByeSetup) throws {
        var viaFatal = try setup.makeStateMachine()
        var viaBye = try setup.makeStateMachine()
        #expect(try viaFatal.receiveResponse(.fatal(Self.byeText)) == viaBye.receiveResponse(Self.bye))
        #expect(viaFatal.state == viaBye.state)
        guard case .byeReceived = viaFatal.state else {
            Issue.record("BYE should be recorded, not \(viaFatal.state)")
            return
        }
    }

    @Test("a fatal response fails unsent parts like BYE")
    func fatalFailsUnsentPartsLikeBye() throws {
        let loop = EmbeddedEventLoop()
        let login = loop.makePromise(of: Void.self)
        let noop = loop.makePromise(of: Void.self)
        // The same parts, with the same promises, in two state machines.
        func makeStateMachine() throws -> ClientStateMachine {
            var stateMachine = ClientStateMachine(encodingOptions: .fixed(.rfc3501))
            _ = try stateMachine.sendCommand(
                .tagged(.init(tag: "A1", command: .login(username: "å", password: "x"))),
                promise: login
            )
            _ = try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: noop)
            return stateMachine
        }
        var viaFatal = try makeStateMachine()
        var viaBye = try makeStateMachine()

        let expected: [ResponseAction] = [
            .failAfterBye(login, Self.serverSentBye),
            .failAfterBye(noop, Self.serverSentBye),
        ]
        #expect(try viaFatal.receiveResponse(.fatal(Self.byeText)) == expected)
        #expect(try viaBye.receiveResponse(Self.bye) == expected)
        #expect(viaFatal.state == viaBye.state)
        login.fail(Self.serverSentBye)
        noop.fail(Self.serverSentBye)
    }

    @Test("BYE fails the part waiting for + and the queued ones, in write order")
    func byeFailsUnsentPartsInWriteOrder() throws {
        var stateMachine = makeStateMachine()
        let loop = EmbeddedEventLoop()
        let login = loop.makePromise(of: Void.self)
        let flushed = loop.makePromise(of: Void.self)
        let unflushed = loop.makePromise(of: Void.self)
        _ = try stateMachine.sendCommand(
            .tagged(.init(tag: "A1", command: .login(username: "å", password: "x"))),
            promise: login
        )
        #expect(try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: flushed) == nil)
        #expect(try stateMachine.flush() == [])
        #expect(try stateMachine.sendCommand(.tagged(.init(tag: "A3", command: .noop)), promise: unflushed) == nil)

        #expect(
            try stateMachine.receiveResponse(Self.bye) == [
                .failAfterBye(login, Self.serverSentBye),
                .failAfterBye(flushed, Self.serverSentBye),
                .failAfterBye(unflushed, Self.serverSentBye),
            ]
        )
        #expect(stateMachine.channelInactive() == [])
        for promise in [login, flushed, unflushed] {
            promise.fail(Self.serverSentBye)
        }

        // A1 was partly sent, so the server may answer it. A2 was never sent.
        #expect(try stateMachine.receiveResponse(Self.tagged("A1")) == [])
        let error = #expect(throws: UnexpectedResponse.self) {
            try stateMachine.receiveResponse(Self.tagged("A2"))
        }
        #expect(error?.kind == .commandCompletionWithUnknownTag(tag: "A2"))
    }

    @Test("BYE fails a DONE held for the IDLE confirmation, and what's queued behind it")
    func byeFailsHeldDone() throws {
        var stateMachine = try ByeSetup.idleWaitingForConfirmation.makeStateMachine()
        let loop = EmbeddedEventLoop()
        let done = loop.makePromise(of: Void.self)
        let noop = loop.makePromise(of: Void.self)
        #expect(try stateMachine.sendCommand(.idleDone, promise: done) == nil)
        #expect(try stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: noop) == nil)
        #expect(try stateMachine.flush() == [])

        #expect(
            try stateMachine.receiveResponse(Self.bye) == [
                .failAfterBye(done, Self.serverSentBye),
                .failAfterBye(noop, Self.serverSentBye),
            ]
        )
        done.fail(Self.serverSentBye)
        noop.fail(Self.serverSentBye)
        #expect(try stateMachine.flush() == [])
        #expect(throws: UnexpectedContinuationRequest.self) {
            try stateMachine.receiveContinuationRequest(Self.continuation)
        }
    }

    @Test("BYE fails APPEND message bytes waiting for +")
    func byeFailsQueuedAppendBytes() throws {
        var stateMachine = try ByeSetup.appendingMessage.makeStateMachine()
        let loop = EmbeddedEventLoop()
        let bytes = loop.makePromise(of: Void.self)
        #expect(try stateMachine.sendCommand(.append(.messageBytes("hello")), promise: bytes) == nil)
        #expect(try stateMachine.flush() == [])

        #expect(try stateMachine.receiveResponse(Self.bye) == [.failAfterBye(bytes, Self.serverSentBye)])
        bytes.fail(Self.serverSentBye)
        #expect(stateMachine.channelInactive() == [])
    }

    @Test(
        "a part sent after BYE throws ServerSentBye",
        arguments: [
            CommandStreamPart.tagged(.init(tag: "A2", command: .noop)),
            .idleDone,
            .append(.messageBytes("hello")),
        ]
    )
    func partAfterByeThrows(part: CommandStreamPart) throws {
        var stateMachine = try ByeSetup.idling.makeStateMachine()
        #expect(try stateMachine.receiveResponse(Self.bye) == [])

        let error = #expect(throws: ServerSentBye.self) { try stateMachine.sendCommand(part) }
        #expect(error == Self.serverSentBye)
        #expect(try stateMachine.flush() == [])
        // Still accepts responses.
        #expect(try stateMachine.receiveResponse(.untagged(.mailboxData(.exists(1)))) == [])
    }

    @Test("BYE after an error is an error too")
    func byeAfterErrorIsAnError() throws {
        var stateMachine = makeStateMachine()
        #expect(throws: UnexpectedContinuationRequest.self) {
            try stateMachine.receiveContinuationRequest(Self.continuation)
        }
        #expect(stateMachine.state == .error)

        let error = #expect(throws: UnexpectedResponse.self) { try stateMachine.receiveResponse(Self.bye) }
        #expect(error?.kind == .errorState)
        #expect(stateMachine.state == .error)
    }

    /// The channel may close between BYE and LOGOUT's tagged OK in the same read.
    @Test("channelInactive after BYE keeps accepting responses")
    func channelInactiveAfterByeKeepsAcceptingResponses() throws {
        var stateMachine = try ByeSetup.logout.makeStateMachine()
        #expect(try stateMachine.receiveResponse(Self.bye) == [])

        #expect(stateMachine.channelInactive() == [])
        guard case .byeReceived = stateMachine.state else {
            Issue.record("Should still be after BYE, not \(stateMachine.state)")
            return
        }
        #expect(try stateMachine.receiveResponse(Self.tagged("A1")) == [])
    }
}
