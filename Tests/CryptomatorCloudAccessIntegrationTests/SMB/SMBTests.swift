//
//  SMBTests.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension IntegrationTests.ProviderSpecific {
	@Suite(.enabled(if: IntegrationBackend.isSelected(.smb)))
	struct SMBTests {
		private static let backend = IntegrationBackend(.smb, .plain)

		// MARK: - Protocol Versions

		@Test(arguments: SMBDialect.allCases)
		func roundTripWithDialect(dialect: SMBDialect) async throws {
			try await SMBTests.expectRoundTrip(credential: { try IntegrationTestSecrets.smbCredential }, offer: SMBNegotiationOffer(dialects: [dialect]))
		}

		@Test(arguments: [(SMBDialect.smb302, SMBCipher.aes128CCM), (.smb311, .aes128CCM), (.smb311, .aes128GCM)])
		func roundTripOnEncryptedShare(dialect: SMBDialect, cipher: SMBCipher) async throws {
			try await SMBTests.expectRoundTrip(credential: { try IntegrationTestSecrets.smbEncryptedCredential }, offer: SMBNegotiationOffer(dialects: [dialect], ciphers: [cipher]))
		}

		// MARK: - Login

		@Test
		func verifyCredential() async throws {
			try await withIntegrationRetries(on: .smb) {
				let credential = try IntegrationTestSecrets.smbCredential
				let unknownShare = SMBCredential(host: credential.host, port: credential.port, share: "nothing", username: credential.username, password: credential.password)

				try await SMBAuthenticator.verifyCredential(credential)
				try await expectError(SMBAuthenticatorError.shareNotFound) { try await SMBAuthenticator.verifyCredential(unknownShare) }
				try await expectCloudProviderError(.unauthorized) { try await SMBAuthenticator.verifyCredential(credential.withWrongPassword()) }
			}
		}

		@Test
		func listShares() async throws {
			try await withIntegrationRetries(on: .smb) {
				let credential = try IntegrationTestSecrets.smbCredential
				let encryptedShare = try IntegrationTestSecrets.smbEncryptedCredential.share

				let shares = try await SMBAuthenticator.listShares(host: credential.host, port: credential.port, username: credential.username, password: credential.password)

				#expect(shares.contains(credential.share))
				#expect(shares.contains(encryptedShare))
				#expect(!shares.contains("IPC$"))
			}
		}

		// MARK: - Uploads

		/// Samba refuses to replace a file that anyone has open.
		@Test
		func uploadOverFileThatStaysOpenKeepsOldContent() async throws {
			try await withIntegrationFixture(SMBTests.backend) { context in
				let cloudPath = try await context.makeSandbox().appendingPathComponent("file.txt")
				let provider = try SMBCloudProvider(credential: IntegrationTestSecrets.smbCredential)
				_ = try await provider.uploadFile(from: makeLocalFile(in: context.tmpDirURL, content: "old"), to: cloudPath, mode: .createOnly)
				let otherConnection = try SMBTests.makeConnection()
				let openFile = try await otherConnection.open(SMBPath(cloudPath).value, .readTarget)

				try await expectError(SMBError.status(SMBStatus.accessDenied.rawValue)) { try await provider.uploadFile(from: makeLocalFile(in: context.tmpDirURL, content: "new"), to: cloudPath, mode: .replace) }
				await openFile.close()
				// The open file could still read the old content after a replacement, so it is read by name.
				let file = try await otherConnection.open(SMBPath(cloudPath).value, .readTarget)
				let content = try await file.read(at: 0, maxLength: 100)
				await file.close()
				let names = try await SMBTests.names(in: cloudPath.deletingLastPathComponent())

				#expect(content == Data("old".utf8))
				#expect(names == ["file.txt"])
			}
		}

		@Test
		func connectionCutDuringUploadLeavesNoTemporaryFile() async throws {
			try await withIntegrationFixture(SMBTests.backend) { context in
				let folder = try await context.makeSandbox()
				let transport = CuttingTransport(byteLimit: 1024 * 1024)
				let connection = try SMBConnection(IntegrationTestSecrets.smbCredential.shareAddress) { transport }
				let provider = try SMBCloudProvider(connection: connection)
				let localURL = try makeLocalFile(in: context.tmpDirURL, data: patternedData(length: 3 * 1024 * 1024, seed: 1))

				await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.uploadFile(from: localURL, to: folder.appendingPathComponent("file.bin"), mode: .createOnly) }
				let isEmpty = try await eventually(on: .smb) { try await SMBTests.names(in: folder).isEmpty }

				#expect(transport.isCut)
				#expect(isEmpty)
			}
		}

		@Test
		func versionSavedDuringUploadIsKept() async throws {
			try await withIntegrationFixture(SMBTests.backend) { context in
				try await expectUploadThroughTemporaryFileToLoseRace(through: context.provider, in: context) { try await SMBTests.names(in: $0).compactMap(\.self) }
			}
		}

		// MARK: - Helpers

		/// The file is long enough for transfers that cost several credits.
		private static func expectRoundTrip(credential: @escaping @Sendable () throws -> SMBCredential, offer: SMBNegotiationOffer) async throws {
			try await withIntegrationFixture(backend) { context in
				let connection = try SMBConnection(credential().shareAddress, offer: offer)
				let provider = try SMBCloudProvider(connection: connection)
				let cloudPath = try await context.makeSandbox().appendingPathComponent("file.bin")
				try await expectUploadRoundTrips(ofLength: 1024 * 1024 + 1, to: cloudPath, through: provider, in: context)
			}
		}

		private static func makeConnection() throws -> SMBConnection {
			return try SMBConnection(IntegrationTestSecrets.smbCredential.shareAddress)
		}

		/// The names of all items in the folder, also of those that the provider leaves out.
		private static func names(in cloudPath: CloudPath) async throws -> [String?] {
			let connection = try makeConnection()
			let folder = try await connection.open(SMBPath(cloudPath).value, .readTarget)
			var names = [String?]()
			try await folder.forEachEntry { names.append($0.name) }
			await folder.close()
			return names
		}
	}
}

extension SMBCredential {
	func withWrongPassword() -> SMBCredential {
		return SMBCredential(host: host, port: port, share: share, username: username, password: password + "Foo", domain: domain)
	}
}

/// A connection that ends once more than a number of bytes were sent, and that can't be made again.
private final class CuttingTransport: TCPTransport, @unchecked Sendable {
	private let connection = TCPConnection()
	private let lock = NSLock()
	private var remainingByteCount: Int
	private var isConnected = false

	var isCut: Bool {
		return lock.withLock { remainingByteCount < 0 }
	}

	init(byteLimit: Int) {
		self.remainingByteCount = byteLimit
	}

	func connect(host: String, port: UInt16, timeout: Duration) async throws {
		let isFirstAttempt = lock.withLock {
			defer { isConnected = true }
			return !isConnected
		}
		guard isFirstAttempt else {
			throw TCPConnectionError.closedByPeer
		}
		try await connection.connect(host: host, port: port, timeout: timeout)
	}

	func read(exactly count: Int) async throws -> Data {
		return try await connection.read(exactly: count)
	}

	func read(atMost count: Int) async throws -> Data {
		return try await connection.read(atMost: count)
	}

	func write(_ data: Data) async throws {
		lock.withLock { remainingByteCount -= data.count }
		if isCut {
			connection.close()
		}
		try await connection.write(data)
	}

	func close() {
		connection.close()
	}
}
