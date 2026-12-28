// swift-tools-version: 6.2

import PackageDescription

// A package of its own, so that nothing that uses BinaryCodable ever downloads the benchmark tool.
// Benchmarks/README.md says how to run it.
let package = Package(
    name: "Benchmarks",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "binary-codable", path: ".."),
        .package(url: "https://github.com/ordo-one/benchmark.git", from: "1.47.0"),
    ],
    targets: [
        .executableTarget(
            name: "BinaryCodableBenchmarks",
            dependencies: [
                .product(name: "BinaryCodable", package: "binary-codable"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/BinaryCodableBenchmarks",
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
