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

/// Promise tokens are plain integers.
typealias TestStateMachine = ClientStateMachine<Int>
private typealias Effects = TestStateMachine.Effects

private func makeStateMachine() -> TestStateMachine {
    TestStateMachine(encodingOptions: .fixed(.rfc3501))
}

extension ClientStateMachine.Effects {
    /// The fault, or the error of the first failure.
    var error: (any Error)? {
        self.fault?.error ?? self.completions.lazy.compactMap(\.error).first
    }

    /// Whether a promise failed, or the connection faulted.
    var hasError: Bool { self.error != nil }

    /// The error of a rejected part. #858: a rejected write is a client bug and fails the connection, so
    /// it is the fault.
    var rejection: (any Error)? {
        self.fault?.error
    }

    /// Nothing to perform.
    var isEmpty: Bool {
        self.writes.isEmpty && self.completions.isEmpty && self.forward == .none && self.fault == nil
    }
}

extension ClientStateMachine.Completion {
    var promise: P? {
        switch self {
        case .succeed(let promise), .fail(let promise, _):
            promise
        }
    }

    var error: (any Error)? {
        switch self {
        case .succeed:
            nil
        case .fail(_, let error):
            error
        }
    }
}

/// Errors are equal by `==` if they're `Equatable`, e.g. `InvalidCommandForState`, whose description
/// redacts the command. Otherwise if they have the same type and read the same.
private func sameError(_ lhs: (any Error)?, _ rhs: (any Error)?) -> Bool {
    guard let lhs, let rhs else { return lhs == nil && rhs == nil }
    if let lhs = (lhs as Any) as? any Equatable {
        return isEqual(lhs, rhs)
    }
    return type(of: lhs) == type(of: rhs) && String(reflecting: lhs) == String(reflecting: rhs)
}

private func isEqual<E: Equatable>(_ lhs: E, _ rhs: Any) -> Bool {
    (rhs as? E) == lhs
}

// Free operators rather than `Equatable` conformances: the types are only comparable for tests, with
// errors compared by `sameError(_:_:)`.

func == (lhs: TestStateMachine.Completion, rhs: TestStateMachine.Completion) -> Bool {
    switch (lhs, rhs) {
    case (.succeed(let lhs), .succeed(let rhs)):
        lhs == rhs
    case (.fail(let lhsPromise, let lhsError), .fail(let rhsPromise, let rhsError)):
        lhsPromise == rhsPromise && sameError(lhsError, rhsError)
    case (.succeed, _), (.fail, _):
        false
    }
}

func == (lhs: TestStateMachine.Effects, rhs: TestStateMachine.Effects) -> Bool {
    lhs.writes == rhs.writes && lhs.completions.elementsEqual(rhs.completions, by: ==)
        && lhs.forward == rhs.forward && sameError(lhs.fault?.error, rhs.fault?.error)
        && lhs.fault?.orphanedPromise == rhs.fault?.orphanedPromise
}

struct ClientStateMachineTests {
    @Test("normal workflow")
    func normalWorkflow() {
        var stateMachine = makeStateMachine()
        // NOOP
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK"))))).hasError)

        // LOGIN one continuation
        #expect(
            !stateMachine.sendCommand(
                .tagged(.init(tag: "A3", command: .login(username: "å", password: "hey")))
            ).hasError
        )
        #expect(!stateMachine.receiveContinuationRequest(.data("OK")).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A3", state: .no(.init(text: "Invalid"))))).hasError)

        // LOGIN two continuations
        #expect(
            !stateMachine.sendCommand(
                .tagged(.init(tag: "A3", command: .login(username: "å", password: "ß")))
            ).hasError
        )
        #expect(!stateMachine.receiveContinuationRequest(.data("OK")).hasError)
        #expect(!stateMachine.receiveContinuationRequest(.data("OK")).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A3", state: .no(.init(text: "Invalid"))))).hasError)

        // IDLE
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .idleStart))).hasError)
        #expect(!stateMachine.receiveContinuationRequest(.responseText(.init(text: "OK"))).hasError)
        #expect(!stateMachine.sendCommand(.idleDone).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: .ok(.init(text: "OK"))))).hasError)

        // SELECT
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A5", command: .select(.inbox, [])))).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A5", state: .ok(.init(text: "OK"))))).hasError)

        // APPEND
        #expect(!stateMachine.sendCommand(.append(.start(tag: "A4", appendingTo: .inbox))).hasError)
        #expect(
            !stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 10))))
            ).hasError
        )
        #expect(!stateMachine.receiveContinuationRequest(.data("OK")).hasError)
        #expect(!stateMachine.sendCommand(.append(.messageBytes("0123456789"))).hasError)
        #expect(!stateMachine.sendCommand(.append(.endMessage)).hasError)
        #expect(!stateMachine.sendCommand(.append(.finish)).hasError)
    }

    // send a command that requires chunking
    // so make sure the action we get back from
    // the state machine is telling us to chunk
    @Test("chunking")
    func chunking() {
        var stateMachine = makeStateMachine()
        let command = TaggedCommand(tag: "A1", command: .login(username: "å", password: "ß"))

        // send the command, the state machine should tell us to send the first chunk
        #expect(stateMachine.sendCommand(.tagged(command)).writes.map(\.bytes) == ["A1 LOGIN {2}\r\n"])

        // receive a continuation, we should then send another chunk
        #expect(
            stateMachine.receiveContinuationRequest(.data("OK"))
                == Effects(
                    writes: [.init(bytes: "å {2}\r\n", promise: nil, shouldSucceedPromise: false)],
                    forward: .continuationRequest
                )
        )

        // receive a continuation again
        #expect(
            stateMachine.receiveContinuationRequest(.data("OK"))
                == Effects(
                    writes: [.init(bytes: "ß\r\n", promise: nil, shouldSucceedPromise: true)],
                    forward: .continuationRequest
                )
        )

        // this time we expect a tagged response, so let's send one
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK"))))).hasError)
    }

    @Test("chunking multiple commands")
    func chunkingMultipleCommands() {
        var stateMachine = makeStateMachine()
        let command = TaggedCommand(tag: "A1", command: .login(username: "å", password: "pass"))

        #expect(stateMachine.sendCommand(.tagged(command)).writes.map(\.bytes) == ["A1 LOGIN {2}\r\n"])

        // We haven't yet continued the first command
        // so we shouldn't get anything back here.
        #expect(stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop))).isEmpty)
        #expect(stateMachine.flush().isEmpty)

        #expect(
            stateMachine.receiveContinuationRequest(.data("OK"))
                == Effects(
                    writes: [
                        .init(bytes: "å \"pass\"\r\n", promise: nil, shouldSucceedPromise: true),
                        .init(bytes: "A2 NOOP\r\n", promise: nil, shouldSucceedPromise: true),
                    ],
                    forward: .continuationRequest
                )
        )
    }

    @Test("multiple commands can run concurrently")
    func multipleCommandsCanRunConcurrently() {
        var stateMachine = makeStateMachine()
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))).hasError)
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop))).hasError)
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A3", command: .noop))).hasError)
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A4", command: .noop))).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: .ok(.init(text: "OK"))))).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A4", state: .ok(.init(text: "OK"))))).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK"))))).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A3", state: .ok(.init(text: "OK"))))).hasError)
    }

    @Test("duplicate tag throws")
    func duplicateTagThrows() {
        var stateMachine = makeStateMachine()
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))).hasError)
        #expect(stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))).rejection is DuplicateCommandTag)
    }

    @Test("receiving untagged while expecting literal continuation request")
    func receivingUntaggedWhileExpectingLiteralContinuationRequest() {
        var stateMachine = makeStateMachine()
        let command = TaggedCommand(tag: "A1", command: .select(MailboxName("äÿ"), []))

        #expect(stateMachine.sendCommand(.tagged(command)).writes.map(\.bytes) == ["A1 SELECT {4}\r\n"])

        // At this point, we're waiting for a Continuation Request from the server.
        // But we may end up getting an untagged response first.
        // ```
        // C: A1 SELECT {4}
        // S: * 3 EXPUNGE
        // S: + Ready for literal data
        // C: äÿ
        // ```

        #expect(!stateMachine.receiveResponse(.untagged(.messageData(.expunge(3)))).hasError)
        #expect(
            stateMachine.receiveContinuationRequest(.data("Ready for literal data"))
                == Effects(
                    writes: [.init(bytes: "äÿ\r\n", promise: nil, shouldSucceedPromise: true)],
                    forward: .continuationRequest
                )
        )
    }

    @Test("receiving tagged while expecting literal continuation request")
    func receivingTaggedWhileExpectingLiteralContinuationRequest() {
        var stateMachine = makeStateMachine()

        // Send a command that we can complete later:
        #expect(
            stateMachine.sendCommand(.tagged(.init(tag: "B2", command: .expunge))).writes.map(\.bytes)
                == ["B2 EXPUNGE\r\n"]
        )

        // Now send a command that will drop us into "expecting literal Continuation Request":
        let command = TaggedCommand(tag: "A1", command: .select(MailboxName("äÿ"), []))
        #expect(stateMachine.sendCommand(.tagged(command)).writes.map(\.bytes) == ["A1 SELECT {4}\r\n"])

        // At this point, we're waiting for a Continuation Request from the server.
        // But we may end up getting a (tagged) command completion first:
        // ```
        // C: A1 SELECT {4}
        // S: B2 OK EXPUNGE completed
        // S: + Ready for literal data
        // C: äÿ
        // ```

        #expect(
            !stateMachine.receiveResponse(
                .tagged(.init(tag: "B2", state: .ok(.init(text: "EXPUNGE completed"))))
            ).hasError
        )
        #expect(
            stateMachine.receiveContinuationRequest(.data("Ready for literal data"))
                == Effects(
                    writes: [.init(bytes: "äÿ\r\n", promise: nil, shouldSucceedPromise: true)],
                    forward: .continuationRequest
                )
        )
    }

    @Test("receiving tagged for current command while expecting literal continuation request")
    func receivingTaggedForCurrentCommandWhileExpectingLiteralContinuationRequest() {
        var stateMachine = makeStateMachine()

        // Send a command that will drop us into "expecting literal Continuation Request":
        let command = TaggedCommand(tag: "A1", command: .select(MailboxName("äÿ"), []))
        #expect(stateMachine.sendCommand(.tagged(command)).writes.map(\.bytes) == ["A1 SELECT {4}\r\n"])

        // If we receive a (tagged) completion for the current command, we need to throw an error:
        // ```
        // C: A1 SELECT {4}
        // S: A1 OK Completed
        // ```

        #expect(
            stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "Completed"))))).fault?.error
                is UnexpectedResponse
        )
    }
}

// MARK: - IDLE

extension ClientStateMachineTests {
    @Test("idle workflow normal")
    func idleWorkflowNormal() {
        var stateMachine = makeStateMachine()
        // set up the state machine, show we can send a command
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK"))))).hasError)

        // 1. start idle
        // 2. server confirms idle
        // 3. end idle
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .idleStart))).hasError)
        #expect(!stateMachine.receiveContinuationRequest(.responseText(.init(text: "IDLE started"))).hasError)
        #expect(!stateMachine.sendCommand(.idleDone).hasError)

        // state machine should have reset, so we can send a normal command again
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A3", command: .noop))).hasError)
    }

    @Test("a tagged response after the IDLE confirmation is an error")
    func taggedResponseWhileIdlingIsAnError() {
        var stateMachine = makeStateMachine()
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))).hasError)
        #expect(!stateMachine.receiveContinuationRequest(.responseText(.init(text: "idling"))).hasError)

        // After its `+`, the server must wait for DONE (RFC 2177 §3).
        #expect(
            stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "IDLE terminated"))))).fault?
                .error
                is UnexpectedResponse
        )
        #expect(stateMachine.state == .error)
    }

    @Test(
        "a rejected IDLE absorbs one DONE",
        arguments: [
            TaggedResponse.State.no(.init(text: "IDLE not permitted")),
            .bad(.init(text: "IDLE not permitted")),
        ]
    )
    func rejectedIdleAbsorbsOneDone(rejection: TaggedResponse.State) {
        var stateMachine = makeStateMachine()
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))).hasError)

        #expect(
            stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: rejection))) == Effects(forward: .response)
        )
        #expect(stateMachine.state == .idleRejected)

        // The server never sent `+`, so it isn't waiting for DONE: nothing to write.
        let done = 1
        #expect(stateMachine.sendCommand(.idleDone, promise: done) == Effects(completions: [.succeed(done)]))
        #expect(stateMachine.state == .expectingNormalResponse)

        #expect(stateMachine.sendCommand(.idleDone).rejection is InvalidCommandForState)
    }

    @Test(
        "a command after a rejected IDLE ends the tolerance for a late DONE",
        arguments: [
            CommandStreamPart.tagged(.init(tag: "A2", command: .noop)),
            .append(.start(tag: "A2", appendingTo: .inbox)),
        ]
    )
    func commandAfterRejectedIdleEndsDoneTolerance(command: CommandStreamPart) {
        var stateMachine = makeStateMachine()
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))).hasError)
        _ = stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "IDLE not permitted")))))
        #expect(stateMachine.state == .idleRejected)

        #expect(stateMachine.sendCommand(command).writes.count == 1)
        #expect(stateMachine.state != .idleRejected)
    }

    @Test("a continuation request after a rejected IDLE is an error")
    func continuationAfterRejectedIdleIsAnError() {
        var stateMachine = makeStateMachine()
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))).hasError)
        _ = stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "IDLE not permitted")))))

        #expect(
            stateMachine.receiveContinuationRequest(.responseText(.init(text: "idling"))).fault?.error
                is UnexpectedContinuationRequest
        )
        #expect(stateMachine.state == .error)
    }

    @Test("DONE sent before the IDLE confirmation is held until it arrives")
    func doneBeforeConfirmationIsHeld() {
        var stateMachine = makeStateMachine()
        let done = 1
        let noop = 2
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))).hasError)

        // DONE answers the server's `+`, so it — and anything behind it — has to wait.
        #expect(stateMachine.sendCommand(.idleDone, promise: done).isEmpty)
        #expect(stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: noop).isEmpty)
        #expect(stateMachine.flush().isEmpty)

        #expect(
            stateMachine.receiveContinuationRequest(.responseText(.init(text: "idling")))
                == Effects(
                    writes: [
                        .init(bytes: "DONE\r\n", promise: done, shouldSucceedPromise: true),
                        .init(bytes: "A2 NOOP\r\n", promise: noop, shouldSucceedPromise: true),
                    ],
                    forward: .idleStarted
                )
        )
        #expect(stateMachine.state == .expectingNormalResponse)

        #expect(
            !stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "IDLE terminated")))))
                .hasError
        )
        #expect(
            !stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: .ok(.init(text: "NOOP completed"))))).hasError
        )
    }

    @Test("an unflushed DONE queued behind an IDLE that is then rejected is dropped")
    func unflushedDoneForRejectedIdleIsDropped() {
        var stateMachine = makeStateMachine()
        let done = 1
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))).hasError)

        // No `flush()`: the DONE sits behind the mark.
        #expect(stateMachine.sendCommand(.idleDone, promise: done).isEmpty)

        // Dropped all the same: its promise succeeds and nothing is written.
        #expect(
            stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "IDLE not permitted")))))
                == Effects(completions: [.succeed(done)], forward: .response)
        )
        #expect(stateMachine.state == .expectingNormalResponse)
        #expect(stateMachine.flush().isEmpty)
    }

    @Test("channelInactive after a rejected IDLE returns the pending promises")
    func channelInactiveAfterRejectedIdleReturnsPendingPromises() {
        var stateMachine = makeStateMachine()
        let noop = 2
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))).hasError)

        // Unflushed, so it is still queued when the rejection arrives.
        #expect(stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: noop).isEmpty)
        #expect(
            stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "IDLE not permitted")))))
                == Effects(forward: .response)
        )
        #expect(stateMachine.state == .idleRejected)

        #expect(
            stateMachine.channelInactive() == Effects(completions: [.fail(noop, ChannelError.ioOnClosedChannel)])
        )
        #expect(stateMachine.state == .error)
    }

    @Test("DONE held for an IDLE that is then rejected is dropped")
    func heldDoneForRejectedIdleIsDropped() {
        var stateMachine = makeStateMachine()
        let done = 1
        let noop = 2
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))).hasError)
        #expect(stateMachine.sendCommand(.idleDone, promise: done).isEmpty)
        #expect(stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: noop).isEmpty)
        #expect(stateMachine.flush().isEmpty)

        // The held DONE is done with; the command behind it goes out.
        #expect(
            stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "IDLE not permitted")))))
                == Effects(
                    writes: [.init(bytes: "A2 NOOP\r\n", promise: noop, shouldSucceedPromise: true)],
                    completions: [.succeed(done)],
                    forward: .response
                )
        )
        #expect(stateMachine.state == .expectingNormalResponse)

        // The held DONE was the one DONE a rejected IDLE absorbs.
        #expect(stateMachine.sendCommand(.idleDone).rejection is InvalidCommandForState)
    }

    @Test("a second DONE after a client-ended idle is still out of context")
    func secondDoneAfterClientEndedIdleThrows() {
        var stateMachine = makeStateMachine()
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))).hasError)
        #expect(!stateMachine.receiveContinuationRequest(.responseText(.init(text: "IDLE started"))).hasError)
        #expect(!stateMachine.sendCommand(.idleDone).hasError)
        #expect(
            !stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "IDLE terminated")))))
                .hasError
        )

        // Only a rejected IDLE absorbs a DONE.
        #expect(stateMachine.sendCommand(.idleDone).rejection is InvalidCommandForState)
    }

    @Test("idle workflow with notifications before the confirmation")
    func idleWorkflowUntaggedBeforeConfirmation() {
        var stateMachine = makeStateMachine()
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))).hasError)
        #expect(!stateMachine.receiveResponse(.untagged(.mailboxData(.exists(3)))).hasError)
        #expect(!stateMachine.receiveContinuationRequest(.responseText(.init(text: "IDLE started"))).hasError)
        #expect(!stateMachine.sendCommand(.idleDone).hasError)
        #expect(stateMachine.state == .expectingNormalResponse)
        #expect(
            !stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "IDLE terminated")))))
                .hasError
        )
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop))).hasError)
    }

    @Test("idle workflow multiple continuation requests")
    func idleWorkflowMultipleContinuationRequests() {
        var stateMachine = makeStateMachine()
        // set up the state machine to idle
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart))).hasError)
        #expect(!stateMachine.receiveContinuationRequest(.responseText(.init(text: "IDLE started"))).hasError)

        // machine is idle, so sending a different command should throw
        #expect(
            stateMachine.receiveContinuationRequest(.responseText(.init(text: "IDLE started"))).fault?.error
                is UnexpectedContinuationRequest
        )
    }
}

// MARK: - Authentication

extension ClientStateMachineTests {
    @Test("authentication workflow normal")
    func authenticationWorkflowNormal() {
        var stateMachine = makeStateMachine()
        // set up the state machine, show we can send a command
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK"))))).hasError)

        // 1. start authenticating
        // 2. a couple of challenges back and forth
        #expect(
            !stateMachine.sendCommand(
                .tagged(.init(tag: "A2", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
            ).hasError
        )
        #expect(!stateMachine.receiveContinuationRequest(.data("c1")).hasError)
        #expect(!stateMachine.sendCommand(.continuationResponse("r1")).hasError)
        #expect(!stateMachine.receiveContinuationRequest(.data("c2")).hasError)
        #expect(!stateMachine.sendCommand(.continuationResponse("r2")).hasError)

        // finish authenticating
        #expect(
            !stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: .ok(.init(code: nil, text: "OK"))))).hasError
        )

        // state machine should have reset, so we can send a normal command again
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A3", command: .noop))).hasError)
    }

    @Test("authentication workflow normal no challenges")
    func authenticationWorkflowNormalNoChallenges() {
        var stateMachine = makeStateMachine()
        // set up the state machine, show we can send a command
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop))).hasError)
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: "OK"))))).hasError)

        // 1. start authenticating
        // 2. server immediately confirms
        #expect(
            !stateMachine.sendCommand(
                .tagged(.init(tag: "A2", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
            ).hasError
        )
        #expect(
            !stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: .ok(.init(code: nil, text: "OK"))))).hasError
        )

        // state machine should have reset, so we can send a normal command again
        #expect(!stateMachine.sendCommand(.tagged(.init(tag: "A3", command: .noop))).hasError)
    }

    @Test("authentication workflow untagged")
    func authenticationWorkflowUntagged() {
        var stateMachine = makeStateMachine()
        // set up the state machine to authenticate
        #expect(
            !stateMachine.sendCommand(
                .tagged(.init(tag: "A1", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
            ).hasError
        )

        // machine is authenticating, so sending an untagged response should be ignored
        #expect(!stateMachine.receiveResponse(.untagged(.enableData([.metadata]))).hasError)
    }

    @Test("authentication workflow unexpected response")
    func authenticationWorkflowUnexpectedResponse() {
        var stateMachine = makeStateMachine()
        // set up the state machine to authenticate
        #expect(
            !stateMachine.sendCommand(
                .tagged(.init(tag: "A1", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
            ).hasError
        )

        // machine is authenticating, so sending idle started should throw
        #expect(
            stateMachine.receiveResponse(.idleStarted).fault?.error
                is UnexpectedResponse
        )
    }

    @Test("sending a continuation response while expecting a normal response throws instead of crashing")
    func sendingContinuationResponseWhileExpectingNormalResponseThrows() {
        // A spurious `.continuationResponse` (e.g. one forwarded after being misparsed from
        // untrusted bytes) must not crash the process. A fresh state machine is in
        // `.expectingNormalResponse`, where this command is invalid.
        var stateMachine = makeStateMachine()
        #expect(
            stateMachine.sendCommand(.continuationResponse("spurious")).rejection
                is InvalidCommandForState
        )
    }

    @Test("sending idleDone while expecting a normal response throws instead of crashing")
    func sendingIdleDoneWhileExpectingNormalResponseThrows() {
        // Likewise, an out-of-context `.idleDone` must throw rather than hit a precondition.
        var stateMachine = makeStateMachine()
        #expect(
            stateMachine.sendCommand(.idleDone).rejection
                is InvalidCommandForState
        )
    }
}

// MARK: - Append

/// Expects `effects` to write `expected`, and do nothing else.
private func expectOutgoingChunk(
    _ expected: OutgoingChunk<Int>,
    _ effects: Effects,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    #expect(effects == Effects(writes: [expected]), sourceLocation: sourceLocation)
}

extension ClientStateMachineTests {
    @Test("append workflow normal")
    func appendWorkflowNormal() {
        var stateMachine = makeStateMachine()
        // start the append command
        expectOutgoingChunk(
            .init(bytes: "A1 APPEND \"INBOX\"", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
        )

        // append a message
        expectOutgoingChunk(
            .init(bytes: " {10}\r\n", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 10))))
            )
        )
        #expect(stateMachine.receiveContinuationRequest(.data("ready2")) == Effects(forward: .continuationRequest))
        expectOutgoingChunk(
            .init(bytes: "01234", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.messageBytes("01234")))
        )
        expectOutgoingChunk(
            .init(bytes: "56789", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.messageBytes("56789")))
        )
        expectOutgoingChunk(
            .init(bytes: "", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.endMessage))
        )

        // catenate some urls and a message
        expectOutgoingChunk(
            .init(bytes: " CATENATE (", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.beginCatenate(options: .init())))
        )
        expectOutgoingChunk(
            .init(bytes: "URL \"url1\"", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.catenateURL("url1")))
        )
        expectOutgoingChunk(
            .init(bytes: " URL \"url2\"", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.catenateURL("url2")))
        )
        expectOutgoingChunk(
            .init(bytes: " TEXT {10}\r\n", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.catenateData(.begin(size: 10))))
        )
        #expect(!stateMachine.receiveContinuationRequest(.data("ready2")).hasError)
        expectOutgoingChunk(
            .init(bytes: "01234", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.catenateData(.bytes("01234"))))
        )
        expectOutgoingChunk(
            .init(bytes: "56789", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.catenateData(.bytes("56789"))))
        )
        expectOutgoingChunk(
            .init(bytes: "", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.catenateData(.end)))
        )
        expectOutgoingChunk(
            .init(bytes: ")", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.endCatenate))
        )

        // show that we can finish the append command, and then send another different command
        expectOutgoingChunk(
            .init(bytes: "\r\n", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.finish))
        )
        #expect(
            !stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(code: nil, text: "OK"))))).hasError
        )
        expectOutgoingChunk(
            .init(bytes: "A2 NOOP\r\n", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)))
        )
    }

    @Test("append workflow receiving untagged responses")
    func appendWorkflowReceivingUntaggedResponses() {
        var stateMachine = makeStateMachine()
        // start the append command
        expectOutgoingChunk(
            .init(bytes: "A1 APPEND \"INBOX\"", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
        )

        // append a message
        expectOutgoingChunk(
            .init(bytes: " {10}\r\n", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 10))))
            )
        )
        #expect(stateMachine.receiveContinuationRequest(.data("ready2")) == Effects(forward: .continuationRequest))
        expectOutgoingChunk(
            .init(bytes: "0123456789", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.messageBytes("0123456789")))
        )
        expectOutgoingChunk(
            .init(bytes: "", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.endMessage))
        )

        // Send an untagged EXISTS:
        _ = stateMachine.receiveResponse(.untagged(.mailboxData(.exists(5_732))))

        // Finish the append command, and then send another different command
        expectOutgoingChunk(
            .init(bytes: "\r\n", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.append(.finish))
        )

        // Send an untagged RECENT:
        _ = stateMachine.receiveResponse(.untagged(.mailboxData(.recent(0))))

        #expect(
            !stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(code: nil, text: "OK"))))).hasError
        )
        expectOutgoingChunk(
            .init(bytes: "A2 NOOP\r\n", promise: nil, shouldSucceedPromise: true),
            stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)))
        )
    }

    @Test("append preloading")
    func appendPreloading() {
        var stateMachine = makeStateMachine()
        #expect(
            stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
                == Effects(writes: [.init(bytes: "A1 APPEND \"INBOX\"", promise: nil, shouldSucceedPromise: true)])
        )

        #expect(
            stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .none, data: .init(byteCount: 5))))
            ) == Effects(writes: [.init(bytes: " {5}\r\n", promise: nil, shouldSucceedPromise: true)])
        )

        // We'll now enqueue a lot of CommandStreamPart that can't be sent onto the wire, yet,
        // because we're still waiting for the Continuation Request from the server:
        #expect(stateMachine.sendCommand(.append(.messageBytes("0"))).isEmpty)
        #expect(stateMachine.sendCommand(.append(.messageBytes("1"))).isEmpty)
        #expect(stateMachine.sendCommand(.append(.messageBytes("2"))).isEmpty)
        #expect(stateMachine.sendCommand(.append(.messageBytes("3"))).isEmpty)
        #expect(stateMachine.sendCommand(.append(.messageBytes("4"))).isEmpty)
        #expect(stateMachine.sendCommand(.append(.endMessage)).isEmpty)
        #expect(stateMachine.sendCommand(.append(.finish)).isEmpty)
        #expect(stateMachine.flush().isEmpty)

        // Now the Continuation Request comes in:
        // We should send the pending chunks at this point:
        #expect(
            stateMachine.receiveContinuationRequest(.data("OK"))
                == Effects(
                    writes: [
                        .init(bytes: "0", promise: nil, shouldSucceedPromise: true),
                        .init(bytes: "1", promise: nil, shouldSucceedPromise: true),
                        .init(bytes: "2", promise: nil, shouldSucceedPromise: true),
                        .init(bytes: "3", promise: nil, shouldSucceedPromise: true),
                        .init(bytes: "4", promise: nil, shouldSucceedPromise: true),
                        .init(bytes: "", promise: nil, shouldSucceedPromise: true),
                        .init(bytes: "\r\n", promise: nil, shouldSucceedPromise: true),
                    ],
                    forward: .continuationRequest
                )
        )

        // Complete the APPEND command:
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: ""))))).hasError)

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
        #expect(
            stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
                == Effects(writes: [.init(bytes: "A1 APPEND \"INBOX\"", promise: nil, shouldSucceedPromise: true)])
        )

        #expect(
            stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .none, data: .init(byteCount: 6))))
            ) == Effects(writes: [.init(bytes: " {6}\r\n", promise: nil, shouldSucceedPromise: true)])
        )

        // At this point, we're waiting for a Continuation Request from the server.
        // But we may end up getting an untagged response first.
        // ```
        // C: A003 APPEND saved-messages (\Seen) {5}
        // S: * 3 EXPUNGE
        // S: + Ready for literal data
        // C: foobar
        // ```

        #expect(!stateMachine.receiveResponse(.untagged(.messageData(.expunge(3)))).hasError)
        #expect(
            stateMachine.receiveContinuationRequest(.data("Ready for literal data"))
                == Effects(forward: .continuationRequest)
        )

        #expect(
            stateMachine.sendCommand(.append(.messageBytes("foobar")))
                == Effects(writes: [.init(bytes: "foobar", promise: nil, shouldSucceedPromise: true)])
        )

        #expect(
            stateMachine.sendCommand(.append(.endMessage))
                == Effects(writes: [.init(bytes: "", promise: nil, shouldSucceedPromise: true)])
        )

        #expect(
            stateMachine.sendCommand(.append(.finish))
                == Effects(writes: [.init(bytes: "\r\n", promise: nil, shouldSucceedPromise: true)])
        )

        // Complete the APPEND command:
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: ""))))).hasError)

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

        // Send a command that we can complete later:
        #expect(
            stateMachine.sendCommand(.tagged(.init(tag: "B2", command: .expunge))).writes.map(\.bytes)
                == ["B2 EXPUNGE\r\n"]
        )

        // Now send the APPEND:
        #expect(
            stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
                == Effects(writes: [.init(bytes: "A1 APPEND \"INBOX\"", promise: nil, shouldSucceedPromise: true)])
        )

        #expect(
            stateMachine.sendCommand(
                .append(.beginMessage(message: .init(options: .none, data: .init(byteCount: 6))))
            ) == Effects(writes: [.init(bytes: " {6}\r\n", promise: nil, shouldSucceedPromise: true)])
        )

        // At this point, we're waiting for a Continuation Request from the server.
        // But we may end up getting an untagged response first.
        // ```
        // C: A003 APPEND saved-messages (\Seen) {5}
        // S: B2 OK EXPUNGE completed
        // S: + Ready for literal data
        // C: foobar
        // ```

        #expect(
            !stateMachine.receiveResponse(
                .tagged(.init(tag: "B2", state: .ok(.init(text: "EXPUNGE completed"))))
            ).hasError
        )
        #expect(
            stateMachine.receiveContinuationRequest(.data("Ready for literal data"))
                == Effects(forward: .continuationRequest)
        )

        #expect(
            stateMachine.sendCommand(.append(.messageBytes("foobar")))
                == Effects(writes: [.init(bytes: "foobar", promise: nil, shouldSucceedPromise: true)])
        )

        #expect(
            stateMachine.sendCommand(.append(.endMessage))
                == Effects(writes: [.init(bytes: "", promise: nil, shouldSucceedPromise: true)])
        )

        #expect(
            stateMachine.sendCommand(.append(.finish))
                == Effects(writes: [.init(bytes: "\r\n", promise: nil, shouldSucceedPromise: true)])
        )

        // Complete the APPEND command:
        #expect(!stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .ok(.init(text: ""))))).hasError)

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
        #expect(
            stateMachine.receiveResponse(.authenticationChallenge("challenge")).fault?.error
                is UnexpectedResponse
        )
    }

    @Test("sending idle started when unexpected throws")
    func sendingIdleStartedWhenUnexpectedThrows() {
        var stateMachine = makeStateMachine()
        #expect(
            stateMachine.receiveResponse(.idleStarted).fault?.error
                is UnexpectedResponse
        )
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
// `InvalidCommandForState` instead of trapping: a proxy forwards parts from untrusted peers. #858: a
// rejected write is a client bug and fails the connection, whether `sendCommand` rejects the part or a
// continuation request, response or `flush()` releases it: every pending promise fails, and nothing more
// is sent.
extension ClientStateMachineTests {
    private static let ok = TaggedResponse.State.ok(.init(text: "OK"))
    private static let idleStarted = ContinuationRequest.responseText(.init(text: "idling"))

    /// Expects the connection failed: no state to send in, and a later write fails without a fault.
    private static func expectFailedConnection(
        _ stateMachine: inout TestStateMachine,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(stateMachine.state == .error, sourceLocation: sourceLocation)
        let later = 99
        #expect(
            stateMachine.sendCommand(.tagged(.init(tag: "Z1", command: .noop)), promise: later)
                == Effects(completions: [.fail(later, InvalidClientState())]),
            sourceLocation: sourceLocation
        )
    }

    @Test(
        "IDLE or AUTHENTICATE pipelined behind a running command throws",
        arguments: [
            Command.idleStart,
            .authenticate(mechanism: .gssAPI, initialResponse: nil),
        ]
    )
    func exclusiveCommandBehindRunningCommandThrows(command: Command) {
        var stateMachine = makeStateMachine()
        _ = stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop)))
        let part = CommandStreamPart.tagged(.init(tag: "A2", command: command))
        let rejected = 1
        #expect(
            stateMachine.sendCommand(part, promise: rejected)
                == Effects(
                    completions: [.fail(rejected, InvalidCommandForState(part))],
                    fault: .init(error: InvalidCommandForState(part))
                )
        )
        Self.expectFailedConnection(&stateMachine)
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
    func nonDoneDuringIdleThrows(part: CommandStreamPart) {
        var stateMachine = makeStateMachine()
        _ = stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart)))
        _ = stateMachine.receiveContinuationRequest(Self.idleStarted)
        #expect(stateMachine.sendCommand(part).rejection is InvalidCommandForState)
        Self.expectFailedConnection(&stateMachine)
    }

    @Test(
        "a command other than a challenge response while authenticating throws",
        arguments: [
            CommandStreamPart.tagged(.init(tag: "A2", command: .noop)),
            .append(.start(tag: "A2", appendingTo: .inbox)),
            .idleDone,
        ]
    )
    func nonChallengeResponseWhileAuthenticatingThrows(part: CommandStreamPart) {
        var stateMachine = makeStateMachine()
        _ = stateMachine.sendCommand(
            .tagged(.init(tag: "A1", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
        )
        _ = stateMachine.receiveContinuationRequest(.data("c1"))
        #expect(stateMachine.sendCommand(part).rejection is InvalidCommandForState)
        Self.expectFailedConnection(&stateMachine)
    }

    @Test("a challenge response before the server's challenge throws")
    func challengeResponseBeforeChallengeThrows() {
        var stateMachine = makeStateMachine()
        _ = stateMachine.sendCommand(
            .tagged(.init(tag: "A1", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
        )
        #expect(stateMachine.sendCommand(.continuationResponse("r1")).rejection is InvalidCommandForState)
        Self.expectFailedConnection(&stateMachine)
    }

    @Test("a second challenge response before the next challenge throws")
    func secondChallengeResponseBeforeChallengeThrows() {
        var stateMachine = makeStateMachine()
        _ = stateMachine.sendCommand(
            .tagged(.init(tag: "A1", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
        )
        _ = stateMachine.receiveContinuationRequest(.data("c1"))
        #expect(!stateMachine.sendCommand(.continuationResponse("r1")).hasError)
        // Answered once; a second response before the next challenge is out of context too.
        #expect(stateMachine.sendCommand(.continuationResponse("r2")).rejection is InvalidCommandForState)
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
    func invalidPartWhileAppendingThrows(part: CommandStreamPart) {
        var stateMachine = makeStateMachine()
        _ = stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
        #expect(stateMachine.sendCommand(part).rejection is InvalidCommandForState)
        Self.expectFailedConnection(&stateMachine)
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
    func invalidPartWhileStreamingMessageThrows(part: AppendCommand) {
        var stateMachine = makeStateMachine()
        _ = stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
        _ = stateMachine.sendCommand(
            .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 4))))
        )
        _ = stateMachine.receiveContinuationRequest(.data("ready"))
        #expect(stateMachine.sendCommand(.append(part)).rejection is InvalidCommandForState)
        Self.expectFailedConnection(&stateMachine)
    }

    @Test("an APPEND part after FINISH throws")
    func appendPartAfterFinishThrows() {
        var stateMachine = makeStateMachine()
        _ = stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)))
        _ = stateMachine.sendCommand(.append(.beginCatenate(options: .init())))
        _ = stateMachine.sendCommand(.append(.catenateURL("url1")))
        _ = stateMachine.sendCommand(.append(.endCatenate))
        _ = stateMachine.sendCommand(.append(.finish))
        #expect(stateMachine.sendCommand(.append(.finish)).rejection is InvalidCommandForState)
        // Input after the fault is dropped.
        #expect(stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: Self.ok))).isEmpty)
        Self.expectFailedConnection(&stateMachine)
    }

    // #858: a rejected write is a client bug and fails the connection; was "a rejected tag isn't running".
    @Test("a rejection fails the connection: the running command's response is dropped")
    func responseAfterRejectionIsDropped() {
        var stateMachine = makeStateMachine()
        _ = stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .noop)))
        #expect(
            stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .idleStart))).rejection
                is InvalidCommandForState
        )
        #expect(stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: Self.ok))).isEmpty)
        #expect(stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: Self.ok))).isEmpty)
        #expect(stateMachine.channelInactive().isEmpty)
    }

    // #858: a rejected write is a client bug and fails the connection; was "keeps the DONE tolerance".
    @Test("a part rejected after a rejected IDLE fails the connection")
    func rejectedPartAfterRejectedIdleFailsConnection() {
        var stateMachine = makeStateMachine()
        _ = stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart)))
        _ = stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "no")))))
        #expect(stateMachine.sendCommand(.continuationResponse("r1")).rejection is InvalidCommandForState)
        #expect(stateMachine.state == .error)
        #expect(
            stateMachine.sendCommand(.idleDone, promise: 1) == Effects(completions: [.fail(1, InvalidClientState())])
        )
    }

    // #858: a rejected write is a client bug and fails the connection, also when `+` releases it.
    @Test("a part queued behind IDLE and rejected when the confirmation releases it fails the connection")
    func queuedPartRejectedOnContinuationFailsConnection() {
        var stateMachine = makeStateMachine()
        let idle = 1
        let noop = 2
        let part = CommandStreamPart.tagged(.init(tag: "A2", command: .noop))
        _ = stateMachine.sendCommand(.tagged(.init(tag: "A1", command: .idleStart)), promise: idle)
        // Held: IDLE awaits its `+`.
        #expect(stateMachine.sendCommand(part, promise: noop).isEmpty)
        #expect(stateMachine.flush().isEmpty)

        // The `+` is valid, so it is forwarded; then the fault.
        let error = InvalidCommandForState(part)
        #expect(
            stateMachine.receiveContinuationRequest(Self.idleStarted)
                == Effects(completions: [.fail(noop, error)], forward: .idleStarted, fault: .init(error: error))
        )
        #expect(stateMachine.state == .error)
        #expect(stateMachine.channelInactive().isEmpty)
    }

    @Test("a rejection drops the chunks drained before it and fails their promises, incl. a literal's")
    func rejectionDropsDrainedChunks() {
        var stateMachine = makeStateMachine()
        let login = 1
        let noop = 2
        let idle = 3
        let queued = 4
        let idlePart = CommandStreamPart.tagged(.init(tag: "A3", command: .idleStart))
        _ = stateMachine.sendCommand(
            .tagged(.init(tag: "A1", command: .login(username: "å", password: "p"))),
            promise: login
        )
        _ = stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: noop)
        _ = stateMachine.sendCommand(idlePart, promise: idle)
        _ = stateMachine.flush()
        _ = stateMachine.sendCommand(.tagged(.init(tag: "A4", command: .noop)), promise: queued)

        // LOGIN's tail and NOOP are drained, then IDLE is rejected: none of it is written. Only IDLE's
        // promise gets the fault's error.
        let error = InvalidCommandForState(idlePart)
        let bystander = InvalidClientState()
        #expect(
            stateMachine.receiveContinuationRequest(.data("ok"))
                == Effects(
                    completions: [
                        .fail(login, bystander), .fail(noop, bystander), .fail(idle, error), .fail(queued, bystander),
                    ],
                    forward: .continuationRequest,
                    fault: .init(error: error)
                )
        )
        Self.expectFailedConnection(&stateMachine)
    }

    @Test("a rejection on write fails the pending literal, its queue and the part")
    func rejectionOnWriteFailsEverything() {
        var stateMachine = makeStateMachine()
        let login = 1
        let queued = 2
        let duplicate = 3
        _ = stateMachine.sendCommand(
            .tagged(.init(tag: "A1", command: .login(username: "å", password: "p"))),
            promise: login
        )
        _ = stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: queued)

        let error = DuplicateCommandTag(tag: "A2")
        let bystander = InvalidClientState()
        #expect(
            stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: duplicate)
                == Effects(
                    completions: [.fail(duplicate, error), .fail(login, bystander), .fail(queued, bystander)],
                    fault: .init(error: error, orphanedPromise: login)
                )
        )
        Self.expectFailedConnection(&stateMachine)
    }

    @Test("a server fault fails the pending literal, with the fault, and every queued part at once")
    func serverFaultFailsQueue() {
        var stateMachine = makeStateMachine()
        let login = 1
        let queued = 2
        _ = stateMachine.sendCommand(
            .tagged(.init(tag: "A1", command: .login(username: "å", password: "p"))),
            promise: login
        )
        _ = stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: queued)

        let error = UnexpectedResponse(kind: .commandCompletionWithUnknownTag(tag: "A9"))
        #expect(
            stateMachine.receiveResponse(.tagged(.init(tag: "A9", state: Self.ok)))
                == Effects(
                    completions: [.fail(login, error), .fail(queued, InvalidClientState())],
                    fault: .init(error: error, orphanedPromise: login)
                )
        )
        #expect(stateMachine.channelInactive().isEmpty)
    }

    @Test("failConnection fails every pending promise, once, without a fault or its payload")
    func failConnectionFailsEverything() {
        var stateMachine = makeStateMachine()
        let login = 1
        let queued = 2
        _ = stateMachine.sendCommand(
            .tagged(.init(tag: "A1", command: .login(username: "å", password: "p"))),
            promise: login
        )
        _ = stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: queued)

        let error = UnexpectedChunk()
        #expect(
            stateMachine.failConnection(error)
                == Effects(completions: [.fail(login, InvalidClientState()), .fail(queued, InvalidClientState())])
        )
        #expect(stateMachine.failConnection(error).isEmpty)
        #expect(stateMachine.channelInactive().isEmpty)
        Self.expectFailedConnection(&stateMachine)
    }

    /// `.expectingLiteralContinuationRequest` for `A1 LOGIN {2}`, but with `A1` not running.
    private static func literalWithoutRunningCommand() -> TestStateMachine.State {
        var other = makeStateMachine()
        _ = other.sendCommand(.tagged(.init(tag: "A1", command: .login(username: "å", password: "p"))))
        return other.state
    }

    // Unreachable through the handler: the literal's own running tag keeps IDLE and AUTHENTICATE from
    // pipelining behind it. Injects a literal whose command isn't running, so the `+` releases them.
    @Test("a literal's `+` that releases IDLE keeps the IDLE's state")
    func continuationReleasingIdle() {
        var stateMachine = makeStateMachine()
        stateMachine.state = Self.literalWithoutRunningCommand()
        #expect(stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .idleStart))).isEmpty)
        #expect(stateMachine.flush().isEmpty)

        _ = stateMachine.receiveContinuationRequest(.data("ok"))
        guard case .idle = stateMachine.state else {
            Issue.record("Should be idling, not \(stateMachine.state)")
            return
        }
        #expect(stateMachine.receiveContinuationRequest(Self.idleStarted) == Effects(forward: .idleStarted))
        #expect(stateMachine.sendCommand(.idleDone).writes.count == 1)
        #expect(stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: Self.ok))) == Effects(forward: .response))
        #expect(stateMachine.state == .expectingNormalResponse)
    }

    @Test("a literal's `+` that releases AUTHENTICATE keeps the AUTHENTICATE's state")
    func continuationReleasingAuthenticate() {
        var stateMachine = makeStateMachine()
        stateMachine.state = Self.literalWithoutRunningCommand()
        let authenticate = Command.authenticate(mechanism: .gssAPI, initialResponse: nil)
        #expect(stateMachine.sendCommand(.tagged(.init(tag: "A2", command: authenticate))).isEmpty)
        #expect(stateMachine.flush().isEmpty)

        _ = stateMachine.receiveContinuationRequest(.data("ok"))
        guard case .authenticating = stateMachine.state else {
            Issue.record("Should be authenticating, not \(stateMachine.state)")
            return
        }
        #expect(stateMachine.receiveContinuationRequest(.data("c1")) == Effects(forward: .authenticationChallenge))
        #expect(stateMachine.sendCommand(.continuationResponse("r1")).writes.count == 1)
        #expect(stateMachine.receiveResponse(.tagged(.init(tag: "A2", state: Self.ok))) == Effects(forward: .response))
        #expect(stateMachine.state == .expectingNormalResponse)
    }

    /// The parser never produces `Response.fatal`, so this drives the state machine directly.
    @Test("a fatal response is forwarded and fails every pending promise, without a fault")
    func fatalTearsDown() {
        let login = 1
        let queued = 2
        var stateMachine = makeStateMachine()
        _ = stateMachine.sendCommand(
            .tagged(.init(tag: "A1", command: .login(username: "å", password: "p"))),
            promise: login
        )
        _ = stateMachine.sendCommand(.tagged(.init(tag: "A2", command: .noop)), promise: queued)

        #expect(
            stateMachine.receiveResponse(.fatal(.init(text: "Autologout")))
                == Effects(
                    completions: [.fail(login, InvalidClientState()), .fail(queued, InvalidClientState())],
                    forward: .response
                )
        )
        #expect(stateMachine.channelInactive().isEmpty)
        #expect(stateMachine.state == .error)
    }

    /// A state to receive `.fatal` in, and the tokens still pending there.
    enum FatalSetup: CaseIterable, CustomStringConvertible {
        case idleWaitingForConfirmation
        case idling
        case idleRejected
        case authenticating
        case appendingMessageLiteral
        case appendingMailboxLiteral

        var description: String { "\(self.expectedState)" }

        var expectedState: String {
            switch self {
            case .idleWaitingForConfirmation, .idling: "idle"
            case .idleRejected: "idleRejected"
            case .authenticating: "authenticating"
            case .appendingMessageLiteral: "appending"
            case .appendingMailboxLiteral: "appendingLiteral"
            }
        }

        /// Drives `stateMachine` here; returns the pending tokens, in the order a teardown fails them.
        func apply(to stateMachine: inout TestStateMachine) -> [Int] {
            let idle = CommandStreamPart.tagged(.init(tag: "A1", command: .idleStart))
            switch self {
            case .idleWaitingForConfirmation:
                _ = stateMachine.sendCommand(idle, promise: 1)
                _ = stateMachine.sendCommand(.idleDone, promise: 2)
                return [2]
            case .idling:
                _ = stateMachine.sendCommand(idle, promise: 1)
                _ = stateMachine.receiveContinuationRequest(ClientStateMachineTests.idleStarted)
                return []
            case .idleRejected:
                _ = stateMachine.sendCommand(idle, promise: 1)
                _ = stateMachine.receiveResponse(.tagged(.init(tag: "A1", state: .no(.init(text: "no")))))
                return []
            case .authenticating:
                let authenticate = Command.authenticate(mechanism: .gssAPI, initialResponse: nil)
                _ = stateMachine.sendCommand(.tagged(.init(tag: "A1", command: authenticate)), promise: 1)
                return []
            case .appendingMessageLiteral:
                _ = stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .inbox)), promise: 1)
                let message = AppendMessage(options: .init(), data: .init(byteCount: 3))
                _ = stateMachine.sendCommand(.append(.beginMessage(message: message)), promise: 2)
                _ = stateMachine.sendCommand(.append(.messageBytes("abc")), promise: 3)
                return [3]
            case .appendingMailboxLiteral:
                _ = stateMachine.sendCommand(.append(.start(tag: "A1", appendingTo: .init("å"))), promise: 1)
                let message = AppendMessage(options: .init(), data: .init(byteCount: 3))
                _ = stateMachine.sendCommand(.append(.beginMessage(message: message)), promise: 2)
                return [1, 2]
            }
        }
    }

    /// The parser never produces `Response.fatal`, so this drives the state machine directly.
    @Test(
        "a fatal response in any state is forwarded and fails what's pending, without a fault",
        arguments: FatalSetup.allCases
    )
    func fatalTearsDownInEveryState(setup: FatalSetup) {
        var stateMachine = makeStateMachine()
        let pending = setup.apply(to: &stateMachine)
        let state = String(describing: stateMachine.state)
        #expect(state == setup.expectedState || state.hasPrefix(setup.expectedState + "("))
        #expect(
            stateMachine.receiveResponse(.fatal(.init(text: "Autologout")))
                == Effects(completions: pending.map { .fail($0, InvalidClientState()) }, forward: .response)
        )
        #expect(stateMachine.state == .error)
        #expect(stateMachine.channelInactive().isEmpty)
    }
}

// MARK: - Test helpers

extension ClientStateMachineTests {
    @Test("errors compare by == when Equatable, not by their redacted description")
    func sameErrorUsesEquality() {
        let done = InvalidCommandForState(.idleDone)
        #expect(sameError(done, InvalidCommandForState(.idleDone)))
        #expect(!sameError(done, InvalidCommandForState(.continuationResponse("a"))))
        #expect(
            !sameError(
                InvalidCommandForState(.continuationResponse("a")),
                InvalidCommandForState(.continuationResponse("b"))
            )
        )
        #expect(sameError(InvalidClientState(), InvalidClientState()))
        #expect(!sameError(InvalidClientState(), UnexpectedAppendCommand()))
        #expect(!sameError(done, nil))
    }
}

extension ClientStateMachineTests {
    @Test("InvalidClientState is Hashable and describes itself")
    func invalidClientStateConformances() {
        let error: any Hashable & CustomStringConvertible = InvalidClientState()
        #expect(error.hashValue == InvalidClientState().hashValue)
        #expect(error.description == "The connection failed.")
    }
}
