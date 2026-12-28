//
//  SFTPTestSupport.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CLibSSH2
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore
@testable import CryptomatorCloudAccessSFTP

extension SFTPCredential {
	/// The credential for one of the servers, with the key that it presents.
	static func integrationTest(for server: SFTPTestServer) async throws -> SFTPCredential {
		let credential = try IntegrationTestSecrets.sftpCredential()
		let port = try IntegrationTestSecrets.port(of: server)
		return try await credential.with(hostKey: SFTPAuthenticator.fetchHostKey(host: credential.host, port: port), port: port)
	}

	/// The credential for a server that takes the password. Its base path is the home folder.
	static func integrationTest(forPasswordServer server: SFTPTestServer, password: String? = nil) async throws -> SFTPCredential {
		let credential = try await integrationTest(for: server)
		return try SFTPCredential(host: credential.host, port: credential.port, username: credential.username, authentication: .password(password ?? IntegrationTestSecrets.sftpPassword), hostKey: credential.hostKey)
	}

	func with(basePath: CloudPath? = nil, hostKey: SFTPHostKey? = nil, port: UInt16? = nil) -> SFTPCredential {
		return SFTPCredential(host: host, port: port ?? self.port, username: username, authentication: authentication, basePath: basePath ?? self.basePath, hostKey: hostKey ?? self.hostKey)
	}
}

func expectSFTPError(_ expected: SFTPError, sourceLocation: SourceLocation = #_sourceLocation, _ operation: () async throws -> some Any) async throws {
	try await expectError(expected, sourceLocation: sourceLocation, operation)
}

/// A second client, which sees what is really on the server.
struct SFTPRawClient {
	private let client: SFTPClient

	init(credential: SFTPCredential) {
		self.client = SFTPClient(credential: credential)
	}

	/// The names of all items in the folder, including those that the provider hides.
	func names(inFolderAt cloudPath: CloudPath) async throws -> [String] {
		return try await client.perform(onlyReads: true) { operation in
			try await operation.withChannel { channel in
				let folder = try await channel.openFolder(at: operation.path(for: cloudPath))
				var names = [String]()
				try await channel.forEachEntry(of: folder) { entry in
					if !entry.isFolderReference, let name = entry.validName {
						names.append(name)
					}
				}
				try await channel.close(folder)
				return names.sorted()
			}
		}
	}

	/// - Parameter target: A path relative to the link's folder, which doesn't have to exist.
	func createLink(at cloudPath: CloudPath, to target: String) async throws {
		try await client.perform(onlyReads: false) { operation in
			try await operation.withChannel { try await $0.createLink(at: operation.path(for: cloudPath), to: target) }
		}
	}
}

private extension SFTPChannel {
	func createLink(at path: [UInt8], to target: String) async throws {
		try await call { session, sftp in
			var linkPath = path.map { CChar(bitPattern: $0) }
			let code = libssh2_sftp_symlink_ex(OpaquePointer(bitPattern: sftp.bitPattern), target, UInt32(target.utf8.count), &linkPath, UInt32(linkPath.count), LIBSSH2_SFTP_SYMLINK)
			return SSHCallResult(code, statusOf: sftp, in: session)
		}
	}
}

/// Passes everything on, until the connection is cut after a number of written bytes.
final class SFTPCuttingTransport: TCPTransport {
	private let connection = TCPConnection()
	private let remainingByteCount: OSAllocatedUnfairLock<Int>

	init(cutAfter byteCount: Int) {
		self.remainingByteCount = OSAllocatedUnfairLock(initialState: byteCount)
	}

	func connect(host: String, port: UInt16, timeout: Duration) async throws {
		try await connection.connect(host: host, port: port, timeout: timeout)
	}

	func read(exactly count: Int) async throws -> Data {
		return try await connection.read(exactly: count)
	}

	func read(atMost count: Int) async throws -> Data {
		return try await connection.read(atMost: count)
	}

	func write(_ data: Data) async throws {
		let isCut = remainingByteCount.withLock { remainingByteCount in
			remainingByteCount -= data.count
			return remainingByteCount < 0
		}
		if isCut {
			connection.close()
		}
		try await connection.write(data)
	}

	func close() {
		connection.close()
	}
}

final class AtomicFlag: Sendable {
	private let isSet = OSAllocatedUnfairLock(initialState: false)

	/// Sets the flag and returns whether it was set before.
	func set() -> Bool {
		return isSet.withLock { isSet in
			defer {
				isSet = true
			}
			return isSet
		}
	}
}
