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

import NIO
import NIOIMAPCore

public struct InvalidClientState: Error {
    public init() {}
}

public struct UnexpectedAppendCommand: Error {
    public init() {}
}

public struct UnexpectedResponse: Error {
    public var kind: Kind
    public var activePromise: EventLoopPromise<Void>?

    public init(
        kind: Kind,
        activePromise: EventLoopPromise<Void>? = nil
    ) {
        self.kind = kind
        self.activePromise = activePromise
    }

    /// Used to give more context about where the unexpected response was encountered.
    public enum Kind: Equatable, Sendable {
        case commandCompletionWithUnknownTag(tag: Command.Tag)
        case appendNotWaitingForTaggedResponse
        case appendWaitingForTaggedResponse
        case appendWithPendingContinuation
        case expectingLiteralContinuationRequest
        case taggedWhileExpectingContinuationRequest
        case errorState
        case authenticationChallenge
        case idleWaitingForConfirmation
        case idleStarted
        case idleRunning
        case authentication
        case authenticationFinished
        case authenticationWaitingForChallengeResponse
    }
}

public struct UnexpectedChunk: Error {
    public init() {}
}

public struct UnexpectedContinuationRequest: Error {
    public var kind: Kind

    public init(
        kind: Kind
    ) {
        self.kind = kind
    }

    /// Used to give more context about where the unexpected continuation request was encountered.
    public enum Kind: Equatable, Sendable {
        case append
        case append2
        case authentication
        case idle
        case normal
    }
}

public struct DuplicateCommandTag: Error {
    public var tag: Command.Tag

    public init(tag: Command.Tag) {
        self.tag = tag
    }
}

public struct InvalidCommandForState: Error, Equatable {
    public var command: CommandStreamPart

    public init(_ command: CommandStreamPart) {
        self.command = command
    }
}

extension InvalidCommandForState: CustomStringConvertible, CustomDebugStringConvertible {
    /// A textual representation of the error with all _personally identifiable information_ in
    /// ``command`` redacted.
    ///
    /// `command` can carry sensitive data — e.g. an `AUTHENTICATE` continuation response holding
    /// credentials — so the default (reflective) description is overridden to route ``command``
    /// through ``CommandStreamPart/descriptionWithoutPII(_:)`` and avoid leaking it into logs.
    public var description: String {
        "InvalidCommandForState(\(CommandStreamPart.descriptionWithoutPII([self.command])))"
    }

    public var debugDescription: String {
        self.description
    }
}

/// A command's bytes, ready to write, and the promise of the write they belong to.
///
/// `P` is the promise token: `EventLoopPromise<Void>` in ``IMAPClientHandler``, `Int` in tests.
struct OutgoingChunk<P> {
    var bytes: IMAPBufferList
    var promise: P?
    var shouldSucceedPromise: Bool
}

extension OutgoingChunk: Equatable where P: Equatable {}

/// Namespace for the per-command state machines nested in ``ClientStateMachine``'s state. Outside it
/// because they don't depend on its promise token.
enum ClientSubstates {}

/// The client's protocol logic: which command parts may go out when, and what the server's input
/// means for them. A value without I/O: each entry point returns the ``Effects`` that
/// ``IMAPClientHandler`` performs.
///
/// ```
///                     write / flush / read / inactive
///   IMAPClientHandler ───────────────────────────────▶ ClientStateMachine<P>
///   (shell: NIO calls)                                 (core: pure value)
///                     ◀─────────────────────────────── Effects<P>
///
///   perform(effects), in order:
///     1. writes       chunks to the wire
///     2. flush        read paths only, if anything was written
///     3. completions  succeed / reject (fire + fail) / fail promises
///     4. forward      the response or continuation request just read
///     5. fault        fired once; decoding stops
/// ```
///
/// Entry points commit all state before returning: callbacks the handler runs while performing may
/// re-enter them. Writes come first so that anything written from a callback goes out after them.
///
/// `P` is the promise token, opaque to the state machine: `EventLoopPromise<Void>` in the handler,
/// `Int` in tests.
// TODO: See note below.
// This state machine could potentially be improved by
// splitting into 2. One that manages command logic
// (can this command be sent), and one that handles
// continuation logic once a command has been given the
// ok.
struct ClientStateMachine<P> {
    typealias Idle = ClientSubstates.Idle
    typealias Authentication = ClientSubstates.Authentication
    typealias Append = ClientSubstates.Append

    /// What the handler does for one entry point, in field order.
    struct Effects {
        /// Written in order.
        var writes: [OutgoingChunk<P>] = []
        /// Promises completed without a write, after the writes.
        var completions: [Completion] = []
        /// What to forward of the input just fed in; the handler holds the payload.
        var forward: Forward = .none
        /// A connection fault, fired once after everything else.
        var fault: Fault? = nil
    }

    /// A connection fault: the server violated the protocol.
    struct Fault {
        var error: any Error
        /// The promise of the literal pending when `error` occurred, also failed in `completions`. Lets
        /// the handler attach it to an ``UnexpectedResponse``.
        var orphanedPromise: P? = nil
    }

    /// Completes a promise without writing.
    enum Completion {
        /// The part has nothing left to do on the wire, e.g. `DONE` for an `IDLE` the server rejected.
        case succeed(P?)
        /// The part is a client fault: fire the error, then fail the promise.
        case reject(P?, any Error)
        /// The part is torn down with the connection: fail the promise only.
        case fail(P?, any Error)
    }

    /// How the handler forwards the input it just fed in.
    enum Forward {
        case none
        /// The response, as read.
        case response
        /// The continuation request, as a user inbound event.
        case continuationRequest
        /// `.idleStarted`, then the continuation request as a user inbound event.
        case idleStarted
        /// `.authenticationChallenge` with the request's bytes, empty for text.
        case authenticationChallenge
    }

    struct ActiveEncodeContext {
        private var buffer: CommandEncodeBuffer
        private(set) var promise: P?

        /// The command's tag, `nil` for an untagged part such as `DONE`. A tagged response for it while
        /// a literal awaits `+` means the server rejected the literal.
        let tag: Command.Tag?

        /// The chunk after the one handed out last, taken from `buffer` one early to tell whether that
        /// one was the command's last; see ``isDrained``.
        private var upcoming: CommandEncodeBuffer.Chunk?

        init(buffer: CommandEncodeBuffer, promise: P?, tag: Command.Tag?) {
            self.buffer = buffer
            self.promise = promise
            self.tag = tag
            self.upcoming = self.buffer.nextChunk()
        }

        mutating func drop() -> P? {
            defer {
                self.promise = nil
                self.buffer = .init(capabilities: .init(), loggingMode: false)
                self.upcoming = nil
            }
            return self.promise
        }

        /// Whether every chunk has been handed out. A chunk that awaits `+` may still be the last,
        /// e.g. APPEND's `{5}\r\n` before the message bytes.
        var isDrained: Bool { self.upcoming == nil }

        /// The command's next chunk, and what the client does after sending it. Writing a chunk that
        /// proceeds completes the promise.
        ///
        /// A command without bytes, e.g. APPEND's `.endMessage`, gives one empty chunk, so that its
        /// promise completes too.
        mutating func nextChunk() -> (chunk: OutgoingChunk<P>, nextStep: CommandEncodeBuffer.NextStep) {
            let current = self.upcoming
            self.upcoming = self.buffer.nextChunk()
            let nextStep = current?.nextStep ?? .proceed
            let chunk = OutgoingChunk(
                bytes: current?.bytes ?? IMAPBufferList(),
                promise: self.promise,
                shouldSucceedPromise: nextStep == .proceed
            )
            return (chunk, nextStep)
        }
    }

    enum State {
        /// We're expecting either a tagged or untagged response
        case expectingNormalResponse

        /// We're in some part of the idle flow
        case idle(Idle)

        /// The server rejected IDLE instead of confirming it. Like `.expectingNormalResponse`,
        /// except that the `DONE` the client may still send for that IDLE is absorbed: it has
        /// nothing to end. The next command sent leaves this state.
        case idleRejected

        /// We're in some part of the authentication flow
        case authenticating(Authentication)

        /// We're in some part of the appending flow
        case appending(Append)

        /// An append part holds a synchronizing literal before its end, e.g. the mailbox in
        /// `A1 APPEND {2}\r\nå`. Waiting for `+` before sending the rest of the part. Also a
        /// zero-length literal that ends the part, e.g. an empty mailbox as `{0}\r\n`.
        case appendingLiteral(Append, ActiveEncodeContext)

        /// We've sent a command that requires a continuation request
        /// for example `A1 LOGIN {1}\r\n\\ {1}\r\n\\`, and
        /// we're waiting for the continuation request from the server
        /// before sending another chunk.
        case expectingLiteralContinuationRequest(ActiveEncodeContext)

        /// An error has occurred and the connection should
        /// now be closed.
        case error
    }

    var encodingOptions: ClientEncodingOptions

    var state: State = .expectingNormalResponse
    private var activeCommandTags: Set<Command.Tag> = []
    // We mark where we should write up to at the next opportunity
    // using the `flush` method called from the channel handler.
    private var queuedCommands: MarkedCircularBuffer<(CommandStreamPart, P?)> = .init(
        initialCapacity: 16
    )

    init(encodingOptions: IMAPClientHandler.EncodingOptions) {
        self.encodingOptions = ClientEncodingOptions(
            userOptions: encodingOptions
        )
    }

    /// Tells the state machine that a continuation request has been received from the network.
    mutating func receiveContinuationRequest(_ req: ContinuationRequest) -> Effects {
        let pendingLiteralPromise = self.state.pendingLiteralPromise
        do {
            return try self._receiveContinuationRequest(req)
        } catch {
            return self.faulting(error, orphaning: pendingLiteralPromise)
        }
    }

    private mutating func _receiveContinuationRequest(_ req: ContinuationRequest) throws -> Effects {
        switch self.state {
        case .appending:
            return try self.receiveContinuationRequest_appending(request: req)
        case .appendingLiteral:
            return try self.receiveContinuationRequest_appendingLiteral()
        case .expectingLiteralContinuationRequest:
            return try self.receiveContinuationRequest_expectingLiteralContinuationRequest(request: req)
        case .authenticating:
            return try self.receiveContinuationRequest_authenticating(request: req)
        case .idle:
            return try self.receiveContinuationRequest_idle(request: req)
        case .expectingNormalResponse, .idleRejected, .error:
            throw UnexpectedContinuationRequest(kind: .normal)
        }
    }

    /// Tells the state machine that some response has been received. Its effects include the command
    /// parts the response released, e.g. those queued behind a `DONE` for an IDLE the server rejected.
    mutating func receiveResponse(_ response: Response) -> Effects {
        let pendingLiteralPromise = self.state.pendingLiteralPromise
        do {
            var effects = try self._receiveResponse(response)
            effects.forward = .response
            return effects
        } catch {
            return self.faulting(error, orphaning: pendingLiteralPromise)
        }
    }

    /// Moves to `.error` for a fault in `receive*`, and fails the promise of a literal that was pending
    /// when the fault occurred: the transition that threw dropped it, so nothing else completes it.
    ///
    /// Queued parts stay until ``channelInactive()``. Failing them here is #858 stage 4.
    private mutating func faulting(_ error: any Error, orphaning promise: P?) -> Effects {
        self.state = .error
        guard let promise else { return Effects(fault: Fault(error: error)) }
        return Effects(completions: [.fail(promise, error)], fault: Fault(error: error, orphanedPromise: promise))
    }

    private mutating func _receiveResponse(_ response: Response) throws -> Effects {
        if let tag = response.tag {
            guard self.activeCommandTags.remove(tag) != nil else {
                throw UnexpectedResponse(
                    kind: .commandCompletionWithUnknownTag(tag: tag)
                )
            }
        }

        switch self.state {
        case .idle(let idleStateMachine):
            switch try idleStateMachine.receiveResponse(response) {
            case .continueIdling:
                break
            case .rejected:
                return try self.idleWasRejected()
            }
        case .authenticating(var authStateMachine):
            try authStateMachine.receiveResponse(response)
            self.state = .expectingNormalResponse
        case .appending(var appendStateMachine):
            switch try appendStateMachine.receiveResponse(response) {
            case .doneAppending:
                self.state = .expectingNormalResponse
            case .continueAppending:
                self.state = .appending(appendStateMachine)
            }
        case .appendingLiteral(var appendStateMachine, let context):
            // The part isn't fully sent, so its tagged response rejects the literal (RFC 3501 §7.5) and
            // `appendStateMachine` throws. `.doneAppending` is unreachable; fail closed rather than send
            // the rest of the part on the next `+`. `faulting(_:orphaning:)` fails the part's promise.
            switch try appendStateMachine.receiveResponse(response) {
            case .continueAppending:
                break
            case .doneAppending:
                throw UnexpectedResponse(kind: .appendWithPendingContinuation)
            }
            self.state = .appendingLiteral(appendStateMachine, context)
        case .error:
            throw UnexpectedResponse(
                kind: .errorState
            )
        case .expectingNormalResponse, .idleRejected, .expectingLiteralContinuationRequest:
            // If we’re expecting a Continuation Request, we should still
            // allow all normal responses. They may arrive due to timing.
            // The server may have sent these before we sent the data that
            // moved us into this state.
            switch response {
            case .untagged, .fetch:
                // we expected a normal response and received a normal
                // response, nothing to see here
                break
            case .tagged(let tagged):
                // Completing the command whose literal awaits `+` rejects the literal (RFC 3501 §7.5);
                // `faulting(_:orphaning:)` fails its promise. Other commands may complete.
                if case .expectingLiteralContinuationRequest(let context) = self.state, tagged.tag == context.tag {
                    throw UnexpectedResponse(kind: .taggedWhileExpectingContinuationRequest)
                }
            case .fatal:
                // if the server has sent a fatal then we shouldn't be able to do anything else
                self.state = .error
            case .authenticationChallenge:
                // We should be in a substate
                throw UnexpectedResponse(
                    kind: .authenticationChallenge
                )
            case .idleStarted:
                // We should be in a substate
                throw UnexpectedResponse(
                    kind: .idleStarted
                )
            }
        }
        return Effects()
    }

    /// Tells the state machine that the client would like to send a command. Its effects write what
    /// can be written right away.
    ///
    /// A part the state machine refuses is rejected with the *written* part's promise, even when an
    /// older queued part is the one refused. Attributing it correctly is #858 stage 4.
    mutating func sendCommand(_ command: CommandStreamPart, promise: P? = nil) -> Effects {
        do {
            return try self._sendCommand(command, promise: promise)
        } catch {
            return Effects(completions: [.reject(promise, error)])
        }
    }

    private mutating func _sendCommand(_ command: CommandStreamPart, promise: P?) throws -> Effects {
        guard !self.hasFailed else { throw InvalidClientState() }

        // The server rejected the IDLE this DONE would end, so there's nothing to write.
        if case .idleRejected = self.state, command == .idleDone {
            self.state = .expectingNormalResponse
            return Effects(completions: [.succeed(promise)])
        }

        if let tag = command.tag {
            let (inserted, _) = self.activeCommandTags.insert(tag)
            guard inserted else {
                throw DuplicateCommandTag(tag: tag)
            }
        }
        self.queuedCommands.append((command, promise))

        // Sends the oldest queued command; its promise is never completed if that throws. See #858.
        guard let result = try self.sendNextCommand() else { return Effects() }
        // There can only be one chunk
        // 1. if first has a continuation then we will be in the continuation state
        // 2. if first doesn't have a continuation then there won't be a next chunk
        precondition(result.chunks.count == 1)
        return Effects(writes: result.chunks)
    }

    /// Mark the back of the current command queue, and write up to and including
    /// this point next time we receive a continuation request or send a command.
    /// Note that we might not actually reach the mark as we may encounter a command
    /// that requires a continuation request.
    ///
    /// Its effects write what can be written right away: commands a continuation request released
    /// before they were flushed, e.g. a `DONE` written before the server's `+`, but flushed after it.
    mutating func flush() -> Effects {
        self.queuedCommands.mark()
        guard !self.hasFailed, !self.isWaitingForContinuationRequest, !self.queuedCommands.isEmpty else {
            return Effects()
        }
        do {
            // Promises dequeued before a throw are never completed; see #858.
            return try Effects(writes: self.extractSendableChunks().chunks)
        } catch {
            self.state = .error
            return Effects(fault: Fault(error: error))
        }
    }

    /// Fails every promise of a write that has not completed yet.
    mutating func channelInactive() -> Effects {
        var activeEncodeContext: ActiveEncodeContext?
        switch self.state {
        case .expectingNormalResponse, .idleRejected, .error, .appending, .authenticating, .idle:
            break
        case .expectingLiteralContinuationRequest(let _activeEncodeContext),
            .appendingLiteral(_, let _activeEncodeContext):
            activeEncodeContext = _activeEncodeContext
        }

        // we don't care what state we were in, all we want is
        // to move to the error state so that nothing else is sent
        self.state = .error

        var completions: [Completion] = []
        if let promise = activeEncodeContext?.drop() {
            completions.append(.fail(promise, ChannelError.ioOnClosedChannel))
        }
        for case (_, let promise?) in self.queuedCommands {
            completions.append(.fail(promise, ChannelError.ioOnClosedChannel))
        }
        return Effects(completions: completions)
    }

    /// Whether the connection failed; nothing more is sent.
    private var hasFailed: Bool {
        guard case .error = self.state else { return false }
        return true
    }
}

extension ClientStateMachine.ActiveEncodeContext: Equatable where P: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.buffer == rhs.buffer && lhs.upcoming == rhs.upcoming && lhs.tag == rhs.tag
            && lhs.promise == rhs.promise
    }
}

extension ClientStateMachine.State: Equatable where P: Equatable {}

extension ClientStateMachine.State {
    /// The promise of a part whose literal awaits `+`. A `receive*` transition that throws from here
    /// drops it uncompleted: the context is discarded, or its next chunk was taken but not returned.
    fileprivate var pendingLiteralPromise: P? {
        switch self {
        case .expectingLiteralContinuationRequest(let context), .appendingLiteral(_, let context):
            context.promise
        case .expectingNormalResponse, .idle, .idleRejected, .authenticating, .appending, .error:
            nil
        }
    }
}

// MARK: - Receive

extension ClientStateMachine {
    private mutating func receiveContinuationRequest_appending(
        request: ContinuationRequest
    ) throws -> Effects {
        guard case .appending(var appendingStateMachine) = self.state
        else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        try appendingStateMachine.receiveContinuationRequest(request)
        self.state = .appending(appendingStateMachine)
        return try Effects(writes: self.extractSendableChunks().chunks, forward: .continuationRequest)
    }

    private mutating func receiveContinuationRequest_appendingLiteral() throws -> Effects {
        guard case .appendingLiteral(let appendingStateMachine, var context) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        let (next, nextStep) = context.nextChunk()
        let chunk = self.handOutAppendChunk(next, nextStep, context: context, append: appendingStateMachine)
        guard case .appending = self.state else {
            // Another literal in the same part.
            return Effects(writes: [chunk], forward: .continuationRequest)
        }
        // Promises dequeued before a throw are never completed; see #858.
        return try Effects(writes: [chunk] + self.extractSendableChunks().chunks, forward: .continuationRequest)
    }

    private mutating func receiveContinuationRequest_expectingLiteralContinuationRequest(
        request: ContinuationRequest
    ) throws -> Effects {
        guard case .expectingLiteralContinuationRequest(let context) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }

        // The drain leaves the state of what it sent last, e.g. `.appending` for an APPEND released here,
        // or `.expectingLiteralContinuationRequest` for the next literal.
        self.state = .expectingNormalResponse
        // Promises dequeued before a throw are never completed; see #858.
        return try Effects(
            writes: self.extractSendableChunks(currentContext: context).chunks,
            forward: .continuationRequest
        )
    }

    private mutating func receiveContinuationRequest_authenticating(
        request: ContinuationRequest
    ) throws -> Effects {
        guard case .authenticating(var authenticatingStateMachine) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }

        switch request {
        case .responseText:
            // no valid base 64, so we can assume it was empty
            try authenticatingStateMachine.receiveContinuationRequest(.data([]))
            self.state = .authenticating(authenticatingStateMachine)
        case .data(let bytes):
            try authenticatingStateMachine.receiveContinuationRequest(.data(bytes))
            self.state = .authenticating(authenticatingStateMachine)
        }
        return Effects(forward: .authenticationChallenge)
    }

    private mutating func receiveContinuationRequest_idle(
        request: ContinuationRequest
    ) throws -> Effects {
        guard case .idle(var idleStateMachine) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }

        // A continuation when in idle state means it's been confirmed
        try idleStateMachine.receiveContinuationRequest(request)
        self.state = .idle(idleStateMachine)
        // A DONE held back for the confirmation, and what was queued behind it, can go out now.
        // Promises dequeued before a throw are never completed; see #858.
        return try Effects(writes: self.extractSendableChunks().chunks, forward: .idleStarted)
    }

    /// The server rejected IDLE, so a `DONE` for it has nothing to end: drop a held one, and send
    /// what was queued behind it.
    private mutating func idleWasRejected() throws -> Effects {
        var completions: [Completion] = []
        if self.queuedCommands.first?.0 == .idleDone {
            let (_, promise) = self.queuedCommands.popFirst()!
            completions.append(.succeed(promise))
            self.state = .expectingNormalResponse
        } else {
            self.state = .idleRejected
        }
        // Promises dequeued before a throw are never completed; see #858.
        return try Effects(writes: self.extractSendableChunks().chunks, completions: completions)
    }
}

// MARK: - Send

extension ClientStateMachine {
    private mutating func sendTaggedCommand(
        _ command: TaggedCommand,
        promise: P?
    ) throws -> SendableChunks {
        guard case .expectingNormalResponse = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }

        let buffer = self.makeEncodeBuffer(.tagged(command))
        var context = ActiveEncodeContext(buffer: buffer, promise: promise, tag: command.tag)

        switch command.command {
        case .idleStart:
            try self.guardAgainstMultipleRunningCommands(command)
            self.state = .idle(Idle(tag: command.tag))
            return .init(chunks: [context.nextChunk().chunk], nextContext: nil)
        case .authenticate:
            try self.guardAgainstMultipleRunningCommands(command)
            self.state = .authenticating(Authentication())
            return .init(chunks: [context.nextChunk().chunk], nextContext: nil)
        default:
            let chunk = context.nextChunk().chunk

            // if we're meant to succeed the promise then there can't be any next context
            guard chunk.shouldSucceedPromise else {
                self.state = .expectingLiteralContinuationRequest(context)
                return .init(chunks: [chunk], nextContext: context)
            }
            precondition(context.isDrained)
            self.state = .expectingNormalResponse
            return .init(chunks: [chunk], nextContext: nil)
        }
    }

    private mutating func sendAppendCommand(
        _ command: AppendCommand,
        promise: P?
    ) throws -> SendableChunks {
        guard case .expectingNormalResponse = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        guard let tag = command.tag else {
            throw UnexpectedAppendCommand()
        }

        // no other commands can be running when we start appending
        let buffer = self.makeEncodeBuffer(.append(command))
        var context = ActiveEncodeContext(buffer: buffer, promise: promise, tag: tag)
        let (chunk, nextStep) = context.nextChunk()
        return .init(
            chunks: [self.handOutAppendChunk(chunk, nextStep, context: context, append: Append(tag: tag))],
            nextContext: nil
        )
    }

    /// Moves to the state that follows `chunk`, just taken from an APPEND part's `context`, and
    /// returns the chunk to write.
    private mutating func handOutAppendChunk(
        _ chunk: OutgoingChunk<P>,
        _ nextStep: CommandEncodeBuffer.NextStep,
        context: ActiveEncodeContext,
        append: Append
    ) -> OutgoingChunk<P> {
        switch nextStep {
        case .proceed:
            self.state = .appending(append)
            return chunk
        case .awaitContinuationRequest:
            guard context.isDrained, append.isWaitingForContinuationRequest else {
                // A literal before the part's end, e.g. the mailbox in `A1 APPEND {2}\r\nå`: the rest
                // of the part follows `+`. Or one ending the part that `append` doesn't expect, e.g. an
                // empty mailbox as `{0}\r\n`: the next part still waits for `+`, and the empty chunk
                // after it completes the promise.
                self.state = .appendingLiteral(append, context)
                return chunk
            }
            // The part ends in the message's or CATENATE data's literal header (`beginMessage`,
            // `catenateData(.begin)`): it is fully sent, and `append` waits for that `+`.
            self.state = .appending(append)
            var sent = chunk
            sent.shouldSucceedPromise = true
            return sent
        }
    }

    /// Iterate through the current command queue until we reached the marked position
    /// or encounter a command that requires a continuation request to complete.

    struct SendableChunks {
        var chunks: [OutgoingChunk<P>]
        var nextContext: ActiveEncodeContext?
    }

    private mutating func extractSendableChunks(currentContext: ActiveEncodeContext? = nil) throws -> SendableChunks {
        var results: [OutgoingChunk<P>] = []
        if var currentContext = currentContext {
            let chunk = currentContext.nextChunk().chunk
            guard chunk.shouldSucceedPromise else {
                self.state = .expectingLiteralContinuationRequest(currentContext)
                return .init(chunks: [chunk], nextContext: currentContext)
            }
            results.append(chunk)
        }

        while self.queuedCommands.hasMark, let sendableChunk = try self.sendNextCommand() {
            results.append(contentsOf: sendableChunk.chunks)
            if let context = sendableChunk.nextContext {
                return .init(chunks: results, nextContext: context)
            }
        }

        return .init(chunks: results, nextContext: nil)
    }

    /// Throws if another command is running, for example a previous IDLE that still awaits its
    /// tagged response. Callers must ensure command pipelining compatibility.
    private func guardAgainstMultipleRunningCommands(_ command: TaggedCommand) throws {
        guard self.activeCommandTags.count == 1 else {
            throw InvalidCommandForState(.tagged(command))
        }
    }

    // Default sink, `IMAPOutputBuffer`, on purpose: a sink handing the channel slices of one
    // `ByteBuffer` rather than copies measured no faster on commands.
    private func makeEncodeBuffer(_ command: CommandStreamPart? = nil) -> CommandEncodeBuffer {
        var encodeBuffer = CommandEncodeBuffer(
            options: self.encodingOptions.encodingOptions,
            loggingMode: false
        )
        if let command = command {
            encodeBuffer.writeCommandStream(command)
        }
        return encodeBuffer
    }

    var isWaitingForContinuationRequest: Bool {
        switch self.state {
        case .appending(let sub):
            sub.isWaitingForContinuationRequest
        case .appendingLiteral:
            true
        case .idle(let sub):
            sub.isWaitingForContinuationRequest
        case .expectingLiteralContinuationRequest:
            true
        case .expectingNormalResponse, .idleRejected, .authenticating, .error:
            false
        }
    }

    private mutating func sendNextCommand() throws -> SendableChunks? {
        guard !isWaitingForContinuationRequest else { return nil }

        guard let (command, promise) = self.queuedCommands.popFirst() else {
            preconditionFailure("You can't send a non-existent command")
        }

        do {
            return try self.sendNextCommand(command, promise: promise)
        } catch let error as InvalidCommandForState {
            // The part is dropped, so its tag isn't running. For example, `A2 IDLE` behind a running `A1 NOOP`.
            if let tag = command.tag {
                self.activeCommandTags.remove(tag)
            }
            throw error
        }
    }

    private mutating func sendNextCommand(
        _ command: CommandStreamPart,
        promise: P?
    ) throws -> SendableChunks? {
        switch self.state {
        case .expectingNormalResponse:
            return try self.sendNextCommand_expectingNormalResponse(command: command, promise: promise)
        case .idleRejected:
            // The next command ends the tolerance for a late DONE; a DONE behind it is out of context.
            // A rejected part wasn't sent, so the tolerance stays.
            self.state = .expectingNormalResponse
            do {
                return try self.sendNextCommand_expectingNormalResponse(command: command, promise: promise)
            } catch {
                self.state = .idleRejected
                throw error
            }
        case .idle:
            return try self.sendNextCommand_idle(command: command, promise: promise)
        case .authenticating:
            return try self.sendNextCommand_authenticating(command: command, promise: promise)
        case .appending:
            return try self.sendNextCommand_appending(command: command, promise: promise)
        case .expectingLiteralContinuationRequest, .appendingLiteral:
            // if we're waiting for a continuation request
            // the by definition we can't do anything
            return nil
        case .error:
            preconditionFailure("Already in error state, make sure to handle errors appropriately.")
        }
    }

    /// If we're "expecting a normal response" then we aren't waiting for a continuation request. However, the
    /// command we want to send may require a continuation itself. We begin by writing the command to
    /// an encode buffer to isolate any required continuations, and then send every chunk until we run out of chunks
    /// to send, or we find a chunk that requires a continuation request.
    private mutating func sendNextCommand_expectingNormalResponse(
        command: CommandStreamPart,
        promise: P?
    ) throws -> SendableChunks {
        guard case .expectingNormalResponse = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }

        switch command {
        case .idleDone, .continuationResponse:
            // These can only arrive here if a malformed or forwarded command is fed to the state
            // machine out of context (e.g. a spurious `.continuationResponse` parsed from
            // untrusted bytes). Throw rather than crash the process.
            throw InvalidCommandForState(command)
        case .tagged(let tc):
            return try self.sendTaggedCommand(tc, promise: promise)
        case .append(let ac):
            return try self.sendAppendCommand(ac, promise: promise)
        }
    }

    /// When idle we need to first defer to the idle state machine to make sure we can send the
    /// the next part of the authentication. If we can, then just send the message. There's no need
    /// to wait for a continuation request.
    private mutating func sendNextCommand_idle(
        command: CommandStreamPart,
        promise: P?
    ) throws -> SendableChunks {
        guard case .idle(var idleStateMachine) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }

        try idleStateMachine.sendCommand(command)
        self.state = .expectingNormalResponse
        var context = ActiveEncodeContext(buffer: self.makeEncodeBuffer(command), promise: promise, tag: nil)
        let (chunk, nextStep) = context.nextChunk()
        precondition(chunk.shouldSucceedPromise && nextStep == .proceed)
        return .init(chunks: [chunk], nextContext: nil)
    }

    /// When authenticating we need to first defer to the authentication state machine to make sure
    /// can send the next part of the authentication. If we can, then just send the message. There's
    /// no need to wait for a continuation request.
    private mutating func sendNextCommand_authenticating(
        command: CommandStreamPart,
        promise: P?
    ) throws -> SendableChunks {
        guard case .authenticating(var authenticatingStateMachine) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        guard case .continuationResponse(let data) = command else {
            throw InvalidCommandForState(command)
        }

        try authenticatingStateMachine.sendCommand(command)
        self.state = .authenticating(authenticatingStateMachine)
        var context = ActiveEncodeContext(
            buffer: self.makeEncodeBuffer(.continuationResponse(data)),
            promise: promise,
            tag: nil
        )
        let (chunk, nextStep) = context.nextChunk()
        precondition(chunk.shouldSucceedPromise && nextStep == .proceed)
        return .init(chunks: [chunk], nextContext: nil)
    }

    /// When appending we need to first defer to the appending state machine to see if we can actually
    /// send a command given our current state. If we can then we need to check what kind of command
    /// is being sent. If we're beginning an append or catenation then we need to wait for a continuation
    /// request, otherwise we can send the command and continue.
    private mutating func sendNextCommand_appending(
        command: CommandStreamPart,
        promise: P?
    ) throws -> SendableChunks? {
        guard case .appending(var appendingStateMachine) = self.state
        else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        guard case .append(let command) = command else {
            throw InvalidCommandForState(command)
        }

        // If we're pending a continuation (e.g. after sending a message literal header)
        // then we can't write the command yet.
        guard !appendingStateMachine.isWaitingForContinuationRequest else {
            return nil
        }

        // Workaround: Using non-synchronizing literals is broken for APPEND.
        var encodingOptions = self.encodingOptions.encodingOptions
        encodingOptions.useSynchronizingLiteral = true
        encodingOptions.useNonSynchronizingLiteralPlus = false
        encodingOptions.useNonSynchronizingLiteralMinus = false

        var encodeBuffer = CommandEncodeBuffer(
            options: encodingOptions,
            encodedAtLeastOneCatenateElement: appendingStateMachine.hasCatenatedAtLeastOneObject,
            loggingMode: false
        )
        encodeBuffer.writeCommandStream(.append(command))

        try appendingStateMachine.sendCommand(.append(command))
        var context = ActiveEncodeContext(buffer: encodeBuffer, promise: promise, tag: appendingStateMachine.tag)
        let (chunk, nextStep) = context.nextChunk()
        return .init(
            chunks: [self.handOutAppendChunk(chunk, nextStep, context: context, append: appendingStateMachine)],
            nextContext: nil
        )
    }
}
