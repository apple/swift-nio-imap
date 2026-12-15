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
import NIOEmbedded
import Testing

@testable import NIOIMAP
@_spi(NIOIMAPInternal) @testable import NIOIMAPCore

/// The client handler skips a long `BODYSTRUCTURE` without buffering it (issue #895).
@Suite("BODYSTRUCTURE limits in the client")
struct BodyStructureLimitTests {
    /// What a stream of reads produced: responses up to the first error, and that error.
    struct Outcome: Equatable, CustomStringConvertible {
        var responses: [Response]
        var error: ErrorSummary?

        var description: String {
            "\(responses.map { "\($0)".prefix(120) })" + (error.map { " then \($0)" } ?? "")
        }
    }

    /// An error reduced to what a test compares.
    enum ErrorSummary: Equatable {
        case bodyStructureSize(actual: Int, maximum: Int)
        case payloadTooLarge
        case parserError
        case other(String)

        init(_ error: any Error) {
            let error = (error as? IMAPDecoderError)?.parserError ?? error
            switch error {
            case let error as ExceededMaximumBodyStructureSizeError:
                self = .bodyStructureSize(actual: error.actualCount, maximum: error.maximumCount)
            case is ByteToMessageDecoderError.PayloadTooLargeError:
                self = .payloadTooLarge
            case is ParserError:
                self = .parserError
            default:
                self = .other("\(type(of: error)): \(error)")
            }
        }
    }

    static func chunks(_ bytes: [UInt8], readSize: Int) -> [[UInt8]] {
        stride(from: 0, to: bytes.count, by: readSize).map { Array(bytes[$0..<min($0 + readSize, bytes.count)]) }
    }

    /// Writes `text` to a client handler in reads of `readSize` bytes.
    static func readResponses(
        _ text: String,
        readSize: Int,
        parserOptions: ResponseParser.Options = ResponseParser.Options(),
        maximumBufferSize: Int = IMAPDefaults.responseLineLengthLimit
    ) -> Outcome {
        let channel = EmbeddedChannel(
            handler: IMAPClientHandler(parserOptions: parserOptions, maximumBufferSize: maximumBufferSize)
        )
        defer { _ = try? channel.finish() }
        var outcome = Outcome(responses: [], error: nil)
        func drain() {
            while let response = try? channel.readInbound(as: Response.self) {
                outcome.responses.append(response)
            }
        }
        for chunk in Self.chunks(Array(text.utf8), readSize: readSize) {
            do {
                try channel.writeInbound(ByteBuffer(bytes: chunk))
            } catch {
                drain()
                outcome.error = ErrorSummary(error)
                return outcome
            }
            drain()
        }
        return outcome
    }

    /// A multipart body with `count` text parts, about 75 bytes each.
    static func multipartBody(parts count: Int) -> String {
        let part = #"("TEXT" "PLAIN" ("CHARSET" "UTF-8") NIL NIL "7BIT" 1234 56 NIL NIL NIL NIL)"#
        return "(" + String(repeating: part, count: count) + #" "MIXED")"#
    }

    /// `(foo "aaaa")` of exactly `length` bytes: balanced, but not a valid body.
    static func malformedBody(length: Int) -> String {
        "(foo \"" + String(repeating: "a", count: length - 8) + "\")"
    }

    static func fetch(_ body: String) -> String {
        "* 1 FETCH (BODYSTRUCTURE \(body) UID 1)\r\n"
    }

    static let invalidFetch: [Response] = [
        .fetch(.start(1)),
        .fetch(.simpleAttribute(.body(.invalid, hasExtensionData: true))),
        .fetch(.simpleAttribute(.uid(1))),
        .fetch(.finish),
    ]

    static let defaultHardLimit = 2 * IMAPDefaults.responseLineLengthLimit
}

// MARK: - IMAPClientHandler

extension BodyStructureLimitTests {
    @Test("a BODYSTRUCTURE over the soft limit is invalid, in one read or many", arguments: [1_500, Int.max])
    func overSoftLimit(readSize: Int) {
        let body = Self.multipartBody(parts: 420)
        #expect(body.utf8.count > 30_000)
        let outcome = Self.readResponses(Self.fetch(body), readSize: readSize)
        #expect(outcome == Outcome(responses: Self.invalidFetch, error: nil))
    }

    @Test("a BODYSTRUCTURE over the hard limit fails, and so does every later read")
    func overHardLimit() throws {
        let atLimit = Self.readResponses(
            Self.fetch(Self.malformedBody(length: Self.defaultHardLimit)),
            readSize: 1_448
        )
        #expect(atLimit == Outcome(responses: Self.invalidFetch, error: nil))

        let channel = EmbeddedChannel(handler: IMAPClientHandler())
        defer { _ = try? channel.finish() }
        let bytes = Array(Self.fetch(Self.malformedBody(length: Self.defaultHardLimit + 1)).utf8)
        var firstError: (any Error)?
        for chunk in Self.chunks(bytes, readSize: 1_448) {
            do {
                try channel.writeInbound(ByteBuffer(bytes: chunk))
            } catch {
                firstError = error
                break
            }
        }
        let error = try #require(firstError)
        let expected = ErrorSummary.bodyStructureSize(actual: Self.defaultHardLimit + 1, maximum: Self.defaultHardLimit)
        #expect(ErrorSummary(error) == expected)
        #expect(error is IMAPDecoderError)
        // Final: the next read fails the same way without decoding.
        #expect(throws: (any Error).self) { try channel.writeInbound(ByteBuffer(string: "* 2 EXISTS\r\n")) }
    }

    @Test("maximumBufferSize sets both limits")
    func maximumBufferSizeSetsLimits() {
        // Soft just under 4 KiB, hard 8 KiB.
        let skipped = Self.readResponses(
            Self.fetch(Self.malformedBody(length: 6_000)),
            readSize: 1_500,
            maximumBufferSize: 4_096
        )
        #expect(skipped == Outcome(responses: Self.invalidFetch, error: nil))
        let failed = Self.readResponses(
            Self.fetch(Self.malformedBody(length: 9_000)),
            readSize: 1_500,
            maximumBufferSize: 4_096
        )
        #expect(failed.error == .bodyStructureSize(actual: 8_193, maximum: 8_192))
    }

    @Test("a soft limit equal to the buffer limit still leaves room for the attribute name")
    func softLimitAtBufferLimit() {
        let options = ResponseParser.Options(bodyStructureSizeLimit: 4_096)
        let outcome = Self.readResponses(
            Self.fetch(Self.malformedBody(length: 6_000)),
            readSize: 1,
            parserOptions: options,
            maximumBufferSize: 4_096
        )
        #expect(outcome == Outcome(responses: Self.invalidFetch, error: nil))
    }

    @Test("the headroom fits a BODYSTRUCTURE mid-FETCH followed by extra spaces")
    func softLimitAtBufferLimitMidFetch() {
        let options = ResponseParser.Options(bodyStructureSizeLimit: 4_096)
        let spaces = String(repeating: " ", count: 30)
        let outcome = Self.readResponses(
            "* 1 FETCH (UID 1 BODYSTRUCTURE\(spaces)\(Self.malformedBody(length: 6_000)))\r\n",
            readSize: 1,
            parserOptions: options,
            maximumBufferSize: 4_096
        )
        let expected: [Response] = [
            .fetch(.start(1)),
            .fetch(.simpleAttribute(.uid(1))),
            .fetch(.simpleAttribute(.body(.invalid, hasExtensionData: true))),
            .fetch(.finish),
        ]
        #expect(outcome == Outcome(responses: expected, error: nil))
    }

    @Test("maximumBufferSize overrides parserOptions.bufferLimit")
    func maximumBufferSizeWins() {
        let body = Self.multipartBody(parts: 40)
        #expect(body.utf8.count > 2_048)
        let outcome = Self.readResponses(
            Self.fetch(body),
            readSize: 1_000,
            parserOptions: ResponseParser.Options(bufferLimit: 1_024),
            maximumBufferSize: 8_192
        )
        #expect(outcome.error == nil)
        guard
            case .fetch(.simpleAttribute(.body(.valid(.multipart(let multipart)), _))) =
                outcome.responses.dropFirst().first
        else {
            Issue.record("expected a valid body: \(outcome)")
            return
        }
        #expect(multipart.parts.count == 40)
    }

    @Test("other long lines still exceed the buffer limit")
    func otherLongLines() {
        let subject = String(repeating: "a", count: IMAPDefaults.responseLineLengthLimit + 1)
        let envelope = Self.readResponses("* 1 FETCH (ENVELOPE (NIL \"\(subject)\"", readSize: 1_448)
        #expect(envelope.error == .payloadTooLarge)
        let spaces = String(repeating: " ", count: IMAPDefaults.responseLineLengthLimit + 1)
        let noBody = Self.readResponses("* 1 FETCH (BODY\(spaces)", readSize: 1_448)
        #expect(noBody.error == .payloadTooLarge)
    }
}

// MARK: - IMAPInputProcessor

extension BodyStructureLimitTests {
    static var smallOptions: ResponseParser.Options {
        ResponseParser.Options(bufferLimit: 1_024, bodyStructureSizeLimit: 256)
    }

    /// Feeds `bytes` in `readSize` reads, recording what is buffered after each.
    static func process(
        _ bytes: [UInt8],
        readSize: Int,
        options: ResponseParser.Options,
        maximumBufferSize: Int
    ) throws -> (responses: [ResponseOrContinuationRequest], buffered: [Int]) {
        let processor = IMAPInputProcessor(ResponseDecoder(options: options), maximumBufferSize: maximumBufferSize)
        var responses: [ResponseOrContinuationRequest] = []
        var buffered: [Int] = []
        for chunk in Self.chunks(bytes, readSize: readSize) {
            try processor.process(buffer: ByteBuffer(bytes: chunk)) { responses.append($0) }
            buffered.append(processor.bufferedByteCount)
        }
        return (responses, buffered)
    }

    @Test("skipping keeps the buffer bounded")
    func memoryBound() throws {
        let small = try Self.process(
            Array(Self.fetch(Self.malformedBody(length: 2_000)).utf8),
            readSize: 100,
            options: Self.smallOptions,
            maximumBufferSize: 1_024
        )
        #expect(small.responses == Self.invalidFetch.map { .response($0) })
        #expect(small.buffered.allSatisfy { $0 <= 256 + 100 + 32 }, "\(small.buffered)")
        // Once skipping starts, nothing is kept until the body ends.
        let firstEmpty = try #require(small.buffered.firstIndex(of: 0))
        #expect(small.buffered[firstEmpty...].allSatisfy { $0 == 0 }, "\(small.buffered)")

        let large = try Self.process(
            Array(Self.fetch(Self.malformedBody(length: 150_000)).utf8),
            readSize: 1_448,
            options: ResponseParser.Options(),
            maximumBufferSize: IMAPDefaults.responseLineLengthLimit
        )
        #expect(large.responses == Self.invalidFetch.map { .response($0) })
        let bound = IMAPDefaults.bodyStructureSizeLimit + 1_448
        #expect(large.buffered.allSatisfy { $0 <= bound }, "\(large.buffered.max() ?? 0)")
    }

    @Test("skipping one byte at a time makes progress")
    func oneByteReads() throws {
        let result = try Self.process(
            Array(Self.fetch(Self.malformedBody(length: 2_000)).utf8),
            readSize: 1,
            options: Self.smallOptions,
            maximumBufferSize: 1_024
        )
        #expect(result.responses == Self.invalidFetch.map { .response($0) })
    }

    @Test("ByteToMessageHandler skips too")
    func byteToMessageHandler() throws {
        let channel = EmbeddedChannel(handler: ByteToMessageHandler(ResponseDecoder(options: Self.smallOptions)))
        defer { _ = try? channel.finish() }
        for chunk in Self.chunks(Array(Self.fetch(Self.malformedBody(length: 2_000)).utf8), readSize: 100) {
            try channel.writeInbound(ByteBuffer(bytes: chunk))
        }
        var responses: [ResponseOrContinuationRequest] = []
        while let response = try channel.readInbound(as: ResponseOrContinuationRequest.self) {
            responses.append(response)
        }
        #expect(responses == Self.invalidFetch.map { .response($0) })
    }
}
