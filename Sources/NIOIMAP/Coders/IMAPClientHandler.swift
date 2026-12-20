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

    /// Creates a client handler.
    ///
    /// - Parameters:
    ///   - encodingOptions: How to encode commands.
    ///   - parserOptions: How to parse responses. `maximumBufferSize` replaces its `bufferLimit`.
    ///   - maximumBufferSize: The most unparsed bytes that may wait for a response to complete.
    ///     Exceeding it fires `ByteToMessageDecoderError.PayloadTooLargeError`; every later read fails too.
    ///     A `BODYSTRUCTURE` is exempt: the parser skips one longer than `parserOptions.bodyStructureSizeLimit`
    ///     as it arrives and reports it as `.invalid`. One longer than twice `maximumBufferSize` fires an
    ///     `IMAPDecoderError` whose `parserError` is ``ExceededMaximumBodyStructureSizeError``.
    public init(
        encodingOptions: EncodingOptions = .automatic,
        parserOptions: ResponseParser.Options = ResponseParser.Options(),
        maximumBufferSize: Int = IMAPDefaults.responseLineLengthLimit
    ) {
        self.state = .init(encodingOptions: encodingOptions)
        // One limit: the parser skips a long BODYSTRUCTURE before the processor would reject it.
        var parserOptions = parserOptions
        parserOptions.bufferLimit = maximumBufferSize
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
        do {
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
            let actions = try self.state.receiveResponse(response)
            // Write what the response released before succeeding promises and forwarding the
            // response, so that anything written in reaction to those goes out after it.
            self.writeChunks(actions.compactMap(\.chunk), context: context)
            for case .succeed(let promise) in actions {
                promise?.succeed()
            }
            context.fireChannelRead(self.wrapInboundOut(response))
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
        context.flush()  // we wouldn't reach this point if we hadn't already flushed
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
        context.flush()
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
