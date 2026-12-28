//
//  SFTPAuthenticator.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import Foundation

public enum SFTPAuthenticator {
	/**
	 Fetches the key that the server presents, without sending a username or anything else of a login. Let the user confirm its fingerprint, then pass it to `SFTPCredential`.

	 - Throws:
	   - `SFTPError.noCommonAlgorithm` if the server offers only outdated algorithms.
	   - `SFTPError.protocolError` if the server's answers can't be used.
	   - `SFTPError.localNetworkAccessDenied` if the user denied the app the access to devices in the local network, or hasn't answered iOS's question yet.
	   - `CloudProviderError.noInternetConnection` if the server can't be reached.
	   - `CancellationError` if the task was cancelled.
	 */
	@concurrent
	public static func fetchHostKey(host: String, port: UInt16 = 22) async throws -> SFTPHostKey {
		return try await fetchHostKey(host: host, port: port) { try SSHConnection(transport: TCPConnection()) }
	}

	/**
	 Signs in to the server and checks the base path of the credential.

	 - Throws:
	   - `CloudProviderError.unauthorized` if the server rejects the login.
	   - `SFTPError.privateKeyUnreadable` if the private key can't be read, or if its passphrase is wrong or missing.
	   - `SFTPError.hostKeyMismatch` if the server presents another key than the credential holds. The login is sent only after the key matched.
	   - `SFTPError.noCommonAlgorithm` if the server offers only outdated algorithms, or accepts an RSA key only with SHA-1.
	   - `SFTPError.additionalAuthenticationRequired` if the server asks for more than the password or the private key.
	   - `SFTPError.basePathNotFound` if the base path doesn't exist or is no folder.
	   - `SFTPError.status` if the server refuses the access to the base path.
	   - `SFTPError.protocolError` if the server offers no SFTP, or if its answers can't be used.
	   - `SFTPError.localNetworkAccessDenied` if the user denied the app the access to devices in the local network, or hasn't answered iOS's question yet.
	   - `CloudProviderError.noInternetConnection` if the server can't be reached.
	   - `CancellationError` if the task was cancelled.
	 */
	@concurrent
	public static func verifyCredential(_ credential: SFTPCredential) async throws {
		try await verifyCredential(credential) { try SSHConnection(transport: TCPConnection()) }
	}

	static func fetchHostKey(host: String, port: UInt16, makeConnection: () throws -> SSHConnection) async throws -> SFTPHostKey {
		return try await withConnection("fetchHostKey", makeConnection) { try await $0.connect(host: host, port: port, hostKey: nil) }
	}

	static func verifyCredential(_ credential: SFTPCredential, makeConnection: () throws -> SSHConnection) async throws {
		try await withConnection("verifyCredential", makeConnection) { try await $0.open(credential) }
	}

	private static func withConnection<T>(_ operation: String, _ makeConnection: () throws -> SSHConnection, _ body: (SSHConnection) async throws -> T) async throws -> T {
		try Task.checkCancellation()
		return try await performLogged(operation, by: "SFTPAuthenticator", convert: convertError) {
			let connection = try makeConnection()
			do {
				let value = try await body(connection)
				await connection.close()
				try Task.checkCancellation()
				return value
			} catch {
				await connection.close()
				throw error
			}
		}
	}

	private static func convertError(_ error: any Error) -> any Error {
		return error is LocalNetworkAccessDeniedError ? SFTPError.localNetworkAccessDenied : SFTPCloudProvider.convertStandardError(error)
	}
}
