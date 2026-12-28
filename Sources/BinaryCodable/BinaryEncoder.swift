//
//  BinaryEncoder.swift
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

public struct BinaryEncoder: Sendable {
    
    /// Wire-format version so you can change things in the future.
    private let version: UInt8 = 2
    
    /// The Magic header used to reliably detect what kind of data we are looking at before trying to parse it.
    private static let magic: UInt32 = 0x4E54424E
    
    public init() {}
    
    /// Stable-ish type name used in the header.
    private func typeName<T>(for type: T.Type) -> String {
        // `String(reflecting:)` gives names like "Swift.String", "MyModule.ChannelInfo"
        String(reflecting: type)
    }
    
    // MARK: - Public API
    
    public func encode(_ value: Data) throws -> Data {
        let storage = EncoderStorage()
        
        // 1) Version
        storage.appendData(version)
        
        // 2) Magic Header
        storage.write(BinaryEncoder.magic)
        
        // 3) Type header
        let type = typeName(for: Data.self)
        storage.write(type)          // uses your existing `write(_ value: String)`
        
        // 4) Payload (your existing Data format)
        storage.write(value)         // UInt32 length + bytes
        
        return storage.data
    }
    
    public func encode<T: Encodable>(_ value: T) throws -> Data {
        let storage = EncoderStorage()
        
        // 1) Version
        storage.appendData(version)
        
        // 2) Magic Header
        storage.write(BinaryEncoder.magic)
        
        // 3) Type header
        let type = typeName(for: T.self)
        storage.write(type)
        
        // 4) Payload – unchanged logic
        // Data keeps its length-prefixed form, as in `encode(_: Data)`, even when the
        // caller reaches this overload through a generic type.
        if T.self == Data.self, let data = value as? Data {
            storage.write(data)
            return storage.data
        }
        let core = _BinaryEncoder(storage: storage)
        try value.encode(to: core)
        
        return storage.data
    }
}

/// Whether `type` is written directly. Checked before the casts below, which are
/// slow and match only these types and an optional of one.
fileprivate func isLeaf(_ type: Any.Type) -> Bool {
    return type == Data.self || type == UUID.self || type == String.self || type == Bool.self ||
        type == Int.self || type == Int8.self || type == Int16.self || type == Int32.self ||
        type == Int64.self || type == UInt.self || type == UInt8.self || type == UInt16.self ||
        type == UInt32.self || type == UInt64.self || type == Double.self || type == Float.self
}

fileprivate final class EncoderStorage: @unchecked Sendable {
    
    private(set) var data: Data
    private(set) var codingPath: [CodingKey]
    
    init(codingPath: [CodingKey] = []) {
        self.data = Data()
        self.codingPath = codingPath
    }
    
    func setCodingPath(_ path: [CodingKey]) {
        codingPath = path
    }
    
    func appendCodingPath(_ key: CodingKey) {
        codingPath.append(key)
    }
    
    func removeLastCodingKey() {
        codingPath.removeLast()
    }
    
    func replaceCount(at position: Int, with count: UInt32) {
        let byteCount = MemoryLayout<UInt32>.size
        precondition(position + byteCount <= data.count,
                     "Count patch position out of bounds")
        
        var le = count.littleEndian
        let bytes = withUnsafeBytes(of: &le) { Array($0) } // [UInt8]
        data.replaceSubrange(position ..< position + byteCount, with: bytes)
    }
    
    func replaceUInt32(at position: Int, with value: UInt32) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { buffer in
            precondition(position + 4 <= data.count, "replaceUInt32 out of bounds")
            data.replaceSubrange(position ..< position + 4, with: buffer)
        }
    }
    
    // Low-level writers; these must match your decoder
    
    func appendData(_ chunk: UInt8) {
        data.append(chunk)
    }
    
    func write(_ value: Bool) {
        data.append(value ? 1 : 0)
    }
    
    func writePresence(_ isPresent: Bool) {
        data.append(isPresent ? 1 : 0)
    }
    
    func write(_ value: Int64) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
    
    func write(_ value: UInt64) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
    
    func write(_ value: Double) {
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }
    
    func write(_ value: Float) {
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }
    
    func write(_ value: UInt32) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
    
    func write(_ value: String) {
        let utf8 = value.utf8
        write(UInt32(utf8.count))
        data.append(contentsOf: utf8)
    }
    
    func write(_ value: Data) {
        write(UInt32(value.count))
        data.append(value)
    }
    
    func write(_ uuid: UUID) {
        var u = uuid.uuid
        withUnsafeBytes(of: &u) { data.append(contentsOf: $0) }
    }
}


// Internal implementation
fileprivate struct _BinaryEncoder: Encoder, @unchecked Sendable {
    
    let storage: EncoderStorage
    
    var codingPath: [CodingKey] {
        get { storage.codingPath }
        set { storage.setCodingPath(newValue) }
    }
    
    var userInfo: [CodingUserInfoKey : Any] = [:]
    
    func container<Key>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> where Key : CodingKey {
        let container = BinaryKeyedEncodingContainer<Key>(encoder: self)
        return KeyedEncodingContainer(container)
    }
    
    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        // For now you can throw, or implement later.
        BinaryUnkeyedEncodingContainer(encoder: self)
    }
    
    func singleValueContainer() -> any SingleValueEncodingContainer {
        BinarySingleValueEncodingContainer(encoder: self)
    }
    
    // Convenience passthroughs if you want direct use from containers:
    func writePresence(_ isPresent: Bool) {
        storage.writePresence(isPresent)
    }
    
    func write(_ value: Bool) {
        storage.write(value)
    }
    
    func write(_ value: Int64) {
        storage.write(value)
    }
    
    func write(_ value: Double) {
        storage.write(value)
    }
    
    func write(_ value: String) {
        storage.write(value)
    }
    
    func write(_ value: Data) {
        storage.write(value)
    }
    
    func write(_ value: UUID) {
        storage.write(value)
    }
}


// MARK: - Keyed Encoding Container

fileprivate struct BinaryKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol, Sendable {
    typealias Key = Key
    
    let encoder: _BinaryEncoder
    private var storage: EncoderStorage { encoder.storage }
    
    /// Tracks pending value-length patches for nested containers.
    private final class Scope: @unchecked Sendable {
        let storage: EncoderStorage
        var pendingLengthPosition: Int?
        
        init(storage: EncoderStorage) {
            self.storage = storage
        }
        
        /// If there is a key whose value length we haven't patched yet,
        /// patch it now using the current end of the buffer.
        func finalizePendingIfNeeded() {
            guard let lenPos = pendingLengthPosition else { return }
            finalize(at: lenPos)
            pendingLengthPosition = nil
        }
        
        func finalize(at lengthPosition: Int) {
            let valueStart = lengthPosition + MemoryLayout<UInt32>.size
            let valueLength = storage.data.count - valueStart
            precondition(valueLength >= 0, "Negative value length in keyed container")
            storage.replaceUInt32(at: lengthPosition, with: UInt32(valueLength))
        }
        
        deinit {
            // Container is going away; if the last key's value was a nested
            // container and there was no "next key" to trigger the patch,
            // finalize it now.
            finalizePendingIfNeeded()
        }
    }
    
    /// Single shared scope for this keyed container (copied structs share it).
    private let scope: Scope
    
    /// Position in the global data where we stored the UInt32 keyCount placeholder.
    private let countPosition: Int
    private var count: UInt32 = 0
    
    var codingPath: [CodingKey] {
        get { storage.codingPath }
        set { storage.setCodingPath(newValue) }
    }
    
    init(encoder: _BinaryEncoder) {
        self.encoder = encoder
        self.scope = Scope(storage: encoder.storage)
        
        let storage = encoder.storage
        self.countPosition = storage.data.count
        storage.write(UInt32(0)) // placeholder, will be patched later
    }
    
    // MARK: - Internal helpers
    
    /// Starts a new key/value entry.
    ///  - Finalizes any *previous* pending nested value.
    ///  - Writes the key name and bumps the key count.
    ///  - Reserves 4 bytes for this key’s `[UInt32 valueLength]`.
    private mutating func beginKeyValue(_ key: Key) -> Int {
        // If the previous key's value was a nested container, patch
        // its length now before starting a new key.
        scope.finalizePendingIfNeeded()
        
        // Write the key name as String (your String format is length+utf8).
        storage.write(key.stringValue)
        
        // Bump key count and patch it at the reserved position.
        count &+= 1
        storage.replaceUInt32(at: countPosition, with: count)
        
        // Reserve 4 bytes for the value length.
        let lengthPosition = storage.data.count
        storage.write(UInt32(0)) // placeholder
        return lengthPosition
    }
    
    /// Patches the value length for a key whose encoding is complete *now*.
    private mutating func endKeyValue(at lengthPosition: Int) {
        scope.finalize(at: lengthPosition)
    }
    
    // MARK: - Nil / presence
    
    mutating func encodeNil(forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(false) // presence flag only
        endKeyValue(at: lenPos)
    }
    
    // MARK: - Concrete primitives
    
    mutating func encode(_ value: Bool, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(value)
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: String, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(value)
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: Double, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(value)
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: Float, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(value)  // Native Float encoding (version 2+)
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: Int, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(Int64(value))
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: Int8, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(Int64(value))
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: Int16, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(Int64(value))
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: Int32, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(Int64(value))
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: Int64, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(value)
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: UInt, forKey key: Key) throws {
        guard value <= UInt(Int64.max) else {
            throw EncodingError.invalidValue(
                value,
                .init(codingPath: codingPath + [key],
                      debugDescription: "UInt too large for Int64 wire format: \(value)")
            )
        }
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(Int64(value))
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: UInt8, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(Int64(value))
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: UInt16, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(Int64(value))
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: UInt32, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(Int64(value))
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: UInt64, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(value)  // Native UInt64 encoding (version 2+)
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: Data, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(value)
        endKeyValue(at: lenPos)
    }
    
    mutating func encode(_ value: UUID, forKey key: Key) throws {
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        storage.write(value)
        endKeyValue(at: lenPos)
    }
    
    // MARK: - Generic Encodable
    
    mutating func encode<T>(_ value: T, forKey key: Key) throws where T : Encodable {
        let optional = value as? _OptionalEncodingShim
        // Fast path: primitives use the specialized implementations above.
        if optional != nil || isLeaf(T.self) {
            if let data = value as? Data {
                try encode(data, forKey: key)
                return
            }
            if let uuid = value as? UUID {
                try encode(uuid, forKey: key)
                return
            }
            if let string = value as? String {
                try encode(string, forKey: key)
                return
            }
            if let bool = value as? Bool {
                try encode(bool, forKey: key)
                return
            }
            if let int = value as? Int {
                try encode(int, forKey: key)
                return
            }
            if let int8 = value as? Int8 {
                try encode(int8, forKey: key)
                return
            }
            if let int16 = value as? Int16 {
                try encode(int16, forKey: key)
                return
            }
            if let int32 = value as? Int32 {
                try encode(int32, forKey: key)
                return
            }
            if let int64 = value as? Int64 {
                try encode(int64, forKey: key)
                return
            }
            if let uint = value as? UInt {
                try encode(uint, forKey: key)
                return
            }
            if let uint8 = value as? UInt8 {
                try encode(uint8, forKey: key)
                return
            }
            if let uint16 = value as? UInt16 {
                try encode(uint16, forKey: key)
                return
            }
            if let uint32 = value as? UInt32 {
                try encode(uint32, forKey: key)
                return
            }
            if let uint64 = value as? UInt64 {
                try encode(uint64, forKey: key)
                return
            }
            if let double = value as? Double {
                try encode(double, forKey: key)
                return
            }
            if let float = value as? Float {
                try encode(float, forKey: key)
                return
            }
        }
        
        // ✅ Special-case Optional<Wrapped> so dictionaries encode nil correctly.
        if let optional {
            let lenPos = beginKeyValue(key)

            if optional._isNil {
                storage.writePresence(false)          // nil
            } else {
                storage.writePresence(true)           // some
                try optional._encodeWrapped(to: encoder) // encode wrapped directly
            }

            endKeyValue(at: lenPos)
            return
        }

        
        // Structured / user types: presence flag + nested encoding.
        let lenPos = beginKeyValue(key)
        storage.writePresence(true)
        
        storage.appendCodingPath(key)
        defer { storage.removeLastCodingKey() }
        
        try value.encode(to: encoder)
        endKeyValue(at: lenPos)
    }
    
    // MARK: - Optionals
    
    mutating func encodeIfPresent<T>(_ value: T?, forKey key: Key) throws where T : Encodable {
        guard let value else {
            try encodeNil(forKey: key)
            return
        }
        try encode(value, forKey: key)
    }
    
    // MARK: - Nested containers
    
    // MARK: - Nested containers
    
    mutating func nestedContainer<NestedKey>(
        keyedBy type: NestedKey.Type,
        forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> where NestedKey : CodingKey {
        // This key's value is the entire nested keyed container.
        // NO presence flag here – the nested container will handle its own field presence.
        let lenPos = beginKeyValue(key)
        
        // Remember that this key's value length needs to be patched later,
        // after the nested container has finished writing.
        scope.pendingLengthPosition = lenPos
        
        storage.appendCodingPath(key)
        let nested = BinaryKeyedEncodingContainer<NestedKey>(encoder: encoder)
        storage.removeLastCodingKey()
        
        return KeyedEncodingContainer(nested)
    }
    
    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        // This key's value is the entire nested unkeyed container.
        // NO presence flag here either.
        let lenPos = beginKeyValue(key)
        
        scope.pendingLengthPosition = lenPos
        
        storage.appendCodingPath(key)
        let nested = BinaryUnkeyedEncodingContainer(encoder: encoder)
        storage.removeLastCodingKey()
        
        return nested
    }
    
    
    // MARK: - Super
    
    mutating func superEncoder() -> Encoder {
        encoder
    }
    
    mutating func superEncoder(forKey key: Key) -> Encoder {
        encoder
    }
}



// MARK: - Unkeyed container

fileprivate struct BinaryUnkeyedEncodingContainer: UnkeyedEncodingContainer, Sendable {
    let encoder: _BinaryEncoder
    
    private var storage: EncoderStorage { encoder.storage }
    
    // Position in the Data where we stored the count placeholder.
    private let countPosition: Int
    
    private(set) var count: Int = 0
    
    var codingPath: [CodingKey] {
        get { storage.codingPath }
        set { storage.setCodingPath(newValue) }
    }
    
    init(encoder: _BinaryEncoder) {
        self.encoder = encoder
        self.count = 0
        
        self.countPosition = encoder.storage.data.count
        encoder.storage.write(UInt32(0)) // placeholder
    }
    
    // MARK: - Internal helper
    
    private mutating func bumpCount() {
        count += 1
        storage.replaceCount(at: countPosition, with: UInt32(count))
    }
    
    private mutating func writeNilElement() {
        storage.writePresence(false)
        bumpCount()
    }
    
    // MARK: - Required methods
    
    mutating func encodeNil() throws {
        storage.writePresence(false)
        bumpCount()
    }
    
    mutating func encode(_ value: Bool) throws {
        storage.writePresence(true)
        storage.write(value)
        bumpCount()
    }
    
    mutating func encode(_ value: String) throws {
        storage.writePresence(true)
        storage.write(value)
        bumpCount()
    }
    
    mutating func encode(_ value: Double) throws {
        storage.writePresence(true)
        storage.write(value)
        bumpCount()
    }
    
    mutating func encode(_ value: Float) throws {
        storage.writePresence(true)
        storage.write(value)  // Native Float encoding (version 2+)
        bumpCount()
    }
    
    mutating func encode(_ value: Int) throws {
        storage.writePresence(true)
        storage.write(Int64(value))
        bumpCount()
    }
    
    mutating func encode(_ value: Int8) throws {
        storage.writePresence(true)
        storage.write(Int64(value))
        bumpCount()
    }
    
    mutating func encode(_ value: Int16) throws {
        storage.writePresence(true)
        storage.write(Int64(value))
        bumpCount()
    }
    
    mutating func encode(_ value: Int32) throws {
        storage.writePresence(true)
        storage.write(Int64(value))
        bumpCount()
    }
    
    mutating func encode(_ value: Int64) throws {
        storage.writePresence(true)
        storage.write(value)
        bumpCount()
    }
    
    mutating func encode(_ value: UInt) throws {
        guard value <= UInt(Int64.max) else {
            throw EncodingError.invalidValue(
                value,
                .init(codingPath: codingPath,
                      debugDescription: "UInt too large for Int64 wire format: \(value)")
            )
        }
        storage.writePresence(true)
        storage.write(Int64(value))
        bumpCount()
    }
    
    mutating func encode(_ value: UInt8) throws {
        storage.writePresence(true)
        storage.write(Int64(value))
        bumpCount()
    }
    
    mutating func encode(_ value: UInt16) throws {
        storage.writePresence(true)
        storage.write(Int64(value))
        bumpCount()
    }
    
    mutating func encode(_ value: UInt32) throws {
        storage.writePresence(true)
        storage.write(Int64(value))
        bumpCount()
    }
    
    mutating func encode(_ value: UInt64) throws {
        storage.writePresence(true)
        storage.write(value)  // Native UInt64 encoding (version 2+)
        bumpCount()
    }
    
    mutating func encode(_ value: Data) throws {
        storage.writePresence(true)
        storage.write(value)
        bumpCount()
    }
    
    mutating func encode(_ value: UUID) throws {
        storage.writePresence(true)
        storage.write(value)
        bumpCount()
    }
    
    mutating func encode<T>(_ value: T) throws where T: Encodable {
        // Special-case Optional<Wrapped> so arrays of optionals get a real nil flag.
        if let optional = value as? _OptionalEncodingShim {
            if optional._isNil {
                storage.writePresence(false)   // element is nil
                bumpCount()
            } else {
                storage.writePresence(true)    // element present
                try optional._encodeWrapped(to: encoder)
                bumpCount()
            }
            return
        }
        
        // Special-case leaf / primitive types
        if isLeaf(T.self) {
            if let data = value as? Data {
                try encode(data)
                return
            }
            if let uuid = value as? UUID {
                try encode(uuid)
                return
            }
            if let string = value as? String {
                try encode(string)
                return
            }
            if let bool = value as? Bool {
                try encode(bool)
                return
            }
            if let int = value as? Int {
                try encode(int)
                return
            }
            if let int8 = value as? Int8 {
                try encode(int8)
                return
            }
            if let int16 = value as? Int16 {
                try encode(int16)
                return
            }
            if let int32 = value as? Int32 {
                try encode(int32)
                return
            }
            if let int64 = value as? Int64 {
                try encode(int64)
                return
            }
            if let uint = value as? UInt {
                try encode(uint)
                return
            }
            if let uint8 = value as? UInt8 {
                try encode(uint8)
                return
            }
            if let uint16 = value as? UInt16 {
                try encode(uint16)
                return
            }
            if let uint32 = value as? UInt32 {
                try encode(uint32)
                return
            }
            if let uint64 = value as? UInt64 {
                try encode(uint64)
                return
            }
            if let double = value as? Double {
                try encode(double)
                return
            }
            if let float = value as? Float {
                try encode(float)
                return
            }
        }
        
        // Fallback for structured types
        storage.writePresence(true)
        try value.encode(to: encoder)
        bumpCount()
    }
    
    
    // MARK: - Nested containers
    
    mutating func nestedContainer<NestedKey>(
        keyedBy type: NestedKey.Type
    ) -> KeyedEncodingContainer<NestedKey> where NestedKey : CodingKey {
        storage.writePresence(true)
        bumpCount()
        let nested = BinaryKeyedEncodingContainer<NestedKey>(encoder: encoder)
        return KeyedEncodingContainer(nested)
    }
    
    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        storage.writePresence(true)
        bumpCount()
        return BinaryUnkeyedEncodingContainer(encoder: encoder)
    }
    
    mutating func superEncoder() -> Encoder {
        encoder
    }
}


// MARK: - Single value container
fileprivate struct BinarySingleValueEncodingContainer: SingleValueEncodingContainer, Sendable {
    
    let encoder: _BinaryEncoder
    private var storage: EncoderStorage { encoder.storage }
    
    var codingPath: [CodingKey] {
        get { storage.codingPath }
        set { storage.setCodingPath(newValue) }
    }
    
    init(encoder: _BinaryEncoder) {
        self.encoder = encoder
    }
    
    mutating func encodeNil() throws {}
    
    mutating func encode(_ value: Bool) throws {
        // Single value containers don't use presence flags
        storage.write(value)
    }
    
    mutating func encode(_ value: String) throws {
        // Single value containers don't use presence flags
        storage.write(value)
    }
    
    mutating func encode(_ value: Double) throws {
        // Single value containers don't use presence flags
        storage.write(value)
    }
    
    mutating func encode(_ value: Int) throws {
        // Single value containers don't use presence flags
        storage.write(Int64(value))
    }
    
    mutating func encode(_ value: Int64) throws {
        storage.write(value)
    }
    
    mutating func encode(_ value: Data) throws {
        // Single value containers don't use presence flags
        storage.write(value)
    }
    
    mutating func encode(_ value: UUID) throws {
        // Single value containers don't use presence flags
        storage.write(value)
    }
    
    mutating func encode<T>(_ value: T) throws where T : Encodable {
        
        if isLeaf(T.self) || value is _OptionalEncodingShim {
            if let data = value as? Data {
                try encode(data)
                return
            }
            if let uuid = value as? UUID {
                try encode(uuid)
                return
            }
            if let string = value as? String {
                try encode(string)
                return
            }
            if let bool = value as? Bool {
                try encode(bool)
                return
            }
            if let int = value as? Int {
                try encode(int)
                return
            }
            if let int = value as? Int8 {
                try encode(int)
                return
            }
            if let int = value as? Int16 {
                try encode(int)
                return
            }
            if let int = value as? Int32 {
                try encode(int)
                return
            }
            if let int64 = value as? Int64 {
                try encode(int64)
                return
            }
            if let int = value as? UInt {
                try encode(int)
                return
            }
            if let int = value as? UInt8 {
                try encode(int)
                return
            }
            if let int = value as? UInt16 {
                try encode(int)
                return
            }
            if let int = value as? UInt32 {
                try encode(int)
                return
            }
            if let int = value as? UInt64 {
                try encode(int)
                return
            }
            if let double = value as? Double {
                try encode(double)
                return
            }
            if let int = value as? Float {
                try encode(int)
                return
            }
        }
        
        // For other types, let them choose their own container (usually keyed/unkeyed)
        try value.encode(to: encoder)
    }
    
    mutating func encode(_ value: Int8) throws {
        storage.write(Int64(value))
    }
    
    mutating func encode(_ value: Int16) throws {
        storage.write(Int64(value))
    }
    
    mutating func encode(_ value: Int32) throws {
        storage.write(Int64(value))
    }
    
    mutating func encode(_ value: UInt) throws {
        guard value <= UInt(Int64.max) else {
            throw EncodingError.invalidValue(
                value,
                .init(codingPath: codingPath,
                      debugDescription: "UInt too large for Int64 wire format: \(value)")
            )
        }
        storage.write(Int64(value))
    }
    
    mutating func encode(_ value: UInt8) throws {
        storage.write(Int64(value))
    }
    
    mutating func encode(_ value: UInt16) throws {
        storage.write(Int64(value))
    }
    
    mutating func encode(_ value: UInt32) throws {
        storage.write(Int64(value))
    }
    
    mutating func encode(_ value: UInt64) throws {
        storage.write(value)  // Native UInt64 encoding (version 2+)
    }
    
    mutating func encode(_ value: Float) throws {
        storage.write(value)  // Native Float encoding (version 2+)
    }
}


