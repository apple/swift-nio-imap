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

/// The server sent `BYE`, so the client writes nothing more (RFC 3501 §7.1.5).
///
/// `IMAPClientHandler` fails a write with this error if, when `BYE` arrived, it was waiting for `+`
/// or queued behind a write that was, or if it was written after `BYE`. Writes already passed to the
/// channel before `BYE` still go out on the next flush. Responses are still forwarded, e.g. the
/// tagged `OK` for `LOGOUT`.
public struct ServerSentBye: Error, Hashable, Sendable {
    /// The text of the server's `BYE`, e.g. `Autologout; idle for too long`.
    public var text: ResponseText

    public init(text: ResponseText) {
        self.text = text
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
        /// The server already sent `BYE`.
        case afterBye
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

struct OutgoingChunk: Equatable {
    var bytes: IMAPBufferList
    var promise: EventLoopPromise<Void>?
    var shouldSucceedPromise: Bool

    static func == (lhs: OutgoingChunk, rhs: OutgoingChunk) -> Bool {
        lhs.shouldSucceedPromise == rhs.shouldSucceedPromise && lhs.bytes == rhs.bytes
            && lhs.promise?.futureResult === rhs.promise?.futureResult
    }
}

/// What the handler does for a command part the state machine released.
enum OutboundAction: Equatable {
    /// Write the chunk.
    case write(OutgoingChunk)
    /// Succeed the promise without writing anything: the part has nothing left to do on the wire,
    /// e.g. `DONE` for an `IDLE` the server rejected.
    case succeed(EventLoopPromise<Void>?)

    static func == (lhs: OutboundAction, rhs: OutboundAction) -> Bool {
        switch (lhs, rhs) {
        case (.write(let lhs), .write(let rhs)):
            lhs == rhs
        case (.succeed(let lhs), .succeed(let rhs)):
            lhs?.futureResult === rhs?.futureResult
        case (.write, _), (.succeed, _):
            false
        }
    }

    /// The chunk to write, or `nil` if this is not a write.
    var chunk: OutgoingChunk? {
        guard case .write(let chunk) = self else { return nil }
        return chunk
    }
}

/// What the handler does after a response: like ``OutboundAction``, plus failing parts dropped on `BYE`.
enum ResponseAction: Equatable {
    /// Write the chunk, e.g. a command queued behind a `DONE` for a rejected `IDLE`.
    case write(OutgoingChunk)
    /// Succeed the promise without writing anything, e.g. a held `DONE` for a rejected `IDLE`.
    case succeed(EventLoopPromise<Void>?)
    /// Fail the promise of a part that won't be written because the server sent `BYE`. The handler
    /// does so once it forwarded the responses read with the `BYE`.
    case failAfterBye(EventLoopPromise<Void>, ServerSentBye)

    static func == (lhs: ResponseAction, rhs: ResponseAction) -> Bool {
        switch (lhs, rhs) {
        case (.write(let lhs), .write(let rhs)):
            lhs == rhs
        case (.succeed(let lhs), .succeed(let rhs)):
            lhs?.futureResult === rhs?.futureResult
        case (.failAfterBye(let lhsPromise, let lhsError), .failAfterBye(let rhsPromise, let rhsError)):
            lhsPromise.futureResult === rhsPromise.futureResult && lhsError == rhsError
        case (.write, _), (.succeed, _), (.failAfterBye, _):
            false
        }
    }

    /// The chunk to write, or `nil` if this is not a write.
    var chunk: OutgoingChunk? {
        guard case .write(let chunk) = self else { return nil }
        return chunk
    }
}

// TODO: See note below.
// This state machine could potentially be improved by
// splitting into 2. One that manages command logic
// (can this command be sent), and one that handles
// continuation logic once a command has been given the
// ok.
struct ClientStateMachine {
    struct ActiveEncodeContext: Equatable {
        private var buffer: CommandEncodeBuffer
        private var promise: EventLoopPromise<Void>?

        /// The chunk after the one handed out last, taken from `buffer` one early to tell whether that
        /// one was the command's last; see ``isDrained``.
        private var upcoming: CommandEncodeBuffer.Chunk?

        init(buffer: CommandEncodeBuffer, promise: EventLoopPromise<Void>?) {
            self.buffer = buffer
            self.promise = promise
            self.upcoming = self.buffer.nextChunk()
        }

        mutating func drop() -> EventLoopPromise<Void>? {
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
        mutating func nextChunk() -> (chunk: OutgoingChunk, nextStep: CommandEncodeBuffer.NextStep) {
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

        static func == (
            lhs: ClientStateMachine.ActiveEncodeContext,
            rhs: ClientStateMachine.ActiveEncodeContext
        ) -> Bool {
            lhs.buffer == rhs.buffer && lhs.upcoming == rhs.upcoming
                && lhs.promise?.futureResult == rhs.promise?.futureResult
        }
    }

    enum ContinuationRequestAction: Equatable {
        case sendChunks([OutgoingChunk])
        /// Write the chunks — a `DONE` held back for the confirmation, and what was queued
        /// behind it — then forward `.idleStarted`.
        case fireIdleStarted([OutgoingChunk])
        case fireAuthenticationChallenge
    }

    enum State: Equatable {
        /// We're expecting either a tagged or untagged response
        case expectingNormalResponse

        /// We're in some part of the idle flow
        case idle(ClientStateMachine.Idle)

        /// The server rejected IDLE instead of confirming it. Like `.expectingNormalResponse`,
        /// except that the `DONE` the client may still send for that IDLE is absorbed: it has
        /// nothing to end. The next command sent leaves this state.
        case idleRejected

        /// We're in some part of the authentication flow
        case authenticating(ClientStateMachine.Authentication)

        /// We're in some part of the appending flow
        case appending(ClientStateMachine.Append)

        /// An append part holds a synchronizing literal before its end, e.g. the mailbox in
        /// `A1 APPEND {2}\r\nå`. Waiting for `+` before sending the rest of the part. Also a
        /// zero-length literal that ends the part, e.g. an empty mailbox as `{0}\r\n`.
        case appendingLiteral(ClientStateMachine.Append, ActiveEncodeContext)

        /// We've sent a command that requires a continuation request
        /// for example `A1 LOGIN {1}\r\n\\ {1}\r\n\\`, and
        /// we're waiting for the continuation request from the server
        /// before sending another chunk.
        case expectingLiteralContinuationRequest(ActiveEncodeContext)

        /// The server sent `BYE` (RFC 3501 §7.1.5), with this text. Responses are still accepted,
        /// e.g. LOGOUT's tagged OK, but nothing more is written: parts written later fail with
        /// ``ServerSentBye``. Not left on `channelInactive()`, so that responses read with the `BYE`
        /// are still accepted if a callback closes the channel.
        case byeReceived(ResponseText)

        /// An error has occurred and the connection should
        /// now be closed.
        case error
    }

    var encodingOptions: ClientEncodingOptions

    var state: State = .expectingNormalResponse
    private var activeCommandTags: Set<Command.Tag> = []
    // We mark where we should write up to at the next opportunity
    // using the `flush` method called from the channel handler.
    private var queuedCommands: MarkedCircularBuffer<(CommandStreamPart, EventLoopPromise<Void>?)> = .init(
        initialCapacity: 16
    )

    init(encodingOptions: IMAPClientHandler.EncodingOptions) {
        self.encodingOptions = ClientEncodingOptions(
            userOptions: encodingOptions
        )
    }

    /// Tells the state machine that a continuation request has been received from the network.
    /// Returns the next batch of chunks to write.
    mutating func receiveContinuationRequest(_ req: ContinuationRequest) throws -> ContinuationRequestAction {
        do {
            return try self._receiveContinuationRequest(req)
        } catch {
            self.state = .error
            throw error
        }
    }

    private mutating func _receiveContinuationRequest(_ req: ContinuationRequest) throws -> ContinuationRequestAction {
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
        case .byeReceived:
            // The server won't read what `+` asks for.
            throw UnexpectedContinuationRequest(kind: .afterBye)
        case .expectingNormalResponse, .idleRejected, .error:
            throw UnexpectedContinuationRequest(kind: .normal)
        }
    }

    /// Tells the state machine that some response has been received. Returns what to do for the
    /// command parts the response released, e.g. those queued behind a `DONE` for an IDLE the
    /// server rejected.
    mutating func receiveResponse(_ response: Response) throws -> [ResponseAction] {
        do {
            return try self._receiveResponse(response)
        } catch {
            self.state = .error
            throw error
        }
    }

    mutating func _receiveResponse(_ response: Response) throws -> [ResponseAction] {
        if let tag = response.tag {
            guard self.activeCommandTags.remove(tag) != nil else {
                throw UnexpectedResponse(
                    kind: .commandCompletionWithUnknownTag(tag: tag)
                )
            }
        }

        // Checked before the substates: BYE ends any flow, e.g. an IDLE awaiting its `+`.
        if let byeText = response.byeText, self.state != .error {
            let error = ServerSentBye(text: byeText)
            let promises = self.dropUnsentParts()
            self.state = .byeReceived(byeText)
            return promises.map { .failAfterBye($0, error) }
        }

        switch self.state {
        case .byeReceived:
            // Nothing is sent anymore, so there's nothing to check the response against.
            break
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
        case .appendingLiteral(var appendStateMachine, var context):
            // The part isn't fully sent, so its tagged response rejects the literal (RFC 3501 §7.5) and
            // `appendStateMachine` throws. `.doneAppending` is unreachable; fail closed rather than send
            // the rest of the part on the next `+`.
            do {
                switch try appendStateMachine.receiveResponse(response) {
                case .continueAppending:
                    break
                case .doneAppending:
                    throw UnexpectedResponse(kind: .appendWithPendingContinuation)
                }
            } catch var error as UnexpectedResponse {
                error.activePromise = context.drop()
                throw error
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
            case .tagged:
                // If we’re expecting a Continuation Request, and we received a command
                // completion, we need to make sure that it didn’t complete the command
                // that we are still in the process of sending. We can’t really do that
                // here due to how ClientStateMachine is structured, but we’ll at least
                // check that there’s _some_ command running.
                if case .expectingLiteralContinuationRequest(var context) = self.state {
                    guard !self.activeCommandTags.isEmpty else {
                        let promise = context.drop()
                        throw UnexpectedResponse(
                            kind: .taggedWhileExpectingContinuationRequest,
                            activePromise: promise
                        )
                    }
                }
            case .fatal:
                // Handled as BYE above.
                break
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
        return []
    }

    /// Tells the state machine that the client would like to send a command.
    /// We then return any chunks that can be written.
    mutating func sendCommand(
        _ command: CommandStreamPart,
        promise: EventLoopPromise<Void>? = nil
    ) throws -> OutboundAction? {
        if case .byeReceived(let byeText) = self.state {
            throw ServerSentBye(text: byeText)
        }
        guard self.acceptsCommands else { throw InvalidClientState() }

        // The server rejected the IDLE this DONE would end, so there's nothing to write.
        if self.state == .idleRejected, command == .idleDone {
            self.state = .expectingNormalResponse
            return .succeed(promise)
        }

        if let tag = command.tag {
            let (inserted, _) = self.activeCommandTags.insert(tag)
            guard inserted else {
                throw DuplicateCommandTag(tag: tag)
            }
        }
        self.queuedCommands.append((command, promise))

        // Sends the oldest queued command; its promise is never completed if that throws. See #858.
        if let result = try self.sendNextCommand() {
            // There can only be one chunk
            // 1. if first has a continuation then we will be in the continuation state
            // 2. if first doesn't have a continuation then there won't be a next chunk
            precondition(result.chunks.count == 1)
            return .write(result.chunks.first!)
        }
        return nil
    }

    /// Mark the back of the current command queue, and write up to and including
    /// this point next time we receive a continuation request or send a command.
    /// Note that we might not actually reach the mark as we may encounter a command
    /// that requires a continuation request.
    ///
    /// Returns what can be written right away: commands a continuation request released before
    /// they were flushed, e.g. a `DONE` written before the server's `+`, but flushed after it.
    mutating func flush() throws -> [OutgoingChunk] {
        self.queuedCommands.mark()
        guard self.acceptsCommands, !self.isWaitingForContinuationRequest, !self.queuedCommands.isEmpty else {
            return []
        }
        do {
            // Promises dequeued before a throw are never completed; see #858.
            return try self.extractSendableChunks().chunks
        } catch {
            self.state = .error
            throw error
        }
    }

    /// Returns all of the promises for the writes that have not yet completed.
    /// These should probably be failed.
    mutating func channelInactive() -> [EventLoopPromise<Void>] {
        let promises = self.dropUnsentParts()
        // Nothing else is sent. After BYE, nothing is sent anyway, and responses still in the read
        // buffer, e.g. LOGOUT's tagged OK, are still accepted.
        if case .byeReceived = self.state {
            return promises
        }
        self.state = .error
        return promises
    }

    /// Drops the part waiting for `+`, and every queued part, and returns their promises in write
    /// order. Queued parts were never sent, so their tags are released; the part waiting for `+` was
    /// partly sent, so the server may still answer it. The caller sets the next state.
    private mutating func dropUnsentParts() -> [EventLoopPromise<Void>] {
        var promises: [EventLoopPromise<Void>] = []
        switch self.state {
        case .expectingLiteralContinuationRequest(var context), .appendingLiteral(_, var context):
            if let promise = context.drop() {
                promises.append(promise)
            }
        case .expectingNormalResponse, .idleRejected, .error, .appending, .authenticating, .idle, .byeReceived:
            break
        }
        while let (part, promise) = self.queuedCommands.popFirst() {
            if let tag = part.tag {
                self.activeCommandTags.remove(tag)
            }
            if let promise {
                promises.append(promise)
            }
        }
        return promises
    }

    /// Whether commands may still be sent: not after an error, nor after the server said `BYE`.
    private var acceptsCommands: Bool {
        switch self.state {
        case .error, .byeReceived:
            false
        case .expectingNormalResponse, .idle, .idleRejected, .authenticating, .appending, .appendingLiteral,
            .expectingLiteralContinuationRequest:
            true
        }
    }
}

// MARK: - Receive

extension ClientStateMachine {
    private mutating func receiveContinuationRequest_appending(
        request: ContinuationRequest
    ) throws -> ContinuationRequestAction {
        guard case .appending(var appendingStateMachine) = self.state
        else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        try appendingStateMachine.receiveContinuationRequest(request)
        self.state = .appending(appendingStateMachine)
        return try .sendChunks(self.extractSendableChunks().chunks)
    }

    private mutating func receiveContinuationRequest_appendingLiteral() throws -> ContinuationRequestAction {
        guard case .appendingLiteral(let appendingStateMachine, var context) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        let (next, nextStep) = context.nextChunk()
        let chunk = self.handOutAppendChunk(next, nextStep, context: context, append: appendingStateMachine)
        guard case .appending = self.state else {
            // Another literal in the same part.
            return .sendChunks([chunk])
        }
        // Promises dequeued before a throw are never completed; see #858.
        return try .sendChunks([chunk] + self.extractSendableChunks().chunks)
    }

    private mutating func receiveContinuationRequest_expectingLiteralContinuationRequest(
        request: ContinuationRequest
    ) throws -> ContinuationRequestAction {
        guard case .expectingLiteralContinuationRequest(let context) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }

        self.state = .expectingNormalResponse
        // Promises dequeued before a throw are never completed; see #858.
        let result = try self.extractSendableChunks(currentContext: context)

        // safe to bang as if we've successfully received a
        // continuation request then MUST be something to send
        if let nextContext = result.nextContext {  // we've found another continuation
            self.state = .expectingLiteralContinuationRequest(nextContext)
        } else {
            self.state = .expectingNormalResponse
        }
        return .sendChunks(result.chunks)
    }

    private mutating func receiveContinuationRequest_authenticating(
        request: ContinuationRequest
    ) throws -> ContinuationRequestAction {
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
        return .fireAuthenticationChallenge
    }

    private mutating func receiveContinuationRequest_idle(
        request: ContinuationRequest
    ) throws -> ContinuationRequestAction {
        guard case .idle(var idleStateMachine) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }

        // A continuation when in idle state means it's been confirmed
        try idleStateMachine.receiveContinuationRequest(request)
        self.state = .idle(idleStateMachine)
        // A DONE held back for the confirmation, and what was queued behind it, can go out now.
        // Promises dequeued before a throw are never completed; see #858.
        return try .fireIdleStarted(self.extractSendableChunks().chunks)
    }

    /// The server rejected IDLE, so a `DONE` for it has nothing to end: drop a held one, and send
    /// what was queued behind it.
    private mutating func idleWasRejected() throws -> [ResponseAction] {
        var actions: [ResponseAction] = []
        if self.queuedCommands.first?.0 == .idleDone {
            let (_, promise) = self.queuedCommands.popFirst()!
            actions.append(.succeed(promise))
            self.state = .expectingNormalResponse
        } else {
            self.state = .idleRejected
        }
        // Promises dequeued before a throw are never completed; see #858.
        return try actions + self.extractSendableChunks().chunks.map(ResponseAction.write)
    }
}

// MARK: - Send

extension ClientStateMachine {
    private mutating func sendTaggedCommand(
        _ command: TaggedCommand,
        promise: EventLoopPromise<Void>?
    ) throws -> SendableChunks {
        guard case .expectingNormalResponse = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }

        let buffer = self.makeEncodeBuffer(.tagged(command))
        var context = ActiveEncodeContext(buffer: buffer, promise: promise)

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
        promise: EventLoopPromise<Void>?
    ) throws -> SendableChunks {
        guard case .expectingNormalResponse = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        guard let tag = command.tag else {
            throw UnexpectedAppendCommand()
        }

        // no other commands can be running when we start appending
        let buffer = self.makeEncodeBuffer(.append(command))
        var context = ActiveEncodeContext(buffer: buffer, promise: promise)
        let (chunk, nextStep) = context.nextChunk()
        return .init(
            chunks: [self.handOutAppendChunk(chunk, nextStep, context: context, append: Append(tag: tag))],
            nextContext: nil
        )
    }

    /// Moves to the state that follows `chunk`, just taken from an APPEND part's `context`, and
    /// returns the chunk to write.
    private mutating func handOutAppendChunk(
        _ chunk: OutgoingChunk,
        _ nextStep: CommandEncodeBuffer.NextStep,
        context: ActiveEncodeContext,
        append: Append
    ) -> OutgoingChunk {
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
        var chunks: [OutgoingChunk]
        var nextContext: ActiveEncodeContext?
    }

    private mutating func extractSendableChunks(currentContext: ActiveEncodeContext? = nil) throws -> SendableChunks {
        var results: [OutgoingChunk] = []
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
        case .expectingNormalResponse, .idleRejected, .authenticating, .byeReceived, .error:
            false
        }
    }

    private mutating func sendNextCommand() throws -> SendableChunks? {
        guard self.acceptsCommands, !isWaitingForContinuationRequest else { return nil }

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
        promise: EventLoopPromise<Void>?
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
        case .error, .byeReceived:
            preconditionFailure("Can't send in state \(self.state); `acceptsCommands` guards this.")
        }
    }

    /// If we're "expecting a normal response" then we aren't waiting for a continuation request. However, the
    /// command we want to send may require a continuation itself. We begin by writing the command to
    /// an encode buffer to isolate any required continuations, and then send every chunk until we run out of chunks
    /// to send, or we find a chunk that requires a continuation request.
    private mutating func sendNextCommand_expectingNormalResponse(
        command: CommandStreamPart,
        promise: EventLoopPromise<Void>?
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
        promise: EventLoopPromise<Void>?
    ) throws -> SendableChunks {
        guard case .idle(var idleStateMachine) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }

        try idleStateMachine.sendCommand(command)
        self.state = .expectingNormalResponse
        var context = ActiveEncodeContext(buffer: self.makeEncodeBuffer(command), promise: promise)
        let (chunk, nextStep) = context.nextChunk()
        precondition(chunk.shouldSucceedPromise && nextStep == .proceed)
        return .init(chunks: [chunk], nextContext: nil)
    }

    /// When authenticating we need to first defer to the authentication state machine to make sure
    /// can send the next part of the authentication. If we can, then just send the message. There's
    /// no need to wait for a continuation request.
    private mutating func sendNextCommand_authenticating(
        command: CommandStreamPart,
        promise: EventLoopPromise<Void>?
    ) throws -> SendableChunks {
        guard case .authenticating(var authenticatingStateMachine) = self.state else {
            preconditionFailure("Invalid state: \(self.state)")
        }
        guard case .continuationResponse(let data) = command else {
            throw InvalidCommandForState(command)
        }

        try authenticatingStateMachine.sendCommand(command)
        self.state = .authenticating(authenticatingStateMachine)
        var context = ActiveEncodeContext(buffer: self.makeEncodeBuffer(.continuationResponse(data)), promise: promise)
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
        promise: EventLoopPromise<Void>?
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
        var context = ActiveEncodeContext(buffer: encodeBuffer, promise: promise)
        let (chunk, nextStep) = context.nextChunk()
        return .init(
            chunks: [self.handOutAppendChunk(chunk, nextStep, context: context, append: appendingStateMachine)],
            nextContext: nil
        )
    }
}

extension Response {
    /// The text of `* BYE`, or of a fatal response; `nil` for any other response.
    fileprivate var byeText: ResponseText? {
        switch self {
        case .untagged(.conditionalState(.bye(let text))), .fatal(let text):
            text
        case .untagged, .fetch, .tagged, .authenticationChallenge, .idleStarted:
            nil
        }
    }
}
