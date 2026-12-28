//
//  SFTPFolderDeletion.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import Foundation
import os

/**
 Deletes a folder with everything in it, because SFTP deletes only empty folders.

 It goes on after an item that the server refuses to delete, so that as much as possible is deleted. It doesn't enter a link that it finds. SFTP always follows a link when it opens a folder, though. So if another client replaces a folder with a link between the check and the opening, the items in the link's target are deleted.
 */
struct SFTPFolderDeletion {
	/// How an item is deleted. It is the first character of the item's name in the file that keeps the names.
	private enum Kind: String {
		case folder = "d"
		case fileOrLink = "f"
	}

	private struct Findings {
		var hasRefusal = false
		var hasMissingItem = false
	}

	private static let batchCount = 100

	private let operation: SFTPOperation
	private let findings = OSAllocatedUnfairLock(initialState: Findings())

	init(operation: SFTPOperation) {
		self.operation = operation
	}

	/**
	 Deletes the folder at the path, or only the link if a link to a folder is there.

	 - Parameter lastFileName: The name of a file directly in the folder that is deleted only once everything else in it is deleted.
	 - Throws:
	   - `CloudProviderError.itemNotFound` or `CloudProviderError.itemTypeMismatch` if no folder is at the path.
	   - `CloudProviderError.deletionIncomplete` if the server refused to delete an item, even if another error ended the deletion afterwards. A cancellation is still thrown as such.
	   - `SFTPError.basePathNotFound` if items were missing and the base path is gone, too.
	   - Otherwise the error that ended the deletion.
	 */
	func run(at path: [UInt8], deletingLast lastFileName: String? = nil) async throws {
		do {
			let names = try await operation.withChannel { channel in
				let item = try await channel.deletingItem {
					let item = try await channel.requireItem(at: path, type: .folder)
					if item.isLink {
						try await channel.removeFile(at: path)
					}
					return item
				}
				return item.isLink ? nil : try await readNames(ofFolderAt: path, on: channel)
			}
			if let names {
				try await deleteFolder(at: path, names, deletingLast: lastFileName)
			}
		} catch let error where !isCancellationError(error) && findings.withLock({ $0.hasRefusal }) {
			CloudAccessDDLogDebug("SFTPCloudProvider: deleting a folder failed after the server refused to delete an item: \(error)")
			throw CloudProviderError.deletionIncomplete
		}
		let findings = findings.withLock { $0 }
		if findings.hasRefusal {
			throw CloudProviderError.deletionIncomplete
		}
		if findings.hasMissingItem {
			// If the whole base path is gone, nothing was deleted. The deletion is finished, so a cancellation doesn't matter anymore.
			try await withoutCancellation { [operation] in
				try await operation.requireBasePath()
			}
		}
	}

	private func deleteFolder(at path: [UInt8], _ names: TemporaryNameFile, deletingLast lastFileName: String? = nil) async throws {
		var files = [[UInt8]]()
		var lastFile: [UInt8]?
		while let entry = try names.next() {
			let itemPath = path + Array("/".utf8) + Array(entry.utf8.dropFirst())
			if entry.utf8.starts(with: Kind.folder.rawValue.utf8) {
				if let names = try await readNames(ofSubfolderAt: itemPath) {
					try await deleteFolder(at: itemPath, names)
				}
				continue
			}
			if let lastFileName, entry.utf8.dropFirst().elementsEqual(lastFileName.utf8) {
				lastFile = itemPath
				continue
			}
			files.append(itemPath)
			if files.count == SFTPFolderDeletion.batchCount {
				try await deleteFiles(at: files)
				files = []
			}
		}
		try await deleteFiles(at: files)
		if let lastFile, !findings.withLock({ $0.hasRefusal }) {
			try await deleteFiles(at: [lastFile])
		}
		try await operation.withChannel { channel in
			do {
				try await channel.removeFolder(at: path)
			} catch SFTPError.status(SFTPStatus.noSuchFile) {
				// OpenSSH answers like this for a file or a link, too.
				try await recordNoSuchFile(at: path, on: channel)
			} catch SFTPError.status {
				recordRefusal()
			}
		}
	}

	private func readNames(ofSubfolderAt path: [UInt8]) async throws -> TemporaryNameFile? {
		return try await operation.withChannel { channel in
			do {
				// The listing of the parent folder can be long ago.
				guard let attributes = try await channel.attributesIfExisting(at: path) else {
					recordMissingItem()
					return nil
				}
				guard attributes.itemType == .folder else {
					recordRefusal()
					return nil
				}
			} catch SFTPError.status {
				recordRefusal()
				return nil
			}
			return try await readNames(ofFolderAt: path, on: channel)
		}
	}

	/// Reads the whole folder before anything in it is deleted, because deleting during a listing can skip items. Returns `nil` if the folder is gone or can't be read.
	///
	/// Opening the folder follows a link, so the caller must have looked the item up right before, on the same channel. Waiting for another channel can take as long as a transfer.
	private func readNames(ofFolderAt path: [UInt8], on channel: SFTPChannel) async throws -> TemporaryNameFile? {
		do {
			let folder: SFTPHandle
			do {
				folder = try await channel.openFolder(at: path)
			} catch SFTPError.status(SFTPStatus.noSuchFile) {
				try await recordNoSuchFile(at: path, on: channel)
				return nil
			}
			let names = try await TemporaryNameFile { append in
				try await channel.forEachEntry(of: folder) { try appendName(of: $0, append) }
			}
			try await channel.close(folder)
			return names
		} catch SFTPError.status {
			recordRefusal()
			return nil
		}
	}

	private func appendName(of entry: SFTPFolderEntry, _ append: (String) throws -> Void) throws {
		guard !entry.isFolderReference else {
			return
		}
		guard let name = entry.validName else {
			// A path with such a name could lead to another item.
			recordRefusal()
			return
		}
		let kind = entry.attributes.itemType == .folder ? Kind.folder : Kind.fileOrLink
		try append(kind.rawValue + name)
	}

	private func deleteFiles(at paths: [[UInt8]]) async throws {
		_ = try await mapConcurrently(paths, limit: SSHConnection.maxChannelCount) { path in
			try await operation.withChannel { channel in
				do {
					try await channel.removeFile(at: path)
				} catch SFTPError.status(SFTPStatus.noSuchFile) {
					recordMissingItem()
				} catch SFTPError.status {
					recordRefusal()
				}
			}
		}
	}

	private func recordRefusal() {
		findings.withLock { $0.hasRefusal = true }
	}

	/// An item that is gone counts as deleted, because another client can have deleted it.
	private func recordMissingItem() {
		findings.withLock { $0.hasMissingItem = true }
	}

	/// Records what the status "no such file" of a request on the folder means.
	private func recordNoSuchFile(at path: [UInt8], on channel: SFTPChannel) async throws {
		if try await channel.diagnosing({ try await channel.attributesIfExisting(at: path) == nil }) == true {
			recordMissingItem()
		} else {
			recordRefusal()
		}
	}
}
