//
//  SFTPUpload.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CLibSSH2
import CryptomatorCloudAccessCore
import Foundation

/**
 Writes a local file to a temporary file next to its target, and then renames it to the target.

 The upload succeeds if the server confirms the last rename. If the connection ends before that, it succeeds only if one look through a new connection shows two things: the temporary file is gone, and the file at the target has the date and size of the uploaded one, which the old file didn't have.

 With `CloudUploadMode.replaceVersion(_:)`, it looks at the target again right before the first rename, on the channel that renames. If the target is another version, it deletes the temporary file.

 Once the connection ended during the commit, the upload changes nothing on the server anymore. It doesn't rename again, put anything back or delete anything. Each of these could overwrite a newer file, or collide with the lost request, which can still be running.
 */
struct SFTPUpload {
	struct Target {
		/// The real path, without a link at its end.
		let path: [UInt8]
		/// The path of the link through which the caller names the target, or `nil` if the caller names the target itself.
		let linkPath: [UInt8]?
		/// The attributes of the file that the upload replaces, or `nil` if the name was free.
		let attributes: SFTPAttributes?
	}

	/// The server failed to store a part of the content, which can mean a full disk. No request may follow on the channel then.
	private struct WriteFailure: Error {}

	/// The server refused to put the old file back, so the new file is kept, too.
	private struct SwapNotUndone: Error {
		let error: any Error
	}

	private static let bufferLength = 128 * 1024

	private let client: SFTPClient
	private let target: Target
	private let mode: CloudUploadMode
	private let temporaryName = TemporaryUploadName.make()
	private let backupName = TemporaryUploadName.make()
	private let temporaryPath: [UInt8]
	private let backupPath: [UInt8]

	private var replacesExisting: Bool {
		return mode != .createOnly
	}

	private var oldPermissions: UInt32? {
		return target.attributes?.permissions.map { $0 & 0o777 }
	}

	init(client: SFTPClient, target: Target, mode: CloudUploadMode) {
		self.client = client
		self.target = target
		self.mode = mode
		let folder = target.path.lastIndex(of: UInt8(ascii: "/")).map { Array(target.path[...$0]) } ?? []
		self.temporaryPath = folder + Array(temporaryName.utf8)
		self.backupPath = folder + Array(backupName.utf8)
	}

	/// Returns the attributes of the uploaded file.
	func run(_ localFile: LocalUploadFile, progress: Progress?, _ operation: SFTPOperation) async throws -> SFTPAttributes {
		progress?.totalUnitCount = max(1, localFile.size)
		let attributes: SFTPAttributes
		var hasTemporaryFile = false
		do {
			attributes = try await operation.withChannel(for: .transfer) { channel in
				let handle = try await channel.creatingItem(at: target.path, replacesFile: replacesExisting) {
					do {
						// Nobody whom the old permission bits kept out may read the new content, not even for a moment.
						let handle = try await channel.createFile(at: temporaryPath, permissions: oldPermissions ?? 0o666)
						hasTemporaryFile = true
						return handle
					} catch {
						hasTemporaryFile = error.leavesOutcomeUnknown
						throw error
					}
				}
				return try await write(localFile, to: handle, progress: progress, on: channel)
			}
			try Task.checkCancellation()
		} catch is WriteFailure {
			let error = try? await operation.withChannel { try await $0.creationError(for: SFTPStatus.failure, at: target.path, replacesFile: true) }
			await removeTemporaryFile()
			try Task.checkCancellation()
			throw error ?? SFTPError.status(SFTPStatus.failure)
		} catch {
			if hasTemporaryFile {
				await removeTemporaryFile()
			}
			throw error
		}
		if mode.expectedVersion != nil {
			try await commitAfterLastLook(attributes, operation)
		} else {
			try await withoutCancellation {
				try await commit(attributes, operation)
			}
		}
		return attributes
	}

	// MARK: - Writing

	private func write(_ localFile: LocalUploadFile, to handle: SFTPHandle, progress: Progress?, on channel: SFTPChannel) async throws -> SFTPAttributes {
		if let oldPermissions {
			do {
				try await channel.setPermissions(oldPermissions, of: handle)
			} catch SFTPError.status {
				// The file then lacks the permissions that the server removes from new files.
			}
		}
		let reader = try LocalFileReader(localFile)
		do {
			while let data = try reader.next(maxLength: SFTPUpload.bufferLength) {
				try await channel.write(data, to: handle) { progress?.completedUnitCount += Int64($0) }
			}
			try await synchronize(handle, on: channel)
		} catch SFTPError.status(SFTPStatus.failure) {
			throw WriteFailure()
		}
		let attributes = try await channel.attributes(of: handle)
		guard let size = attributes.size, size == UInt64(localFile.size) else {
			throw SFTPError.protocolError(code: LIBSSH2_ERROR_SFTP_PROTOCOL)
		}
		try await channel.close(handle)
		return attributes
	}

	/// Ignores that the server doesn't know the request, or that its administrator turned it off.
	private func synchronize(_ handle: SFTPHandle, on channel: SFTPChannel) async throws {
		do {
			try await channel.synchronize(handle)
		} catch SFTPError.status(SFTPStatus.unsupported), SFTPError.status(SFTPStatus.permissionDenied) {
			// The server writes the file to its disk later.
		}
	}

	/// Deletes the temporary file if that is possible, also through a new connection.
	private func removeTemporaryFile() async {
		do {
			try await withoutCancellation { [client, temporaryPath] in
				try await client.perform(onlyReads: false) { operation in
					try await operation.withChannel { try await $0.removeFile(at: temporaryPath) }
				}
			}
		} catch {
			CloudAccessDDLogDebug("SFTPUpload: the temporary file \(temporaryName) stays on the server, because deleting it failed: \(error)")
		}
	}

	// MARK: - Commit

	private func commit(_ attributes: SFTPAttributes, _ operation: SFTPOperation) async throws {
		do {
			try await operation.withChannel { try await putInPlace(on: $0) }
		} catch {
			try await finishFailedCommit(after: error, attributes)
		}
	}

	/// Checks the version of the target and then commits. It waits for the channel while the upload can still be cancelled, because that can take as long as another transfer.
	private func commitAfterLastLook(_ attributes: SFTPAttributes, _ operation: SFTPOperation) async throws {
		var isCommitting = false
		do {
			try await operation.withChannel { channel in
				guard try await isTargetCurrent(on: channel) else {
					throw CloudProviderError.itemAlreadyExists
				}
				try Task.checkCancellation()
				isCommitting = true
				try await withoutCancellation { try await putInPlace(on: channel) }
			}
		} catch where !isCommitting {
			await removeTemporaryFile()
			throw error
		} catch {
			// A cancelled task gets no channel, so an upload that took effect would look failed.
			try await withoutCancellation { try await finishFailedCommit(after: error, attributes) }
		}
	}

	/// Whether the caller's path still leads to the target, and the target is still the version that the mode names.
	private func isTargetCurrent(on channel: SFTPChannel) async throws -> Bool {
		if let linkPath = target.linkPath {
			do {
				guard try await channel.resolve(linkPath) == target.path else {
					return false
				}
			} catch SFTPError.status(SFTPStatus.noSuchFile) {
				return false
			}
		}
		return try await channel.attributesIfExisting(at: target.path)?.isReplaceable(in: mode) == true
	}

	/// Returns if the last rename took effect after all, and otherwise throws the error of the upload. It needs a channel, so the one of the commit must be released.
	private func finishFailedCommit(after error: any Error, _ attributes: SFTPAttributes) async throws {
		if let error = error as? SwapNotUndone {
			throw error.error
		}
		if error.leavesOutcomeUnknown {
			if await isInPlace(attributes) {
				return
			}
		} else {
			await removeTemporaryFile()
		}
		throw error
	}

	private func putInPlace(on channel: SFTPChannel) async throws {
		if replacesExisting {
			do {
				return try await channel.creatingItem(at: target.path, replacesFile: true) {
					try await channel.replace(target.path, with: temporaryPath)
				}
			} catch SFTPError.status(SFTPStatus.unsupported) {
				return try await swap(on: channel)
			}
		}
		try await channel.creatingItem(at: target.path, replacesFile: false) {
			try await channel.rename(temporaryPath, to: target.path)
		}
	}

	/// Replaces the target on a server that can't do it in one step. At any time, the old or the new file is complete on the server.
	private func swap(on channel: SFTPChannel) async throws {
		do {
			return try await channel.rename(temporaryPath, to: target.path)
		} catch let SFTPError.status(status) {
			guard status == SFTPStatus.failure, let attributes = try await channel.diagnosing({ try await channel.attributesIfExisting(at: target.path) }) ?? nil, attributes.itemType == .file else {
				throw try await channel.creationError(for: status, at: target.path, replacesFile: true)
			}
			guard attributes.isReplaceable(in: mode) else {
				throw CloudProviderError.itemAlreadyExists
			}
		}
		try await channel.creatingItem(at: target.path, replacesFile: true) {
			try await channel.rename(target.path, to: backupPath)
		}
		do {
			// Another client can have put a folder or another version there right before the rename.
			let backupAttributes = try await channel.attributes(ofItemAt: backupPath, followsLink: false)
			guard backupAttributes.itemType == .file, backupAttributes.isReplaceable(in: mode) else {
				throw CloudProviderError.itemAlreadyExists
			}
			try await channel.rename(temporaryPath, to: target.path)
		} catch let error where !error.leavesOutcomeUnknown {
			try await undoSwap(after: error, on: channel)
		}
		// The new file is in place, so nothing that happens to the backup changes the result.
		do {
			try await channel.removeFile(at: backupPath)
		} catch {
			CloudAccessDDLogDebug("SFTPUpload: the replaced file stays on the server as \(backupName), because deleting it failed: \(error)")
		}
	}

	/// Puts the old file back with a rename that can't replace anything, and throws the error of the upload.
	private func undoSwap(after error: any Error, on channel: SFTPChannel) async throws -> Never {
		var isUndone = true
		do {
			try await channel.rename(backupPath, to: target.path)
		} catch SFTPError.status {
			isUndone = false
			CloudAccessDDLogDebug("SFTPUpload: the old file stays on the server as \(backupName) and the new one as \(temporaryName), because the server refused to put the old one back")
		}
		var uploadError = error
		if case let SFTPError.status(status) = error {
			uploadError = try await channel.creationError(for: status, at: target.path, replacesFile: true)
		}
		throw isUndone ? uploadError : SwapNotUndone(error: uploadError)
	}

	/// Whether one look proves that the last rename took effect before the connection ended.
	private func isInPlace(_ attributes: SFTPAttributes) async -> Bool {
		if let oldAttributes = target.attributes, !oldAttributes.isProvablyDifferent(from: attributes) {
			return false
		}
		return await client.provesRename(of: attributes, from: temporaryPath, to: target.path)
	}
}

extension SFTPAttributes {
	/// Whether an upload in the mode may replace the file, as far as the version that the mode names can tell.
	func isReplaceable(in mode: CloudUploadMode) -> Bool {
		guard let expectedVersion = mode.expectedVersion else {
			return true
		}
		return version == expectedVersion
	}
}
