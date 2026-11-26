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
import OrderedCollections
import Testing

/// `body` strings of an exact length, from the opening `(` through the closing `)`.
///
/// The size limits are on that length, so boundary tests need bodies that hit it to the byte.
enum BodyStructureCorpus {
    private static let validPrefix = #"("TEXT" "PLAIN" ("X" ""#
    private static let validSuffix = #"") NIL NIL "7BIT" 1 1)"#

    /// A valid single-part body, padded through a quoted parameter value.
    ///
    /// For example, `("TEXT" "PLAIN" ("X" "aaaa") NIL NIL "7BIT" 1 1)`.
    static func validBody(length: Int, pad: String = "a") -> String {
        let padLength = length - validPrefix.utf8.count - validSuffix.utf8.count
        precondition(padLength >= 0, "a valid body is at least \(length - padLength) bytes")
        let body = validPrefix + Self.padding(pad, length: padLength) + validSuffix
        precondition(body.utf8.count == length)
        return body
    }

    /// What ``validBody(length:pad:)`` parses to.
    static func validBodyValue(length: Int, pad: String = "a") -> BodyStructure {
        let padLength = length - validPrefix.utf8.count - validSuffix.utf8.count
        return .singlepart(
            .init(
                kind: .text(.init(mediaSubtype: "PLAIN", lineCount: 1)),
                fields: .init(
                    parameters: ["X": Self.padding(pad, length: padLength)],
                    id: nil,
                    contentDescription: nil,
                    encoding: .sevenBit,
                    octetCount: 1
                )
            )
        )
    }

    /// A balanced body that `parseBody` rejects: `(foo "aaaa")`.
    static func malformedBody(length: Int) -> String {
        let prefix = #"(foo ""#
        let suffix = #"")"#
        let body = prefix + Self.padding("a", length: length - prefix.utf8.count - suffix.utf8.count) + suffix
        precondition(body.utf8.count == length)
        return body
    }

    /// A valid body whose parameter value is a literal starting with `payload`, padded with `x`.
    ///
    /// For example, `("TEXT" "PLAIN" ("X" {6}\r\n)("{xx) NIL NIL "7BIT" 1 1)`.
    static func literalBody(length: Int, payload: String = "") -> String {
        let prefix = #"("TEXT" "PLAIN" ("X" "#
        let suffix = #") NIL NIL "7BIT" 1 1)"#
        // `{` `}` CR LF
        let fixed = prefix.utf8.count + suffix.utf8.count + 4
        for digits in 1...9 {
            let literalLength = length - fixed - digits
            guard literalLength >= payload.utf8.count, String(literalLength).count == digits else { continue }
            let literal = payload + String(repeating: "x", count: literalLength - payload.utf8.count)
            let body = prefix + "{\(literalLength)}\r\n" + literal + suffix
            precondition(body.utf8.count == length)
            return body
        }
        preconditionFailure("no literal body of \(length) bytes")
    }

    /// `(` and then `a`s: a body that never ends.
    static func unterminatedBody(length: Int) -> String {
        "(" + String(repeating: "a", count: length - 1)
    }

    /// `pad` repeated and cut to `length` bytes.
    private static func padding(_ pad: String, length: Int) -> String {
        let bytes = Array(pad.utf8)
        return String(decoding: (0..<length).map { bytes[$0 % bytes.count] }, as: UTF8.self)
    }
}

extension ResponseParser.Options {
    /// Options with small limits, so boundary tests stay fast: soft 256, hard 2 × 1024.
    static var small: Self {
        Self(bufferLimit: 1024, bodyStructureSizeLimit: 256)
    }
}
