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

@testable import IMAPCommands
import NIO
import Testing

/// What the outbound task's failure does to the connection. No sockets: `IMAPConnection` suites
/// cover the wiring.
@Suite("Outbound close reason")
enum CloseReasonTests {
    /// `IMAPClientHandler` closes right after firing a fault, so a write racing it fails with
    /// `ioOnClosedChannel`. Recording that would hide the fault the inbound side reports.
    @Test static func closedChannelLeavesTheReasonToInbound() {
        #expect(IMAPConnection.closeReason(forOutboundError: ChannelError.ioOnClosedChannel) == nil)
    }

    @Test static func otherErrorsFailTheConnection() {
        let reason = IMAPConnection.closeReason(forOutboundError: ChannelError.alreadyClosed)
        guard case .failed(let error as ChannelError) = reason else {
            Issue.record("Expected .failed, got \(reason as Any).")
            return
        }
        #expect(error == .alreadyClosed)
    }
}
