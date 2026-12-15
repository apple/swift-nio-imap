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

/// The error a write fails with because the connection failed.
///
/// The error that failed the connection reaches `errorCaught`, and the write it concerns, if any.
/// Every other pending or later write fails with this payload-free error instead: the original may
/// hold credentials or the server's bytes. Exceptions:
/// - When the channel goes inactive, pending writes fail with `ChannelError.ioOnClosedChannel`.
/// - Writes already handed to NIO unflushed fail with the error the channel's close gives them.
public struct InvalidClientState: Error, Hashable {
    public init() {}
}

extension InvalidClientState: CustomStringConvertible {
    /// A fixed message; the error has no payload.
    public var description: String {
        "The connection failed."
    }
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
        @available(*, deprecated, message: "No longer produced: the handler drops input after the connection fails.")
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

/// Namespace for the per-command state machines in ``ClientStateMachine``'s state. Outside it because
/// they don't depend on its promise token.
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
///     3. completions  succeed / fail promises
///     4. forward      the response or continuation request just read
///     5. fault        fired, then the channel closes
/// ```
///
/// The state machine owns every promise from `sendCommand` until an effect completes it, exactly once.
/// Parts wait in one queue, in write order. ``drain(_:into:)`` is the only way out of it, and stops
/// at a part awaiting `+`:
///
/// ```
///   sendCommand ──▶ queue ──drain(.all)──────────────────────────▶ writes
///   flush, `+`, response ──drain(.flushed): up to the flush mark──▶ writes
/// ```
///
/// Any failure fails the connection: a part the state forbids (a client bug), a server protocol
/// violation, a parse error, `.fatal`, the channel closing. The teardown fails every promise still
/// owned (the pending literal's, the queue's, and those of chunks collected but not yet returned,
/// which are dropped), moves to `.error`, and reports a fault at most once. After that, input is
/// dropped and writes fail with ``InvalidClientState``.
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
        /// A connection fault, fired last. At most one per connection.
        var fault: Fault? = nil
    }

    /// What failed the connection: a rejected part, or the server violating the protocol.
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
        /// The connection failed. Any fault fires separately, once.
        case fail(P?, any Error)
    }

    /// How far ``drain(_:into:)`` dequeues.
    enum DrainLimit {
        /// Up to the mark `flush()` set, plus a `DONE` absorbed for a rejected IDLE.
        case flushed
        /// Everything: `sendCommand` writes in write order, unflushed; the channel flushes later.
        case all
    }

    /// Whether a teardown reports its error as the ``Effects/fault``.
    private enum FaultReport {
        case fire
        /// The caller reports it, e.g. a parse error, or there's nothing to report, e.g. `.fatal`.
        case silent
    }

    /// What sending one dequeued part gives.
    private enum Sent {
        case write(OutgoingChunk<P>)
        /// Nothing to write, e.g. `DONE` for an IDLE the server rejected: the promise succeeds.
        case absorbed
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
    /// Parts written but not sent, in write order. `flush()` marks how far ``DrainLimit/flushed`` goes.
    private var queuedCommands: MarkedCircularBuffer<(CommandStreamPart, P?)> = Self.makeQueue()

    private static var initialQueueCapacity: Int { 16 }

    private static func makeQueue() -> MarkedCircularBuffer<(CommandStreamPart, P?)> {
        .init(initialCapacity: Self.initialQueueCapacity)
    }

    init(encodingOptions: IMAPClientHandler.EncodingOptions) {
        self.encodingOptions = ClientEncodingOptions(
            userOptions: encodingOptions
        )
    }

    /// Tells the state machine that a continuation request has been received from the network. Its
    /// effects write the parts the request released.
    mutating func receiveContinuationRequest(_ req: ContinuationRequest) -> Effects {
        guard !self.hasFailed else { return Effects() }
        do {
            return try self._receiveContinuationRequest(req)
        } catch {
            return self.tearingDown(error, culprit: .pendingLiteral, report: .fire)
        }
    }

    /// Throws before mutating, so that a teardown finds the state as the input found it.
    private mutating func _receiveContinuationRequest(_ req: ContinuationRequest) throws -> Effects {
        switch self.state {
        case .appending:
            return try self.receiveContinuationRequest_appending(request: req)
        case .appendingLiteral:
            return self.receiveContinuationRequest_appendingLiteral()
        case .expectingLiteralContinuationRequest:
            return self.receiveContinuationRequest_expectingLiteralContinuationRequest(request: req)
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
        guard !self.hasFailed else { return Effects() }
        do {
            return try self._receiveResponse(response)
        } catch {
            return self.tearingDown(error, culprit: .pendingLiteral, report: .fire)
        }
    }

    /// Throws before mutating `state`, so that a teardown finds the pending literal's context.
    private mutating func _receiveResponse(_ response: Response) throws -> Effects {
        var effects = Effects(forward: .response)
        if case .fatal = response {
            // The server is closing the connection, whatever the state: forward its reason, and fail
            // what's pending with what a write after this would get. `ResponseDecoder` never produces
            // `.fatal`: it parses `* BYE` as `.untagged(.conditionalState(.bye))`.
            self.tearDown(InvalidClientState(), culprit: .none, report: .silent, effects: &effects)
            return effects
        }
        if let tag = response.tag {
            // A tag is active from its write on, but a part still queued hasn't been sent: the server
            // can't answer it.
            guard !self.isQueued(tag), self.activeCommandTags.remove(tag) != nil else {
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
                // A `DONE` for it has nothing to end: the drain absorbs one.
                self.state = .idleRejected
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
            // the rest of the part on the next `+`. The teardown fails the part's promise.
            switch try appendStateMachine.receiveResponse(response) {
            case .continueAppending:
                break
            case .doneAppending:
                throw UnexpectedResponse(kind: .appendWithPendingContinuation)
            }
            self.state = .appendingLiteral(appendStateMachine, context)
        case .error:
            preconditionFailure("Input after the connection failed is dropped")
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
                // Completing the command whose literal awaits `+` rejects the literal (RFC 3501 §7.5); the
                // teardown fails its promise. Other commands may complete.
                if case .expectingLiteralContinuationRequest(let context) = self.state, tagged.tag == context.tag {
                    throw UnexpectedResponse(kind: .taggedWhileExpectingContinuationRequest)
                }
            case .fatal:
                preconditionFailure("Handled before the state")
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
        self.drain(.flushed, into: &effects)
        return effects
    }

    /// Tells the state machine that the client would like to send a command. Its effects write every
    /// queued part that can go out, flushed or not, in write order; the user's flush sends them.
    ///
    /// A part the state forbids, e.g. a duplicate tag, or `DONE` outside IDLE, is a client bug: it fails
    /// the connection. Once the connection failed, `promise` fails with ``InvalidClientState`` and
    /// nothing fires.
    mutating func sendCommand(_ command: CommandStreamPart, promise: P? = nil) -> Effects {
        guard !self.hasFailed else { return Effects(completions: [.fail(promise, InvalidClientState())]) }

        // Validated before queueing, so that the teardown doesn't fail the promise twice.
        if let tag = command.tag {
            guard self.activeCommandTags.insert(tag).inserted else {
                var effects = Effects()
                self.tearDown(
                    DuplicateCommandTag(tag: tag),
                    culprit: .rejected(promise),
                    report: .fire,
                    effects: &effects
                )
                return effects
            }
        }
        self.queuedCommands.append((command, promise))
        var effects = Effects()
        self.drain(.all, into: &effects)
        return effects
    }

    /// Mark the back of the current command queue, and write up to and including
    /// this point next time we receive a continuation request or send a command.
    /// Note that we might not actually reach the mark as we may encounter a command
    /// that requires a continuation request.
    ///
    /// Its effects write what can be written right away: commands a continuation request released
    /// before they were flushed, e.g. a `DONE` written before the server's `+`, but flushed after it.
    mutating func flush() -> Effects {
        guard !self.hasFailed else { return Effects() }
        self.queuedCommands.mark()
        var effects = Effects()
        self.drain(.flushed, into: &effects)
        return effects
    }

    /// Fails every promise of a write that hasn't completed yet with `ChannelError.ioOnClosedChannel`.
    mutating func channelInactive() -> Effects {
        guard !self.hasFailed else { return Effects() }
        let error = ChannelError.ioOnClosedChannel
        return self.tearingDown(error, culprit: .none, bystanderError: error, report: .silent)
    }

    /// Fails the connection with `error`, e.g. a parse error, which the caller reports. Fails every
    /// promise of a write that hasn't completed yet with ``InvalidClientState``: `error` may carry the
    /// server's bytes. Does nothing if the connection already failed.
    mutating func failConnection(_ error: any Error) -> Effects {
        guard !self.hasFailed else { return Effects() }
        return self.tearingDown(error, culprit: .none, report: .silent)
    }

    /// Whether the connection failed. The handler then drops input, writes and flushes nothing, and,
    /// if it fired the failure, closes the channel. After `.fatal`, which it doesn't fire, the server
    /// closes it.
    var hasFailed: Bool {
        guard case .error = self.state else { return false }
        return true
    }

    private mutating func tearingDown(
        _ error: any Error,
        culprit: Culprit,
        bystanderError: any Error = InvalidClientState(),
        report: FaultReport
    ) -> Effects {
        var effects = Effects()
        self.tearDown(error, culprit: culprit, bystanderError: bystanderError, report: report, effects: &effects)
        return effects
    }

    /// The promise a teardown fails with the error itself. Every other promise fails with a payload-free
    /// error: the error may carry credentials, e.g. a rejected `AUTHENTICATE` response, or the server's
    /// bytes, e.g. a parse error.
    private enum Culprit {
        /// The rejected part's, held by no one else.
        case rejected(P?)
        /// The literal's awaiting `+` when the server broke the protocol.
        case pendingLiteral
        /// None, e.g. for a parse error.
        case none
    }

    /// Fails the connection with `error`, completing every promise still owned exactly once:
    ///
    /// - the chunks collected in `effects`, which are dropped, not written. Each would have completed
    ///   its promise: a chunk awaiting `+` ends the drain, so no rejection follows it.
    /// - the rejected part's, if `culprit` is one.
    /// - the pending literal's, and every queued part's.
    ///
    /// The culprit's fails with `error`, every other one with `bystanderError`. `effects` keeps its other
    /// completions (an absorbed `DONE` did succeed) and what it forwards.
    private mutating func tearDown(
        _ error: any Error,
        culprit: Culprit,
        bystanderError: any Error = InvalidClientState(),
        report: FaultReport,
        effects: inout Effects
    ) {
        for chunk in effects.writes {
            assert(chunk.shouldSucceedPromise, "A chunk awaiting `+` ends the drain; nothing is torn down after it")
            guard let promise = chunk.promise else { continue }
            effects.completions.append(.fail(promise, bystanderError))
        }
        effects.writes.removeAll()
        if case .rejected(let rejected?) = culprit {
            effects.completions.append(.fail(rejected, error))
        }
        let pendingLiteralPromise = self.state.pendingLiteralPromise
        if let pendingLiteralPromise {
            let literalError: any Error
            switch culprit {
            case .pendingLiteral: literalError = error
            case .rejected, .none: literalError = bystanderError
            }
            effects.completions.append(.fail(pendingLiteralPromise, literalError))
        }
        for case (_, let promise?) in self.queuedCommands {
            effects.completions.append(.fail(promise, bystanderError))
        }
        // Replaced: `MarkedCircularBuffer` has no `removeAll`.
        self.queuedCommands = Self.makeQueue()
        self.activeCommandTags.removeAll()
        self.state = .error

        switch report {
        case .fire:
            effects.fault = Fault(error: error, orphanedPromise: pendingLiteralPromise)
        case .silent:
            break
        }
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
    /// The promise of a part whose literal awaits `+`, which only its context holds.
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
        var effects = Effects(forward: .continuationRequest)
        self.drain(.flushed, into: &effects)
        return effects
    }

    private mutating func receiveContinuationRequest_appendingLiteral() -> Effects {
        guard case .appendingLiteral(let appendingStateMachine, var context) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        let (next, nextStep) = context.nextChunk()
        let chunk = self.handOutAppendChunk(next, nextStep, context: context, append: appendingStateMachine)
        var effects = Effects(writes: [chunk], forward: .continuationRequest)
        // Sends what follows, unless another literal in the part awaits `+`.
        self.drain(.flushed, into: &effects)
        return effects
    }

    private mutating func receiveContinuationRequest_expectingLiteralContinuationRequest(
        request: ContinuationRequest
    ) -> Effects {
        guard case .expectingLiteralContinuationRequest(var context) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        let chunk = context.nextChunk().chunk
        var effects = Effects(writes: [chunk], forward: .continuationRequest)
        guard chunk.shouldSucceedPromise else {
            // Another literal follows: wait for its `+`.
            self.state = .expectingLiteralContinuationRequest(context)
            return effects
        }
        // The drain leaves the state of what it sent last, e.g. `.appending` for an APPEND released here.
        self.state = .expectingNormalResponse
        self.drain(.flushed, into: &effects)
        return effects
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
        var effects = Effects(forward: .idleStarted)
        self.drain(.flushed, into: &effects)
        return effects
    }
}

// MARK: - Drain

extension ClientStateMachine {
    /// Sends queued parts, oldest first, up to `limit`, until one waits for `+`. The only way out of the
    /// queue, so every part dequeued is written, absorbed, or fails the connection.
    ///
    /// A part the state forbids is a client bug: the teardown drops the writes collected in `effects`
    /// and fails their promises along with all others. Known and accepted: a part valid in the current
    /// state may belong to another command, e.g. a late `DONE` for a rejected IDLE ends a newer IDLE.
    private mutating func drain(_ limit: DrainLimit, into effects: inout Effects) {
        while !self.isWaitingForContinuationRequest, !self.queuedCommands.isEmpty, self.mayDequeue(limit) {
            let (part, promise) = self.queuedCommands.removeFirst()
            do {
                switch try self.send(part, promise: promise) {
                case .write(let chunk):
                    effects.writes.append(chunk)
                case .absorbed:
                    effects.completions.append(.succeed(promise))
                }
            } catch {
                self.tearDown(error, culprit: .rejected(promise), report: .fire, effects: &effects)
                return
            }
        }
    }

    /// Whether the command tagged `tag` waits in the queue, unsent.
    private func isQueued(_ tag: Command.Tag) -> Bool {
        guard !self.queuedCommands.isEmpty else { return false }
        // Linear per tagged response; fine, as the queue is empty except while blocked on `+`.
        return self.queuedCommands.contains { $0.0.tag == tag }
    }

    /// Whether the part heading the queue goes out within `limit`. A `DONE` absorbed for a rejected
    /// IDLE needn't wait for the flush: it writes nothing.
    private func mayDequeue(_ limit: DrainLimit) -> Bool {
        switch limit {
        case .all:
            return true
        case .flushed:
            guard !self.queuedCommands.hasMark else { return true }
            guard case .idleRejected = self.state else { return false }
            return self.queuedCommands.first?.0 == .idleDone
        }
    }

    /// Sends one dequeued part: moves to the state that follows it. Throws before mutating anything.
    private mutating func send(_ command: CommandStreamPart, promise: P?) throws -> Sent {
        switch self.state {
        case .expectingNormalResponse:
            return try .write(self.sendNextCommand_expectingNormalResponse(command: command, promise: promise))
        case .idleRejected:
            // The server rejected the IDLE this DONE would end, so there's nothing to write. Any other
            // part ends the tolerance for a late DONE: one behind it is out of context.
            guard command != .idleDone else {
                self.state = .expectingNormalResponse
                return .absorbed
            }
            return try .write(self.sendNextCommand_expectingNormalResponse(command: command, promise: promise))
        case .idle:
            return try .write(self.sendNextCommand_idle(command: command, promise: promise))
        case .authenticating:
            return try .write(self.sendNextCommand_authenticating(command: command, promise: promise))
        case .appending:
            return try .write(self.sendNextCommand_appending(command: command, promise: promise))
        case .expectingLiteralContinuationRequest, .appendingLiteral, .error:
            preconditionFailure("The drain doesn't dequeue in \(self.state)")
        }
    }
}

// MARK: - Send

extension ClientStateMachine {
    private mutating func sendTaggedCommand(
        _ command: TaggedCommand,
        promise: P?
    ) throws -> OutgoingChunk<P> {
        let buffer = self.makeEncodeBuffer(.tagged(command))
        var context = ActiveEncodeContext(buffer: buffer, promise: promise, tag: command.tag)

        switch command.command {
        case .idleStart:
            try self.guardAgainstMultipleRunningCommands(command)
            self.state = .idle(Idle(tag: command.tag))
            return context.nextChunk().chunk
        case .authenticate:
            try self.guardAgainstMultipleRunningCommands(command)
            self.state = .authenticating(Authentication())
            return context.nextChunk().chunk
        default:
            let chunk = context.nextChunk().chunk

            // if we're meant to succeed the promise then there can't be any next context
            guard chunk.shouldSucceedPromise else {
                self.state = .expectingLiteralContinuationRequest(context)
                return chunk
            }
            precondition(context.isDrained)
            self.state = .expectingNormalResponse
            return chunk
        }
    }

    private mutating func sendAppendCommand(
        _ command: AppendCommand,
        promise: P?
    ) throws -> OutgoingChunk<P> {
        guard let tag = command.tag else {
            throw UnexpectedAppendCommand()
        }

        // no other commands can be running when we start appending
        let buffer = self.makeEncodeBuffer(.append(command))
        var context = ActiveEncodeContext(buffer: buffer, promise: promise, tag: tag)
        let (chunk, nextStep) = context.nextChunk()
        return self.handOutAppendChunk(chunk, nextStep, context: context, append: Append(tag: tag))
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

    /// If we're "expecting a normal response" then we aren't waiting for a continuation request. However, the
    /// command we want to send may require a continuation itself. We begin by writing the command to
    /// an encode buffer to isolate any required continuations, and send its first chunk. Also after a
    /// rejected IDLE: the part ends the tolerance for a late `DONE`.
    private mutating func sendNextCommand_expectingNormalResponse(
        command: CommandStreamPart,
        promise: P?
    ) throws -> OutgoingChunk<P> {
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
    ) throws -> OutgoingChunk<P> {
        guard case .idle(var idleStateMachine) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }

        try idleStateMachine.sendCommand(command)
        self.state = .expectingNormalResponse
        var context = ActiveEncodeContext(buffer: self.makeEncodeBuffer(command), promise: promise, tag: nil)
        let (chunk, nextStep) = context.nextChunk()
        precondition(chunk.shouldSucceedPromise && nextStep == .proceed)
        return chunk
    }

    /// When authenticating we need to first defer to the authentication state machine to make sure
    /// can send the next part of the authentication. If we can, then just send the message. There's
    /// no need to wait for a continuation request.
    private mutating func sendNextCommand_authenticating(
        command: CommandStreamPart,
        promise: P?
    ) throws -> OutgoingChunk<P> {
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
        return chunk
    }

    /// When appending we need to first defer to the appending state machine to see if we can actually
    /// send a command given our current state. If we can then we need to check what kind of command
    /// is being sent. If we're beginning an append or catenation then we need to wait for a continuation
    /// request, otherwise we can send the command and continue. The drain doesn't dequeue while the
    /// APPEND waits for `+`.
    private mutating func sendNextCommand_appending(
        command: CommandStreamPart,
        promise: P?
    ) throws -> OutgoingChunk<P> {
        guard case .appending(var appendingStateMachine) = self.state
        else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        guard case .append(let command) = command else {
            throw InvalidCommandForState(command)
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

        // After encoding, which reads `hasCatenatedAtLeastOneObject` from before this part.
        try appendingStateMachine.sendCommand(.append(command))
        var context = ActiveEncodeContext(buffer: encodeBuffer, promise: promise, tag: appendingStateMachine.tag)
        let (chunk, nextStep) = context.nextChunk()
        return self.handOutAppendChunk(chunk, nextStep, context: context, append: appendingStateMachine)
    }
}
