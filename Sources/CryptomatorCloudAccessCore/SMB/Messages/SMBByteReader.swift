//
//  SMBByteReader.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// Reads the little-endian fields of a server's message. It checks every length and offset before it uses it, and throws `SMBError.unexpectedResponse` instead of reading outside the data, so server data is read only through it.
struct SMBByteReader {
	private let data: Data
	/// The position of the next field, counted from the start of the data.
	private(set) var offset = 0

	var remainingCount: Int {
		return data.count - offset
	}

	init(_ data: Data) {
		self.data = data
	}

	mutating func readUInt8() throws -> UInt8 {
		return try readInteger()
	}

	mutating func readUInt16() throws -> UInt16 {
		return try readInteger()
	}

	mutating func readUInt32() throws -> UInt32 {
		return try readInteger()
	}

	mutating func readUInt64() throws -> UInt64 {
		return try readInteger()
	}

	mutating func readBytes(_ count: Int) throws -> Data {
		let bytes = try bytes(at: offset, count: count)
		offset += count
		return bytes
	}

	mutating func skip(_ count: Int) throws {
		_ = try readBytes(count)
	}

	/// Moves to an absolute position, which may lie before the current one.
	mutating func seek(to offset: Int) throws {
		guard (0 ... data.count).contains(offset) else {
			throw SMBError.unexpectedResponse
		}
		self.offset = offset
	}

	/// Skips the padding up to the next multiple of the alignment.
	mutating func align(to alignment: Int) throws {
		try skip((alignment - offset % alignment) % alignment)
	}

	/// Returns a range of the data without moving. The bytes are a slice, which shares its memory with the data.
	func bytes(at offset: Int, count: Int) throws -> Data {
		guard offset >= 0, count >= 0, offset <= data.count, count <= data.count - offset else {
			throw SMBError.unexpectedResponse
		}
		let startIndex = data.startIndex + offset
		return data[startIndex ..< startIndex + count]
	}

	private mutating func readInteger<Value: FixedWidthInteger>() throws -> Value {
		let bytes = try readBytes(MemoryLayout<Value>.size)
		return bytes.withUnsafeBytes { Value(littleEndian: $0.loadUnaligned(as: Value.self)) }
	}
}

/// Appends the fields of a message, which are little-endian unless the method says otherwise.
struct SMBByteWriter {
	private(set) var data: Data

	init(capacity: Int = 0) {
		self.data = Data(capacity: capacity)
	}

	mutating func append(_ value: some FixedWidthInteger) {
		withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
	}

	mutating func appendBigEndian(_ value: some FixedWidthInteger) {
		withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
	}

	mutating func append(_ bytes: Data) {
		data.append(bytes)
	}

	mutating func appendZeros(_ count: Int) {
		data.append(Data(count: count))
	}

	mutating func align(to alignment: Int) {
		appendZeros((alignment - data.count % alignment) % alignment)
	}
}

extension String {
	var utf16LittleEndianData: Data {
		return utf16.reduce(into: SMBByteWriter(capacity: utf16.count * 2)) { $0.append($1) }.data
	}

	/// Returns `nil` for an odd number of bytes or an unpaired surrogate, because the string would then not name the server's item.
	init?(utf16LittleEndian data: Data) {
		guard data.count.isMultiple(of: 2) else {
			return nil
		}
		let codeUnits = data.withUnsafeBytes { bytes in
			(0 ..< bytes.count / 2).map { UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self)) }
		}
		let string = String(decoding: codeUnits, as: UTF16.self)
		guard string.utf16.elementsEqual(codeUnits) else {
			return nil
		}
		self = string
	}
}
