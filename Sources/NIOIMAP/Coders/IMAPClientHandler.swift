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
import OrderedCollections

/// To be used by a IMAP client implementation.
///
/// A fault — a write the protocol state forbids, a server protocol violation, a parse error — fails the
/// connection: the handler fires the error, fails every pending write (see ``InvalidClientState``), and
/// closes the channel. Nothing more is flushed, not even writes handed on before the fault.
///
/// Pending writes don't fail in write order: those the handler still holds fail first, on the fault;
/// older ones it handed on unflushed fail later, when the channel closes.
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

    private typealias StateMachine = ClientStateMachine<EventLoopPromise<Void>>
    private typealias Chunk = OutgoingChunk<EventLoopPromise<Void>>

    private var state: StateMachine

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
        self.perform(self.state.channelInactive(), context: context)
        context.fireChannelInactive()
    }

    /// Thrown from the decoder's receiver to stop decoding once the connection failed.
    private struct ConnectionFailed: Error {}

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Input after the connection failed is dropped. A decoder that failed rethrows its error.
        guard !self.state.hasFailed || self.decoder.hasFailed else { return }
        let data = self.unwrapInboundIn(data)
        do {
            try self.decoder.process(buffer: data) { input in
                var effects = self.receive(input)
                if effects.fault != nil {
                    effects = Self.attachingFaultedPromise(effects)
                }
                self.perform(effects, of: input, context: context)
                // Keyed on the state, not the effects: a callback run by `perform` may have failed the
                // connection, e.g. by writing a part the state forbids.
                guard !self.state.hasFailed else { throw ConnectionFailed() }
            }
        } catch is ConnectionFailed {
            return
        } catch {
            // A decoder error: fails what's pending the first time, and is fired on every read.
            let failure: Failure = self.state.hasFailed ? .repeated : .first
            self.perform(self.state.failConnection(error), context: context)
            context.fireErrorCaught(error)
            guard failure == .first else { return }
            self.shutDown(context: context)
        }
    }

    /// Whether an error is the first to fail the connection.
    private enum Failure {
        case first
        case repeated
    }

    /// Bytes received and not yet parsed. For tests.
    internal var bufferedInputByteCount: Int {
        self.decoder.bufferedByteCount
    }

    public func handlerAdded(context: ChannelHandlerContext) {
        context.fireChannelActive()
    }

    private func receive(_ input: ResponseOrContinuationRequest) -> StateMachine.Effects {
        switch input {
        case .response(let response):
            self.state.receiveResponse(response)
        case .continuationRequest(let request):
            self.state.receiveContinuationRequest(request)
        }
    }

    public func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        switch self.unwrapOutboundIn(data) {
        case .part(let command):
            self.perform(self.state.sendCommand(command, promise: promise), context: context)
        case .setEncodingOptions(let options):
            state.encodingOptions.userOptions = options
            promise?.succeed()
        }
    }

    public func flush(context: ChannelHandlerContext) {
        self.perform(self.state.flush(), context: context)
        // Once the connection failed, writes handed on before must not go out: closing fails them.
        guard !self.state.hasFailed else { return }
        context.flush()
    }

    // MARK: - Effects

    /// Performs the effects of a write, flush, or `channelInactive`, in the order `ClientStateMachine`
    /// documents. These have no input to forward.
    private func perform(_ effects: StateMachine.Effects, context: ChannelHandlerContext) {
        assert(effects.forward == .none, "Only reads forward")
        self.writeChunks(effects.writes, context: context)
        self.complete(effects.completions, context: context)
        self.fire(effects.fault, context: context)
    }

    /// Performs the effects of reading `input`, in the order `ClientStateMachine` documents. What the
    /// read released was flushed by the user already, so it's flushed here.
    private func perform(
        _ effects: StateMachine.Effects,
        of input: ResponseOrContinuationRequest,
        context: ChannelHandlerContext
    ) {
        // A promise callback run below may fail the connection, which closes the channel: nothing may
        // be forwarded after that. A failure in `effects` itself, e.g. `* BYE`, still forwards.
        let failedBefore = self.state.hasFailed
        self.writeChunks(effects.writes, context: context)
        if !effects.writes.isEmpty {
            context.flush()
        }
        self.complete(effects.completions, context: context)
        if failedBefore || !self.state.hasFailed {
            self.forward(effects.forward, of: input, context: context)
        }
        self.fire(effects.fault, context: context)
    }

    private func writeChunks(_ chunks: [Chunk], context: ChannelHandlerContext) {
        for index in chunks.indices {
            self.writeChunk(chunks[index], context: context)
        }
    }

    private func complete(_ completions: [StateMachine.Completion], context: ChannelHandlerContext) {
        for index in completions.indices {
            switch completions[index] {
            case .succeed(let promise):
                promise?.succeed()
            case .fail(let promise, let error):
                promise?.fail(error)
            }
        }
    }

    /// Fires the fault, which the state machine reports once, then closes.
    private func fire(_ fault: StateMachine.Fault?, context: ChannelHandlerContext) {
        guard let fault else { return }
        context.fireErrorCaught(fault.error)
        self.shutDown(context: context)
    }

    /// After the connection failed: drops unparsed input, which would never be parsed, and closes, so
    /// that an app ignoring `errorCaught` isn't left with a dead connection, and writes NIO holds
    /// unflushed fail rather than go out. Re-enters `channelInactive`, which finds nothing left to fail.
    private func shutDown(context: ChannelHandlerContext) {
        self.decoder.discardInput()
        context.close(promise: nil)
    }

    private func forward(
        _ forward: StateMachine.Forward,
        of input: ResponseOrContinuationRequest,
        context: ChannelHandlerContext
    ) {
        switch forward {
        case .none:
            return
        case .response:
            guard case .response(let response) = input else { preconditionFailure("No response to forward") }
            context.fireChannelRead(self.wrapInboundOut(response))
            self.state.encodingOptions.updateAutomaticOptions(response: response)
        case .continuationRequest:
            guard case .continuationRequest(let request) = input else { preconditionFailure("No request to forward") }
            context.fireUserInboundEventTriggered(request)
        case .idleStarted:
            guard case .continuationRequest(let request) = input else { preconditionFailure("No request to forward") }
            context.fireChannelRead(self.wrapInboundOut(.idleStarted))
            context.fireUserInboundEventTriggered(request)
        case .authenticationChallenge:
            guard case .continuationRequest(let request) = input else { preconditionFailure("No request to forward") }
            context.fireChannelRead(self.wrapInboundOut(.authenticationChallenge(request.challenge)))
        }
    }

    /// Sets the fired ``UnexpectedResponse``'s ``UnexpectedResponse/activePromise`` to the pending
    /// literal's promise, which the fault failed. Not on the error the promise fails with:
    /// that would form a cycle, promise → future → error → promise.
    private static func attachingFaultedPromise(_ effects: StateMachine.Effects) -> StateMachine.Effects {
        guard var fault = effects.fault?.error as? UnexpectedResponse, let promise = effects.fault?.orphanedPromise
        else {
            return effects
        }
        fault.activePromise = promise
        var effects = effects
        effects.fault?.error = fault
        return effects
    }

    private func writeChunk(_ chunk: Chunk, context: ChannelHandlerContext) {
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
        of chunk: Chunk,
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

extension ContinuationRequest {
    /// An `AUTHENTICATE` challenge: the request's bytes, or empty for text, which isn't valid base64.
    fileprivate var challenge: [UInt8] {
        switch self {
        case .responseText:
            []
        case .data(let bytes):
            bytes
        }
    }
}
