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

@testable import NIOIMAPCore
import Testing

/// A `BODYSTRUCTURE` over ``ResponseParser/Options/bodyStructureSizeLimit`` is `.invalid` however the
/// bytes are split into reads, and one over twice the buffer limit fails the same way however they are.
@Suite("ResponseParser BODYSTRUCTURE limits")
struct ResponseParserBodyStructureLimitTests {
    /// What feeding a byte stream to a parser produced: responses up to the first error, and that error.
    struct Outcome: Equatable, CustomStringConvertible {
        var responses: [Response]
        var error: ErrorSummary?

        var description: String {
            "\(responses.map { "\($0)".prefix(120) })" + (error.map { " then \($0)" } ?? "")
        }
    }

    /// An error reduced to what must not depend on read splits.
    enum ErrorSummary: Equatable {
        case bodyStructureSize(actual: Int, maximum: Int)
        case messageAttributes(actual: Int, maximum: Int)
        case parserError
        case other(String)

        init(_ error: any Error) {
            switch error {
            case let error as ExceededMaximumBodyStructureSizeError:
                self = .bodyStructureSize(actual: error.actualCount, maximum: error.maximumCount)
            case let error as ExceededMaximumMessageAttributesError:
                self = .messageAttributes(actual: error.actualCount, maximum: error.maximumCount)
            case is ParserError:
                self = .parserError
            default:
                self = .other("\(type(of: error)): \(error)")
            }
        }
    }

    /// Feeds each chunk as one read, as `ResponseDecoder` does. Adjacent `.streamingBytes` are merged.
    static func parse(_ chunks: [[UInt8]], options: ResponseParser.Options) -> Outcome {
        var parser = ResponseParser(options: options)
        var buffer = IMAPInputBuffer()
        var result = Outcome(responses: [], error: nil)
        do {
            for chunk in chunks {
                buffer.append(chunk)
                while let next = try parser.parseResponseStream(buffer: &buffer) {
                    guard case .response(let response) = next else {
                        Issue.record("Unexpected continuation request: \(next)")
                        continue
                    }
                    if case .fetch(.streamingBytes(let bytes)) = response,
                        case .fetch(.streamingBytes(let merged)) = result.responses.last
                    {
                        let combined = IMAPBuffer(merged.copiedBytes() + bytes.copiedBytes())
                        result.responses[result.responses.count - 1] = .fetch(.streamingBytes(combined))
                    } else {
                        result.responses.append(response)
                    }
                }
            }
        } catch {
            result.error = ErrorSummary(error)
            return result
        }
        #expect(buffer.isEmpty, "\(buffer.count) bytes left unparsed")
        return result
    }

    /// How to cut a byte stream into reads.
    enum Splits {
        /// Two reads, at every offset (every few offsets for long inputs).
        case allSingleCuts
        /// Three reads, at every pair of offsets.
        case allPairsOfCuts
        /// One byte per read.
        case everyByte
        /// Reads of these sizes, repeated.
        case fixedReads([Int])

        /// Inputs longer than this are cut at every ``longInputStride``-th offset, plus near both ends.
        static let exhaustiveCutLimit = 600
        static let longInputStride = 7
        static let pairCutLimit = 160

        func chunks(of bytes: [UInt8]) -> [[[UInt8]]] {
            switch self {
            case .allSingleCuts:
                let cuts: [Int]
                if bytes.count <= Self.exhaustiveCutLimit {
                    cuts = Array(bytes.indices.dropFirst())
                } else {
                    let ends = Array(1..<20) + Array((bytes.count - 20)..<bytes.count)
                    cuts = Array(Set(ends + Array(stride(from: 1, to: bytes.count, by: Self.longInputStride))))
                        .sorted()
                }
                return cuts.map { [Array(bytes[..<$0]), Array(bytes[$0...])] }
            case .allPairsOfCuts:
                guard bytes.count <= Self.pairCutLimit else { return [] }
                return bytes.indices.dropFirst().flatMap { first in
                    ((first + 1)..<bytes.count).map { second in
                        [Array(bytes[..<first]), Array(bytes[first..<second]), Array(bytes[second...])]
                    }
                }
            case .everyByte:
                return [bytes.map { [$0] }]
            case .fixedReads(let sizes):
                return sizes.map { size in
                    stride(from: 0, to: bytes.count, by: size).map { Array(bytes[$0..<min($0 + size, bytes.count)]) }
                }
            }
        }
    }

    static let defaultSplits: [Splits] = [
        .allSingleCuts, .allPairsOfCuts, .everyByte, .fixedReads([7, 100, 1448, Int.max]),
    ]

    /// Parses `wire` under every split and requires `expected` each time.
    static func expectSplitInvariant(
        _ wire: String,
        options: ResponseParser.Options = .small,
        expected: Outcome,
        splits: [Splits] = defaultSplits,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        Self.expectSplitInvariant(
            Array(wire.utf8),
            options: options,
            expected: expected,
            splits: splits,
            sourceLocation: sourceLocation
        )
    }

    static func expectSplitInvariant(
        _ bytes: [UInt8],
        options: ResponseParser.Options = .small,
        expected: Outcome,
        splits: [Splits] = defaultSplits,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let whole = Self.parse([bytes], options: options)
        #expect(whole == expected, "one read: \(whole)", sourceLocation: sourceLocation)
        for split in splits {
            for chunks in split.chunks(of: bytes) {
                let outcome = Self.parse(chunks, options: options)
                guard outcome != expected else { continue }
                Issue.record("reads \(chunks.map(\.count).prefix(8)): \(outcome)", sourceLocation: sourceLocation)
                return
            }
        }
    }

    // MARK: Fixtures

    static let small = ResponseParser.Options.small
    static let soft = 256
    static let hard = 2 * 1024

    /// `* 1 FETCH (<attribute> <body> UID 7)` and an `EXISTS` after it.
    static func wire(_ body: String, attribute: String = "BODYSTRUCTURE") -> String {
        "* 1 FETCH (\(attribute) \(body) UID 7)\r\n* 2 EXISTS\r\n"
    }

    static func responses(_ body: MessageAttribute.BodyStructure, hasExtensionData: Bool = true) -> [Response] {
        [
            .fetch(.start(1)),
            .fetch(.simpleAttribute(.body(body, hasExtensionData: hasExtensionData))),
            .fetch(.simpleAttribute(.uid(7))),
            .fetch(.finish),
            .untagged(.mailboxData(.exists(2))),
        ]
    }

    static func outcome(_ body: MessageAttribute.BodyStructure, hasExtensionData: Bool = true) -> Outcome {
        Outcome(responses: Self.responses(body, hasExtensionData: hasExtensionData), error: nil)
    }

    static func sizeError(_ actual: Int) -> Outcome {
        Outcome(responses: [.fetch(.start(1))], error: .bodyStructureSize(actual: actual, maximum: Self.hard))
    }
}

// MARK: - Determinism and boundaries

extension ResponseParserBodyStructureLimitTests {
    @Test("a body of exactly the soft limit is parsed")
    func atSoftLimit() {
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.validBody(length: Self.soft)),
            expected: Self.outcome(.valid(BodyStructureCorpus.validBodyValue(length: Self.soft)))
        )
    }

    @Test("a body one byte over the soft limit is invalid")
    func overSoftLimit() {
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.validBody(length: Self.soft + 1)),
            expected: Self.outcome(.invalid)
        )
    }

    @Test("a body of exactly the hard limit is invalid; one byte more fails")
    func hardLimit() {
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.validBody(length: Self.hard)),
            expected: Self.outcome(.invalid)
        )
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.validBody(length: Self.hard + 1)),
            expected: Self.sizeError(Self.hard + 1)
        )
        // Well past the limit, a valid body that arrives whole reports the same count as one skipped.
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.validBody(length: Self.hard + 50)),
            expected: Self.sizeError(Self.hard + 1)
        )
    }

    @Test("malformed bodies around both limits")
    func malformedAroundLimits() {
        for length in [Self.soft, Self.soft + 1, Self.hard] {
            Self.expectSplitInvariant(
                Self.wire(BodyStructureCorpus.malformedBody(length: length)),
                expected: Self.outcome(.invalid)
            )
        }
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.malformedBody(length: Self.hard + 1)),
            expected: Self.sizeError(Self.hard + 1)
        )
    }

    @Test("a literal full of special bytes, its header split anywhere")
    func literalWithSpecials() {
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.literalBody(length: Self.soft + 1, payload: ")(\"{\r\n\\")),
            expected: Self.outcome(.invalid)
        )
    }

    @Test("CRLF inside a quoted string is skipped, not a line ending")
    func lineBreakInQuoted() {
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.validBody(length: Self.soft + 44, pad: "a\r\nb")),
            expected: Self.outcome(.invalid)
        )
    }

    @Test("CRLF between tokens of a long body fails the response")
    func lineBreakInNormalLongBody() {
        let wire = #"* 1 FETCH (BODYSTRUCTURE ("a" "# + String(repeating: "b", count: Self.soft) + "\r\n* 2 EXISTS\r\n"
        Self.expectSplitInvariant(wire, expected: Outcome(responses: [.fetch(.start(1))], error: .parserError))
    }

    @Test("CRLF between tokens of a short body fails the response")
    func lineBreakInNormalShortBody() {
        Self.expectSplitInvariant(
            "* 1 FETCH (BODYSTRUCTURE (\"a\"\r\n\"b\") UID 7)\r\n",
            expected: Outcome(responses: [.fetch(.start(1))], error: .parserError)
        )
    }
}

// MARK: - Recognizing the attribute

extension ResponseParserBodyStructureLimitTests {
    @Test("BODY and BODYSTRUCTURE in any case", arguments: ["BODYSTRUCTURE", "bodystructure", "BodyStructure"])
    func bodyStructureAnyCase(_ attribute: String) {
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.validBody(length: Self.soft + 1), attribute: attribute),
            expected: Self.outcome(.invalid)
        )
    }

    @Test("BODY without a section is skipped as BODY", arguments: ["BODY", "body", "Body"])
    func bodyAnyCase(_ attribute: String) {
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.validBody(length: Self.soft + 1), attribute: attribute),
            expected: Self.outcome(.invalid, hasExtensionData: false)
        )
    }

    @Test(
        "BODY with a section still streams",
        arguments: ["BODY[TEXT]", "BODY[HEADER.FIELDS (SUBJECT)]", "BODY[]<0>"]
    )
    func bodySectionStreams(_ attribute: String) {
        let payload = String(repeating: "(", count: 4 * Self.soft)
        let wire = "* 1 FETCH (\(attribute) {\(payload.utf8.count)}\r\n\(payload) UID 7)\r\n"
        let reference = Self.parse([Array(wire.utf8)], options: Self.small)
        #expect(reference.error == nil)
        #expect(reference.responses.count == 6)
        guard case .fetch(.streamingBytes(let bytes)) = reference.responses.dropFirst(2).first else {
            Issue.record("expected streamed bytes: \(reference)")
            return
        }
        #expect(bytes.copiedBytes() == Array(payload.utf8))
        Self.expectSplitInvariant(wire, expected: reference)
    }

    @Test("BODY with a section and a long quoted string still streams", arguments: ["BODY[TEXT]", "BODY[]<0>"])
    func bodySectionQuotedStreams(_ attribute: String) {
        let payload = String(repeating: "(", count: 4 * Self.soft)
        let wire = "* 1 FETCH (\(attribute) \"\(payload)\" UID 7)\r\n"
        let reference = Self.parse([Array(wire.utf8)], options: Self.small)
        #expect(reference.error == nil)
        guard case .fetch(.streamingBytes(let bytes)) = reference.responses.dropFirst(2).first else {
            Issue.record("expected streamed bytes: \(reference)")
            return
        }
        #expect(bytes.copiedBytes() == Array(payload.utf8))
        Self.expectSplitInvariant(wire, expected: reference, splits: [.allSingleCuts, .fixedReads([7, 100])])
    }

    @Test("BODY sections that are not literals are unchanged", arguments: [#"BODY[] NIL"#, #"BODY[]<0> "x""#])
    func bodySectionNotLiteral(_ attribute: String) {
        let wire = "* 1 FETCH (\(attribute) UID 7)\r\n"
        let reference = Self.parse([Array(wire.utf8)], options: Self.small)
        #expect(reference.error == nil)
        #expect(!reference.responses.contains(.fetch(.simpleAttribute(.body(.invalid, hasExtensionData: false)))))
        Self.expectSplitInvariant(wire, expected: reference)
    }

    @Test("several spaces after the keyword")
    func severalSpaces() {
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.validBody(length: Self.soft + 1), attribute: "BODYSTRUCTURE "),
            expected: Self.outcome(.invalid)
        )
    }
}

// MARK: - Placement and state

extension ResponseParserBodyStructureLimitTests {
    static let bigBody = BodyStructureCorpus.validBody(length: soft + 50)

    @Test("first, middle and last in the FETCH")
    func placement() {
        let invalid = Response.fetch(.simpleAttribute(.body(.invalid, hasExtensionData: true)))
        Self.expectSplitInvariant(
            "* 1 FETCH (BODYSTRUCTURE \(Self.bigBody) UID 7)\r\n",
            expected: Outcome(
                responses: [.fetch(.start(1)), invalid, .fetch(.simpleAttribute(.uid(7))), .fetch(.finish)],
                error: nil
            )
        )
        Self.expectSplitInvariant(
            "* 1 FETCH (UID 7 BODYSTRUCTURE \(Self.bigBody) FLAGS (\\Seen))\r\n",
            expected: Outcome(
                responses: [
                    .fetch(.start(1)), .fetch(.simpleAttribute(.uid(7))), invalid,
                    .fetch(.simpleAttribute(.flags([.seen]))), .fetch(.finish),
                ],
                error: nil
            )
        )
        Self.expectSplitInvariant(
            "* 1 FETCH (UID 7 BODYSTRUCTURE \(Self.bigBody))\r\n",
            expected: Outcome(
                responses: [.fetch(.start(1)), .fetch(.simpleAttribute(.uid(7))), invalid, .fetch(.finish)],
                error: nil
            )
        )
    }

    @Test("pipelined responses after the body")
    func pipelined() {
        var expected = Self.responses(.invalid)
        expected.append(.tagged(.init(tag: "A1", state: .ok(.init(text: "done")))))
        Self.expectSplitInvariant(
            Self.wire(Self.bigBody) + "A1 OK done\r\n",
            expected: Outcome(responses: expected, error: nil)
        )
    }

    @Test("two long bodies back to back do not share a budget")
    func backToBack() {
        let body = BodyStructureCorpus.malformedBody(length: Self.hard * 6 / 10)
        let wire = Self.wire(body) + "* 3 FETCH (BODYSTRUCTURE \(body) UID 8)\r\n"
        let expected =
            Self.responses(.invalid) + [
                .fetch(.start(3)),
                .fetch(.simpleAttribute(.body(.invalid, hasExtensionData: true))),
                .fetch(.simpleAttribute(.uid(8))),
                .fetch(.finish),
            ]
        Self.expectSplitInvariant(
            wire,
            expected: Outcome(responses: expected, error: nil),
            splits: [.allSingleCuts, .everyByte, .fixedReads([100, 1448])]
        )
    }

    @Test("UIDFETCH")
    func uidFetch() {
        Self.expectSplitInvariant(
            "* 7 UIDFETCH (BODYSTRUCTURE \(Self.bigBody))\r\n",
            expected: Outcome(
                responses: [
                    .fetch(.startUID(7)), .fetch(.simpleAttribute(.body(.invalid, hasExtensionData: true))),
                    .fetch(.finish),
                ],
                error: nil
            )
        )
    }

    @Test("an orphan LF from the previous response, then a long body")
    func orphanLineFeed() {
        let first = Array("* 3 EXISTS\r".utf8)
        let rest = Array("\n\(Self.wire(Self.bigBody))".utf8)
        let outcome = Self.parse([first, rest], options: Self.small)
        let expected = [.untagged(.mailboxData(.exists(3)))] + Self.responses(.invalid)
        #expect(outcome == Outcome(responses: expected, error: nil))
        let restSplit = Self.parse([first, Array(rest[..<100]), Array(rest[100...])], options: Self.small)
        #expect(restSplit == outcome)
    }

    @Test("streamed literals and an ENVELOPE with a bare-CR literal around a skipped body")
    func streamingAround() {
        let wire =
            "* 1 FETCH (BODY[] {3}\r\nabc BODYSTRUCTURE \(Self.bigBody) "
            + "ENVELOPE (NIL {3}\rxyz NIL NIL NIL NIL NIL NIL NIL NIL))\r\n"
        let reference = Self.parse([Array(wire.utf8)], options: Self.small)
        #expect(reference.error == nil)
        #expect(reference.responses.contains(.fetch(.streamingBytes("abc"))))
        #expect(reference.responses.contains(.fetch(.simpleAttribute(.body(.invalid, hasExtensionData: true)))))
        guard case .fetch(.simpleAttribute(.envelope(let envelope))) = reference.responses.dropLast().last else {
            Issue.record("expected an ENVELOPE: \(reference)")
            return
        }
        #expect(envelope.subject == "xyz")
        Self.expectSplitInvariant(wire, expected: reference)
    }
}

// MARK: - The attribute limit

extension ResponseParserBodyStructureLimitTests {
    @Test("the attribute limit is checked before skipping")
    func attributeLimitOnEntry() {
        Self.expectSplitInvariant(
            "* 1 FETCH (UID 7 BODYSTRUCTURE \(Self.bigBody))\r\n",
            options: .init(bufferLimit: 1024, bodyStructureSizeLimit: Self.soft, messageAttributeLimit: 1),
            expected: Outcome(
                responses: [.fetch(.start(1)), .fetch(.simpleAttribute(.uid(7)))],
                error: .messageAttributes(actual: 1, maximum: 1)
            )
        )
    }

    @Test("a skipped body counts toward the attribute limit")
    func attributeLimitCountsSkipped() {
        Self.expectSplitInvariant(
            "* 1 FETCH (BODYSTRUCTURE \(Self.bigBody) UID 7 FLAGS ())\r\n",
            options: .init(bufferLimit: 1024, bodyStructureSizeLimit: Self.soft, messageAttributeLimit: 2),
            expected: Outcome(
                responses: [
                    .fetch(.start(1)), .fetch(.simpleAttribute(.body(.invalid, hasExtensionData: true))),
                    .fetch(.simpleAttribute(.uid(7))),
                ],
                error: .messageAttributes(actual: 2, maximum: 2)
            )
        )
    }
}

// MARK: - Configuration

extension ResponseParserBodyStructureLimitTests {
    @Test("a soft limit above the buffer limit acts as the buffer limit")
    func softLimitClamped() {
        let options = ResponseParser.Options(bufferLimit: 1024, bodyStructureSizeLimit: 4096)
        let wire = Self.wire(BodyStructureCorpus.validBody(length: 1500))
        let outcome = Self.parse(Splits.fixedReads([100]).chunks(of: Array(wire.utf8))[0], options: options)
        #expect(outcome == Self.outcome(.invalid))
        #expect(Self.parse([Array(wire.utf8)], options: options) == Self.outcome(.invalid))
    }

    @Test("an unlimited buffer does not overflow the hard limit")
    func unlimitedBuffer() {
        let parser = ResponseParser(options: .init(bufferLimit: .max))
        #expect(parser.parser.bodyStructureMaximumSize == .max)
        #expect(parser.parser.bodyStructureSizeLimit == IMAPDefaults.bodyStructureSizeLimit)
    }

    @Test("defaults")
    func defaults() {
        let options = ResponseParser.Options()
        #expect(options.bufferLimit == IMAPDefaults.responseLineLengthLimit)
        #expect(options.bodyStructureSizeLimit == 24 * 1024)
        let parser = ResponseParser(options: options)
        #expect(parser.parser.bodyStructureSizeLimit == 24 * 1024)
        #expect(parser.parser.bodyStructureMaximumSize == 2 * IMAPDefaults.responseLineLengthLimit)
    }

    @Test("default limits, at the soft limit and one byte over")
    func defaultSoftLimit() {
        let soft = IMAPDefaults.bodyStructureSizeLimit
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.validBody(length: soft)),
            options: ResponseParser.Options(),
            expected: Self.outcome(.valid(BodyStructureCorpus.validBodyValue(length: soft))),
            splits: [.fixedReads([1448])]
        )
        Self.expectSplitInvariant(
            Self.wire(BodyStructureCorpus.validBody(length: soft + 1)),
            options: ResponseParser.Options(),
            expected: Self.outcome(.invalid),
            splits: [.fixedReads([1448])]
        )
    }
}
