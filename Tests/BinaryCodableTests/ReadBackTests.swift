//
//  ReadBackTests.swift
//  binary-codable
//
//  Shapes that were written one way and read another: an optional `Data` or `UUID`
//  inside an array or a dictionary, and a container asked for by key and read later.
//

import Foundation
import Testing
@testable import BinaryCodable

@Suite("Reading back what was written")
struct ReadBackTests {
    /// Coded by hand, with nested containers that are read after the call that returned them.
    struct Manual: Codable, Equatable {
        var words: [UInt16] = [1, 2, 3]
        var names: [String] = ["a", "b"]
        var maybe: [Data?] = [nil, Data([1, 2])]
        var last = 9
        enum Key: CodingKey { case words, names, maybe, inner, value, last, missing }
        init() {}
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            // Asked for in another order than written, and read in turns.
            var names = try container.nestedUnkeyedContainer(forKey: .names)
            var words = try container.nestedUnkeyedContainer(forKey: .words)
            self.names = []; self.words = []
            #expect(words.count == 3)
            while !words.isAtEnd {
                self.words.append(try words.decode(UInt16.self))
                if !names.isAtEnd { self.names.append(try names.decode(String.self)) }
            }
            maybe = try container.decode([Data?].self, forKey: .maybe)
            let inner = try container.nestedContainer(keyedBy: Key.self, forKey: .inner)
            #expect(try inner.decode(Int.self, forKey: .value) == 5)
            last = try container.decode(Int.self, forKey: .last)
            #expect(throws: DecodingError.self) { _ = try container.nestedUnkeyedContainer(forKey: .missing) }
        }
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: Key.self)
            var words = container.nestedUnkeyedContainer(forKey: .words)
            for word in self.words { try words.encode(word) }
            var names = container.nestedUnkeyedContainer(forKey: .names)
            for name in self.names { try names.encode(name) }
            try container.encode(maybe, forKey: .maybe)
            var inner = container.nestedContainer(keyedBy: Key.self, forKey: .inner)
            try inner.encode(5, forKey: .value)
            try container.encode(last, forKey: .last)
        }
    }

    struct Priced: Codable, Equatable {
        var price = Decimal(string: "12345.678")!
        var after = 7
        var prices = [Decimal(1), Decimal(string: "-0.5")!]
        var maybe: Decimal? = Decimal(3)
        var set = IndexSet([1, 2, 9])
    }

    private func readsBack<T: Codable & Equatable>(_ value: T, _ name: String = "\(T.self)") {
        do {
            let read = try BinaryDecoder().decode(T.self, from: BinaryEncoder().encode(value))
            #expect(read == value, "\(name)")
        } catch {
            Issue.record("\(name): \(error)")
        }
    }

    @Test("Optional data and identifiers in arrays and dictionaries")
    func optionalDataAndIdentifiers() {
        let id = UUID()
        readsBack([Data([7]), nil, Data(), Data(repeating: 1, count: 300)] as [Data?])
        readsBack([id, nil, UUID()] as [UUID?])
        readsBack(["a": Data([1]), "b": nil, "c": Data()] as [String: Data?])
        readsBack(["a": id, "b": nil] as [String: UUID?])
        readsBack(["a": [Data([1]), nil]] as [String: [Data?]])
        readsBack([["a": Data([1])], [:]] as [[String: Data?]])
        readsBack([[Data([1]), nil], []] as [[Data?]])
        readsBack(Set([id]) as Set<UUID?>)
    }

    @Test("Every other optional leaf type still reads back, in arrays and dictionaries")
    func otherOptionals() {
        readsBack(["a", nil, ""] as [String?]); readsBack([true, nil, false] as [Bool?])
        readsBack([-1, nil] as [Int?]); readsBack([-8, nil, 8] as [Int8?]); readsBack([-16, nil] as [Int16?])
        readsBack([-32, nil] as [Int32?]); readsBack([-64, nil] as [Int64?]); readsBack([5, nil] as [UInt?])
        readsBack([8, nil, 255] as [UInt8?]); readsBack([16, nil] as [UInt16?]); readsBack([32, nil] as [UInt32?])
        readsBack([UInt64.max, nil] as [UInt64?]); readsBack([1.5, nil] as [Double?]); readsBack([2.5, nil] as [Float?])
        readsBack(["a": "x", "b": nil] as [String: String?]); readsBack(["a": 1, "b": nil] as [String: Int?])
        readsBack(["a": true, "b": nil] as [String: Bool?]); readsBack(["a": 1.5, "b": nil] as [String: Double?])
        readsBack(["a": 7, "b": nil] as [String: UInt8?]); readsBack(["a": UInt64.max, "b": nil] as [String: UInt64?])
        readsBack(["a": 2.5, "b": nil] as [String: Float?]); readsBack(["a": -3, "b": nil] as [String: Int16?])
    }

    @Test("Containers asked for by key and read afterwards")
    func nestedContainers() {
        readsBack(Manual())
        readsBack([Manual(), Manual()])
        readsBack(Decimal(12345)); readsBack(Decimal(string: "-123456789012345678901234567890.123456789")!)
        readsBack(Priced()); readsBack([Priced()]); readsBack(["a": Priced()])
        readsBack(IndexSet([1, 2, 9])); readsBack(IndexSet())
    }

    @Test("A container read later stays inside its own bytes")
    func nestedContainerIsBounded() throws {
        struct Greedy: Decodable {
            init(from decoder: Decoder) throws {
                enum Key: CodingKey { case words }
                var words = try decoder.container(keyedBy: Key.self).nestedUnkeyedContainer(forKey: .words)
                for _ in 0..<4 { _ = try words.decode(UInt16.self) }
            }
        }
        var encoded = [UInt8](try BinaryEncoder().encode(Manual()))
        let name = Array("\(Manual.self)".utf8)
        let nameLength = encoded[5..<9].reversed().reduce(0) { $0 << 8 | Int($1) }
        // The same bytes under a type whose reader asks for one element more than there are.
        let body = encoded.dropFirst(9 + nameLength)
        encoded = Array(encoded.prefix(5)) + [UInt8(name.count), 0, 0, 0] + name + body
        _ = try BinaryDecoder().decode(Manual.self, from: Data(encoded))
        let greedyName = Array("Greedy".utf8)
        let greedy = Array(encoded.prefix(5)) + [UInt8(greedyName.count), 0, 0, 0] + greedyName + body
        #expect(throws: DecodingError.self) { _ = try BinaryDecoder().decode(Greedy.self, from: Data(greedy)) }
    }
}
