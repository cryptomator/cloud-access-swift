//
//  SMBNegotiation.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

enum SMBDialect: UInt16, CaseIterable, Comparable {
	case smb202 = 0x0202
	case smb210 = 0x0210
	case smb300 = 0x0300
	case smb302 = 0x0302
	case smb311 = 0x0311

	static func < (lhs: SMBDialect, rhs: SMBDialect) -> Bool {
		return lhs.rawValue < rhs.rawValue
	}
}

enum SMBCipher: UInt16 {
	case aes128CCM = 1
	case aes128GCM = 2
}

struct SMBCapabilities: OptionSet {
	let rawValue: UInt32

	static let largeMTU = SMBCapabilities(rawValue: 0x04)
	static let encryption = SMBCapabilities(rawValue: 0x40)
}

/// What the client offers in its first message, which the downgrade check repeats. Tests force a protocol version or a cipher by offering it alone.
struct SMBNegotiationOffer: Sendable {
	/// Signing is enabled and required.
	static let securityMode: UInt16 = 0x3
	fileprivate static let preauthenticationContext: UInt16 = 1
	fileprivate static let encryptionContext: UInt16 = 2
	fileprivate static let sha512: UInt16 = 1

	var dialects = SMBDialect.allCases
	var ciphers: [SMBCipher] = [.aes128GCM, .aes128CCM]
	var clientGUID = UUID()

	/// Older dialects define no capabilities for the client.
	var capabilities: SMBCapabilities {
		return dialects.contains { $0 >= .smb300 } ? [.largeMTU, .encryption] : []
	}

	func encodeRequest(salt: Data) -> Data {
		var writer = SMBByteWriter()
		writer.append(UInt16(36))
		writer.append(UInt16(dialects.count))
		writer.append(SMBNegotiationOffer.securityMode)
		writer.append(UInt16(0))
		writer.append(capabilities.rawValue)
		writer.append(clientGUID.data)
		let dialectsLength = dialects.count * 2
		let contextOffset = (SMBHeader.length + 36 + dialectsLength + 7) / 8 * 8
		let hasContexts = dialects.contains(.smb311)
		writer.append(UInt32(hasContexts ? contextOffset : 0))
		writer.append(UInt16(hasContexts ? 2 : 0))
		writer.append(UInt16(0))
		for dialect in dialects {
			writer.append(dialect.rawValue)
		}
		guard hasContexts else {
			return writer.data
		}
		writer.appendZeros(contextOffset - SMBHeader.length - writer.data.count)
		var preauthentication = SMBByteWriter()
		preauthentication.append(UInt16(1))
		preauthentication.append(UInt16(salt.count))
		preauthentication.append(SMBNegotiationOffer.sha512)
		preauthentication.append(salt)
		var encryption = SMBByteWriter()
		encryption.append(UInt16(ciphers.count))
		for cipher in ciphers {
			encryption.append(cipher.rawValue)
		}
		for (type, data) in [(SMBNegotiationOffer.preauthenticationContext, preauthentication.data), (SMBNegotiationOffer.encryptionContext, encryption.data)] {
			// The header has 64 bytes, so an offset in the body is aligned if one in the message is.
			writer.align(to: 8)
			writer.append(type)
			writer.append(UInt16(data.count))
			writer.append(UInt32(0))
			writer.append(data)
		}
		return writer.data
	}

	/// The input of `FSCTL_VALIDATE_NEGOTIATE_INFO`.
	func encodeValidation() -> Data {
		var writer = SMBByteWriter()
		writer.append(capabilities.rawValue)
		writer.append(clientGUID.data)
		writer.append(SMBNegotiationOffer.securityMode)
		writer.append(UInt16(dialects.count))
		for dialect in dialects {
			writer.append(dialect.rawValue)
		}
		return writer.data
	}
}

/// The server's answer to the first message, checked against the offer.
struct SMBNegotiationResult: Equatable {
	let dialect: SMBDialect
	let securityMode: UInt16
	let serverGUID: UUID
	let capabilities: SMBCapabilities
	let maxReadLength: Int
	let maxWriteLength: Int
	/// The cipher that both sides support, or `nil` if there is none.
	let cipher: SMBCipher?

	/// - Parameter message: The whole reply, because its offsets count from the start of the header.
	init(_ message: Data, offer: SMBNegotiationOffer) throws {
		var reader = SMBByteReader(message)
		try reader.seek(to: SMBHeader.length)
		try reader.readStructureSize(65)
		self.securityMode = try reader.readUInt16()
		guard let dialect = try SMBDialect(rawValue: reader.readUInt16()), offer.dialects.contains(dialect) else {
			throw SMBError.unexpectedResponse
		}
		self.dialect = dialect
		let contextCount = try Int(reader.readUInt16())
		self.serverGUID = try UUID(reader.readBytes(16))
		self.capabilities = try SMBCapabilities(rawValue: reader.readUInt32())
		try reader.skip(4)
		self.maxReadLength = try Int(reader.readUInt32())
		self.maxWriteLength = try Int(reader.readUInt32())
		guard maxReadLength > 0, maxWriteLength > 0 else {
			throw SMBError.unexpectedResponse
		}
		try reader.skip(20)
		let contextOffset = try Int(reader.readUInt32())
		if dialect == .smb311 {
			try reader.seek(to: contextOffset)
			self.cipher = try SMBNegotiationResult.readCipher(from: &reader, contextCount: contextCount, offer: offer)
		} else {
			let encrypts = dialect >= .smb300 && capabilities.contains(.encryption) && offer.ciphers.contains(.aes128CCM)
			self.cipher = encrypts ? .aes128CCM : nil
		}
	}

	private static func readCipher(from reader: inout SMBByteReader, contextCount: Int, offer: SMBNegotiationOffer) throws -> SMBCipher? {
		var preauthenticationCount = 0
		var cipherIDs = [UInt16]()
		for _ in 0 ..< contextCount {
			try reader.align(to: 8)
			let type = try reader.readUInt16()
			let length = try Int(reader.readUInt16())
			try reader.skip(4)
			var context = try SMBByteReader(reader.readBytes(length))
			switch type {
			case SMBNegotiationOffer.preauthenticationContext:
				let algorithmCount = try context.readUInt16()
				_ = try context.readUInt16()
				guard algorithmCount == 1, try context.readUInt16() == SMBNegotiationOffer.sha512 else {
					throw SMBError.unexpectedResponse
				}
				preauthenticationCount += 1
			case SMBNegotiationOffer.encryptionContext:
				guard try context.readUInt16() == 1 else {
					throw SMBError.unexpectedResponse
				}
				try cipherIDs.append(context.readUInt16())
			default:
				break
			}
		}
		guard preauthenticationCount == 1, cipherIDs.count <= 1 else {
			throw SMBError.unexpectedResponse
		}
		// The cipher 0 says that the server supports none of the offered ones.
		guard let cipherID = cipherIDs.first, cipherID != 0 else {
			return nil
		}
		guard let cipher = SMBCipher(rawValue: cipherID), offer.ciphers.contains(cipher) else {
			throw SMBError.unexpectedResponse
		}
		return cipher
	}

	/// Whether the output of `FSCTL_VALIDATE_NEGOTIATE_INFO` confirms this result.
	func isConfirmed(byValidation output: Data) -> Bool {
		var writer = SMBByteWriter()
		writer.append(capabilities.rawValue)
		writer.append(serverGUID.data)
		writer.append(securityMode)
		writer.append(dialect.rawValue)
		return output == writer.data
	}
}

/// The first message of SMB1, which tells a server that speaks only SMB1 from one that isn't an SMB server.
enum SMB1Negotiation {
	static let request: Data = {
		let dialects = ["NT LM 0.12", "SMB 2.002", "SMB 2.???"].reduce(into: Data()) { $0.append(Data([2]) + Data($1.utf8) + Data([0])) }
		var writer = SMBByteWriter()
		writer.append(protocolID)
		writer.append(UInt8(0x72))
		writer.appendZeros(4)
		writer.append(Data([0x18, 0x53, 0xC8]))
		writer.appendZeros(12)
		writer.append(Data([0xFF, 0xFF, 0xFE, 0xFF, 0, 0, 0, 0]))
		writer.append(UInt8(0))
		writer.append(UInt16(dialects.count))
		writer.append(dialects)
		return writer.data
	}()

	static let protocolID = Data([0xFF, 0x53, 0x4D, 0x42])

	static func isReply(_ message: Data) -> Bool {
		return message.starts(with: protocolID)
	}
}

extension SMBByteReader {
	/// Every body starts with its fixed size, which tells whether the reply has the expected structure.
	mutating func readStructureSize(_ size: UInt16) throws {
		guard try readUInt16() == size else {
			throw SMBError.unexpectedResponse
		}
	}
}

extension UUID {
	var data: Data {
		return withUnsafeBytes(of: uuid) { Data($0) }
	}

	init(_ data: Data) {
		precondition(data.count == 16)
		self.init(uuid: data.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })
	}
}
