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
import NIOIMAPCore
import NIOTLS
import OrderedCollections

/// To be used by a IMAP client implementation.
///
/// ## STARTTLS
///
/// Prefer implicit TLS (RFC 8314): a TLS handler in front of this one from the start. To upgrade a
/// plaintext connection instead:
///
/// ```
///  write S1 STARTTLS ──▶ read S1 OK ──▶ add TLS handler ──▶ handshakeCompleted ──▶ write again
///                           │           (socket side of
///                           │            this handler)
///                           └─ S1 NO / BAD: no upgrade
/// ```
///
/// - Write `STARTTLS` alone: with another command in flight or queued, or after a completed `STARTTLS`,
///   it fails with ``InvalidCommandForState``. Over implicit TLS it isn't refused: a handshake event
///   outside the upgrade may come from TLS outside this session, e.g. to a proxy. A server that accepts
///   it there (RFC 9051 §6.2.1 has it answer `BAD`) leaves the client waiting for a second handshake: the
///   connection fails closed.
/// - Flush `STARTTLS` through this handler, e.g. with `writeAndFlush`: a tagged response to a `STARTTLS`
///   not yet flushed can't come from the server, so it is rejected as below. This catches only a narrow
///   window, for a clearer error; it is no security boundary: an attacker can inject `S1 OK` right after
///   the flush, and a flush held further down the pipeline, e.g. by `NIOFlushConsolidationHandler`, lets
///   a forged `OK` through. Either way the TLS handshake then fails.
/// - When the tagged `OK` is read, add the TLS handler between this handler and the socket. It must
///   fire `TLSUserEvent.handshakeCompleted` before delivering any data, as `NIOSSLHandler` does. No
///   handler that buffers inbound bytes may sit between the two: plaintext it held would be delivered
///   as if it came through TLS.
/// - Until that event, writes fail their promise with ``CommandDuringStartTLS``, not `errorCaught`, and
///   nothing is sent (RFC 3501 §6.2.1). Input received before it is plaintext: this handler fires
///   ``UnexpectedInputAfterStartTLS`` and closes the connection; later writes fail their promise with
///   `ChannelError.ioOnClosedChannel`. So add the TLS handler before the next read, ideally while
///   handling the `OK`.
/// - The connection fails closed if the event never arrives: a TLS handler that doesn't emit
///   `TLSUserEvent`, or a handler that consumes it, such as NIOTLS's
///   `ApplicationProtocolNegotiationHandler` or `NIOTypedApplicationProtocolNegotiationHandler`. With
///   those, fire the event yourself, synchronously in the closure, from the handler's own context, so
///   that it reaches the handlers after it before the reads it buffered:
///
///   ```swift
///   try channel.pipeline.syncOperations.context(handlerType: ApplicationProtocolNegotiationHandler.self)
///       .fireUserInboundEventTriggered(TLSUserEvent.handshakeCompleted(negotiatedProtocol: nil))
///   ```
///   For the typed handler, look up `NIOTypedApplicationProtocolNegotiationHandler<Result>.self`, with
///   its `Result`. Fired through `channel.pipeline`, the event passes that handler again, which traps.
///   Fire it before the future the closure returns completes: the handler holds reads back until then,
///   and delivers them on completion, ahead of an event fired later.
/// - `.fixed` encoding options survive `STARTTLS` by design. Options derived from capabilities seen in
///   plaintext must be derived again over TLS.
///
/// Security:
/// - STARTTLS protects against an attacker on the path only if the server's identity is verified (RFC
///   9051 §11.1, RFC 7817): set `serverHostname` on the TLS handler and keep full certificate
///   verification, `NIOSSL`'s default.
/// - Responses received before the `OK`, e.g. `* CAPABILITY` or `* OK [CAPABILITY …]`, came in
///   plaintext and may have been injected, and so may a `[CAPABILITY …]` code in the `OK` itself, which
///   the application still receives. Don't keep them; ask for capabilities again over TLS (RFC 3501
///   §6.2.1, RFC 9051 §6.2.1). `.automatic` encoding options are reset. Before authentication, ignore
///   responses other than `CAPABILITY` and status responses (RFC 9051 §11.3).
/// - A legitimate server sends nothing after the `OK` until TLS is up. Bytes after it are never parsed:
///   the handler fires ``UnexpectedInputAfterStartTLS`` and closes the connection, against response
///   injection (CVE-2020-15685). The `OK` is passed on only if nothing follows it in its read (after
///   a bare `CR`: if the next non-empty read is its `LF` alone), so bytes in a later read are rejected
///   after it was passed on. An `OK` inside an unfinished `FETCH` is rejected and not passed on.
///
///   ```
///    S1 STARTTLS ──▶
///    ◀── S1 OK ┃ * CAPABILITY … ┃ * 1 EXISTS     plaintext, so possibly injected
///              ┗━ TLS starts here ━┛
///   ```
/// - On a connection that must be encrypted, `NO` or `BAD` for `STARTTLS`, a plaintext `PREAUTH`
///   greeting, or a missing `STARTTLS` capability is an attack (STARTTLS stripping, CVE-2020-12398),
///   not a reason to carry on without TLS: close the connection. See Poddebniak et al., "Why TLS is
///   better without STARTTLS", USENIX Security 2021.
public final class IMAPClientHandler: ChannelDuplexHandler {
    /// Should receive a raw buffer in, after any TLS.
    public typealias InboundIn = ByteBuffer

    /// Converts a `ByteBuffer` into a `Response` by sending data through a parser.
    public typealias InboundOut = Response

    /// Either `CommandStreamPart` or options.
    public typealias OutboundIn = Message

    /// After encoding the bytes may be sent further through the channel to, for example, a TLS handler.
    public typealias OutboundOut = ByteBuffer

    /// We can receive either `CommandStreamPart` or `EncodingOptions`.
    public enum Message: Hashable, Sendable {
        case part(CommandStreamPart)
        case setEncodingOptions(EncodingOptions)
    }

    /// Received bytes, parsed where they landed rather than coalesced into one buffer first.
    private let decoder: IMAPInputProcessor<ResponseDecoder>

    private var state: ClientStateMachine

    /// The `STARTTLS` `OK`, if it ended in a `CR` at the end of a read: `S1 OK go\r` | `\n`.
    ///
    /// Accepted if the next non-empty read is that `LF` alone, so that the `LF` doesn't reach the TLS
    /// handler and break the handshake; anything else is rejected. A server that ends the `OK` in a bare
    /// `CR` and then sends nothing stalls the upgrade; RFC 3501 mandates `CRLF`.
    private var startTLSAcceptanceAwaitingLF: Response?

    public init(
        encodingOptions: EncodingOptions = .automatic,
        parserOptions: ResponseParser.Options = ResponseParser.Options(),
        maximumBufferSize: Int = IMAPDefaults.lineLengthLimit
    ) {
        self.state = .init(encodingOptions: encodingOptions)
        self.decoder = IMAPInputProcessor(
            ResponseDecoder(
                options: parserOptions
            ),
            maximumBufferSize: maximumBufferSize
        )
    }

    public func channelInactive(context: ChannelHandlerContext) {
        let pendingWritePromises = self.state.channelInactive()
        pendingWritePromises.forEach { $0.fail(ChannelError.ioOnClosedChannel) }
        context.fireChannelInactive()
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = self.unwrapInboundIn(data)
        // Carries nothing, so neither rejects input nor decides on a held `OK`.
        guard data.readableBytes > 0 else { return }
        guard self.admitInput(context: context) else { return }
        do {
            if let response = self.startTLSAcceptanceAwaitingLF {
                try self.acceptStartTLS(response, ifLineFeed: data, context: context)
                return
            }
            try self.decoder.process(buffer: data) { response in
                try self.handleResponseOrContinuationRequest(response, context: context)
            }
        } catch let error as UnexpectedResponse {
            error.activePromise?.fail(error)
            context.fireErrorCaught(error)
        } catch {
            context.fireErrorCaught(error)
        }
    }

    public func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted = event as? TLSUserEvent {
            self.state.tlsHandshakeCompleted()
        }
        context.fireUserInboundEventTriggered(event)
    }

    /// Whether input may be read. Rejects it between the `STARTTLS` `OK` and the end of the TLS handshake.
    private func admitInput(context: ChannelHandlerContext) -> Bool {
        switch self.state.startTLSPhase {
        case .none, .written, .awaitingResponse:
            return true
        case .awaitingHandshake:
            self.rejectInputAfterStartTLS(context: context)
            return false
        case .rejected:
            return false
        }
    }

    /// Accepts the held `STARTTLS` `OK` if `data` is the `LF` completing its `CRLF`; rejects anything else.
    private func acceptStartTLS(
        _ response: Response,
        ifLineFeed data: ByteBuffer,
        context: ChannelHandlerContext
    ) throws {
        self.startTLSAcceptanceAwaitingLF = nil
        guard data.readableBytesView.elementsEqual(CollectionOfOne(UInt8(ascii: "\n"))) else {
            self.rejectInputAfterStartTLS(context: context)
            return
        }
        self.decoder.lineFeedConsumedByCaller()
        try self.handleResponse(response, context: context)
    }

    /// Plaintext arrived after the `STARTTLS` `OK` and before TLS was up: injected, or the TLS handler
    /// was added too late. Either way it must not be read as if it came through TLS. Fired once; input
    /// is dropped until the close takes effect.
    private func rejectInputAfterStartTLS(context: ChannelHandlerContext) {
        self.state.rejectStartTLS()
        self.decoder.discardBufferedInput()
        context.fireErrorCaught(UnexpectedInputAfterStartTLS())
        context.close(promise: nil)
    }

    public func handlerAdded(context: ChannelHandlerContext) {
        context.fireChannelActive()
    }

    private func handleResponseOrContinuationRequest(
        _ response: ResponseOrContinuationRequest,
        context: ChannelHandlerContext
    ) throws {
        switch response {
        case .continuationRequest(let continuationRequest):
            let action = try self.state.receiveContinuationRequest(continuationRequest)
            self.handleContinuationRequestAction(action, request: continuationRequest, context: context)
        case .response(let response):
            switch self.state.startTLSRole(of: response) {
            case .unrelated, .refusal:
                try self.handleResponse(response, context: context)
                return
            case .forged:
                // The server hasn't seen `STARTTLS`. Passed on, an `OK` would have the application add TLS,
                // and the flush send `STARTTLS` after it.
                self.rejectInputAfterStartTLS(context: context)
                return
            case .acceptance:
                break
            }
            // A legitimate server sends nothing after the `OK` until TLS is up. Rejected before the `OK` is
            // passed on, so that the application doesn't start TLS on a connection being closed.
            guard self.decoder.bufferedByteCount == 0 else {
                self.rejectInputAfterStartTLS(context: context)
                return
            }
            // An `OK` inside an unfinished `FETCH`, e.g. `* 1 FETCH (FLAGS (\Seen) S1 OK go`, would leave the
            // parser inside it in the TLS session. Not from a legitimate server.
            guard self.decoder.isBetweenResponses else {
                self.rejectInputAfterStartTLS(context: context)
                return
            }
            // Held back so the LF is read here, in plaintext, rather than by the TLS handler.
            guard !self.decoder.endsInBareCR else {
                self.startTLSAcceptanceAwaitingLF = response
                return
            }
            try self.handleResponse(response, context: context)
        }
    }

    private func handleResponse(_ response: Response, context: ChannelHandlerContext) throws {
        let actions = try self.state.receiveResponse(response)
        // Input is rejected while awaiting the handshake, so only this response can have started the wait.
        let upgradedToTLS = self.state.startTLSPhase == .awaitingHandshake
        if upgradedToTLS {
            // Before forwarding the `OK`: the application may add TLS and complete it right away.
            self.state.encodingOptions.resetAutomaticOptions()
        }
        // Write what the response released before succeeding promises and forwarding the
        // response, so that anything written in reaction to those goes out after it.
        self.writeChunks(actions.compactMap(\.chunk), context: context)
        for case .succeed(let promise) in actions {
            promise?.succeed()
        }
        context.fireChannelRead(self.wrapInboundOut(response))
        if !upgradedToTLS {
            self.state.encodingOptions.updateAutomaticOptions(response: response)
        }
    }

    private func handleContinuationRequestAction(
        _ action: ClientStateMachine.ContinuationRequestAction,
        request: ContinuationRequest,
        context: ChannelHandlerContext
    ) {
        switch action {
        case .sendChunks(let chunks):
            self.writeChunks(chunks, context: context)
            context.fireUserInboundEventTriggered(request)
        case .fireIdleStarted(let chunks):
            // Before forwarding `.idleStarted`, so that anything written in reaction to it goes
            // out after a DONE that was held back for the confirmation.
            self.writeChunks(chunks, context: context)
            context.fireChannelRead(self.wrapInboundOut(.idleStarted))
            context.fireUserInboundEventTriggered(request)
        case .fireAuthenticationChallenge:
            switch request {
            case .responseText:
                // No valid base64, so forward on an empty challenge
                context.fireChannelRead(self.wrapInboundOut(.authenticationChallenge([])))
            case .data(let bytes):
                context.fireChannelRead(self.wrapInboundOut(.authenticationChallenge(bytes)))
            }
        }
    }

    public func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        switch self.unwrapOutboundIn(data) {
        case .part(let command):
            do {
                switch try self.state.sendCommand(command, promise: promise) {
                case .write(let chunk):
                    self.writeChunk(chunk, context: context)
                case .succeed(let promise):
                    promise?.succeed()
                case nil:
                    break
                }
            } catch let error as CommandDuringStartTLS {
                // STARTTLS rejections fail the promise only: reported to `errorCaught`, a write made from
                // there, e.g. a `LOGOUT` for any error, would be rejected and reported again, without bound.
                promise?.fail(error)
            } catch ChannelError.ioOnClosedChannel {
                // After a STARTTLS rejection, the connection is closing. Quiet, as above.
                promise?.fail(ChannelError.ioOnClosedChannel)
            } catch {
                context.fireErrorCaught(error)
                promise?.fail(error)
            }
        case .setEncodingOptions(let options):
            state.encodingOptions.userOptions = options
            promise?.succeed()
        }
    }

    private func writeChunks(_ chunks: [OutgoingChunk], context: ChannelHandlerContext) {
        guard chunks.count > 0 else { return }
        chunks.forEach { chunk in
            self.writeChunk(chunk, context: context)
        }
        self.flushWrites(context: context)  // we wouldn't reach this point if we hadn't already flushed
    }

    /// Flushes, and tells the state machine: a `STARTTLS` written before is now on its way to the server.
    ///
    /// Not after a rejection: nothing more goes out, e.g. a `STARTTLS` written before a forged response.
    private func flushWrites(context: ChannelHandlerContext) {
        guard self.state.startTLSPhase != .rejected else { return }
        context.flush()
        self.state.flushed()
    }

    private func writeChunk(_ chunk: OutgoingChunk, context: ChannelHandlerContext) {
        // A chunk usually becomes one write. It becomes several when it carries a payload the encoder
        // kept by reference — an `APPEND` message — because writing that payload on its own is what
        // keeps it from being copied, and NIO gathers the writes into one `writev` anyway. See
        // `IMAPBufferList.makeOutboundBuffers()` for why this is not simply one write per region.
        //
        // A chunk with no bytes still has to reach the channel: an empty write is how the end of an
        // `APPEND` message is signalled, and the promise has to be resolved either way.
        switch chunk.bytes.regionCount {
        case 0:
            self.write(ByteBuffer(), of: chunk, position: .last, context: context)
        case 1:
            self.write(chunk.bytes.regions[0].byteBuffer, of: chunk, position: .last, context: context)
        default:
            let buffers = chunk.bytes.makeOutboundBuffers()
            for (index, buffer) in buffers.enumerated() {
                let position: BufferPosition = index == buffers.count - 1 ? .last : .notLast
                self.write(buffer, of: chunk, position: position, context: context)
            }
        }
    }

    /// Where a buffer sits among the writes of one chunk.
    private enum BufferPosition {
        case notLast
        /// The chunk's final write; it may resolve the chunk's promise.
        case last
    }

    /// Writes one of a chunk's buffers, resolving the chunk's promise on the last of them.
    private func write(
        _ bytes: ByteBuffer,
        of chunk: OutgoingChunk,
        position: BufferPosition,
        context: ChannelHandlerContext
    ) {
        let outbound = self.wrapOutboundOut(bytes)
        guard let promise = chunk.promise else {
            context.write(outbound, promise: nil)
            return
        }
        if position == .last, chunk.shouldSucceedPromise {
            context.write(outbound, promise: promise)
        } else {
            // Not the last buffer, or a chunk that will only be finished by a later one: the promise
            // must not succeed yet, but a failure anywhere has to reach it.
            context.write(outbound).cascadeFailure(to: promise)
        }
    }

    public func flush(context: ChannelHandlerContext) {
        do {
            for chunk in try self.state.flush() {
                self.writeChunk(chunk, context: context)
            }
        } catch {
            context.fireErrorCaught(error)
        }
        self.flushWrites(context: context)
    }
}

extension IMAPClientHandler {
    public enum EncodingOptions: Hashable, Sendable {
        case automatic
        case fixed(CommandEncodingOptions)
    }
}

// `IMAPClientHandler` holds per-connection mutable state and is confined to a
// single `EventLoop`, so it is deliberately non-`Sendable`.
@available(*, unavailable)
extension IMAPClientHandler: Sendable {}
