//
//  SMBCryptoTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptoKit
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	struct SMBCryptoTests {
		/// RFC 1320, A.5.
		@Test(arguments: [
			("", "31d6cfe0d16ae931b73c59d7e0c089c0"),
			("a", "bde52cb31de33e46245e05fbdbd6fb24"),
			("abc", "a448017aaf21d8525fc10ae87aa6729d"),
			("message digest", "d9130a8164549fe818874806e1c7014b"),
			("abcdefghijklmnopqrstuvwxyz", "d79e1c308aa5bbcdeea8ed63df412da9"),
			("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "043f8582f241db351ce627e153e7f0e4"),
			("12345678901234567890123456789012345678901234567890123456789012345678901234567890", "e33b4ddc9c38f2199c3e7b164fcc0536")
		])
		func md4(message: String, digest: String) {
			#expect(SMBCrypto.md4(Data(message.utf8)).hexEncodedString() == digest)
		}

		/// RFC 4493, section 4.
		@Test(arguments: [(0, "bb1d6929e95937287fa37d129b756746"), (16, "070a16b46b4d4144f79bdd9dd04a287c"), (40, "dfa66747de9ae63030ca32611497c827"), (64, "51f0bebf7e3b9d92fc49741779363cfe")])
		func cmac(length: Int, tag: String) {
			let message = Data(hex: "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710").prefix(length)

			for pieceLength in [1, 7, 16, 17, 64] {
				var cmac = AESCMAC(key: Data(hex: "2b7e151628aed2a6abf7158809cf4f3c"))
				for offset in stride(from: 0, to: length, by: pieceLength) {
					cmac.update(message.dropFirst(offset).prefix(pieceLength))
				}
				#expect(cmac.finalize().hexEncodedString() == tag, "\(pieceLength)")
			}
		}

		/// NIST SP 800-38C, appendix C, examples 1 to 3.
		@Test(arguments: [
			CCMCase(nonce: "10111213141516", associatedData: 0 ..< 8, plaintext: 0x20 ..< 0x24, ciphertext: "7162015b", tag: "4dac255d"),
			CCMCase(nonce: "1011121314151617", associatedData: 0 ..< 16, plaintext: 0x20 ..< 0x30, ciphertext: "d2a1f0e051ea5f62081a7792073d593d", tag: "1fc64fbfaccd"),
			CCMCase(nonce: "101112131415161718191a1b", associatedData: 0 ..< 20, plaintext: 0x20 ..< 0x38, ciphertext: "e3b201a9f5b71a7a9b1ceaeccd97e70b6176aad9a4428aa5", tag: "484392fbc1b09951")
		])
		func ccm(testCase: CCMCase) {
			let key = Data(0x40 ..< 0x50)
			var data = Data(testCase.plaintext)

			let tag = AESCCM.seal(&data, key: key, nonce: Data(hex: testCase.nonce), authenticating: Data(testCase.associatedData), tagLength: testCase.tag.count / 2)

			#expect(data.hexEncodedString() == testCase.ciphertext)
			#expect(tag.hexEncodedString() == testCase.tag)
			#expect(AESCCM.open(&data, tag: tag, key: key, nonce: Data(hex: testCase.nonce), authenticating: Data(testCase.associatedData)))
			#expect(data == Data(testCase.plaintext))
		}

		/// The lengths that SMB uses, with a message that is longer than one step of the implementation. The expected values come from Python's `cryptography` package.
		@Test
		func ccmWithLengthsOfSMB() {
			let plaintext = Data((0 ..< 5000).map { UInt8($0 % 251) })
			var data = plaintext

			let tag = AESCCM.seal(&data, key: Data(0 ..< 16), nonce: Data(0 ..< 11), authenticating: Data(0 ..< 32))

			#expect(Data(SHA256.hash(data: data)).hexEncodedString() == "bb8034de0d320baa5d890d25a361a9b0637598f23e7cf99606902aff074cd035")
			#expect(tag.hexEncodedString() == "1021b36f503349182f880302ce821b5d")
		}

		@Test
		func ccmRefusesChangedInput() {
			let (key, nonce, associatedData) = (Data(0 ..< 16), Data(0 ..< 11), Data(0 ..< 32))
			var ciphertext = Data(0 ..< 20)
			let tag = AESCCM.seal(&ciphertext, key: key, nonce: nonce, authenticating: associatedData)

			var data = ciphertext
			#expect(AESCCM.open(&data, tag: tag, key: key, nonce: nonce, authenticating: associatedData))
			data = ciphertext
			data[3] ^= 1
			#expect(!AESCCM.open(&data, tag: tag, key: key, nonce: nonce, authenticating: associatedData))
			data = ciphertext
			#expect(!AESCCM.open(&data, tag: tag, key: key, nonce: nonce, authenticating: Data(1 ..< 33)))
			data = ciphertext
			#expect(!AESCCM.open(&data, tag: Data(tag.reversed()), key: key, nonce: nonce, authenticating: associatedData))
		}

		/// The keys that Microsoft published for SMB 3.0 and 3.1.1 ("SMB 2 and SMB 3 security in Windows 10: the anatomy of signing and cryptographic keys").
		@Test(arguments: [
			("7CD451825D0450D235424E44BA6E78CC", "SMB2AESCMAC\0", Data("SmbSign\0".utf8), "0B7E9C5CAC36C0F6EA9AB275298CEDCE"),
			("7CD451825D0450D235424E44BA6E78CC", "SMB2AESCCM\0", Data("ServerIn \0".utf8), "FAD27796665B313EBB578F388632B4F7"),
			("7CD451825D0450D235424E44BA6E78CC", "SMB2AESCCM\0", Data("ServerOut\0".utf8), "B0F0427F7CEB416D1D9DCC0CD4F99447"),
			("270E1BA896585EEB7AF3472D3B4C75A7", "SMBSigningKey\0", MicrosoftExample.preauthenticationHash, "73FE7A9A77BEF0BDE49C650D8CCB5F76"),
			("270E1BA896585EEB7AF3472D3B4C75A7", "SMBC2SCipherKey\0", MicrosoftExample.preauthenticationHash, "629BCBC54422A0F572B97F45989B6073"),
			("270E1BA896585EEB7AF3472D3B4C75A7", "SMBS2CCipherKey\0", MicrosoftExample.preauthenticationHash, "E2AF0DCEFAC68DA71A0DFBD0D1350D74")
		])
		func keyDerivation(sessionKey: String, label: String, context: Data, key: String) {
			#expect(SMBCrypto.deriveKey(from: Data(hex: sessionKey), label: Data(label.utf8), context: context) == Data(hex: key))
		}

		/// The last reply of the login in Microsoft's example for SMB 3.1.1.
		@Test
		func signatureOfPublishedReply() throws {
			let protection = SMBMessageProtection(sessionKey: MicrosoftExample.sessionKey, dialect: .smb311, cipher: .aes128GCM, preauthenticationHash: MicrosoftExample.preauthenticationHash)
			var message = MicrosoftExample.finalSessionSetupReply
			var reader = SMBByteReader(message)
			let header = try SMBHeader(from: &reader)

			#expect(header.signature == Data(hex: "EBE146DA120BA25FC3376A49DFE31BC1"))
			#expect(protection.isSigned(message, header: header))
			message[message.endIndex - 1] ^= 1
			#expect(!protection.isSigned(message, header: header))
		}

		@Test
		func signatureNeedsFlag() {
			let protection = SMBMessageProtection(sessionKey: MicrosoftExample.sessionKey, dialect: .smb210, cipher: nil, preauthenticationHash: Data())
			var header = SMBHeader(command: 1, credits: 1, messageID: 1)
			let message = makeData { header.encode(to: &$0) }
			header.signature = protection.signature(of: message)

			#expect(!protection.isSigned(message, header: header))
		}

		/// `SMBMessageProtection` encrypts only as the client, so the test encrypts the server's message itself with the published key.
		@Test(arguments: [SMBCipher.aes128CCM, .aes128GCM])
		func decryptedMessageMustBelongToSessionAndBeComplete(cipher: SMBCipher) throws {
			let client = SMBMessageProtection(sessionKey: MicrosoftExample.sessionKey, dialect: .smb311, cipher: cipher, preauthenticationHash: MicrosoftExample.preauthenticationHash)
			let message = Data("message".utf8)
			let frame = try SMBTestCipher.encrypt(message, key: MicrosoftExample.serverEncryptionKey, cipher: cipher, nonce: Data((0 ..< cipher.nonceLength).map { UInt8($0) }), sessionID: 7)

			#expect(try client.decrypt(frame, sessionID: 7) == message)
			#expect(throws: SMBError.signatureMismatch) { try client.decrypt(frame, sessionID: 8) }
			#expect(throws: SMBError.unexpectedResponse) { try client.decrypt(frame.dropLast(), sessionID: 7) }
			#expect(throws: SMBError.unexpectedResponse) { try client.decrypt(frame.prefix(51), sessionID: 7) }
			for index in [4, 20, 52, 58] {
				var changed = frame
				changed[index] ^= 1
				#expect(throws: SMBError.signatureMismatch, "\(index)") { try client.decrypt(changed, sessionID: 7) }
			}
		}

		@Test(arguments: [SMBCipher.aes128CCM, .aes128GCM])
		func encryptionNeverRepeatsNonce(cipher: SMBCipher) throws {
			var protection = SMBMessageProtection(sessionKey: MicrosoftExample.sessionKey, dialect: .smb302, cipher: cipher, preauthenticationHash: Data())

			let nonces = try Set((0 ..< 1000).map { _ in try protection.encrypt(Data(), sessionID: 1)[20 ..< 20 + cipher.nonceLength] })

			#expect(nonces.count == 1000)
		}
	}
}

struct CCMCase: Sendable {
	let nonce: String
	let associatedData: Range<UInt8>
	let plaintext: Range<UInt8>
	let ciphertext: String
	let tag: String
}

/// The values of Microsoft's example for a login with SMB 3.1.1.
enum MicrosoftExample {
	static let sessionKey = Data(hex: "270E1BA896585EEB7AF3472D3B4C75A7")
	static let preauthenticationHash = Data(hex: "0DD13628CC3ED218EF9DF9772D436D0887AB9814BFAE63A80AA845F36909DB7928622DDDAD522D9751640A459762C5A9D6BB084CBB3CE6BDADEF5D5BCE3C6C01")
	/// The client's decryption key.
	static let serverEncryptionKey = Data(hex: "E2AF0DCEFAC68DA71A0DFBD0D1350D74")
	static let finalSessionSetupReply = Data(hex: "FE534D4240000100000000000100800009000000000000000300000000000000FFFE0000000000001900000000100000EBE146DA120BA25FC3376A49DFE31BC10900000048001D00A11B3019A0030A0100A3120410010000003B453CDC3524164200000000")
}

/// Encrypts and decrypts messages with a given key, as a server does.
enum SMBTestCipher {
	static func encrypt(_ message: Data, key: Data, cipher: SMBCipher, nonce: Data, sessionID: UInt64) throws -> Data {
		var header = SMBTransformHeader(nonce: nonce, messageLength: UInt32(message.count), sessionID: sessionID)
		let associatedData = Data(encoded(header)[SMBTransformHeader.authenticatedRange])
		var data = message
		switch cipher {
		case .aes128CCM:
			header.tag = AESCCM.seal(&data, key: key, nonce: nonce, authenticating: associatedData)
		case .aes128GCM:
			let box = try AES.GCM.seal(message, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce), authenticating: associatedData)
			(data, header.tag) = (box.ciphertext, box.tag)
		}
		return encoded(header) + data
	}

	static func decrypt(_ frame: Data, key: Data, cipher: SMBCipher) throws -> Data {
		var reader = SMBByteReader(frame)
		let header = try SMBTransformHeader(from: &reader)
		var data = Data(frame.dropFirst(SMBTransformHeader.length))
		let associatedData = Data(frame.dropFirst(20).prefix(32))
		let nonce = header.nonce.prefix(cipher.nonceLength)
		switch cipher {
		case .aes128CCM:
			try #require(AESCCM.open(&data, tag: header.tag, key: key, nonce: nonce, authenticating: associatedData))
			return data
		case .aes128GCM:
			let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: data, tag: header.tag)
			return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: associatedData)
		}
	}

	private static func encoded(_ header: SMBTransformHeader) -> Data {
		var writer = SMBByteWriter()
		header.encode(to: &writer)
		return writer.data
	}
}

extension Data {
	/// Decodes hex digits, which a test writes as a literal.
	init(hex: String) {
		let digits = Array(hex.utf8).map { UInt8(String(UnicodeScalar($0)), radix: 16)! }
		self.init(stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] })
	}
}
