import Benchmark
import BinaryCodable
import Foundation

/// The shape of a message on the wire: a few identifiers and flags around one encrypted body.
struct Envelope: Codable, Equatable {
    var id: String
    var sender: UUID
    var recipient: UUID
    var createdAt: Date
    var kind: Kind
    var body: Data
    var signature: Data

    enum Kind: Codable, Equatable {
        case text
        case acknowledgement(Data)
    }

    init(bodySize: Int) {
        id = "5B0E3C1A-7D52-4B1F-9C55-0E4F6D3A2B10"
        sender = UUID(uuidString: "0D8E6F0A-3B63-4B8B-8E57-2F1E5C1B7A01")!
        recipient = UUID(uuidString: "0D8E6F0A-3B63-4B8B-8E57-2F1E5C1B7A02")!
        createdAt = Date(timeIntervalSinceReferenceDate: 800_000_000)
        kind = .text
        body = bytes(bodySize)
        signature = bytes(64)
    }
}

/// A signed one-time key as a device uploads them, a hundred at a time.
struct SignedKey: Codable, Equatable {
    var id: UUID
    var deviceId: UUID
    var data: Data
    var signature: Data
}

struct Member: Codable, Equatable {
    var name: String
    var isAdmin: Bool
    var isMuted: Bool
    var joined: Int
}

/// The same bytes on every run, so that two runs measure the same work.
func bytes(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
}

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = .init(
        metrics: [.wallClock, .instructions, .mallocCountTotal],
        warmupIterations: 5,
        maxDuration: .seconds(1)
    )

    /// One encode and one decode benchmark for `value`. The round trip is checked before measuring.
    func pair<Value: Codable & Equatable & Sendable>(_ name: String, scale: BenchmarkScalingFactor, _ value: Value) {
        guard let encoded = try? BinaryEncoder().encode(value),
              (try? BinaryDecoder().decode(Value.self, from: encoded)) == value
        else { fatalError("\(name) does not survive a round trip") }

        Benchmark("Encode \(name)", configuration: .init(scalingFactor: scale)) { benchmark in
            for _ in benchmark.scaledIterations { blackHole(try BinaryEncoder().encode(value)) }
        }
        Benchmark("Decode \(name)", configuration: .init(scalingFactor: scale)) { benchmark in
            for _ in benchmark.scaledIterations { blackHole(try BinaryDecoder().decode(Value.self, from: encoded)) }
        }
    }

    pair("message, 3 KB body", scale: .kilo, Envelope(bodySize: 3_000))
    pair("message, 256 KB body", scale: .one, Envelope(bodySize: 256 * 1_024))
    pair("100 one-time keys", scale: .one, (0..<100).map { _ in
        SignedKey(id: UUID(), deviceId: UUID(), data: bytes(1_600), signature: bytes(64))
    })
    pair("500 channel members", scale: .one, (0..<500).map {
        Member(name: "member\($0)", isAdmin: $0 == 0, isMuted: false, joined: $0)
    })
}
