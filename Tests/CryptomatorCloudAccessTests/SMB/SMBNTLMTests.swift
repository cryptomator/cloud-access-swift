//
//  SMBNTLMTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	struct SMBNTLMTests {
		// MARK: - Published Values

		/// MS-NLMP 4.2.4.
		@Test
		func keysOfSpecificationExample() {
			let responseKey = SMBNTLM.responseKey(username: "User", password: "Password", domain: "Domain")
			let clientData = Data(hex: "01010000000000000000000000000000aaaaaaaaaaaaaaaa0000000002000c0044006f006d00610069006e0001000c005300650072007600650072000000000000000000")
			let proof = SMBCrypto.hmacMD5(key: responseKey, Data(hex: "0123456789abcdef") + clientData)
			let keyExchangeKey = SMBCrypto.hmacMD5(key: responseKey, proof)

			#expect(responseKey == Data(hex: "0c868a403bfd7a93a3001ef22ef02e3f"))
			#expect(proof == Data(hex: "68cd0ab851e51c96aabc927bebef6a1c"))
			#expect(keyExchangeKey == Data(hex: "8de40ccadbc14a82f15cb0ad0de95ca3"))
			#expect(SMBCrypto.rc4(key: keyExchangeKey, Data(repeating: 0x55, count: 16)) == Data(hex: "c5dad2544fc9799094ce1ce90bc9d03e"))
		}

		/// The `mechListMIC` in the last reply of Microsoft's example for SMB 3.1.1.
		@Test
		func mechanismListMICOfPublishedReply() throws {
			let token = try SPNEGO.Response(SMBResponse.SessionSetup(MicrosoftExample.finalSessionSetupReply).token)

			#expect(token.state == .acceptCompleted)
			#expect(token.mechanismListMIC == NTLMSignature.sign(SPNEGO.mechanismList, from: .server, exportedSessionKey: MicrosoftExample.sessionKey))
		}

		// MARK: - Whole Exchange

		/// The expected messages were computed by a separate Python script, for the user `Müller` of `Dom` with the password `Pässwörd` at `nas.local`, the client challenge `aa…`, the session key `55…` and, without a server's timestamp, the time `0x01D9000000000000`.
		@Test(arguments: [NTLMFixture.withTimestamp, .withoutTimestamp])
		func authentication(fixture: NTLMFixture) throws {
			let login = makeLogin()

			let authentication = try login.authenticate(challengeMessage: Data(hex: fixture.challenge))

			#expect(login.negotiateMessage == Data(hex: "4e544c4d535350000100000015828862000000000000000000000000000000000a0000000000000f"))
			#expect(authentication.message.hexEncodedString() == fixture.authentication)
			#expect(authentication.exportedSessionKey == Data(repeating: 0x55, count: 16))
		}

		@Test(arguments: [(NTLMSignature.Sender.client, "0100000022a3984fefbb9c3200000000"), (.server, "010000007dd6da05648a73ae00000000")])
		func mechanismListMIC(sender: NTLMSignature.Sender, mic: String) {
			#expect(NTLMSignature.sign(SPNEGO.mechanismList, from: sender, exportedSessionKey: Data(repeating: 0x55, count: 16)) == Data(hex: mic))
		}

		@Test
		func usernameIsUppercasedCharacterByCharacter() {
			#expect(SMBNTLM.responseKey(username: "straße", password: "", domain: "d") == SMBNTLM.responseKey(username: "STRAßE", password: "", domain: "d"))
			#expect(SMBNTLM.responseKey(username: "a", password: "", domain: "d") != SMBNTLM.responseKey(username: "a", password: "", domain: "D"))
		}

		@Test
		func everyLoginHasItsOwnRandomness() throws {
			let challenge = Data(hex: NTLMFixture.withTimestamp.challenge)

			let keys = try (0 ..< 2).map { _ in try SMBNTLM(username: "a", password: "b", domain: nil, host: "c").authenticate(challengeMessage: challenge).exportedSessionKey }

			#expect(keys[0] != keys[1])
			#expect(keys[0].count == 16)
		}

		// MARK: - Refused Challenges

		/// The flags start at byte 20. Each case clears one that the keys depend on: Unicode, signing, extended session security, 128-bit keys and key exchange.
		@Test(arguments: [(20, UInt8(0x01)), (20, 0x10), (22, 0x08), (23, 0x20), (23, 0x40)])
		func missingFlagIsRefused(offset: Int, flag: UInt8) {
			var challenge = Data(hex: NTLMFixture.withTimestamp.challenge)
			challenge[offset] &= ~flag

			#expect(throws: SMBError.unexpectedResponse) { try makeLogin().authenticate(challengeMessage: challenge) }
		}

		/// The IDs of the domain's and the computer's name are at bytes 62 and 72.
		@Test(arguments: [62, 72])
		func missingServerNameIsRefused(offset: Int) {
			var challenge = Data(hex: NTLMFixture.withTimestamp.challenge)
			challenge[offset] = 8

			#expect(throws: SMBError.unexpectedResponse) { try makeLogin().authenticate(challengeMessage: challenge) }
		}

		@Test
		func truncatedChallengeIsRefused() {
			let challenge = Data(hex: NTLMFixture.withTimestamp.challenge)

			for length in 0 ..< challenge.count {
				#expect(throws: SMBError.unexpectedResponse, "\(length)") { try makeLogin().authenticate(challengeMessage: challenge.prefix(length)) }
			}
		}

		/// The answer repeats the target info, so the client refuses more than 8 KiB of it before a length no longer fits into its field. The added attribute has an ID that nobody knows.
		@Test(arguments: [9000, 65000])
		func tooLongTargetInfoIsRefused(length: Int) {
			let original = Data(hex: NTLMFixture.withTimestamp.challenge)
			let padding = makeData { writer in
				writer.append(UInt16(100))
				writer.append(UInt16(length))
				writer.appendZeros(length)
			}
			var challenge = original.prefix(62) + padding + original.dropFirst(62)
			challenge.replaceSubrange(40 ..< 42, with: withUnsafeBytes(of: UInt16(original.count - 62 + padding.count).littleEndian) { Data($0) })

			#expect(throws: SMBError.unexpectedResponse) { try makeLogin().authenticate(challengeMessage: challenge) }
		}

		@Test
		func tooLongUsernameThrows() {
			let login = SMBNTLM(username: String(repeating: "a", count: 40000), password: "", domain: nil, host: "nas")

			#expect(throws: SMBError.status(SMBStatus.nameTooLong.rawValue)) { try login.authenticate(challengeMessage: Data(hex: NTLMFixture.withTimestamp.challenge)) }
		}

		// MARK: - SPNEGO

		@Test
		func clientTokens() {
			#expect(SPNEGO.mechanismList == Data(hex: "300c060a2b06010401823702020a"))
			#expect(SPNEGO.initialToken(Data("NTLM".utf8)) == Data(hex: "602406062b0601050502a01a3018a00e300c060a2b06010401823702020aa20604044e544c4d"))
			#expect(SPNEGO.finalToken(Data([1, 2]), mechanismListMIC: Data([3])) == Data(hex: "a10d300ba20404020102a303040103"))
		}

		@Test
		func longLengthsAreEncodedAndDecoded() throws {
			for length in [0x7F, 0x80, 0xFF, 0x100, 0x10000] {
				let content = Data(repeating: 7, count: length)

				#expect(try SMBASN1.decodeContent(of: SMBASN1.encode(4, content), tag: 4) == content, "\(length)")
			}
			#expect(SMBASN1.encode(4, Data(count: 0x100)).prefix(4) == Data([4, 0x82, 1, 0]))
		}

		/// Among them another mechanism (Kerberos), a duplicate field, an unknown state, and lengths beyond the data or of a size that no token has.
		@Test(arguments: [
			"", "a1", "a103", "a1033001", "a00530030a0100", "a10730050a01000a01",
			"a10f300da10b06092a864882f712010202",
			"a10c300aa0030a0100a0030a0100",
			"a1073005a0030a0104",
			"a1073005a0030a0100ff",
			"a18430050000", "a1800000", "a185010000000030"
		])
		func malformedResponseIsRefused(hex: String) {
			#expect(throws: SMBError.unexpectedResponse) { try SPNEGO.Response(Data(hex: hex)) }
		}

		// MARK: - Helpers

		private func makeLogin() -> SMBNTLM {
			var login = SMBNTLM(username: "Müller", password: "Pässwörd", domain: "Dom", host: "nas.local")
			login.randomness = SMBNTLM.Randomness(clientChallenge: Data(repeating: 0xAA, count: 8), exportedSessionKey: Data(repeating: 0x55, count: 16))
			login.now = { SMBFileTime(rawValue: 0x01D9_0000_0000_0000).date ?? .distantPast }
			return login
		}
	}
}

struct NTLMFixture: Sendable, CustomTestStringConvertible {
	static let withTimestamp = NTLMFixture(
		testDescription: "with the server's timestamp",
		challenge: "4e544c4d53535000020000000600060038000000158289e20123456789abcdef00000000000000002a002a003e0000000a0000000000000f4e0041005300020006004e004100530001000c004e004100530042004f00580007000800d4c3b2a1a075dc0100000000",
		authentication: "4e544c4d53535000030000001800180058000000820082007000000006000600f20000000c000c00f800000000000000040100001000100004010000158288620a0000000000000f84842d36f647e140926f5269bf76df16000000000000000000000000000000000000000000000000db328d6b4b3fc4b52ca477ae1755c1690101000000000000d4c3b2a1a075dc01aaaaaaaaaaaaaaaa00000000020006004e004100530001000c004e004100530042004f00580007000800d4c3b2a1a075dc01060004000200000009001c0063006900660073002f006e00610073002e006c006f00630061006c00000000000000000044006f006d004d00fc006c006c0065007200895b282e038ed18793f555cf8ab7321a"
	)
	static let withoutTimestamp = NTLMFixture(
		testDescription: "without a timestamp",
		challenge: "4e544c4d53535000020000000600060038000000158289e20123456789abcdef00000000000000001e001e003e0000000a0000000000000f4e0041005300020006004e004100530001000c004e004100530042004f00580000000000",
		authentication: "4e544c4d535350000300000018001800580000006e006e007000000006000600de0000000c000c00e400000000000000f000000010001000f0000000158288620a0000000000000f000000000000000000000000000000005a29da201b99070aa2ad9afcd1078eddaaaaaaaaaaaaaaaa3688b20bebfdef24ad411a7f8597bf5e0101000000000000000000000000d901aaaaaaaaaaaaaaaa00000000020006004e004100530001000c004e004100530042004f00580009001c0063006900660073002f006e00610073002e006c006f00630061006c00000000000000000044006f006d004d00fc006c006c006500720012689066e0ac71247c1aa1ed2c8d09fa"
	)

	let testDescription: String
	let challenge: String
	let authentication: String
}
