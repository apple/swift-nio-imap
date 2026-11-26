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

@Suite("BodyStructureScanner")
struct BodyStructureScannerTests {
    /// What follows a body in a FETCH response: must be left unconsumed.
    static let terminator = " UID 1)\r\n"

    /// What scanning a byte stream ended with.
    struct ScanResult: Equatable, CustomStringConvertible {
        enum End: Equatable {
            case complete
            case needsMoreInput
            case sizeExceeded(actual: Int, maximum: Int)
            case mismatch
            case other(String)
        }

        var end: End
        var byteCount: Int
        /// Everything not consumed: what is left of the read that completed the body, and any later reads.
        var leftover: [UInt8]

        var description: String {
            "\(end), byteCount \(byteCount), leftover \(String(decoding: leftover, as: UTF8.self).mappingControlPictures())"
        }
    }

    /// Feeds `chunks` to one scanner, one read each, as skip mode does.
    ///
    /// Requires that `.needsMoreInput` leaves nothing unconsumed.
    static func scan(
        _ chunks: [[UInt8]],
        max: Int,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> ScanResult {
        var scanner = BodyStructureScanner(maximumByteCount: max)
        var buffer = IMAPInputBuffer()
        for (index, chunk) in chunks.enumerated() {
            buffer.append(chunk)
            let outcome: BodyStructureScanner.Outcome
            do {
                outcome = try buffer.parse { input in try scanner.scan(&input) }
            } catch {
                return ScanResult(end: Self.end(for: error), byteCount: scanner.byteCount, leftover: [])
            }
            switch outcome {
            case .complete:
                let rest = buffer.coalescedBytes() + chunks[(index + 1)...].flatMap { $0 }
                return ScanResult(end: .complete, byteCount: scanner.byteCount, leftover: rest)
            case .needsMoreInput:
                #expect(buffer.isEmpty, "needsMoreInput left \(buffer.count) bytes", sourceLocation: sourceLocation)
            }
        }
        return ScanResult(end: .needsMoreInput, byteCount: scanner.byteCount, leftover: buffer.coalescedBytes())
    }

    static func end(for error: any Error) -> ScanResult.End {
        let error = (error as? ParseFailure)?.unwrapped ?? error
        switch error {
        case let error as ExceededMaximumBodyStructureSizeError:
            return .sizeExceeded(actual: error.actualCount, maximum: error.maximumCount)
        case is ParserError:
            return .mismatch
        default:
            return .other("\(type(of: error))")
        }
    }

    /// Every way of cutting `bytes` into reads that the test exercises.
    ///
    /// One read; two reads at every cut; three reads at every pair of cuts for short inputs; one byte per read.
    static func splits(of bytes: [UInt8], pairLimit: Int = 160) -> [[[UInt8]]] {
        var result: [[[UInt8]]] = [[bytes]]
        for cut in bytes.indices.dropFirst() {
            result.append([Array(bytes[..<cut]), Array(bytes[cut...])])
        }
        if bytes.count <= pairLimit {
            for first in bytes.indices.dropFirst() {
                for second in (first + 1)..<bytes.count {
                    result.append([Array(bytes[..<first]), Array(bytes[first..<second]), Array(bytes[second...])])
                }
            }
        }
        result.append(bytes.map { [$0] })
        return result
    }

    /// Scans `input + terminator` under every split, and requires the same result each time.
    static func expectSplitInvariant(
        _ input: String,
        terminator: String = Self.terminator,
        max: Int = 64,
        _ expected: ScanResult.End,
        byteCount: Int? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let bytes = Array((input + terminator).utf8)
        let reference = Self.scan([bytes], max: max, sourceLocation: sourceLocation)
        #expect(reference.end == expected, "\(reference)", sourceLocation: sourceLocation)
        if let byteCount {
            #expect(reference.byteCount == byteCount, sourceLocation: sourceLocation)
        }
        if expected == .complete {
            #expect(reference.leftover == Array(terminator.utf8), "\(reference)", sourceLocation: sourceLocation)
        }
        for chunks in Self.splits(of: bytes) {
            let result = Self.scan(chunks, max: max, sourceLocation: sourceLocation)
            // How far an error got depends on the reads; what it reports must not.
            if expected != .complete {
                #expect(result.end == expected, "\(chunks.map(\.count)): \(result)", sourceLocation: sourceLocation)
            } else {
                #expect(result == reference, "\(chunks.map(\.count)): \(result)", sourceLocation: sourceLocation)
            }
        }
    }
}

// MARK: - Structure

extension BodyStructureScannerTests {
    @Test("an empty body completes at its closing parenthesis")
    func empty() {
        Self.expectSplitInvariant("()", .complete, byteCount: 2)
    }

    @Test("nested parentheses are counted", arguments: ["((()))", "(()())"])
    func nested(_ input: String) {
        Self.expectSplitInvariant(input, .complete, byteCount: input.utf8.count)
    }

    @Test("quoted strings hide parentheses, braces and nothing else")
    func quotedHidesSpecials() {
        Self.expectSplitInvariant(#"("(){}" "")"#, .complete)
    }

    @Test("escapes inside quoted strings, split anywhere")
    func escapes() {
        Self.expectSplitInvariant(#"("a\"b" "\\" "x\\")"#, .complete)
    }

    @Test("CR and LF inside a quoted string are accepted, as parseQuoted does")
    func lineBreakInQuoted() {
        Self.expectSplitInvariant("(\"a\r\nb\" \"\r\" \"\n\")", .complete)
    }

    @Test(
        "CR or LF between tokens means the line ended inside the body",
        arguments: ["(\"a\"\r\n\"b\")", "(\"a\"\n\"b\")"]
    )
    func lineBreakInNormal(_ input: String) {
        Self.expectSplitInvariant(input, .mismatch)
    }

    @Test("a CR between tokens fails in the read that contains it")
    func lineBreakFailsFast() {
        let result = Self.scan([Array("(a\r".utf8)], max: 64)
        #expect(result.end == .mismatch, "\(result)")
    }

    @Test("stops at depth zero, leaving what follows")
    func stopsAtDepthZero() {
        Self.expectSplitInvariant("()", terminator: ") UID 1", .complete, byteCount: 2)
    }

    @Test("the first byte must be an opening parenthesis", arguments: ["NIL", " ()", ")"])
    func mustStartWithParenthesis(_ input: String) {
        Self.expectSplitInvariant(input, .mismatch)
    }
}

// MARK: - Literals

extension BodyStructureScannerTests {
    @Test("a literal with a CRLF header counts header and payload")
    func literalCRLF() {
        Self.expectSplitInvariant("({3}\r\nabc)", .complete, byteCount: 10)
    }

    @Test(
        "literal headers ending as matchNewline allows",
        arguments: [
            "({3}\nabc)",
            "({3}\rabc)",
            "({2}\r\n\nY)",
            "({0}\r\n)",
            "({0003}\r\nabc)",
            "(~{3}\r\nabc)",
            "({3+}\r\nabc)",
            "({3}" + String(repeating: " ", count: ParseInput.maximumStraySpaces) + "\r\nabc)",
        ]
    )
    func literalHeaders(_ input: String) {
        Self.expectSplitInvariant(input, max: 128, .complete, byteCount: input.utf8.count)
    }

    @Test("a CR ending a read and an LF starting the next are one CRLF")
    func literalHeaderCRLFSplit() {
        let split = Self.scan([Array("({2}\r".utf8), Array(("\nXY)" + Self.terminator).utf8)], max: 64)
        let whole = Self.scan([Array(("({2}\r\nXY)" + Self.terminator).utf8)], max: 64)
        #expect(split == whole)
        #expect(split.end == .complete)
        #expect(split.leftover == Array(Self.terminator.utf8))
    }

    @Test("a literal payload hides every special byte")
    func literalPayloadSpecials() {
        Self.expectSplitInvariant("({6}\r\n)(\"{\r\n)", .complete)
    }

    @Test(
        "malformed literal headers fail",
        arguments: [
            "({}\r\n)",
            "({a}\r\n)",
            "({+}\r\n)",
            "({5+3}\r\nabc)",
            "({5++}\r\nabcde)",
            "({5}xabcde)",
            "({5)",
            "({3}" + String(repeating: " ", count: ParseInput.maximumStraySpaces + 1) + "\r\nabc)",
        ]
    )
    func malformedLiteralHeaders(_ input: String) {
        Self.expectSplitInvariant(input, max: 128, .mismatch)
    }
}

// MARK: - The size limit

extension BodyStructureScannerTests {
    static let limit = 100

    @Test("a body of exactly the limit completes")
    func atLimit() {
        Self.expectSplitInvariant(
            BodyStructureCorpus.malformedBody(length: Self.limit),
            max: Self.limit,
            .complete,
            byteCount: Self.limit
        )
    }

    @Test("one byte over the limit fails with the same count however it is split")
    func overLimit() {
        Self.expectSplitInvariant(
            BodyStructureCorpus.unterminatedBody(length: Self.limit + 1),
            terminator: "",
            max: Self.limit,
            .sizeExceeded(actual: Self.limit + 1, maximum: Self.limit)
        )
        Self.expectSplitInvariant(
            BodyStructureCorpus.malformedBody(length: Self.limit + 1),
            max: Self.limit,
            .sizeExceeded(actual: Self.limit + 1, maximum: Self.limit)
        )
    }

    @Test("literal bytes count toward the limit, exactly")
    func literalAtLimit() {
        Self.expectSplitInvariant(
            BodyStructureCorpus.literalBody(length: Self.limit),
            max: Self.limit,
            .complete,
            byteCount: Self.limit
        )
        Self.expectSplitInvariant(
            BodyStructureCorpus.literalBody(length: Self.limit + 1),
            max: Self.limit,
            .sizeExceeded(actual: Self.limit + 1, maximum: Self.limit)
        )
    }

    @Test("a literal announcing more than is left fails before its payload arrives")
    func literalAnnouncementOverLimit() {
        // `({1000}`: 7 bytes, then 1000 announced.
        Self.expectSplitInvariant(
            "({1000}\r\n",
            terminator: "",
            max: Self.limit,
            .sizeExceeded(actual: 1007, maximum: Self.limit)
        )
    }

    @Test("a literal length too large for Int saturates rather than trapping")
    func literalLengthOverflow() {
        Self.expectSplitInvariant(
            "({99999999999999999999999}\r\n",
            terminator: "",
            max: Self.limit,
            .sizeExceeded(actual: .max, maximum: Self.limit)
        )
    }

    @Test("literal length digits count toward the limit")
    func literalDigitsCount() {
        Self.expectSplitInvariant(
            "({" + String(repeating: "0", count: 200) + "1}",
            terminator: "",
            max: Self.limit,
            .sizeExceeded(actual: Self.limit + 1, maximum: Self.limit)
        )
    }

    @Test("no limit at all does not overflow")
    func unlimited() {
        Self.expectSplitInvariant("({3}\r\nabc)", max: .max, .complete, byteCount: 10)
    }
}

extension IMAPInputBuffer {
    /// Every byte waiting, copied out.
    func coalescedBytes() -> [UInt8] {
        var bytes: [UInt8] = []
        self.forEachRegion { region in bytes.append(contentsOf: region) }
        return bytes
    }
}
