//
//  SMBDeletion.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import os

/// Deletes files and folders. SMB deletes only an empty folder, so a folder's items are deleted one by one.
struct SMBDeletion {
	/// What a listing shows an item as, kept with its name.
	private enum Kind: String {
		case file = "f"
		case folder = "d"
	}

	private static let batchLength = 100
	private static let concurrentFileCount = 8

	/// Opens only the item that the caller named. Everything in a folder is deleted in the session that holds the folder open. A new session wouldn't hold it, so the names could belong to a folder that replaced it.
	private let connection: SMBConnection
	/// Whether the server refused to delete an item. It is kept apart from the errors, because a thrown error would keep the other items of a batch from being deleted.
	private let hasRefusal = OSAllocatedUnfairLock(initialState: false)

	private var wasRefused: Bool {
		return hasRefusal.withLock { $0 }
	}

	init(connection: SMBConnection) {
		self.connection = connection
	}

	func deleteFile(at path: SMBPath) async throws {
		try await deleteFile(at: path, in: nil)
	}

	private func deleteFile(at path: SMBPath, in session: SMBSession?) async throws {
		try await convertingStatuses(.deleting) {
			let file = try await open(path, .changing, in: session)
			try await delete(file, at: path) {
				guard file.itemType.isTaken(byOperationOn: .file) else {
					throw CloudProviderError.itemTypeMismatch
				}
			}
		}
	}

	/**
	 Deletes the folder with everything in it. It goes on after a refusal, so that everything is deleted that can be.

	 - Throws: `CloudProviderError.itemNotFound` only if the folder itself is missing, because a vault takes that as proof that everything in it is gone. `CloudProviderError.deletionIncomplete` if the server refused to delete an item, also if the connection was lost afterwards. An error of the messages' protection is thrown as it is, also after a refusal.
	 - Parameter lastFileName: The name of a file directly in the folder that is deleted only once everything else in it is deleted.
	 */
	func deleteFolder(at path: SMBPath, deletingLast lastFileName: String? = nil) async throws {
		do {
			try await deleteTree(at: path, in: nil, deletingLast: lastFileName)
		} catch where wasRefused && !(error is CancellationError) && !error.isProtectionFailure {
			CloudAccessDDLogDebug("SMBDeletion: deleting \(path.value) failed after the server refused to delete an item: \(error)")
			throw CloudProviderError.deletionIncomplete
		}
		if wasRefused {
			throw CloudProviderError.deletionIncomplete
		}
	}

	// MARK: - Folders

	private func deleteTree(at path: SMBPath, in session: SMBSession?, deletingLast lastFileName: String? = nil) async throws {
		try await convertingStatuses(.deleting) {
			let folder = try await openFolder(at: path, in: session)
			try await delete(folder, at: path) {
				guard folder.itemType == .folder else {
					throw CloudProviderError.itemTypeMismatch
				}
				if !folder.isLink {
					try await deleteItems(in: folder, at: path, deletingLast: lastFileName)
				}
			}
		}
	}

	/// Opens the folder and keeps other clients from replacing it. Samba shows a link as the folder that it points to but refuses to read the link, so the link is opened just to be deleted.
	private func openFolder(at path: SMBPath, in session: SMBSession?) async throws -> SMBOpenFile {
		do {
			return try await open(path, .folderDeletion, in: session)
		} catch SMBError.status(SMBStatus.accessDenied.rawValue) {
			let item = try await open(path, .changing, in: session)
			guard item.isLink || item.itemType != .folder else {
				await item.close()
				throw SMBError.status(SMBStatus.accessDenied.rawValue)
			}
			return item
		}
	}

	/// Lists the folder to its end before it deletes anything, because a listing can skip items when others are deleted meanwhile.
	private func deleteItems(in folder: SMBOpenFile, at path: SMBPath, deletingLast lastFileName: String?) async throws {
		let session = folder.session
		let items = try await TemporaryNameFile { append in
			try await folder.forEachEntry { entry in
				guard let name = entry.name, SMBPath.isUsable(name) else {
					// The server could take such a name, e.g., `..\x`, for an item outside of the folder.
					recordRefusal(of: entry.name ?? "an item without a valid name", in: path, by: CloudProviderError.invalidPath)
					return
				}
				try append((entry.itemType == .folder ? Kind.folder : .file).rawValue + name)
			}
		}
		var lastFile: SMBPath?
		while true {
			var files = [SMBPath]()
			var folders = [SMBPath]()
			while files.count + folders.count < SMBDeletion.batchLength, let item = try items.next() {
				if let name = item.removingUTF8Prefix(Kind.folder.rawValue) {
					folders.append(path.appending(name))
				} else if let name = item.removingUTF8Prefix(Kind.file.rawValue) {
					if name == lastFileName {
						lastFile = path.appending(name)
					} else {
						files.append(path.appending(name))
					}
				}
			}
			guard !files.isEmpty || !folders.isEmpty else {
				break
			}
			_ = try await mapConcurrently(files, limit: SMBDeletion.concurrentFileCount) { file in
				try await deleteItem(at: file) { try await deleteFile(at: file, in: session) }
			}
			for folder in folders {
				try await deleteItem(at: folder) { try await deleteTree(at: folder, in: session) }
			}
		}
		if let lastFile, !wasRefused {
			try await deleteItem(at: lastFile) { try await deleteFile(at: lastFile, in: session) }
		}
	}

	/// Deletes an item of the folder. An item that is gone by now counts as deleted, and any answer of the server but that as a refusal.
	private func deleteItem(at path: SMBPath, _ deletion: () async throws -> Void) async throws {
		do {
			try await deletion()
		} catch CloudProviderError.itemNotFound {
			return
		} catch let error as CloudProviderError where error == .deletionIncomplete || error == .itemTypeMismatch {
			recordRefusal(of: path.value, by: error)
		} catch let error as SMBError {
			guard case .status = error else {
				throw error
			}
			recordRefusal(of: path.value, by: error)
		}
	}

	private func recordRefusal(of name: String, in folder: SMBPath? = nil, by error: any Error) {
		CloudAccessDDLogDebug("SMBDeletion: \(name) \(folder.map { "in \($0.value) " } ?? "")wasn't deleted: \(error)")
		hasRefusal.withLock { $0 = true }
	}

	// MARK: - Items

	/// - Parameter session: The session that holds the item's folder open, or `nil` for the item that the caller named, which the current connection or a new one opens.
	private func open(_ path: SMBPath, _ options: SMBOpenOptions, in session: SMBSession?) async throws -> SMBOpenFile {
		guard let session else {
			return try await connection.open(path.value, options)
		}
		return try await session.open(path.value, options)
	}

	/**
	 Runs `body` and then deletes the open item. If `body` throws, the item is only closed.

	 The item was opened, so whatever the server doesn't find afterwards, it isn't proof that the item is gone. It counts as a refusal.

	 Samba doesn't delete links. It confirms the deletion of a link and leaves it in place, or doesn't find the target of the link. So a link counts as deleted only once the server doesn't find it anymore.
	 */
	private func delete(_ item: SMBOpenFile, at path: SMBPath, after body: () async throws -> Void) async throws {
		do {
			try await markAndClose(item, after: body)
		} catch let SMBError.status(code) where SMBStatus(rawValue: code).isNotFound {
			throw SMBError.status(SMBStatus.cannotDelete.rawValue)
		}
		if item.isLink, try await withoutCancellation({ try await isPresent(path, in: item.session) }) {
			throw SMBError.status(SMBStatus.cannotDelete.rawValue)
		}
	}

	/// The server deletes a marked item when it is closed.
	private func markAndClose(_ item: SMBOpenFile, after body: () async throws -> Void) async throws {
		do {
			try await body()
			try Task.checkCancellation()
			try await withoutCancellation { try await item.setDeletionMark(true) }
		} catch {
			await item.close()
			throw error
		}
		try await item.closeForDeletion()
	}

	private func isPresent(_ path: SMBPath, in session: SMBSession) async throws -> Bool {
		do {
			try await session.open(path.value, .lookup).close()
			return true
		} catch let SMBError.status(code) where SMBStatus(rawValue: code).isNotFound {
			return false
		}
	}
}
