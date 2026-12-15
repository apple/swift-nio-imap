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

// Every write promise completes exactly once, and with the right outcome (#858).
//
// Two failure classes:
// - Rejection (client fault): one part is dropped; its promise fails with the error, which is also
//   fired down the pipeline. Its tag is released and the connection stays usable.
// - Connection fault (server protocol violation): every pending promise fails at once with the fault,
//   which is fired once. Later input is dropped; later writes are rejected with `InvalidClientState`.
//
// Each test ends with `flush()` + `close()`: `EmbeddedChannel` does not fail pending promises on a bare
// `fireChannelInactive`. `EmbeddedChannel` keeps only the first `errorCaught`, so reads that fire one
// are wrapped in `#expect(throws:)`.
@Suite("IMAPClientHandler promises")
struct IMAPClientHandlerPromiseTests {
    private static let knownIssue: Comment = "#858 write-promise ownership"
    private static let queuedTeardownKnownIssue: Comment = "#858: queued parts fail at close, not at the fault"
    private static let dropAfterFaultKnownIssue: Comment = "#858: input after a fault fires another error"

    /// `A1 LOGIN {2}\r\n` waits for `+` before `å "hey"\r\n`.
    private static func login(_ tag: Command.Tag) -> CommandStreamPart {
        .tagged(.init(tag: tag, command: .login(username: "å", password: "hey")))
    }

    private static let loginHead = "A1 LOGIN {2}\r\n"
    private static let loginTail = "å \"hey\"\r\n"

    @Test("L1: a queued DONE that is invalid after `+` is rejected; the literal still goes out")
    func l1InvalidQueuedPartAfterContinuation() {
        withKnownIssue(Self.knownIssue) {
            let session = Session()
            let a1 = session.write(Self.login("A1"))
            session.expectWire([Self.loginHead])
            let done = session.write(.idleDone)
            session.expectWire([])

            session.read("+ ok\r\n", failingWith: InvalidCommandForState.self)
            session.expectWire([Self.loginTail])
            session.expectSucceeded(a1)
            session.expectRejected(done, part: .idleDone)

            session.read("A1 OK done\r\n")
            session.expectForwarded([.ok("A1")])
            session.finish([a1, done])
        }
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

        // The connection is dead: later writes are rejected.
        let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)))
        session.expectCaught(InvalidClientState.self)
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

    @Test("a fault attaches the failed literal's promise to the `UnexpectedResponse`")
    func faultAttachesLiteralPromise() {
        let session = Session()
        let start = session.write(.append(.start(tag: "A1", appendingTo: .init("å"))))
        session.expectWire(["A1 APPEND {2}\r\n"])

        session.read("A9 OK x\r\n", faultingWith: .commandCompletionWithUnknownTag(tag: "A9"))
        let error = session.expectFailed(start, with: UnexpectedResponse.self)
        #expect(error?.activePromise?.futureResult === start)
        session.finish([start])
    }

    @Test("L3/F2: an unflushed part left behind by `+` is sent or rejected by the next write, in order")
    func l3UnflushedPartBeforeNextWrite() {
        withKnownIssue(Self.knownIssue) {
            let session = Session()
            let a1 = session.write(Self.login("A1"))
            session.expectWire([Self.loginHead])
            let done = session.write(.idleDone, .noFlush)

            // DONE isn't flushed, so `+` leaves it queued.
            session.read("+ ok\r\n")
            session.expectWire([Self.loginTail])
            session.expectSucceeded(a1)
            session.expectPending(done)

            // The next write drains everything written so far: DONE is rejected, A3 goes out.
            let a3 = session.write(.tagged(.init(tag: "A3", command: .noop)))
            session.expectCaught(InvalidCommandForState.self)
            session.expectRejected(done, part: .idleDone)
            session.expectWire(["A3 NOOP\r\n"])
            session.expectSucceeded(a3)
            session.finish([a1, done, a3])
        }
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
        withKnownIssue(Self.queuedTeardownKnownIssue) {
            session.expectFailed(a2, fault: fault)
        }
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
        withKnownIssue(Self.queuedTeardownKnownIssue) {
            session.expectFailed(a2, fault: fault)
        }

        // After a fault, input is dropped: neither forwarded nor a second error.
        withKnownIssue(Self.dropAfterFaultKnownIssue) {
            session.read("A0 OK done\r\n")
        }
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
        withKnownIssue(Self.queuedTeardownKnownIssue) {
            for queued in [bytes, end, finish] {
                session.expectFailed(queued, fault: fault)
            }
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

    @Test("L7: rejected IDLE absorbs the first held DONE and rejects the second; the NO is forwarded")
    func l7RejectedIdleWithTwoHeldDones() {
        withKnownIssue(Self.knownIssue) {
            let session = Session()
            let a1 = session.write(.tagged(.init(tag: "A1", command: .idleStart)))
            session.expectWire(["A1 IDLE\r\n"])
            let done1 = session.write(.idleDone)
            let done2 = session.write(.idleDone)
            session.expectWire([])

            session.read("A1 NO no idle\r\n", failingWith: InvalidCommandForState.self)
            session.expectForwarded([.no("A1", "no idle")])
            session.expectSucceeded(done1)
            session.expectRejected(done2, part: .idleDone)
            session.expectWire([])

            let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)))
            session.expectWire(["A2 NOOP\r\n"])
            session.expectSucceeded(a2)
            session.finish([a1, done1, done2, a2])
        }
    }

    @Test("F1: a part rejected while draining after `+` keeps what was drained before it")
    func f1RejectionKeepsEarlierChunks() {
        withKnownIssue(Self.knownIssue) {
            let session = Session()
            let a0 = session.write(Self.login("A0"))
            let a1 = session.write(.tagged(.init(tag: "A1", command: .noop)))
            let idle: CommandStreamPart = .tagged(.init(tag: "A2", command: .idleStart))
            let a2 = session.write(idle)
            session.expectWire(["A0 LOGIN {2}\r\n"])

            // IDLE can't be pipelined behind A0 and A1.
            session.read("+ ok\r\n", failingWith: InvalidCommandForState.self)
            session.expectWire([Self.loginTail, "A1 NOOP\r\n"])
            session.expectSucceeded(a0)
            session.expectSucceeded(a1)
            session.expectRejected(a2, part: idle)

            session.read("A0 OK done\r\nA1 OK done\r\n")
            session.expectForwarded([.ok("A0"), .ok("A1")])
            session.finish([a0, a1, a2])
        }
    }

    @Test("a duplicate tag is rejected; the original command's OK is still accepted")
    func duplicateTagRejected() {
        let session = Session()
        let a1 = session.write(.tagged(.init(tag: "A1", command: .noop)))
        session.expectWire(["A1 NOOP\r\n"])

        let duplicate = session.write(.tagged(.init(tag: "A1", command: .noop)))
        session.expectCaught(DuplicateCommandTag.self)
        session.expectFailed(duplicate, with: DuplicateCommandTag.self)
        session.expectWire([])

        session.read("A1 OK done\r\n")
        session.expectForwarded([.ok("A1")])
        session.finish([a1, duplicate])
    }

    @Test("rejected IDLE: an unflushed NOOP written before DONE ends the DONE tolerance")
    func unflushedCommandEndsDoneToleranceByWriteOrder() {
        withKnownIssue(Self.knownIssue) {
            let session = Session()
            let a1 = session.write(.tagged(.init(tag: "A1", command: .idleStart)))
            session.expectWire(["A1 IDLE\r\n"])
            let a2 = session.write(.tagged(.init(tag: "A2", command: .noop)), .noFlush)

            session.read("A1 NO no idle\r\n")
            session.expectForwarded([.no("A1", "no idle")])
            session.expectWire([])
            session.expectPending(a2)

            // Write order is IDLE, NOOP, DONE. NOOP is the first command after the rejection, so it ends
            // the tolerance for the rejected IDLE's DONE: DONE is out of context and rejected. Absorbing
            // DONE because it was flushed first would reorder it before NOOP.
            let done = session.write(.idleDone)
            session.expectCaught(InvalidCommandForState.self)
            session.expectRejected(done, part: .idleDone)
            session.expectWire(["A2 NOOP\r\n"])
            session.expectSucceeded(a2)
            session.finish([a1, a2, done])
        }
    }

    @Test("after a rejection while draining, later parts still go out and the rejected tag is free")
    func livenessAfterRejection() {
        withKnownIssue(Self.knownIssue) {
            let session = Session()
            let a1 = session.write(Self.login("A1"))
            let idle: CommandStreamPart = .tagged(.init(tag: "A2", command: .idleStart))
            let a2 = session.write(idle)
            let a3 = session.write(.tagged(.init(tag: "A3", command: .noop)))
            session.expectWire([Self.loginHead])

            session.read("+ ok\r\n", failingWith: InvalidCommandForState.self)
            session.expectWire([Self.loginTail, "A3 NOOP\r\n"])
            session.expectSucceeded(a1)
            session.expectRejected(a2, part: idle)
            session.expectSucceeded(a3)

            session.read("A1 OK done\r\nA3 OK done\r\n")
            session.expectForwarded([.ok("A1"), .ok("A3")])

            let retry = session.write(idle)
            session.expectWire(["A2 IDLE\r\n"])
            session.read("+ idling\r\n")
            session.expectForwarded([.idleStarted])
            let done = session.write(.idleDone)
            session.expectWire(["DONE\r\n"])
            session.read("A2 OK done\r\n")
            session.expectForwarded([.ok("A2")])
            session.finish([a1, a2, a3, retry, done])
        }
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
        let channel = EmbeddedChannel(handler: IMAPClientHandler())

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
                try self.channel.close().wait()
            }
            for (index, future) in futures.enumerated() where self.outcome(of: future) == nil {
                Issue.record("Write #\(index) still pending after close", sourceLocation: sourceLocation)
            }
        }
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
