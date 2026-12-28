//
//  SMBShareList.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The call of `NetrShareEnum` (MS-SRVS 3.1.4.8) over DCE/RPC, which lists the shares of a server.
enum SMBShareList {
	struct Share: Equatable {
		private static let kindMask: UInt32 = 0x0FFF_FFFF
		private static let specialFlag: UInt32 = 0x8000_0000

		let name: String
		let type: UInt32

		/// Whether the share holds files and isn't an administrative one such as `C$`.
		var isOrdinaryDisk: Bool {
			return type & Share.kindMask == 0 && type & Share.specialFlag == 0
		}
	}

	enum PacketType: UInt8 {
		case request = 0
		case response = 2
		case bind = 11
		case bindAcknowledgment = 12
	}

	/// One fragment of an answer.
	struct Fragment {
		let type: PacketType
		let isFirst: Bool
		let isLast: Bool
		/// The bytes behind the common header.
		let content: Data
	}

	static let pipeName = "srvsvc"
	static let maxFragmentLength = 4280
	static let maxOutputLength = 64 * 1024
	/// The longest answer that is read, in all its fragments together.
	static let maxAnswerLength = 1024 * 1024
	private static let commonHeaderLength = 16
	private static let shareEnumOperation: UInt16 = 15
	private static let serverServiceInterface = uuidData("C84F324B-7016-D301-1278-5A47BF6EE188")
	private static let ndrTransferSyntax = uuidData("045D888A-EB1C-C911-9FE8-08002B104860")

	static let bindPacket: Data = {
		var writer = SMBByteWriter()
		writer.append(UInt16(maxFragmentLength))
		writer.append(UInt16(maxFragmentLength))
		writer.append(UInt32(0))
		// One context with one transfer syntax.
		writer.append(UInt32(1))
		writer.append(UInt16(0))
		writer.append(UInt16(1))
		writer.append(serverServiceInterface)
		writer.append(UInt32(3))
		writer.append(ndrTransferSyntax)
		writer.append(UInt32(2))
		return makePacket(.bind, callID: 1, writer.data)
	}()

	static func requestPacket(serverName: String) -> Data {
		var stub = SMBByteWriter()
		stub.append(UInt32(1))
		let name = "\\\\\(serverName)\0"
		stub.append(UInt32(name.utf16.count))
		stub.append(UInt32(0))
		stub.append(UInt32(name.utf16.count))
		stub.append(name.utf16LittleEndianData)
		stub.align(to: 4)
		// An empty container of level 1.
		stub.append(UInt32(1))
		stub.append(UInt32(1))
		stub.append(UInt32(2))
		stub.append(UInt32(0))
		stub.append(UInt32(0))
		// No limit on the answer's length, and no position to resume from.
		stub.append(UInt32.max)
		stub.append(UInt32(0))
		var writer = SMBByteWriter()
		writer.append(UInt32(stub.data.count))
		writer.append(UInt16(0))
		writer.append(shareEnumOperation)
		writer.append(stub.data)
		return makePacket(.request, callID: 2, writer.data)
	}

	/// Returns the length of the fragment that starts with the given bytes, or `nil` if they are too few to tell.
	static func fragmentLength(_ data: Data) throws -> Int? {
		guard data.count >= commonHeaderLength else {
			return nil
		}
		var reader = SMBByteReader(data)
		try reader.skip(8)
		let length = try Int(reader.readUInt16())
		guard length >= commonHeaderLength else {
			throw SMBError.unexpectedResponse
		}
		return length
	}

	static func decodeFragment(_ data: Data) throws -> Fragment {
		var reader = SMBByteReader(data)
		guard try reader.readUInt8() == 5, try reader.readUInt8() == 0, let type = try PacketType(rawValue: reader.readUInt8()) else {
			throw SMBError.unexpectedResponse
		}
		let flags = try reader.readUInt8()
		// The integers are little-endian.
		guard try reader.readUInt8() == 0x10 else {
			throw SMBError.unexpectedResponse
		}
		try reader.skip(5)
		guard try reader.readUInt16() == 0 else {
			throw SMBError.unexpectedResponse
		}
		try reader.skip(4)
		return try Fragment(type: type, isFirst: flags & 1 != 0, isLast: flags & 2 != 0, content: reader.readBytes(reader.remainingCount))
	}

	static func checkBindAcknowledgment(_ fragment: Fragment) throws {
		guard fragment.type == .bindAcknowledgment else {
			throw SMBError.unexpectedResponse
		}
		var reader = SMBByteReader(fragment.content)
		try reader.skip(8)
		try reader.skip(Int(reader.readUInt16()))
		try reader.align(to: 4)
		guard try reader.readUInt8() == 1 else {
			throw SMBError.unexpectedResponse
		}
		try reader.skip(3)
		guard try reader.readUInt16() == 0 else {
			throw SMBError.unexpectedResponse
		}
	}

	/// Returns the part of the answer that a fragment holds.
	static func responseStub(of fragment: Fragment) throws -> Data {
		guard fragment.type == .response else {
			throw SMBError.unexpectedResponse
		}
		var reader = SMBByteReader(fragment.content)
		try reader.skip(8)
		return try reader.readBytes(reader.remainingCount)
	}

	/// - Throws: `SMBError.unexpectedResponse` if the answer is malformed, or if it isn't the complete list.
	static func decodeShares(_ stub: Data) throws -> [Share] {
		var reader = SMBByteReader(stub)
		guard try reader.readUInt32() == 1, try reader.readUInt32() == 1, try reader.readUInt32() != 0 else {
			throw SMBError.unexpectedResponse
		}
		let count = try Int(reader.readUInt32())
		var shares = [Share]()
		if try reader.readUInt32() != 0 {
			// Each entry takes 12 bytes, so a larger count can't be true.
			guard try reader.readUInt32() == count, count <= reader.remainingCount / 12 else {
				throw SMBError.unexpectedResponse
			}
			let entries = try (0 ..< count).map { _ in try (hasName: reader.readUInt32() != 0, type: reader.readUInt32(), hasRemark: reader.readUInt32() != 0) }
			for entry in entries {
				let name = try entry.hasName ? readString(from: &reader) : nil
				if entry.hasRemark {
					_ = try readString(from: &reader)
				}
				if let name {
					shares.append(Share(name: name, type: entry.type))
				}
			}
		} else if count != 0 {
			throw SMBError.unexpectedResponse
		}
		// The total count and the position to resume from.
		try reader.skip(4)
		if try reader.readUInt32() != 0 {
			try reader.skip(4)
		}
		guard try reader.readUInt32() == 0 else {
			throw SMBError.unexpectedResponse
		}
		return shares
	}

	/// Reads a string with its lengths and its terminating NUL. Returns `nil` if it isn't valid UTF-16.
	private static func readString(from reader: inout SMBByteReader) throws -> String? {
		try reader.skip(8)
		let codeUnitCount = try Int(reader.readUInt32())
		guard codeUnitCount > 0 else {
			throw SMBError.unexpectedResponse
		}
		let characters = try reader.readBytes(codeUnitCount * 2).dropLast(2)
		try reader.align(to: 4)
		return String(utf16LittleEndian: Data(characters))
	}

	private static func makePacket(_ type: PacketType, callID: UInt32, _ content: Data) -> Data {
		var writer = SMBByteWriter()
		writer.append(Data([5, 0, type.rawValue, 3, 0x10, 0, 0, 0]))
		writer.append(UInt16(commonHeaderLength + content.count))
		writer.append(UInt16(0))
		writer.append(callID)
		writer.append(content)
		return writer.data
	}

	/// - Parameter string: The bytes in the order in which they are sent, written like a UUID.
	private static func uuidData(_ string: String) -> Data {
		guard let uuid = UUID(uuidString: string) else {
			preconditionFailure("Invalid UUID \(string)")
		}
		return uuid.data
	}
}
