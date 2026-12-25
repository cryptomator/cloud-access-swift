//
//  SMBMessageTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	struct SMBMessageTests {
		private let offer = SMBNegotiationOffer(dialects: SMBDialect.allCases, ciphers: [.aes128GCM, .aes128CCM], clientGUID: UUID())
		private let protection = SMBMessageProtection(sessionKey: MicrosoftExample.sessionKey, dialect: .smb311, cipher: .aes128CCM, preauthenticationHash: MicrosoftExample.preauthenticationHash)

		// MARK: - Negotiation

		@Test
		func recordedNegotiations() throws {
			let samba = try SMBNegotiationResult(SMBRecordedReplies.sambaNegotiation, offer: offer)
			let apple = try SMBNegotiationResult(SMBRecordedReplies.appleNegotiation, offer: offer)

			#expect(samba.dialect == .smb311)
			#expect(samba.cipher == .aes128GCM)
			#expect(samba.maxWriteLength == 8 * 1024 * 1024)
			#expect(apple.dialect == .smb302)
			#expect(apple.cipher == .aes128CCM)
			#expect(apple.capabilities.contains(.largeMTU))
			#expect(try apple.isConfirmed(byValidation: SMBResponse.ioctlOutput(SMBRecordedReplies.appleValidation)))
			#expect(try !samba.isConfirmed(byValidation: SMBResponse.ioctlOutput(SMBRecordedReplies.appleValidation)))
		}

		@Test
		func dialectOutsideOfferIsRefused() {
			let offer = SMBNegotiationOffer(dialects: [.smb300, .smb302], ciphers: [.aes128CCM], clientGUID: UUID())

			#expect(throws: SMBError.unexpectedResponse) { try SMBNegotiationResult(SMBRecordedReplies.sambaNegotiation, offer: offer) }
		}

		/// The offsets of the longest READ and WRITE. With a length of 0, an upload couldn't cut its file into blocks.
		@Test(arguments: [96, 100])
		func impossibleTransferLengthIsRefused(offset: Int) {
			var message = SMBRecordedReplies.sambaNegotiation
			message.replaceSubrange(offset ..< offset + 4, with: Data(count: 4))

			#expect(throws: SMBError.unexpectedResponse) { try SMBNegotiationResult(message, offer: offer) }
		}

		@Test(arguments: [
			ContextCase(name: "no cipher in common", contexts: [.preauthentication, .cipher(0)], isAccepted: true, cipher: nil),
			ContextCase(name: "no encryption context", contexts: [.preauthentication], isAccepted: true, cipher: nil),
			ContextCase(name: "AES-128-CCM", contexts: [.cipher(1), .preauthentication], isAccepted: true, cipher: .aes128CCM),
			ContextCase(name: "a cipher that wasn't offered", contexts: [.preauthentication, .cipher(4)], isAccepted: false, cipher: nil),
			ContextCase(name: "two encryption contexts", contexts: [.preauthentication, .cipher(1), .cipher(2)], isAccepted: false, cipher: nil),
			ContextCase(name: "no preauthentication context", contexts: [.cipher(2)], isAccepted: false, cipher: nil),
			ContextCase(name: "two preauthentication contexts", contexts: [.preauthentication, .preauthentication, .cipher(2)], isAccepted: false, cipher: nil)
		])
		func negotiationContexts(testCase: ContextCase) throws {
			let message = testCase.makeReply()

			if testCase.isAccepted {
				#expect(try SMBNegotiationResult(message, offer: offer).cipher == testCase.cipher)
			} else {
				#expect(throws: SMBError.unexpectedResponse) { try SMBNegotiationResult(message, offer: offer) }
			}
		}

		@Test
		func olderDialectsOfferNoContextsAndNoCapabilities() throws {
			let old = SMBNegotiationOffer(dialects: [.smb202, .smb210], ciphers: [.aes128CCM], clientGUID: UUID())

			#expect(old.capabilities.isEmpty)
			#expect(old.encodeRequest(salt: Data(count: 32)).count == 36 + 4)
			#expect(offer.capabilities.contains(.encryption))
			// Both contexts start at a multiple of 8, counted from the start of the header.
			var reader = SMBByteReader(Data(count: SMBHeader.length) + offer.encodeRequest(salt: Data(count: 32)))
			try reader.seek(to: SMBHeader.length + 28)
			let contextOffset = try Int(reader.readUInt32())
			#expect(contextOffset == 112)
			try reader.seek(to: contextOffset + 48)
			#expect(try reader.readUInt16() == 2)
		}

		// MARK: - Files

		@Test(arguments: [SMBRecordedReplies.sambaListing, SMBRecordedReplies.appleListing])
		func recordedListing(message: Data) throws {
			var entries = [SMBDirectoryEntry]()

			try SMBDirectoryEntry.decode(SMBResponse.queryOutput(message)) { entries.append($0) }

			#expect(entries.map(\.name) == ["file.txt"])
			#expect(entries.map(\.itemType) == [.file])
			#expect(entries.map(\.size) == [7])
			let date = try #require(entries.first?.lastWriteTime.date)
			#expect(abs(date.timeIntervalSince1970 - 1_798_204_000) < 100_000)
		}

		@Test
		func recordedCreationAndRead() throws {
			let creation = try SMBResponse.Create(SMBRecordedReplies.creation)

			#expect(creation.attributes.itemType(reparseTag: 0) == .file)
			#expect(creation.version.size == 7)
			#expect(creation.version.lastWriteTime.date != nil)
			#expect(try SMBResponse.readData(SMBRecordedReplies.read) == Data("content".utf8))
		}

		@Test(arguments: [
			(UInt32(0x400), UInt32(0xA000_000C), CloudItemType.symlink),
			(0x410, 0xA000_000C, .symlink),
			(0x410, 0xA000_0003, .symlink),
			(0x400, 0x8000_0013, .file),
			(0x410, 0x9000_001A, .folder),
			(0x80, 0xA000_000C, .file)
		])
		func itemTypeOfReparsePoint(attributes: UInt32, tag: UInt32, itemType: CloudItemType) {
			#expect(SMBFileAttributes(rawValue: attributes).itemType(reparseTag: tag) == itemType)
		}

		@Test
		func fileTimes() {
			#expect(SMBFileTime(rawValue: 0).date == nil)
			#expect(SMBFileTime(rawValue: 116_444_736_000_000_000).date == Date(timeIntervalSince1970: 0))
			#expect(SMBFileTime(rawValue: 126_227_808_005_000_000).date == Date(timeIntervalSinceReferenceDate: 0.5))
			#expect(SMBFileTime(rawValue: 1).date != nil)
			#expect(SMBFileTime(rawValue: .max).date != nil)
			#expect(SMBFileTime(Date(timeIntervalSinceReferenceDate: 0.5)).rawValue == 126_227_808_005_000_000)
		}

		@Test
		func namesThatAreNoUTF16AreMarked() {
			#expect(String(utf16LittleEndian: Data([0x3D, 0xD8, 0x00, 0xDE])) == "😀")
			#expect(String(utf16LittleEndian: Data([0x3D, 0xD8])) == nil)
			#expect(String(utf16LittleEndian: Data([0x41])) == nil)
			#expect("ü😀".utf16LittleEndianData == Data([0xFC, 0, 0x3D, 0xD8, 0x00, 0xDE]))
		}

		@Test
		func tooLongPathThrows() throws {
			let path = String(repeating: "a", count: 0x8000)

			_ = try SMBRequest.create(path: String(path.dropLast()), options: .lookup)
			#expect(throws: SMBError.status(SMBStatus.nameTooLong.rawValue)) { try SMBRequest.create(path: path, options: .lookup) }
			#expect(throws: SMBError.status(SMBStatus.nameTooLong.rawValue)) { try SMBRequest.treeConnect(path: path) }
			#expect(throws: SMBError.status(SMBStatus.nameTooLong.rawValue)) { try SMBRequest.rename(.none, to: path, replaceExisting: false) }
		}

		// MARK: - Malformed Messages

		/// A decoder may accept a truncated message whose missing part it doesn't need, but it must not read outside of it, which would crash the test.
		@Test
		func truncatedMessagesDoNotCrash() throws {
			for message in try makeMessages() {
				for length in 0 ..< message.count {
					// The slice has a start index other than 0.
					decodeWithEveryDecoder((Data([0xFF]) + message.prefix(length)).dropFirst())
				}
			}
		}

		@Test
		func changedMessagesDoNotCrash() throws {
			var generator = SplitMix64(state: 1)
			for message in try makeMessages() {
				for _ in 0 ..< 3000 {
					var changed = message
					for _ in 0 ..< Int.random(in: 1 ... 4, using: &generator) {
						let index = Int.random(in: 0 ..< message.count, using: &generator)
						changed[index] = [0, 1, 0x7F, 0x80, 0xFF, UInt8.random(in: .min ... .max, using: &generator)].randomElement(using: &generator) ?? 0
					}
					decodeWithEveryDecoder(changed)
				}
			}
		}

		/// The library reports sizes as `Int`, so a larger one would crash it later.
		@Test
		func impossibleSizesAreRefused() {
			var creation = SMBRecordedReplies.creation
			creation[119] = 0x80
			var listing = SMBRecordedReplies.sambaListing
			listing[SMBHeader.length + 8 + 2 * 0x70 + 47] = 0x80
			let version = Data(count: 47) + Data([0x80]) + Data(count: 8)

			#expect(throws: SMBError.unexpectedResponse) { try SMBResponse.Create(creation) }
			#expect(throws: SMBError.unexpectedResponse) { try SMBDirectoryEntry.decode(SMBResponse.queryOutput(listing)) { _ in } }
			#expect(throws: SMBError.unexpectedResponse) { try SMBResponse.fileVersion(version) }
		}

		/// The names of many entries that overlap would add up to far more than the reply holds.
		@Test
		func overlappingEntriesAreRefused() throws {
			let entryLength: UInt8 = 104
			// Two entries with an empty name and an offset to the next one that is a multiple of 8.
			var output = Data(count: 2 * Int(entryLength))

			output[0] = entryLength
			try SMBDirectoryEntry.decode(output) { _ in }
			output[0] = 8
			#expect(throws: SMBError.unexpectedResponse) { try SMBDirectoryEntry.decode(output) { _ in } }
		}

		@Test
		func frameLengths() throws {
			#expect(try SMBFrame.length(fromHeader: Data([0, 1, 2, 3])) == 0x010203)
			#expect(throws: SMBError.unexpectedResponse) { try SMBFrame.length(fromHeader: Data([0x85, 0, 0, 0])) }
			#expect(SMBFrame.header(forLength: 0x010203) == Data([0, 1, 2, 3]))
		}

		@Test
		func errorDescriptionNamesStatus() {
			#expect("\(SMBError.status(0xC000_0022))" == "SMBError.status(ACCESS_DENIED 0xC0000022)")
			#expect("\(SMBError.status(0xC000_0001))" == "SMBError.status(0xC0000001)")
		}

		// MARK: - Helpers

		private func makeMessages() throws -> [Data] {
			let shares = [SMBShareList.Share(name: "Vaults", type: 0), SMBShareList.Share(name: "IPC$", type: 0x8000_0003)]
			let encrypted = try SMBTestCipher.encrypt(Data("message".utf8), key: MicrosoftExample.serverEncryptionKey, cipher: .aes128CCM, nonce: Data(count: SMBCipher.aes128CCM.nonceLength), sessionID: 7)
			return SMBRecordedReplies.all + SMBShareListFake.encode(shares, fragmentLength: 1000) + [SMBShareListFake.bindAcknowledgment, SMBShareListFake.encodeStub(shares), encrypted]
		}

		private func decodeWithEveryDecoder(_ message: Data) {
			var reader = SMBByteReader(message)
			_ = try? SMBHeader(from: &reader)
			_ = try? SMBNegotiationResult(message, offer: offer)
			if let setup = try? SMBResponse.SessionSetup(message), let token = try? SPNEGO.Response(setup.token) {
				_ = try? SMBNTLM.Challenge(token.responseToken ?? Data())
			}
			_ = try? SMBResponse.TreeConnect(message)
			_ = try? SMBResponse.Create(message)
			_ = try? SMBResponse.readData(message)
			_ = try? SMBResponse.writtenCount(message)
			_ = try? SMBResponse.ioctlOutput(message)
			if let output = try? SMBResponse.queryOutput(message) {
				try? SMBDirectoryEntry.decode(output) { _ in }
				_ = try? SMBResponse.fileVersion(output)
				_ = try? SMBResponse.fileNumber(output)
				_ = try? SMBResponse.attributesAndReparseTag(output)
			}
			_ = try? SMBShareList.fragmentLength(message)
			if let fragment = try? SMBShareList.decodeFragment(message) {
				try? SMBShareList.checkBindAcknowledgment(fragment)
				_ = try? SMBShareList.responseStub(of: fragment)
			}
			_ = try? SMBShareList.decodeShares(message)
			_ = try? protection.decrypt(message, sessionID: 7)
		}
	}
}

struct ContextCase: Sendable, CustomTestStringConvertible {
	enum Context {
		case preauthentication
		case cipher(UInt16)
	}

	let name: String
	let contexts: [Context]
	let isAccepted: Bool
	let cipher: SMBCipher?

	var testDescription: String {
		return name
	}

	/// The recorded reply of Samba with other contexts.
	func makeReply() -> Data {
		var reply = Data(SMBRecordedReplies.sambaNegotiation.prefix(128))
		reply[SMBHeader.length + 6] = UInt8(contexts.count)
		reply.replaceSubrange(SMBHeader.length + 56 ..< SMBHeader.length + 64, with: [128, 0, 0, 0, 128, 0, 0, 0])
		return reply + makeData { writer in
			for context in contexts {
				writer.align(to: 8)
				switch context {
				case .preauthentication:
					writer.append(Data([1, 0, 38, 0, 0, 0, 0, 0, 1, 0, 32, 0, 1, 0]))
					writer.appendZeros(32)
				case let .cipher(id):
					writer.append(Data([2, 0, 4, 0, 0, 0, 0, 0, 1, 0]))
					writer.append(id)
				}
			}
		}
	}
}

/// A generator with a fixed seed, so that a failure can be repeated.
struct SplitMix64: RandomNumberGenerator {
	var state: UInt64

	mutating func next() -> UInt64 {
		state &+= 0x9E37_79B9_7F4A_7C15
		var value = state
		value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
		value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
		return value ^ (value >> 31)
	}
}
