//
//  BinaryDecoder.swift
//  binary-codable
//
//  Created by Cole M on 11/18/25.
//
//  Copyright (c) 2025 NeedleTails Organization.
//
//  This project is licensed under the MIT License.
//
//  See the LICENSE file for more information.
//

import Foundation

// MARK: - Decoding limits (untrusted input)

/// Optional upper bounds while decoding. Use ``BinaryDecodingLimits/recommendedForUntrustedInput`` (or your own caps)
/// when `Data` may come from a peer, clipboard, or other untrusted source, so absurd lengths cannot force huge
/// allocations or excessive work.
///
/// ``BinaryDecodingLimits/default`` keeps behavior close to previous releases for trusted inputs, except that the
/// wire type-name header is always capped (see ``BinaryDecodingLimits/maximumTypeHeaderUTF8ByteCount``).
public struct BinaryDecodingLimits: Sendable, Equatable {
    /// If set, rejects inputs whose `Data.count` exceeds this before any parsing.
    public var maximumInputByteCount: Int?
    /// Maximum UTF-8 byte length for the type string after the version and magic header. Always enforced.
    public var maximumTypeHeaderUTF8ByteCount: Int
    /// If set, rejects any string whose declared UTF-8 length exceeds this.
    public var maximumStringUTF8ByteCount: Int?
    /// If set, rejects any `Data` value whose declared byte length exceeds this.
    public var maximumDataByteCount: Int?
    /// If set, rejects keyed containers with more keys and unkeyed arrays with more elements than this.
    public var maximumCollectionElementCount: Int?
    
    public init(
        maximumInputByteCount: Int? = nil,
        maximumTypeHeaderUTF8ByteCount: Int = 262_144,
        maximumStringUTF8ByteCount: Int? = nil,
        maximumDataByteCount: Int? = nil,
        maximumCollectionElementCount: Int? = nil
    ) {
        // Negative optional caps are treated as "unset" so misconfiguration
        // does not accidentally reject every payload.
        self.maximumInputByteCount = maximumInputByteCount.flatMap { $0 >= 0 ? $0 : nil }
        self.maximumStringUTF8ByteCount = maximumStringUTF8ByteCount.flatMap { $0 >= 0 ? $0 : nil }
        self.maximumDataByteCount = maximumDataByteCount.flatMap { $0 >= 0 ? $0 : nil }
        self.maximumCollectionElementCount = maximumCollectionElementCount.flatMap { $0 >= 0 ? $0 : nil }
        
        // Required cap always enforced; restore safe default if caller passes a negative.
        self.maximumTypeHeaderUTF8ByteCount = maximumTypeHeaderUTF8ByteCount >= 0
            ? maximumTypeHeaderUTF8ByteCount
            : 262_144
    }
    
    /// Preserves open-ended string/data/array sizes; still caps the type header string.
    public static let `default` = BinaryDecodingLimits()
    
    /// Starting point for decoding untrusted blobs; tune for your protocol (e.g. raise `maximumInputByteCount` for media).
    public static let recommendedForUntrustedInput = BinaryDecodingLimits(
        maximumInputByteCount: 64 * 1024 * 1024,
        maximumTypeHeaderUTF8ByteCount: 262_144,
        maximumStringUTF8ByteCount: 16 * 1024 * 1024,
        maximumDataByteCount: 64 * 1024 * 1024,
        maximumCollectionElementCount: 10_000_000
    )
}

// MARK: - Public entry point

public struct BinaryDecoder: Sendable {
    
    /// The Magic header used to reliably detect what kind of data we are looking at before trying to parse it.
    private static let magic: UInt32 = 0x4E54424E
    
    private let limits: BinaryDecodingLimits
    
    public init(limits: BinaryDecodingLimits = .default) {
        self.limits = limits
    }
    
    public func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        if let max = limits.maximumInputByteCount, data.count > max {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [],
                      debugDescription: "Input length \(data.count) exceeds maximum allowed \(max) bytes")
            )
        }
        
        // 1) Read and validate version
        guard !data.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [],
                      debugDescription: "Empty data; missing version byte")
            )
        }
        
        let version = data[0]
        
        let storage = DecoderStorage(data: data, version: version, limits: limits)
        storage.advanceOffset(1)  // Skip version byte
        let core = _BinaryDecoder(storage: storage)
        
        guard version >= 1 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [],
                      debugDescription: "Unsupported binary format version \(version)")
            )
        }
        
        if version == 1 {
            // magic optional
            let afterVersion = storage.offset
            if storage.offset + 4 <= storage.data.count {
                let possibleMagic = try core.readUInt32()
                if possibleMagic != BinaryDecoder.magic {
                    storage.setOffset(afterVersion) // old v1
                }
            }
        } else if version >= 2 {
            // magic required, native UInt64 and Float support (version 2+)
            let m = try core.readUInt32()
            guard m == BinaryDecoder.magic else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: storage.codingPath,
                    debugDescription: "Bad magic header"
                ))
            }
        } else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: storage.codingPath,
                debugDescription: "Unsupported version \(version)"
            ))
        }
        
        // 2) Read encoded type name and compare via descriptors
        let encodedTypeNameRaw = try core.readString(utf8ByteCap: limits.maximumTypeHeaderUTF8ByteCount)
        let encodedDesc   = descriptor(fromEncodedName: encodedTypeNameRaw)
        let requestedDesc = descriptor(for: T.self)
        
        guard areCompatible(encodedDesc, requestedDesc) else {
            // Compare normalized structural identity (see `normalizeWireMatchingCoreName`),
            // not raw `String(reflecting:)`, so module provenance does not cause spurious failures.
            throw DecodingError.typeMismatch(
                T.self,
                .init(
                    codingPath: storage.codingPath,
                    debugDescription: "Type mismatch: normalized wire identity \"\(describeWireText(encodedDesc.coreName))\" " +
                        "does not match requested \"\(requestedDesc.coreName)\". " +
                        "(Stdlib module aliases and custom simple names in generic arguments are normalized for this comparison.) " +
                        "Original encoded header: \(describeWireText(encodedTypeNameRaw))"
                )
            )
        }
        
        // 3) Decode payload using your existing logic
        let value: T
        if type == Data.self {
            let result = try core.readData()
            value = result as! T
        } else {
            value = try T(from: core)
        }
        
        // 4) Ensure no trailing bytes remain
        if storage.offset != storage.data.count {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: storage.codingPath,
                    debugDescription: "Trailing bytes after decoding \(T.self): consumed \(storage.offset) of \(storage.data.count)"
                )
            )
        }
        
        return value
    }
}

/// Text that came off the wire, made safe to put in an error message: capped, and with
/// everything except printable ASCII escaped, so it cannot start a new log line or send
/// terminal control codes. Capped by scalar, because one character can hold any number.
fileprivate func describeWireText(_ text: String) -> String {
    let limit = 256
    let scalars = text.unicodeScalars
    let shown = scalars.prefix(limit).map { $0.escaped(asASCII: true) }.joined()
    return scalars.count > limit ? shown + "..." : shown
}

// MARK: - Shared state (storage)

fileprivate final class DecoderStorage: @unchecked Sendable {
    private(set) var data: Data
    private(set) var offset: Int
    /// Reads may not pass this offset. It is the end of the input, narrowed to the end
    /// of a keyed value while that value is being decoded.
    private(set) var end: Int
    private(set) var codingPath: [CodingKey]
    let version: UInt8  // Track version for backward compatibility
    let limits: BinaryDecodingLimits
    
    init(data: Data, offset: Int = 0, codingPath: [CodingKey] = [], version: UInt8 = 2, limits: BinaryDecodingLimits) {
        self.data = data
        self.end = data.count
        self.offset = offset
        self.codingPath = codingPath
        self.version = version
        self.limits = limits
    }
    
    func advanceOffset(_ offset: Int) {
        self.offset += offset
    }
    
    func setOffset(_ offset: Int) {
        self.offset = offset
    }

    func setEnd(_ end: Int) {
        self.end = end
    }
    
    func setCodingPath(_ codingPath: [CodingKey]) {
        self.codingPath = codingPath
    }
    
    func appendCodingPath(_ key: CodingKey) {
        self.codingPath.append(key)
    }
    
    func removeLastKey() {
        self.codingPath.removeLast()
    }
    
    func setData(_ data: Data) {
        self.data = data
        self.end = data.count
    }
}

// MARK: - Internal backing decoder

fileprivate struct _BinaryDecoder: Decoder, @unchecked Sendable {
    
    let storage: DecoderStorage
    
    var codingPath: [CodingKey] {
        get { storage.codingPath }
        set { storage.setCodingPath(newValue) }
    }
    
    var userInfo: [CodingUserInfoKey : Any] = [:]
    
    // MARK: - Required container methods
    
    func container<Key>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> where Key: CodingKey {
        let container = try BinaryKeyedDecodingContainer<Key>(decoder: self)
        return KeyedDecodingContainer(container)
    }
    
    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        return try BinaryUnkeyedDecodingContainer(decoder: self)
    }
    
    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        return BinarySingleValueDecodingContainer(decoder: self)
    }
    
    // MARK: - Low-level readers (must match the encoder format)
    
    func readData() throws -> Data {
        let lenSize = 4 // UInt32
        let offset = storage.offset
        let d = storage.data
        
        guard offset + lenSize <= storage.end else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unexpected end of data while reading Data length")
            )
        }
        
        let b0 = UInt32(d[offset])
        let b1 = UInt32(d[offset + 1]) << 8
        let b2 = UInt32(d[offset + 2]) << 16
        let b3 = UInt32(d[offset + 3]) << 24
        let lengthUInt32 = b0 | b1 | b2 | b3
        
        // UInt32 → Int safe conversion
        let length = Int(lengthUInt32)
        
        if let max = storage.limits.maximumDataByteCount, length > max {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Data length \(length) exceeds maximum allowed \(max) bytes")
            )
        }
        
        storage.advanceOffset(lenSize)
        
        guard storage.offset + length <= storage.end else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unexpected end of data while reading Data bytes")
            )
        }
        
        let slice = d[storage.offset ..< storage.offset + length]
        storage.advanceOffset(length)
        return Data(slice)
    }
    
    func readUUID() throws -> UUID {
        let size = 16
        let offset = storage.offset
        let d = storage.data
        
        guard offset + size <= storage.end else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unexpected end of data while reading UUID")
            )
        }
        
        let bytes: uuid_t = (
            d[offset + 0], d[offset + 1], d[offset + 2], d[offset + 3],
            d[offset + 4], d[offset + 5], d[offset + 6], d[offset + 7],
            d[offset + 8], d[offset + 9], d[offset + 10], d[offset + 11],
            d[offset + 12], d[offset + 13], d[offset + 14], d[offset + 15]
        )
        
        storage.advanceOffset(size)
        return UUID(uuid: bytes)
    }
    
    func readBool() throws -> Bool {
        let offset = storage.offset
        let d = storage.data
        
        guard offset < storage.end else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unexpected end of data while reading Bool")
            )
        }
        
        let b = d[offset]
        storage.advanceOffset(1)
        return b != 0
    }
    
    func readInt64() throws -> Int64 {
        let size = 8
        let offset = storage.offset
        let d = storage.data
        
        guard offset + size <= storage.end else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unexpected end of data while reading Int64")
            )
        }
        
        var bits: UInt64 = 0
        for i in 0..<size {
            bits |= UInt64(d[offset + i]) << (UInt64(i) * 8)
        }
        
        storage.advanceOffset(size)
        return Int64(bitPattern: bits)
    }
    
    func readUInt64() throws -> UInt64 {
        let size = 8
        let offset = storage.offset
        let d = storage.data
        
        guard offset + size <= storage.end else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unexpected end of data while reading UInt64")
            )
        }
        
        var bits: UInt64 = 0
        for i in 0..<size {
            bits |= UInt64(d[offset + i]) << (UInt64(i) * 8)
        }
        
        storage.advanceOffset(size)
        return bits
    }
    
    func readDouble() throws -> Double {
        let size = 8
        let offset = storage.offset
        let d = storage.data
        
        guard offset + size <= storage.end else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unexpected end of data while reading Double")
            )
        }
        
        var bits: UInt64 = 0
        for i in 0..<size {
            bits |= UInt64(d[offset + i]) << (UInt64(i) * 8)
        }
        
        storage.advanceOffset(size)
        return Double(bitPattern: bits)
    }
    
    func readFloat() throws -> Float {
        let size = 4
        let offset = storage.offset
        let d = storage.data
        
        guard offset + size <= storage.end else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unexpected end of data while reading Float")
            )
        }
        
        var bits: UInt32 = 0
        for i in 0..<size {
            bits |= UInt32(d[offset + i]) << (UInt32(i) * 8)
        }
        
        storage.advanceOffset(size)
        return Float(bitPattern: bits)
    }
    
    func readString() throws -> String {
        try readString(utf8ByteCap: storage.limits.maximumStringUTF8ByteCount)
    }
    
    /// - Parameter utf8ByteCap: When non-nil, rejects declared UTF-8 lengths greater than this (e.g. type header).
    func readString(utf8ByteCap: Int?) throws -> String {
        let lenSize = 4
        let offset = storage.offset
        let d = storage.data
        
        guard offset + lenSize <= storage.end else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unexpected end of data while reading String length")
            )
        }
        
        let b0 = UInt32(d[offset])
        let b1 = UInt32(d[offset + 1]) << 8
        let b2 = UInt32(d[offset + 2]) << 16
        let b3 = UInt32(d[offset + 3]) << 24
        let lengthUInt32 = b0 | b1 | b2 | b3
        let length = Int(lengthUInt32)
        
        if let cap = utf8ByteCap, length > cap {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "String UTF-8 length \(length) exceeds maximum allowed \(cap) bytes")
            )
        }
        
        storage.advanceOffset(lenSize)
        
        guard storage.offset + length <= storage.end else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unexpected end of data while reading String bytes")
            )
        }
        
        let slice = d[storage.offset ..< storage.offset + length]
        storage.advanceOffset(length)
        
        guard let str = String(data: slice, encoding: .utf8) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Invalid UTF-8 string data")
            )
        }
        
        return str
    }
    
    func readUInt32() throws -> UInt32 {
        let size = 4
        let offset = storage.offset
        let d = storage.data
        
        guard offset + size <= storage.end else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unexpected end of data while reading UInt32")
            )
        }
        
        let b0 = UInt32(d[offset])
        let b1 = UInt32(d[offset + 1]) << 8
        let b2 = UInt32(d[offset + 2]) << 16
        let b3 = UInt32(d[offset + 3]) << 24
        storage.advanceOffset(size)
        return b0 | b1 | b2 | b3
    }
    
    // Read any FixedWidthInteger that was encoded as Int64 on the wire.
    // Throws instead of trapping on overflow/out-of-range.
    func readFixedWidthInteger<I: FixedWidthInteger>(_ type: I.Type) throws -> I {
        let v64 = try readInt64()
        
        if I.isSigned {
            // For signed types, check if min/max fit in Int64 before converting
            // This is safe because all signed integer types have ranges that fit in Int64
            let minV = Int64(I.min)
            let maxV = Int64(I.max)
            guard v64 >= minV, v64 <= maxV else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: codingPath,
                          debugDescription: "\(I.self) out of range: \(v64)")
                )
            }
            return I(v64)
        } else {
            // For unsigned types, I.max might be larger than Int64.max (e.g., UInt.max on 64-bit)
            // So we need to check if I.max fits in Int64 first to avoid overflow
            guard v64 >= 0 else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: codingPath,
                          debugDescription: "\(I.self) out of range: \(v64)")
                )
            }
            // Check if I.max can be represented as Int64 without overflow
            // Compare as UInt64 to avoid overflow during comparison
            if UInt64(I.max) <= UInt64(Int64.max) {
                // Safe to convert I.max to Int64 for comparison
                guard v64 <= Int64(I.max) else {
                    throw DecodingError.dataCorrupted(
                        .init(codingPath: codingPath,
                              debugDescription: "\(I.self) out of range: \(v64)")
                    )
                }
            } else {
                // For types where max > Int64.max (like UInt on 64-bit), 
                // we can only decode values that fit in Int64
                // (values > Int64.max would have been truncated during encoding)
                // v64 is already constrained to Int64 range, so this is fine
            }
            return I(v64)
        }
    }
    
}

// MARK: - Keyed container

/// Where one key's value is. Kept outside the generic container: nested in it, the
/// type had to be looked up at run time on every access.
fileprivate struct KeyedValueEntry: Sendable {
    let valueOffset: Int   // start of the presence flag for this value
    let valueLength: Int   // length of the value payload in bytes
}

fileprivate struct BinaryKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol, Sendable {
    typealias Key = Key
    
    let decoder: _BinaryDecoder
    private var storage: DecoderStorage { decoder.storage }
    
    /// All keys present in this keyed container.
    let allKeys: [Key]
    /// `stringValue` of each key → where its value is.
    private let entries: [String: KeyedValueEntry]
    /// The bound this container was created under; none of its values may read past it.
    private let containerEnd: Int
    
    var codingPath: [CodingKey] {
        get { storage.codingPath }
        set { storage.setCodingPath(newValue) }
    }
    
    init(decoder: _BinaryDecoder) throws {
        self.decoder = decoder
        
        self.containerEnd = decoder.storage.end

        // Read keyCount (UInt32)
        let countUInt32 = try decoder.readUInt32()
        let count = Int(countUInt32)
        
        if let max = decoder.storage.limits.maximumCollectionElementCount, count > max {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "Dictionary key count \(count) exceeds maximum allowed \(max)")
            )
        }
        // Every entry occupies at least one byte, so a count larger than the bytes
        // left is corrupt. Checked before any allocation: the count is attacker-
        // supplied and `reserveCapacity` would otherwise honor it.
        let remainingBytes = decoder.storage.end - decoder.storage.offset
        guard count <= remainingBytes else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "Dictionary key count \(count) exceeds remaining input (\(remainingBytes) bytes)")
            )
        }

        var keys: [Key] = []
        keys.reserveCapacity(min(count, 1_024))
        var entries: [String: KeyedValueEntry] = [:]
        entries.reserveCapacity(min(count, 1_024))
        
        for _ in 0..<count {
            // 1) key name (String)
            let keyName = try decoder.readString()
            
            // 2) value length (UInt32)
            let valueLengthUInt32 = try decoder.readUInt32()
            let valueLength = Int(valueLengthUInt32)
            
            let valueOffset = decoder.storage.offset
            
            // 3) skip the value bytes so that when init returns,
            //    the decoder offset is at the end of this container.
            decoder.storage.advanceOffset(valueLength)
            
            // Convert to CodingKey if possible; unknown keys are ignored (like JSONDecoder).
            // A repeated key keeps its first value and is listed once.
            if let codingKey = Key(stringValue: keyName), entries[codingKey.stringValue] == nil {
                keys.append(codingKey)
                entries[codingKey.stringValue] = KeyedValueEntry(
                    valueOffset: valueOffset,
                    valueLength: valueLength)
            }
        }
        
        self.allKeys = keys
        self.entries = entries
    }
    
    // MARK: - Helpers
    
    private func entry(for key: Key) -> KeyedValueEntry? {
        entries[key.stringValue]
    }
    
    private func withValue<T>(for key: Key, _ body: () throws -> T) throws -> T {
        guard let entry = entry(for: key) else {
            throw DecodingError.keyNotFound(
                key,
                .init(codingPath: codingPath,
                      debugDescription: "No value associated with key \(key.stringValue)")
            )
        }
        
        let savedOffset = storage.offset
        let savedEnd = storage.end
        storage.setOffset(entry.valueOffset)
        // The value owns only its declared bytes, inside this container's own bound.
        storage.setEnd(min(containerEnd, entry.valueOffset + entry.valueLength))
        defer {
            storage.setOffset(savedOffset)
            storage.setEnd(savedEnd)
        }
        
        return try body()
    }
    
    // MARK: - Key presence
    
    func contains(_ key: Key) -> Bool {
        entry(for: key) != nil
    }
    
    // MARK: - Data / UUID
    
    func decode(_ type: Data.Type, forKey key: Key) throws -> Data {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    Data.self,
                    .init(codingPath: codingPath + [key],
                          debugDescription: "Expected Data but found nil")
                )
            }
            return try decoder.readData()
        }
    }
    
    func decode(_ type: UUID.Type, forKey key: Key) throws -> UUID {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    UUID.self,
                    .init(codingPath: codingPath + [key],
                          debugDescription: "Expected UUID but found nil")
                )
            }
            return try decoder.readUUID()
        }
    }
    
    func decodeIfPresent(_ type: Data.Type, forKey key: Key) throws -> Data? {
        guard entry(for: key) != nil else { return nil }
        return try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else { return nil }
            return try decoder.readData()
        }
    }
    
    func decodeIfPresent(_ type: UUID.Type, forKey key: Key) throws -> UUID? {
        guard entry(for: key) != nil else { return nil }
        return try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else { return nil }
            return try decoder.readUUID()
        }
    }
    
    // MARK: - Nil / presence
    
    func decodeNil(forKey key: Key) throws -> Bool {
        guard entry(for: key) != nil else { return true } // treat missing as nil
        return try withValue(for: key) {
            let present = try decoder.readBool()
            return !present
        }
    }
    
    // MARK: - Concrete primitives
    
    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    Bool.self,
                    .init(codingPath: codingPath + [key],
                          debugDescription: "Expected Bool but found nil")
                )
            }
            return try decoder.readBool()
        }
    }
    
    func decode(_ type: String.Type, forKey key: Key) throws -> String {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    String.self,
                    .init(codingPath: codingPath + [key],
                          debugDescription: "Expected String but found nil")
                )
            }
            return try decoder.readString()
        }
    }
    
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    Double.self,
                    .init(codingPath: codingPath + [key],
                          debugDescription: "Expected Double but found nil")
                )
            }
            return try decoder.readDouble()
        }
    }
    
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    Int.self,
                    .init(codingPath: codingPath + [key],
                          debugDescription: "Expected Int but found nil")
                )
            }
            return Int(try decoder.readInt64())
        }
    }
    
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    Int8.self, .init(codingPath: codingPath + [key],
                                     debugDescription: "Expected Int8 but found nil")
                )
            }
            return try decoder.readFixedWidthInteger(Int8.self)
        }
    }
    
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    Int16.self, .init(codingPath: codingPath + [key],
                                      debugDescription: "Expected Int16 but found nil")
                )
            }
            return try decoder.readFixedWidthInteger(Int16.self)
        }
    }
    
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    Int32.self, .init(codingPath: codingPath + [key],
                                      debugDescription: "Expected Int32 but found nil")
                )
            }
            return try decoder.readFixedWidthInteger(Int32.self)
        }
    }
    
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    Int64.self,
                    .init(codingPath: codingPath + [key],
                          debugDescription: "Expected Int64 but found nil")
                )
            }
            return try decoder.readInt64()
        }
    }
    
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    UInt.self, .init(codingPath: codingPath + [key],
                                     debugDescription: "Expected UInt but found nil")
                )
            }
            return try decoder.readFixedWidthInteger(UInt.self)
        }
    }
    
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    UInt8.self, .init(codingPath: codingPath + [key],
                                      debugDescription: "Expected UInt8 but found nil")
                )
            }
            return try decoder.readFixedWidthInteger(UInt8.self)
        }
    }
    
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    UInt16.self, .init(codingPath: codingPath + [key],
                                       debugDescription: "Expected UInt16 but found nil")
                )
            }
            return try decoder.readFixedWidthInteger(UInt16.self)
        }
    }
    
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    UInt32.self, .init(codingPath: codingPath + [key],
                                       debugDescription: "Expected UInt32 but found nil")
                )
            }
            return try decoder.readFixedWidthInteger(UInt32.self)
        }
    }
    
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    UInt64.self, .init(codingPath: codingPath + [key],
                                       debugDescription: "Expected UInt64 but found nil")
                )
            }
            // Use native UInt64 for version 2+, otherwise use Int64 conversion
            if storage.version >= 2 {
                return try decoder.readUInt64()
            } else {
                return try decoder.readFixedWidthInteger(UInt64.self)
            }
        }
    }
    
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
        try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else {
                throw DecodingError.valueNotFound(
                    Float.self, .init(codingPath: codingPath + [key],
                                      debugDescription: "Expected Float but found nil")
                )
            }
            // Use native Float for version 2+, otherwise use Double conversion
            if storage.version >= 2 {
                return try decoder.readFloat()
            } else {
                return Float(try decoder.readDouble())
            }
        }
    }
    
    // MARK: - Generic Decodable
    
    func decode<T>(_ type: T.Type, forKey key: Key) throws -> T where T : Decodable {
        // Fast path for leaf types
        if type == Data.self {
            return try decode(Data.self, forKey: key) as! T
        }
        if type == UUID.self {
            return try decode(UUID.self, forKey: key) as! T
        }
        if type == String.self {
            return try decode(String.self, forKey: key) as! T
        }
        if type == Bool.self {
            return try decode(Bool.self, forKey: key) as! T
        }
        if type == Int.self {
            return try decode(Int.self, forKey: key) as! T
        }
        if type == Int8.self {
            return try decode(Int8.self, forKey: key) as! T
        }
        
        if type == Int16.self {
            return try decode(Int16.self, forKey: key) as! T
        }
        
        if type == Int32.self {
            return try decode(Int32.self, forKey: key) as! T
        }
        
        if type == UInt.self {
            return try decode(UInt.self, forKey: key) as! T
        }
        
        if type == UInt8.self {
            return try decode(UInt8.self, forKey: key) as! T
        }
        
        if type == UInt16.self {
            return try decode(UInt16.self, forKey: key) as! T
        }
        
        if type == UInt32.self {
            return try decode(UInt32.self, forKey: key) as! T
        }
        
        if type == UInt64.self {
            return try decode(UInt64.self, forKey: key) as! T
        }
        
        if type == Float.self {
            return try decode(Float.self, forKey: key) as! T
        }
        
        if type == Int64.self {
            return try decode(Int64.self, forKey: key) as! T
        }
        if type == Double.self {
            return try decode(Double.self, forKey: key) as! T
        }
        
        
        // Structured types: presence flag + nested Decodable.
        return try withValue(for: key) {
            let present = try decoder.readBool()
            
            if let optMeta = T.self as? _OptionalDecodingShim.Type {
                if !present {
                    return optMeta._nilValue() as! T
                }
                
                storage.appendCodingPath(key)
                defer { storage.removeLastKey() }
                
                // An optional `Data` or `UUID` under a key is written in the compact
                // form, as a plain one is, not as its own `encode(to:)` writes it.
                if let wrapped = (T.self as? _OptionalMarker.Type)?._wrappedType {
                    if wrapped == Data.self, let value = try decoder.readData() as? T { return value }
                    if wrapped == UUID.self, let value = try decoder.readUUID() as? T { return value }
                }
                
                // presence already consumed, so decode wrapped directly
                return try optMeta._decodeWrapped(from: decoder) as! T
            }
            
            // Non-optional: presence must be true
            guard present else {
                throw DecodingError.valueNotFound(
                    T.self,
                    .init(codingPath: codingPath + [key],
                          debugDescription: "Expected \(T.self) but found nil")
                )
            }
            
            storage.appendCodingPath(key)
            defer { storage.removeLastKey() }
            return try T(from: decoder)
        }
        
    }
    
    func decodeIfPresent<T>(_ type: T.Type, forKey key: Key) throws -> T? where T : Decodable {
        guard entry(for: key) != nil else { return nil }
        
        // Leaf types first
        if type == Data.self {
            return try decodeIfPresent(Data.self, forKey: key) as? T
        }
        if type == UUID.self {
            return try decodeIfPresent(UUID.self, forKey: key) as? T
        }
        if type == String.self {
            return try decodeIfPresent(String.self, forKey: key) as? T
        }
        if type == Bool.self {
            return try decodeIfPresent(Bool.self, forKey: key) as? T
        }
        if type == Int.self {
            return try decodeIfPresent(Int.self, forKey: key) as? T
        }
        if type == Int64.self {
            return try decodeIfPresent(Int64.self, forKey: key) as? T
        }
        if type == Double.self {
            return try decodeIfPresent(Double.self, forKey: key) as? T
        }
        
        // Generic path for structured optionals
        return try withValue(for: key) {
            let present = try decoder.readBool()
            guard present else { return nil }
            
            storage.appendCodingPath(key)
            defer { storage.removeLastKey() }
            return try T(from: decoder)
        }
    }
    
    // MARK: - Nested containers
    
    func nestedContainer<NestedKey>(
        keyedBy type: NestedKey.Type,
        forKey key: Key
    ) throws -> KeyedDecodingContainer<NestedKey> where NestedKey : CodingKey {
        // Interpret the value for this key as a nested keyed container.
        return try withValue(for: key) {
            storage.appendCodingPath(key)
            defer { storage.removeLastKey() }
            let container = try BinaryKeyedDecodingContainer<NestedKey>(decoder: decoder)
            return KeyedDecodingContainer(container)
        }
    }
    
    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        guard let entry = entry(for: key) else {
            throw DecodingError.keyNotFound(
                key,
                .init(codingPath: codingPath,
                      debugDescription: "No value associated with key \(key.stringValue)")
            )
        }
        // The caller reads the container after this returns, when the shared position
        // has moved on. So it gets a position of its own, held to this value's bytes.
        let own = DecoderStorage(
            data: storage.data,
            offset: entry.valueOffset,
            codingPath: codingPath + [key],
            version: storage.version,
            limits: storage.limits)
        own.setEnd(min(containerEnd, entry.valueOffset + entry.valueLength))
        return try BinaryUnkeyedDecodingContainer(decoder: _BinaryDecoder(storage: own, userInfo: decoder.userInfo))
    }
    
    func superDecoder() throws -> Decoder {
        decoder
    }
    
    func superDecoder(forKey key: Key) throws -> Decoder {
        decoder
    }
}

// MARK: - Single value container

fileprivate struct BinarySingleValueDecodingContainer: SingleValueDecodingContainer, Sendable {
    
    let decoder: _BinaryDecoder
    private var storage: DecoderStorage { decoder.storage }
    
    var codingPath: [CodingKey] {
        get { storage.codingPath }
        set { storage.setCodingPath(newValue) }
    }
    
    init(decoder: _BinaryDecoder) {
        self.decoder = decoder
    }
    
    func decodeNil() -> Bool {
        // Single-value container doesn’t have presence flags in this format.
        // If something is "nil", the outer layer shouldn’t have encoded it as a single value.
        return storage.offset == storage.end
    }
    
    // MARK: - Concrete primitives – must mirror encoder
    
    func decode(_ type: Bool.Type) throws -> Bool {
        return try decoder.readBool()
    }
    
    func decode(_ type: String.Type) throws -> String {
        return try decoder.readString()
    }
    
    func decode(_ type: Double.Type) throws -> Double {
        return try decoder.readDouble()
    }
    
    func decode(_ type: Float.Type) throws -> Float {
        // Use native Float for version 2+, otherwise use Double conversion
        if storage.version >= 2 {
            return try decoder.readFloat()
        } else {
            return Float(try decoder.readDouble())
        }
    }
    
    func decode(_ type: Int.Type) throws -> Int {
        return Int(try decoder.readInt64())
    }
    
    func decode(_ type: Int8.Type) throws -> Int8 {
        try decoder.readFixedWidthInteger(Int8.self)
    }
    
    func decode(_ type: Int16.Type) throws -> Int16 {
        try decoder.readFixedWidthInteger(Int16.self)
    }
    
    func decode(_ type: Int32.Type) throws -> Int32 {
        try decoder.readFixedWidthInteger(Int32.self)
    }
    
    func decode(_ type: UInt.Type) throws -> UInt {
        try decoder.readFixedWidthInteger(UInt.self)
    }
    
    func decode(_ type: UInt8.Type) throws -> UInt8 {
        try decoder.readFixedWidthInteger(UInt8.self)
    }
    
    func decode(_ type: UInt16.Type) throws -> UInt16 {
        try decoder.readFixedWidthInteger(UInt16.self)
    }
    
    func decode(_ type: UInt32.Type) throws -> UInt32 {
        try decoder.readFixedWidthInteger(UInt32.self)
    }
    
    func decode(_ type: UInt64.Type) throws -> UInt64 {
        // Use native UInt64 for version 2+, otherwise use Int64 conversion
        if storage.version >= 2 {
            return try decoder.readUInt64()
        } else {
            return try decoder.readFixedWidthInteger(UInt64.self)
        }
    }
    
    func decode(_ type: Int64.Type) throws -> Int64 {
        return try decoder.readInt64()
    }
    
    func decode(_ type: Data.Type) throws -> Data {
        return try decoder.readData()
    }
    
    func decode(_ type: UUID.Type) throws -> UUID {
        return try decoder.readUUID()
    }
    
    // MARK: - Generic Decodable
    
    func decode<T>(_ type: T.Type) throws -> T where T : Decodable {
        
        if type == Data.self {
            return try decode(Data.self) as! T
        }
        if type == UUID.self {
            return try decode(UUID.self) as! T
        }
        if type == String.self {
            return try decode(String.self) as! T
        }
        if type == Bool.self {
            return try decode(Bool.self) as! T
        }
        if type == Int.self {
            return try decode(Int.self) as! T
        }
        if type == Int64.self {
            return try decode(Int64.self) as! T
        }
        if type == Double.self {
            return try decode(Double.self) as! T
        }
        
        // Everything else is a structured type that will request its own
        // keyed/unkeyed/single-value containers as needed.
        return try T(from: decoder)
    }
}

// MARK: - Unkeyed container

fileprivate struct BinaryUnkeyedDecodingContainer: UnkeyedDecodingContainer, Sendable {
    
    let decoder: _BinaryDecoder
    private var storage: DecoderStorage { decoder.storage }
    
    var codingPath: [CodingKey] {
        get { storage.codingPath }
        set { storage.setCodingPath(newValue) }
    }
    
    /// Wire element count; exposed as `Int?` for `UnkeyedDecodingContainer`.
    private let elementCount: Int
    
    private(set) var currentIndex: Int = 0
    
    var count: Int? { elementCount }
    
    init(decoder: _BinaryDecoder) throws {
        self.decoder = decoder
        
        let countUInt32 = try decoder.readUInt32()
        let count = Int(countUInt32)
        if let max = decoder.storage.limits.maximumCollectionElementCount, count > max {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "Array element count \(count) exceeds maximum allowed \(max)")
            )
        }
        let remainingBytes = decoder.storage.end - decoder.storage.offset
        guard count <= remainingBytes else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "Array element count \(count) exceeds remaining input (\(remainingBytes) bytes)")
            )
        }
        self.elementCount = count
    }
    
    var isAtEnd: Bool {
        currentIndex >= elementCount
    }
    
    // MARK: - Nil
    
    mutating func decodeNil() throws -> Bool {
        guard !isAtEnd else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unkeyed container is at end")
            )
        }
        
        let present = try decoder.readBool()
        if !present {
            currentIndex += 1
        }
        return !present
    }
    
    // MARK: - Concrete types
    
    mutating func decode(_ type: Bool.Type) throws -> Bool {
        try checkNotAtEnd()
        let present = try decoder.readBool()
        guard present else {
            throw DecodingError.valueNotFound(
                Bool.self,
                .init(codingPath: codingPath + [ArrayIndexKey(currentIndex)],
                      debugDescription: "Expected Bool but found nil")
            )
        }
        let value = try decoder.readBool()
        currentIndex += 1
        return value
    }
    
    mutating func decode(_ type: String.Type) throws -> String {
        try checkNotAtEnd()
        let present = try decoder.readBool()
        guard present else {
            throw DecodingError.valueNotFound(
                String.self,
                .init(codingPath: codingPath + [ArrayIndexKey(currentIndex)],
                      debugDescription: "Expected String but found nil")
            )
        }
        let value = try decoder.readString()
        currentIndex += 1
        return value
    }
    
    mutating func decode(_ type: Double.Type) throws -> Double {
        try checkNotAtEnd()
        let present = try decoder.readBool()
        guard present else {
            throw DecodingError.valueNotFound(
                Double.self,
                .init(codingPath: codingPath + [ArrayIndexKey(currentIndex)],
                      debugDescription: "Expected Double but found nil")
            )
        }
        let value = try decoder.readDouble()
        currentIndex += 1
        return value
    }
    
    mutating func decode(_ type: Int.Type) throws -> Int {
        try checkNotAtEnd()
        let present = try decoder.readBool()
        guard present else {
            throw DecodingError.valueNotFound(
                Int.self,
                .init(codingPath: codingPath + [ArrayIndexKey(currentIndex)],
                      debugDescription: "Expected Int but found nil")
            )
        }
        let value = Int(try decoder.readInt64())
        currentIndex += 1
        return value
    }
    
    mutating func decode(_ type: Int64.Type) throws -> Int64 {
        try checkNotAtEnd()
        let present = try decoder.readBool()
        guard present else {
            throw DecodingError.valueNotFound(
                Int64.self,
                .init(codingPath: codingPath + [ArrayIndexKey(currentIndex)],
                      debugDescription: "Expected Int64 but found nil")
            )
        }
        let value = try decoder.readInt64()
        currentIndex += 1
        return value
    }
    
    mutating func decode(_ type: Data.Type) throws -> Data {
        try checkNotAtEnd()
        let present = try decoder.readBool()
        guard present else {
            throw DecodingError.valueNotFound(
                Data.self,
                .init(codingPath: codingPath + [ArrayIndexKey(currentIndex)],
                      debugDescription: "Expected Data but found nil")
            )
        }
        let value = try decoder.readData()
        currentIndex += 1
        return value
    }
    
    mutating func decode(_ type: UUID.Type) throws -> UUID {
        try checkNotAtEnd()
        let present = try decoder.readBool()
        guard present else {
            throw DecodingError.valueNotFound(
                UUID.self,
                .init(codingPath: codingPath + [ArrayIndexKey(currentIndex)],
                      debugDescription: "Expected UUID but found nil")
            )
        }
        let value = try decoder.readUUID()
        currentIndex += 1
        return value
    }
    
    // MARK: - Generic Decodable
    
    mutating func decode<T>(_ type: T.Type) throws -> T where T: Decodable {
        try checkNotAtEnd()
        let present = try decoder.readBool()
        
        // Handle Optional<Wrapped> specifically
        if let optMeta = T.self as? _OptionalDecodingShim.Type {
            defer { currentIndex += 1 }
            
            if !present {
                // element is nil
                return optMeta._nilValue() as! T
            } else {
                // For optional values in unkeyed containers, decode the wrapped value
                // directly from the unkeyed container context, not from a single-value container
                // The presence flag has already been read, so we decode the value directly
                storage.appendCodingPath(ArrayIndexKey(currentIndex))
                defer { storage.removeLastKey() }
                
                // Get the wrapped type and decode it directly (no presence flag, already read)
                if let wrappedType = (T.self as? _OptionalMarker.Type)?._wrappedType {
                    // Decode the wrapped value directly without reading another presence flag
                    if wrappedType == Int.self {
                        let v = Int(try decoder.readInt64())
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == Int8.self {
                        let v: Int8 = try decoder.readFixedWidthInteger(Int8.self)
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == Int16.self {
                        let v: Int16 = try decoder.readFixedWidthInteger(Int16.self)
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == Int32.self {
                        let v: Int32 = try decoder.readFixedWidthInteger(Int32.self)
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == Int64.self {
                        let v = try decoder.readInt64()
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == UInt.self {
                        let v: UInt = try decoder.readFixedWidthInteger(UInt.self)
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == UInt8.self {
                        let v: UInt8 = try decoder.readFixedWidthInteger(UInt8.self)
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == UInt16.self {
                        let v: UInt16 = try decoder.readFixedWidthInteger(UInt16.self)
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == UInt32.self {
                        let v: UInt32 = try decoder.readFixedWidthInteger(UInt32.self)
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == UInt64.self {
                        let v: UInt64 = storage.version >= 2 
                            ? try decoder.readUInt64() 
                            : try decoder.readFixedWidthInteger(UInt64.self)
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == String.self {
                        let v = try decoder.readString()
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == Bool.self {
                        let v = try decoder.readBool()
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == Double.self {
                        let v = try decoder.readDouble()
                        return (v as? T) ?? optMeta._nilValue() as! T
                    } else if wrappedType == Float.self {
                        let v = storage.version >= 2 
                            ? try decoder.readFloat() 
                            : Float(try decoder.readDouble())
                        return (v as? T) ?? optMeta._nilValue() as! T
                    }
                    // `Data` and `UUID` are not read here: inside an optional element the
                    // encoder writes them as their own `encode(to:)` does, which the
                    // fallback below reads.
                }
                
                // Fallback to the original method for complex types
                return try optMeta._decodeWrapped(from: decoder) as! T
            }
        }
        
        // Non-optional path: presence must be true
        guard present else {
            throw DecodingError.valueNotFound(
                T.self,
                .init(codingPath: codingPath + [ArrayIndexKey(currentIndex)],
                      debugDescription: "Expected \(T.self) but found nil")
            )
        }
        
        // Special-case same leaf types
        if type == Data.self {
            let v = try decoder.readData()
            currentIndex += 1
            return v as! T
        }
        if type == UUID.self {
            let v = try decoder.readUUID()
            currentIndex += 1
            return v as! T
        }
        if type == String.self {
            let v = try decoder.readString()
            currentIndex += 1
            return v as! T
        }
        if type == Bool.self {
            let v = try decoder.readBool()
            currentIndex += 1
            return v as! T
        }
        if type == Int.self {
            let v = Int(try decoder.readInt64())
            currentIndex += 1
            return v as! T
        }
        if type == Int8.self {
            let v: Int8 = try decoder.readFixedWidthInteger(Int8.self)
            currentIndex += 1
            return v as! T
        }
        if type == Int16.self {
            let v: Int16 = try decoder.readFixedWidthInteger(Int16.self)
            currentIndex += 1
            return v as! T
        }
        if type == Int32.self {
            let v: Int32 = try decoder.readFixedWidthInteger(Int32.self)
            currentIndex += 1
            return v as! T
        }
        if type == UInt.self {
            let v: UInt = try decoder.readFixedWidthInteger(UInt.self)
            currentIndex += 1
            return v as! T
        }
        if type == UInt8.self {
            let v: UInt8 = try decoder.readFixedWidthInteger(UInt8.self)
            currentIndex += 1
            return v as! T
        }
        if type == UInt16.self {
            let v: UInt16 = try decoder.readFixedWidthInteger(UInt16.self)
            currentIndex += 1
            return v as! T
        }
        if type == UInt32.self {
            let v: UInt32 = try decoder.readFixedWidthInteger(UInt32.self)
            currentIndex += 1
            return v as! T
        }
        if type == UInt64.self {
            let v: UInt64 = storage.version >= 2 
                ? try decoder.readUInt64() 
                : try decoder.readFixedWidthInteger(UInt64.self)
            currentIndex += 1
            return v as! T
        }
        if type == Float.self {
            let v = storage.version >= 2 
                ? try decoder.readFloat() 
                : Float(try decoder.readDouble())
            currentIndex += 1
            return v as! T
        }
        
        if type == Int64.self {
            let v = try decoder.readInt64()
            currentIndex += 1
            return v as! T
        }
        if type == Double.self {
            let v = try decoder.readDouble()
            currentIndex += 1
            return v as! T
        }
        
        // Fallback: structured types
        storage.appendCodingPath(ArrayIndexKey(currentIndex))
        defer { storage.removeLastKey() }
        let value = try T(from: decoder)
        currentIndex += 1
        return value
    }
    
    // MARK: - Nested containers
    
    mutating func nestedContainer<NestedKey>(
        keyedBy type: NestedKey.Type
    ) throws -> KeyedDecodingContainer<NestedKey> where NestedKey : CodingKey {
        try checkNotAtEnd()
        let present = try decoder.readBool()
        guard present else {
            throw DecodingError.valueNotFound(
                KeyedDecodingContainer<NestedKey>.self,
                .init(codingPath: codingPath + [ArrayIndexKey(currentIndex)],
                      debugDescription: "Expected nested container but found nil")
            )
        }
        
        storage.appendCodingPath(ArrayIndexKey(currentIndex))
        defer { storage.removeLastKey() }
        
        let container = try BinaryKeyedDecodingContainer<NestedKey>(decoder: decoder)
        currentIndex += 1
        return KeyedDecodingContainer(container)
    }
    
    mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
        try checkNotAtEnd()
        let present = try decoder.readBool()
        guard present else {
            throw DecodingError.valueNotFound(
                UnkeyedDecodingContainer.self,
                .init(codingPath: codingPath + [ArrayIndexKey(currentIndex)],
                      debugDescription: "Expected nested unkeyed container but found nil")
            )
        }
        
        storage.appendCodingPath(ArrayIndexKey(currentIndex))
        defer { storage.removeLastKey() }
        
        let container = try BinaryUnkeyedDecodingContainer(decoder: decoder)
        currentIndex += 1
        return container
    }
    
    mutating func superDecoder() throws -> Decoder {
        decoder
    }
    
    // MARK: - Helper
    
    private func checkNotAtEnd() throws {
        guard !isAtEnd else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath,
                      debugDescription: "Unkeyed container is at end")
            )
        }
    }
}

// Helper struct for array index coding keys
fileprivate struct ArrayIndexKey: CodingKey, Sendable {
    var stringValue: String {
        return "\(intValue ?? -1)"
    }
    
    var intValue: Int?
    
    init(_ intValue: Int) {
        self.intValue = intValue
    }
    
    init?(stringValue: String) {
        guard let intValue = Int(stringValue) else { return nil }
        self.intValue = intValue
    }
    
    init?(intValue: Int) {
        self.intValue = intValue
    }
}

// Binary Format Specification:
// Endianness: Little
// Layout:
// - Bool:    1 byte (0 or 1)
// - Int64:   8 bytes, little-endian
// - Double:  8 bytes, IEEE754, little-endian
// - UUID:    16 raw bytes
// - Data:    UInt32 length (LE) + raw bytes
// - String:  UInt32 length (LE) + UTF-8 bytes
// - Field:   1-byte presence flag, then value if present
// - Array:   UInt32 count (LE) + [presence flag + value] for each element

// MARK: - Optional shims

protocol _OptionalEncodingShim {
    var _isNil: Bool { get }
    func _encodeWrapped(to encoder: Encoder) throws
}

extension Optional: _OptionalEncodingShim where Wrapped: Encodable {
    var _isNil: Bool { self == nil }
    
    func _encodeWrapped(to encoder: Encoder) throws {
        guard let wrapped = self else { return }
        try wrapped.encode(to: encoder)
    }
}

fileprivate protocol _OptionalDecodingShim {
    static func _nilValue() -> Self
    static func _decodeWrapped(from decoder: _BinaryDecoder) throws -> Self
}

extension Optional: _OptionalDecodingShim where Wrapped: Decodable {
    static func _nilValue() -> Optional<Wrapped> { .none }
    
    fileprivate static func _decodeWrapped(from decoder: _BinaryDecoder) throws -> Optional<Wrapped> {
        let wrapped = try Wrapped(from: decoder)
        return .some(wrapped)
    }
}

// MARK: - Canonical type descriptors (for header matching)

fileprivate enum TypeCategory: Sendable {
    case primitiveOrStd    // Int, String, Array<...>, Set<...>, Dictionary<...>, Data, UUID, etc.
    case custom            // Your own types like AuthPacket, ChannelInfo, etc.
}

fileprivate struct CanonicalTypeDescriptor: Equatable, Sendable {
    let coreName: String   // module-stripped, container+generics kept (e.g. "Array<Swift.String>")
    let isOptional: Bool
    let category: TypeCategory
}

fileprivate protocol _OptionalMarker {
    static var _wrappedType: Any.Type { get }
}

extension Optional: _OptionalMarker {
    static var _wrappedType: Any.Type { Wrapped.self }
}

/// Compute a "core" name from a fully qualified type string.
///
/// Non-generic types:
///   "BinaryCodableTests.IRC.AuthPacket"  -> "AuthPacket"
///   "NeedleTailIRC.AuthPacket"          -> "AuthPacket"
///
/// Generic types:
///   "Swift.Array<Swift.String>"         -> "Array<Swift.String>"
///   "Swift.Set<Swift.String>"           -> "Set<Swift.String>"
///   "Swift.Dictionary<Swift.String,Swift.Int>" -> "Dictionary<Swift.String,Swift.Int>"
///
/// Other generic types:
///   "MyMod.Foo<Other.Bar.Baz>"          -> "Foo<Other.Bar.Baz>"
fileprivate func canonicalCoreNameString(_ full: String) -> String {
    // Generic case
    if let angleIndex = full.firstIndex(of: "<") {
        let prefixPart = String(full[..<angleIndex])   // e.g. "Swift.Array"
        let genericsPart = String(full[angleIndex...]) // e.g. "<Swift.String>"
        
        let simpleContainer: String
        if prefixPart.hasSuffix("Array") {
            simpleContainer = "Array"
        } else if prefixPart.hasSuffix("Set") {
            simpleContainer = "Set"
        } else if prefixPart.hasSuffix("Dictionary") {
            simpleContainer = "Dictionary"
        } else {
            // Unknown generic: just take last path component
            let last = prefixPart.split(separator: ".").last ?? Substring(prefixPart)
            simpleContainer = String(last)
        }
        
        return "\(simpleContainer)\(genericsPart)"
    }
    
    // Non-generic: keep simple name (last component)
    if let last = full.split(separator: ".").last {
        return String(last)
    }
    return full
}

fileprivate func isPrimitiveOrStdCoreName(_ coreName: String) -> Bool {
    // Basic primitives
    let primitives: Set<String> = [
        "Int", "Int8", "Int16", "Int32", "Int64",
        "UInt", "UInt8", "UInt16", "UInt32", "UInt64",
        "String", "Bool", "Double", "Float",
        "Data", "UUID"
    ]
    
    if primitives.contains(coreName) {
        return true
    }
    
    // Standard containers
    if coreName.hasPrefix("Array<") { return true }
    if coreName.hasPrefix("Set<") { return true }
    if coreName.hasPrefix("Dictionary<") { return true }
    
    return false
}

/// Process-wide memo for `descriptor(for:)` / `descriptor(fromEncodedName:)`.
///
/// Building a descriptor runs `String(reflecting:)` plus the regex passes in
/// `normalizeWireMatchingCoreName`, and the result for a given type or header
/// string never changes, so every `decode` call after the first for that type
/// should not pay for it again. Encoded names come from the wire, so that side
/// is bounded in entry count and per-entry length to keep untrusted input from
/// growing the cache without limit.
fileprivate final class CanonicalTypeDescriptorCache: @unchecked Sendable {
    static let shared = CanonicalTypeDescriptorCache()
    
    private let lock = NSLock()
    private var byType: [ObjectIdentifier: CanonicalTypeDescriptor] = [:]
    private var byEncodedName: [String: CanonicalTypeDescriptor] = [:]
    private static let maxEncodedNameEntries = 1024
    private static let maxCachedEncodedNameUTF8ByteCount = 1024
    
    func descriptor(for type: Any.Type, compute: () -> CanonicalTypeDescriptor) -> CanonicalTypeDescriptor {
        let key = ObjectIdentifier(type)
        lock.lock()
        if let cached = byType[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        byType[key] = computed
        lock.unlock()
        return computed
    }
    
    func descriptor(fromEncodedName name: String, compute: () -> CanonicalTypeDescriptor) -> CanonicalTypeDescriptor {
        lock.lock()
        if let cached = byEncodedName[name] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let computed = compute()
        guard name.utf8.count <= Self.maxCachedEncodedNameUTF8ByteCount else { return computed }
        lock.lock()
        if byEncodedName.count >= Self.maxEncodedNameEntries {
            byEncodedName.removeAll(keepingCapacity: true)
        }
        byEncodedName[name] = computed
        lock.unlock()
        return computed
    }
}

/// Canonical descriptor for a Swift type `T`
/// - Strips Optional (but records it as `isOptional`)
/// - Reduces fully qualified name to a "core" name (module-agnostic)
/// - Categorizes as primitive/std vs custom
fileprivate func descriptor(for type: Any.Type) -> CanonicalTypeDescriptor {
    CanonicalTypeDescriptorCache.shared.descriptor(for: type) { computeDescriptor(for: type) }
}

fileprivate func computeDescriptor(for type: Any.Type) -> CanonicalTypeDescriptor {
    let isOpt: Bool
    let underlying: Any.Type
    
    if let opt = type as? _OptionalMarker.Type {
        isOpt = true
        underlying = opt._wrappedType
    } else {
        isOpt = false
        underlying = type
    }
    
    let full = String(reflecting: underlying)
    let core = normalizeWireMatchingCoreName(canonicalCoreNameString(full))
    let category: TypeCategory = isPrimitiveOrStdCoreName(core) ? .primitiveOrStd : .custom
    
    return CanonicalTypeDescriptor(coreName: core, isOptional: isOpt, category: category)
}

/// Canonical descriptor parsed from the encoded type-name header.
/// Handles Optional wrappers and reduces inner type string to the same
/// core-name format as `descriptor(for:)`.
fileprivate func descriptor(fromEncodedName name: String) -> CanonicalTypeDescriptor {
    CanonicalTypeDescriptorCache.shared.descriptor(fromEncodedName: name) { computeDescriptor(fromEncodedName: name) }
}

fileprivate func computeDescriptor(fromEncodedName name: String) -> CanonicalTypeDescriptor {
    let swiftOptPrefix = "Swift.Optional<"
    let plainOptPrefix = "Optional<"
    let optSuffix      = ">"
    
    let isOpt: Bool
    let innerRaw: String
    
    if name.hasPrefix(swiftOptPrefix), name.hasSuffix(optSuffix) {
        isOpt = true
        innerRaw = String(name.dropFirst(swiftOptPrefix.count).dropLast(optSuffix.count))
    } else if name.hasPrefix(plainOptPrefix), name.hasSuffix(optSuffix) {
        isOpt = true
        innerRaw = String(name.dropFirst(plainOptPrefix.count).dropLast(optSuffix.count))
    } else {
        isOpt = false
        innerRaw = name
    }
    
    let core = normalizeWireMatchingCoreName(canonicalCoreNameString(innerRaw))
    let category: TypeCategory = isPrimitiveOrStdCoreName(core) ? .primitiveOrStd : .custom
    
    return CanonicalTypeDescriptor(coreName: core, isOptional: isOpt, category: category)
}

/// Stdlib modules treated as stable re-exports when they appear in generic argument positions.
/// Extend when Apple splits types across modules (Foundation vs FoundationEssentials).
fileprivate let stdlibModuleQualifierNamesForWireMatching: [String] = [
    "Swift",
    "Foundation",
    "FoundationEssentials",
]

fileprivate func iterativelyApplyRegexReplacement(_ input: String, pattern: String) -> String {
    var current = input
    while true {
        let next = current.replacingOccurrences(
            of: pattern,
            with: "$1",
            options: .regularExpression
        )
        if next == current { break }
        current = next
    }
    return current
}

/// Normalizes a structural core name for wire header comparison.
///
/// Three phases, in order:
/// 1. **Stdlib aliases** — only `Swift` / `Foundation` / `FoundationEssentials` prefixes inside
///    generic arguments are stripped (e.g. `FoundationEssentials.UUID` → `UUID`).
/// 2. **Reflection noise** — remove Swift `(unknown context at $…)` segments from nested paths.
/// 3. **Custom simple names** — remaining qualified custom tokens in generic arguments reduce to
///    their final path component so client/server module splits still match
///    (e.g. `Array<NudgeServer.UserDeviceConfiguration>` ↔ `Array<SessionModels.UserDeviceConfiguration>`).
///
/// Phase 3 mirrors existing non-generic custom-type matching (`IRC.AuthPacket` ↔ `Server.AuthPacket`).
/// Distinct custom types that share a simple name in different modules can still match if layouts align;
/// use distinct type names when that ambiguity is unacceptable.
fileprivate func normalizeWireMatchingCoreName(_ coreName: String) -> String {
    // Canonicalize generic whitespace first so
    // "Dictionary<A, B>" and "Dictionary<A,B>" compare identically.
    var current = coreName.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)

    // Phase 1: stdlib re-export aliases in generic argument positions.
    let stdlibAlternation = stdlibModuleQualifierNamesForWireMatching.joined(separator: "|")
    let stdlibPattern = "(?<=[<,])(?:" + stdlibAlternation + ")\\.([A-Za-z_][A-Za-z0-9_]*)(?=[<,>])"
    current = iterativelyApplyRegexReplacement(current, pattern: stdlibPattern)

    // Phase 2: Swift reflection may insert contextual path segments in generic arguments.
    current = current.replacingOccurrences(
        of: "\\(unknown\\s*context\\s*at\\s*\\$[^()]+\\)",
        with: "",
        options: [.regularExpression, .caseInsensitive]
    )
    current = current.replacingOccurrences(of: "\\.+", with: ".", options: .regularExpression)
    current = current.replacingOccurrences(of: "<\\.", with: "<", options: .regularExpression)
    current = current.replacingOccurrences(of: ",\\.", with: ",", options: .regularExpression)

    // Phase 3: custom model types — simple-name wire matching in generic arguments.
    let customPattern = "(?<=[<,])[^<>,]*\\.([^.<>,()]+)(?=[<,>])"
    current = iterativelyApplyRegexReplacement(current, pattern: customPattern)

    // Phase 4: DRK 4.0 renamed Curve* → X25519* but published OTK blobs still
    // carry the 3.x type header. Treat them as the same wire identity.
    current = current.replacingOccurrences(of: "CurvePrivateKey", with: "X25519PrivateKey")
    current = current.replacingOccurrences(of: "CurvePublicKey", with: "X25519PublicKey")

    return current
}

/// Our compatibility rule:
/// - `coreName` must match (so Set<String> vs Array<String> is always a mismatch)
/// - stdlib aliases and custom simple names in generic arguments are normalized when building descriptors
/// - if both `.custom`, we ignore `isOptional`
///   -> Optional<AuthPacket> <-> AuthPacket OK
///   -> IRC.AuthPacket <-> Server.AuthPacket OK
///   -> [IRC.AuthPacket] <-> [Server.AuthPacket] OK
/// - otherwise (primitives / std containers), `isOptional` must match
///   -> Int? -> Int is NOT OK
fileprivate func areCompatible(_ encoded: CanonicalTypeDescriptor,
                               _ requested: CanonicalTypeDescriptor) -> Bool {
    guard encoded.coreName == requested.coreName else { return false }
    
    switch (encoded.category, requested.category) {
    case (.custom, .custom):
        // Custom model types: allow Optional vs non-Optional
        return true
    default:
        // Primitives / std containers: Optional must match
        return encoded.isOptional == requested.isOptional
    }
}
