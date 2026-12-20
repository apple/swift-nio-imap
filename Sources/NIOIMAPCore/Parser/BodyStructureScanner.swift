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

/// Finds where a `body` ends without parsing it, across as many reads as it takes.
///
/// Counts parentheses, skipping quoted strings and literals, which may contain any of them:
///
/// ```
/// ("TEXT" "PLAIN" ("NAME" "a)b") NIL NIL "7BIT" {5}\r\n(((((  …)
/// ^ depth 1        ^ 2   ^ quoted ")" ignored     ^ literal: 5 bytes ignored
/// ```
///
/// Its state is a value, so a caller can scan what has arrived, keep the scanner, and resume with the next
/// read: that's how ``ResponseParser`` skips a `BODYSTRUCTURE` too long to buffer.
/// ``GrammarParser/parseInvalidBody(buffer:tracker:)`` uses the same scanner over a body that has arrived
/// whole and failed to parse.
///
/// Every byte from the opening `(` through the closing `)` counts toward ``maximumByteCount``, including
/// literal headers and payloads.
///
/// Rejects a CR or LF between tokens (the line ended inside the body), but not inside a quoted string or a
/// literal, because ``GrammarParser/parseQuoted(buffer:tracker:)`` accepts them there. Literal headers
/// accept what ``GrammarParser/parseLiteral(buffer:tracker:)`` does: `{n}` or `{n+}`, then the line endings
/// that ``ParseInput/matchNewline()`` accepts.
struct BodyStructureScanner: Hashable, Sendable {
    /// What ``scan(_:)`` found.
    enum Outcome: Hashable, Sendable {
        /// The closing `)` has been consumed.
        case complete
        /// Every visible byte has been consumed and belongs to the body.
        case needsMoreInput
    }

    private enum State: Hashable, Sendable {
        /// Expects the opening `(`.
        case start
        /// Between tokens, or inside an atom.
        case normal
        /// Inside a quoted string.
        case quoted
        /// After a `\` inside a quoted string: the next byte is taken as is.
        case quotedEscape
        /// After `{`, with the length so far.
        case literalLength(Int, hasDigits: Bool)
        /// After `{n+`: expects `}`.
        case literalPlus(Int)
        /// After `}`: stray spaces, then a line ending.
        case literalNewline(Int, spaces: Int)
        /// After the header's CR: an LF here belongs to the header, anything else to the payload.
        case literalLF(Int)
        /// Inside a literal's payload, with this many bytes left. Never zero.
        case literalBytes(Int)
    }

    private var state = State.start
    private var depth = 0

    /// How many bytes have been consumed.
    private(set) var byteCount = 0

    /// The most bytes a body may have.
    let maximumByteCount: Int

    init(maximumByteCount: Int) {
        self.maximumByteCount = maximumByteCount
    }

    /// Consumes the body, or as much of it as is visible.
    ///
    /// Never throws ``ParseFailure/incomplete``, and never leaves a visible byte unconsumed unless the body is
    /// complete.
    ///
    /// - Throws: ``ParseFailure/bodyStructureSizeExceeded(_:)`` past ``maximumByteCount``;
    ///   ``ParseFailure/mismatch(_:)`` when the bytes cannot be a body.
    mutating func scan(_ input: inout ParseInput) throws(ParseFailure) -> Outcome {
        while !input.isEmpty {
            if try self.step(&input) { return .complete }
        }
        return .needsMoreInput
    }
}

// MARK: - Steps

extension BodyStructureScanner {
    private static let openParenthesis = UInt8(ascii: "(")
    private static let closeParenthesis = UInt8(ascii: ")")
    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")
    private static let openBrace = UInt8(ascii: "{")
    private static let closeBrace = UInt8(ascii: "}")
    private static let plus = UInt8(ascii: "+")
    private static let space = UInt8(ascii: " ")
    private static let cr = UInt8(ascii: "\r")
    private static let lf = UInt8(ascii: "\n")

    /// Bytes that end a run between tokens.
    private static func isSpecialBetweenTokens(_ byte: UInt8) -> Bool {
        switch byte {
        case openParenthesis, closeParenthesis, quote, openBrace, cr, lf: true
        default: false
        }
    }

    /// Bytes that end a run inside a quoted string.
    private static func isSpecialInQuoted(_ byte: UInt8) -> Bool {
        byte == quote || byte == backslash
    }

    /// Advances by one run or one byte. Returns `true` once the body is complete.
    ///
    /// Consumes at least one byte, except when leaving ``State/literalLF(_:)`` without an LF, which changes
    /// state instead; the next step then consumes.
    private mutating func step(_ input: inout ParseInput) throws(ParseFailure) -> Bool {
        // Runs first: where nearly all the bytes are.
        switch self.state {
        case .normal:
            let run = Self.run(in: input, while: { !Self.isSpecialBetweenTokens($0) })
            guard run == 0 else {
                try self.consume(run, from: &input)
                return false
            }
        case .quoted:
            let run = Self.run(in: input, while: { !Self.isSpecialInQuoted($0) })
            guard run == 0 else {
                try self.consume(run, from: &input)
                return false
            }
        case .literalBytes(let remaining):
            let take = Swift.min(remaining, input.withCurrentChunk { $0.count })
            try self.consume(take, from: &input)
            self.state = take == remaining ? .normal : .literalBytes(remaining - take)
            return false
        default:
            break
        }

        guard let byte = input.peek() else { return false }
        switch self.state {
        case .start:
            guard byte == Self.openParenthesis else { throw .mismatch("Expected ( to start a body") }
            try self.consume(1, from: &input)
            self.depth = 1
            self.state = .normal
        case .normal:
            return try self.stepBetweenTokens(byte, &input)
        case .quoted:
            try self.consume(1, from: &input)
            self.state = byte == Self.backslash ? .quotedEscape : .normal
        case .quotedEscape:
            try self.consume(1, from: &input)
            self.state = .quoted
        case .literalLength(let length, let hasDigits):
            try self.stepLiteralLength(byte, length: length, hasDigits: hasDigits, &input)
        case .literalPlus(let length):
            guard byte == Self.closeBrace else { throw .mismatch("Expected } in literal header") }
            try self.consume(1, from: &input)
            try self.endLiteralLength(length)
        case .literalNewline(let length, let spaces):
            try self.stepLiteralNewline(byte, length: length, spaces: spaces, &input)
        case .literalLF(let length):
            // A bare CR ended the header: this byte is payload, so leave it.
            if byte == Self.lf {
                try self.consume(1, from: &input)
            }
            self.startPayload(length)
        case .literalBytes:
            preconditionFailure("handled above")
        }
        return false
    }

    /// One special byte between tokens. Returns `true` if it closed the body.
    private mutating func stepBetweenTokens(_ byte: UInt8, _ input: inout ParseInput) throws(ParseFailure) -> Bool {
        guard byte != Self.cr, byte != Self.lf else { throw .mismatch("Line ended inside a body") }
        try self.consume(1, from: &input)
        switch byte {
        case Self.openParenthesis:
            self.depth += 1
        case Self.closeParenthesis:
            self.depth -= 1
            return self.depth == 0
        case Self.quote:
            self.state = .quoted
        case Self.openBrace:
            self.state = .literalLength(0, hasDigits: false)
        default:
            preconditionFailure("not special between tokens: \(byte)")
        }
        return false
    }

    /// One byte of `{n+}`.
    private mutating func stepLiteralLength(
        _ byte: UInt8,
        length: Int,
        hasDigits: Bool,
        _ input: inout ParseInput
    ) throws(ParseFailure) {
        if byte.isNum {
            try self.consume(1, from: &input)
            self.state = .literalLength(Self.appending(digit: byte, to: length), hasDigits: true)
            return
        }
        guard hasDigits else { throw .mismatch("Expected digit in literal header") }
        switch byte {
        case Self.plus:
            try self.consume(1, from: &input)
            self.state = .literalPlus(length)
        case Self.closeBrace:
            try self.consume(1, from: &input)
            try self.endLiteralLength(length)
        default:
            throw .mismatch("Expected } in literal header")
        }
    }

    /// One byte after `}`: a stray space or the start of the line ending.
    private mutating func stepLiteralNewline(
        _ byte: UInt8,
        length: Int,
        spaces: Int,
        _ input: inout ParseInput
    ) throws(ParseFailure) {
        switch byte {
        case Self.space:
            guard spaces < ParseInput.maximumStraySpaces else { throw .mismatch("Expected newline") }
            try self.consume(1, from: &input)
            self.state = .literalNewline(length, spaces: spaces + 1)
        case Self.lf:
            try self.consume(1, from: &input)
            self.startPayload(length)
        case Self.cr:
            try self.consume(1, from: &input)
            self.state = .literalLF(length)
        default:
            throw .mismatch("Expected newline")
        }
    }

    /// The literal's length is known: fail now if it cannot fit, rather than after reading its payload.
    private mutating func endLiteralLength(_ length: Int) throws(ParseFailure) {
        let (total, overflow) = self.byteCount.addingReportingOverflow(length)
        guard !overflow, total <= self.maximumByteCount else {
            throw self.sizeExceeded(actualCount: overflow ? .max : total)
        }
        self.state = .literalNewline(length, spaces: 0)
    }

    private mutating func startPayload(_ length: Int) {
        self.state = length == 0 ? .normal : .literalBytes(length)
    }
}

// MARK: - Primitives

extension BodyStructureScanner {
    /// Consumes `count` bytes, counting them against ``maximumByteCount``.
    ///
    /// Overflow always reports `maximumByteCount + 1`, so the error does not depend on how the bytes were
    /// split into reads.
    private mutating func consume(_ count: Int, from input: inout ParseInput) throws(ParseFailure) {
        guard count <= self.maximumByteCount - self.byteCount else {
            let (actual, overflow) = self.maximumByteCount.addingReportingOverflow(1)
            throw self.sizeExceeded(actualCount: overflow ? .max : actual)
        }
        input.advance(by: count)
        self.byteCount += count
    }

    private func sizeExceeded(actualCount: Int) -> ParseFailure {
        .bodyStructureSizeExceeded(
            ExceededMaximumBodyStructureSizeError(actualCount: actualCount, maximumCount: self.maximumByteCount)
        )
    }

    /// How many leading bytes of the current region satisfy `predicate`.
    ///
    /// The current region only: the caller consumes the run and comes back for the next region.
    private static func run(in input: borrowing ParseInput, while predicate: (UInt8) -> Bool) -> Int {
        input.withCurrentChunk { chunk in
            chunk.withUnsafeBufferPointer { buffer in
                for index in 0..<buffer.count where !predicate(buffer[index]) {
                    return index
                }
                return buffer.count
            }
        }
    }

    /// `length * 10 + digit`, saturating at `Int.max` so a hostile length cannot trap.
    private static func appending(digit: UInt8, to length: Int) -> Int {
        let (shifted, shiftOverflow) = length.multipliedReportingOverflow(by: 10)
        let (result, addOverflow) = shifted.addingReportingOverflow(Int(digit - UInt8(ascii: "0")))
        return shiftOverflow || addOverflow ? .max : result
    }
}
