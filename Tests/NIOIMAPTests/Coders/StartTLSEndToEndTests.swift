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
import NIOIMAP
import NIOSSL
import NIOTLS
import Testing

/// `STARTTLS` through real TLS: an `IMAPClientHandler` and an `IMAPServerHandler` on two channels, with the
/// bytes between them carried by ``Wire``, where an attacker may add to them.
///
/// ```
///  client app ◀─▶ IMAPClientHandler ◀─▶ [TLS] ◀─▶ Wire ◀─▶ [TLS] ◀─▶ FrameDecoder ◀─▶ IMAPServerHandler ◀─▶ server app
/// ```
@Suite(.timeLimit(.minutes(1))) struct StartTLSEndToEndTests {
    static let startTLS = CommandStreamPart.tagged(.init(tag: "S1", command: .startTLS))
    static let startTLSOK = Response.tagged(.init(tag: "S1", state: .ok(.init(text: "go"))))
    static let login = CommandStreamPart.tagged(
        .init(tag: "A1", command: .login(username: "alice", password: "hunter2"))
    )
    static let loginOK = Response.tagged(.init(tag: "A1", state: .ok(.init(text: "welcome over TLS"))))
    /// What only ever travels after `STARTTLS`, so must never be seen in plaintext.
    static let secrets = ["alice", "hunter2", "welcome over TLS"]

    @Test("a LOGIN after STARTTLS reaches the server through TLS")
    func loginThroughTLS() throws {
        let wire = try Wire()
        try wire.greetAndStartTLS()
        try wire.serverAcceptsStartTLS()

        let ok = try wire.client.readInbound(as: Response.self)
        #expect(ok == Self.startTLSOK)
        try wire.clientAddsTLS()

        try wire.client.writeAndFlush(IMAPClientHandler.Message.part(Self.login)).expectCompleted()
        try wire.transfer()
        #expect(try wire.server.readInbound(as: CommandStreamPart.self) == Self.login)

        try wire.server.writeAndFlush(Self.loginOK).expectCompleted()
        try wire.transfer()
        #expect(try wire.client.readInbound(as: Response.self) == Self.loginOK)
        for secret in Self.secrets {
            #expect(!wire.carried.contains(secret), "\(secret) went out in plaintext")
        }
    }

    /// The negotiation handlers consume `handshakeCompleted`; the server fires it on as its documentation says.
    @Test(
        "a LOGIN after STARTTLS reaches a server behind a negotiation handler",
        arguments: Negotiation.allCases
    )
    func loginThroughServerNegotiationHandler(negotiation: Negotiation) throws {
        let wire = try Wire()
        try wire.greetAndStartTLS()
        try wire.serverAcceptsStartTLS(negotiation: negotiation)
        _ = try wire.client.readInbound(as: Response.self)
        try wire.clientAddsTLS()

        try wire.client.writeAndFlush(IMAPClientHandler.Message.part(Self.login)).expectCompleted()
        try wire.transfer()
        #expect(try wire.server.readInbound(as: CommandStreamPart.self) == Self.login)
        #expect(wire.server.isActive)
    }

    /// As on the server: the client fires `handshakeCompleted` on as its documentation says.
    @Test(
        "a LOGIN after STARTTLS goes out from a client behind a negotiation handler",
        arguments: Negotiation.allCases
    )
    func loginThroughClientNegotiationHandler(negotiation: Negotiation) throws {
        let wire = try Wire()
        try wire.greetAndStartTLS()
        try wire.serverAcceptsStartTLS()
        _ = try wire.client.readInbound(as: Response.self)
        try wire.clientAddsTLS(negotiation: negotiation)

        try wire.client.writeAndFlush(IMAPClientHandler.Message.part(Self.login)).expectCompleted()
        try wire.transfer()
        #expect(try wire.server.readInbound(as: CommandStreamPart.self) == Self.login)
        try wire.server.writeAndFlush(Self.loginOK).expectCompleted()
        try wire.transfer()
        #expect(try wire.client.readInbound(as: Response.self) == Self.loginOK)
        #expect(wire.client.isActive)
    }

    /// Once TLS is installed the TLS handler reads it, as the start of a handshake, and fails.
    @Test("plaintext reaching the server after TLS is added, before the ClientHello, fails TLS")
    func plaintextToServerBeforeClientHello() throws {
        let wire = try Wire()
        try wire.greetAndStartTLS()
        try wire.serverAcceptsStartTLS()
        #expect(try wire.client.readInbound(as: Response.self) == Self.startTLSOK)

        // A later segment, injected before the client's ClientHello.
        expectTLSFailure { try wire.server.writeInbound(ByteBuffer(string: "A2 LOGIN mallory secret\r\n")) }
        #expect(try wire.server.readInbound(as: CommandStreamPart.self) == nil, "nothing reaches the application")
        #expect(!wire.server.isActive)
    }

    @Test("plaintext reaching the client after TLS is added, before the ServerHello, fails TLS")
    func plaintextToClientBeforeServerHello() throws {
        let wire = try Wire()
        try wire.greetAndStartTLS()
        try wire.serverAcceptsStartTLS()
        #expect(try wire.client.readInbound(as: Response.self) == Self.startTLSOK)
        // The ClientHello waits, unsent.
        try wire.addClientTLS()

        expectTLSFailure { try wire.client.writeInbound(ByteBuffer(string: "* CAPABILITY IMAP4rev1 LITERAL+\r\n")) }
        #expect(try wire.client.readInbound(as: Response.self) == nil, "nothing reaches the application")
        #expect(!wire.client.isActive)
    }

    @Test("plaintext an attacker appends to the STARTTLS OK is rejected by the client")
    func injectionAfterOK() throws {
        let wire = try Wire()
        try wire.greetAndStartTLS()
        wire.injectIntoNextServerSegment("* CAPABILITY IMAP4rev1 LITERAL+\r\n")

        #expect(throws: UnexpectedInputAfterStartTLS.self) { try wire.serverAcceptsStartTLS() }
        #expect(try wire.client.readInbound(as: Response.self) == nil, "the OK is not passed on")
        #expect(!wire.client.isActive)
    }

    /// The attacker makes the real `OK` end a FETCH it opened. Accepted, the client's parser would stay inside
    /// that FETCH in the TLS session.
    @Test("an OK an attacker puts inside an unfinished FETCH is rejected by the client")
    func okInsideFetch() throws {
        let wire = try Wire()
        try wire.greetAndStartTLS()
        wire.injectIntoNextServerSegment(#"* 1 FETCH (FLAGS (\Seen) "#, placement: .before)

        #expect(throws: UnexpectedInputAfterStartTLS.self) { try wire.serverAcceptsStartTLS() }
        while let response = try wire.client.readInbound(as: Response.self) {
            #expect(response != Self.startTLSOK, "the OK is not passed on")
        }
        #expect(!wire.client.isActive)
    }

    @Test("plaintext an attacker appends to STARTTLS is rejected by the server")
    func injectionAfterStartTLS() throws {
        let wire = try Wire()
        try wire.greet()
        wire.injectIntoNextClientSegment("A2 LOGIN mallory secret\r\n")

        try wire.client.writeAndFlush(IMAPClientHandler.Message.part(Self.startTLS)).expectCompleted()
        #expect(throws: UnexpectedInputAfterStartTLS.self) { try wire.transfer() }
        #expect(try wire.server.readInbound(as: CommandStreamPart.self) == Self.startTLS)
        #expect(try wire.server.readInbound(as: CommandStreamPart.self) == nil, "the injected LOGIN is not passed on")
        #expect(!wire.server.isActive)
    }
}

/// Carries bytes between a client and a server channel until neither has anything left to send.
///
/// Channels are not `finish()`ed: with TLS up, that waits for a `close_notify` nobody carries.
private final class Wire {
    let client: EmbeddedChannel
    let server: EmbeddedChannel
    /// Everything carried so far, in both directions.
    private(set) var carried = ""
    private var clientInjection: Injection?
    private var serverInjection: Injection?
    private let serverContext: NIOSSLContext
    private let clientContext: NIOSSLContext

    init() throws {
        let certificate = try NIOSSLCertificate(bytes: Array(testCertificate.utf8), format: .pem)
        let key = try NIOSSLPrivateKey(bytes: Array(testPrivateKey.utf8), format: .pem)
        self.serverContext = try NIOSSLContext(
            configuration: .makeServerConfiguration(
                certificateChain: [.certificate(certificate)],
                privateKey: .privateKey(key)
            )
        )
        var clientConfiguration = TLSConfiguration.makeClientConfiguration()
        clientConfiguration.trustRoots = .certificates([certificate])
        // Test only: the certificate isn't for a host name. Real clients set `serverHostname` and keep full
        // verification, or STARTTLS doesn't stop an attacker on the path.
        clientConfiguration.certificateVerification = .noHostnameVerification
        self.clientContext = try NIOSSLContext(configuration: clientConfiguration)

        self.client = EmbeddedChannel(handler: IMAPClientHandler())
        self.server = EmbeddedChannel(handlers: [ByteToMessageHandler(FrameDecoder()), IMAPServerHandler()])
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: 1)
        try self.client.connect(to: address).expectCompleted()
        try self.server.connect(to: address).expectCompleted()
    }

    /// Where injected bytes go in the segment they are added to.
    enum Placement {
        case before
        case after
    }

    private struct Injection {
        var bytes: ByteBuffer
        var placement: Placement
    }

    /// Adds `bytes` to the next bytes the client sends.
    func injectIntoNextClientSegment(_ bytes: String, placement: Placement = .after) {
        self.clientInjection = Injection(bytes: ByteBuffer(string: bytes), placement: placement)
    }

    /// Adds `bytes` to the next bytes the server sends.
    func injectIntoNextServerSegment(_ bytes: String, placement: Placement = .after) {
        self.serverInjection = Injection(bytes: ByteBuffer(string: bytes), placement: placement)
    }

    /// Round trips after which `transfer()` gives up: a TLS handshake takes a handful.
    private static let maximumRoundTrips = 32

    /// Carries bytes both ways until both sides are quiet.
    func transfer() throws {
        var moved = true
        var roundTrips = 0
        while moved {
            moved = false
            roundTrips += 1
            guard roundTrips <= Self.maximumRoundTrips else {
                Issue.record("Still talking after \(Self.maximumRoundTrips) round trips")
                return
            }
            self.client.embeddedEventLoop.run()
            self.server.embeddedEventLoop.run()
            if var bytes = try self.collectOutbound(self.client) {
                self.inject(&self.clientInjection, into: &bytes)
                try self.server.writeInbound(bytes)
                moved = true
            }
            if var bytes = try self.collectOutbound(self.server) {
                self.inject(&self.serverInjection, into: &bytes)
                try self.client.writeInbound(bytes)
                moved = true
            }
        }
    }

    /// Everything `channel` has written, as one segment.
    private func collectOutbound(_ channel: EmbeddedChannel) throws -> ByteBuffer? {
        var segment: ByteBuffer?
        while var bytes = try channel.readOutbound(as: ByteBuffer.self) {
            self.carried += String(decoding: bytes.readableBytesView, as: UTF8.self)
            if segment == nil {
                segment = bytes
            } else {
                segment!.writeBuffer(&bytes)
            }
        }
        return segment
    }

    private func inject(_ injection: inout Injection?, into segment: inout ByteBuffer) {
        guard var injected = injection else { return }
        injection = nil
        switch injected.placement {
        case .before:
            injected.bytes.writeBuffer(&segment)
            segment = injected.bytes
        case .after:
            segment.writeBuffer(&injected.bytes)
        }
    }

    func greet() throws {
        try self.server.writeAndFlush(Response.untagged(.conditionalState(.ok(.init(text: "ready"))))).expectCompleted()
        try self.transfer()
        #expect(
            try self.client.readInbound(as: Response.self) == .untagged(.conditionalState(.ok(.init(text: "ready"))))
        )
    }

    /// The greeting, and `STARTTLS` up to the server application.
    func greetAndStartTLS() throws {
        try self.greet()
        try self.client.writeAndFlush(IMAPClientHandler.Message.part(StartTLSEndToEndTests.startTLS)).expectCompleted()
        try self.transfer()
        #expect(try self.server.readInbound(as: CommandStreamPart.self) == StartTLSEndToEndTests.startTLS)
    }

    /// The server writes the `OK` in plaintext, then puts TLS in front of the `FrameDecoder`, and
    /// `negotiation`'s handler behind it.
    func serverAcceptsStartTLS(negotiation: StartTLSEndToEndTests.Negotiation? = nil) throws {
        try self.server.writeAndFlush(StartTLSEndToEndTests.startTLSOK).expectCompleted()
        try self.addTLS(NIOSSLServerHandler(context: self.serverContext), to: self.server, negotiation: negotiation)
        try self.transfer()
    }

    /// The client puts TLS in front of `IMAPClientHandler`, with `negotiation`'s handler behind it, and
    /// completes the handshake.
    func clientAddsTLS(negotiation: StartTLSEndToEndTests.Negotiation? = nil) throws {
        try self.addClientTLS(negotiation: negotiation)
        try self.transfer()
    }

    /// The client puts TLS in front of `IMAPClientHandler`; its ClientHello waits for `transfer()`.
    func addClientTLS(negotiation: StartTLSEndToEndTests.Negotiation? = nil) throws {
        // Test only, see `init()`.
        let tls = try NIOSSLClientHandler(context: self.clientContext, serverHostname: nil)
        try self.addTLS(tls, to: self.client, negotiation: negotiation)
    }

    private func addTLS(
        _ tls: any ChannelHandler,
        to channel: EmbeddedChannel,
        negotiation: StartTLSEndToEndTests.Negotiation?
    ) throws {
        try channel.pipeline.syncOperations.addHandler(tls, position: .first)
        guard let negotiation else { return }
        try channel.pipeline.syncOperations.addHandler(negotiation.makeHandler(), position: .after(tls))
    }
}

extension StartTLSEndToEndTests {
    /// A NIOTLS handler that consumes `handshakeCompleted`, between the TLS handler and the IMAP handler.
    enum Negotiation: CaseIterable {
        case applicationProtocolNegotiationHandler
        case typedApplicationProtocolNegotiationHandler

        /// A handler whose closure fires `handshakeCompleted` on as `IMAPClientHandler` and
        /// `IMAPServerHandler` document: synchronously, from the handler's own context.
        func makeHandler() -> any ChannelHandler {
            switch self {
            case .applicationProtocolNegotiationHandler:
                return ApplicationProtocolNegotiationHandler { _, channel in
                    Self.fireHandshakeCompleted(from: ApplicationProtocolNegotiationHandler.self, on: channel)
                }
            case .typedApplicationProtocolNegotiationHandler:
                return NIOTypedApplicationProtocolNegotiationHandler<Void> { _, channel in
                    Self.fireHandshakeCompleted(
                        from: NIOTypedApplicationProtocolNegotiationHandler<Void>.self,
                        on: channel
                    )
                }
            }
        }

        private static func fireHandshakeCompleted<Handler: ChannelHandler>(
            from handlerType: Handler.Type,
            on channel: any Channel
        ) -> EventLoopFuture<Void> {
            do {
                try channel.pipeline.syncOperations.context(handlerType: handlerType)
                    .fireUserInboundEventTriggered(TLSUserEvent.handshakeCompleted(negotiatedProtocol: nil))
            } catch {
                return channel.eventLoop.makeFailedFuture(error)
            }
            return channel.eventLoop.makeSucceededVoidFuture()
        }
    }
}

/// Runs `body`, expecting it to throw a TLS error: TLS, not the IMAP handler, caught the plaintext.
private func expectTLSFailure(sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> Void) {
    do {
        try body()
        Issue.record("Expected a TLS error", sourceLocation: sourceLocation)
    } catch {
        #expect(error is NIOSSLError || error is BoringSSLError, "\(error)", sourceLocation: sourceLocation)
    }
}

extension EventLoopFuture {
    /// The value, or the error thrown. `EmbeddedChannel` completes synchronously: a future still
    /// pending here would make `wait()` block forever, so it fails instead.
    @discardableResult
    func expectCompleted(sourceLocation: SourceLocation = #_sourceLocation) throws -> Value? {
        let box = NIOLoopBoundBox<Result<Value, any Error>?>(nil, eventLoop: self.eventLoop)
        self.whenComplete { box.value = $0 }
        guard let result = box.value else {
            Issue.record("Still pending", sourceLocation: sourceLocation)
            return nil
        }
        return try result.get()
    }
}

/// Self-signed, from swift-nio-ssl's tests. Valid until 2047.
private let testCertificate = """

    -----BEGIN CERTIFICATE-----
    MIIGGzCCBAOgAwIBAgIJAJ/X0Fo0ynmEMA0GCSqGSIb3DQEBCwUAMIGjMQswCQYD
    VQQGEwJVUzETMBEGA1UECAwKQ2FsaWZvcm5pYTEWMBQGA1UEBwwNU2FuIEZyYW5z
    b2t5bzEuMCwGA1UECgwlU2FuIEZyYW5zb2t5byBJbnN0aXR1dGUgb2YgVGVjaG5v
    bG9neTEVMBMGA1UECwwMUm9ib3RpY3MgTGFiMSAwHgYDVQQDDBdyb2JvdHMuc2Fu
    ZnJhbnNva3lvLmVkdTAeFw0xNzEwMTYyMTAxMDJaFw00NzEwMDkyMTAxMDJaMIGj
    MQswCQYDVQQGEwJVUzETMBEGA1UECAwKQ2FsaWZvcm5pYTEWMBQGA1UEBwwNU2Fu
    IEZyYW5zb2t5bzEuMCwGA1UECgwlU2FuIEZyYW5zb2t5byBJbnN0aXR1dGUgb2Yg
    VGVjaG5vbG9neTEVMBMGA1UECwwMUm9ib3RpY3MgTGFiMSAwHgYDVQQDDBdyb2Jv
    dHMuc2FuZnJhbnNva3lvLmVkdTCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoC
    ggIBAO9rzJOOE8cmsIqAJMCrHDxkBAMgZhMsJ863MnWtVz5JIJK6CKI/Nu26tEzo
    kHy3EI9565RwikvauheMsWaTFA4PD/P+s1DtxRCGIcK5x+SoTN7Drn5ZueoJNZRf
    TYuN+gwyhprzrZrYjXpvEVPYuSIeUqK5XGrTyFA2uGj9wY3f9IF4rd7JT0ewRb1U
    8OcR7xQbXKGjkY4iJE1TyfmIsBZboKaG/aYa9KbnWyTkDssaELWUIKrjwwuPgVgS
    vlAYmo12MlsGEzkO9z78jvFmhUOsaEldM8Ua2AhOKW0oSYgauVuro/Ap/o5zn8PD
    IDapl9g+5vjN2LucqX2a9utoFvxSKXT4NvfpL9fJvzdBNMM4xpqtHIkV0fkiMbWk
    EW2FFlOXKnIJV8wT4a9iduuIDMg8O7oc+gt9pG9MHTWthXm4S29DARTqfZ48bW77
    z8RrEURV03o05b/twuAJSRyyOCUi61yMo3YNytebjY2W3Pxqpq+YmT5qhqBZDLlT
    LMptuFdISv6SQgg7JoFHGMWRXUavMj/sn5qZD4pQyZToHJ2Vtg5W/MI1pKwc3oKD
    6M3/7Gf35r92V/ox6XT7+fnEsAH8AtQiZJkEbvzJ5lpUihSIaV3a/S+jnk7Lw8Tp
    vjtpfjOg+wBblc38Oa9tk2WdXwYDbnvbeL26WmyHwQTUBi1jAgMBAAGjUDBOMB0G
    A1UdDgQWBBToPRmTBQEF5F5LcPiUI5qBNPBU+DAfBgNVHSMEGDAWgBToPRmTBQEF
    5F5LcPiUI5qBNPBU+DAMBgNVHRMEBTADAQH/MA0GCSqGSIb3DQEBCwUAA4ICAQCY
    gxM5lufF2lTB9sH0s1E1VTERv37qoapNP+aw06oZkAD67QOTXFzbsM3JU1diY6rV
    Y0g9CLzRO7gZY+kmi1WWnsYiMMSIGjIfsB8S+ot43LME+AJXPVeDZQnoZ6KQ/9r+
    71Umi4AKLoZ9dInyUIM3EHg9pg5B0eEINrh4J+OPGtlC3NMiWxdmIkZwzfXa+64Z
    8k5aX5piMTI+9BQSMWw5l7tFT/PISuI8b/Ln4IUBXKA0xkONXVnjPOmS0h7MBoc2
    EipChDKnK+Mtm9GQewOCKdS2nsrCndGkIBnUix4ConUYIoywVzWGMD+9OzKNg76d
    O6A7MxdjEdKhf1JDvklxInntDUDTlSFL4iEFELwyRseoTzj8vJE+cL6h6ClasYQ6
    p0EeL3UpICYerfIvPhohftCivCH3k7Q1BSf0fq73cQ55nrFAHrqqYjD7HBeBS9hn
    3L6bz9Eo6U9cuxX42k3l1N44BmgcDPin0+CRTirEmahUMb3gmvoSZqQ3Cz86GkIg
    7cNJosc9NyevQlU9SX3ptEbv33tZtlB5GwgZ2hiGBTY0C3HaVFjLpQiSS5ygZLgI
    /+AKtah7sTHIAtpUH1ZZEgKPl1Hg6J4x/dBkuk3wxPommNHaYaHREXF+fHMhBrSi
    yH8agBmmECpa21SVnr7vrL+KSqfuF+GxwjSNsSR4SA==
    -----END CERTIFICATE-----
    """

/// The key of ``testCertificate``.
private let testPrivateKey = """

    -----BEGIN RSA PRIVATE KEY-----
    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
    -----END RSA PRIVATE KEY-----
    """
