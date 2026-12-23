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

import IMAPCommands
import NIO
import NIOIMAP
import Testing

/// `IMAPConnection` against a server that sends `BYE` and keeps the socket open.
///
/// After `BYE`, `IMAPClientHandler` drops writes, so anything awaiting a tagged response would
/// hang unless the connection ends the session itself.
///
/// - Important: These open real sockets, so they cannot run in a sandboxed
///   environment. Run them manually.
@Suite("IMAPConnection BYE")
enum IMAPConnectionByeTests {
    /// Short, so a command that never completes surfaces quickly.
    static let shortGracePeriod: Duration = .milliseconds(200)
    /// Far beyond `finishesWithoutStalling`'s budget: a test passes only if the connection
    /// closes without waiting for the grace period.
    static let longGracePeriod: Duration = .seconds(300)

    static func configuration(port: UInt16, gracePeriod: Duration) -> IMAPConnection.Configuration {
        IMAPConnection.Configuration(
            hostname: "127.0.0.1",
            port: port,
            tls: .disabled,
            logging: .noLogging,
            byeGracePeriod: gracePeriod
        )
    }

    /// `LOGOUT` gets `BYE` and then its tagged `OK`. Both reach the handler, in that order. The
    /// connection then closes at once, and later commands fail with `serverSentBye` without being
    /// written.
    @Test(.timeLimit(.minutes(3)))
    static func logoutSeesByeThenOKAndLaterCommandsFail() async throws {
        let clientDidClose = LockedBox(false)
        let (server, transcript) = try await LoopbackServer.scripted(clientDidClose: clientDidClose) { line in
            switch tagAndCommand(line) {
            case (let tag?, "LOGOUT"): ["* BYE logging out", "\(tag) OK LOGOUT completed"]
            case (let tag?, "NOOP"): ["\(tag) OK NOOP completed"]
            default: []
            }
        }
        defer { server.shutdown() }
        let configuration = configuration(port: server.port, gracePeriod: longGracePeriod)

        let seen = LockedBox<[Response]>([])
        let laterError = LockedBox<IMAPConnection.Error?>(nil)
        let failure = LockedBox<String?>(nil)
        let finished = await finishesWithoutStalling {
            do {
                try await IMAPConnection.withConnection(configuration: configuration) { _, connection in
                    let tagged = try await connection.send(.logout) { _, responses in
                        try await responses.forEach { response in
                            seen.withLock { $0.append(response) }
                        }
                    }
                    #expect(tagged.state == .ok(.init(text: "LOGOUT completed")))
                    await waitUntil { clientDidClose.withLock { $0 } }
                    do {
                        try await connection.send(.noop) { _, responses in
                            _ = try await responses.waitForCompletion()
                        }
                    } catch let error as IMAPConnection.Error {
                        laterError.withLock { $0 = error }
                    }
                }
            } catch {
                failure.withLock { $0 = "\(error)" }
            }
        }

        #expect(finished, "withConnection stalled.")
        #expect(failure.withLock { $0 } == nil)
        let responses = seen.withLock { $0 }
        #expect(responses.count == 2)
        #expect(responses.first == .untagged(.conditionalState(.bye(.init(text: "logging out")))))
        guard case .serverSentBye(let text)? = laterError.withLock({ $0 }) else {
            Issue.record("Expected serverSentBye, got \(String(describing: laterError.withLock { $0 }))")
            return
        }
        #expect(text == .init(text: "logging out"))
        #expect(!transcript.withLock { $0 }.contains { $0.hasSuffix(" NOOP") }, "NOOP must not be written.")
    }

    /// An unsolicited `BYE` while a command is pending. The server never answers the command,
    /// so it fails with `serverSentBye` once the grace period ends.
    @Test(.timeLimit(.minutes(3)))
    static func pendingCommandFailsAfterUnsolicitedBye() async throws {
        let (server, _) = try await LoopbackServer.scripted { line in
            switch tagAndCommand(line) {
            case (_?, "NOOP"): ["* BYE shutting down"]
            default: []
            }
        }
        defer { server.shutdown() }
        let configuration = configuration(port: server.port, gracePeriod: shortGracePeriod)

        let error = LockedBox<(any Error)?>(nil)
        let finished = await finishesWithoutStalling {
            do {
                try await IMAPConnection.withConnection(configuration: configuration) { _, connection in
                    try await connection.send(.noop) { _, responses in
                        _ = try await responses.waitForCompletion()
                    }
                }
            } catch let e {
                error.withLock { $0 = e }
            }
        }

        #expect(finished, "The pending command stalled.")
        guard case .serverSentBye(let text)? = error.withLock({ $0 }) as? IMAPConnection.Error else {
            Issue.record("Expected serverSentBye, got \(String(describing: error.withLock { $0 }))")
            return
        }
        #expect(text == .init(text: "shutting down"))
    }

    /// The server sends `BYE` and closes the socket while a command is pending. The command fails
    /// with `serverSentBye`, not `connectionClosed`: `BYE` is why the session ended.
    @Test(.timeLimit(.minutes(3)))
    static func serverClosingAfterByeReportsBye() async throws {
        let (server, _) = try await LoopbackServer.scripted { line in
            switch tagAndCommand(line) {
            case (_?, "NOOP"): ["* BYE shutting down", LoopbackServer.closeConnection]
            default: []
            }
        }
        defer { server.shutdown() }
        let configuration = configuration(port: server.port, gracePeriod: longGracePeriod)

        let error = LockedBox<(any Error)?>(nil)
        let finished = await finishesWithoutStalling {
            do {
                try await IMAPConnection.withConnection(configuration: configuration) { _, connection in
                    try await connection.send(.noop) { _, responses in
                        _ = try await responses.waitForCompletion()
                    }
                }
            } catch let e {
                error.withLock { $0 = e }
            }
        }

        #expect(finished, "The pending command stalled.")
        guard case .serverSentBye? = error.withLock({ $0 }) as? IMAPConnection.Error else {
            Issue.record("Expected serverSentBye, got \(String(describing: error.withLock { $0 }))")
            return
        }
    }

    /// `BYE` arrives after a command completed, with nothing pending. The connection closes at
    /// once, and the next command fails with `serverSentBye`.
    @Test(.timeLimit(.minutes(3)))
    static func unsolicitedByeWithNothingPendingClosesAndLaterCommandsFail() async throws {
        let clientDidClose = LockedBox(false)
        let (server, transcript) = try await LoopbackServer.scripted(clientDidClose: clientDidClose) { line in
            switch tagAndCommand(line) {
            case (let tag?, "NOOP"): ["\(tag) OK NOOP completed", "* BYE going away"]
            default: []
            }
        }
        defer { server.shutdown() }
        let configuration = configuration(port: server.port, gracePeriod: longGracePeriod)

        let error = LockedBox<(any Error)?>(nil)
        let finished = await finishesWithoutStalling {
            do {
                try await IMAPConnection.withConnection(configuration: configuration) { _, connection in
                    let first = try await connection.send(.noop) { _, responses in
                        try await responses.waitForCompletion()
                    }
                    #expect(first.state == .ok(.init(text: "NOOP completed")))
                    await waitUntil { clientDidClose.withLock { $0 } }
                    try await connection.send(.noop) { _, responses in
                        _ = try await responses.waitForCompletion()
                    }
                }
            } catch let e {
                error.withLock { $0 = e }
            }
        }

        #expect(finished, "The connection did not close after BYE.")
        guard case .serverSentBye? = error.withLock({ $0 }) as? IMAPConnection.Error else {
            Issue.record("Expected serverSentBye, got \(String(describing: error.withLock { $0 }))")
            return
        }
        #expect(transcript.withLock { $0 }.filter { $0.hasSuffix(" NOOP") }.count == 1)
    }

    /// A server may greet with `BYE` and keep the socket open. The body still gets the greeting;
    /// the connection closes and commands fail with `serverSentBye`.
    @Test(.timeLimit(.minutes(3)))
    static func byeGreetingEndsSession() async throws {
        let clientDidClose = LockedBox(false)
        let (server, transcript) = try await LoopbackServer.scripted(
            greeting: "* BYE too many connections",
            clientDidClose: clientDidClose
        ) { _ in [] }
        defer { server.shutdown() }
        let configuration = configuration(port: server.port, gracePeriod: longGracePeriod)

        let greeting = LockedBox<IMAPConnection.Greeting?>(nil)
        let error = LockedBox<(any Error)?>(nil)
        let finished = await finishesWithoutStalling {
            do {
                try await IMAPConnection.withConnection(configuration: configuration) { g, connection in
                    greeting.withLock { $0 = g }
                    await waitUntil { clientDidClose.withLock { $0 } }
                    try await connection.send(.noop) { _, responses in
                        _ = try await responses.waitForCompletion()
                    }
                }
            } catch let e {
                error.withLock { $0 = e }
            }
        }

        #expect(finished, "The connection did not close after a BYE greeting.")
        #expect(greeting.withLock { $0 }?.status == .bye(.init(text: "too many connections")))
        guard case .serverSentBye? = error.withLock({ $0 }) as? IMAPConnection.Error else {
            Issue.record("Expected serverSentBye, got \(String(describing: error.withLock { $0 }))")
            return
        }
        #expect(transcript.withLock { $0 }.isEmpty, "Nothing must be written.")
    }

    /// `BYE` during `IDLE`. The handler returns on `BYE`; `DONE` can't be sent, so `sendIdle(_:)`
    /// throws `serverSentBye` instead of reporting success, and the connection closes at once.
    @Test(.timeLimit(.minutes(3)))
    static func idleDoneAfterByeThrows() async throws {
        let clientDidClose = LockedBox(false)
        let (server, _) = try await LoopbackServer.scripted(clientDidClose: clientDidClose) { line in
            switch tagAndCommand(line) {
            case (_?, "IDLE"): ["+ idling", "* BYE idle for too long"]
            default: []
            }
        }
        defer { server.shutdown() }
        let configuration = configuration(port: server.port, gracePeriod: longGracePeriod)

        let error = LockedBox<(any Error)?>(nil)
        let finished = await finishesWithoutStalling {
            try? await IMAPConnection.withConnection(configuration: configuration) { _, connection in
                do {
                    try await connection.sendIdle { _, responses in
                        for try await response in responses {
                            if case .untagged(.conditionalState(.bye)) = response { return }
                        }
                    }
                } catch let e {
                    error.withLock { $0 = e }
                }
                await waitUntil { clientDidClose.withLock { $0 } }
            }
        }

        #expect(finished, "sendIdle stalled, or the connection did not close.")
        guard case .serverSentBye(let text)? = error.withLock({ $0 }) as? IMAPConnection.Error else {
            Issue.record("Expected serverSentBye, got \(String(describing: error.withLock { $0 }))")
            return
        }
        #expect(text == .init(text: "idle for too long"))
    }

    /// `BYE` while an `APPEND` literal awaits `+`. The rest of the literal can't be written, so
    /// `append` throws `serverSentBye`, and the connection closes at once instead of waiting for
    /// the grace period.
    @Test(.timeLimit(.minutes(3)))
    static func appendInterruptedByByeThrowsAndCloses() async throws {
        let clientDidClose = LockedBox(false)
        let (server, _) = try await LoopbackServer.scripted(clientDidClose: clientDidClose) { line in
            switch tagAndCommand(line) {
            case (_?, let command) where command.hasPrefix("APPEND"): ["* BYE shutting down"]
            default: []
            }
        }
        defer { server.shutdown() }
        let configuration = configuration(port: server.port, gracePeriod: longGracePeriod)

        let error = LockedBox<(any Error)?>(nil)
        let finished = await finishesWithoutStalling {
            try? await IMAPConnection.withConnection(configuration: configuration) { _, connection in
                do {
                    try await connection.append(to: MailboxName(Array("INBOX".utf8))) { _, responses, writer in
                        try await writer.write(
                            message: AppendMessage(options: AppendOptions(), data: AppendData(byteCount: 6))
                        ) { messageWriter in
                            try await messageWriter.write(messageBytes: ByteBuffer(string: "abc"))
                            for try await response in responses {
                                if case .untagged(.conditionalState(.bye)) = response { break }
                            }
                            try await messageWriter.write(messageBytes: ByteBuffer(string: "def"))
                        }
                    }
                } catch let e {
                    error.withLock { $0 = e }
                }
                await waitUntil { clientDidClose.withLock { $0 } }
            }
        }

        #expect(finished, "append stalled, or the connection did not close.")
        guard case .serverSentBye? = error.withLock({ $0 }) as? IMAPConnection.Error else {
            Issue.record("Expected serverSentBye, got \(String(describing: error.withLock { $0 }))")
            return
        }
    }
}
