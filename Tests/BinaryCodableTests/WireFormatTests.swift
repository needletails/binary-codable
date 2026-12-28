//
//  WireFormatTests.swift
//  binary-codable
//

import Foundation
import Testing
@testable import BinaryCodable

/// The bytes these values have always been encoded as. Stored records and peers
/// on older versions depend on them, so a change here breaks both.
@Suite("Wire format")
struct WireFormatTests {
    enum Shade: String, Codable, Equatable { case light, dark }
    enum Level: UInt8, Codable, Equatable { case low = 1, high = 9 }
    enum Event: Codable, Equatable { case joined(name: String, at: Int), left, sent(Data?) }

    struct Inner: Codable, Equatable {
        var name: String
        var note: String?
        var data: Data?
        var id: UUID?
    }

    struct Wrapper: Codable, Equatable {
        var value: Double
        init(value: Double) { self.value = value }
        init(from decoder: Decoder) throws { value = try decoder.singleValueContainer().decode(Double.self) }
        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(value)
        }
    }

    struct Everything: Codable, Equatable {
        var data = Data([1, 2, 3])
        var uuid = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!
        var string = "héllo"
        var bool = true
        var int = -5, int8 = Int8(-8), int16 = Int16(-16), int32 = Int32(-32), int64 = Int64(-64)
        var uint = UInt(5), uint8 = UInt8(8), uint16 = UInt16(16), uint32 = UInt32(32), uint64 = UInt64.max
        var double = 1.5, float = Float(2.5)
        var date = Date(timeIntervalSinceReferenceDate: 1_000.25)
        var url = URL(string: "https://example.com/a?b=c")!
        var graphics = CGFloat(3.25)
        var shade = Shade.dark
        var level = Level.high
        var event = Event.joined(name: "a", at: 3)
        var inner = Inner(name: "i", note: nil, data: Data([9]), id: nil)
        var wrapper = Wrapper(value: 7.5)
        var someInner: Inner? = Inner(name: "j", note: "n", data: nil, id: nil)
        var noInner: Inner? = nil
        var someInt: Int? = 4
        var noInt: Int? = nil
        var someShade: Shade? = .light
        var someDate: Date? = Date(timeIntervalSinceReferenceDate: 2)
        var ints = [1, 2, 3]
        var int8s: [Int8] = [-1, 1]
        var bytes: [UInt8] = [1, 2]
        var floats: [Float] = [0.5]
        var optionals: [Int?] = [1, nil, 3]
        var optionalInner: [Inner?] = [Inner(name: "k", note: nil, data: nil, id: nil), nil]
        var nested = [["a"], [], ["b", "c"]]
        var datas = [Data(), Data([4])]
        var dates = [Date(timeIntervalSinceReferenceDate: 3)]
        var shades: [Shade] = [.dark, .light]
        var events: [Event] = [.left, .sent(nil), .sent(Data([5]))]
        var inners = [Inner(name: "l", note: "m", data: Data(), id: nil)]
        var map = ["k": 1]
        var innerMap = ["k": Inner(name: "v", note: nil, data: nil, id: nil)]
        var optionalMap: [String: Int?] = ["n": nil]
        var numbered = [3: "x"]
    }

    private func hex<T: Codable & Equatable>(_ value: T) throws -> String {
        let encoded = try BinaryEncoder().encode(value)
        let read = try BinaryDecoder().decode(T.self, from: encoded)
        #expect(read == value)
        return try encodedHex(value)
    }

    private func encodedHex<T: Encodable>(_ value: T) throws -> String {
        // Past the header: version, magic and the type's name, which differs by platform
        // (`Foundation.Data` on Apple, `FoundationEssentials.Data` on Linux).
        let encoded = [UInt8](try BinaryEncoder().encode(value))
        let nameLength = encoded[5..<9].reversed().reduce(0) { $0 << 8 | Int($1) }
        return encoded.dropFirst(9 + nameLength).map { String(format: "%02x", $0) }.joined()
    }

    private func samples() throws -> [(String, String)] {
        [
            ("everything", try hex(Everything())),
            ("data", try hex(Data([1, 2]))), ("uuid", try hex(Everything().uuid)), ("string", try hex("s")),
            ("bool", try hex(false)), ("int", try hex(-1)), ("uint8", try hex(UInt8(200))), ("float", try hex(Float(1.25))),
            ("date", try hex(Everything().date)), ("url", try hex(Everything().url)), ("decimal", try encodedHex(Decimal(12345))),
            ("graphics", try hex(CGFloat(1.5))), ("shade", try hex(Shade.dark)), ("level", try hex(Level.low)),
            ("event", try hex(Event.sent(Data([1])))), ("wrapper", try hex(Wrapper(value: 2))),
            ("some int", try hex(Int?.some(3))), ("no int", try hex(Int?.none)),
            ("some data", try hex(Data?.some(Data([3])))), ("some inner", try hex(Everything().someInner)),
            ("optional data", try encodedHex([Data([7]), nil] as [Data?])), ("optionals", try hex(Everything().optionals)), ("inners", try hex(Everything().inners)),
        ]
    }

    @Test("Every value shape keeps its bytes")
    func bytesAreUnchanged() throws {
        for (name, bytes) in try samples() {
            #expect(bytes == Self.recorded[name], "\(name) is now \(bytes)")
        }
    }

    static let recorded: [String: String] = [
        "bool": "00",
        "data": "020000000102",
        "date": "0000000000428f40",
        "decimal": "05000000080000006578706f6e656e7409000000010000000000000000060000006c656e677468090000000101000000000000000a00000069734e65676174697665020000000100090000006973436f6d70616374020000000101080000006d616e74697373614c00000008000000013930000000000000010000000000000000010000000000000000010000000000000000010000000000000000010000000000000000010000000000000000010000000000000000",
        "event": "010000000400000073656e741400000001000000020000005f3006000000010100000001",
        "everything": "2d00000004000000646174610800000001030000000102030400000075756964110000000100112233445566778899aabbccddeeff06000000737472696e670b000000010600000068c3a96c6c6f04000000626f6f6c02000000010103000000696e740900000001fbffffffffffffff04000000696e74380900000001f8ffffffffffffff05000000696e7431360900000001f0ffffffffffffff05000000696e7433320900000001e0ffffffffffffff05000000696e7436340900000001c0ffffffffffffff0400000075696e74090000000105000000000000000500000075696e7438090000000108000000000000000600000075696e743136090000000110000000000000000600000075696e743332090000000120000000000000000600000075696e7436340900000001ffffffffffffffff06000000646f75626c650900000001000000000000f83f05000000666c6f6174050000000100002040040000006461746509000000010000000000428f400300000075726c3300000001010000000800000072656c61746976651e000000011900000068747470733a2f2f6578616d706c652e636f6d2f613f623d6308000000677261706869637309000000010000000000000a400500000073686164650900000001040000006461726b050000006c6576656c09000000010900000000000000050000006576656e743c0000000101000000060000006a6f696e65642900000002000000040000006e616d65060000000101000000610200000061740900000001030000000000000005000000696e6e6572340000000103000000040000006e616d65060000000101000000690400000064617461060000000101000000090200000069640100000000070000007772617070657209000000010000000000001e4009000000736f6d65496e6e6572410000000104000000040000006e616d650600000001010000006a040000006e6f74650600000001010000006e040000006461746101000000000200000069640100000000070000006e6f496e6e6572010000000007000000736f6d65496e740900000001040000000000000009000000736f6d6553686164650a00000001050000006c6967687408000000736f6d65446174650900000001000000000000004004000000696e747320000000010300000001010000000000000001020000000000000001030000000000000005000000696e74387317000000010200000001ffffffffffffffff01010000000000000005000000627974657317000000010200000001010000000000000001020000000000000006000000666c6f6174730a0000000101000000010000003f090000006f7074696f6e616c73180000000103000000010100000000000000000103000000000000000d0000006f7074696f6e616c496e6e65723500000001020000000103000000040000006e616d650600000001010000006b04000000646174610100000000020000006964010000000000060000006e657374656426000000010300000001010000000101000000610100000000010200000001010000006201010000006305000000646174617310000000010200000001000000000101000000040500000064617465730e00000001010000000100000000000008400600000073686164657318000000010200000001040000006461726b01050000006c69676874060000006576656e74735f00000001030000000101000000040000006c656674040000000000000001010000000400000073656e740f00000001000000020000005f30010000000001010000000400000073656e741400000001000000020000005f300600000001010000000506000000696e6e6572734a00000001010000000104000000040000006e616d650600000001010000006c040000006e6f74650600000001010000006d04000000646174610500000001000000000200000069640100000000030000006d6170170000000101000000010000006b0900000001010000000000000008000000696e6e65724d61703d0000000101000000010000006b2f0000000103000000040000006e616d65060000000101000000760400000064617461010000000002000000696401000000000b0000006f7074696f6e616c4d61700f0000000101000000010000006e0100000000080000006e756d6265726564140000000101000000010000003306000000010100000078",
        "float": "0000a03f",
        "graphics": "000000000000f83f",
        "inners": "010000000104000000040000006e616d650600000001010000006c040000006e6f74650600000001010000006d04000000646174610500000001000000000200000069640100000000",
        "int": "ffffffffffffffff",
        "level": "0100000000000000",
        "no int": "",
        "optional data": "02000000010100000001070000000000000000",
        "optionals": "0300000001010000000000000000010300000000000000",
        "shade": "040000006461726b",
        "some data": "0100000003",
        "some inner": "04000000040000006e616d650600000001010000006a040000006e6f74650600000001010000006e040000006461746101000000000200000069640100000000",
        "some int": "0300000000000000",
        "string": "0100000073",
        "uint8": "c800000000000000",
        "url": "010000000800000072656c61746976651e000000011900000068747470733a2f2f6578616d706c652e636f6d2f613f623d63",
        "uuid": "2400000030303131323233332d343435352d363637372d383839392d414142424343444445454646",
        "wrapper": "0000000000000040",
    ]
}
