//
//  SMBUpload.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 An upload that writes a hidden file next to its target and then renames it, so that other clients never see a part of the file and the old file stays until the new one is complete.

 The hidden file is marked for deletion right after it was created, so that the server deletes it when the connection or the process ends. The mark is cleared only for the rename, because the server would otherwise delete the file under its new name.

 With `CloudUploadMode.replaceVersion(_:)`, it looks at the target right before each attempt to rename, while the hidden file is marked. If the target is another version, the hidden file is closed and thereby deleted.
 */
struct SMBUpload {
	/// Others can't open, change or delete the file while it is open.
	private static let creation = SMBOpenOptions(access: [.writeData, .delete, .readAttributes, .synchronize], sharing: [], disposition: .create, createOptions: .nonDirectory)
	private static let reopening = SMBOpenOptions(access: [.delete, .readAttributes, .synchronize], sharing: [])
	/// The waits before the retries of a replacement that the server refuses, because the target may only be open for a moment.
	private static let replacementRetryDelays: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1)]

	let connection: SMBConnection
	let target: SMBPath
	let mode: CloudUploadMode
	let sleep: @Sendable (Duration) async throws -> Void
	private let temporary: SMBPath

	private var replacesExisting: Bool {
		return mode != .createOnly
	}

	init(connection: SMBConnection, target: SMBPath, mode: CloudUploadMode, sleep: @escaping @Sendable (Duration) async throws -> Void) {
		self.connection = connection
		self.target = target
		self.mode = mode
		self.sleep = sleep
		self.temporary = target.sibling(TemporaryUploadName.make())
	}

	/// Returns the size and the date of the uploaded file.
	func run(from localFile: LocalUploadFile, counter: SMBTransferProgress) async throws -> (size: UInt64, lastWriteTime: SMBFileTime) {
		let file = try await createTemporaryFile()
		let identity: SMBItemIdentity
		do {
			try await convertingStatuses(.creating) { try await write(localFile, to: file, counter: counter) }
			let version = try await file.currentVersion()
			identity = try await SMBItemIdentity(of: file, version: version)
			try await checkTargetVersion(in: file.session)
			try Task.checkCancellation()
		} catch {
			// The server deletes the marked file.
			await file.close()
			throw error
		}
		try await withoutCancellation {
			try await commit(file, identity: identity)
		}
		return (identity.version.size, identity.version.lastWriteTime)
	}

	private func createTemporaryFile() async throws -> SMBOpenFile {
		let file = try await convertingStatuses(.creating) { try await connection.open(temporary.value, SMBUpload.creation) }
		do {
			try await withoutCancellation { try await file.setDeletionMark(true) }
			return file
		} catch {
			await file.close()
			throw error
		}
	}

	private func write(_ localFile: LocalUploadFile, to file: SMBOpenFile, counter: SMBTransferProgress) async throws {
		let reader = try LocalFileReader(localFile)
		var offset: UInt64 = 0
		while let data = try await reader.next(maxLength: file.session.maxTransferLength(for: .write)) {
			try await file.write(data, at: offset)
			offset += UInt64(data.count)
			counter.add(data.count)
		}
		try await file.flush()
	}

	// MARK: - Commit

	/**
	 Checks that the target is still the version that the upload may replace, if the mode names one.

	 It looks only in the session of the hidden file. If that session is lost, the server deletes the file, so a new session would be of no use. It also couldn't be cancelled while it signs in.

	 - Throws: `CloudProviderError.itemAlreadyExists` if the target is another version or gone.
	 */
	private func checkTargetVersion(in session: SMBSession) async throws {
		guard let version = mode.expectedVersion else {
			return
		}
		do {
			guard try await connection.fetchItem(at: target, in: session).version == version else {
				throw CloudProviderError.itemAlreadyExists
			}
		} catch CloudProviderError.itemNotFound {
			throw CloudProviderError.itemAlreadyExists
		}
	}

	/// Renames the file onto its target, whose version the caller has just checked. If the connection is lost meanwhile, it reconnects once and finds out what the server did.
	private func commit(_ temporaryFile: SMBOpenFile, identity: SMBItemIdentity) async throws {
		var file = temporaryFile
		var isMarked = true
		var isFirstAttempt = true
		var canReconnect = true
		var retryDelays = replacesExisting ? SMBUpload.replacementRetryDelays[...] : []
		while true {
			var isRenaming = false
			do {
				if !isFirstAttempt, mode.expectedVersion != nil {
					// The target can have changed since the last look. The mark comes first, so that the file can't stay behind.
					if !isMarked {
						try await file.setDeletionMark(true)
						isMarked = true
					}
					try await checkTargetVersion(in: file.session)
				}
				isFirstAttempt = false
				if isMarked {
					try await file.setDeletionMark(false)
					isMarked = false
				}
				isRenaming = true
				do {
					try await file.rename(to: target.value, replaceExisting: replacesExisting)
					await file.close()
					return
				} catch let SMBError.status(code) {
					// The mark comes first, whatever the status, so that the file can't stay behind.
					isRenaming = false
					isMarked = try await markAgain(file)
					guard isMarked, [.accessDenied, .sharingViolation].contains(SMBStatus(rawValue: code)), let delay = retryDelays.popFirst() else {
						throw convertingStatus(code, .creating)
					}
					try await sleep(delay)
				}
			} catch let error as SMBConnectionLostError {
				guard canReconnect else {
					throw error
				}
				canReconnect = false
				guard let reopenedFile = try await recover(from: error, identity: identity, wasRenameSent: isRenaming && error.wasSent) else {
					return
				}
				file = reopenedFile
				isMarked = false
			} catch {
				await file.close()
				throw error
			}
		}
	}

	/// Sets the mark again. Returns `false` if the server refuses it.
	private func markAgain(_ file: SMBOpenFile) async throws -> Bool {
		do {
			try await file.setDeletionMark(true)
			return true
		} catch SMBError.status {
			return false
		}
	}

	/**
	 Finds out what became of the file after the connection was lost.

	 - Parameter wasRenameSent: Whether the rename was the last request that the server may have received. Only then can a file at the target be the uploaded one. Otherwise the uploaded file is still under its temporary name, or the server deleted it because of its mark. A file at the target with the same number is then one that got the number afterwards.
	 - Returns: The file under its temporary name, or `nil` if it is at the target.
	 - Throws: `error` if the file isn't found or recognized under either name, or the error of a new connection whose messages weren't protected.
	 */
	private func recover(from error: SMBConnectionLostError, identity: SMBItemIdentity, wasRenameSent: Bool) async throws -> SMBOpenFile? {
		CloudAccessDDLogDebug("SMBUpload: reconnecting after \(error)")
		do {
			do {
				let file = try await connection.open(temporary.value, SMBUpload.reopening)
				if try await isUploadedFile(file, identity) {
					return file
				}
				await file.close()
			} catch SMBError.status(SMBStatus.objectNameNotFound.rawValue) where wasRenameSent && identity.fileNumber != nil {
				if try await isTarget(identity) {
					return nil
				}
			}
		} catch let recoveryError where recoveryError.isProtectionFailure {
			throw recoveryError
		} catch let recoveryError {
			CloudAccessDDLogDebug("SMBUpload: can't tell what became of the upload: \(recoveryError)")
		}
		throw error
	}

	private func isTarget(_ identity: SMBItemIdentity) async throws -> Bool {
		let file = try await connection.open(target.value, .lookup)
		let isTarget = try await isUploadedFile(file, identity)
		await file.close()
		return isTarget
	}

	/// Whether the reopened file is the uploaded one. If that can't be told, it is closed.
	private func isUploadedFile(_ file: SMBOpenFile, _ identity: SMBItemIdentity) async throws -> Bool {
		do {
			return try await SMBItemIdentity(of: file, version: file.version).isSameItem(as: identity)
		} catch {
			await file.close()
			throw error
		}
	}
}
