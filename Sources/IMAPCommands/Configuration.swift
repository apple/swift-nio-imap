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

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import NIOIMAP
import NIOSSL

extension IMAPConnection {
    /// Configuration for an IMAP server connection.
    public struct Configuration: Sendable {
        /// The server endpoint to connect to.
        public var endpoint: Endpoint

        /// The network endpoint for an IMAP server.
        public enum Endpoint: Equatable, Sendable {
            case hostname(String, port: UInt16)
            case unixDomainSocket(path: String)
        }

        /// Whether and how the connection uses TLS.
        public var tls: TLS

        /// Whether and how a connection uses TLS.
        public enum TLS: Sendable {
            /// The connection doesn't use TLS.
            case disabled
            /// The connection speaks TLS from the start, with these settings, as on port 993.
            ///
            /// ``IMAPConnection/Configuration/defaultTLSConfiguration`` gives the platform's trust
            /// roots, full certificate verification, and TLS 1.3 or later. Start from it to trust a
            /// private certificate authority or to present a client certificate.
            case implicit(TLSConfiguration)
        }

        /// The TLS settings used unless others are given: `TLSConfiguration.makeClientConfiguration()`
        /// with `minimumTLSVersion` set to `.tlsv13`.
        public static var defaultTLSConfiguration: TLSConfiguration {
            var configuration = TLSConfiguration.makeClientConfiguration()
            configuration.minimumTLSVersion = .tlsv13
            return configuration
        }

        /// Controls connection-level debug logging.
        public enum Logging: Hashable, Sendable {
            /// Does not trace channel events.
            case noLogging
            /// Traces every channel event to the task-local logger at the `.trace` level.
            ///
            /// - Warning: The traces include the data read and written, so they carry message
            ///   content and the commands sent to the server — including credentials. This is
            ///   for local debugging; do not enable it where the log stream is collected or
            ///   shipped off the device.
            case logging
        }

        /// The logging mode for the connection.
        ///
        /// This only controls the low-level channel-event tracing described by ``Logging``. It is
        /// independent of the connection's own lifecycle diagnostics, which are always emitted to
        /// the task-local logger at `.debug` and `.trace`.
        public var logging: Logging

        /// How long commands sent before the server's `BYE` may wait for their tagged response.
        ///
        /// `BYE` ends the session. Commands already sent can still complete, e.g. `LOGOUT`, whose
        /// tagged `OK` follows `BYE`. The connection closes once none are pending, or when this
        /// period ends; commands still pending then fail with
        /// ``IMAPConnection/Error/serverSentBye(_:)``.
        public var byeGracePeriod: Duration

        /// The ``byeGracePeriod`` used unless another is given: 5 seconds.
        public static var defaultByeGracePeriod: Duration { .seconds(5) }

        public init(
            endpoint: Endpoint,
            tls: TLS,
            logging: Logging,
            byeGracePeriod: Duration = defaultByeGracePeriod
        ) {
            self.endpoint = endpoint
            self.tls = tls
            self.logging = logging
            self.byeGracePeriod = byeGracePeriod
        }
    }
}

extension IMAPConnection.Configuration: Equatable {}

extension IMAPConnection.Configuration.TLS: Equatable {
    /// `TLSConfiguration` isn't `Equatable`; its settings are compared with
    /// `TLSConfiguration.bestEffortEquals(_:)`.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.disabled, .disabled): true
        case (.implicit(let l), .implicit(let r)): l.bestEffortEquals(r)
        case (.disabled, _), (.implicit, _): false
        }
    }
}

extension IMAPConnection.Configuration {
    public init(
        hostname: String,
        port: UInt16,
        tls: TLS,
        logging: Logging,
        byeGracePeriod: Duration = defaultByeGracePeriod
    ) {
        self.init(
            endpoint: .hostname(hostname, port: port),
            tls: tls,
            logging: logging,
            byeGracePeriod: byeGracePeriod
        )
    }
}

extension IMAPConnection.Configuration.Endpoint {
    /// The hostname if this endpoint uses a hostname connection, or `nil` for UNIX domain sockets.
    public var hostname: String? {
        switch self {
        case .hostname(let host, port: _): host
        case .unixDomainSocket: nil
        }
    }
}

extension IMAPConnection.Configuration {
    init(
        hostname: String,
        port: UInt16,
        logging: Logging
    ) {
        self.init(
            hostname: hostname,
            port: port,
            tls: port == 993 ? .implicit(Self.defaultTLSConfiguration) : .disabled,
            logging: logging
        )
    }

    /// Creates a configuration by parsing an RFC 5092 IMAP URL or a hostname with optional port.
    ///
    /// - Throws: ``ParseServerTextError`` if `serverText` is neither a hostname with an optional
    ///   `:port` suffix nor a valid `imap:` URL.
    public init(
        serverText: String,
        logging: Logging
    ) throws(ParseServerTextError) {
        if let c = Self(hostnameAndPortText: serverText, logging: logging) {
            self = c
            return
        }
        guard let url = URL(string: serverText), let scheme = url.scheme else {
            throw ParseServerTextError(description: "Unable to parse server '\(serverText)'.")
        }
        guard scheme == "imap" else {
            throw ParseServerTextError(description: "Server is invalid or URL is not an IMAP URL '\(serverText)'.")
        }
        guard let hostname = url.host else {
            throw ParseServerTextError(description: "Invalid hostname in IMAP URL '\(serverText)'.")
        }
        if let p = url.port {
            guard let port = UInt16(exactly: p) else {
                throw ParseServerTextError(description: "Invalid port '\(p)' in IMAP URL.")
            }
            self.init(hostname: hostname, port: port, logging: logging)
        } else {
            self.init(hostname: hostname, port: 993, logging: logging)
        }
    }

    /// Creates a configuration from a hostname with an optional `:port` suffix.
    ///
    /// Returns `nil` if the text is not a hostname (optionally followed by a port), in which
    /// case ``init(serverText:logging:)`` falls back to parsing the text as an IMAP URL.
    private init?(hostnameAndPortText text: String, logging: Logging) {
        if let colon = text.firstIndex(of: ":") {
            let hostname = text[..<colon]
            guard
                Self.isValidHostname(hostname),
                let portNumber = UInt64(text[text.index(after: colon)...]),
                let port = UInt16(exactly: portNumber)
            else { return nil }
            self.init(hostname: String(hostname), port: port, logging: logging)
        } else {
            guard Self.isValidHostname(text) else { return nil }
            self.init(hostname: text, port: 993, tls: .implicit(Self.defaultTLSConfiguration), logging: logging)
        }
    }

    /// Whether the text is a non-empty, dot-separated list of valid hostname labels.
    private static func isValidHostname(_ text: some StringProtocol) -> Bool {
        guard !text.isEmpty else { return false }
        return text.split(separator: ".", omittingEmptySubsequences: false)
            .allSatisfy { isValidHostnameLabel($0) }
    }

    /// Whether the text is a valid hostname label, i.e. non-empty, made up of ASCII letters,
    /// digits, and hyphens, and neither starting nor ending with a hyphen.
    private static func isValidHostnameLabel(_ label: some StringProtocol) -> Bool {
        guard
            !label.isEmpty,
            label.utf8.allSatisfy({ $0.isHostnameLabelByte })
        else { return false }
        return (label.first != "-") && (label.last != "-")
    }

    /// An error indicating the server text could not be parsed into a valid configuration.
    public struct ParseServerTextError: Swift.Error, Sendable, CustomStringConvertible {
        /// Which part of the server text could not be parsed.
        public var description: String

        /// Creates an error with the given message.
        public init(description: String) {
            self.description = description
        }
    }
}

// MARK: -

extension UInt8 {
    /// Whether this is an ASCII letter, digit, or hyphen.
    fileprivate var isHostnameLabelByte: Bool {
        switch self {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): true
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): true
        case UInt8(ascii: "a")...UInt8(ascii: "z"): true
        case UInt8(ascii: "-"): true
        default: false
        }
    }
}
