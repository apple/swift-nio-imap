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

@testable import IMAPCommands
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
    /// Short, so a stalled command surfaces quickly.
    static let gracePeriod: TimeAmount = .milliseconds(200)

    static func configuration(port: UInt16) -> IMAPConnection.Configuration {
        var configuration = IMAPConnection.Configuration.loopback(port: port)
        configuration.byeGracePeriod = gracePeriod
        return configuration
    }

    /// `LOGOUT` gets `BYE` and then its tagged `OK`. Both reach the handler, in that order. Later
    /// commands fail with `serverSentBye` without being written.
    @Test(.timeLimit(.minutes(3)))
    static func logoutSeesByeThenOKAndLaterCommandsFail() async throws {
        let (server, transcript) = try await LoopbackServer.scripted { line in
            switch tagAndCommand(line) {
            case (let tag?, "LOGOUT"): ["* BYE logging out", "\(tag) OK LOGOUT completed"]
            case (let tag?, "NOOP"): ["\(tag) OK NOOP completed"]
            default: []
            }
        }
        defer { server.shutdown() }
        let port = server.port

        let seen = LockedBox<[Response]>([])
        let laterError = LockedBox<IMAPConnection.Error?>(nil)
        let failure = LockedBox<String?>(nil)
        let finished = await finishesWithoutStalling {
            do {
                try await IMAPConnection.withConnection(configuration: configuration(port: port)) { _, connection in
                    let tagged = try await connection.send(.logout) { _, responses in
                        try await responses.forEach { response in
                            seen.withLock { $0.append(response) }
                        }
                    }
                    #expect(tagged.state == .ok(.init(text: "LOGOUT completed")))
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
        let port = server.port

        let error = LockedBox<(any Error)?>(nil)
        let finished = await finishesWithoutStalling {
            do {
                try await IMAPConnection.withConnection(configuration: configuration(port: port)) { _, connection in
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

    /// `BYE` arrives after a command completed, with nothing pending. The next command fails with
    /// `serverSentBye`, whether it is sent before or after the client reads the `BYE`.
    @Test(.timeLimit(.minutes(3)))
    static func commandAfterUnsolicitedByeFails() async throws {
        let (server, _) = try await LoopbackServer.scripted { line in
            switch tagAndCommand(line) {
            // Only the first NOOP is answered.
            case ("A1", "NOOP"): ["A1 OK NOOP completed", "* BYE going away"]
            default: []
            }
        }
        defer { server.shutdown() }
        let port = server.port

        let error = LockedBox<(any Error)?>(nil)
        let finished = await finishesWithoutStalling {
            do {
                try await IMAPConnection.withConnection(configuration: configuration(port: port)) { _, connection in
                    let first = try await connection.send(.noop) { _, responses in
                        try await responses.waitForCompletion()
                    }
                    #expect(first.state == .ok(.init(text: "NOOP completed")))
                    try await connection.send(.noop) { _, responses in
                        _ = try await responses.waitForCompletion()
                    }
                }
            } catch let e {
                error.withLock { $0 = e }
            }
        }

        #expect(finished, "The second command stalled.")
        guard case .serverSentBye? = error.withLock({ $0 }) as? IMAPConnection.Error else {
            Issue.record("Expected serverSentBye, got \(String(describing: error.withLock { $0 }))")
            return
        }
    }

    /// `BYE` during `IDLE`. The handler returns on `BYE`; `DONE` can't be sent, so `sendIdle(_:)`
    /// throws `serverSentBye` instead of reporting success.
    @Test(.timeLimit(.minutes(3)))
    static func idleDoneAfterByeThrows() async throws {
        let (server, _) = try await LoopbackServer.scripted { line in
            switch tagAndCommand(line) {
            case (_?, "IDLE"): ["+ idling", "* BYE idle for too long"]
            default: []
            }
        }
        defer { server.shutdown() }
        let port = server.port

        let error = LockedBox<(any Error)?>(nil)
        let finished = await finishesWithoutStalling {
            do {
                try await IMAPConnection.withConnection(configuration: configuration(port: port)) { _, connection in
                    try await connection.sendIdle { _, responses in
                        for try await response in responses {
                            if case .untagged(.conditionalState(.bye)) = response { return }
                        }
                    }
                }
            } catch let e {
                error.withLock { $0 = e }
            }
        }

        #expect(finished, "sendIdle stalled.")
        guard case .serverSentBye(let text)? = error.withLock({ $0 }) as? IMAPConnection.Error else {
            Issue.record("Expected serverSentBye, got \(String(describing: error.withLock { $0 }))")
            return
        }
        #expect(text == .init(text: "idle for too long"))
    }
}
