//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2025 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import NIOIMAPCore

struct ClientEncodingOptions {
    var userOptions: IMAPClientHandler.EncodingOptions
    var automatic: CommandEncodingOptions

    init(
        userOptions: IMAPClientHandler.EncodingOptions,
        automatic: CommandEncodingOptions = CommandEncodingOptions()
    ) {
        self.userOptions = userOptions
        self.automatic = automatic
    }

    var encodingOptions: CommandEncodingOptions {
        switch userOptions {
        case .automatic: return automatic
        case .fixed(let e): return e
        }
    }
}

extension ClientEncodingOptions {
    mutating func updateAutomaticOptions(
        response: Response
    ) {
        switch response {
        case .untagged(.capabilityData(let c)):
            self.updateAutomaticOptions(capabilities: c)
        case .untagged(.enableData(let c)):
            self.updateEnabledOptions(capabilities: c)
        case .tagged(let tagged):
            switch tagged.state {
            case .ok(let r), .no(let r), .bad(let r):
                switch r.code {
                case .capability(let c)?:
                    self.updateAutomaticOptions(capabilities: c)
                default:
                    break
                }
            }
        default:
            break
        }
    }

    /// Forgets everything learned from the server, for `.automatic` options.
    ///
    /// After `STARTTLS` capabilities learned over plaintext must not be trusted (RFC 3501 §6.2.1): an
    /// attacker may have altered them, e.g. to turn on `LITERAL+`.
    mutating func resetAutomaticOptions() {
        automatic = CommandEncodingOptions()
    }

    mutating func updateAutomaticOptions(
        capabilities: [Capability]
    ) {
        automatic = CommandEncodingOptions(capabilities: capabilities)
    }

    mutating func updateEnabledOptions(
        capabilities: [Capability]
    ) {
        automatic.updateEnabledOptions(capabilities: capabilities)
    }
}
