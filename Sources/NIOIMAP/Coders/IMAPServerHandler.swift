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

public struct ReceivedInvalidFrame: Hashable, Sendable {
    public var frame: ByteBuffer

    public init(frame: ByteBuffer) {
        self.frame = frame
    }
}

public struct ReceivedIncompleteFrame: Hashable, Sendable {
    public var requiredBytes: Int

    public init(requiredBytes: Int) {
        self.requiredBytes = requiredBytes
    }
}

/// Plaintext that could outlive a `STARTTLS` upgrade.
///
/// After the tagged `OK` to `STARTTLS`, nothing may be sent in plaintext until the TLS handshake
/// completes; nor may the client send anything after `STARTTLS` before its response (RFC 3501 §6.2.1).
/// Bytes arriving in that window were pipelined by a broken peer or injected by someone on the path,
/// and must not be read as part of the TLS session (CVE-2011-0411). RFC 9051 §6.2.1 lets a server
/// either throw such bytes away or feed them to TLS; the handlers are stricter and close the connection.
///
/// On the server, so is a `STARTTLS` that isn't alone: sent while other commands are in flight or a
/// continuation request is pending, with bytes behind it in its frame, or ended by a bare `CR` whose `LF`
/// may still be coming. On the client, so is a tagged response to a `STARTTLS` not yet flushed, which the
/// server can't have seen. The handler that detects it reports this error and closes the connection;
/// ``IMAPServerHandler`` sends `* BYE` first.
public struct UnexpectedInputAfterStartTLS: Error, Hashable, Sendable {
    public init() {}
}

/// A response was written after the tagged `OK` to `STARTTLS` and before the TLS handshake completed.
///
/// Nothing may be sent until TLS is up (RFC 3501 §6.2.1): it would go out in plaintext after the `OK`,
/// where the client takes it for part of the TLS session. ``IMAPServerHandler`` sends nothing and fails the
/// write's promise with this error. It doesn't fire it into `errorCaught`: a response written from there,
/// e.g. a `BYE` for any error, would fail and be reported again, without bound.
public struct ResponseDuringStartTLS: Error, Hashable, Sendable {
    public init() {}
}

/// Decodes framed client input into commands, and encodes responses.
///
/// ## STARTTLS
///
/// Prefer implicit TLS (RFC 8314) where possible: a connection that starts in TLS has no plaintext
/// phase to attack.
///
/// To upgrade a connection with `STARTTLS`:
///
/// 1. Write and flush the tagged `OK` for the `STARTTLS` command through this handler, as a `Response`,
///    synchronously from `channelRead` or later. Raw bytes, or a write from a handler on the socket
///    side, leave this handler waiting for the `OK` and rejecting all input. Unflushed, it is never sent:
///    `NIOSSLHandler` holds flushes during the handshake, which waits for the client, which waits for
///    the `OK`.
/// 2. In the same event-loop turn, add a TLS handler before `ByteToMessageHandler(FrameDecoder())`,
///    i.e. closer to the socket. Added before the `OK`, it would encrypt the `OK`; added later, the
///    client's first TLS bytes may arrive as plaintext input, and be rejected.
///
///    ```
///    socket ──▶ TLS handler ──▶ ByteToMessageHandler(FrameDecoder()) ──▶ IMAPServerHandler ──▶ app
///    ```
///    No handler that buffers inbound bytes may sit between the TLS handler and the `FrameDecoder`:
///    plaintext it held would be delivered as if it came through TLS.
/// 3. Write nothing else until the handshake completes: such writes fail their promise with
///    ``ResponseDuringStartTLS``, not `errorCaught`, and nothing is sent, as it would follow the `OK` in
///    plaintext. That includes a `BYE` written for a failed handshake.
/// 4. The TLS handler must fire `NIOTLS.TLSUserEvent.handshakeCompleted` once the handshake is done,
///    before delivering any data, as `NIOSSLServerHandler` does. Input and writes are accepted again
///    from then on.
/// 5. Update ``capabilities`` and the capabilities the application advertises: they may differ after
///    TLS (RFC 3501 §6.2.1). Advertise authentication, e.g. drop `LOGINDISABLED`, only over TLS
///    (RFC 3501 §6.2.3).
///
/// Answer every command through this handler too: it counts tagged commands in flight, and a tagged
/// response sent around it leaves its tag counted, so every later `STARTTLS` is rejected (fails closed).
///
/// Until `handshakeCompleted`, input is rejected, so the connection fails closed if the event never
/// arrives: a TLS handler that doesn't emit `TLSUserEvent`, or a handler that consumes it, such as
/// NIOTLS's `ApplicationProtocolNegotiationHandler` or `NIOTypedApplicationProtocolNegotiationHandler`.
/// With those, fire the event yourself, synchronously in the closure, from the handler's own context,
/// so that it reaches the handlers after it before the reads it buffered:
///
/// ```swift
/// try channel.pipeline.syncOperations.context(handlerType: ApplicationProtocolNegotiationHandler.self)
///     .fireUserInboundEventTriggered(TLSUserEvent.handshakeCompleted(negotiatedProtocol: nil))
/// ```
/// For the typed handler, look up `NIOTypedApplicationProtocolNegotiationHandler<Result>.self`, with its
/// `Result`. Fired through `channel.pipeline`, the event passes that handler again, which traps. Fire it
/// before the future the closure returns completes: the handler holds reads back until then, and
/// delivers them on completion, ahead of an event fired later.
///
/// Answer `STARTTLS` with `BAD` when TLS is already active (RFC 9051 §6.2.1) or the session is
/// authenticated (RFC 2595 §3.1): after an `OK` this handler waits for a handshake that never comes,
/// rejecting all input.
///
/// STARTTLS protects against an attacker on the path only if the client verifies the server's
/// certificate and host name (RFC 9051 §11.1, RFC 7817). Serve a certificate valid for the name clients
/// connect to.
///
/// The handler writes `* BYE`, fires ``UnexpectedInputAfterStartTLS``, and closes the connection:
/// - on any input between `STARTTLS` and the handshake completing, which is plaintext that must not be
///   mistaken for part of the TLS session. That includes bytes in the same read as `STARTTLS`, even
///   when the `OK` was written while handling it.
/// - on a `STARTTLS` that isn't alone: received while other commands are in flight or a continuation
///   request is pending, whose responses would go out through TLS; with bytes behind it in its frame;
///   or ended by a bare `CR`, whose `LF` may arrive in the TLS session. The application doesn't receive
///   that `STARTTLS`.
///
/// The `BYE` texts differ for the two. It goes out in plaintext only before the TLS handler is added;
/// after, the TLS handler holds it for a handshake the close ends. Writes after the `BYE` fail their
/// promise with `ChannelError.ioOnClosedChannel`.
///
/// A tagged `NO` or `BAD` for `STARTTLS` ends the wait without an upgrade.
public final class IMAPServerHandler: ChannelDuplexHandler {
    public typealias InboundIn = FramingResult
    public typealias InboundOut = CommandStreamPart
    public typealias OutboundIn = Response
    public typealias OutboundOut = ByteBuffer

    private var _continuationRequest: ContinuationRequest
    public var continuationRequest: ContinuationRequest {
        get {
            self._continuationRequest
        }
        set {
            self._continuationRequest = newValue
            self.continuationRequestBytes = Self.encode(newValue, capabilities: self.capabilities)
        }
    }

    /// Received bytes, parsed where they landed rather than coalesced into one buffer first.
    private let decoder: IMAPInputProcessor<CommandDecoder>
    private var numberOfOutstandingContinuationRequests = 0

    /// The encoded continuation request, written once per outstanding request.
    ///
    /// Coalesced into one `ByteBuffer` rather than kept as regions, because it is a handful of bytes
    /// that gets written many times over the life of the connection.
    private var continuationRequestBytes: ByteBuffer

    /// The buffer every response is encoded into, kept for the lifetime of the connection.
    ///
    /// Default sink, `IMAPOutputBuffer`, on purpose: a sink handing the channel slices of one
    /// `ByteBuffer` rather than copies allocates a fresh `ByteBuffer` per chunk while earlier ones are
    /// still in flight, and is slower on a stream of small responses.
    private var responseEncodeBuffer = ResponseEncodeBuffer(
        options: .init(),
        loggingMode: false
    )

    /// Where the connection is with respect to `STARTTLS`.
    ///
    /// ```
    ///           STARTTLS decoded                  tagged OK written
    ///  .none ─────────────────▶ .awaitingResponse ─────────────────▶ .awaitingHandshake
    ///    ▲ ▲                        │       │                               │      │
    ///    │ └─ tagged NO/BAD written ┘       │ any input           any input │      │
    ///    │                                  ▼                               ▼      │
    ///    │                              .rejected ◀─────────────────────────┘      │
    ///    │                      (BYE sent, connection closed)                      │
    ///    └──────────────────── TLSUserEvent.handshakeCompleted ────────────────────┘
    /// ```
    /// Waiting for the handshake, not just the response, is what discards frames of the same read as
    /// `STARTTLS`: the `FrameDecoder` frames a whole read before passing any frame on, so an `OK` written
    /// while handling `STARTTLS` comes before the frames that follow it. In `.awaitingHandshake` the
    /// application's writes fail too.
    ///
    /// Strict on purpose: a `STARTTLS` while another command is in flight or a continuation request is
    /// pending, with bytes behind it in its frame, or whose CRLF is split across reads (`CR` | `LF`), goes
    /// from `.none` straight to `.rejected` rather than risking plaintext that outlives the upgrade.
    private enum StartTLSState {
        case none
        case awaitingResponse(Command.Tag)
        case awaitingHandshake
        case rejected
    }

    private var startTLSState = StartTLSState.none

    /// Tags of commands passed on and not yet answered, with how many of each.
    ///
    /// `STARTTLS` is only accepted with none in flight. Tags need not be unique: after `S1 NOOP`, a
    /// `S1 STARTTLS` would take the `S1 OK` for the `NOOP` as its own and end the wait early. Counted per
    /// tag, and only decremented by a response for a tag in flight, so that responses for tags never
    /// counted, such as a `BAD` for an unparsable line, cannot free another tag.
    private var inFlightTags: [Command.Tag: Int] = [:]

    public var capabilities: [Capability] = []

    public init(
        continuationRequest: ContinuationRequest = .responseText(ResponseText(text: "OK")),
        literalSizeLimit: Int = IMAPDefaults.literalSizeLimit
    ) {
        self.decoder = IMAPInputProcessor(
            CommandDecoder(literalSizeLimit: literalSizeLimit),
            maximumBufferSize: IMAPDefaults.lineLengthLimit
        )
        self._continuationRequest = continuationRequest
        self.continuationRequestBytes = Self.encode(continuationRequest, capabilities: self.capabilities)
    }

    /// Encodes one continuation request into a single `ByteBuffer`.
    private static func encode(_ request: ContinuationRequest, capabilities: [Capability]) -> ByteBuffer {
        var encodeBuffer = ResponseEncodeBuffer(capabilities: capabilities, loggingMode: false)
        encodeBuffer.writeContinuationRequest(request)
        return encodeBuffer.readBytes().makeByteBuffer()
    }

    public func read(context: ChannelHandlerContext) {
        defer {
            context.read()
        }
        let outstanding = self.numberOfOutstandingContinuationRequests
        guard outstanding != 0 else { return }

        for _ in 0..<outstanding {
            context.write(self.wrapOutboundOut(self.continuationRequestBytes), promise: nil)
        }
        self.numberOfOutstandingContinuationRequests = 0
        context.flush()
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = self.unwrapInboundIn(data)
        // As on the client: an empty frame carries no input. Not from a `FrameDecoder`.
        guard !frame.isEmpty else { return }
        guard self.admitInput(context: context) else { return }
        switch frame {
        case .complete(let buffer), .insideLiteral(let buffer, remainingBytes: _):
            // The `FrameDecoder` ends a frame at a bare CR and then skips an LF that follows. TLS must not
            // start while that LF may still be in flight, or it would arrive in the TLS session.
            let endsWithBareCR = buffer.readableBytesView.last == UInt8(ascii: "\r")
            do {
                try self.decoder.process(buffer: buffer) { command in
                    self.numberOfOutstandingContinuationRequests += command.numberOfSynchronisingLiterals
                    guard let command = command.commandPart else { return }
                    guard case .tagged(let tagged) = command, tagged.command == .startTLS else {
                        // Before firing: the application may respond right away.
                        if let tag = command.tag {
                            self.inFlightTags[tag, default: 0] += 1
                        }
                        context.fireChannelRead(self.wrapInboundOut(command))
                        return
                    }
                    // A pending `+` would be written on the next `read()`, after the `OK`: through TLS. Bytes
                    // behind it in the frame (not from a `FrameDecoder`, which ends a frame at each line
                    // break) would be read as if they came through TLS. Rejecting here, not after acceptance,
                    // means no input can follow an accepted `STARTTLS` in the same frame.
                    guard !endsWithBareCR, self.inFlightTags.isEmpty,
                        self.numberOfOutstandingContinuationRequests == 0, self.decoder.bufferedByteCount == 0
                    else {
                        self.reject(.startTLSNotAlone, context: context)
                        return
                    }
                    // Before firing: the application may respond right away.
                    self.startTLSState = .awaitingResponse(tagged.tag)
                    context.fireChannelRead(self.wrapInboundOut(command))
                }
            } catch {
                // Never from input behind `STARTTLS`: accepted, nothing follows it; rejected, the rest of the
                // frame was dropped unparsed.
                context.fireErrorCaught(error)
            }
        case .incomplete(let requiredBytes):
            context.fireUserInboundEventTriggered(ReceivedIncompleteFrame(requiredBytes: requiredBytes))
        case .invalid(let buffer):
            context.fireUserInboundEventTriggered(ReceivedInvalidFrame(frame: buffer))
        }
    }

    /// Whether input may be processed. Rejects it between `STARTTLS` and the end of the TLS handshake,
    /// whatever it is: a command, the start of one (`.incomplete` reports bytes the `FrameDecoder` holds),
    /// a lone line feed, or a literal header that would leave the `FrameDecoder` swallowing the first bytes
    /// of the TLS session.
    private func admitInput(context: ChannelHandlerContext) -> Bool {
        switch self.startTLSState {
        case .none:
            return true
        case .awaitingResponse, .awaitingHandshake:
            self.reject(.inputBeforeHandshake, context: context)
            return false
        case .rejected:
            return false
        }
    }

    /// Why the handler ends a `STARTTLS` upgrade. See ``UnexpectedInputAfterStartTLS``.
    private enum StartTLSViolation {
        /// Input between `STARTTLS` and the end of the handshake.
        case inputBeforeHandshake
        /// A `STARTTLS` with commands in flight, a continuation request pending, a bare `CR` whose `LF`
        /// may follow, or bytes behind it in its frame.
        case startTLSNotAlone

        var byeText: String {
            switch self {
            case .inputBeforeHandshake:
                return "Input received after STARTTLS before the TLS handshake completed"
            case .startTLSNotAlone:
                return "STARTTLS must be sent alone, with nothing in flight or behind it"
            }
        }
    }

    /// Says goodbye and closes the connection. See ``UnexpectedInputAfterStartTLS``.
    ///
    /// Drops the input waiting to be decoded, so that the rest of the frame causes no further error. The
    /// `BYE` reaches the client only while no TLS handler is installed: once one is, in
    /// `.awaitingHandshake`, it holds the `BYE` for a handshake the close ends.
    private func reject(_ violation: StartTLSViolation, context: ChannelHandlerContext) {
        self.startTLSState = .rejected
        self.decoder.discardBufferedInput()
        // Written on the next `read()`, a pending `+` would follow the `BYE`.
        self.numberOfOutstandingContinuationRequests = 0
        self.responseEncodeBuffer.writeResponse(.fatal(ResponseText(text: violation.byeText)))
        for buffer in self.responseEncodeBuffer.readBytes().makeOutboundBuffers() {
            context.write(self.wrapOutboundOut(buffer), promise: nil)
        }
        context.flush()
        context.fireErrorCaught(UnexpectedInputAfterStartTLS())
        context.close(promise: nil)
    }

    public func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let response = self.unwrapOutboundIn(data)
        // Rejected writes fail their promise only: reported to `errorCaught`, a write made from there, e.g.
        // a `BYE` for any error, would be rejected and reported again, without bound.
        switch self.startTLSState {
        case .none, .awaitingResponse:
            break
        case .awaitingHandshake:
            // It would follow the `OK` in plaintext. The handler's own `BYE` doesn't come through here.
            promise?.fail(ResponseDuringStartTLS())
            return
        case .rejected:
            // The connection is closing after a `BYE`.
            promise?.fail(ChannelError.ioOnClosedChannel)
            return
        }
        self.responseWritten(response)
        self.responseEncodeBuffer.writeResponse(response)
        let bytes = self.responseEncodeBuffer.readBytes()
        // Usually one write. Several when the response carries a payload the encoder kept by reference —
        // a streamed literal — so that the payload reaches the network without being copied. See
        // `IMAPBufferList.makeOutboundBuffers()`.
        switch bytes.regionCount {
        case 0:
            context.write(self.wrapOutboundOut(ByteBuffer()), promise: promise)
        case 1:
            context.write(self.wrapOutboundOut(bytes.regions[0].byteBuffer), promise: promise)
        default:
            let buffers = bytes.makeOutboundBuffers()
            for (index, buffer) in buffers.enumerated() {
                let outbound = self.wrapOutboundOut(buffer)
                // Without a promise there is nothing to order, and no need to allocate one per write.
                if index == buffers.count - 1 || promise == nil {
                    context.write(outbound, promise: promise)
                } else {
                    context.write(outbound).cascadeFailure(to: promise)
                }
            }
        }
    }

    /// Ends the command a tagged response answers: `STARTTLS`, or one in flight.
    private func responseWritten(_ response: Response) {
        guard case .tagged(let tagged) = response else { return }
        if case .awaitingResponse(let tag) = self.startTLSState, tagged.tag == tag {
            switch tagged.state {
            case .ok:
                // Input resumes once TLS is up.
                self.startTLSState = .awaitingHandshake
            case .no, .bad:
                // No upgrade: the client carries on in plaintext.
                self.startTLSState = .none
            }
            return
        }
        guard let count = self.inFlightTags[tagged.tag] else { return }
        self.inFlightTags[tagged.tag] = count > 1 ? count - 1 : nil
    }

    public func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .awaitingHandshake = self.startTLSState, case .handshakeCompleted? = event as? TLSUserEvent {
            self.startTLSState = .none
        }
        context.fireUserInboundEventTriggered(event)
    }
}

// `IMAPServerHandler` holds per-connection mutable state and is confined to a
// single `EventLoop`, so it is deliberately non-`Sendable`.
@available(*, unavailable)
extension IMAPServerHandler: Sendable {}

extension FramingResult {
    /// Whether the frame carries no bytes. `.incomplete` reports bytes the `FrameDecoder` holds.
    fileprivate var isEmpty: Bool {
        switch self {
        case .complete(let buffer), .insideLiteral(let buffer, remainingBytes: _), .invalid(let buffer):
            return buffer.readableBytes == 0
        case .incomplete:
            return false
        }
    }
}
