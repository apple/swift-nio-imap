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

import Benchmark
import IMAPCorpus
import NIO
import NIOIMAP

// `IMAPClientHandler` on an `EmbeddedChannel`: the state machine, promise handling, and pipeline hops
// around the encoder and parser that the other targets measure on their own. Baseline for #858.
//
// One channel per case, reused across iterations, so the numbers are steady state. Only the handler's
// own work is measured: draining the channel and completing the command happen outside the window.
let benchmarks: @Sendable () -> Void = {
    let thresholds: [BenchmarkMetric: BenchmarkThresholds] = [
        .wallClock: .relaxed,
        .throughput: .relaxed,
        .peakMemoryResidentDelta: .relaxed,
        .mallocCountTotal: BenchmarkThresholds(relative: [.p90: 1.0]),
        .mallocBytesCount: BenchmarkThresholds(relative: [.p90: 1.0]),
        .objectAllocCount: BenchmarkThresholds(relative: [.p90: 1.0]),
        .retainCount: BenchmarkThresholds(relative: [.p90: 1.0]),
        .releaseCount: BenchmarkThresholds(relative: [.p90: 1.0]),
        .retainReleaseDelta: BenchmarkThresholds(relative: [.p90: 1.0]),
    ]

    Benchmark.defaultConfiguration = .init(
        metrics: [
            .wallClock,
            .throughput,
            .mallocCountTotal,
            .mallocBytesCount,
            .peakMemoryResidentDelta,
        ] + .arc,
        warmupIterations: 1,
        scalingFactor: .one,
        maxDuration: .seconds(3),
        maxIterations: 10_000,
        thresholds: thresholds
    )

    // One `A1 NOOP` written and flushed: `write` → state machine → encoder → `context.write`, then
    // `flush`. Its `A1 OK` is fed outside the window, so the tag is free for the next iteration.
    let noop = IMAPClientHandler.Message.part(.tagged(.init(tag: "A1", command: .noop)))
    let noopCompletion = ByteBuffer(string: "A1 OK done\r\n")
    let writeFixture = Fixture()
    Benchmark("client-handler.write.noop") { benchmark in
        let channel = writeFixture.channel
        benchmark.startMeasurement()
        let written = channel.writeAndFlush(noop)
        benchmark.stopMeasurement()
        blackHole(written)
        writeFixture.drainOutbound()
        try! channel.writeInbound(noopCompletion)
    }

    // A flag sync: 1,000 light FETCH responses and the tagged completion, arriving in 16 KiB reads and
    // forwarded one event per attribute. The command is written outside the window.
    let fetch = IMAPClientHandler.Message.part(
        .tagged(.init(tag: "A001", command: .uidFetch(.set(.all), [.flags], [])))
    )
    let sweepReads = ResponseCorpus.sweepBytes().chunks(ofSize: 16_384)
    let readFixture = Fixture()
    Benchmark("client-handler.read.fetch-stream") { benchmark in
        let channel = readFixture.channel
        channel.writeAndFlush(fetch, promise: nil)
        readFixture.drainOutbound()
        readFixture.sink.count = 0
        benchmark.startMeasurement()
        for read in sweepReads {
            try! channel.writeInbound(read)
        }
        benchmark.stopMeasurement()
        precondition(
            readFixture.sink.count == ResponseCorpus.expectedSweepEventCount(),
            "forwarded \(readFixture.sink.count) responses, expected \(ResponseCorpus.expectedSweepEventCount())"
        )
    }
}

/// An `IMAPClientHandler` on an `EmbeddedChannel`, followed by a sink.
///
/// Built on first use rather than at registration, so the channel lives on the thread that runs the
/// benchmark: `EmbeddedEventLoop` is confined to one thread.
private final class Fixture {
    private var _channel: EmbeddedChannel?
    let sink = ResponseSink()

    var channel: EmbeddedChannel {
        if let channel = self._channel {
            return channel
        }
        let channel = EmbeddedChannel()
        try! channel.pipeline.syncOperations.addHandlers([IMAPClientHandler(), self.sink])
        self._channel = channel
        return channel
    }

    /// Drops what the handler wrote, so the channel's outbound buffer does not grow.
    func drainOutbound() {
        while let buffer = try! self.channel.readOutbound(as: ByteBuffer.self) {
            blackHole(buffer)
        }
    }
}

/// Counts forwarded responses and drops them, so the channel's inbound buffer does not grow.
private final class ResponseSink: ChannelInboundHandler {
    typealias InboundIn = Response

    var count = 0

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        self.count += 1
    }
}
