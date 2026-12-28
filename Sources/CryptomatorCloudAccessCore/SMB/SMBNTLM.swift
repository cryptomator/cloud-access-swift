//
//  SMBNTLM.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptoKit
import Foundation

/**
 The client's side of a login with NTLMv2 (MS-NLMP), which the server answers with one challenge.

 It never sends an LMv1 or NTLMv1 response, and it refuses a server that doesn't grant the flags that the keys of the session depend on.
 */
struct SMBNTLM {
	struct Flags: OptionSet {
		let rawValue: UInt32

		static let unicode = Flags(rawValue: 0x0000_0001)
		static let requestTarget = Flags(rawValue: 0x0000_0004)
		static let sign = Flags(rawValue: 0x0000_0010)
		static let ntlm = Flags(rawValue: 0x0000_0200)
		static let alwaysSign = Flags(rawValue: 0x0000_8000)
		static let extendedSessionSecurity = Flags(rawValue: 0x0008_0000)
		static let targetInfo = Flags(rawValue: 0x0080_0000)
		static let version = Flags(rawValue: 0x0200_0000)
		static let use128BitKeys = Flags(rawValue: 0x2000_0000)
		static let keyExchange = Flags(rawValue: 0x4000_0000)

		static let required: Flags = [.unicode, .sign, .extendedSessionSecurity, .use128BitKeys, .keyExchange]
		static let requested: Flags = required.union([.requestTarget, .ntlm, .alwaysSign, .targetInfo, .version])
	}

	/// The random values of a login, which tests replace.
	struct Randomness {
		var clientChallenge = Data.random(count: 8)
		var exportedSessionKey = Data.random(count: 16)
	}

	/// The last message and the session key that the client chose and sends encrypted in it.
	struct Authentication {
		let message: Data
		let exportedSessionKey: Data
	}

	/// The attributes of the target info.
	enum AttributeID: UInt16 {
		case endOfList = 0
		case netBIOSComputerName = 1
		case netBIOSDomainName = 2
		case flags = 6
		case timestamp = 7
		case targetName = 9
	}

	struct Challenge {
		let flags: Flags
		let serverChallenge: Data
		let attributes: [(id: UInt16, value: Data)]

		init(_ message: Data) throws {
			var reader = SMBByteReader(message)
			guard try reader.readBytes(8) == SMBNTLM.signature, try reader.readUInt32() == 2 else {
				throw SMBError.unexpectedResponse
			}
			try reader.skip(8)
			self.flags = try Flags(rawValue: reader.readUInt32())
			self.serverChallenge = try reader.readBytes(8)
			try reader.skip(8)
			let targetInfoLength = try Int(reader.readUInt16())
			// The answer repeats the target info, so a long one wouldn't fit into it.
			guard targetInfoLength <= SMBNTLM.maxTargetInfoLength else {
				throw SMBError.unexpectedResponse
			}
			try reader.skip(2)
			let targetInfo = try reader.bytes(at: Int(reader.readUInt32()), count: targetInfoLength)
			self.attributes = try Challenge.decodeAttributes(targetInfo)
			guard flags.isSuperset(of: .required), value(of: .netBIOSComputerName) != nil, value(of: .netBIOSDomainName) != nil else {
				throw SMBError.unexpectedResponse
			}
		}

		func value(of id: AttributeID) -> Data? {
			return attributes.first { $0.id == id.rawValue }?.value
		}

		private static func decodeAttributes(_ data: Data) throws -> [(id: UInt16, value: Data)] {
			var reader = SMBByteReader(data)
			var attributes = [(id: UInt16, value: Data)]()
			while true {
				let id = try reader.readUInt16()
				let value = try reader.readBytes(Int(reader.readUInt16()))
				if id == AttributeID.endOfList.rawValue {
					return attributes
				}
				attributes.append((id, value))
			}
		}
	}

	private static let signature = Data("NTLMSSP\0".utf8)
	private static let version = Data([10, 0, 0, 0, 0, 0, 0, 15])
	private static let headerLength = 88
	private static let micOffset = 72
	private static let micIsPresent: UInt32 = 0x2
	/// Well below the 65,535 bytes that the length fields of NTLM and SMB can express, which leaves room for the header and the wrapping by SPNEGO.
	private static let maxPayloadLength = 60000
	private static let maxTargetInfoLength = 8 * 1024

	let username: String
	let password: String
	let domain: String
	let host: String
	var randomness = Randomness()
	var now: @Sendable () -> Date = { Date() }

	/// The first message, which `authenticate(challengeMessage:)` includes in its checksum.
	let negotiateMessage: Data = {
		var writer = SMBByteWriter()
		writer.append(signature)
		writer.append(UInt32(1))
		writer.append(Flags.requested.rawValue)
		writer.appendZeros(16)
		writer.append(version)
		return writer.data
	}()

	init(username: String, password: String, domain: String?, host: String) {
		self.username = username
		self.password = password
		self.domain = domain ?? ""
		self.host = host
	}

	/// - Throws: `SMBError.unexpectedResponse` if the challenge is malformed, grants fewer flags than required, or doesn't name the server, and `SMBError.status` for a username or domain that is too long.
	func authenticate(challengeMessage: Data) throws -> Authentication {
		let challenge = try Challenge(challengeMessage)
		let serverTimestamp = challenge.value(of: .timestamp)
		let responseKey = SMBNTLM.responseKey(username: username, password: password, domain: domain)
		let clientData = makeClientData(challenge: challenge, serverTimestamp: serverTimestamp)
		let proof = SMBCrypto.hmacMD5(key: responseKey, challenge.serverChallenge + clientData)
		let lmResponse = serverTimestamp == nil ? SMBCrypto.hmacMD5(key: responseKey, challenge.serverChallenge + randomness.clientChallenge) + randomness.clientChallenge : Data(count: 24)
		let keyExchangeKey = SMBCrypto.hmacMD5(key: responseKey, proof)
		let payload = [
			lmResponse,
			proof + clientData,
			domain.utf16LittleEndianData,
			username.utf16LittleEndianData,
			Data(),
			SMBCrypto.rc4(key: keyExchangeKey, randomness.exportedSessionKey)
		]
		guard payload.reduce(0, { $0 + $1.count }) <= SMBNTLM.maxPayloadLength else {
			throw SMBError.status(SMBStatus.nameTooLong.rawValue)
		}
		var message = SMBNTLM.makeAuthenticateMessage(payload: payload, flags: challenge.flags.intersection(.requested))
		if serverTimestamp != nil {
			let mic = SMBCrypto.hmacMD5(key: randomness.exportedSessionKey, negotiateMessage + challengeMessage + message)
			message.replaceSubrange(SMBNTLM.micOffset ..< SMBNTLM.headerLength, with: mic)
		}
		return Authentication(message: message, exportedSessionKey: randomness.exportedSessionKey)
	}

	/// The key of all responses, which MS-NLMP calls `NTOWFv2`. Only the username is uppercased.
	static func responseKey(username: String, password: String, domain: String) -> Data {
		return SMBCrypto.hmacMD5(key: SMBCrypto.md4(password.utf16LittleEndianData), (uppercased(username) + domain).utf16LittleEndianData)
	}

	/// Windows maps each character to one character, so `ß` stays as it is.
	private static func uppercased(_ string: String) -> String {
		var result = String.UnicodeScalarView()
		for scalar in string.unicodeScalars {
			let mapping = scalar.properties.uppercaseMapping.unicodeScalars
			result.append(mapping.count == 1 ? mapping[mapping.startIndex] : scalar)
		}
		return String(result)
	}

	/// The part of the NTLMv2 response that holds the time, the client's challenge and the target info.
	private func makeClientData(challenge: Challenge, serverTimestamp: Data?) -> Data {
		var attributes = challenge.attributes.filter { $0.id != AttributeID.targetName.rawValue }
		if serverTimestamp != nil {
			let flags = challenge.value(of: .flags).flatMap { value -> UInt32? in
				var reader = SMBByteReader(value)
				return try? reader.readUInt32()
			} ?? 0
			attributes.removeAll { $0.id == AttributeID.flags.rawValue }
			attributes.append((AttributeID.flags.rawValue, withUnsafeBytes(of: (flags | SMBNTLM.micIsPresent).littleEndian) { Data($0) }))
		}
		attributes.append((AttributeID.targetName.rawValue, "cifs/\(host)".utf16LittleEndianData))
		var writer = SMBByteWriter()
		writer.append(UInt16(0x0101))
		writer.appendZeros(6)
		writer.append(serverTimestamp ?? withUnsafeBytes(of: SMBFileTime(now()).rawValue.littleEndian) { Data($0) })
		writer.append(randomness.clientChallenge)
		writer.appendZeros(4)
		for attribute in attributes {
			writer.append(attribute.id)
			writer.append(UInt16(attribute.value.count))
			writer.append(attribute.value)
		}
		writer.appendZeros(8)
		return writer.data
	}

	/// - Parameter payload: The LM response, the NT response, the domain, the username, the workstation and the encrypted session key.
	private static func makeAuthenticateMessage(payload: [Data], flags: Flags) -> Data {
		var writer = SMBByteWriter()
		writer.append(signature)
		writer.append(UInt32(3))
		var payloadOffset = headerLength
		for field in payload {
			writer.append(UInt16(field.count))
			writer.append(UInt16(field.count))
			writer.append(UInt32(payloadOffset))
			payloadOffset += field.count
		}
		writer.append(flags.rawValue)
		writer.append(version)
		writer.appendZeros(headerLength - micOffset)
		for field in payload {
			writer.append(field)
		}
		return writer.data
	}
}

/// The signatures of NTLM (MS-NLMP 3.4.4.2) for the first message of each side, with which SPNEGO protects its list of mechanisms.
enum NTLMSignature {
	enum Sender: String {
		case client = "client-to-server"
		case server = "server-to-client"
	}

	static func sign(_ message: Data, from sender: Sender, exportedSessionKey: Data) -> Data {
		let sequenceNumber = Data(count: 4)
		let checksum = SMBCrypto.hmacMD5(key: key("signing", of: sender, exportedSessionKey), sequenceNumber + message).prefix(8)
		return Data([1, 0, 0, 0]) + SMBCrypto.rc4(key: key("sealing", of: sender, exportedSessionKey), checksum) + sequenceNumber
	}

	private static func key(_ purpose: String, of sender: Sender, _ exportedSessionKey: Data) -> Data {
		return Data(Insecure.MD5.hash(data: exportedSessionKey + Data("session key to \(sender.rawValue) \(purpose) key magic constant\0".utf8)))
	}
}

extension Data {
	static func random(count: Int) -> Data {
		var generator = SystemRandomNumberGenerator()
		return Data((0 ..< count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
	}
}
