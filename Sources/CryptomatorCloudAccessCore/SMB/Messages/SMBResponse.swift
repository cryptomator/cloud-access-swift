//
//  SMBResponse.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The information about an open file that `QUERY_INFO` reads.
enum SMBFileInformationClass: UInt8 {
	case fileNumber = 6
	case networkOpen = 34
	case attributeTag = 35

	static let informationType: UInt8 = 1

	var length: Int {
		switch self {
		case .fileNumber, .attributeTag:
			return 8
		case .networkOpen:
			return 56
		}
	}
}

struct SMBFileAttributes: OptionSet {
	let rawValue: UInt32

	static let directory = SMBFileAttributes(rawValue: 0x010)
	static let reparsePoint = SMBFileAttributes(rawValue: 0x400)

	private static let symbolicLinkTag: UInt32 = 0xA000_000C
	private static let mountPointTag: UInt32 = 0xA000_0003

	/// - Parameter reparseTag: The tag of a reparse point. Windows also uses reparse points for deduplicated files and files in the cloud, which are what their attributes say.
	func itemType(reparseTag: UInt32) -> CloudItemType {
		if contains(.reparsePoint), [SMBFileAttributes.symbolicLinkTag, SMBFileAttributes.mountPointTag].contains(reparseTag) {
			return .symlink
		}
		return contains(.directory) ? .folder : .file
	}
}

/// The size and the times that tell whether a file changed.
struct SMBFileVersion: Equatable, Sendable {
	let size: UInt64
	let lastWriteTime: SMBFileTime
	let changeTime: SMBFileTime
}

struct SMBSessionFlags: OptionSet {
	let rawValue: UInt16

	static let guest = SMBSessionFlags(rawValue: 0x1)
	static let anonymous = SMBSessionFlags(rawValue: 0x2)
	static let encryptData = SMBSessionFlags(rawValue: 0x4)
}

/// The replies that hold more than a status. A `message` is the whole reply, because offsets count from the start of the header, and an `output` is what `queryOutput(_:)` returned.
enum SMBResponse {
	struct SessionSetup {
		let flags: SMBSessionFlags
		let token: Data

		init(_ message: Data) throws {
			var reader = try SMBResponse.bodyReader(of: message, structureSize: 9)
			self.flags = try SMBSessionFlags(rawValue: reader.readUInt16())
			let offset = try Int(reader.readUInt16())
			self.token = try reader.bytes(at: offset, count: Int(reader.readUInt16()))
		}
	}

	struct TreeConnect {
		private static let encryptDataFlag: UInt32 = 0x8000

		let shareType: UInt8
		let encryptsData: Bool

		init(_ message: Data) throws {
			var reader = try SMBResponse.bodyReader(of: message, structureSize: 16)
			self.shareType = try reader.readUInt8()
			try reader.skip(1)
			self.encryptsData = try reader.readUInt32() & TreeConnect.encryptDataFlag != 0
		}
	}

	struct Create {
		let version: SMBFileVersion
		let attributes: SMBFileAttributes
		let fileID: SMBFileID

		init(_ message: Data) throws {
			var reader = try SMBResponse.bodyReader(of: message, structureSize: 89)
			// The lock, the flags, the action, the creation time and the access time.
			try reader.skip(2 + 4 + 16)
			let lastWriteTime = try SMBFileTime(rawValue: reader.readUInt64())
			let changeTime = try SMBFileTime(rawValue: reader.readUInt64())
			try reader.skip(8)
			self.version = try SMBFileVersion(size: SMBResponse.checkedSize(reader.readUInt64()), lastWriteTime: lastWriteTime, changeTime: changeTime)
			self.attributes = try SMBFileAttributes(rawValue: reader.readUInt32())
			try reader.skip(4)
			self.fileID = try SMBFileID(rawValue: Data(reader.readBytes(SMBFileID.length)))
		}
	}

	/// Returns the data of a `READ`.
	static func readData(_ message: Data) throws -> Data {
		var reader = try bodyReader(of: message, structureSize: 17)
		let offset = try Int(reader.readUInt8())
		try reader.skip(1)
		return try reader.bytes(at: offset, count: Int(reader.readUInt32()))
	}

	/// Returns the number of bytes that a `WRITE` wrote.
	static func writtenCount(_ message: Data) throws -> Int {
		var reader = try bodyReader(of: message, structureSize: 17)
		try reader.skip(2)
		return try Int(reader.readUInt32())
	}

	static func ioctlOutput(_ message: Data) throws -> Data {
		var reader = try bodyReader(of: message, structureSize: 49)
		// The control code, the handle and the input's range.
		try reader.skip(2 + 4 + SMBFileID.length + 8)
		let offset = try Int(reader.readUInt32())
		return try reader.bytes(at: offset, count: Int(reader.readUInt32()))
	}

	/// Returns the output of `QUERY_INFO` or `QUERY_DIRECTORY`.
	static func queryOutput(_ message: Data) throws -> Data {
		var reader = try bodyReader(of: message, structureSize: 9)
		let offset = try Int(reader.readUInt16())
		return try reader.bytes(at: offset, count: Int(reader.readUInt32()))
	}

	/// Returns `nil` for 0 and for all bits set, which both say that there is no number (MS-FSCC 2.1.9). ReFS sends the latter for an item whose number doesn't fit.
	static func fileNumber(_ output: Data) throws -> UInt64? {
		var reader = SMBByteReader(output)
		let number = try reader.readUInt64()
		return number == 0 || number == .max ? nil : number
	}

	static func fileVersion(_ output: Data) throws -> SMBFileVersion {
		var reader = SMBByteReader(output)
		try reader.skip(16)
		let lastWriteTime = try SMBFileTime(rawValue: reader.readUInt64())
		let changeTime = try SMBFileTime(rawValue: reader.readUInt64())
		try reader.skip(8)
		return try SMBFileVersion(size: checkedSize(reader.readUInt64()), lastWriteTime: lastWriteTime, changeTime: changeTime)
	}

	static func attributesAndReparseTag(_ output: Data) throws -> (SMBFileAttributes, reparseTag: UInt32) {
		var reader = SMBByteReader(output)
		return try (SMBFileAttributes(rawValue: reader.readUInt32()), reader.readUInt32())
	}

	/// - Throws: `SMBError.unexpectedResponse` for a size that doesn't fit into an `Int`, as which the library reports sizes.
	fileprivate static func checkedSize(_ size: UInt64) throws -> UInt64 {
		guard size <= UInt64(Int.max) else {
			throw SMBError.unexpectedResponse
		}
		return size
	}

	private static func bodyReader(of message: Data, structureSize: UInt16) throws -> SMBByteReader {
		var reader = SMBByteReader(message)
		try reader.seek(to: SMBHeader.length)
		try reader.readStructureSize(structureSize)
		return reader
	}
}

/// An entry of a folder listing (`FileIdBothDirectoryInformation`).
struct SMBDirectoryEntry {
	static let informationClass: UInt8 = 0x25

	/// `nil` if the name isn't valid UTF-16.
	let name: String?
	let itemType: CloudItemType
	let version: SMBFileVersion

	/// Decodes the output of one `QUERY_DIRECTORY` and passes each entry but those of the folder itself and its parent to `body`.
	static func decode(_ output: Data, _ body: (SMBDirectoryEntry) throws -> Void) throws {
		var entryOffset = 0
		while true {
			var reader = SMBByteReader(output)
			try reader.seek(to: entryOffset)
			let nextOffset = try Int(reader.readUInt32())
			let entry = try SMBDirectoryEntry(from: &reader)
			if entry.name != ".", entry.name != ".." {
				try body(entry)
			}
			guard nextOffset > 0 else {
				return
			}
			// Entries that overlap would let a short reply cost far more time than its length.
			guard nextOffset >= reader.offset - entryOffset else {
				throw SMBError.unexpectedResponse
			}
			entryOffset += nextOffset
		}
	}

	/// Reads an entry from behind the offset of the next one.
	private init(from reader: inout SMBByteReader) throws {
		// The index, the creation time and the access time.
		try reader.skip(4 + 16)
		let lastWriteTime = try SMBFileTime(rawValue: reader.readUInt64())
		let changeTime = try SMBFileTime(rawValue: reader.readUInt64())
		self.version = try SMBFileVersion(size: SMBResponse.checkedSize(reader.readUInt64()), lastWriteTime: lastWriteTime, changeTime: changeTime)
		try reader.skip(8)
		let attributes = try SMBFileAttributes(rawValue: reader.readUInt32())
		let nameLength = try Int(reader.readUInt32())
		// A reparse point has its tag in place of the size of its extended attributes.
		self.itemType = try attributes.itemType(reparseTag: reader.readUInt32())
		// The short name and the file number.
		try reader.skip(2 + 24 + 2 + 8)
		self.name = try String(utf16LittleEndian: reader.readBytes(nameLength))
	}
}
