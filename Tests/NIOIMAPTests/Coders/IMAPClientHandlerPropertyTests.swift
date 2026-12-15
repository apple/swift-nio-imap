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

import Foundation
import NIO
@testable import NIOIMAP
@testable import NIOIMAPCore
import Testing

// Randomized handler-level property test for write-promise ownership (#858).
//
// Each seed drives `IMAPClientHandler` on an `EmbeddedChannel` with a deterministic sequence of writes,
// flushes and server input, then flushes and closes, and checks:
// - every write's future completed;
// - a fault closed the channel;
// - no tagged response is forwarded for a command not yet sent;
// - the outbound bytes, parsed with `CommandParser`, are the succeeded parts in write order — so a
//   succeeded part was written, and a rejected one never was;
// - nothing is flushed after a fault, a rejected write included (#858: a rejected write is a client
//   bug and fails the connection), not even a write handed on unflushed before it: the fault closes
//   the channel.
//
// The generator plays a mostly well-behaved server: it answers only what is on the wire. At most one
// sequence in ten carries a deliberate fault.
//
//   NIOIMAP_PROPERTY_SEEDS=<n>  run seeds 0..<n
//   NIOIMAP_PROPERTY_SEED=<s>   replay one seed
@Suite("IMAPClientHandler properties")
struct IMAPClientHandlerPropertyTests {
    private static let defaultSeedCount: UInt64 = 1_000
    private static let opsPerSequence = 30
    private static let faultPercentage: UInt64 = 10
    private static let printedFailureLimit = 3

    @Test(
        "random sequences complete every promise and write exactly the accepted parts",
        arguments: Downstream.allCases
    )
    func randomSequences(downstream: Downstream) {
        Self.check(downstream: downstream)
    }

    private static var seeds: [UInt64] {
        let environment = ProcessInfo.processInfo.environment
        if let seed = environment["NIOIMAP_PROPERTY_SEED"].flatMap(UInt64.init) {
            return [seed]
        }
        let count = environment["NIOIMAP_PROPERTY_SEEDS"].flatMap(UInt64.init) ?? Self.defaultSeedCount
        return Array(0..<count)
    }

    private static func check(downstream: Downstream) {
        var failingSeeds: [Invariant: [UInt64]] = [:]
        var states: Set<String> = []
        var printed = 0
        let seeds = Self.seeds
        for seed in seeds {
            let report = Run(seed: seed, downstream: downstream, opCount: Self.opsPerSequence).execute()
            states.formUnion(report.states)
            guard !report.violations.isEmpty else { continue }
            for invariant in Set(report.violations.map(\.invariant)) {
                failingSeeds[invariant, default: []].append(seed)
            }
            guard printed < Self.printedFailureLimit else { continue }
            printed += 1
            print(report.description(seed: seed, downstream: downstream))
        }
        print("[\(downstream)] \(seeds.count) seeds, states reached: \(states.sorted().joined(separator: ", "))")
        for invariant in Invariant.allCases {
            guard let failing = failingSeeds[invariant] else { continue }
            Issue.record(
                "\(invariant): \(failing.count)/\(seeds.count) seeds, e.g. \(failing.prefix(5).map(String.init))"
            )
        }
    }
}

// MARK: - Configuration

extension IMAPClientHandlerPropertyTests {
    /// What sits between the handler and the network.
    enum Downstream: CaseIterable, CustomStringConvertible {
        /// Records writes; the generator sends every `+`.
        case passive
        /// Also answers a literal header (`{n}\r\n`) with `+` synchronously from inside `write`, as in
        /// "protect against reentrancy".
        case reentrantContinuation

        var description: String {
            switch self {
            case .passive: "passive"
            case .reentrantContinuation: "reentrant"
            }
        }
    }

    enum Invariant: String, CaseIterable, CustomStringConvertible {
        case pendingAfterClose = "a future is pending after flush + close"
        case wireUnparseable = "outbound bytes don't parse"
        case succeededPartMissing = "a succeeded part is not on the wire"
        case rejectedPartOnWire = "a rejected part is on the wire"
        case unacceptedPartOnWire = "a part on the wire did not succeed"
        case bytesAfterFault = "bytes flushed after a connection fault"
        case openAfterFault = "the channel is open after a fault was fired"
        case unsentAnswered = "a response for an unsent command was forwarded"
        case harness = "the channel threw"

        var description: String { self.rawValue }
    }

    struct Violation {
        var invariant: Invariant
        var detail: String
    }

    /// A deterministic generator (SplitMix64), so a seed replays exactly.
    struct SplitMix64: RandomNumberGenerator {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func next() -> UInt64 {
            self.state &+= 0x9E37_79B9_7F4A_7C15
            var z = self.state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}

// MARK: - Pipeline

extension IMAPClientHandlerPropertyTests {
    /// Errors that reject a part: it never reaches the wire. Every error fired fails the connection.
    static func isRejection(_ error: any Error) -> Bool {
        error is InvalidCommandForState || error is DuplicateCommandTag || error is UnexpectedAppendCommand
            || error is InvalidClientState
    }

    /// At the head of the pipeline: a socket. Holds writes until flushed, then records them as on the
    /// wire; a close fails those still held, as NIO's sockets do and `EmbeddedChannel` doesn't.
    final class WireTap: ChannelDuplexHandler {
        typealias InboundIn = ByteBuffer
        typealias InboundOut = ByteBuffer
        typealias OutboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private static let continuation = "+ ok\r\n"
        private static let literalHeaderSuffix = "}\r\n"

        let downstream: Downstream
        /// Flushed bytes: what the server received.
        private(set) var bytes = ByteBuffer()
        private(set) var writes: [String] = []
        /// Every write the handler handed on, flushed or not.
        private(set) var handedOn: [String] = []
        private var unflushed: [(ByteBuffer, EventLoopPromise<Void>?)] = []

        init(downstream: Downstream) {
            self.downstream = downstream
        }

        func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
            let buffer = self.unwrapOutboundIn(data)
            self.handedOn.append(String(buffer: buffer))
            self.unflushed.append((buffer, promise))
            guard self.downstream == .reentrantContinuation, String(buffer: buffer).hasSuffix(Self.literalHeaderSuffix)
            else { return }
            context.fireChannelRead(self.wrapInboundOut(ByteBuffer(string: Self.continuation)))
        }

        func flush(context: ChannelHandlerContext) {
            let flushed = self.unflushed
            self.unflushed.removeAll()
            for (buffer, promise) in flushed {
                self.bytes.writeImmutableBuffer(buffer)
                self.writes.append(String(buffer: buffer))
                context.write(self.wrapOutboundOut(buffer), promise: promise)
            }
            context.flush()
        }

        func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
            let failed = self.unflushed
            self.unflushed.removeAll()
            for (_, promise) in failed {
                promise?.fail(ChannelError.ioOnClosedChannel)
            }
            context.close(mode: mode, promise: promise)
        }
    }

    /// At the tail: consumes responses, errors and events, so that none is lost to `EmbeddedChannel`
    /// keeping only the first error.
    final class Recorder: ChannelInboundHandler {
        typealias InboundIn = Response

        private let tap: WireTap
        private(set) var responses: [Response] = []
        private(set) var faults: [any Error] = []
        /// How many bytes had been written when the connection first failed.
        private(set) var bytesAtFault: Int?

        init(tap: WireTap) {
            self.tap = tap
        }

        /// Tagged responses forwarded for a command the handler never handed on.
        private(set) var unsentAnswered: [Response] = []

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let response = self.unwrapInboundIn(data)
            self.responses.append(response)
            if let tag = response.tag, !self.tap.handedOn.contains(where: { $0.hasPrefix("\(tag) ") }) {
                self.unsentAnswered.append(response)
            }
            if case .fatal = response {
                self.markFault()
            }
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            self.faults.append(error)
            self.markFault()
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {}

        private func markFault() {
            guard self.bytesAtFault == nil else { return }
            self.bytesAtFault = self.tap.bytes.readableBytes
        }
    }
}

// MARK: - Run

extension IMAPClientHandlerPropertyTests {
    enum FlushMode: CustomStringConvertible {
        case flush
        case noFlush

        var description: String {
            switch self {
            case .flush: "writeAndFlush"
            case .noFlush: "write"
            }
        }
    }

    enum Op: CustomStringConvertible {
        case write(CommandStreamPart, FlushMode)
        case flush
        case read(String)

        var description: String {
            switch self {
            case .write(let part, let mode):
                "\(mode) \(String(reflecting: CommandStreamPart.descriptionWithoutPII([part])))"
            case .flush:
                "flush"
            case .read(let string):
                "read \(String(reflecting: string))"
            }
        }
    }

    struct Written {
        var part: CommandStreamPart
        var future: EventLoopFuture<Void>
        var step: Int
    }

    struct Report {
        var ops: [String]
        var wire: [String]
        var violations: [Violation]
        var states: Set<String>

        func description(seed: UInt64, downstream: Downstream) -> String {
            var lines = ["=== seed \(seed) [\(downstream)]"]
            lines += self.violations.map { "  ✗ \($0.invariant): \($0.detail)" }
            lines += self.ops.enumerated().map { "  \($0.offset): \($0.element)" }
            lines.append("  wire: \(self.wire.map { String(reflecting: $0) }.joined(separator: " "))")
            return lines.joined(separator: "\n")
        }
    }

    /// One seeded sequence.
    final class Run {
        private let channel = EmbeddedChannel()
        private let handler = IMAPClientHandler()
        private let tap: WireTap
        private let recorder: Recorder
        private var generator: Generator
        private let opCount: Int
        private var written: [Written] = []
        private var ops: [Op] = []
        private var states: Set<String> = []
        private var violations: [Violation] = []

        init(seed: UInt64, downstream: Downstream, opCount: Int) {
            self.tap = WireTap(downstream: downstream)
            self.recorder = Recorder(tap: self.tap)
            self.generator = Generator(seed: seed, downstream: downstream, opCount: opCount)
            self.opCount = opCount
            try! self.channel.pipeline.syncOperations.addHandlers([self.tap, self.handler, self.recorder])
            // Connected, so that `isActive` tells whether the handler closed it.
            try! self.channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 0)).wait()
        }

        func execute() -> Report {
            for step in 0..<self.opCount {
                let op = self.generator.next(step: step, tap: self.tap)
                self.ops.append(op)
                self.perform(op, step: step)
                self.states.insert(self.stateName)
            }
            if !self.recorder.faults.isEmpty, self.channel.isActive {
                self.violations.append(Violation(invariant: .openAfterFault, detail: "\(self.recorder.faults)"))
            }
            self.channel.flush()
            if self.channel.isActive {
                self.harness { try self.channel.close().wait() }
            }
            self.checkInvariants()
            return Report(
                ops: self.annotatedOps,
                wire: self.tap.writes,
                violations: self.violations,
                states: self.states
            )
        }

        private func perform(_ op: Op, step: Int) {
            switch op {
            case .write(let part, let mode):
                let message = IMAPClientHandler.Message.part(part)
                let future =
                    switch mode {
                    case .flush: self.channel.writeAndFlush(message)
                    case .noFlush: self.channel.write(message)
                    }
                self.written.append(Written(part: part, future: future, step: step))
                self.generator.didWrite(part, future: future)
            case .flush:
                self.channel.flush()
            case .read(let string):
                self.harness { try self.channel.writeInbound(ByteBuffer(string: string)) }
            }
        }

        private func harness(_ body: () throws -> Void) {
            do {
                try body()
            } catch {
                self.violations.append(Violation(invariant: .harness, detail: "\(error)"))
            }
        }

        /// Each op, and for a write how its future ended.
        private var annotatedOps: [String] {
            var outcomes: [Int: String] = [:]
            for write in self.written {
                switch IMAPClientHandlerPropertyTests.outcome(of: write.future) {
                case .success: outcomes[write.step] = " → ok"
                case .failure(let error): outcomes[write.step] = " → \(type(of: error))"
                case nil: outcomes[write.step] = " → PENDING"
                }
            }
            return self.ops.enumerated().map { "\($0.element)\(outcomes[$0.offset] ?? "")" }
        }

        /// The state machine's state, by case name, e.g. `expectingLiteralContinuationRequest`.
        private var stateName: String {
            guard let state = Mirror(reflecting: self.handler).descendant("state", "state") else { return "?" }
            return String(String(describing: state).prefix { $0 != "(" })
        }

        private func checkInvariants() {
            let outcomes = self.written.map { IMAPClientHandlerPropertyTests.outcome(of: $0.future) }
            for (write, outcome) in zip(self.written, outcomes) where outcome == nil {
                self.violations.append(Violation(invariant: .pendingAfterClose, detail: "op \(write.step)"))
            }

            for response in self.recorder.unsentAnswered {
                self.violations.append(Violation(invariant: .unsentAnswered, detail: "\(response)"))
            }

            if let bytesAtFault = self.recorder.bytesAtFault, self.tap.bytes.readableBytes > bytesAtFault {
                let extra = self.tap.bytes.getString(
                    at: bytesAtFault,
                    length: self.tap.bytes.readableBytes - bytesAtFault
                )
                self.violations.append(
                    Violation(invariant: .bytesAfterFault, detail: String(reflecting: extra ?? ""))
                )
            }

            let onWire: [CommandStreamPart]
            do {
                onWire = try Self.parse(self.tap.bytes)
            } catch {
                self.violations.append(Violation(invariant: .wireUnparseable, detail: "\(error)"))
                return
            }
            self.align(onWire, outcomes: outcomes)
        }

        /// Matches the parts on the wire against the succeeded writes, in order. A succeeded DONE may be
        /// missing: one for a rejected IDLE succeeds without being written.
        private func align(_ onWire: [CommandStreamPart], outcomes: [Result<Void, any Error>?]) {
            var succeeded: [CommandStreamPart] = []
            var rejected: [CommandStreamPart] = []
            for (write, outcome) in zip(self.written, outcomes) {
                switch outcome {
                case .success:
                    succeeded.append(write.part)
                case .failure(let error) where IMAPClientHandlerPropertyTests.isRejection(error):
                    rejected.append(write.part)
                case .failure, nil:
                    break
                }
            }

            var wireIndex = 0
            func reportUnaccepted(_ part: CommandStreamPart) {
                let invariant: Invariant = rejected.contains(part) ? .rejectedPartOnWire : .unacceptedPartOnWire
                self.violations.append(Violation(invariant: invariant, detail: Self.describe(part)))
            }
            var missing: [(index: Int, part: CommandStreamPart)] = []
            var lastMatch = -1
            for (index, part) in succeeded.enumerated() {
                while wireIndex < onWire.count, onWire[wireIndex] != part, !succeeded.contains(onWire[wireIndex]) {
                    reportUnaccepted(onWire[wireIndex])
                    wireIndex += 1
                }
                if wireIndex < onWire.count, onWire[wireIndex] == part {
                    wireIndex += 1
                    lastMatch = index
                    continue
                }
                guard part != .idleDone else { continue }
                missing.append((index, part))
            }
            for part in onWire[wireIndex...] {
                reportUnaccepted(part)
            }
            for (index, part) in missing where index < lastMatch || !part.isParsedOnlyWithLaterBytes {
                self.violations.append(Violation(invariant: .succeededPartMissing, detail: Self.describe(part)))
            }
        }

        private static func describe(_ part: CommandStreamPart) -> String {
            String(reflecting: part)
        }

        /// The complete parts in `bytes`. A trailing incomplete one — a literal still waiting for `+` —
        /// is ignored.
        private static func parse(_ bytes: ByteBuffer) throws -> [CommandStreamPart] {
            // `CommandParser` may return a part without consuming bytes, but never more than two in a row.
            let maximumResultsWithoutProgress = 3
            var parser = CommandParser()
            var input = IMAPInputBuffer()
            input.append(bytes)
            var parts: [CommandStreamPart] = []
            var resultsWithoutProgress = 0
            while true {
                let before = input.count
                let parsed: SynchronizedCommand?
                do {
                    parsed = try parser.parseCommandStream(buffer: &input)
                } catch  where parts.last?.isIdleStart == true {
                    // After IDLE the parser expects DONE. A command instead means the server rejected the
                    // IDLE, which the parser can't know: start over at this command.
                    parser = CommandParser()
                    parsed = try parser.parseCommandStream(buffer: &input)
                }
                guard let result = parsed, let part = result.commandPart else {
                    return parts
                }
                parts.append(part)
                resultsWithoutProgress = input.count == before ? resultsWithoutProgress + 1 : 0
                guard resultsWithoutProgress < maximumResultsWithoutProgress else { return parts }
            }
        }

    }

    /// The outcome of a write, or `nil` while it is pending. `EmbeddedChannel` completes synchronously.
    static func outcome(of future: EventLoopFuture<Void>) -> Result<Void, any Error>? {
        let outcome = NIOLoopBoundBox<Result<Void, any Error>?>(nil, eventLoop: future.eventLoop)
        future.whenComplete { outcome.value = $0 }
        return outcome.value
    }
}

// MARK: - Generator

extension IMAPClientHandlerPropertyTests {
    /// Picks the next op from what is on the wire so far. Tracks its own view of the running commands, so
    /// that the server it plays answers only commands it has received.
    struct Generator {
        private enum Kind {
            case simple
            case literal
            case idle
            case authenticate
            case append
        }

        /// A command the generator believes is running.
        private struct Command {
            var tag: NIOIMAPCore.Command.Tag
            var kind: Kind
            var future: EventLoopFuture<Void>
            /// Got its `+`.
            var answered = false
            /// DONE, the AUTHENTICATE response, or APPEND's `finish`.
            var followUp: EventLoopFuture<Void>?
            /// Every APPEND part's future.
            var parts: [EventLoopFuture<Void>] = []
        }

        /// What tells the generator a `+` is due: a line on the wire, or a part written.
        private enum Trigger {
            case line(prefix: String)
            case written(EventLoopFuture<Void>)
        }

        private enum AppendStep {
            case begin
            case bytes
            case end
            case finish
        }

        private enum Choice: CaseIterable {
            case noop
            case login
            case idle
            case done
            case authenticate
            case authenticationResponse
            case append
            case duplicateTag
            case flush
            case continuation
            case tagged
            case untagged
        }

        /// A tagged response's status.
        private enum Status: String {
            case ok = "OK"
            case no = "NO"
        }

        private enum Fault: CaseIterable {
            case unknownTag
            case strayContinuation
            case parseError
            case bye
            case literalRejected
            /// A tagged response for a command still queued in the handler.
            case unsentTag
        }

        private static let messageBytes: IMAPBuffer = "abc"
        /// Non-ASCII, so APPEND sends it as a literal and waits for `+` mid-part (`appendingLiteral`).
        private static let literalMailbox = MailboxName("å")
        private static let flushPercentage: UInt64 = 75

        private var random: SplitMix64
        private let downstream: Downstream
        private let faultStep: Int?
        private var nextTag = 1
        private var running: [Command] = []
        /// Commands waiting for `+`, in the order the server sees them.
        private var awaitingContinuation: [(tag: NIOIMAPCore.Command.Tag, trigger: Trigger)] = []
        private var append: (tag: NIOIMAPCore.Command.Tag, next: AppendStep)?
        /// The tag of the part just generated, to attach the write's future to.
        private var pendingKind: (tag: NIOIMAPCore.Command.Tag, kind: Kind)?

        init(seed: UInt64, downstream: Downstream, opCount: Int) {
            self.random = SplitMix64(seed: seed)
            self.downstream = downstream
            let hasFault =
                UInt64.random(in: 0..<100, using: &self.random) < IMAPClientHandlerPropertyTests.faultPercentage
            self.faultStep = hasFault ? Int.random(in: 0..<opCount, using: &self.random) : nil
        }

        mutating func next(step: Int, tap: WireTap) -> Op {
            self.forgetFailed()
            if step == self.faultStep {
                return self.fault(tap: tap)
            }
            let weighted = Choice.allCases.map { ($0, self.weight(of: $0, tap: tap)) }
            var pick = Int.random(in: 0..<weighted.map(\.1).reduce(0, +), using: &self.random)
            for (choice, weight) in weighted {
                guard pick < weight else {
                    pick -= weight
                    continue
                }
                return self.op(for: choice, tap: tap)
            }
            preconditionFailure("weights exhausted")
        }

        /// Attaches a write's future to the command the generator just produced.
        mutating func didWrite(_ part: CommandStreamPart, future: EventLoopFuture<Void>) {
            switch part {
            case .tagged, .append(.start):
                guard let (tag, kind) = self.pendingKind else { return }
                self.pendingKind = nil
                var command = Command(tag: tag, kind: kind, future: future)
                command.parts = [future]
                self.running.append(command)
                switch kind {
                case .literal where self.downstream == .passive:
                    self.awaitingContinuation.append((tag, .line(prefix: "\(tag) ")))
                case .append where self.downstream == .passive && Self.hasLiteralMailbox(part):
                    self.awaitingContinuation.append((tag, .line(prefix: "\(tag) ")))
                case .idle, .authenticate:
                    self.awaitingContinuation.append((tag, .written(future)))
                case .simple, .literal, .append:
                    break
                }
            case .idleDone:
                self.attachFollowUp(future, toLast: .idle)
            case .continuationResponse:
                self.attachFollowUp(future, toLast: .authenticate)
            case .append(let appendPart):
                guard let tag = self.append?.tag, let index = self.running.lastIndex(where: { $0.tag == tag }) else {
                    return
                }
                self.running[index].parts.append(future)
                switch appendPart {
                case .beginMessage where self.downstream == .passive:
                    self.awaitingContinuation.append((tag, .written(future)))
                case .finish:
                    self.running[index].followUp = future
                    self.append = nil
                default:
                    break
                }
            }
        }

        private mutating func attachFollowUp(_ future: EventLoopFuture<Void>, toLast kind: Kind) {
            guard let index = self.running.lastIndex(where: { $0.kind == kind && $0.followUp == nil }) else { return }
            self.running[index].followUp = future
        }

        /// Drops commands whose part failed: rejected, or failed by a fault.
        private mutating func forgetFailed() {
            let failed = Set(self.running.filter { $0.parts.contains(where: Self.hasFailed) }.map(\.tag))
            guard !failed.isEmpty else { return }
            self.running.removeAll { failed.contains($0.tag) }
            self.awaitingContinuation.removeAll { failed.contains($0.tag) }
            if let tag = self.append?.tag, failed.contains(tag) {
                self.append = nil
            }
        }

        private func weight(of choice: Choice, tap: WireTap) -> Int {
            switch choice {
            case .noop: 4
            case .login, .idle, .append, .flush: 2
            case .authenticate: 1
            // The client owes a challenge response; nothing else may come from the server.
            case .untagged: self.challengedAuthentication != nil ? 0 : 1
            case .done: self.running.contains { $0.kind == .idle && $0.followUp == nil } ? 3 : 1
            case .authenticationResponse: self.challengedAuthentication != nil ? 3 : 1
            case .duplicateTag: self.running.isEmpty ? 0 : 1
            case .continuation: self.continuationIsDue(tap: tap) ? 4 : 0
            case .tagged: self.answerable(tap: tap).isEmpty ? 0 : 4
            }
        }

        private var challengedAuthentication: Int? {
            self.running.firstIndex { $0.kind == .authenticate && $0.answered && $0.followUp == nil }
        }

        private func continuationIsDue(tap: WireTap) -> Bool {
            guard let first = self.awaitingContinuation.first else { return false }
            switch first.trigger {
            case .line(let prefix):
                return tap.writes.contains { $0.hasPrefix(prefix) }
            case .written(let future):
                return Self.hasSucceeded(future)
            }
        }

        /// Commands the server has received in full, with the status it may answer.
        private func answerable(tap: WireTap) -> [(tag: NIOIMAPCore.Command.Tag, status: Status)] {
            self.running.compactMap { command in
                guard Self.hasSucceeded(command.future) else { return nil }
                let followedUp = command.followUp.map(Self.hasSucceeded) ?? false
                switch command.kind {
                case .simple, .literal:
                    return (command.tag, .ok)
                case .idle where followedUp:
                    return (command.tag, .ok)
                case .idle where !command.answered:
                    return (command.tag, .no)
                case .authenticate where followedUp:
                    return (command.tag, .ok)
                case .authenticate where !command.answered:
                    return (command.tag, .no)
                case .append where followedUp:
                    return (command.tag, .ok)
                case .idle, .authenticate, .append:
                    return nil
                }
            }
        }

        private mutating func op(for choice: Choice, tap: WireTap) -> Op {
            switch choice {
            case .noop:
                return self.write(.noop, kind: .simple)
            case .login:
                return self.write(.login(username: "å", password: "hey"), kind: .literal)
            case .idle:
                return self.write(.idleStart, kind: .idle)
            case .authenticate:
                return self.write(.authenticate(mechanism: .init("PLAIN")!, initialResponse: nil), kind: .authenticate)
            case .done:
                return .write(.idleDone, self.flushMode())
            case .authenticationResponse:
                return .write(.continuationResponse("cmVzcA"), self.flushMode())
            case .append:
                return .write(self.nextAppendPart(), self.flushMode())
            case .duplicateTag:
                let tag = self.running[Int.random(in: 0..<self.running.count, using: &self.random)].tag
                return .write(.tagged(.init(tag: tag, command: .noop)), self.flushMode())
            case .flush:
                return .flush
            case .continuation:
                let (tag, _) = self.awaitingContinuation.removeFirst()
                if let index = self.running.firstIndex(where: { $0.tag == tag }) {
                    self.running[index].answered = true
                }
                return .read("+ ok\r\n")
            case .tagged:
                let candidates = self.answerable(tap: tap)
                let (tag, status) = candidates[Int.random(in: 0..<candidates.count, using: &self.random)]
                self.running.removeAll { $0.tag == tag }
                self.awaitingContinuation.removeAll { $0.tag == tag }
                // A command that may succeed may also fail.
                let answer = status == .ok && Bool.random(using: &self.random) ? .no : status
                return .read("\(tag) \(answer.rawValue) done\r\n")
            case .untagged:
                return .read("* 1 EXISTS\r\n")
            }
        }

        private mutating func fault(tap: WireTap) -> Op {
            let pendingLiteral = self.running.first { $0.kind == .literal && !$0.answered }
            let unsent = self.running.first { command in
                !tap.handedOn.contains { $0.hasPrefix("\(command.tag) ") }
            }
            let available = Fault.allCases.filter { fault in
                switch fault {
                case .unknownTag, .parseError, .bye: true
                case .strayContinuation: self.awaitingContinuation.isEmpty
                case .literalRejected: pendingLiteral != nil
                case .unsentTag: unsent != nil
                }
            }
            switch available[Int.random(in: 0..<available.count, using: &self.random)] {
            case .unknownTag:
                return .read("Z999 OK unknown\r\n")
            case .strayContinuation:
                return .read("+ stray\r\n")
            case .parseError:
                return .read(")(\r\n")
            case .bye:
                return .read("* BYE bye\r\n")
            case .literalRejected:
                return .read("\(pendingLiteral!.tag) NO literal rejected\r\n")
            case .unsentTag:
                return .read("\(unsent!.tag) OK unsent\r\n")
            }
        }

        private mutating func write(_ command: NIOIMAPCore.Command, kind: Kind) -> Op {
            let tag = self.freshTag()
            self.pendingKind = (tag, kind)
            return .write(.tagged(.init(tag: tag, command: command)), self.flushMode())
        }

        private mutating func nextAppendPart() -> CommandStreamPart {
            guard let (tag, next) = self.append else {
                let tag = self.freshTag()
                self.pendingKind = (tag, .append)
                self.append = (tag, .begin)
                let mailbox = Bool.random(using: &self.random) ? Self.literalMailbox : .inbox
                return .append(.start(tag: tag, appendingTo: mailbox))
            }
            switch next {
            case .begin:
                self.append = (tag, .bytes)
                let data = AppendData(byteCount: Self.messageBytes.count)
                return .append(.beginMessage(message: .init(options: .init(), data: data)))
            case .bytes:
                self.append = (tag, .end)
                return .append(.messageBytes(Self.messageBytes))
            case .end:
                self.append = (tag, .finish)
                return .append(.endMessage)
            case .finish:
                return .append(.finish)
            }
        }

        private mutating func freshTag() -> NIOIMAPCore.Command.Tag {
            defer { self.nextTag += 1 }
            return NIOIMAPCore.Command.Tag(unchecked: "A\(self.nextTag)")
        }

        private mutating func flushMode() -> FlushMode {
            UInt64.random(in: 0..<100, using: &self.random) < Self.flushPercentage ? .flush : .noFlush
        }

        private static func hasLiteralMailbox(_ part: CommandStreamPart) -> Bool {
            guard case .append(.start(_, let mailbox)) = part else { return false }
            return mailbox == Self.literalMailbox
        }

        private static func hasSucceeded(_ future: EventLoopFuture<Void>) -> Bool {
            if case .success = outcome(of: future) { true } else { false }
        }

        private static func hasFailed(_ future: EventLoopFuture<Void>) -> Bool {
            if case .failure = outcome(of: future) { true } else { false }
        }
    }
}

extension CommandStreamPart {
    /// Written last, these can't be parsed yet: `CommandParser` emits APPEND's start once it sees what
    /// follows the mailbox, and `endMessage`, which has no bytes, only when called with more input.
    fileprivate var isParsedOnlyWithLaterBytes: Bool {
        switch self {
        case .append(.start), .append(.endMessage): true
        default: false
        }
    }

    fileprivate var isIdleStart: Bool {
        guard case .tagged(let command) = self, case .idleStart = command.command else { return false }
        return true
    }
}
