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

// Randomized promise conservation for `ClientStateMachine` (#858), with `Int` tokens.
//
// Each seed feeds the state machine a deterministic sequence of writes, flushes, and server input, then
// flushes and `channelInactive`, and checks over every `Effects` returned:
// - every token completes exactly once (a write that succeeds it, `.succeed`, `.fail`);
// - no chunk carries a token after it completed: completion follows its last chunk;
// - no writes in or after the `Effects` carrying a fault; nothing a fault tore down completes again;
// - a rejected part's bytes are never emitted.
//
//   NIOIMAP_PROPERTY_SEEDS=<n>  run seeds 0..<n
//   NIOIMAP_PROPERTY_SEED=<s>   replay one seed
@Suite("ClientStateMachine properties")
struct ClientStateMachinePropertyTests {
    private static let defaultSeedCount: UInt64 = 2_000
    private static let opsPerSequence = 40
    private static let printedFailureLimit = 3
    /// Depth target: most sequences run past this op before failing the connection, if at all.
    private static let depthStep = 20
    private static let minimumDeepPercentage = 50
    private static let minimumSeedsForDepthCheck = 100

    @Test("random sequences complete every token exactly once, after its last chunk")
    func randomSequences() {
        var failingSeeds: [Invariant: [UInt64]] = [:]
        var states: Set<String> = []
        var faultSteps: [Int] = []
        var printed = 0
        let seeds = Self.seeds
        for seed in seeds {
            var run = Run(seed: seed)
            run.execute(opCount: Self.opsPerSequence)
            states.formUnion(run.states)
            faultSteps.append(run.faultStep ?? Self.opsPerSequence)
            guard !run.violations.isEmpty else { continue }
            for invariant in Set(run.violations.map(\.invariant)) {
                failingSeeds[invariant, default: []].append(seed)
            }
            guard printed < Self.printedFailureLimit else { continue }
            printed += 1
            print(run.description(seed: seed))
        }
        let deep = faultSteps.filter { $0 > Self.depthStep }.count
        let deepPercentage = deep * 100 / seeds.count
        let median = faultSteps.sorted()[faultSteps.count / 2]
        print(
            "[machine] \(seeds.count) seeds; median fault op \(median) (\(Self.opsPerSequence) = none); "
                + "\(deepPercentage)% past op \(Self.depthStep); "
                + "states reached before a fault: \(states.sorted().joined(separator: ", "))"
        )
        if seeds.count >= Self.minimumSeedsForDepthCheck {
            #expect(deepPercentage >= Self.minimumDeepPercentage, "generator too shallow")
        }
        for invariant in Invariant.allCases {
            guard let failing = failingSeeds[invariant] else { continue }
            Issue.record(
                "\(invariant): \(failing.count)/\(seeds.count) seeds, e.g. \(failing.prefix(5).map(String.init))"
            )
        }
    }

    private static var seeds: [UInt64] {
        let environment = ProcessInfo.processInfo.environment
        if let seed = environment["NIOIMAP_PROPERTY_SEED"].flatMap(UInt64.init) {
            return [seed]
        }
        let count = environment["NIOIMAP_PROPERTY_SEEDS"].flatMap(UInt64.init) ?? Self.defaultSeedCount
        return Array(0..<count)
    }
}

// MARK: - Invariants

extension ClientStateMachinePropertyTests {
    enum Invariant: String, CaseIterable, CustomStringConvertible {
        case pendingAtEnd = "a token is pending after flush + channelInactive"
        case completedTwice = "a token completed twice"
        case chunkAfterCompletion = "a chunk carries a token that already completed"
        case writesWithFault = "writes in the Effects carrying a fault"
        case writesAfterFault = "writes after a fault"
        case completionAfterFault = "a token torn down by a fault completed again"
        case secondFault = "a second fault"
        case rejectedPartEmitted = "the rejected part's bytes were emitted"
        case succeedWithoutWrite = "a part other than DONE succeeded without a write"
        case writeAfterFaultNotFailed = "a write after a fault wasn't failed with InvalidClientState"
        case rejectionWithoutFault = "a rejected write didn't fail the connection"

        var description: String { self.rawValue }
    }

    struct Violation {
        var invariant: Invariant
        var detail: String
    }

    enum Outcome {
        case succeeded
        case failed(any Error)
    }
}

// MARK: - Run

extension ClientStateMachinePropertyTests {
    private typealias Machine = ClientStateMachine<Int>
    private typealias Tag = NIOIMAPCore.Command.Tag

    /// What the server it plays knows about a command.
    private enum Kind {
        case simple
        case idle
        case authenticate
        case append
    }

    private struct ServerCommand {
        var kind: Kind
        var token: Int
        /// `+` sent for it: IDLE confirmed, or the number of AUTHENTICATE challenges.
        var continuations = 0
        /// DONE or APPEND's finish, by token; written, maybe not on the wire yet.
        var followUp: Int?
        /// AUTHENTICATE responses written.
        var responses: [Int] = []
    }

    private enum AppendStep {
        case begin
        case bytes
        case end
        case finish
    }

    /// Valid client parts, server input, and flushes. Picked by weight; an invalid one weighs 0.
    private enum Choice: CaseIterable {
        case noop
        case login
        case idle
        case done
        case authenticate
        case authenticationResponse
        case append
        case flush
        case continuation
        case tagged
        case untagged
    }

    /// Deliberate misuse, picked at `faultPerMille`: client bugs (rejections), server violations, and
    /// `.fatal`.
    private enum Misuse: CaseIterable {
        case strayDone
        case strayAuthenticationResponse
        case duplicateTag
        case pipelinedIdle
        case fatal
        case unknownTag

        /// Whether it needs a command outstanding to be a fault.
        var needsRunningCommand: Bool {
            switch self {
            case .duplicateTag, .pipelinedIdle: true
            case .strayDone, .strayAuthenticationResponse, .fatal, .unknownTag: false
            }
        }
    }

    private enum FlushMode {
        case flush
        case noFlush
    }

    private struct Run {
        private static let flushPercentage: UInt64 = 75
        private static let faultPerMille: UInt64 = 10
        private static let literalMailbox = MailboxName("å")

        private var machine = Machine(encodingOptions: .fixed(.rfc3501))
        private var random: IMAPClientHandlerPropertyTests.SplitMix64
        private var nextToken = 0
        private var nextTag = 1
        private var parts: [Int: CommandStreamPart] = [:]
        private var outcomes: [Int: Outcome] = [:]
        /// Tokens with an emitted chunk.
        private var emitted: Set<Int> = []
        /// Tokens issued before the connection failed; `nil` while it hasn't.
        private var issuedAtFault: Int? {
            didSet {
                guard oldValue == nil else { return }
                self.faultStep = self.currentStep
            }
        }
        /// Commands written, by tag; the server answers only these.
        private var server: [Tag: ServerCommand] = [:]
        private var append: (tag: Tag, next: AppendStep)?
        private var currentStep = 0
        private(set) var ops: [String] = []
        /// States after each op until the connection failed.
        private(set) var states: Set<String> = []
        /// The op that failed the connection, if any.
        private(set) var faultStep: Int?
        private(set) var violations: [Violation] = []

        init(seed: UInt64) {
            self.random = .init(seed: seed)
        }

        mutating func execute(opCount: Int) {
            for step in 0..<opCount {
                self.currentStep = step
                self.step()
                guard self.issuedAtFault == nil else { continue }
                self.states.insert(String(String(describing: self.machine.state).prefix { $0 != "(" }))
            }
            self.currentStep = opCount
            self.ops.append("flush; channelInactive")
            self.apply(self.machine.flush(), sent: nil)
            self.apply(self.machine.channelInactive(), sent: nil)
            for token in 0..<self.nextToken where self.outcomes[token] == nil {
                self.violate(.pendingAtEnd, "token \(token)")
            }
        }

        func description(seed: UInt64) -> String {
            var lines = ["=== seed \(seed) [machine]"]
            lines += self.violations.map { "  ✗ \($0.invariant): \($0.detail)" }
            lines += self.ops.enumerated().map { "  \($0.offset): \($0.element)" }
            return lines.joined(separator: "\n")
        }

        // MARK: Driving

        private mutating func step() {
            if UInt64.random(in: 0..<1000, using: &self.random) < Self.faultPerMille {
                let available = Misuse.allCases.filter { self.server.isEmpty ? !$0.needsRunningCommand : true }
                self.perform(available[Int.random(in: 0..<available.count, using: &self.random)])
                return
            }
            let weighted = Choice.allCases.map { ($0, self.weight(of: $0)) }
            var pick = Int.random(in: 0..<weighted.map(\.1).reduce(0, +), using: &self.random)
            for (choice, weight) in weighted {
                guard pick < weight else {
                    pick -= weight
                    continue
                }
                self.perform(choice)
                return
            }
            preconditionFailure("weights exhausted")
        }

        private func weight(of choice: Choice) -> Int {
            switch choice {
            case .noop: self.isExclusive ? 0 : 4
            case .login: self.isExclusive ? 0 : 2
            case .idle: self.isIdle ? 2 : 0
            case .authenticate: self.isIdle ? 1 : 0
            case .append: self.append != nil ? 4 : (self.isExclusive ? 0 : 2)
            case .done: self.command(.idle, where: { $0.followUp == nil }) != nil ? 3 : 0
            case .authenticationResponse: self.owedResponse != nil ? 4 : 0
            case .flush: 2
            case .untagged: 1
            case .continuation: self.continuationIsDue ? 6 : 0
            case .tagged: self.answerable.isEmpty ? 0 : 4
            }
        }

        /// Nothing written is outstanding: IDLE and AUTHENTICATE may start.
        private var isIdle: Bool { self.server.isEmpty && self.append == nil }

        /// An IDLE before its DONE, AUTHENTICATE, or APPEND is outstanding: only its own parts may follow.
        private var isExclusive: Bool {
            self.append != nil
                || self.server.values.contains { command in
                    switch command.kind {
                    case .simple: false
                    case .idle: command.followUp == nil
                    case .authenticate, .append: true
                    }
                }
        }

        private func command(_ kind: Kind, where predicate: (ServerCommand) -> Bool) -> Tag? {
            self.server.first { $0.value.kind == kind && predicate($0.value) }?.key
        }

        /// The AUTHENTICATE that got more challenges than responses.
        private var owedResponse: Tag? {
            self.command(.authenticate) { $0.responses.count < $0.continuations }
        }

        private var continuationIsDue: Bool {
            if self.machine.isWaitingForContinuationRequest { return true }
            guard case .authenticating = self.machine.state else { return false }
            return self.owedResponse == nil
        }

        private func hasSucceeded(_ token: Int?) -> Bool {
            guard let token, case .succeeded = self.outcomes[token] else { return false }
            return true
        }

        private var answerable: [(tag: Tag, status: String)] {
            self.server.sorted { $0.key.stringValue < $1.key.stringValue }.compactMap { tag, command in
                switch command.kind {
                case .simple:
                    return self.hasSucceeded(command.token) ? (tag, "OK") : nil
                case .idle where self.hasSucceeded(command.followUp), .append where self.hasSucceeded(command.followUp):
                    return (tag, "OK")
                case .authenticate where !command.responses.isEmpty && command.responses.count == command.continuations:
                    return command.responses.allSatisfy(self.hasSucceeded) ? (tag, "OK") : nil
                case .idle where command.continuations == 0, .authenticate where command.continuations == 0:
                    return self.hasSucceeded(command.token) ? (tag, "NO") : nil
                case .idle, .authenticate, .append:
                    return nil
                }
            }
        }

        private mutating func perform(_ choice: Choice) {
            switch choice {
            case .noop:
                self.write(.tagged(.init(tag: self.freshTag(), command: .noop)))
            case .login:
                self.write(.tagged(.init(tag: self.freshTag(), command: .login(username: "å", password: "hey"))))
            case .idle:
                self.write(.tagged(.init(tag: self.freshTag(), command: .idleStart)))
            case .done:
                self.write(.idleDone)
            case .authenticate:
                let authenticate = Command.authenticate(mechanism: .init("PLAIN")!, initialResponse: nil)
                self.write(.tagged(.init(tag: self.freshTag(), command: authenticate)))
            case .authenticationResponse:
                self.write(.continuationResponse("cmVzcA"))
            case .append:
                self.write(self.nextAppendPart())
            case .flush:
                self.ops.append("flush")
                self.apply(self.machine.flush(), sent: nil)
            case .continuation:
                self.ops.append("read +")
                let kind: Kind? =
                    switch self.machine.state {
                    case .idle: .idle
                    case .authenticating: .authenticate
                    default: nil
                    }
                self.apply(self.machine.receiveContinuationRequest(.data("ok")), sent: nil)
                if let kind, let tag = self.command(kind, where: { _ in true }) {
                    self.server[tag]?.continuations += 1
                }
            case .tagged:
                let candidates = self.answerable
                let (tag, status) = candidates[Int.random(in: 0..<candidates.count, using: &self.random)]
                self.server[tag] = nil
                let state: TaggedResponse.State =
                    status == "OK" && Bool.random(using: &self.random)
                    ? .ok(.init(text: "done")) : .no(.init(text: "done"))
                self.ops.append("read \(tag) \(state)")
                self.apply(self.machine.receiveResponse(.tagged(.init(tag: tag, state: state))), sent: nil)
            case .untagged:
                self.ops.append("read * 1 EXISTS")
                self.apply(self.machine.receiveResponse(.untagged(.mailboxData(.exists(1)))), sent: nil)
            }
        }

        private mutating func perform(_ misuse: Misuse) {
            switch misuse {
            case .strayDone:
                self.write(.idleDone)
            case .strayAuthenticationResponse:
                self.write(.continuationResponse("c3RyYXk"))
            case .duplicateTag:
                let tags = self.server.keys.sorted { $0.stringValue < $1.stringValue }
                self.write(
                    .tagged(.init(tag: tags[Int.random(in: 0..<tags.count, using: &self.random)], command: .noop))
                )
            case .pipelinedIdle:
                self.write(.tagged(.init(tag: self.freshTag(), command: .idleStart)))
            case .fatal:
                self.ops.append("read fatal")
                self.apply(self.machine.receiveResponse(.fatal(.init(text: "bye"))), sent: nil)
                // `.fatal` ends the connection without a fault.
                self.issuedAtFault = self.issuedAtFault ?? self.nextToken
            case .unknownTag:
                self.ops.append("read Z999 OK")
                self.apply(
                    self.machine.receiveResponse(.tagged(.init(tag: "Z999", state: .ok(.init(text: "x"))))),
                    sent: nil
                )
            }
        }

        private mutating func write(_ part: CommandStreamPart) {
            let token = self.nextToken
            self.nextToken += 1
            self.parts[token] = part
            let mode: FlushMode =
                UInt64.random(in: 0..<100, using: &self.random) < Self.flushPercentage ? .flush : .noFlush
            self.ops.append("write#\(token) \(String(reflecting: CommandStreamPart.descriptionWithoutPII([part])))")
            self.track(part, token: token)
            self.apply(self.machine.sendCommand(part, promise: token), sent: token)
            guard mode == .flush else { return }
            self.ops.append("flush")
            self.apply(self.machine.flush(), sent: nil)
        }

        /// What the server will know once `part` is on the wire.
        private mutating func track(_ part: CommandStreamPart, token: Int) {
            switch part {
            case .tagged(let command):
                guard self.server[command.tag] == nil else { return }
                let kind: Kind =
                    switch command.command {
                    case .idleStart: .idle
                    case .authenticate: .authenticate
                    default: .simple
                    }
                self.server[command.tag] = ServerCommand(kind: kind, token: token)
            case .append(.start(let tag, _)):
                self.server[tag] = ServerCommand(kind: .append, token: token)
            case .append(.finish):
                guard let tag = self.append?.tag else { return }
                self.server[tag]?.followUp = token
                self.append = nil
            case .idleDone:
                guard let tag = self.command(.idle, where: { $0.followUp == nil }) else { return }
                self.server[tag]?.followUp = token
            case .continuationResponse:
                guard let tag = self.owedResponse else { return }
                self.server[tag]?.responses.append(token)
            case .append:
                break
            }
        }

        private mutating func nextAppendPart() -> CommandStreamPart {
            guard let (tag, next) = self.append else {
                let tag = self.freshTag()
                self.append = (tag, .begin)
                let mailbox = Bool.random(using: &self.random) ? Self.literalMailbox : .inbox
                return .append(.start(tag: tag, appendingTo: mailbox))
            }
            switch next {
            case .begin:
                self.append = (tag, .bytes)
                return .append(.beginMessage(message: .init(options: .init(), data: .init(byteCount: 3))))
            case .bytes:
                self.append = (tag, .end)
                return .append(.messageBytes("abc"))
            case .end:
                self.append = (tag, .finish)
                return .append(.endMessage)
            case .finish:
                return .append(.finish)
            }
        }

        private mutating func freshTag() -> Tag {
            defer { self.nextTag += 1 }
            return Tag(unchecked: "A\(self.nextTag)")
        }

        // MARK: Checking

        /// Checks `effects` against the invariants; `sent` is the token of the part just sent, if any.
        private mutating func apply(_ effects: Machine.Effects, sent: Int?) {
            let faultedBefore = self.issuedAtFault != nil
            if faultedBefore, !effects.writes.isEmpty {
                self.violate(.writesAfterFault, "\(effects.writes.count) chunks")
            }
            if !faultedBefore, effects.fault != nil, !effects.writes.isEmpty {
                self.violate(.writesWithFault, "\(effects.writes.count) chunks")
            }
            if faultedBefore, effects.fault != nil {
                self.violate(.secondFault, "\(effects.fault!.error)")
            }

            for chunk in effects.writes {
                guard let token = chunk.promise else { continue }
                if self.outcomes[token] != nil {
                    self.violate(.chunkAfterCompletion, "token \(token)")
                }
                self.emitted.insert(token)
                if chunk.shouldSucceedPromise {
                    self.complete(token, .succeeded)
                }
            }
            for completion in effects.completions {
                switch completion {
                case .succeed(let token?):
                    if self.parts[token] != .idleDone {
                        self.violate(.succeedWithoutWrite, "token \(token)")
                    }
                    self.complete(token, .succeeded)
                case .fail(let token?, let error):
                    // #858: a rejected write is a client bug and fails the connection.
                    if Self.isRejection(error), effects.fault == nil, self.machine.state != .error {
                        self.violate(.rejectionWithoutFault, "token \(token): \(error)")
                    }
                    self.complete(token, .failed(error))
                default:
                    break
                }
            }

            if faultedBefore, let sent {
                guard case .failed(let error) = self.outcomes[sent], error is InvalidClientState else {
                    self.violate(.writeAfterFaultNotFailed, "token \(sent)")
                    return
                }
            }

            guard !faultedBefore, let fault = effects.fault else { return }
            self.issuedAtFault = self.nextToken
            self.checkRejectedPartNotEmitted(fault.error, effects: effects)
        }

        private static func isRejection(_ error: any Error) -> Bool {
            error is InvalidCommandForState || error is DuplicateCommandTag || error is UnexpectedAppendCommand
        }

        private mutating func complete(_ token: Int, _ outcome: Outcome) {
            if self.outcomes[token] != nil {
                self.violate(.completedTwice, "token \(token)")
            }
            if let issuedAtFault, token < issuedAtFault {
                self.violate(.completionAfterFault, "token \(token)")
            }
            self.outcomes[token] = outcome
        }

        /// For a rejection, some part it failed matches the error and was never emitted.
        private mutating func checkRejectedPartNotEmitted(_ error: any Error, effects: Machine.Effects) {
            let failed = effects.completions.compactMap { completion -> (Int, CommandStreamPart)? in
                guard case .fail(let token?, _) = completion, let part = self.parts[token] else { return nil }
                return (token, part)
            }
            let matches: ((Int, CommandStreamPart)) -> Bool
            switch error {
            case let error as InvalidCommandForState:
                matches = { $0.1 == error.command }
            case let error as DuplicateCommandTag:
                matches = { $0.1.tag == error.tag }
            case is UnexpectedAppendCommand:
                matches = { if case .append = $0.1 { true } else { false } }
            default:
                return
            }
            guard !failed.contains(where: { matches($0) && !self.emitted.contains($0.0) }) else { return }
            self.violate(.rejectedPartEmitted, "\(error)")
        }

        private mutating func violate(_ invariant: Invariant, _ detail: String) {
            self.violations.append(Violation(invariant: invariant, detail: "op \(self.ops.count - 1): \(detail)"))
        }
    }
}
