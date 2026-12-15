//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2026 Apple Inc. and the SwiftNIO project authors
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
@testable import NIOIMAPCore
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Every write promise completes exactly once, and with the right outcome (#858).
//
// One failure class: any fault fails the connection. A rejected write is a client bug (#858: a rejected
// write is a client bug and fails the connection), a server protocol violation or parse error the
// server's. Every pending promise fails at once, which is fired once; writes collected but not yet
// emitted are dropped. Only the rejected part, or the literal the server rejected, fails with the fault;
// the others fail with `InvalidClientState`, so that the fault's payload — credentials, server bytes —
// doesn't spread. Later input is dropped; later writes fail with `InvalidClientState`
// without firing anything.
//
// Each test ends with `flush()` + `close()`: `EmbeddedChannel` does not fail pending promises on a bare
// `fireChannelInactive`. `EmbeddedChannel` keeps only the first `errorCaught`, so reads that fire one
// are wrapped in `#expect(throws:)`.
@Suite("IMAPClientHandler promises")
struct IMAPClientHandlerPromiseTests {
    /// `A1 LOGIN {2}\r\n` waits for `+` before `å "hey"\r\n`.
    private static func login(_ tag: Command.Tag) -> CommandStreamPart {
        .tagged(.init(tag: tag, command: .login(username: "å", password: "hey")))
    }

    /// `A1 LOGIN "user" "secret"`: one chunk, no literal.
    private static let secretLogin: CommandStreamPart = .tagged(
        .init(tag: "A1", command: .login(username: "user", password: "secret"))
    )

    private static let loginHead = "A1 LOGIN {2}\r\n"
    private static let loginTail = "å \"hey\"\r\n"

    // #858: a rejected write is a client bug and fails the connection.
    @Test("L1: a queued DONE that is invalid after `+` fails the connection; the literal's tail is dropped")
    func l1InvalidQueuedPartAfterContinuation() {
        let session = Session()
        let a1 = session.write(Self.login("A1"))
        session.expectWire([Self.loginHead])
        let done = session.write(.idleDone)
        session.expectWire([])

        session.read("+ ok\r\n", failingWith: InvalidCommandForState.self)
        session.expectWire([])
        session.expectFailed(a1, with: InvalidClientState.self)
        session.expectRejected(done, part: .idleDone)

        session.read("A1 OK done\r\n")
        session.expectForwarded([])
        session.finish([a1, done])
    }

    @Test("L2: an unknown tag while a literal is pending fails the literal's promise")
    func l2UnknownTagWhileLiteralPending() {
        let session = Session()
        let a1 = session.write(Self.login("A1"))
        session.expectWire([Self.loginHead])

        let fault = UnexpectedResponse.Kind.commandCompletionWithUnknownTag(tag: "A9")
        session.read("A9 OK x\r\n", faultingWith: fault)
        session.expectForwarded([])
        session.expectFailed(a1, fault: fault)

        // The connection is dead: later writes fail, without firing another error.
        let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)))
        session.expectFailed(a2, with: InvalidClientState.self)
        session.expectWire([])
        session.finish([a1, a2])
    }

    @Test("L2: an unknown tag while APPEND's mailbox literal is pending fails the part's promise")
    func l2UnknownTagWhileAppendLiteralPending() {
        let session = Session()
        let start = session.write(.append(.start(tag: "A1", appendingTo: .init("å"))))
        session.expectWire(["A1 APPEND {2}\r\n"])

        let fault = UnexpectedResponse.Kind.commandCompletionWithUnknownTag(tag: "A9")
        session.read("A9 OK x\r\n", faultingWith: fault)
        session.expectForwarded([])
        session.expectFailed(start, fault: fault)
        session.finish([start])
    }

    @Test("a fault attaches the failed literal's promise to the fired `UnexpectedResponse` only")
    func faultAttachesLiteralPromise() {
        let session = Session()
        let start = session.write(.append(.start(tag: "A1", appendingTo: .init("å"))))
        session.expectWire(["A1 APPEND {2}\r\n"])

        let fired = session.read("A9 OK x\r\n", failingWith: UnexpectedResponse.self)
        #expect(fired?.activePromise?.futureResult === start)
        // On the promise's own failure it would make a cycle: future → error → promise → future.
        let error = session.expectFailed(start, with: UnexpectedResponse.self)
        #expect(error?.kind == .commandCompletionWithUnknownTag(tag: "A9"))
        #expect(error?.activePromise == nil)
        session.finish([start])
    }

    @Test("a faulted literal's future is released: its error doesn't hold its promise")
    func faultedPromiseIsReleased() {
        weak var faulted: EventLoopFuture<Void>?
        do {
            let session = Session()
            let start = session.write(.append(.start(tag: "A1", appendingTo: .init("å"))))
            faulted = start
            session.expectWire(["A1 APPEND {2}\r\n"])
            session.read("A9 OK x\r\n", faultingWith: .commandCompletionWithUnknownTag(tag: "A9"))
            session.finish([start])
        }
        #expect(faulted == nil)
    }

    // #858: a rejected write is a client bug and fails the connection.
    @Test("L3/F2: an unflushed part left behind by `+` is drained by the next write, in order")
    func l3UnflushedPartBeforeNextWrite() {
        let session = Session()
        let a1 = session.write(Self.login("A1"))
        session.expectWire([Self.loginHead])
        let done = session.write(.idleDone, .noFlush)

        // DONE isn't flushed, so `+` leaves it queued.
        session.read("+ ok\r\n")
        session.expectWire([Self.loginTail])
        session.expectSucceeded(a1)
        session.expectPending(done)

        // The next write drains everything written so far: DONE is rejected, failing A3 with it.
        let a3 = session.write(.tagged(.init(tag: "A3", command: .noop)))
        session.expectCaught(InvalidCommandForState.self)
        session.expectRejected(done, part: .idleDone)
        session.expectFailed(a3, with: InvalidClientState.self)
        session.expectWire([])
        session.finish([a1, done, a3])
    }

    @Test("L5: an unflushed part behind a continuation goes out on flush")
    func l5UnflushedPartBehindContinuation() {
        let session = Session()
        let a1 = session.write(Self.login("A1"))
        let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)), .noFlush)
        session.expectWire([Self.loginHead])

        session.read("+ ok\r\n")
        session.expectWire([Self.loginTail])
        session.expectSucceeded(a1)
        session.expectPending(a2)

        session.flush()
        session.expectWire(["A2 NOOP\r\n"])
        session.expectSucceeded(a2)
        session.finish([a1, a2])
    }

    // Flips when graceful RFC 3501 §7.5 literal rejection lands.
    @Test("L6a: a tagged NO instead of `+` fails the literal and what is queued behind it")
    func l6aLiteralRejectedWithQueuedPart() {
        let session = Session()
        let a1 = session.write(Self.login("A1"))
        let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)))
        session.expectWire([Self.loginHead])

        let fault = UnexpectedResponse.Kind.taggedWhileExpectingContinuationRequest
        session.read("A1 NO rejected\r\n", faultingWith: fault)
        session.expectForwarded([])
        session.expectFailed(a1, fault: fault)
        session.expectFailed(a2, with: InvalidClientState.self)
        session.finish([a1, a2])
    }

    // Flips when graceful RFC 3501 §7.5 literal rejection lands.
    @Test("L6b: a tagged NO instead of `+` while another command runs fails the literal; later input is dropped")
    func l6bLiteralRejectedWhileOtherCommandRuns() {
        let session = Session()
        let a0 = session.write(.tagged(.init(tag: "A0", command: .noop)))
        let a1 = session.write(Self.login("A1"))
        let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)))
        session.expectWire(["A0 NOOP\r\n", Self.loginHead])
        session.expectSucceeded(a0)

        let fault = UnexpectedResponse.Kind.taggedWhileExpectingContinuationRequest
        session.read("A1 NO rejected\r\n", faultingWith: fault)
        session.expectFailed(a1, fault: fault)
        session.expectFailed(a2, with: InvalidClientState.self)

        // After a fault, input is dropped unparsed: neither forwarded nor a second error.
        session.read("A0 OK done\r\n")
        session.read(")(\r\n")
        session.expectForwarded([])
        session.finish([a0, a1, a2])
    }

    // Flips when graceful RFC 3501 §7.5 literal rejection lands.
    @Test("L6c: APPEND's message literal answered with a tagged NO fails the queued parts at once")
    func l6cAppendLiteralRejected() {
        let session = Session()
        let start = session.write(.append(.start(tag: "A1", appendingTo: .inbox)))
        let begin = session.write(
            .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 3))))
        )
        let bytes = session.write(.append(.messageBytes("abc")))
        let end = session.write(.append(.endMessage))
        let finish = session.write(.append(.finish))
        session.expectWire(["A1 APPEND \"INBOX\"", " {3}\r\n"])
        session.expectSucceeded(start)
        session.expectSucceeded(begin)

        let fault = UnexpectedResponse.Kind.appendNotWaitingForTaggedResponse
        session.read("A1 NO [OVERQUOTA] too big\r\n", faultingWith: fault)
        session.expectForwarded([])
        for queued in [bytes, end, finish] {
            session.expectFailed(queued, with: InvalidClientState.self)
        }
        session.finish([start, begin, bytes, end, finish])
    }

    @Test("a literal's `+` that releases an APPEND keeps the APPEND's state")
    func continuationReleasingAppend() {
        let session = Session()
        let a1 = session.write(Self.login("A1"))
        let start = session.write(.append(.start(tag: "A2", appendingTo: .inbox)))
        let begin = session.write(
            .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 3))))
        )
        let bytes = session.write(.append(.messageBytes("abc")))
        let end = session.write(.append(.endMessage))
        let finish = session.write(.append(.finish))
        session.expectWire([Self.loginHead])

        // LOGIN's `+` releases the APPEND up to its message literal.
        session.read("+ ok\r\n")
        session.expectWire([Self.loginTail, "A2 APPEND \"INBOX\"", " {3}\r\n"])
        for released in [a1, start, begin] {
            session.expectSucceeded(released)
        }
        for held in [bytes, end, finish] {
            session.expectPending(held)
        }

        // The message's `+` releases the rest of the APPEND.
        session.read("+ ok\r\n")
        session.expectWire(["abc", "", "\r\n"])
        for released in [bytes, end, finish] {
            session.expectSucceeded(released)
        }

        session.read("A1 OK done\r\nA2 OK done\r\n")
        session.expectForwarded([.ok("A1"), .ok("A2")])

        let a3 = session.write(.tagged(.init(tag: "A3", command: .noop)))
        session.expectWire(["A3 NOOP\r\n"])
        session.expectSucceeded(a3)
        session.finish([a1, start, begin, bytes, end, finish, a3])
    }

    // #858: a rejected write is a client bug and fails the connection.
    @Test("L7: rejected IDLE absorbs the first held DONE; the second fails the connection after the NO")
    func l7RejectedIdleWithTwoHeldDones() {
        let session = Session()
        let a1 = session.write(.tagged(.init(tag: "A1", command: .idleStart)))
        session.expectWire(["A1 IDLE\r\n"])
        let done1 = session.write(.idleDone)
        let done2 = session.write(.idleDone)
        session.expectWire([])

        // The NO is valid, so it is forwarded before the fault.
        session.read("A1 NO no idle\r\n", failingWith: InvalidCommandForState.self)
        session.expectForwarded([.no("A1", "no idle")])
        session.expectSucceeded(done1)
        session.expectRejected(done2, part: .idleDone)
        session.expectWire([])

        let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)))
        session.expectFailed(a2, with: InvalidClientState.self)
        session.expectWire([])
        session.finish([a1, done1, done2, a2])
    }

    // #858: a rejected write is a client bug and fails the connection.
    @Test("F1: a part rejected while draining after `+` drops and fails what was drained before it")
    func f1RejectionDropsEarlierChunks() {
        let session = Session()
        let a0 = session.write(Self.login("A0"))
        let a1 = session.write(.tagged(.init(tag: "A1", command: .noop)))
        let idle: CommandStreamPart = .tagged(.init(tag: "A2", command: .idleStart))
        let a2 = session.write(idle)
        session.expectWire(["A0 LOGIN {2}\r\n"])

        // IDLE can't be pipelined behind A0 and A1.
        session.read("+ ok\r\n", failingWith: InvalidCommandForState.self)
        session.expectWire([])
        session.expectRejected(a2, part: idle)
        for failed in [a0, a1] {
            session.expectFailed(failed, with: InvalidClientState.self)
        }

        session.read("A0 OK done\r\nA1 OK done\r\n")
        session.expectForwarded([])
        session.finish([a0, a1, a2])
    }

    // #858: a rejected write is a client bug and fails the connection.
    @Test("a duplicate tag fails the connection; the original command's OK is dropped")
    func duplicateTagFailsConnection() {
        let session = Session()
        let a1 = session.write(.tagged(.init(tag: "A1", command: .noop)))
        session.expectWire(["A1 NOOP\r\n"])

        let duplicate = session.write(.tagged(.init(tag: "A1", command: .noop)))
        session.expectCaught(DuplicateCommandTag.self)
        session.expectFailed(duplicate, with: DuplicateCommandTag.self)
        session.expectWire([])

        session.read("A1 OK done\r\n")
        session.expectForwarded([])
        session.finish([a1, duplicate])
    }

    // #858: a rejected write is a client bug and fails the connection.
    @Test("rejected IDLE: an unflushed NOOP written before DONE ends the DONE tolerance")
    func unflushedCommandEndsDoneToleranceByWriteOrder() {
        let session = Session()
        let a1 = session.write(.tagged(.init(tag: "A1", command: .idleStart)))
        session.expectWire(["A1 IDLE\r\n"])
        let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)), .noFlush)

        session.read("A1 NO no idle\r\n")
        session.expectForwarded([.no("A1", "no idle")])
        session.expectWire([])
        session.expectPending(a2)

        // Write order is IDLE, NOOP, DONE. NOOP is the first command after the rejection, so it ends
        // the tolerance for the rejected IDLE's DONE: DONE is out of context and fails the connection,
        // and NOOP, drained with it, is dropped. Absorbing DONE because it was flushed first would
        // reorder it before NOOP.
        let done = session.write(.idleDone)
        session.expectCaught(InvalidCommandForState.self)
        session.expectRejected(done, part: .idleDone)
        session.expectFailed(a2, with: InvalidClientState.self)
        session.expectWire([])
        session.finish([a1, a2, done])
    }

    // #858: a rejected write is a client bug and fails the connection.
    @Test("a rejection while draining fails every pending write and the connection")
    func rejectionWhileDrainingKillsConnection() {
        let session = Session()
        let a1 = session.write(Self.login("A1"))
        let idle: CommandStreamPart = .tagged(.init(tag: "A2", command: .idleStart))
        let a2 = session.write(idle)
        let a3 = session.write(.tagged(.init(tag: "A3", command: .noop)))
        session.expectWire([Self.loginHead])

        session.read("+ ok\r\n", failingWith: InvalidCommandForState.self)
        session.expectWire([])
        session.expectRejected(a2, part: idle)
        for failed in [a1, a3] {
            session.expectFailed(failed, with: InvalidClientState.self)
        }

        session.read("A1 OK done\r\n")
        session.expectForwarded([])

        let retry = session.write(idle)
        session.expectFailed(retry, with: InvalidClientState.self)
        session.expectWire([])
        session.finish([a1, a2, a3, retry])
    }

    @Test("rejected IDLE: a DONE written before a NOOP is absorbed in write order, even unflushed")
    func doneBeforeCommandIsAbsorbedByWriteOrder() {
        let session = Session()
        let a1 = session.write(.tagged(.init(tag: "A1", command: .idleStart)))
        session.expectWire(["A1 IDLE\r\n"])
        let done = session.write(.idleDone, .noFlush)
        let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)), .noFlush)

        // DONE heads the queue: absorbing it writes nothing, so it needn't wait for the flush. NOOP must.
        session.read("A1 NO no idle\r\n")
        session.expectForwarded([.no("A1", "no idle")])
        session.expectSucceeded(done)
        session.expectPending(a2)
        session.expectWire([])

        session.flush()
        session.expectWire(["A2 NOOP\r\n"])
        session.expectSucceeded(a2)
        session.finish([a1, done, a2])
    }

    @Test("a parse error fails every pending write; later writes fail without another error")
    func parseErrorTearsDown() {
        let session = Session()
        let a1 = session.write(Self.login("A1"))
        let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)))
        session.expectWire([Self.loginHead])

        // The fired error carries the server's bytes; the writes' errors don't.
        let parseError = session.read("* SECRET)(\r\n", failingWith: IMAPDecoderError.self)
        #expect(Self.reveals(parseError, "SECRET"))
        for failed in [a1, a2] {
            session.expectFailed(failed, with: InvalidClientState.self)
            #expect(!Self.reveals(session.error(of: failed), "SECRET"))
        }

        let a3 = session.write(.tagged(.init(tag: "A3", command: .noop)))
        session.expectFailed(a3, with: InvalidClientState.self)
        session.expectWire([])
        session.finish([a1, a2, a3])
    }

    @Test("a write rejected from a read's callback stops decoding that read")
    func reentrantRejectionStopsDecoding() {
        let session = Session()
        let errors = ErrorRecorder()
        #expect(throws: Never.self) {
            try session.channel.pipeline.syncOperations.addHandler(
                WriteOnResponse(trigger: .ok("A1"), part: .idleDone)
            )
            try session.channel.pipeline.syncOperations.addHandler(errors)
        }
        let a1 = session.write(.tagged(.init(tag: "A1", command: .noop)))
        session.expectWire(["A1 NOOP\r\n"])

        // The DONE written while `A1 OK` is forwarded fails the connection. The garbage behind it, in
        // the same read, must not be parsed: that would fire a parse error too.
        session.read("A1 OK done\r\n)(\r\n")
        session.expectForwarded([.ok("A1")])
        #expect(errors.errors.count == 1)
        #expect(errors.errors.first is InvalidCommandForState)
        session.finish([a1])
    }

    // MARK: No fan-out of a fault's payload

    @Test("a rejected part's payload reaches its own write and the fired error only")
    func rejectionPayloadStaysWithItsPart() {
        let session = Session()
        let errors = ErrorRecorder()
        #expect(throws: Never.self) { try session.channel.pipeline.syncOperations.addHandler(errors) }
        let secret: CommandStreamPart = .continuationResponse("SECRET")
        let a1 = session.write(Self.login("A1"))
        let rejected = session.write(secret)
        let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)))
        session.expectWire([Self.loginHead])

        // `+` drains LOGIN's tail, then the stray response: dropped, failing LOGIN's write with it.
        session.read("+ ok\r\n")
        #expect(errors.errors.count == 1)
        #expect((errors.errors.first as? InvalidCommandForState)?.command == secret)
        session.expectRejected(rejected, part: secret)
        #expect(Self.reveals(session.error(of: rejected), "SECRET"))
        for bystander in [a1, a2] {
            session.expectFailed(bystander, with: InvalidClientState.self)
            #expect(!Self.reveals(session.error(of: bystander), "SECRET"))
        }
        session.finish([a1, rejected, a2])
    }

    /// Whether any rendering of `value` shows `secret`, as text or as hex bytes.
    private static func reveals(_ value: Any?, _ secret: String) -> Bool {
        var dumped = ""
        dump(value, to: &dumped)
        let bytes = secret.utf8.map { String($0, radix: 16) }
        let needles = [secret, bytes.joined(), bytes.joined(separator: " ")]
        let renderings = [String(describing: value), String(reflecting: value), dumped]
        return renderings.contains { rendering in needles.contains { rendering.contains($0) } }
    }

    // MARK: Responses for unsent commands

    @Test("a tagged response for a command still queued fails the connection; the command is never sent")
    func responseForUnsentCommand() {
        let session = Session()
        let a1 = session.write(Self.login("A1"))
        let a2 = session.write(.tagged(.init(tag: "A2", command: .select(.inbox))))
        session.expectWire([Self.loginHead])

        let fault = UnexpectedResponse.Kind.commandCompletionWithUnknownTag(tag: "A2")
        session.read("A2 OK [READ-WRITE] done\r\n", faultingWith: fault)
        session.expectForwarded([])
        session.expectFailed(a1, fault: fault)
        session.expectFailed(a2, with: InvalidClientState.self)
        #expect(!session.channel.isActive)

        session.read("+ ok\r\n")
        session.expectWire([])
        session.finish([a1, a2])
    }

    @Test("a tagged response for a command sent before the queued ones is forwarded")
    func responseForSentCommandWhileQueued() {
        let session = Session()
        let a0 = session.write(.tagged(.init(tag: "A0", command: .noop)))
        let a1 = session.write(Self.login("A1"))
        let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)))
        session.expectWire(["A0 NOOP\r\n", Self.loginHead])

        session.read("A0 OK done\r\n")
        session.expectForwarded([.ok("A0")])

        session.read("+ ok\r\n")
        session.expectWire([Self.loginTail, "A2 NOOP\r\n"])
        session.read("A1 OK done\r\nA2 OK done\r\n")
        session.expectForwarded([.ok("A1"), .ok("A2")])
        session.finish([a0, a1, a2])
    }

    // MARK: Discarding input on a fault

    @Test("a fault mid-read discards the rest of the read")
    func faultDiscardsRestOfRead() {
        let handler = IMAPClientHandler()
        let session = Session(handler: handler)
        session.read("A9 OK x\r\n* 1 EXISTS\r\n* 2 EXI", faultingWith: .commandCompletionWithUnknownTag(tag: "A9"))
        #expect(handler.bufferedInputByteCount == 0)
    }

    @Test("`* BYE` parses as an untagged status, not `.fatal`: no fault; the server closes")
    func byeIsNotFatal() {
        let handler = IMAPClientHandler()
        let session = Session(handler: handler)
        let bye = Response.untagged(.conditionalState(.bye(.init(text: "bye"))))
        session.read("* BYE bye\r\n* 1 EXI")
        session.expectForwarded([bye])
        #expect(handler.bufferedInputByteCount > 0)
        #expect(session.channel.isActive)
    }

    @Test("a fault on write discards a partial response")
    func writeFaultDiscardsPartialResponse() {
        let handler = IMAPClientHandler()
        let session = Session(handler: handler)
        let a1 = session.write(.tagged(.init(tag: "A1", command: .noop)))
        session.read("* 1 EXI")
        #expect(handler.bufferedInputByteCount > 0)

        let duplicate = session.write(.tagged(.init(tag: "A1", command: .noop)))
        session.expectCaught(DuplicateCommandTag.self)
        #expect(handler.bufferedInputByteCount == 0)
        session.expectWire(["A1 NOOP\r\n"])
        session.finish([a1, duplicate])
    }

    // MARK: Closing on a fault

    @Test("a fault from a write in a completion callback stops the continuation request being forwarded")
    func reentrantFaultSuppressesContinuationForward() {
        let session = Session()
        let log = EventLog()
        #expect(throws: Never.self) { try session.channel.pipeline.syncOperations.addHandler(log) }
        let a1 = session.write(Self.login("A1"))
        // `DONE` outside IDLE: a client bug, so a fault.
        a1.whenSuccess { session.channel.writeAndFlush(IMAPClientHandler.Message.part(.idleDone), promise: nil) }

        session.read("+ ok\r\n")
        #expect(log.events == [.error, .inactive])
    }

    @Test("a fault from a write in a completion callback stops the response being forwarded")
    func reentrantFaultSuppressesResponseForward() {
        let session = Session()
        let log = EventLog()
        #expect(throws: Never.self) { try session.channel.pipeline.syncOperations.addHandler(log) }
        _ = session.write(.tagged(.init(tag: "A1", command: .idleStart)))
        let done = session.write(.idleDone)
        // The NO absorbs `done`; a second `DONE` has nothing to end.
        done.whenSuccess { session.channel.writeAndFlush(IMAPClientHandler.Message.part(.idleDone), promise: nil) }

        session.read("A1 NO no idle\r\n")
        #expect(log.events == [.error, .inactive])
    }

    @Test("a fault closes the channel; a write handed on unflushed before it is never flushed")
    func faultClosesChannel() {
        let session = Session()
        let errors = ErrorRecorder()
        #expect(throws: Never.self) { try session.channel.pipeline.syncOperations.addHandler(errors) }
        let login = session.write(Self.secretLogin, .noFlush)

        session.read("A9 OK x\r\n")
        #expect(errors.errors.count == 1)
        #expect(!session.channel.isActive)
        session.flush()
        session.expectWire([])
        // `EmbeddedChannel` never fails a write pending at close; a socket does, see `faultOnSocket`.
        session.expectPending(login)
    }

    @Test("a fault on a socket fails a write handed on unflushed before it, even if flushed from `errorCaught`")
    func faultOnSocket() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let socket = try PipeSocket(group: group)
        defer { socket.closePeer() }
        let channel = socket.channel

        let login = try channel.eventLoop.submit {
            try channel.pipeline.syncOperations.addHandler(IMAPClientHandler())
            // Flushes between the fault and the handler's close.
            try channel.pipeline.syncOperations.addHandler(ErrorRecorder(reacting: .flush))
            return channel.write(IMAPClientHandler.Message.part(Self.secretLogin))
        }.wait()
        try channel.eventLoop.submit {
            channel.pipeline.syncOperations.fireChannelRead(NIOAny(ByteBuffer(string: "A9 OK x\r\n")))
            channel.flush()
        }.wait()

        guard !channel.isActive else {
            Issue.record("Channel still active")
            channel.close(promise: nil)
            return
        }
        #expect(throws: ChannelError.ioOnClosedChannel) { try login.wait() }
        // Closed: the peer reads EOF, not the LOGIN.
        #expect(socket.readFromPeer() == [])
    }

    @Test("a parse error closes the channel")
    func parseErrorClosesChannel() {
        let session = Session()
        session.read(")(\r\n", failingWith: IMAPDecoderError.self)
        #expect(!session.channel.isActive)
    }

    @Test("a handler that closes on `errorCaught` too is harmless")
    func closeOnErrorCaughtIsHarmless() {
        let session = Session()
        let errors = ErrorRecorder(reacting: .close)
        #expect(throws: Never.self) { try session.channel.pipeline.syncOperations.addHandler(errors) }
        let a1 = session.write(Self.login("A1"))
        session.expectWire([Self.loginHead])

        session.read("A9 OK x\r\n")
        #expect(errors.errors.count == 1)
        #expect(!session.channel.isActive)
        session.finish([a1])
    }
}

// MARK: - Session

extension IMAPClientHandlerPromiseTests {
    /// Whether a write is followed by a flush.
    enum FlushMode {
        case flush
        case noFlush
    }

    /// An `IMAPClientHandler` on an `EmbeddedChannel`, driven one write or read at a time.
    struct Session {
        let channel: EmbeddedChannel

        /// Connected, so that `isActive` tells whether the handler closed it.
        init(handler: IMAPClientHandler = IMAPClientHandler()) {
            self.channel = EmbeddedChannel(handler: handler)
            #expect(throws: Never.self) {
                try self.channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 0)).wait()
            }
        }

        func write(_ part: CommandStreamPart, _ mode: FlushMode = .flush) -> EventLoopFuture<Void> {
            let message = IMAPClientHandler.Message.part(part)
            switch mode {
            case .flush:
                return self.channel.writeAndFlush(message)
            case .noFlush:
                return self.channel.write(message)
            }
        }

        func flush() {
            self.channel.flush()
        }

        func read(_ string: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(throws: Never.self, sourceLocation: sourceLocation) {
                try self.channel.writeInbound(ByteBuffer(string: string))
            }
        }

        /// Reads bytes that make the handler fire `E`, e.g. a rejected part released by `+`.
        @discardableResult
        func read<E: Error>(
            _ string: String,
            failingWith: E.Type,
            sourceLocation: SourceLocation = #_sourceLocation
        ) -> E? {
            #expect(throws: E.self, sourceLocation: sourceLocation) {
                try self.channel.writeInbound(ByteBuffer(string: string))
            }
        }

        /// Reads bytes that are a connection fault of `kind`.
        func read(
            _ string: String,
            faultingWith kind: UnexpectedResponse.Kind,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            let error = self.read(string, failingWith: UnexpectedResponse.self, sourceLocation: sourceLocation)
            #expect(error?.kind == kind, sourceLocation: sourceLocation)
        }

        /// Expects `E` fired on the write path.
        func expectCaught<E: Error>(_: E.Type, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(throws: E.self, sourceLocation: sourceLocation) {
                try self.channel.throwIfErrorCaught()
            }
        }

        /// Expects exactly `lines` on the wire since the last call, one string per write.
        func expectWire(_ lines: [String], sourceLocation: SourceLocation = #_sourceLocation) {
            var written: [String] = []
            while let buffer = try? self.channel.readOutbound(as: ByteBuffer.self) {
                written.append(String(buffer: buffer))
            }
            #expect(written == lines, sourceLocation: sourceLocation)
        }

        /// Expects exactly `responses` forwarded since the last call.
        func expectForwarded(_ responses: [Response], sourceLocation: SourceLocation = #_sourceLocation) {
            var forwarded: [Response] = []
            while let response = try? self.channel.readInbound(as: Response.self) {
                forwarded.append(response)
            }
            #expect(forwarded == responses, sourceLocation: sourceLocation)
        }

        /// The outcome of a write, or `nil` while it is pending.
        func outcome(of future: EventLoopFuture<Void>) -> Result<Void, any Error>? {
            let outcome = NIOLoopBoundBox<Result<Void, any Error>?>(nil, eventLoop: self.channel.eventLoop)
            future.whenComplete { outcome.value = $0 }
            return outcome.value
        }

        /// The error a write failed with, if it did.
        func error(of future: EventLoopFuture<Void>) -> (any Error)? {
            guard case .failure(let error) = self.outcome(of: future) else { return nil }
            return error
        }

        func expectSucceeded(_ future: EventLoopFuture<Void>, sourceLocation: SourceLocation = #_sourceLocation) {
            switch self.outcome(of: future) {
            case .success:
                return
            case .failure(let error):
                Issue.record(error, "Write failed", sourceLocation: sourceLocation)
            case nil:
                Issue.record("Write is still pending", sourceLocation: sourceLocation)
            }
        }

        func expectPending(_ future: EventLoopFuture<Void>, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(self.outcome(of: future) == nil, "Write completed", sourceLocation: sourceLocation)
        }

        @discardableResult
        func expectFailed<E: Error>(
            _ future: EventLoopFuture<Void>,
            with: E.Type,
            sourceLocation: SourceLocation = #_sourceLocation
        ) -> E? {
            switch self.outcome(of: future) {
            case .failure(let error as E):
                return error
            case .failure(let error):
                Issue.record(error, "Write failed with the wrong error", sourceLocation: sourceLocation)
            case .success:
                Issue.record("Write succeeded", sourceLocation: sourceLocation)
            case nil:
                Issue.record("Write is still pending", sourceLocation: sourceLocation)
            }
            return nil
        }

        /// Expects the write failed by the teardown of a connection fault of `kind`.
        func expectFailed(
            _ future: EventLoopFuture<Void>,
            fault kind: UnexpectedResponse.Kind,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            let error = self.expectFailed(future, with: UnexpectedResponse.self, sourceLocation: sourceLocation)
            #expect(error?.kind == kind, sourceLocation: sourceLocation)
        }

        /// Expects the write rejected as out of context.
        func expectRejected(
            _ future: EventLoopFuture<Void>,
            part: CommandStreamPart,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            let error = self.expectFailed(future, with: InvalidCommandForState.self, sourceLocation: sourceLocation)
            #expect(error?.command == part, sourceLocation: sourceLocation)
        }

        /// Flushes, closes, and expects every future completed and nothing left over.
        func finish(_ futures: [EventLoopFuture<Void>], sourceLocation: SourceLocation = #_sourceLocation) {
            self.flush()
            self.expectWire([], sourceLocation: sourceLocation)
            self.expectForwarded([], sourceLocation: sourceLocation)
            #expect(throws: Never.self, sourceLocation: sourceLocation) {
                try self.channel.throwIfErrorCaught()
                // A fault closed it already.
                guard self.channel.isActive else { return }
                try self.channel.close().wait()
            }
            for (index, future) in futures.enumerated() where self.outcome(of: future) == nil {
                Issue.record("Write #\(index) still pending after close", sourceLocation: sourceLocation)
            }
        }
    }
}

/// Writes `part` when `trigger` is read, from inside the read.
private final class WriteOnResponse: ChannelInboundHandler {
    typealias InboundIn = Response
    typealias InboundOut = Response

    private let trigger: Response
    private let part: CommandStreamPart

    init(trigger: Response, part: CommandStreamPart) {
        self.trigger = trigger
        self.part = part
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let response = self.unwrapInboundIn(data)
        context.fireChannelRead(data)
        guard response == self.trigger else { return }
        context.writeAndFlush(NIOAny(IMAPClientHandler.Message.part(self.part)), promise: nil)
    }
}

/// Consumes every error, where `EmbeddedChannel` keeps only the first.
private final class ErrorRecorder: ChannelInboundHandler {
    typealias InboundIn = Response
    typealias InboundOut = Response

    /// What to do on `errorCaught`, besides recording it.
    enum Reaction {
        case none
        /// Close the channel, as many apps do.
        case close
        /// Flush, before the handler closes.
        case flush
    }

    private let reaction: Reaction
    private(set) var errors: [any Error] = []

    init(reacting reaction: Reaction = .none) {
        self.reaction = reaction
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.fireChannelRead(data)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        self.errors.append(error)
        switch self.reaction {
        case .none:
            return
        case .close:
            context.close(promise: nil)
        case .flush:
            context.flush()
        }
    }
}

/// Records what reaches the end of the pipeline, in order, and consumes it.
private final class EventLog: ChannelInboundHandler {
    typealias InboundIn = Response

    enum Event: Equatable {
        case read
        case event
        case error
        case inactive
    }

    private(set) var events: [Event] = []

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        self.events.append(.read)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        self.events.append(.event)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        self.events.append(.error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        self.events.append(.inactive)
    }
}

/// A channel over a pair of pipes: real socket semantics — a close fails writes still pending — and a
/// peer end to read what reached it.
private struct PipeSocket {
    let channel: any Channel
    /// The read end of the channel's output.
    private let peer: CInt

    init(group: any EventLoopGroup) throws {
        var input: [CInt] = [0, 0]
        var output: [CInt] = [0, 0]
        guard pipe(&input) == 0, pipe(&output) == 0 else { throw IOError(errnoCode: errno, reason: "pipe") }
        // The channel owns input's read end and output's write end. Input's write end stays open: the
        // channel must not see EOF.
        self.channel = try NIOPipeBootstrap(group: group)
            .takingOwnershipOfDescriptors(input: input[0], output: output[1])
            .wait()
        self.peer = output[0]
        self.inputWriter = input[1]
    }

    private let inputWriter: CInt

    /// Reads what the channel wrote, until EOF.
    func readFromPeer() -> [UInt8] {
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(self.peer, $0.baseAddress, $0.count) }
            guard count > 0 else { return bytes }
            bytes += chunk.prefix(count)
        }
    }

    func closePeer() {
        close(self.peer)
        close(self.inputWriter)
    }
}

extension Response {
    fileprivate static func ok(_ tag: Command.Tag, _ text: String = "done") -> Response {
        .tagged(.init(tag: tag, state: .ok(.init(code: nil, text: text))))
    }

    fileprivate static func no(_ tag: Command.Tag, _ text: String) -> Response {
        .tagged(.init(tag: tag, state: .no(.init(code: nil, text: text))))
    }
}
