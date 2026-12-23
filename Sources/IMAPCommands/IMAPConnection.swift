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

import Logging
import NIO
import NIOIMAP
import NIOSSL
import Synchronization

/// An async connection to an IMAP server.
///
/// Commands can be sent concurrently using IMAP pipelining.
///
/// ```swift
/// try await IMAPConnection.withConnection(configuration: myConfig) { greeting, connection in
///     // Use connection here.
/// }
/// ```
///
/// Diagnostics go to the task-local `Logger.current`, so wrap the connection in `withLogger(_:)`
/// to direct them:
///
/// ```swift
/// try await withLogger(myLogger) { _ in
///     try await IMAPConnection.withConnection(configuration: myConfig) { greeting, connection in
///         // Use connection here.
///     }
/// }
/// ```
///
/// - Important: IMAP does not tag untagged responses, so while commands are pipelined every
///   untagged `Response` is delivered to _all_ in-flight command handlers (see
///   ``send(_:_:)``). Handlers must act only on the responses they care about.
public final class IMAPConnection: Sendable {
    init(
        configuration: Configuration
    ) {
        self.configuration = configuration
        let id = Self.nextConnectionID.wrappingAdd(1, ordering: .relaxed).oldValue
        self.connectionID = id
        // Captured once, rather than read at each log site: `close(reason:)` and the response
        // streams can be driven from any of the connection's tasks — or from the caller's — and
        // the connection's own diagnostics should not vary with whichever `withLogger` scope
        // happens to be active there.
        var logger = Logger.current
        // An opaque counter, so that lines from concurrent connections can be told apart. The
        // endpoint deliberately does not go in here: a hostname can identify a person, and
        // swift-log has no redaction a library can rely on — `Logger.MetadataValueAttributes`
        // is only honoured by handlers that opt into inspecting it.
        logger[metadataKey: "imap.connection"] = "\(id)"
        self.logger = logger
        self.outboundWriter = OutboundQueue()
    }

    /// Hands out the `imap.connection` identifier that distinguishes each connection's log lines.
    private static let nextConnectionID = Atomic<UInt64>(1)

    let configuration: Configuration
    /// Identifies this connection in log metadata. Not derived from anything user-identifying.
    let connectionID: UInt64
    /// The logger the connection was created in the scope of, tagged with ``connectionID``.
    let logger: Logger
    private let outboundWriter: OutboundQueue
    private let state = Mutex(State())

    /// Logger metadata identifying a command running on this connection.
    ///
    /// Both keys are needed: tags restart at `A1` on every connection, so the tag alone does not
    /// identify a command in an app that has more than one connection open.
    func loggerMetadata(for tag: Tag) -> Logger.Metadata {
        var metadata = tag.loggerMetadata
        metadata["imap.connection"] = "\(connectionID)"
        return metadata
    }

    struct State: Sendable {
        var perCommandResponseStreams = PerCommandResponseStream()
        var greeting: GreetingState = .waiting([])
        /// Set once connected, so the connection can close it after `BYE`.
        var channel: (any Channel)?
        /// Ends the session if commands sent before `BYE` don't complete in time.
        var byeGraceTimer: Scheduled<Void>?
    }

    /// Creates an IMAP connection and runs the given closure.
    ///
    /// The closure can send commands to the connection and receive responses from the server.
    /// Use task groups to pipeline commands concurrently.
    ///
    /// The connection itself runs in a child task while `body` runs in the calling task. As a
    /// result `body` needs to be neither `@Sendable` nor `@escaping`: it can capture and mutate
    /// non-`Sendable` state, and it runs in the caller’s isolation domain.
    ///
    /// The connection closes when the `body` closure returns or throws.
    ///
    /// Connection diagnostics are logged to the task-local `Logger.current`, which the connection
    /// captures for its lifetime. Bind one with `withLogger(_:)` around this call to observe them;
    /// lifecycle and per-command diagnostics are emitted at the `.debug` and `.trace` levels, so
    /// they are suppressed unless the logger's log level admits them.
    ///
    /// - Note: A failing connection does _not_ cancel `body`. Instead, the failure surfaces the
    ///   next time `body` interacts with the connection: pending and subsequent
    ///   ``ResponseStream``s and ``send(_:_:)`` calls fail with the underlying error.
    ///   A `body` that neither returns nor touches the connection again keeps
    ///   `withConnection(configuration:_:)` from returning.
    /// - Throws: ``IMAPConnection/Error`` if the connection cannot be opened, or fails or closes
    ///   before the greeting arrives. Rethrows whatever `body` throws, unchanged.
    /// - Parameters:
    ///   - configuration: Which server to connect to, and how.
    ///   - body: Receives the server's greeting and the open connection. The connection closes
    ///     when this returns or throws.
    /// - Returns: The value `body` returns.
    public static func withConnection<Result>(
        configuration: Configuration,
        _ body: nonisolated(nonsending) (Greeting, IMAPConnection) async throws -> Result
    ) async throws -> Result {
        let connection = IMAPConnection(configuration: configuration)

        return try await withThrowingTaskGroup(
            of: Void.self,
            returning: Result.self
        ) { group in
            // Create a child task that “runs” the connection receiving inbound and sending
            // commands. Its error is never rethrown from here — the group discards the errors
            // of tasks that are still running when this closure returns, and `run(logging:)`
            // reports its failure through `close(reason:)` instead, so that whatever `body`
            // does with the connection next fails with that error.
            group.addTask {
                try await connection.run(logging: configuration.logging)
            }

            // Run the `body` — the caller’s code that sends commands — in _this_ task:
            do {
                // Wait for the greeting:
                let greeting = try await connection.greeting
                let result = try await body(greeting, connection)
                connection.logger.debug("Closing connection after body completed")
                connection.close(reason: .closed)
                group.cancelAll()
                return result
            } catch {
                connection.logger.debug(
                    "Closing connection after body threw",
                    metadata: ["error": "\(error)"]
                )
                connection.close(reason: .failed(error))
                group.cancelAll()
                throw error
            }
        }
    }

    /// Sets the encoding options for commands sent to the server.
    ///
    /// - Throws: ``IMAPConnection/Error`` if the connection fails or is closed.
    public func setEncodingOptions(
        _ new: IMAPClientHandler.EncodingOptions
    ) async throws(Error) {
        try await outboundWriter.setEncodingOptions(new)
    }

    /// Sends the given command to the server.
    ///
    /// The closure receives the `Response` values the server produces while the command
    /// runs, up to and including the `TaggedResponse` for this command.
    ///
    /// - Important: IMAP does not associate untagged responses with a particular command.
    ///   Every untagged `Response` the server emits while _any_ command is in flight is
    ///   delivered to _all_ in-flight command handlers — and some untagged responses are
    ///   unsolicited and belong to no command at all. Only the final `TaggedResponse`
    ///   (which `waitForCompletion()` waits for) is specific to this command. This is
    ///   inherent to the protocol and how pipelining works; when you send commands
    ///   concurrently, each handler must inspect only the responses it actually cares about.
    /// - Note: The handler runs with the command's tag bound to the task-local logger, so
    ///   anything it logs through `Logger.current` carries `imap.tag` and `imap.connection`
    ///   metadata keys.
    /// - Throws: ``IMAPConnection/Error`` if the connection fails or is closed before the
    ///   command completes. Rethrows whatever `handler` throws, unchanged — a handler error is
    ///   never wrapped. A `NO` or `BAD` from the server is not an error at all: it reaches
    ///   `handler` as the command's `TaggedResponse`.
    /// - Parameters:
    ///   - command: The command to send.
    ///   - handler: Receives the command's ``Tag`` and the responses the server sends while it
    ///     runs.
    /// - Returns: The value `handler` returns.
    public func send<Result>(
        _ command: Command,
        _ handler: nonisolated(nonsending) (Tag, ResponseStream) async throws -> Result
    ) async throws -> Result {
        let (tag, responseStream) = try state.withLock { state in
            state.perCommandResponseStreams.makeTagAndResponseStream()
        }.get()

        try await write(command, tag: tag)

        return try await withLogger(mergingMetadata: loggerMetadata(for: tag)) { _ in
            try await handler(tag, ResponseStream(underlying: responseStream))
        }
    }

    /// Sends an `IDLE` command to the server.
    ///
    /// The handler receives the `Response` values the server produces while idling. Returning
    /// from the handler ends the `IDLE`: `sendIdle(_:)` then sends `DONE`, held until the server's
    /// `+` if the handler returns earlier. If the server rejects the `IDLE` instead, its tagged
    /// response ends the stream, and no `DONE` is sent.
    ///
    /// - Important: Otherwise, the command’s `TaggedResponse` only arrives _after_ `DONE`, so the
    ///   handler must not wait for the command to complete — use the stream to observe untagged
    ///   responses and return once you want to stop idling.
    /// - Note: Other commands, including a previous `IDLE` still awaiting its tagged response,
    ///   must not be pending when `sendIdle(_:)` starts, or be sent while it runs (see #858).
    /// - Throws: ``IMAPConnection/Error`` if the connection fails or is closed. Rethrows
    ///   whatever `handler` throws, unchanged; `DONE` is still sent first, on a best-effort basis.
    /// - Parameter handler: Receives the command's ``Tag`` and the responses that arrive while
    ///   idling. Returning ends the `IDLE`.
    /// - Returns: The value `handler` returns.
    public func sendIdle<Result>(
        _ handler: nonisolated(nonsending) (Tag, ResponseStream) async throws -> Result
    ) async throws -> Result {
        let (tag, responseStream) = try state.withLock { state in
            state.perCommandResponseStreams.makeTagAndResponseStream()
        }.get()

        try await write(.idleStart, tag: tag)

        let result: Result
        do {
            result = try await withLogger(mergingMetadata: loggerMetadata(for: tag)) { _ in
                try await handler(tag, ResponseStream(underlying: responseStream))
            }
        } catch {
            // Best-effort: leave IDLE even when the handler fails, so a caller
            // that catches the error and keeps using the connection doesn't
            // leave the server stuck in IDLE. (If the connection is already
            // torn down, this write simply fails and we still rethrow.)
            try? await writeIdleDone(tag: tag)
            throw error
        }
        try await writeIdleDone(tag: tag)
        return result
    }

    /// Sends an `AUTHENTICATE` command to the server.
    ///
    /// Use the ``ContinuationWriter`` to respond to authentication challenges.
    ///
    /// - Throws: ``IMAPConnection/Error`` if the connection fails or is closed before the
    ///   command completes. Rethrows whatever `handler` throws, unchanged — an authentication
    ///   exchange cannot be aborted cleanly, so the connection is closed in that case.
    /// - Parameters:
    ///   - mechanism: The SASL mechanism to authenticate with.
    ///   - initialResponse: The SASL-IR initial response, if the server supports one.
    ///   - handler: Receives the command's ``Tag``, its responses, and a writer for answering
    ///     the server's challenges.
    /// - Returns: The value `handler` returns.
    public func sendAuthenticate<Result>(
        mechanism: AuthenticationMechanism,
        initialResponse: InitialResponse?,
        _ handler: nonisolated(nonsending) (Tag, ResponseStream, borrowing ContinuationWriter) async throws -> Result
    ) async throws -> Result {
        let (tag, responseStream) = try state.withLock { state in
            state.perCommandResponseStreams.makeTagAndResponseStream()
        }.get()

        try await write(.authenticate(mechanism: mechanism, initialResponse: initialResponse), tag: tag)

        do {
            return try await withLogger(mergingMetadata: loggerMetadata(for: tag)) { _ in
                try await handler(
                    tag,
                    ResponseStream(underlying: responseStream),
                    ContinuationWriter(underlying: outboundWriter)
                )
            }
        } catch {
            // There is no clean way to abort an in-progress AUTHENTICATE exchange (the
            // `*` cancellation cannot be expressed through a base64 continuation
            // response), so if the handler fails mid-challenge we close the connection
            // rather than leave it in a half-authenticated state that can't be reused.
            // After `BYE` the session ends on its own; closing now would fail commands still
            // awaiting their tagged response.
            if isByeReceived {
                dropResponseStream(for: tag)
            } else {
                close(reason: .failed(error))
            }
            throw error
        }
    }

    /// Sends an `APPEND` command as a stream to the server.
    ///
    /// The closure writes the message data with the provided ``AppendWriter`` and consumes the
    /// command's responses from the ``ResponseStream``. `APPEND` needs at least one message, and
    /// the command is complete when the closure returns — or as soon as the closure calls
    /// ``AppendWriter/finish()``.
    ///
    /// The server sends the command's `TaggedResponse` only once the command is complete, so a
    /// closure that waits for it finishes the command first:
    ///
    /// ```swift
    /// let tagged = try await connection.append(to: mailbox) { tag, responses, writer in
    ///     try await writer.write(message: message) { messageWriter in
    ///         try await messageWriter.write(messageBytes: bytes)
    ///     }
    ///     try await writer.finish()
    ///     return try await responses.waitForCompletion()
    /// }
    /// ```
    ///
    /// To act on responses while the message data is still going out, read them from a task group
    /// of your own. The ``ResponseStream`` is `Sendable` and the ``AppendWriter`` is not, so the
    /// writer stays in the parent task:
    ///
    /// ```swift
    /// try await connection.append(to: mailbox) { tag, responses, writer in
    ///     try await withThrowingTaskGroup(of: Void.self) { group in
    ///         group.addTask {
    ///             for try await response in responses {
    ///                 print(response)
    ///             }
    ///         }
    ///         try await writer.write(message: message) { messageWriter in
    ///             try await messageWriter.write(messageBytes: bytes)
    ///         }
    ///         try await writer.finish()
    ///     }
    /// }
    /// ```
    ///
    /// ``append(to:writing:reading:)`` is that second form written for you: it takes a
    /// write closure and a `@Sendable` read closure, and runs them concurrently.
    ///
    /// - Warning: The `TaggedResponse` cannot arrive while the command is still open. Waiting for
    ///   it inside the closure without first calling ``AppendWriter/finish()`` — and without
    ///   another task writing concurrently — therefore never returns.
    /// - Note: `APPEND` cannot be pipelined: the protocol only allows the message literals to
    ///   follow the command, so any other command sent on this connection while `append` runs
    ///   is queued and written once the append completes. As with ``send(_:_:)``, the
    ///   stream also delivers untagged responses that belong to other commands, or to no command
    ///   at all; only the `TaggedResponse` is this command's.
    /// - Important: A synchronizing literal cannot be cancelled once begun. If the closure leaves
    ///   the command incomplete — because it throws part-way through, writes no message, or
    ///   begins a message it never finishes — the command cannot be completed, so this method
    ///   closes the connection. It rethrows the closure's error, or throws ``IncompleteAppend``
    ///   if the closure itself succeeded. An error the closure throws _after_ completing the
    ///   command leaves the connection intact, exactly like an error from a
    ///   ``send(_:_:)`` handler.
    /// - Throws: ``IMAPConnection/Error`` if the connection fails or is closed before the
    ///   command completes, or ``IncompleteAppend`` if `body` returns having left the command
    ///   unfinished. Rethrows whatever `body` throws, unchanged.
    /// - Parameters:
    ///   - mailbox: The mailbox to append the message to.
    ///   - body: Writes the message(s) with the provided ``AppendWriter`` and handles the
    ///     command's responses. It also receives the ``Tag`` that identifies this command in the
    ///     `TaggedResponse` completing it.
    /// - Returns: The value `body` returns.
    public func append<Result>(
        to mailbox: MailboxName,
        _ body: nonisolated(nonsending) (Tag, ResponseStream, inout AppendWriter) async throws -> Result
    ) async throws -> Result {
        let (tag, responseStream) = try state.withLock { state in
            state.perCommandResponseStreams.makeTagAndResponseStream()
        }.get()

        // Whether the `APPEND` command was written in full. If it wasn't, the server is still
        // waiting for the rest of it, and no other command can be sent on this connection.
        var didCompleteCommand = false
        do {
            return try await withLogger(mergingMetadata: loggerMetadata(for: tag)) { _ in
                // The `consuming` ownership of the closure parameter is spelled out
                // explicitly: it is otherwise inferred as `borrowing` here, which cannot be
                // handed on to `AppendWriter.withAppendWriter`.
                try await outboundWriter.withAppendWriter {
                    (writer: consuming OutboundQueue.AppendQueueWriter) in
                    try await AppendWriter.withAppendWriter(
                        tag: Command.Tag(tag),
                        appendingTo: mailbox,
                        underlying: writer,
                        didCompleteCommand: &didCompleteCommand
                    ) { innerWriter in
                        try await body(tag, ResponseStream(underlying: responseStream), &innerWriter)
                    }
                }
            }
        } catch {
            // After `BYE` the session ends on its own; closing now would fail commands still
            // awaiting their tagged response.
            guard
                !didCompleteCommand
            else { throw error }
            guard
                !isByeReceived
            else {
                dropResponseStream(for: tag)
                throw error
            }
            // The command was started but never finished. There is no way to abort it — sending
            // anything but the remaining append data would be a protocol violation — so the
            // connection is unusable.
            logger.debug(
                "Closing connection after APPEND was left incomplete",
                metadata: ["error": "\(error)"]
            )
            close(reason: .failed(error))
            throw error
        }
    }

    /// Sends an `APPEND` command as a stream to the server, reading its responses as it writes.
    ///
    /// This is ``append(to:_:)`` with the task group written for you: `write` writes the
    /// message data while `read` concurrently consumes the responses the server sends — including
    /// any that arrive while the message data is still in flight. `read` receives the command's
    /// ``Tag`` and ``ResponseStream`` and returns the result, the same shape
    /// ``send(_:_:)``'s handler has.
    ///
    /// ```swift
    /// let tagged = try await connection.append(
    ///     to: mailbox,
    ///     writing: { tag, writer in
    ///         try await writer.write(message: message) { messageWriter in
    ///             for try await bytes in file {
    ///                 try await messageWriter.write(messageBytes: bytes)
    ///             }
    ///         }
    ///     },
    ///     reading: { tag, responses in
    ///         try await responses.waitForCompletion()
    ///     }
    /// )
    /// ```
    ///
    /// `write` has to write at least one message, and the command completes once it returns — so
    /// `read` can wait for the command's `TaggedResponse`, which arrives after the message data
    /// has gone out in full.
    ///
    /// - Note: `read` runs in a child task, which is why — alone among the closures in this API —
    ///   it has to be `@Sendable`, and `Result` has to be `Sendable`. `write` holds the
    ///   ``AppendWriter``, which cannot leave the task that owns it, so `write` runs in the
    ///   calling task and needs neither. Use ``append(to:_:)`` to keep everything in
    ///   one task.
    /// - Note: As with ``send(_:_:)``, `read` also sees untagged responses that belong
    ///   to other commands, or to no command at all; only the `TaggedResponse` is this command's.
    /// - Important: If `read` throws, `write` still writes the message in full before this method
    ///   rethrows the error: abandoning a synchronizing literal part-way would leave the
    ///   connection unusable. If `write` throws, or leaves the command incomplete, this method
    ///   cancels `read` and closes the connection, as ``append(to:_:)`` describes.
    /// - Throws: ``IMAPConnection/Error`` if the connection fails or is closed before the
    ///   command completes, or ``IncompleteAppend`` if `write` returns having left the command
    ///   unfinished. Rethrows whatever `write` or `read` throws, unchanged.
    /// - Parameters:
    ///   - mailbox: The mailbox to append the message to.
    ///   - write: Writes the message(s) using the provided ``AppendWriter``.
    ///   - read: Receives the responses the server sends for the command, concurrently with
    ///     `write`.
    /// - Returns: The value `read` returns.
    public func append<Result: Sendable>(
        to mailbox: MailboxName,
        writing write: nonisolated(nonsending) (Tag, inout AppendWriter) async throws -> Void,
        reading read: @Sendable @escaping (Tag, ResponseStream) async throws -> Result
    ) async throws -> Result {
        try await append(to: mailbox) { tag, responses, writer in
            try await withThrowingTaskGroup(of: Result.self, returning: Result.self) { group in
                group.addTask {
                    try await read(tag, responses)
                }
                // The writer cannot be sent to another task — it is non-copyable and `inout` —
                // so writing happens here, in this task, while `read` runs in the child.
                try await write(tag, &writer)
                // The `TaggedResponse` can only arrive once the command is complete, so `read`
                // would never finish if the command were left open until this closure returns.
                try await writer.finish()
                guard
                    let result = try await group.next()
                else { throw AppendCompletedWithoutReadResult() }
                return result
            }
        }
    }

    /// An error indicating the `APPEND` read closure finished without producing a result.
    private struct AppendCompletedWithoutReadResult: Swift.Error {}
}

// MARK: -

extension IMAPConnection {
    typealias AsyncChannel = NIOAsyncChannel<Response, IMAPClientHandler.OutboundIn>

    /// - Parameter bootstrap: For testing.
    func makeChannel(
        logging: Configuration.Logging,
        bootstrap: sending ClientBootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.sharedEventLoopGroup)
    ) async throws -> AsyncChannel {
        let configuration = self.configuration
        // Install handlers before registration. Added after `connect`, they can miss the greeting.
        let initializer: @Sendable (Channel) -> EventLoopFuture<AsyncChannel> = { [logger] channel in
            channel.eventLoop.makeCompletedFuture {
                var handlers: [ChannelHandler] = []
                if case .implicit(let tlsConfiguration) = configuration.tls {
                    handlers.append(
                        try NIOSSLClientHandler(
                            context: NIOSSLContext(configuration: tlsConfiguration),
                            serverHostname: configuration.endpoint.hostname
                        )
                    )
                }
                switch logging {
                case .noLogging:
                    break
                case .logging:
                    handlers.append(makeInboundDebugHandler(logger: logger))
                    handlers.append(makeOutboundDebugHandler(logger: logger))
                }
                handlers.append(IMAPClientHandler())
                try channel.pipeline.syncOperations.addHandlers(handlers)
                return try AsyncChannel(
                    wrappingChannelSynchronously: channel
                )
            }
        }
        switch configuration.endpoint {
        case .hostname(let host, port: let port):
            return try await bootstrap.connect(host: host, port: Int(port), channelInitializer: initializer)
        case .unixDomainSocket(path: let path):
            return try await bootstrap.connect(unixDomainSocketPath: path, channelInitializer: initializer)
        }
    }

    private func run(
        logging: Configuration.Logging
    ) async throws {
        do {
            let asyncChannel = try await makeChannel(logging: logging)
            state.withLock { $0.channel = asyncChannel.channel }
            try await asyncChannel.executeThenClose { inbound, outbound in
                let outboundWriter = self.outboundWriter
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        await self.runInbound(inbound)
                    }
                    group.addTask {
                        do {
                            try await outboundWriter.run(outbound: outbound)
                        } catch {
                            // Tear the connection down: the channel is gone, so anything the
                            // caller does next must fail with this error rather than park.
                            self.close(reason: .failed(error))
                            throw error
                        }
                    }

                    try await group.waitForAll()
                }
            }
            close(reason: .closed)
        } catch {
            // Ensure any awaiting caller is unblocked no matter how this exits — in
            // particular a task parked on `greeting` when the channel fails to open — and
            // that it sees _why_ the connection went away.
            close(reason: .failed(error))
            throw error
        }
    }

    /// Reads the greeting and then every subsequent response, until the stream ends.
    ///
    /// When the inbound stream ends — via a graceful EOF, a read error, or cancellation — this
    /// tears the connection down. That finishes any in-flight command response streams (and any
    /// greeting waiter) and closes the outbound queue so the outbound runner stops, instead of
    /// leaving callers parked forever.
    private func runInbound(
        _ inbound: NIOAsyncChannelInboundStream<Response>
    ) async {
        do {
            var iterator = inbound.makeAsyncIterator()
            // Get the greeting:
            guard
                let first = try await iterator.next()
            else {
                // EOF before the greeting.
                close(reason: .closed)
                return
            }
            guard
                case .untagged(.conditionalState(let s)) = first
            else {
                throw Error.unexpectedGreeting(first)
            }
            didReceive(greeting: Greeting(status: s))
            if case .bye(let text) = s {
                didReceiveBye(text: text)
            }
            // Loop through the remaining:
            while let response = try await iterator.next() {
                switch response {
                case .tagged(let tagged):
                    try commandDidComplete(response: tagged)
                case .untagged(.conditionalState(.bye(let text))):
                    // Handled first: handlers see `BYE` only once writes fail.
                    didReceiveBye(text: text)
                    didReceive(response: response)
                default:
                    didReceive(response: response)
                }
            }
            close(reason: .closed)
        } catch {
            logger.debug(
                "Closing connection after inbound error",
                metadata: ["error": "\(error)"]
            )
            // The error is not rethrown: `close(reason:)` hands it to the caller instead, as
            // the error of every response stream that was still running, and of every
            // subsequent interaction with this connection.
            close(reason: .failed(error))
        }
    }

    /// Why the connection was closed.
    ///
    /// The reason determines what anything still using — or subsequently using — this
    /// connection fails with.
    enum CloseReason {
        /// The connection was closed in an orderly fashion: the caller is done with it, or the
        /// server sent EOF.
        case closed
        /// The connection failed with this error.
        case failed(any Swift.Error)

        var error: IMAPConnection.Error? {
            switch self {
            case .closed: nil
            case .failed(let error): IMAPConnection.Error(wrapping: error)
            }
        }
    }

    /// Mark the state as closed:
    ///
    /// Only the first call has an effect; a connection that already failed keeps the error it
    /// failed with.
    private func close(reason: CloseReason) {
        state.withLock { state in
            state.markAsClosed(reason: reason)
        }.run(logger: logger)
        outboundWriter.close()
    }

    private func commandDidComplete(response: TaggedResponse) throws {
        logger.trace("Command did complete", metadata: ["imap.tag": "\(response.tag)"])
        let byeText = try state.withLock { state in
            state.perCommandResponseStreams.popCompletedCommand(response: response)
        }.run()
        guard let byeText else { return }
        endSession(afterBye: byeText)
    }

    /// Writes a command, dropping its response stream if that fails.
    private func write(_ command: Command, tag: Tag) async throws(Error) {
        do {
            try await outboundWriter.write(TaggedCommand(tag: Command.Tag(tag), command: command))
        } catch {
            dropResponseStream(for: tag)
            throw error
        }
    }

    /// Ends `IDLE`, dropping its response stream if that fails: no tagged response will follow.
    private func writeIdleDone(tag: Tag) async throws(Error) {
        do {
            try await outboundWriter.writeIdleDone()
        } catch {
            dropResponseStream(for: tag)
            throw error
        }
    }

    /// Drops the stream of a command that won't get a tagged response, so that after `BYE` it
    /// doesn't keep the session open until the grace period ends.
    private func dropResponseStream(for tag: Tag) {
        let byeText = state.withLock { state in
            state.perCommandResponseStreams.removeResponseStream(for: tag)
        }.run()
        guard let byeText else { return }
        endSession(afterBye: byeText)
    }

    private func didReceive(response: Response) {
        let all = state.withLock { state in
            state.perCommandResponseStreams.allContinuations
        }
        for c in all {
            c.yield(response)
        }
    }
}

extension IMAPConnection {
    /// A stream of responses from the server received while a specific command runs.
    public struct ResponseStream: AsyncSequence, Sendable {
        public struct AsyncIterator: AsyncIteratorProtocol {
            public typealias Element = Response
            public typealias Failure = IMAPConnection.Error

            var underlying: AsyncThrowingStream<Response, any Swift.Error>.AsyncIterator

            public mutating func next() async throws(IMAPConnection.Error) -> Response? {
                try await next(isolation: #isolation)
            }

            /// Both `next` overloads are implemented, and the isolation is forwarded to the
            /// underlying iterator, because the iterator is not `Sendable`: were this to fall
            /// back to `AsyncIteratorProtocol`’s default implementation of
            /// `next(isolation:)` — which calls the `@concurrent` `next()` — the iterator
            /// would be sent out of the caller’s isolation domain on every element.
            /// `Error(wrapping:)` is a pass-through: `AsyncThrowingStream` only builds with an
            /// untyped failure, so the narrowing happens here.
            public mutating func next(
                isolation actor: isolated (any Actor)?
            ) async throws(IMAPConnection.Error) -> Response? {
                do {
                    return try await underlying.next(isolation: actor)
                } catch {
                    throw IMAPConnection.Error(wrapping: error)
                }
            }
        }

        public typealias Element = Response
        public typealias Failure = IMAPConnection.Error

        let underlying: AsyncThrowingStream<Response, any Swift.Error>

        public func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(underlying: underlying.makeAsyncIterator())
        }
    }
}

// The iterator wraps `AsyncThrowingStream.AsyncIterator`, which is not `Sendable`.
@available(*, unavailable)
extension IMAPConnection.ResponseStream.AsyncIterator: Sendable {}

extension IMAPConnection.ResponseStream {
    /// Iterates over all responses and returns the command’s `TaggedResponse` on completion.
    ///
    /// - Throws: ``IMAPConnection/Error`` if the connection fails or is closed before the
    ///   command completes. Rethrows whatever `closure` throws, unchanged.
    public func forEach(
        _ closure: nonisolated(nonsending) (AsyncIterator.Element) async throws -> Void
    ) async throws -> TaggedResponse {
        var t: TaggedResponse?
        for try await r in self {
            if case .tagged(let tagged) = r {
                t = tagged
            }
            try await closure(r)
        }
        guard
            let t
        else { throw IMAPConnection.Error.missingTaggedResponse }
        return t
    }

    /// Waits for the command to complete, discarding intermediate responses; returns its
    /// `TaggedResponse`.
    ///
    /// - Throws: ``IMAPConnection/Error`` if the connection fails or is closed before the
    ///   command completes. A `NO` or `BAD` from the server is *not* an error — it is returned
    ///   as the `TaggedResponse`. Use `checkOK()` or `getOK()` on the result to turn it into one.
    public func waitForCompletion() async throws(IMAPConnection.Error) -> TaggedResponse {
        // Not `forEach { _ in }`: that takes a caller closure, so it can't be typed.
        var t: TaggedResponse?
        for try await r in self {
            if case .tagged(let tagged) = r {
                t = tagged
            }
        }
        guard
            let t
        else { throw .missingTaggedResponse }
        return t
    }
}

// MARK: - Mark as Closed

extension IMAPConnection.State {
    mutating func markAsClosed(reason: IMAPConnection.CloseReason) -> CloseAction {
        defer { byeGraceTimer = nil }
        return CloseAction(
            perCommandResponseStreams: perCommandResponseStreams.markAsClosed(reason: reason),
            greeting: greeting.markAsClosed(reason: reason),
            byeGraceTimer: byeGraceTimer
        )
    }

    struct CloseAction {
        var perCommandResponseStreams: IMAPConnection.PerCommandResponseStream.CloseAction
        var greeting: GreetingState.StoreAction
        var byeGraceTimer: Scheduled<Void>?

        func run(logger: Logger) {
            byeGraceTimer?.cancel()
            perCommandResponseStreams.run(logger: logger)
            greeting.run()
        }
    }
}

// MARK: - Per Command Response Stream

extension IMAPConnection {
    enum PerCommandResponseStream {
        case streams(Tag, [Tag: AsyncThrowingStream<Response, any Swift.Error>.Continuation])
        /// The server sent `BYE`. New commands fail; these may still get their tagged response.
        case byeReceived(ResponseText, [Tag: AsyncThrowingStream<Response, any Swift.Error>.Continuation])
        /// The connection is gone. Anything that interacts with it fails with this error.
        case connectionClosed(IMAPConnection.Error)

        init() {
            self = .streams(Tag.first, [:])
        }
    }
}

extension IMAPConnection.PerCommandResponseStream {
    mutating func makeTagAndResponseStream() -> Result<
        (IMAPConnection.Tag, AsyncThrowingStream<Response, any Swift.Error>), IMAPConnection.Error
    > {
        switch self {
        case .streams(var nextTag, var continuations):
            let tag = nextTag
            nextTag = tag.makeNext()

            // `AsyncThrowingStream` only builds with an untyped failure; `ResponseStream`
            // narrows it back.
            let (stream, continuation) = AsyncThrowingStream.makeStream(of: Response.self)

            // Copy-on-write exclusivity dance: assigning the payload-free
            // `.connectionClosed` case first drops `self`'s reference to
            // `continuations`, so the dictionary is uniquely referenced when we insert
            // into it below and no copy-on-write copy is made. We immediately restore
            // the real `.streams` state.
            self = .connectionClosed(.connectionClosed)
            continuations[tag] = continuation
            self = .streams(nextTag, continuations)
            return .success((tag, stream))

        case .byeReceived(let text, _):
            return .failure(.serverSentBye(text))

        case .connectionClosed(let error):
            return .failure(error)
        }
    }

    var allContinuations: [IMAPConnection.Tag: AsyncThrowingStream<Response, any Swift.Error>.Continuation].Values {
        switch self {
        case .streams(_, let c), .byeReceived(_, let c): c.values
        case .connectionClosed: [:].values
        }
    }

    mutating func popCompletedCommand(
        response: TaggedResponse
    ) -> PopAction {
        switch self {
        case .streams(let nextTag, var continuations):
            guard
                let tag = IMAPConnection.Tag(response.tag),
                let continuation = continuations.removeValue(forKey: tag)
            else { return .unknownTag(String(response.tag)) }
            self = .streams(nextTag, continuations)
            return .finishContinuation(continuation, response, endingSessionAfterBye: nil)
        case .byeReceived(let text, var continuations):
            guard
                let tag = IMAPConnection.Tag(response.tag),
                let continuation = continuations.removeValue(forKey: tag)
            else { return .unknownTag(String(response.tag)) }
            self = .byeReceived(text, continuations)
            return .finishContinuation(
                continuation,
                response,
                endingSessionAfterBye: continuations.isEmpty ? text : nil
            )
        case .connectionClosed:
            return .none
        }
    }

    enum PopAction {
        case none
        case unknownTag(String)
        /// `endingSessionAfterBye` is set once the last command sent before `BYE` completes.
        case finishContinuation(
            AsyncThrowingStream<Response, any Swift.Error>.Continuation,
            TaggedResponse,
            endingSessionAfterBye: ResponseText?
        )

        /// - Returns: The `BYE`'s text if the session should now end.
        func run() throws(IMAPConnection.Error) -> ResponseText? {
            switch self {
            case .none:
                return nil
            case .unknownTag(let tag):
                throw .unknownTag(tag)
            case .finishContinuation(let c, let response, let byeText):
                c.yield(.tagged(response))
                c.finish()
                return byeText
            }
        }
    }

    /// Drops the stream of a command that won't get a tagged response.
    mutating func removeResponseStream(for tag: IMAPConnection.Tag) -> RemoveAction {
        switch self {
        case .streams(let nextTag, var continuations):
            guard let continuation = continuations.removeValue(forKey: tag) else { return .none }
            self = .streams(nextTag, continuations)
            return .finish(continuation, endingSessionAfterBye: nil)
        case .byeReceived(let text, var continuations):
            guard let continuation = continuations.removeValue(forKey: tag) else { return .none }
            self = .byeReceived(text, continuations)
            return .finish(continuation, endingSessionAfterBye: continuations.isEmpty ? text : nil)
        case .connectionClosed:
            return .none
        }
    }

    enum RemoveAction {
        case none
        case finish(AsyncThrowingStream<Response, any Swift.Error>.Continuation, endingSessionAfterBye: ResponseText?)

        /// - Returns: The `BYE`'s text if the session should now end.
        func run() -> ResponseText? {
            switch self {
            case .none:
                return nil
            case .finish(let c, let byeText):
                c.finish()
                return byeText
            }
        }
    }

    /// Stops new commands. Returns whether commands sent before `BYE` still await a tagged response.
    mutating func receiveBye(_ text: ResponseText) -> ByeAction {
        switch self {
        case .streams(_, let continuations):
            self = .byeReceived(text, continuations)
            return continuations.isEmpty ? .endSession : .awaitPendingCommands
        case .byeReceived, .connectionClosed:
            return .none
        }
    }

    enum ByeAction {
        case none
        case awaitPendingCommands
        case endSession
    }

    mutating func markAsClosed(reason: IMAPConnection.CloseReason) -> CloseAction {
        // Keep the error the connection first failed with: a later, orderly close must not
        // overwrite the reason the caller is waiting to hear about.
        switch self {
        case .streams(_, let continuations):
            let error = reason.error ?? .connectionClosed
            self = .connectionClosed(error)
            return .finishContinuations(continuations, error)
        case .byeReceived(let text, let continuations):
            // `BYE` is why the session ended, whatever closed it.
            let error = IMAPConnection.Error.serverSentBye(text)
            self = .connectionClosed(error)
            return .finishContinuations(continuations, error)
        case .connectionClosed:
            return .none
        }
    }

    enum CloseAction {
        case none
        case finishContinuations(
            [IMAPConnection.Tag: AsyncThrowingStream<Response, any Swift.Error>.Continuation],
            IMAPConnection.Error
        )

        func run(logger: Logger) {
            switch self {
            case .none:
                break
            case .finishContinuations(let continuations, let error):
                for (tag, c) in continuations {
                    logger.debug(
                        "Command was still running when connection was closed",
                        metadata: ["imap.tag": "\(tag)"]
                    )
                    c.finish(throwing: error)
                }
            }
        }
    }
}

// MARK: - Greeting

extension IMAPConnection {
    /// The server's initial greeting received when the connection opens.
    public struct Greeting: Hashable, Sendable {
        public var status: UntaggedStatus

        public init(
            status: UntaggedStatus
        ) {
            self.status = status
        }
    }

    private func didReceive(greeting: Greeting) {
        state.withLock { state in
            state.greeting.store(greeting)
        }.run()
    }

    var greeting: IMAPConnection.Greeting {
        get async throws {
            try await withCheckedThrowingContinuation { c in
                state.withLock { state in
                    state.greeting.get(continuation: c)
                }.run()
            }
        }
    }
}

extension IMAPConnection.State {
    enum GreetingState: Sendable {
        case greeting(IMAPConnection.Greeting)
        case waiting([CheckedContinuation<IMAPConnection.Greeting, any Swift.Error>])
        /// The connection is gone. Anything waiting for the greeting fails with this error.
        case connectionClosed(any Swift.Error)
    }
}

extension IMAPConnection.State.GreetingState {
    mutating func store(_ new: IMAPConnection.Greeting) -> StoreAction {
        switch self {
        case .greeting:
            return .none
        case .waiting(let waiting):
            self = .greeting(new)
            return .resume(waiting, new)
        case .connectionClosed:
            // The connection is already gone: keep the failure, don't resurrect the state.
            return .none
        }
    }

    enum StoreAction: Sendable {
        case none
        case resume([CheckedContinuation<IMAPConnection.Greeting, any Swift.Error>], IMAPConnection.Greeting)
        case fail([CheckedContinuation<IMAPConnection.Greeting, any Swift.Error>], any Swift.Error)

        func run() {
            switch self {
            case .none:
                break
            case .resume(let continuations, let result):
                for c in continuations {
                    c.resume(returning: result)
                }
            case .fail(let continuations, let error):
                for c in continuations {
                    c.resume(throwing: error)
                }
            }
        }
    }

    mutating func markAsClosed(reason: IMAPConnection.CloseReason) -> StoreAction {
        switch self {
        case .greeting:
            // The greeting arrived; nothing is waiting and later commands report the closure.
            return .none
        case .waiting(let waiting):
            let error = reason.error ?? .connectionClosed
            self = .connectionClosed(error)
            return .fail(waiting, error)
        case .connectionClosed:
            // Keep the error the connection first failed with.
            return .none
        }
    }

    mutating func get(
        continuation: CheckedContinuation<IMAPConnection.Greeting, any Swift.Error>
    ) -> GetAction {
        switch self {
        case .greeting(let g):
            return .resume(continuation, g)
        case .waiting(var w):
            w.append(continuation)
            self = .waiting(w)
            return .none
        case .connectionClosed(let error):
            return .fail(continuation, error)
        }
    }

    enum GetAction: Sendable {
        case none
        case resume(CheckedContinuation<IMAPConnection.Greeting, any Swift.Error>, IMAPConnection.Greeting)
        case fail(CheckedContinuation<IMAPConnection.Greeting, any Swift.Error>, any Swift.Error)

        func run() {
            switch self {
            case .none:
                break
            case .resume(let continuation, let result):
                continuation.resume(returning: result)
            case .fail(let continuation, let error):
                continuation.resume(throwing: error)
            }
        }
    }
}

// MARK: - BYE

/// `BYE` ends the session, but the server may keep the socket open, and `IMAPClientHandler`
/// drops writes after `BYE`. So the connection ends the session itself:
///
/// ```
/// BYE ──▶ fail new commands and writes
///     ├─▶ nothing pending ───────────────────────────────┐
///     └─▶ wait for tagged responses (e.g. LOGOUT's OK) ──┼─▶ close: pending commands
///         └─▶ grace period ends ─────────────────────────┘   fail with `serverSentBye`
/// ```
extension IMAPConnection {
    var isByeReceived: Bool {
        state.withLock { state in
            switch state.perCommandResponseStreams {
            case .byeReceived: true
            case .connectionClosed(.serverSentBye): true
            case .streams, .connectionClosed: false
            }
        }
    }

    private func didReceiveBye(text: ResponseText) {
        logger.debug("Server sent BYE", metadata: ["text": "\(text.text)"])
        let gracePeriod = TimeAmount(configuration.byeGracePeriod)
        let action = state.withLock { state in
            let action = state.perCommandResponseStreams.receiveBye(text)
            if case .awaitPendingCommands = action, let channel = state.channel {
                state.byeGraceTimer = channel.eventLoop.scheduleTask(in: gracePeriod) { [self] in
                    endSession(afterBye: text)
                }
            }
            return action
        }
        // Fail writes before handlers see `BYE`: `IMAPClientHandler` would drop them silently.
        outboundWriter.close(failingWritesWith: .serverSentBye(text))
        guard case .endSession = action else { return }
        endSession(afterBye: text)
    }

    /// Closes the connection after `BYE`. Commands still pending fail with `serverSentBye`.
    private func endSession(afterBye text: ResponseText) {
        logger.debug("Closing connection after BYE")
        close(reason: .failed(Error.serverSentBye(text)))
        let channel = state.withLock { $0.channel }
        channel?.close(promise: nil)
    }
}
