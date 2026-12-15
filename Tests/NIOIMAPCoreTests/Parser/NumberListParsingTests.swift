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

@_spi(NIOIMAPInternal) @testable import NIOIMAPCore
import Testing

// End-to-end checks of the SEARCH / ESEARCH / sequence-set fast paths: the scalar scanner and the generic
// grammar take turns on one input, and the result must be what the generic grammar alone would produce.
//
// `ParseFixture` also replays every input cut into two regions (three cuts above 512 bytes).

/// How many elements the scanner collects before flushing to the caller's array.
private let scannerBatchSize = 64

/// Element counts around the batch size, and one past the SEARCH reservation cap.
private let elementCounts = [1, 63, 64, 65, 128, 129, 700]

/// A sequence-set element: its text, and the identifiers it stands for.
private struct Element {
    var text: String
    var range: ClosedRange<UInt32>

    static func number(_ value: UInt32) -> Element { Element(text: "\(value)", range: value...value) }

    static func range(_ lower: UInt32, _ upper: UInt32) -> Element {
        Element(text: "\(lower):\(upper)", range: min(lower, upper)...max(lower, upper))
    }

    static let last = Element(text: "*", range: UInt32.max...UInt32.max)

    /// Alternates `n` and `n:n+1`, ascending with gaps, for example, `3,6:7,9,12:13`.
    static func ascending(count: Int) -> [Element] {
        (0..<count).map { index in
            let base = UInt32(index * 3 + 3)
            return index % 2 == 0 ? .number(base) : .range(base, base + 1)
        }
    }
}

private func text(of elements: [Element]) -> String {
    elements.map(\.text).joined(separator: ",")
}

/// What the sequence set must hold, built without the code under test: one `RangeSet` union per element.
private func referenceSet<T: MessageIdentifier>(of elements: [Element]) -> MessageIdentifierSet<T> {
    var set = MessageIdentifierSet<T>()
    for element in elements {
        let range = T(rawValue: element.range.lowerBound)...T(rawValue: element.range.upperBound)
        set.formUnion(MessageIdentifierSet(range))
    }
    return set
}

// MARK: - Sequence sets

@Suite("Sequence-set fast path")
struct SequenceSetFastPathTests {
    @Test("parses to the same set as the generic grammar", arguments: Self.fixtures())
    func parse(_ fixture: ParseFixture<MessageIdentifierSetNonEmpty<UID>>) {
        fixture.checkParsing()
    }

    private static func fixtures() -> [ParseFixture<MessageIdentifierSetNonEmpty<UID>>] {
        var cases: [([Element], String)] = [
            // A single element returns without building an array.
            ([.number(5)], "single number"),
            ([.range(5, 7)], "single range"),
            ([.last], "single *"),
            // `*` and reversed ranges make the scanner stop; the generic grammar takes that element.
            ([.number(1), .last], "* last"),
            ([.number(1), .number(2), .last, .range(5, 6), .number(8)], "* in the middle"),
            ([.range(9, 7), .range(3, 1)], "reversed ranges, descending"),
            ([.number(1), .range(3, UInt32.max)], "range to UInt32.max"),
            // Unsorted, overlapping, adjacent, and duplicate: the fallback path.
            ([.number(9), .number(2), .range(1, 3), .number(9)], "unsorted"),
            ([.range(1, 4), .range(2, 5), .range(5, 6), .number(8)], "overlapping and adjacent"),
        ]
        for count in elementCounts {
            cases.append((Element.ascending(count: count), "\(count) ascending"))
            // The scanner stops at `*` after a full batch, and resumes after it.
            var withLast = Element.ascending(count: count)
            withLast.insert(.last, at: count / 2)
            cases.append((withLast, "\(count) ascending with * in the middle"))
            cases.append((Element.ascending(count: count).reversed(), "\(count) descending"))
        }

        var fixtures = cases.map { elements, _ in
            fixture(text(of: elements), terminator: "\r\n", expected: .success(set(of: elements)))
        }
        fixtures += [
            // Input ending right after an element or a comma is incomplete, not a one-element set.
            fixture("5,", terminator: "", expected: .incompleteMessageIgnoringBufferModifications),
            fixture("5", terminator: "", expected: .incompleteMessage),
            fixture("1,2,3:", terminator: "", expected: .incompleteMessageIgnoringBufferModifications),
            // What may follow a sequence set.
            fixture("5", terminator: " ", expected: .success(set(of: [.number(5)]))),
            fixture("5,7:9", terminator: ")", expected: .success(set(of: [.number(5), .range(7, 9)]))),
            fixture("5", terminator: ",0 ", expected: .success(set(of: [.number(5)]))),
        ]
        return fixtures
    }

    private static func set(of elements: [Element]) -> MessageIdentifierSetNonEmpty<UID> {
        MessageIdentifierSetNonEmpty(set: referenceSet(of: elements))!
    }

    private static func fixture(
        _ input: String,
        terminator: String,
        expected: ParseFixture<MessageIdentifierSetNonEmpty<UID>>.Expected
    ) -> ParseFixture<MessageIdentifierSetNonEmpty<UID>> {
        ParseFixture(
            input: input,
            terminator: terminator,
            expected: expected,
            parser: { buffer, tracker in
                try GrammarParser().parseMessageIdentifierSet(buffer: &buffer, tracker: tracker)
            }
        )
    }
}

// MARK: - SEARCH

@Suite("SEARCH fast path")
struct SearchFastPathTests {
    @Test("parses like the generic grammar", arguments: Self.fixtures())
    func parse(_ fixture: ParseFixture<MailboxData>) {
        fixture.checkParsing()
    }

    private static func uids(count: Int) -> [UInt32] {
        (0..<count).map { UInt32($0 * 7 + 1) }
    }

    private static func search(_ values: [UInt32], modificationSequence: UInt64? = nil) -> MailboxData {
        .search(
            values.map { UnknownMessageIdentifier(rawValue: $0) },
            modificationSequence.flatMap { ModificationSequenceValue(exactly: $0) }
        )
    }

    /// - Parameter terminator: What is left once parsing stops, for example, ` 0\r\n` for `SEARCH 1 2 0\r\n`.
    private static func fixture(
        _ input: String,
        terminator: String = "\r\n",
        expected: MailboxData
    ) -> ParseFixture<MailboxData> {
        ParseFixture(
            input: input,
            terminator: terminator,
            expected: .success(expected),
            parser: GrammarParser().parseMailboxData
        )
    }

    private static func fixtures() -> [ParseFixture<MailboxData>] {
        var fixtures: [ParseFixture<MailboxData>] = []
        for count in elementCounts + [3_000] {
            let values = uids(count: count)
            let line = "SEARCH " + values.map(String.init).joined(separator: " ")
            fixtures.append(fixture(line, expected: search(values)))
            // The fast path hands over to the generic grammar for `(MODSEQ …)`.
            fixtures.append(
                fixture(line + " (MODSEQ 917162500)", expected: search(values, modificationSequence: 917_162_500))
            )
        }
        fixtures += [
            // Extra spaces make the scanner stop; the generic grammar accepts them and the scanner resumes.
            fixture("SEARCH 1  2   3 4", expected: search([1, 2, 3, 4])),
            fixture("SEARCH 1 2 (MODSEQ 5)", expected: search([1, 2], modificationSequence: 5)),
            // The largest and the first too-large identifier.
            fixture("SEARCH 4294967295 1", expected: search([4_294_967_295, 1])),
            fixture("SEARCH 1", terminator: " 4294967296\r\n", expected: search([1])),
            // Zero is not an nz-number, so it ends the list.
            fixture("SEARCH 1 2", terminator: " 0\r\n", expected: search([1, 2])),
        ]
        return fixtures
    }
}

// MARK: - ESEARCH

@Suite("ESEARCH fast path")
struct ExtendedSearchFastPathTests {
    @Test("parses ALL like the generic grammar", arguments: Self.fixtures())
    func parse(_ fixture: ParseFixture<ExtendedSearchResponse>) {
        fixture.checkParsing()
    }

    private static func fixtures() -> [ParseFixture<ExtendedSearchResponse>] {
        var cases: [[Element]] = []
        for count in elementCounts {
            cases.append(Element.ascending(count: count))
            var withLast = Element.ascending(count: count)
            withLast.append(.last)
            cases.append(withLast)
        }
        return cases.map { elements in
            let set = MessageIdentifierSetNonEmpty(
                set: referenceSet(of: elements) as MessageIdentifierSet<UnknownMessageIdentifier>
            )!
            return ParseFixture(
                input: #" (TAG "A1") UID ALL \#(text(of: elements)) COUNT \#(elements.count)"#,
                terminator: "\r\n",
                expected: .success(
                    ExtendedSearchResponse(
                        correlator: SearchCorrelator(tag: "A1"),
                        kind: .uid,
                        returnData: [.all(.set(set)), .count(elements.count)]
                    )
                ),
                parser: GrammarParser().parseExtendedSearchResponse
            )
        }
    }
}

// MARK: - Line ending

extension ParseInputTests {
    @Test(
        "requireVisibleLineEnding: distance to the first CR, else the first LF, else incomplete",
        arguments: [
            ("ab\r\n", 2 as Int?),
            ("ab\n", 2),
            // A CR wins even when an LF comes earlier.
            ("a\nb\r", 3),
            ("\r", 0),
            ("abc", nil),
            ("", nil),
        ] as [(String, Int?)]
    )
    func requireVisibleLineEnding(_ input: String, _ expected: Int?) {
        ParseInputHarness.withSpan(input) { buffer in
            let before = buffer.consumed
            var distance: Int?
            let error = parseErrorThrown { distance = try buffer.requireVisibleLineEnding() }
            #expect(distance == expected)
            #expect((error != nil) == (expected == nil))
            if let error { #expect(error is IncompleteMessage) }
            #expect(buffer.consumed == before, "must not consume")
        }
    }

    @Test("requireVisibleLineEnding: sees a line ending in a later region")
    func requireVisibleLineEndingAcrossRegions() {
        ParseInputHarness.withInput([TestRegion("ab"), TestRegion("c\r\n")]) { buffer in
            #expect(parseErrorThrown { try buffer.requireVisibleLineEnding() } == nil)
        }
    }
}
