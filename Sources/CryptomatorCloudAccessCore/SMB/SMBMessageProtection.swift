//
//  SMBMessageProtection.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptoKit
import Foundation

/// The keys of a session, with which it signs, encrypts and checks its messages (MS-SMB2 3.1.4).
struct SMBMessageProtection {
	private let dialect: SMBDialect
	private let signingKey: Data
	private let encryptionKey: Data
	private let decryptionKey: Data
	private let cipher: SMBCipher?
	private let noncePrefix = Data.random(count: 4)
	private var nonceCounter = UInt64.random(in: .min ... .max)

	var canEncrypt: Bool {
		return cipher != nil
	}

	/// - Parameter sessionKey: The 16 bytes that the login agreed on.
	/// - Parameter preauthenticationHash: The hash over the messages up to the last request of the login, which only SMB 3.1.1 uses.
	init(sessionKey: Data, dialect: SMBDialect, cipher: SMBCipher?, preauthenticationHash: Data) {
		func derive(_ label: String, _ context: Data) -> Data {
			return SMBCrypto.deriveKey(from: sessionKey, label: Data("\(label)\0".utf8), context: context)
		}
		self.dialect = dialect
		self.cipher = cipher
		switch dialect {
		case .smb202, .smb210:
			self.signingKey = sessionKey
			self.encryptionKey = Data()
			self.decryptionKey = Data()
		case .smb300, .smb302:
			self.signingKey = derive("SMB2AESCMAC", Data("SmbSign\0".utf8))
			self.encryptionKey = derive("SMB2AESCCM", Data("ServerIn \0".utf8))
			self.decryptionKey = derive("SMB2AESCCM", Data("ServerOut\0".utf8))
		case .smb311:
			self.signingKey = derive("SMBSigningKey", preauthenticationHash)
			self.encryptionKey = derive("SMBC2SCipherKey", preauthenticationHash)
			self.decryptionKey = derive("SMBS2CCipherKey", preauthenticationHash)
		}
	}

	/// Computes the signature of a message, whatever its signature field holds.
	func signature(of message: Data) -> Data {
		let start = message.startIndex
		let parts = [message[start ..< start + SMBHeader.signatureRange.lowerBound], Data(count: SMBHeader.signatureRange.count), message[(start + SMBHeader.signatureRange.upperBound)...]]
		if dialect < .smb300 {
			var hmac = HMAC<SHA256>(key: SymmetricKey(data: signingKey))
			parts.forEach { hmac.update(data: $0) }
			return Data(hmac.finalize().prefix(16))
		}
		var cmac = AESCMAC(key: signingKey)
		parts.forEach { cmac.update($0) }
		return cmac.finalize()
	}

	func isSigned(_ message: Data, header: SMBHeader) -> Bool {
		return header.flags.contains(.signed) && SMBCrypto.isEqualInConstantTime(header.signature, signature(of: message))
	}

	/// Returns the message with the transform header in front of it.
	mutating func encrypt(_ message: Data, sessionID: UInt64) throws -> Data {
		guard let cipher else {
			throw SMBError.encryptionUnavailable
		}
		nonceCounter &+= 1
		let nonce = withUnsafeBytes(of: nonceCounter.littleEndian) { Data($0) } + noncePrefix.prefix(cipher.nonceLength - 8)
		var header = SMBTransformHeader(nonce: nonce, messageLength: UInt32(message.count), sessionID: sessionID)
		let ciphertext: Data
		switch cipher {
		case .aes128CCM:
			var data = message
			header.tag = AESCCM.seal(&data, key: encryptionKey, nonce: nonce, authenticating: header.authenticatedData)
			ciphertext = data
		case .aes128GCM:
			let box = try AES.GCM.seal(message, using: SymmetricKey(data: encryptionKey), nonce: AES.GCM.Nonce(data: nonce), authenticating: header.authenticatedData)
			header.tag = box.tag
			ciphertext = box.ciphertext
		}
		var writer = SMBByteWriter(capacity: SMBTransformHeader.length + ciphertext.count)
		header.encode(to: &writer)
		writer.append(ciphertext)
		return writer.data
	}

	/// - Throws: `SMBError.signatureMismatch` if the message isn't the server's, and `SMBError.unexpectedResponse` if it is malformed.
	func decrypt(_ frame: Data, sessionID: UInt64) throws -> Data {
		var reader = SMBByteReader(frame)
		let header = try SMBTransformHeader(from: &reader)
		guard let cipher, header.sessionID == sessionID else {
			throw SMBError.signatureMismatch
		}
		guard Int(header.messageLength) == reader.remainingCount else {
			throw SMBError.unexpectedResponse
		}
		let ciphertext = try reader.readBytes(reader.remainingCount)
		let nonce = header.nonce.prefix(cipher.nonceLength)
		// The header is authenticated as it arrived, because its reserved field needn't be zero.
		let authenticatedData = try reader.bytes(at: SMBTransformHeader.authenticatedRange.lowerBound, count: SMBTransformHeader.authenticatedRange.count)
		switch cipher {
		case .aes128CCM:
			var data = Data(ciphertext)
			guard AESCCM.open(&data, tag: header.tag, key: decryptionKey, nonce: nonce, authenticating: authenticatedData) else {
				throw SMBError.signatureMismatch
			}
			return data
		case .aes128GCM:
			do {
				let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext, tag: header.tag)
				return try AES.GCM.open(box, using: SymmetricKey(data: decryptionKey), authenticating: authenticatedData)
			} catch {
				throw SMBError.signatureMismatch
			}
		}
	}
}

extension SMBCipher {
	var nonceLength: Int {
		switch self {
		case .aes128CCM:
			return 11
		case .aes128GCM:
			return 12
		}
	}
}

private extension SMBTransformHeader {
	var authenticatedData: Data {
		var writer = SMBByteWriter(capacity: SMBTransformHeader.length)
		encode(to: &writer)
		return writer.data[SMBTransformHeader.authenticatedRange]
	}
}
