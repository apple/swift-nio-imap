// swift-tools-version:6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

// This package is deliberately kept separate from the root package so that the benchmark
// dependencies (ordo-one/benchmark and its transitive dependencies) are not resolved when
// somebody just builds the library.
//
// It requires Swift 6.3, which is newer than the library needs. From 6.3 ordo-one/benchmark counts
// allocations with ordo-one/malloc-interposer; earlier toolchains use jemalloc, which has to be
// installed separately and — more importantly — counts differently, so thresholds recorded on one
// backend are meaningless on the other. Requiring 6.3 keeps a single backend and no system
// dependency.

// Library under test: this tree by default. `IMAP_BASELINE_PATH=<pre-migration checkout>` measures
// that checkout instead and defines `IMAP_LEGACY_BUFFERS` to compile the matching half of each driver.
// Case names are the same on both sides, so `benchmark baseline compare` pairs them. See
// `dev/compare-dispatch-client.sh`.
//
// Only `IMAPCorpus`, `IMAPDispatchClient` and `IMAPByteBufferClient` are declared in that
// configuration. The rest of the suite names `IMAPOutputBuffer`, `IMAPBufferList` and the
// post-migration model, none of which exist on `main`, so it cannot compile there and there is
// nothing to gain by trying.
let baselinePath = Context.environment["IMAP_BASELINE_PATH"]
let libraryPath = baselinePath ?? "../.."

// Corpora, as wire bytes and wire text. Portable across both library versions on purpose: it names
// no type the migration changed, so the two configurations are fed byte-identical input.
var targets: [Target] = [
    .target(
        name: "IMAPCorpus",
        dependencies: [
            .product(name: "NIO", package: "swift-nio")
        ]
    ),
    // The before/after comparison for a client whose transport is `DispatchData` throughout. Its
    // drivers exist twice, selected by `IMAP_LEGACY_BUFFERS`.
    .executableTarget(
        name: "IMAPDispatchClient",
        dependencies: [
            "IMAPCorpus",
            .product(name: "NIOIMAP", package: "swift-nio-imap"),
            .product(name: "NIO", package: "swift-nio"),
            .product(name: "Benchmark", package: "benchmark"),
        ],
        path: "Benchmarks/IMAPDispatchClient",
        swiftSettings: baselinePath != nil ? [.define("IMAP_LEGACY_BUFFERS")] : [],
        plugins: [
            .plugin(name: "BenchmarkPlugin", package: "benchmark")
        ]
    ),
    // The same comparison for a client whose transport is `ByteBuffer` throughout, as a NIO `Channel`
    // client's is. Same two-way split, same `IMAP_LEGACY_BUFFERS` switch.
    .executableTarget(
        name: "IMAPByteBufferClient",
        dependencies: [
            "IMAPCorpus",
            .product(name: "NIOIMAP", package: "swift-nio-imap"),
            .product(name: "NIO", package: "swift-nio"),
            .product(name: "Benchmark", package: "benchmark"),
        ],
        path: "Benchmarks/IMAPByteBufferClient",
        swiftSettings: baselinePath != nil ? [.define("IMAP_LEGACY_BUFFERS")] : [],
        plugins: [
            .plugin(name: "BenchmarkPlugin", package: "benchmark")
        ]
    ),
]

if baselinePath == nil {
    targets += [
        // Corpora and drivers shared by the benchmark targets. Deliberately has no dependency
        // on `Benchmark`, so the same code can be driven from a plain executable or a test.
        .target(
            name: "IMAPBenchmarkSupport",
            dependencies: [
                "IMAPCorpus",
                .product(name: "NIOIMAP", package: "swift-nio-imap"),
                .product(name: "NIO", package: "swift-nio"),
            ]
        ),
        // A plain executable that runs one corpus a chosen number of times, for profiling under
        // Instruments. Not a benchmark target: it has no `Benchmark` dependency, so it runs outside
        // the malloc interposer and takes its iteration count as an argument rather than from a time
        // budget — both of which matter under the `Allocations` template.
        .executableTarget(
            name: "IMAPProfile",
            dependencies: [
                "IMAPBenchmarkSupport",
                .product(name: "NIOIMAP", package: "swift-nio-imap"),
                .product(name: "NIO", package: "swift-nio"),
            ]
        ),
        .executableTarget(
            name: "IMAPParsing",
            dependencies: [
                "IMAPBenchmarkSupport",
                .product(name: "NIOIMAP", package: "swift-nio-imap"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/IMAPParsing",
            plugins: [
                .plugin(name: "BenchmarkPlugin", package: "benchmark")
            ]
        ),
        .executableTarget(
            name: "IMAPEncoding",
            dependencies: [
                "IMAPBenchmarkSupport",
                .product(name: "NIOIMAP", package: "swift-nio-imap"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/IMAPEncoding",
            plugins: [
                .plugin(name: "BenchmarkPlugin", package: "benchmark")
            ]
        ),
        // `IMAPClientHandler` on an `EmbeddedChannel`: state machine, promises, and pipeline around the
        // encoder and parser.
        .executableTarget(
            name: "IMAPHandler",
            dependencies: [
                "IMAPCorpus",
                .product(name: "NIOIMAP", package: "swift-nio-imap"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/IMAPHandler",
            plugins: [
                .plugin(name: "BenchmarkPlugin", package: "benchmark")
            ]
        ),
    ]
}

let package = Package(
    name: "imap-performance-tester-example",
    platforms: [
        .macOS(.v26)
    ],
    dependencies: [
        .package(name: "swift-nio-imap", path: libraryPath),
        .package(url: "https://github.com/apple/swift-nio", from: "2.64.0"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
    ],
    targets: targets
)
