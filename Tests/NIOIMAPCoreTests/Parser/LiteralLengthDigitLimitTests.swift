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
@_spi(NIOIMAPInternal) @testable import NIOIMAPCore
import Testing

/// A literal length (the `n` in `{n}`) may have at most 15 digits, leading zeros included.
///
/// Leading zeros never overflow, so without a digit limit `{000…0005}` of any length parses,
/// and `{` followed by zeros that never end keeps asking for more data forever.
/// The 16th digit must be rejected straight away, even when no more input has arrived.
@Suite struct LiteralLengthDigitLimitTests {
    @Test(
        "grammar parsers limit literal lengths to 15 digits",
        arguments: [
            GrammarCase(.parseLiteralLength, "000000000000005}", .value(5)),
            GrammarCase(.parseLiteralLength, "0000000000000005}", .parserError),
            GrammarCase(.parseLiteralLength, "000000000000000", .incompleteMessage),
            GrammarCase(.parseLiteralLength, "0000000000000000", .parserError),
            GrammarCase(.parseLiteralLength, "4097}", .exceededLiteralSizeLimit),
            GrammarCase(.parseLiteral, "{0000000000000005}\r\nhello", .parserError),
            GrammarCase(.parseLiteral, "{0000000000000005+}\r\nhello", .parserError),
            GrammarCase(.parseLiteral, "{}\r\n", .parserError),
            GrammarCase(.parseLiteral8, "~{0000000000000005}\r\nhello", .parserError),
            GrammarCase(.parseLiteralSize, "{0000000000000005}\r\n", .parserError),
            GrammarCase(.parseLiteralSize, "~{0000000000000005}\r\n", .parserError),
            GrammarCase(.parseAppendData, "{0000000000000005}\r\n", .parserError),
            GrammarCase(.parseAppendData, "{0000000000000005+}\r\n", .parserError),
            GrammarCase(.parseAppendData, "~{0000000000000005}\r\n", .parserError),
            GrammarCase(.parseAppendData, "{000000000100000}\r\n", .value(100_000)),
            GrammarCase(.parseCatenatePart, "TEXT {0000000000000005}\r\n", .parserError),
        ] + GrammarCase.withoutSizeLimit
    )
    func grammar(_ testCase: GrammarCase) throws {
        try testCase.check()
    }

    @Test(
        "public parsers reject a 16-digit literal length",
        arguments: PublicCase.all
    )
    func publicParsers(_ testCase: PublicCase) {
        testCase.check()
    }
}

// MARK: - Grammar cases

extension LiteralLengthDigitLimitTests {
    struct GrammarCase: Sendable {
        enum Parser: String, Sendable {
            case parseLiteralLength
            case parseLiteral
            case parseLiteral8
            case parseLiteralSize
            case parseAppendData
            case parseCatenatePart
        }

        enum Expected: Sendable {
            /// Parses, and the length (or byte count) is this value.
            case value(Int)
            /// Throws `ParserError`.
            case parserError
            /// Throws `IncompleteMessage`.
            case incompleteMessage
            /// Throws `ExceededLiteralSizeLimitError`.
            case exceededLiteralSizeLimit
        }

        var parser: Parser
        var input: String
        var literalSizeLimit: Int
        var expected: Expected

        init(
            _ parser: Parser,
            _ input: String,
            literalSizeLimit: Int = IMAPDefaults.literalSizeLimit,
            _ expected: Expected
        ) {
            self.parser = parser
            self.input = input
            self.literalSizeLimit = literalSizeLimit
            self.expected = expected
        }

        #if _pointerBitWidth(_64)
        static let withoutSizeLimit: [GrammarCase] = [
            GrammarCase(.parseLiteralLength, "999999999999999}", literalSizeLimit: Int.max, .value(999_999_999_999_999))
        ]
        #else
        static let withoutSizeLimit: [GrammarCase] = []
        #endif

        /// Runs the parser and returns the literal length (or byte count) it read.
        private func run(_ buffer: inout ParseBuffer) throws -> Int {
            let grammar = GrammarParser(literalSizeLimit: self.literalSizeLimit)
            let tracker = StackTracker.testTracker
            switch self.parser {
            case .parseLiteralLength:
                return try grammar.parseLiteralLength(buffer: &buffer, tracker: tracker)
            case .parseLiteral:
                return try grammar.parseLiteral(buffer: &buffer, tracker: tracker).readableBytes
            case .parseLiteral8:
                return try grammar.parseLiteral8(buffer: &buffer, tracker: tracker).readableBytes
            case .parseLiteralSize:
                return try grammar.parseLiteralSize(buffer: &buffer, tracker: tracker)
            case .parseAppendData:
                return try grammar.parseAppendData(buffer: &buffer, tracker: tracker).byteCount
            case .parseCatenatePart:
                let part = try grammar.parseCatenatePart(expectPrecedingSpace: false, buffer: &buffer, tracker: tracker)
                guard case .text(let length) = part else {
                    Issue.record("Expected a TEXT catenate part, got \(part)")
                    return -1
                }
                return length
            }
        }

        func check(sourceLocation: SourceLocation = #_sourceLocation) throws {
            var buffer = ParseBuffer(ByteBuffer(string: self.input))
            switch self.expected {
            case .value(let expectedValue):
                #expect(try self.run(&buffer) == expectedValue, sourceLocation: sourceLocation)
            case .parserError:
                #expect(throws: ParserError.self, sourceLocation: sourceLocation) {
                    try self.run(&buffer)
                }
            case .incompleteMessage:
                #expect(throws: IncompleteMessage.self, sourceLocation: sourceLocation) {
                    try self.run(&buffer)
                }
            case .exceededLiteralSizeLimit:
                #expect(throws: ExceededLiteralSizeLimitError.self, sourceLocation: sourceLocation) {
                    try self.run(&buffer)
                }
            }
        }
    }
}

extension LiteralLengthDigitLimitTests.GrammarCase: CustomTestStringConvertible {
    var testDescription: String {
        "\(self.parser.rawValue) \(self.input.mappingControlPictures())"
    }
}

// MARK: - Public parser cases

extension LiteralLengthDigitLimitTests {
    struct PublicCase: Sendable {
        enum Parser: String, Sendable {
            case responseParser = "ResponseParser"
            case commandParser = "CommandParser"
        }

        var parser: Parser
        var input: String

        init(_ parser: Parser, _ input: String) {
            self.parser = parser
            self.input = input
        }

        /// Feeds the whole input and keeps parsing until the parser throws or asks for more data.
        ///
        /// A streaming parser hands back the parts before the literal header first (for example
        /// `.fetch(.start(1))`), so the rejection only shows up on a later call.
        private func parseAll() throws {
            var buffer = ByteBuffer(string: self.input)
            switch self.parser {
            case .responseParser:
                var parser = ResponseParser()
                while try parser.parseResponseStream(buffer: &buffer) != nil {}
            case .commandParser:
                var parser = CommandParser()
                while try parser.parseCommandStream(buffer: &buffer) != nil {}
            }
        }

        func check(sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(throws: ParserError.self, sourceLocation: sourceLocation) {
                try self.parseAll()
            }
        }
    }
}

extension LiteralLengthDigitLimitTests.PublicCase {
    static let all: [Self] = [
        .init(.responseParser, "* 1 FETCH (BODY[TEXT] {\(String(repeating: "0", count: 1_000))5}\r\nhello)\r\n"),
        .init(.responseParser, "* LIST () \"/\" {0000000000000005}\r\nINBOX\r\n"),
        .init(.commandParser, "A1 LOGIN {0000000000000003}\r\nfoo {3}\r\nbar\r\n"),
        .init(.commandParser, "A1 APPEND INBOX {0000000000000005}\r\nhello\r\n"),
    ]
}

extension LiteralLengthDigitLimitTests.PublicCase: CustomTestStringConvertible {
    var testDescription: String {
        let shown = self.input.count > 80 ? String(self.input.prefix(40)) + "…" : self.input
        return "\(self.parser.rawValue) \(shown.mappingControlPictures())"
    }
}
