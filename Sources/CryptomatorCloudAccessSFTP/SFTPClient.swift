//
//  SFTPClient.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import Foundation
import os

/// Holds the current connection to the server and replaces it once it ended. Releasing the client closes the connection.
actor SFTPClient {
	private let credential: SFTPCredential
	private let now: @Sendable () -> ContinuousClock.Instant
	private let makeConnection: @Sendable () throws -> SSHConnection
	private var current: SSHConnection?
	/// The running login or check, which all operations that need a connection share.
	private var attempt: Task<SSHConnection, any Error>?

	init(credential: SFTPCredential, timing: SSHTiming = SSHTiming(), makeConnection: @escaping @Sendable () throws -> SSHConnection = { try SSHConnection(transport: TCPConnection()) }) {
		self.credential = credential
		self.now = timing.now
		self.makeConnection = makeConnection
	}

	/// Returns a connection that is signed in. One that has been silent for a while is checked first, unless it is in use.
	func connection() async throws -> SSHConnection {
		if let attempt {
			return try await attempt.value
		}
		let usability = current?.usability(at: now())
		if let current, usability == .usable {
			return current
		}
		let uncheckedConnection = usability == .needsCheck ? current : nil
		let attempt = Task {
			defer {
				self.attempt = nil
			}
			let connection = try await connect(unlessUsable: uncheckedConnection)
			current = connection
			return connection
		}
		self.attempt = attempt
		return try await attempt.value
	}

	private func connect(unlessUsable uncheckedConnection: SSHConnection?) async throws -> SSHConnection {
		if let uncheckedConnection {
			do {
				try await uncheckedConnection.check()
				return uncheckedConnection
			} catch {
				CloudAccessDDLogDebug("SFTPClient: connecting again, because the connection doesn't answer anymore")
				await uncheckedConnection.close()
			}
		}
		current = nil
		let connection = try makeConnection()
		do {
			try await connection.open(credential)
			return connection
		} catch {
			await connection.close()
			throw error
		}
	}

	/**
	 Runs an operation on the current connection, and starts it over at most once after an `SSHConnectionLoss`.

	 An operation that hadn't got a channel yet can always start over, because it hasn't sent anything. Afterwards, only an operation that changes nothing can.

	 - Parameter onlyReads: Whether the operation changes nothing on the server.
	 */
	nonisolated func perform<T>(onlyReads: Bool, _ body: (SFTPOperation) async throws -> T) async throws -> T {
		var hasRestarted = false
		while true {
			let connection = try await connection()
			let operation = await SFTPOperation(connection: connection, basePath: connection.basePath)
			do {
				return try await body(operation)
			} catch let loss as SSHConnectionLoss {
				guard !hasRestarted, onlyReads || !operation.hasStarted else {
					throw loss
				}
				hasRestarted = true
				try Task.checkCancellation()
			}
		}
	}
}

extension SFTPClient {
	/// Looks once whether a rename took effect whose answer was lost, and changes nothing on the server. It did if nothing is at the source and the item at the target has the type, the date and, for a file, the size of the renamed one. A rename keeps the date, so another client's item is mistaken for it only if all of these match.
	nonisolated func provesRename(of attributes: SFTPAttributes, from sourcePath: [UInt8], to targetPath: [UInt8]) async -> Bool {
		do {
			let (source, target) = try await connection().withChannel(for: .request) { channel in
				try await (channel.attributesIfExisting(at: sourcePath), channel.attributesIfExisting(at: targetPath))
			}
			let isProven = source == nil && target?.isProvablySame(as: attributes) == true
			CloudAccessDDLogDebug("SFTPClient: the answer to a rename was lost, and a look \(isProven ? "proves" : "doesn't prove") that it took effect")
			return isProven
		} catch {
			CloudAccessDDLogDebug("SFTPClient: the answer to a rename was lost, and looking for its result failed: \(error)")
			return false
		}
	}
}

extension Error {
	/// Whether nobody knows if the server ran the request that failed, because it didn't answer it.
	var leavesOutcomeUnknown: Bool {
		switch self as any Error {
		case is SSHConnectionLoss, SFTPError.protocolError, SFTPError.hostKeyMismatch:
			return true
		default:
			return false
		}
	}
}

/// One run of an operation on one connection.
final class SFTPOperation: Sendable {
	private let connection: SSHConnection
	private let basePath: [UInt8]
	private let hasStartedState = OSAllocatedUnfairLock(initialState: false)

	init(connection: SSHConnection, basePath: [UInt8]) {
		self.connection = connection
		self.basePath = basePath
	}

	/// Whether the operation got a channel, so that it may have sent something.
	var hasStarted: Bool {
		return hasStartedState.withLock { $0 }
	}

	/// Runs `body` with a channel that no other operation uses meanwhile. Don't nest it, because an operation that waits for a second channel while it owns one could wait forever.
	func withChannel<T>(for use: SFTPChannelUse = .request, _ body: (SFTPChannel) async throws -> T) async throws -> T {
		return try await connection.withChannel(for: use) { channel in
			hasStartedState.withLock { $0 = true }
			return try await body(channel)
		}
	}

	/// Throws `SFTPError.basePathNotFound` if the base path is gone, e.g., because a drive was removed while the connection was open.
	func requireBasePath() async throws {
		try await withChannel { try await $0.requireBasePath(basePath) }
	}

	/// The path on the server, as the bytes of the cloud path without any normalization.
	func path(for cloudPath: CloudPath) -> [UInt8] {
		if cloudPath == .root {
			return basePath
		}
		return (basePath == Array("/".utf8) ? [] : basePath) + Array(cloudPath.path.utf8)
	}
}
