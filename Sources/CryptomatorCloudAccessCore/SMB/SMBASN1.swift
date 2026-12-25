//
//  SMBASN1.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The few DER structures of SPNEGO (RFC 4178) that a login with NTLM exchanges.
enum SMBASN1 {
	struct Element {
		let tag: UInt8
		let content: Data
	}

	static let sequenceTag: UInt8 = 0x30
	static let octetStringTag: UInt8 = 0x04
	static let objectIdentifierTag: UInt8 = 0x06
	static let enumeratedTag: UInt8 = 0x0A

	static func contextTag(_ number: UInt8) -> UInt8 {
		return 0xA0 | number
	}

	static func encode(_ tag: UInt8, _ contents: Data...) -> Data {
		let length = contents.reduce(0) { $0 + $1.count }
		var data = Data([tag])
		if length < 0x80 {
			data.append(UInt8(length))
		} else {
			let lengthBytes = withUnsafeBytes(of: UInt32(length).bigEndian) { Data($0.drop { $0 == 0 }) }
			data.append(0x80 | UInt8(lengthBytes.count))
			data.append(lengthBytes)
		}
		return contents.reduce(into: data) { $0.append($1) }
	}

	/// Decodes the elements that follow each other in the data.
	static func decodeElements(_ data: Data) throws -> [Element] {
		var reader = SMBByteReader(data)
		var elements = [Element]()
		while reader.remainingCount > 0 {
			let tag = try reader.readUInt8()
			let length = try readLength(from: &reader)
			try elements.append(Element(tag: tag, content: reader.readBytes(length)))
		}
		return elements
	}

	/// Decodes data that consists of one element with the given tag, and returns its content.
	static func decodeContent(of data: Data, tag: UInt8) throws -> Data {
		let elements = try decodeElements(data)
		guard elements.count == 1, let element = elements.first, element.tag == tag else {
			throw SMBError.unexpectedResponse
		}
		return element.content
	}

	private static func readLength(from reader: inout SMBByteReader) throws -> Int {
		let firstByte = try reader.readUInt8()
		guard firstByte & 0x80 != 0 else {
			return Int(firstByte)
		}
		let lengthByteCount = Int(firstByte & 0x7F)
		guard (1 ... 3).contains(lengthByteCount) else {
			throw SMBError.unexpectedResponse
		}
		return try reader.readBytes(lengthByteCount).reduce(0) { $0 << 8 | Int($1) }
	}
}

/// The messages of SPNEGO, which wrap the ones of NTLM.
enum SPNEGO {
	enum State: UInt8 {
		case acceptCompleted = 0
		case acceptIncomplete = 1
		case reject = 2
		case requestMIC = 3
	}

	/// The server's `NegTokenResp`.
	struct Response {
		let state: State?
		let responseToken: Data?
		let mechanismListMIC: Data?

		/// - Throws: `SMBError.unexpectedResponse` if the data is no such token, or if the server chose another mechanism than NTLM.
		init(_ data: Data) throws {
			let sequence = try SMBASN1.decodeContent(of: SMBASN1.decodeContent(of: data, tag: SMBASN1.contextTag(1)), tag: SMBASN1.sequenceTag)
			var fields = [UInt8: Data]()
			for element in try SMBASN1.decodeElements(sequence) {
				guard fields.updateValue(element.content, forKey: element.tag) == nil else {
					throw SMBError.unexpectedResponse
				}
			}
			self.state = try fields[SMBASN1.contextTag(0)].map { field in
				let content = try SMBASN1.decodeContent(of: field, tag: SMBASN1.enumeratedTag)
				guard content.count == 1, let state = content.first.flatMap(State.init(rawValue:)) else {
					throw SMBError.unexpectedResponse
				}
				return state
			}
			if let mechanism = fields[SMBASN1.contextTag(1)], mechanism != SPNEGO.ntlmMechanism {
				throw SMBError.unexpectedResponse
			}
			self.responseToken = try fields[SMBASN1.contextTag(2)].map { try SMBASN1.decodeContent(of: $0, tag: SMBASN1.octetStringTag) }
			self.mechanismListMIC = try fields[SMBASN1.contextTag(3)].map { try SMBASN1.decodeContent(of: $0, tag: SMBASN1.octetStringTag) }
		}
	}

	private static let spnegoMechanism = SMBASN1.encode(SMBASN1.objectIdentifierTag, Data([0x2B, 0x06, 0x01, 0x05, 0x05, 0x02]))
	private static let ntlmMechanism = SMBASN1.encode(SMBASN1.objectIdentifierTag, Data([0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x02, 0x02, 0x0A]))

	/// The encoded list of the mechanisms that the client offers, over which both sides compute the `mechListMIC`.
	static let mechanismList = SMBASN1.encode(SMBASN1.sequenceTag, ntlmMechanism)

	/// The client's first message, the `NegTokenInit`.
	static func initialToken(_ token: Data) -> Data {
		let mechanisms = SMBASN1.encode(SMBASN1.contextTag(0), mechanismList)
		let mechanismToken = SMBASN1.encode(SMBASN1.contextTag(2), SMBASN1.encode(SMBASN1.octetStringTag, token))
		return SMBASN1.encode(0x60, spnegoMechanism, SMBASN1.encode(SMBASN1.contextTag(0), SMBASN1.encode(SMBASN1.sequenceTag, mechanisms, mechanismToken)))
	}

	/// The client's last message, a `NegTokenResp`.
	static func finalToken(_ token: Data, mechanismListMIC: Data) -> Data {
		let responseToken = SMBASN1.encode(SMBASN1.contextTag(2), SMBASN1.encode(SMBASN1.octetStringTag, token))
		let mic = SMBASN1.encode(SMBASN1.contextTag(3), SMBASN1.encode(SMBASN1.octetStringTag, mechanismListMIC))
		return SMBASN1.encode(SMBASN1.contextTag(1), SMBASN1.encode(SMBASN1.sequenceTag, responseToken, mic))
	}
}
