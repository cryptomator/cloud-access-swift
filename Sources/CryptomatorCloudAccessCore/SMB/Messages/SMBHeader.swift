//
//  SMBHeader.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

enum SMBCommand: UInt16 {
	case negotiate = 0
	case sessionSetup = 1
	case treeConnect = 3
	case create = 5
	case close = 6
	case flush = 7
	case read = 8
	case write = 9
	case ioctl = 11
	case echo = 13
	case queryDirectory = 14
	case queryInfo = 16
	case setInfo = 17
}

/// The header that starts every SMB 2 and 3 message (MS-SMB2 2.2.1).
struct SMBHeader {
	struct Flags: OptionSet {
		let rawValue: UInt32

		static let serverToClient = Flags(rawValue: 0x1)
		static let asynchronous = Flags(rawValue: 0x2)
		static let signed = Flags(rawValue: 0x8)
	}

	static let length = 64
	static let protocolID = Data([0xFE, 0x53, 0x4D, 0x42])
	static let signatureRange = 48 ..< 64
	/// The message ID of a message that answers no request.
	static let unsolicitedMessageID = UInt64.max

	var creditCharge: UInt16 = 0
	var status = SMBStatus.success
	var command: UInt16
	/// The credits that a request asks for, or that a reply grants.
	var credits: UInt16
	var flags: Flags = []
	/// The offset of the next reply in the same frame, or 0 for the last one.
	var nextOffset: UInt32 = 0
	var messageID: UInt64
	var treeID: UInt32 = 0
	var sessionID: UInt64 = 0
	var signature = Data(count: 16)

	/// Whether the reply only announces that the final one follows later.
	var isInterim: Bool {
		return status == .pending && flags.contains(.asynchronous)
	}

	init(command: UInt16, credits: UInt16, messageID: UInt64) {
		self.command = command
		self.credits = credits
		self.messageID = messageID
	}

	init(from reader: inout SMBByteReader) throws {
		guard try reader.readBytes(4) == SMBHeader.protocolID, try reader.readUInt16() == SMBHeader.length else {
			throw SMBError.unexpectedResponse
		}
		self.creditCharge = try reader.readUInt16()
		self.status = try SMBStatus(rawValue: reader.readUInt32())
		self.command = try reader.readUInt16()
		self.credits = try reader.readUInt16()
		self.flags = try Flags(rawValue: reader.readUInt32())
		self.nextOffset = try reader.readUInt32()
		self.messageID = try reader.readUInt64()
		// An asynchronous reply holds the ID of the operation in these 4 bytes and in those of `treeID`.
		try reader.skip(4)
		self.treeID = try reader.readUInt32()
		self.sessionID = try reader.readUInt64()
		self.signature = try reader.readBytes(16)
	}

	func encode(to writer: inout SMBByteWriter) {
		writer.append(SMBHeader.protocolID)
		writer.append(UInt16(SMBHeader.length))
		writer.append(creditCharge)
		writer.append(status.rawValue)
		writer.append(command)
		writer.append(credits)
		writer.append(flags.rawValue)
		writer.append(nextOffset)
		writer.append(messageID)
		writer.appendZeros(4)
		writer.append(treeID)
		writer.append(sessionID)
		writer.append(signature)
	}
}

/// The header that starts an encrypted message of SMB 3 (MS-SMB2 2.2.41).
struct SMBTransformHeader {
	static let length = 52
	static let protocolID = Data([0xFD, 0x53, 0x4D, 0x42])
	/// The part of the header that the encryption authenticates.
	static let authenticatedRange = 20 ..< 52
	private static let isEncrypted: UInt16 = 1

	var tag: Data
	/// 16 bytes, of which the cipher uses the first ones.
	let nonce: Data
	let messageLength: UInt32
	let sessionID: UInt64

	init(nonce: Data, messageLength: UInt32, sessionID: UInt64) {
		self.tag = Data(count: 16)
		self.nonce = nonce + Data(count: 16 - nonce.count)
		self.messageLength = messageLength
		self.sessionID = sessionID
	}

	init(from reader: inout SMBByteReader) throws {
		guard try reader.readBytes(4) == SMBTransformHeader.protocolID else {
			throw SMBError.unexpectedResponse
		}
		self.tag = try reader.readBytes(16)
		self.nonce = try reader.readBytes(16)
		self.messageLength = try reader.readUInt32()
		try reader.skip(2)
		guard try reader.readUInt16() == SMBTransformHeader.isEncrypted else {
			throw SMBError.unexpectedResponse
		}
		self.sessionID = try reader.readUInt64()
	}

	func encode(to writer: inout SMBByteWriter) {
		writer.append(SMBTransformHeader.protocolID)
		writer.append(tag)
		writer.append(nonce)
		writer.append(messageLength)
		writer.append(UInt16(0))
		writer.append(SMBTransformHeader.isEncrypted)
		writer.append(sessionID)
	}
}

/// The 4 bytes with a message's length that precede it on a TCP connection.
enum SMBFrame {
	static let headerLength = 4
	static let maxLength = 0xFFFFFF

	static func header(forLength length: Int) -> Data {
		precondition(length <= maxLength)
		return withUnsafeBytes(of: UInt32(length).bigEndian) { Data($0) }
	}

	static func length(fromHeader header: Data) throws -> Int {
		guard header.count == headerLength, header.first == 0 else {
			throw SMBError.unexpectedResponse
		}
		return header.reduce(0) { $0 << 8 | Int($1) }
	}
}
