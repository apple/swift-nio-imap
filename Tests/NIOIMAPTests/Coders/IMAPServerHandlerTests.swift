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
import NIOIMAP
import NIOTLS
import Testing

@Suite struct IMAPServerHandlerTests {
    @Test("simple command and response")
    func simpleCommandAndResponse() {
        let helper = Helper()
        defer {
            _ = try? helper.channel.finish()
        }
        helper.writeInbound("a LOGIN \"user\" \"password\"\r\n")
        helper.expectInbound(.tagged(.init(tag: "a", command: .login(username: "user", password: "password"))))
        helper.writeOutbound(.tagged(.init(tag: "a", state: .ok(.init(text: "yo")))))
        helper.expectOutboundString("a OK yo\r\n")
    }

    @Test("simple command with continuation request works")
    func simpleCommandWithContinuationRequestWorks() {
        let helper = Helper()
        defer {
            _ = try? helper.channel.finish()
        }
        helper.writeInbound("a LOGIN {4}\r\n")
        var result: CommandStreamPart?
        #expect(throws: Never.self) {
            result = try helper.channel.readInbound(as: CommandStreamPart.self)
        }
        #expect(result == nil)

        // Nothing happens until `read()`
        var outbound: ByteBuffer?
        #expect(throws: Never.self) {
            outbound = try helper.channel.readOutbound(as: ByteBuffer.self)
        }
        #expect(outbound == nil)

        helper.channel.read()
        helper.expectOutboundString("+ OK\r\n")

        helper.writeInbound("user \"password\"\r\n")

        helper.expectInbound(.tagged(.init(tag: "a", command: .login(username: "user", password: "password"))))
        helper.writeOutbound(.tagged(.init(tag: "a", state: .ok(.init(text: "yo")))))
        helper.expectOutboundString("a OK yo\r\n")
    }

    @Test("simple command with continuation request works even if client misbehaves and sends without waiting")
    func simpleCommandWithContinuationRequestWorksEvenIfClientMisbehavesAndSendsWithoutWaiting() {
        let helper = Helper()
        defer {
            _ = try? helper.channel.finish()
        }
        helper.writeInbound("a LOGIN {4}\r\nuser \"password\"\r\n")
        // Nothing happens until `read()`
        var outbound: ByteBuffer?
        #expect(throws: Never.self) {
            outbound = try helper.channel.readOutbound(as: ByteBuffer.self)
        }
        #expect(outbound == nil)

        helper.expectInbound(.tagged(.init(tag: "a", command: .login(username: "user", password: "password"))))
        helper.writeOutbound(.tagged(.init(tag: "a", state: .ok(.init(text: "yo")))))
        helper.expectOutboundString("a OK yo\r\n")

        helper.channel.read()
        helper.expectOutboundString("+ OK\r\n")
    }

    @Test("setting continuation request on live handler")
    func settingContinuationRequestOnLiveHandler() {
        let helper = Helper()
        defer {
            _ = try? helper.channel.finish()
        }
        helper.handler.continuationRequest = ContinuationRequest.responseText(.init(text: "FoO"))

        helper.writeInbound("a LOGIN {4}\r\n")
        var result: CommandStreamPart?
        #expect(throws: Never.self) {
            result = try helper.channel.readInbound(as: CommandStreamPart.self)
        }
        #expect(result == nil)

        // Nothing happens until `read()`
        var outbound: ByteBuffer?
        #expect(throws: Never.self) {
            outbound = try helper.channel.readOutbound(as: ByteBuffer.self)
        }
        #expect(outbound == nil)

        helper.channel.read()
        helper.expectOutboundString("+ FoO\r\n")

        helper.writeInbound("user \"password\"\r\n")

        helper.expectInbound(.tagged(.init(tag: "a", command: .login(username: "user", password: "password"))))
        helper.writeOutbound(.tagged(.init(tag: "a", state: .ok(.init(text: "yo")))))
        helper.expectOutboundString("a OK yo\r\n")
    }

    @Test("setting continuation request in init")
    mutating func settingContinuationRequestInInit() {
        let handler = IMAPServerHandler(continuationRequest: ContinuationRequest.responseText(.init(text: "FoO")))
        let helper = Helper(
            channel: EmbeddedChannel(handlers: [ByteToMessageHandler(FrameDecoder()), handler]),
            handler: handler
        )
        defer {
            _ = try? helper.channel.finish()
        }

        helper.writeInbound("a LOGIN {4}\r\n")
        var result: CommandStreamPart?
        #expect(throws: Never.self) {
            result = try helper.channel.readInbound(as: CommandStreamPart.self)
        }
        #expect(result == nil)

        // Nothing happens until `read()`
        var outbound: ByteBuffer?
        #expect(throws: Never.self) {
            outbound = try helper.channel.readOutbound(as: ByteBuffer.self)
        }
        #expect(outbound == nil)

        helper.channel.read()
        helper.expectOutboundString("+ FoO\r\n")

        helper.writeInbound("user \"password\"\r\n")

        helper.expectInbound(.tagged(.init(tag: "a", command: .login(username: "user", password: "password"))))
        helper.writeOutbound(.tagged(.init(tag: "a", state: .ok(.init(text: "yo")))))
        helper.expectOutboundString("a OK yo\r\n")
    }

    // We previously had a bug where the response encode buffer was dropped with every
    // individual server response, meaning we lost the state. We need to state to insert
    // correct spaces in between streaming fetch attributes. This test prevents regression.
    @Test("fetch responses include spaces")
    mutating func fetchResponsesIncludeSpaces() {
        // note that the same handler (and therefore the same `ResponseEncodeBuffer` is used
        // throughout the test
        let handler = IMAPServerHandler()
        let helper = Helper(
            channel: EmbeddedChannel(handler: handler),
            handler: handler
        )
        defer {
            _ = try? helper.channel.finish()
        }

        // single attribute
        helper.writeOutbound(.fetch(.start(1)), wait: false)
        helper.expectOutboundString("* 1 FETCH (")

        // multiple attributes
        helper.writeOutbound(.fetch(.start(2)), wait: false)
        helper.expectOutboundString("* 2 FETCH (")
        helper.writeOutbound(.fetch(.simpleAttribute(.flags([.answered, .draft]))), wait: false)
        helper.expectOutboundString("FLAGS (\\Answered \\Draft)")
        helper.writeOutbound(.fetch(.simpleAttribute(.uid(999))), wait: false)
        helper.expectOutboundString(" UID 999")
        helper.writeOutbound(.fetch(.simpleAttribute(.rfc822Size(876))), wait: false)
        helper.expectOutboundString(" RFC822.SIZE 876")
        helper.writeOutbound(.fetch(.finish), wait: false)
        helper.expectOutboundString(")\r\n")

        // multiple attributes with streaming
        helper.writeOutbound(.fetch(.start(2)), wait: false)
        helper.expectOutboundString("* 2 FETCH (")
        helper.writeOutbound(.fetch(.simpleAttribute(.flags([.answered, .draft]))), wait: false)
        helper.expectOutboundString("FLAGS (\\Answered \\Draft)")
        helper.writeOutbound(.fetch(.simpleAttribute(.uid(999))), wait: false)
        helper.expectOutboundString(" UID 999")
        helper.writeOutbound(.fetch(.streamingBegin(kind: .rfc822, byteCount: 5)), wait: false)
        helper.expectOutboundString(" RFC822 {5}\r\n")
        helper.writeOutbound(.fetch(.streamingBytes("12345")), wait: false)
        helper.expectOutboundString("12345")
        helper.writeOutbound(.fetch(.streamingEnd), wait: false)
        helper.expectOutboundString("")
        helper.writeOutbound(.fetch(.simpleAttribute(.rfc822Size(876))), wait: false)
        helper.expectOutboundString(" RFC822.SIZE 876")
        helper.writeOutbound(.fetch(.finish), wait: false)
        helper.expectOutboundString(")\r\n")
    }

    @Test("authentication flow")
    mutating func authenticationFlow() {
        let handler = IMAPServerHandler()
        let helper = Helper(
            channel: EmbeddedChannel(handlers: [ByteToMessageHandler(FrameDecoder()), handler]),
            handler: handler
        )
        defer {
            _ = try? helper.channel.finish()
        }

        // client starts authentication
        helper.writeInbound("A1 AUTHENTICATE GSSAPI\r\n")
        helper.expectInbound(
            .tagged(.init(tag: "A1", command: .authenticate(mechanism: .gssAPI, initialResponse: nil)))
        )

        // server sends challenge
        helper.writeOutbound(.authenticationChallenge("challenge1"))
        helper.expectOutboundBuffer("+ Y2hhbGxlbmdlMQ==\r\n")

        // client responds
        helper.writeInbound("cmVzcG9uc2Ux\r\n")
        helper.expectInbound(.continuationResponse("response1"))

        // server challenge 2
        helper.writeOutbound(.authenticationChallenge("challenge2"))
        helper.expectOutboundBuffer("+ Y2hhbGxlbmdlMg==\r\n")

        // client responds
        helper.writeInbound("cmVzcG9uc2Uy\r\n")
        helper.expectInbound(.continuationResponse("response2"))

        // server challenge 3 (empty)
        helper.writeOutbound(.authenticationChallenge(""))
        helper.expectOutboundBuffer("+ \r\n")

        // client responds
        helper.writeInbound("cmVzcG9uc2Uz\r\n")
        helper.expectInbound(.continuationResponse("response3"))

        // all done
        helper.writeOutbound(.tagged(.init(tag: "A1", state: .ok(.init(text: "Success")))))
        helper.expectOutboundBuffer("A1 OK Success\r\n")
    }

    @Test("append")
    mutating func append() {
        let handler = IMAPServerHandler(
            continuationRequest: .responseText(ResponseText(text: "Ready for literal data"))
        )
        let helper = Helper(
            channel: EmbeddedChannel(handlers: [ByteToMessageHandler(FrameDecoder()), handler]),
            handler: handler
        )
        defer {
            _ = try? helper.channel.finish()
        }

        helper.writeInbound("A1 APPEND saved-messages (\\Seen) {12}\r\n")
        helper.expectInbound(.append(.start(tag: "A1", appendingTo: MailboxName("saved-messages"))))
        helper.expectInbound(
            .append(
                .beginMessage(
                    message: AppendMessage(
                        options: AppendOptions(flagList: [.seen]),
                        data: AppendData(byteCount: 12)
                    )
                )
            )
        )

        helper.channel.read()
        helper.expectOutboundBuffer("+ Ready for literal data\r\n")

        helper.writeInbound("012345678901")
        helper.expectInbound(.append(.messageBytes("012345678901")))

        helper.writeInbound("\r\n")
        helper.expectInbound(.append(.endMessage))
        helper.expectInbound(.append(.finish))

        helper.channel.read()
        helper.expectOutboundBufferEmpty()

        helper.writeOutbound(.tagged(TaggedResponse(tag: "A1", state: .ok(.init(text: "Done appending")))))
        helper.expectOutboundBuffer("A1 OK Done appending\r\n")

        helper.writeInbound("A2 NOOP\r\n")
        helper.expectInbound(.tagged(.init(tag: "A2", command: .noop)))
        helper.channel.read()
        helper.expectOutboundBufferEmpty()
    }

    // MARK: STARTTLS

    static let inputAfterStartTLSBye = "* BYE Input received after STARTTLS before the TLS handshake completed\r\n"
    static let startTLSNotAloneBye = "* BYE STARTTLS must be sent alone, with nothing in flight or behind it\r\n"
    static let handshakeCompleted = TLSUserEvent.handshakeCompleted(negotiatedProtocol: nil)

    /// Input that must make the server say BYE and hang up when it follows `STARTTLS`.
    ///
    /// Each is a different way for the `FrameDecoder` to hold or emit bytes after the command.
    static let inputAfterStartTLS: [(name: String, bytes: String)] = [
        ("a complete command", "A2 NOOP\r\n"),
        ("a command with a literal header", "A2 LOGIN {5}\r\n"),
        ("an APPEND literal header", "A2 APPEND INBOX {5}\r\n"),
        ("a partial line", "A2 LOGIN \"ev"),
        ("a partial command", "A2 LOG"),
        ("an invalid frame", "A2 {x}\r\n"),
        ("a lone line feed", "\n"),
        ("a lone carriage return", "\r"),
    ]

    @Test("input in the same read after STARTTLS closes the connection", arguments: inputAfterStartTLS)
    func inputInSameReadAfterStartTLS(input: (name: String, bytes: String)) {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        #expect(throws: UnexpectedInputAfterStartTLS.self, "\(input.name)") {
            try helper.channel.writeInbound(helper.buffer(string: "S1 STARTTLS\r\n" + input.bytes))
        }
        helper.expectInbound(.tagged(.init(tag: "S1", command: .startTLS)))
        helper.expectNoInbound()
        helper.expectOutboundString(Self.inputAfterStartTLSBye)
        #expect(!helper.channel.isActive)
    }

    @Test(
        "input in the same read after STARTTLS closes the connection, even when answered synchronously",
        arguments: inputAfterStartTLS
    )
    func inputInSameReadAfterSynchronouslyAnsweredStartTLS(input: (name: String, bytes: String)) {
        let application = Application(startTLSResponse: .synchronousOK)
        let helper = Helper(application: application)
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\r\n" + input.bytes)
        #expect(application.commands == [.tagged(.init(tag: "S1", command: .startTLS))], "\(input.name)")
        #expect(application.errors.count == 1, "\(input.name)")
        #expect(application.errors.first is UnexpectedInputAfterStartTLS, "\(input.name)")
        helper.expectOutboundString("S1 OK go\r\n")
        helper.expectOutboundString(Self.inputAfterStartTLSBye)
        #expect(!helper.channel.isActive)
    }

    @Test("input in a later read before the STARTTLS response closes the connection", arguments: inputAfterStartTLS)
    func inputInLaterReadAfterStartTLS(input: (name: String, bytes: String)) {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectInbound(.tagged(.init(tag: "S1", command: .startTLS)))
        #expect(throws: UnexpectedInputAfterStartTLS.self, "\(input.name)") {
            try helper.channel.writeInbound(helper.buffer(string: input.bytes))
        }
        helper.expectNoInbound()
        helper.expectOutboundString(Self.inputAfterStartTLSBye)
        #expect(!helper.channel.isActive)
    }

    @Test(
        "input after the STARTTLS OK but before the TLS handshake closes the connection",
        arguments: inputAfterStartTLS
    )
    func inputAfterStartTLSOKBeforeHandshake(input: (name: String, bytes: String)) {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectInbound(.tagged(.init(tag: "S1", command: .startTLS)))
        helper.writeOutbound(.tagged(.init(tag: "S1", state: .ok(.init(text: "go")))))
        helper.expectOutboundString("S1 OK go\r\n")
        #expect(throws: UnexpectedInputAfterStartTLS.self, "\(input.name)") {
            try helper.channel.writeInbound(helper.buffer(string: input.bytes))
        }
        helper.expectNoInbound()
        helper.expectOutboundString(Self.inputAfterStartTLSBye)
        #expect(!helper.channel.isActive)
    }

    @Test("frames after the first rejected one are dropped without another BYE")
    func framesAfterRejectionAreDropped() {
        let application = Application()
        let helper = Helper(application: application)
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\r\nA2 NOOP\r\nA3 NOOP\r\n")
        #expect(application.commands == [.tagged(.init(tag: "S1", command: .startTLS))])
        #expect(application.errors.count == 1)
        helper.expectOutboundString(Self.inputAfterStartTLSBye)
        helper.expectOutboundBufferEmpty()
        #expect(!helper.channel.isActive)
    }

    /// The `FrameDecoder` never puts two lines in a frame, but the handler takes frames from anything.
    @Test("a command behind STARTTLS in the same frame closes the connection")
    func commandBehindStartTLSInSameFrame() {
        Self.expectStartTLSNotAlone(inFrame: "S1 STARTTLS\r\nA2 NOOP\r\n")
    }

    /// Feeds `frame` to a handler without a `FrameDecoder`, expecting its `STARTTLS` to be rejected as not
    /// alone: one BYE, one error, closed, and nothing passed on.
    static func expectStartTLSNotAlone(inFrame frame: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let application = Application(startTLSResponse: .synchronousOK)
        let channel = EmbeddedChannel(handlers: [IMAPServerHandler(), application])
        defer { _ = try? channel.finish() }

        #expect(throws: Never.self, sourceLocation: sourceLocation) {
            try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
            try channel.writeInbound(FramingResult.complete(ByteBuffer(string: frame)))
        }
        #expect(application.commands.isEmpty, sourceLocation: sourceLocation)
        #expect(application.errors.count == 1, sourceLocation: sourceLocation)
        #expect(application.errors.first is UnexpectedInputAfterStartTLS, sourceLocation: sourceLocation)
        var written = ""
        while let buffer = try? channel.readOutbound(as: ByteBuffer.self) {
            written += String(buffer: buffer)
        }
        #expect(written == Self.startTLSNotAloneBye, sourceLocation: sourceLocation)
        #expect(!channel.isActive, sourceLocation: sourceLocation)
    }

    @Test("a STARTTLS ended by a bare CR closes the connection, as its LF may still be coming")
    func startTLSEndedByBareCR() {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        #expect(throws: UnexpectedInputAfterStartTLS.self) {
            try helper.channel.writeInbound(helper.buffer(string: "S1 STARTTLS\r"))
        }
        helper.expectNoInbound()
        helper.expectOutboundString(Self.startTLSNotAloneBye)
        #expect(!helper.channel.isActive)
    }

    @Test("a STARTTLS whose CRLF is split across reads closes the connection")
    func startTLSWithSplitCRLF() {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        #expect(throws: UnexpectedInputAfterStartTLS.self) {
            try helper.channel.writeInbound(helper.buffer(string: "S1 STARTTLS\r"))
            try helper.channel.writeInbound(helper.buffer(string: "\n"))
        }
        helper.expectNoInbound()
        #expect(!helper.channel.isActive)
    }

    /// `S1`: a duplicate tag, whose response would end the wait for `STARTTLS`. `A1`: any other tag.
    @Test("a STARTTLS while a command is in flight closes the connection", arguments: ["S1", "A1"] as [Command.Tag])
    func startTLSWhileCommandInFlight(tag: Command.Tag) {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("\(tag) NOOP\r\n")
        helper.expectInbound(.tagged(.init(tag: tag, command: .noop)))
        #expect(throws: UnexpectedInputAfterStartTLS.self) {
            try helper.channel.writeInbound(helper.buffer(string: "S1 STARTTLS\r\n"))
        }
        helper.expectNoInbound()
        helper.expectOutboundString(Self.startTLSNotAloneBye)
        #expect(!helper.channel.isActive)
    }

    @Test("a STARTTLS while an APPEND is in flight closes the connection")
    func startTLSWhileAppendInFlight() {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("X1 APPEND INBOX {1+}\r\nx\r\n")
        helper.expectInbound(.append(.start(tag: "X1", appendingTo: .inbox)))
        helper.drainInbound()
        #expect(throws: UnexpectedInputAfterStartTLS.self) {
            try helper.channel.writeInbound(helper.buffer(string: "S1 STARTTLS\r\n"))
        }
        #expect(!helper.channel.isActive)
    }

    /// The APPEND's `OK` used to count against `S1`; so would a `BAD` for a line that never parsed.
    @Test("a response for a tag not in flight does not free another", arguments: ["X1", "X9"] as [Command.Tag])
    func responseForOtherTagDoesNotFreeInFlightTag(otherTag: Command.Tag) {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 NOOP\r\n")
        helper.expectInbound(.tagged(.init(tag: "S1", command: .noop)))
        helper.writeInbound("X1 APPEND INBOX {1+}\r\nx\r\n")
        helper.drainInbound()
        helper.writeOutbound(.tagged(.init(tag: "X1", state: .ok(.init(text: "appended")))))
        helper.expectOutboundString("X1 OK appended\r\n")
        helper.writeOutbound(.tagged(.init(tag: otherTag, state: .bad(.init(text: "huh")))))
        helper.expectOutboundString("\(otherTag) BAD huh\r\n")

        #expect(throws: UnexpectedInputAfterStartTLS.self) {
            try helper.channel.writeInbound(helper.buffer(string: "S1 STARTTLS\r\n"))
        }
        #expect(!helper.channel.isActive)
    }

    @Test("a duplicate tag stays in flight until each command with it is answered")
    func duplicateTagsAreCounted() {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 NOOP\r\nS1 NOOP\r\n")
        helper.drainInbound()
        helper.writeOutbound(.tagged(.init(tag: "S1", state: .ok(.init(text: "done")))))
        helper.expectOutboundString("S1 OK done\r\n")

        #expect(throws: UnexpectedInputAfterStartTLS.self) {
            try helper.channel.writeInbound(helper.buffer(string: "S1 STARTTLS\r\n"))
        }
        #expect(!helper.channel.isActive)
    }

    @Test("a STARTTLS after answered commands is accepted")
    func startTLSAfterAnsweredCommands() {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 NOOP\r\nS1 NOOP\r\nX1 APPEND INBOX {1+}\r\nx\r\n")
        helper.drainInbound()
        for tag: Command.Tag in ["S1", "X1", "S1"] {
            helper.writeOutbound(.tagged(.init(tag: tag, state: .ok(.init(text: "done")))))
            helper.expectOutboundString("\(tag) OK done\r\n")
        }
        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectInbound(.tagged(.init(tag: "S1", command: .startTLS)))
        #expect(helper.channel.isActive)
    }

    /// The refused `STARTTLS` is not in flight: counted, its tag would reject the retry.
    @Test("STARTTLS, NO, then STARTTLS again is accepted", arguments: ["S1", "S2"] as [Command.Tag])
    func startTLSRetriedAfterRefusal(retryTag: Command.Tag) {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectInbound(.tagged(.init(tag: "S1", command: .startTLS)))
        helper.writeOutbound(.tagged(.init(tag: "S1", state: .no(.init(text: "later")))))
        helper.expectOutboundString("S1 NO later\r\n")

        helper.writeInbound("\(retryTag) STARTTLS\r\n")
        helper.expectInbound(.tagged(.init(tag: retryTag, command: .startTLS)))
        helper.writeOutbound(.tagged(.init(tag: retryTag, state: .ok(.init(text: "go")))))
        helper.expectOutboundString("\(retryTag) OK go\r\n")
        helper.channel.pipeline.fireUserInboundEventTriggered(Self.handshakeCompleted)
        helper.writeInbound("A2 NOOP\r\n")
        helper.expectInbound(.tagged(.init(tag: "A2", command: .noop)))
        #expect(helper.channel.isActive)
    }

    @Test("a STARTTLS ended by LF alone is accepted")
    func startTLSEndedByLineFeed() {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\n")
        helper.expectInbound(.tagged(.init(tag: "S1", command: .startTLS)))
        helper.expectOutboundBufferEmpty()
        #expect(helper.channel.isActive)
    }

    @Test("input is accepted once the TLS handshake completes")
    func inputAfterHandshake() {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectInbound(.tagged(.init(tag: "S1", command: .startTLS)))
        helper.writeOutbound(.tagged(.init(tag: "S1", state: .ok(.init(text: "go")))))
        helper.expectOutboundString("S1 OK go\r\n")
        helper.channel.pipeline.fireUserInboundEventTriggered(Self.handshakeCompleted)

        // Stands in for the first bytes read through the TLS layer.
        helper.writeInbound("A2 NOOP\r\n")
        helper.expectInbound(.tagged(.init(tag: "A2", command: .noop)))
        #expect(helper.channel.isActive)
    }

    @Test("a TLS handshake before the STARTTLS OK does not end the wait")
    func handshakeBeforeStartTLSResponse() {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectInbound(.tagged(.init(tag: "S1", command: .startTLS)))
        helper.channel.pipeline.fireUserInboundEventTriggered(Self.handshakeCompleted)

        #expect(throws: UnexpectedInputAfterStartTLS.self) {
            try helper.channel.writeInbound(helper.buffer(string: "A2 NOOP\r\n"))
        }
    }

    static let refusals: [(response: TaggedResponse.State, encoded: String)] = [
        (.no(.init(text: "no")), "S1 NO no\r\n"),
        (.bad(.init(text: "bad")), "S1 BAD bad\r\n"),
    ]

    @Test("input is accepted in plaintext once STARTTLS is refused", arguments: refusals)
    func inputAfterStartTLSRefused(refusal: (response: TaggedResponse.State, encoded: String)) {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectInbound(.tagged(.init(tag: "S1", command: .startTLS)))
        helper.writeOutbound(.tagged(.init(tag: "S1", state: refusal.response)))
        helper.expectOutboundString(refusal.encoded)

        helper.writeInbound("A2 NOOP\r\n")
        helper.expectInbound(.tagged(.init(tag: "A2", command: .noop)))
        #expect(helper.channel.isActive)
    }

    @Test("a response for another tag does not end the STARTTLS wait")
    func otherTagDoesNotEndStartTLSWait() {
        let helper = Helper()
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectInbound(.tagged(.init(tag: "S1", command: .startTLS)))
        helper.writeOutbound(.tagged(.init(tag: "X9", state: .ok(.init(text: "other")))))
        helper.expectOutboundString("X9 OK other\r\n")

        #expect(throws: UnexpectedInputAfterStartTLS.self) {
            try helper.channel.writeInbound(helper.buffer(string: "A2 NOOP\r\n"))
        }
    }

    @Test("an application that responds from inside the STARTTLS callback gets input once TLS is up")
    func respondingInsideStartTLSCallback() {
        let application = Application(startTLSResponse: .synchronousOK)
        let helper = Helper(application: application)
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectOutboundString("S1 OK go\r\n")
        helper.channel.pipeline.fireUserInboundEventTriggered(Self.handshakeCompleted)
        helper.writeInbound("A2 NOOP\r\n")

        #expect(
            application.commands == [
                .tagged(.init(tag: "S1", command: .startTLS)), .tagged(.init(tag: "A2", command: .noop)),
            ]
        )
        #expect(application.errors.isEmpty)
        #expect(application.handshakesCompleted == 1, "user events are passed on")
        #expect(helper.channel.isActive)
    }

    @Test("a STARTTLS after a command answered from inside its callback is accepted")
    func startTLSAfterSynchronouslyAnsweredCommand() {
        let application = Application(answering: ["A1": .ok(.init(text: "done"))])
        let helper = Helper(application: application)
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("A1 NOOP\r\n")
        helper.expectOutboundString("A1 OK done\r\n")
        helper.writeInbound("S1 STARTTLS\r\n")

        #expect(
            application.commands == [
                .tagged(.init(tag: "A1", command: .noop)), .tagged(.init(tag: "S1", command: .startTLS)),
            ]
        )
        #expect(application.errors.isEmpty)
        #expect(helper.channel.isActive)
    }

    /// The `+` for `A1`'s literal is written on the next `read()`: after `S1 OK`, it would go out through TLS.
    @Test("a STARTTLS while a continuation request is pending closes the connection")
    func startTLSWhileContinuationRequestPending() {
        let application = Application(answering: ["A1": .no(.init(text: "no"))])
        let helper = Helper(application: application)
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("A1 LOGIN {1}\r\nx y\r\nS1 STARTTLS\r\n")

        #expect(application.commands == [.tagged(.init(tag: "A1", command: .login(username: "x", password: "y")))])
        #expect(application.errors.count == 1)
        #expect(application.errors.first is UnexpectedInputAfterStartTLS)
        helper.expectOutboundString("A1 NO no\r\n")
        helper.expectOutboundString(Self.startTLSNotAloneBye)
        #expect(!helper.channel.isActive)
    }

    /// Not from a `FrameDecoder`. Left in the decoder, the partial command would be completed by the first
    /// bytes read through TLS, e.g. `A0 RENAME "foo" "C1 LOGIN alice hunter2"`.
    @Test(
        "a partial command behind STARTTLS in the same frame closes the connection",
        arguments: ["A0 RENAME foo {22+}\r\n", "A2 NO"]
    )
    func partialCommandBehindStartTLSInSameFrame(partial: String) {
        Self.expectStartTLSNotAlone(inFrame: "S1 STARTTLS\r\n" + partial)
    }

    /// Not from a `FrameDecoder`. A parse error behind `STARTTLS` is input behind it all the same: the
    /// rejection drops it unparsed, so it causes no second error.
    @Test(
        "unparsable input behind STARTTLS in the same frame closes the connection with one error",
        arguments: [")))garbage\r\n", "A2 NOOP\r\n)))garbage\r\n"]
    )
    func unparsableInputBehindStartTLSInSameFrame(input: String) {
        Self.expectStartTLSNotAlone(inFrame: "S1 STARTTLS\r\n" + input)
    }

    // MARK: Writes during STARTTLS

    /// Mirrors the client: until TLS is up, anything written goes out in plaintext after the `OK`.
    @Test("a response written after the STARTTLS OK before the handshake fails")
    func responseBeforeHandshakeFails() {
        let application = Application(startTLSResponse: .synchronousOK)
        let helper = Helper(application: application)
        helper.connect()
        defer { _ = try? helper.channel.finish() }
        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectOutboundString("S1 OK go\r\n")

        let write = helper.channel.writeAndFlush(Response.untagged(.mailboxData(.exists(3))))
        #expect(throws: ResponseDuringStartTLS.self) { try write.expectCompleted() }
        #expect(application.errors.isEmpty, "the promise only")
        helper.expectOutboundBufferEmpty()

        helper.channel.pipeline.fireUserInboundEventTriggered(Self.handshakeCompleted)
        helper.writeOutbound(.untagged(.mailboxData(.exists(3))))
        helper.expectOutboundString("* 3 EXISTS\r\n")
    }

    /// The close may not have taken effect, e.g. behind a TLS handler; nothing more goes out.
    @Test("a response written after a STARTTLS rejection fails")
    func responseAfterRejectionFails() throws {
        let application = Application(startTLSResponse: .synchronousOK)
        let helper = Helper(application: application)
        let close = CloseRecorder()
        try helper.channel.pipeline.syncOperations.addHandler(close, position: .first)
        helper.connect()
        defer { _ = try? helper.channel.finish() }
        helper.writeInbound("S1 STARTTLS\r\nA2 NOOP\r\n")
        helper.expectOutboundString("S1 OK go\r\n")
        helper.expectOutboundString(Self.inputAfterStartTLSBye)
        #expect(close.closes == 1)

        let write = helper.channel.writeAndFlush(Response.untagged(.mailboxData(.exists(3))))
        #expect(throws: ChannelError.ioOnClosedChannel) { try write.expectCompleted() }
        #expect(application.errors.count == 1, "the rejection only")
        helper.expectOutboundBufferEmpty()
    }

    /// Stands in for `NIOSSLError.handshakeFailed`, which `NIOSSLHandler` fires into `errorCaught` before it
    /// closes.
    struct HandshakeFailed: Error {}

    /// Reported from `errorCaught`, the failed `BYE` would be reported again, without bound.
    @Test("an application writing BYE on an error during the TLS handshake does not recurse")
    func byeOnHandshakeFailureDoesNotRecurse() {
        let application = Application(startTLSResponse: .synchronousOK, onError: .byeAndClose)
        let helper = Helper(application: application)
        helper.connect()
        defer { _ = try? helper.channel.finish() }
        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectOutboundString("S1 OK go\r\n")

        helper.channel.pipeline.fireErrorCaught(HandshakeFailed())
        #expect(application.deepestErrorNesting == 1)
        #expect(application.errors.count == 1)
        #expect(application.errors.first is HandshakeFailed)
        helper.expectOutboundBufferEmpty()
    }

    @Test("an application writing BYE on an error is not called for a write during the TLS handshake")
    func byeOnWriteDuringHandshakeDoesNotRecurse() {
        let application = Application(startTLSResponse: .synchronousOK, onError: .byeAndClose)
        let helper = Helper(application: application)
        helper.connect()
        defer { _ = try? helper.channel.finish() }
        helper.writeInbound("S1 STARTTLS\r\n")
        helper.expectOutboundString("S1 OK go\r\n")

        let write = helper.channel.writeAndFlush(Response.untagged(.mailboxData(.exists(3))))
        #expect(throws: ResponseDuringStartTLS.self) { try write.expectCompleted() }
        #expect(application.deepestErrorNesting == 0)
        #expect(application.errors.isEmpty)
        helper.expectOutboundBufferEmpty()
    }

    @Test("an application writing BYE on a STARTTLS rejection does not recurse")
    func byeOnRejectionDoesNotRecurse() {
        let application = Application(startTLSResponse: .synchronousOK, onError: .byeAndClose)
        let helper = Helper(application: application)
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("S1 STARTTLS\r\nA2 NOOP\r\n")
        #expect(application.deepestErrorNesting == 1)
        #expect(application.errors.count == 1)
        #expect(application.errors.first is UnexpectedInputAfterStartTLS)
        helper.expectOutboundString("S1 OK go\r\n")
        helper.expectOutboundString(Self.inputAfterStartTLSBye)
        helper.expectOutboundBufferEmpty()
    }

    /// The `+` for `A1`'s literal, pending on the next `read()`, would follow the `BYE`.
    @Test("no continuation request is written after a STARTTLS rejection")
    func noContinuationRequestAfterRejection() throws {
        let application = Application(answering: ["A1": .no(.init(text: "no"))])
        let helper = Helper(application: application)
        let close = CloseRecorder()
        try helper.channel.pipeline.syncOperations.addHandler(close, position: .first)
        helper.connect()
        defer { _ = try? helper.channel.finish() }

        helper.writeInbound("A1 LOGIN {1}\r\nx y\r\nS1 STARTTLS\r\n")
        helper.expectOutboundString("A1 NO no\r\n")
        helper.expectOutboundString(Self.startTLSNotAloneBye)
        #expect(close.closes == 1)

        helper.channel.read()
        helper.expectOutboundBufferEmpty()
    }

    /// Consistent with the client: an empty read carries no plaintext. Not from a `FrameDecoder`.
    @Test("an empty frame before the handshake is ignored")
    func emptyFrameBeforeHandshakeIsIgnored() {
        let application = Application(startTLSResponse: .synchronousOK)
        let channel = EmbeddedChannel(handlers: [IMAPServerHandler(), application])
        defer { _ = try? channel.finish() }

        #expect(throws: Never.self) {
            try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
            try channel.writeInbound(FramingResult.complete(ByteBuffer(string: "S1 STARTTLS\r\n")))
            try channel.writeInbound(FramingResult.complete(ByteBuffer()))
            try channel.writeInbound(FramingResult.insideLiteral(ByteBuffer(), remainingBytes: 1))
        }
        #expect(application.errors.isEmpty)
        #expect(channel.isActive)
    }
}

/// Counts closes, and swallows them: stands in for a close that hasn't taken effect yet.
private final class CloseRecorder: ChannelOutboundHandler {
    typealias OutboundIn = Any

    private(set) var closes = 0

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        self.closes += 1
        promise?.succeed()
    }
}

// MARK: - Helper

extension IMAPServerHandlerTests {
    struct Helper {
        var channel: EmbeddedChannel
        var handler: IMAPServerHandler
    }
}

extension IMAPServerHandlerTests {
    /// Stands in for the application: records what reaches it, and may answer commands from inside
    /// `channelRead`.
    final class Application: ChannelInboundHandler {
        typealias InboundIn = CommandStreamPart

        enum StartTLSResponse {
            case none
            case synchronousOK
        }

        /// What the application does with an error, besides recording it.
        enum OnError {
            case record
            /// Writes `* BYE` and closes, as servers commonly do.
            case byeAndClose
        }

        /// How deeply `errorCaught` may nest before `.byeAndClose` stops writing: a recursion fails the
        /// test rather than overflowing the stack.
        static let maximumErrorNesting = 3

        let startTLSResponse: StartTLSResponse
        let onError: OnError
        /// Responses written from inside `channelRead`, by tag, for commands other than `STARTTLS`.
        let answers: [Command.Tag: TaggedResponse.State]
        var commands: [CommandStreamPart] = []
        var errors: [any Error] = []
        var handshakesCompleted = 0
        private var errorNesting = 0
        private(set) var deepestErrorNesting = 0

        init(
            startTLSResponse: StartTLSResponse = .none,
            onError: OnError = .record,
            answering answers: [Command.Tag: TaggedResponse.State] = [:]
        ) {
            self.startTLSResponse = startTLSResponse
            self.onError = onError
            self.answers = answers
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let command = self.unwrapInboundIn(data)
            self.commands.append(command)
            guard case .tagged(let tagged) = command else { return }
            guard let state = self.answer(to: tagged) else { return }
            context.writeAndFlush(NIOAny(Response.tagged(.init(tag: tagged.tag, state: state))), promise: nil)
        }

        private func answer(to command: TaggedCommand) -> TaggedResponse.State? {
            guard command.command == .startTLS else { return self.answers[command.tag] }
            guard case .synchronousOK = self.startTLSResponse else { return nil }
            return .ok(.init(text: "go"))
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            self.errors.append(error)
            guard case .byeAndClose = self.onError else { return }
            self.errorNesting += 1
            defer { self.errorNesting -= 1 }
            self.deepestErrorNesting = max(self.deepestErrorNesting, self.errorNesting)
            guard self.errorNesting <= Self.maximumErrorNesting else { return }
            context.writeAndFlush(NIOAny(Response.fatal(.init(text: "bye"))), promise: nil)
            context.close(promise: nil)
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            guard case .handshakeCompleted? = event as? TLSUserEvent else { return }
            self.handshakesCompleted += 1
        }
    }
}

extension IMAPServerHandlerTests.Helper {
    init() {
        let handler = IMAPServerHandler()
        self.channel = EmbeddedChannel(handlers: [ByteToMessageHandler(FrameDecoder()), handler])
        self.handler = handler
    }

    /// The same pipeline, ending in `application`, which consumes commands and errors.
    init(application: IMAPServerHandlerTests.Application) {
        let handler = IMAPServerHandler()
        self.channel = EmbeddedChannel(handlers: [ByteToMessageHandler(FrameDecoder()), handler, application])
        self.handler = handler
    }

    /// Reads and discards every command that has reached the end of the pipeline.
    func drainInbound() {
        while (try? self.channel.readInbound(as: CommandStreamPart.self)) != nil {}
    }

    func expectInbound(_ command: CommandStreamPart, sourceLocation: SourceLocation = #_sourceLocation) {
        var maybeRead: CommandStreamPart?
        #expect(throws: Never.self, sourceLocation: sourceLocation) {
            maybeRead = try self.channel.readInbound()
        }
        guard let read = maybeRead else {
            Issue.record("Inbound buffer empty", sourceLocation: sourceLocation)
            return
        }
        #expect(command == read, sourceLocation: sourceLocation)
    }

    /// Makes the channel active, so that `isActive` shows whether the handler closed it.
    func connect() {
        #expect(throws: Never.self) {
            try self.channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        }
    }

    func expectNoInbound(sourceLocation: SourceLocation = #_sourceLocation) {
        var read: CommandStreamPart?
        #expect(throws: Never.self, sourceLocation: sourceLocation) {
            read = try self.channel.readInbound()
        }
        #expect(read == nil, "unexpected inbound \(String(describing: read))", sourceLocation: sourceLocation)
    }

    func expectOutboundBuffer(_ buffer: ByteBuffer, sourceLocation: SourceLocation = #_sourceLocation) {
        var maybeRead: ByteBuffer?
        #expect(throws: Never.self, sourceLocation: sourceLocation) {
            maybeRead = try self.channel.readOutbound()
        }
        guard let read = maybeRead else {
            Issue.record("Outbound buffer empty", sourceLocation: sourceLocation)
            return
        }
        #expect(buffer == read, "\(String(buffer: buffer)) != \(String(buffer: read))", sourceLocation: sourceLocation)
    }

    func expectOutboundBufferEmpty(sourceLocation: SourceLocation = #_sourceLocation) {
        var maybeRead: ByteBuffer?
        #expect(throws: Never.self, sourceLocation: sourceLocation) {
            maybeRead = try self.channel.readOutbound()
        }
        #expect(maybeRead.map { String(buffer: $0) } == nil, sourceLocation: sourceLocation)
    }

    func expectOutboundString(_ string: String, sourceLocation: SourceLocation = #_sourceLocation) {
        var buffer = self.channel.allocator.buffer(capacity: string.utf8.count)
        buffer.writeString(string)
        self.expectOutboundBuffer(buffer, sourceLocation: sourceLocation)
    }

    func writeInbound(_ string: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(throws: Never.self, sourceLocation: sourceLocation) {
            try self.channel.writeInbound(self.buffer(string: string))
        }
    }

    @discardableResult
    func writeOutbound(
        _ response: Response,
        wait: Bool = true,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> EventLoopFuture<Void> {
        let result = self.channel.writeAndFlush(response)
        if wait {
            #expect(throws: Never.self, sourceLocation: sourceLocation) {
                try result.wait()
            }
        }
        return result
    }

    func buffer(string: String) -> ByteBuffer {
        var buffer = self.channel.allocator.buffer(capacity: string.utf8.count)
        buffer.writeString(string)
        return buffer
    }
}
