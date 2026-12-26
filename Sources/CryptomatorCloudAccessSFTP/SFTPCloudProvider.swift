//
//  SFTPCloudProvider.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CLibSSH2
import CryptomatorCloudAccessCore
import Foundation

/**
 Cloud provider for SFTP, the file access of SSH servers.

 The provider keeps one connection to the server open until it is released, and connects again when it needs to. Its transfers run only while the process does, so there is no variant with a background URL session, and the Files app shows no progress for them.

 A link is followed when it is listed, read or written to. Deleting or moving a link never touches its target.

 An upload writes a hidden temporary file next to its target and then renames it. On a server with OpenSSH's `posix-rename` extension, the rename replaces an old file in one step, so other clients always see the old or the new file. On any other server, the provider moves the old file aside first. If the connection or the process ends in that moment, or if the server refuses to put the old file back, the name can be missing. Both files then stay in the folder under temporary names, and repeating the upload puts a file at the name again.

 An interrupted upload can leave a temporary file on any server. Its name starts with `.cryptomator-upload-`. Listings don't show such files, and deleting their folder deletes them.

 A file that replaces another gets its permission bits, unless the server refuses that, but not its group or access control list.

 It is tested with OpenSSH. Other servers, e.g., those of NAS devices and hosting services, are untested.
 */
public final class SFTPCloudProvider: CloudProvider, ItemwiseFolderDeleting {
	/// The size up to which a download may use the channel that is kept free of transfers, because opening and listing vault folders consists of such downloads.
	static let maxSmallFileSize = 64 * 1024
	private static let readBufferLength = 64 * 1024

	private let client: SFTPClient
	private let cache: DirectoryContentCache

	/**
	 Creates the provider without connecting to the server.

	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing. The first page of a listing reads the whole folder, whose items the provider saves on disk and returns page by page.
	 - Throws: An error of the file system or of SQLite if the provider can't create its cache in the temporary folder, e.g., when the disk is full.
	 */
	public convenience init(credential: SFTPCredential, maxPageSize: Int = .max) throws {
		try self.init(client: SFTPClient(credential: credential), maxPageSize: maxPageSize)
	}

	init(client: SFTPClient, maxPageSize: Int = .max) throws {
		self.client = client
		self.cache = try DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: maxPageSize)
	}

	// MARK: - CloudProvider API

	@concurrent
	public func fetchItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		try checkResolvable(cloudPath)
		return try await perform("fetchItemMetadata(at: \(cloudPath.path))", onlyReads: true) { operation in
			let item = try await operation.withChannel { try await $0.lookUp(operation.path(for: cloudPath)) }
			return item.metadata(at: cloudPath, isAlias: false)
		}
	}

	@concurrent
	public func fetchItemList(forFolderAt cloudPath: CloudPath, withPageToken pageToken: String?) async throws -> CloudItemList {
		try Task.checkCancellation()
		try checkResolvable(cloudPath)
		if let pageToken {
			return try cache.getPage(for: cloudPath, pageToken: pageToken)
		}
		return try await perform("fetchItemList(forFolderAt: \(cloudPath.path))", onlyReads: true) { operation in
			try await cache.publishSnapshot(of: cloudPath) { snapshot in
				try await operation.withChannel { try await fillCache(snapshot, path: operation.path(for: cloudPath), on: $0) }
			}
		}
	}

	private func fillCache(_ snapshot: DirectoryContentSnapshot, path: [UInt8], on channel: SFTPChannel) async throws {
		let folder: SFTPHandle
		do {
			folder = try await channel.openFolder(at: path)
		} catch let SFTPError.status(status) {
			// OpenSSH answers a file and a missing item alike.
			if let item = try await channel.diagnosing({ try await channel.lookUp(path) }), item.itemType != .folder {
				throw CloudProviderError.itemTypeMismatch
			}
			throw SFTPError.status(status)
		}
		var index: Int64 = 0
		try await channel.forEachEntry(of: folder) { entry in
			guard let name = entry.listedName else {
				return
			}
			let item = try await channel.followLink(entry.attributes, at: path + Array("/\(name)".utf8))
			index += 1
			try cache.save(item.metadata(at: snapshot.folderEnumerationPath.appendingPathComponent(name), isAlias: item.isLink), in: snapshot, index: index)
		}
		try await channel.close(folder)
	}

	@concurrent
	public func downloadFile(from cloudPath: CloudPath, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		try checkResolvable(cloudPath)
		let phases = Progress.phases(of: progress, 999)
		return try await perform("downloadFile(from: \(cloudPath.path), to: \(localURL))", onlyReads: true) { operation in
			let metadata = try await DownloadOperation.download(to: localURL, transfer: { stagedFile in
				do {
					return try await self.transferFile(from: cloudPath, to: stagedFile, progress: phases[0], operation)
				} catch SFTPError.fileChangedDuringDownload {
					CloudAccessDDLogDebug("SFTPCloudProvider: downloadFile(from: \(cloudPath.path)) starts over, because the file changed")
					return try await self.transferFile(from: cloudPath, to: stagedFile, progress: phases[0], operation)
				}
			})
			phases.completeTransfer()
			return metadata
		}
	}

	private func transferFile(from cloudPath: CloudPath, to stagedFile: URL, progress: Progress?, _ operation: SFTPOperation) async throws -> CloudItemMetadata {
		let path = operation.path(for: cloudPath)
		async let isInLinkedFolder = isInLinkedFolder(cloudPath, operation)
		let item = try await operation.withChannel { try await $0.lookUp(path) }
		let isAlias = try await isInLinkedFolder || item.isLink
		guard item.itemType == .file else {
			throw CloudProviderError.itemTypeMismatch
		}
		let isSmall = item.attributes.size.map { $0 <= UInt64(SFTPCloudProvider.maxSmallFileSize) } ?? false
		return try await operation.withChannel(for: isSmall ? .request : .transfer) { channel in
			let handle: SFTPHandle
			do {
				handle = try await channel.openFileForReading(at: path)
			} catch SFTPError.status(SFTPStatus.noSuchFile) {
				throw CloudProviderError.itemNotFound
			}
			// The date is read before the content, so that it's never newer than the content. If a small file was replaced since the lookup, the download starts over, which costs less than another request for each of them.
			var attributes = isSmall ? item.attributes : try await channel.attributes(of: handle)
			progress?.completedUnitCount = 0
			progress?.totalUnitCount = max(1, attributes.size.map(Int64.init(clamping:)) ?? 1)
			let receivedByteCount = try await self.read(handle, into: stagedFile, progress: progress, on: channel)
			let finalAttributes = try await channel.attributes(of: handle)
			try await channel.close(handle)
			guard [attributes.size, finalAttributes.size].allSatisfy({ $0 ?? receivedByteCount == receivedByteCount }), !finalAttributes.isProvablyDifferent(from: attributes) else {
				throw SFTPError.fileChangedDuringDownload
			}
			if finalAttributes.modificationTime == nil {
				// A small file could have been replaced by an older one of the same size since the lookup, whose date would then be newer than the content.
				attributes.modificationTime = nil
			}
			return SFTPItem(attributes: attributes).metadata(at: cloudPath, isAlias: isAlias)
		}
	}

	/// Writes the content of the file to the local file, which it empties first, and returns the number of bytes.
	private func read(_ handle: SFTPHandle, into localURL: URL, progress: Progress?, on channel: SFTPChannel) async throws -> UInt64 {
		guard FileManager.default.createFile(atPath: localURL.path(percentEncoded: false), contents: nil) else {
			throw CocoaError(.fileWriteUnknown)
		}
		let localFile = try FileHandle(forWritingTo: localURL)
		defer {
			try? localFile.close()
		}
		let buffer = SFTPBuffer(count: SFTPCloudProvider.readBufferLength)
		var byteCount: UInt64 = 0
		while true {
			let count: Int
			do {
				count = try await channel.read(from: handle, into: buffer)
			} catch SFTPError.protocolError(LIBSSH2_ERROR_SFTP_PROTOCOL) {
				// The server sent no error, but an answer that doesn't fit the request. Most likely the file has become shorter, so that less came than was requested.
				throw SFTPError.fileChangedDuringDownload
			}
			guard count > 0 else {
				return byteCount
			}
			try localFile.write(contentsOf: UnsafeRawBufferPointer(rebasing: buffer.bytes.prefix(count)))
			byteCount += UInt64(count)
			if let progress {
				// The last unit stays open, because a progress that was complete once can't start over.
				progress.completedUnitCount = min(Int64(clamping: byteCount), progress.totalUnitCount - 1)
			}
		}
	}

	/// Whether the folder that holds the item is a link. The base path needs no request, because it was resolved at the login.
	private func isInLinkedFolder(_ cloudPath: CloudPath, _ operation: SFTPOperation) async throws -> Bool {
		let parentCloudPath = cloudPath.deletingLastPathComponent()
		guard cloudPath != .root, parentCloudPath != .root else {
			return false
		}
		do {
			return try await operation.withChannel { try await $0.attributes(ofItemAt: operation.path(for: parentCloudPath), followsLink: false) }.itemType == .symlink
		} catch SFTPError.status(SFTPStatus.noSuchFile) {
			throw CloudProviderError.itemNotFound
		}
	}

	/**
	 An upload whose connection ends fails with `CloudProviderError.noInternetConnection`, unless the file is provably in place.

	 With `CloudUploadMode.replaceVersion(_:)`, the provider compares the file's size and modification date before the transfer and again right before it renames the uploaded file. SFTP has no condition for a renaming, so a change between that last look and the renaming goes unnoticed. A change that keeps the size and the date goes unnoticed, too, and SFTP counts the date in whole seconds. On a server without OpenSSH's `posix-rename` extension, the provider also compares the old file after it moved it aside, and puts another version back. If the server refuses that, a version that was saved between the last look and the renaming stays in the folder under a temporary name, and so does the uploaded file.
	 */
	@concurrent
	public func uploadFile(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		let localFile = try LocalUploadFile(localURL)
		try cloudPath.checkAsTarget()
		try checkResolvable(cloudPath)
		let phases = Progress.phases(of: progress, 999)
		return try await perform("uploadFile(from: \(localURL), to: \(cloudPath.path), mode: \(mode))", onlyReads: false) { operation in
			let target = try await operation.withChannel { try await self.findUploadTarget(at: operation.path(for: cloudPath), mode: mode, on: $0) }
			let upload = SFTPUpload(client: self.client, target: target, mode: mode)
			let attributes = try await upload.run(localFile, progress: phases[0], operation)
			phases.completeTransfer()
			return SFTPItem(attributes: attributes).metadata(at: cloudPath, isAlias: false).replacingVersion(with: nil)
		}
	}

	private func findUploadTarget(at path: [UInt8], mode: CloudUploadMode, on channel: SFTPChannel) async throws -> SFTPUpload.Target {
		do {
			let item = try await channel.lookUp(path)
			guard mode != .createOnly, item.itemType == .file, item.attributes.isReplaceable(in: mode) else {
				throw CloudProviderError.itemAlreadyExists
			}
			// A rename onto a link would replace the link instead of its target.
			return try await item.isLink ? SFTPUpload.Target(path: channel.resolve(path), linkPath: path, attributes: item.attributes) : SFTPUpload.Target(path: path, linkPath: nil, attributes: item.attributes)
		} catch CloudProviderError.itemNotFound {
			guard mode.expectedVersion == nil else {
				throw CloudProviderError.itemAlreadyExists
			}
			return SFTPUpload.Target(path: path, linkPath: nil, attributes: nil)
		} catch SFTPError.status(SFTPStatus.noSuchFile) where mode.expectedVersion != nil {
			// The folder that a link leads to is gone, and the file with it. Another mode must not take the link's name for free, because the upload would replace the link.
			throw CloudProviderError.itemAlreadyExists
		}
	}

	@concurrent
	public func createFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try cloudPath.checkAsTarget()
		try checkResolvable(cloudPath)
		try await perform("createFolder(at: \(cloudPath.path))", onlyReads: false) { operation in
			let path = operation.path(for: cloudPath)
			try await operation.withChannel { channel in
				try await channel.creatingItem(at: path, replacesFile: false) { try await channel.createFolder(at: path) }
			}
		}
	}

	@concurrent
	public func deleteFile(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try cloudPath.checkAsSource()
		try checkResolvable(cloudPath)
		try await perform("deleteFile(at: \(cloudPath.path))", onlyReads: false) { operation in
			let path = operation.path(for: cloudPath)
			try await operation.withChannel { channel in
				try await channel.deletingItem {
					_ = try await channel.requireItem(at: path, type: .file)
					try await channel.removeFile(at: path)
				}
			}
		}
	}

	/// Stays cancellable between the items of the folder, because a partly deleted folder can be deleted again.
	@concurrent
	public func deleteFolder(at cloudPath: CloudPath) async throws {
		try await deleteFolder(at: cloudPath, lastFileName: nil)
	}

	@concurrent
	package func deleteFolder(at cloudPath: CloudPath, deletingLast fileName: String) async throws {
		try await deleteFolder(at: cloudPath, lastFileName: fileName)
	}

	private func deleteFolder(at cloudPath: CloudPath, lastFileName: String?) async throws {
		try Task.checkCancellation()
		try cloudPath.checkAsSource()
		try checkResolvable(cloudPath)
		try await perform("deleteFolder(at: \(cloudPath.path))", onlyReads: false) { operation in
			try await SFTPFolderDeletion(operation: operation).run(at: operation.path(for: cloudPath), deletingLast: lastFileName)
		}
	}

	/// Checks the target's parent, then the source, then the target, so that a missing source throws `parentFolderDoesNotExist` into a missing parent and `itemNotFound` onto an existing target.
	@concurrent
	public func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await moveItem(from: sourceCloudPath, to: targetCloudPath, type: .file)
	}

	/// Refuses a target below the source without a request, then checks the target's parent, the source and the target, so that a missing source throws `parentFolderDoesNotExist` into a missing parent and `itemNotFound` onto an existing target.
	@concurrent
	public func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await moveItem(from: sourceCloudPath, to: targetCloudPath, type: .folder)
	}

	private func moveItem(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, type: CloudItemType) async throws {
		try sourceCloudPath.checkAsSource()
		try targetCloudPath.checkAsTarget()
		try checkResolvable(sourceCloudPath)
		try checkResolvable(targetCloudPath)
		if type == .folder {
			try targetCloudPath.checkIsOutside(sourceCloudPath)
		}
		try await perform("moveItem(from: \(sourceCloudPath.path), to: \(targetCloudPath.path))", onlyReads: false) { operation in
			let sourcePath = operation.path(for: sourceCloudPath)
			let targetPath = operation.path(for: targetCloudPath)
			let source = try await operation.withChannel { channel in
				let parentCloudPath = targetCloudPath.deletingLastPathComponent()
				if parentCloudPath != .root {
					try await channel.requireParentFolder(at: operation.path(for: parentCloudPath))
				}
				let source = try await channel.requireItem(at: sourcePath, type: type)
				guard try await channel.attributesIfExisting(at: targetPath) == nil else {
					throw CloudProviderError.itemAlreadyExists
				}
				return source
			}
			try Task.checkCancellation()
			let client = client
			try await withoutCancellation {
				do {
					// Never the one-step rename, because it would replace an empty folder.
					try await operation.withChannel { try await $0.rename(sourcePath, to: targetPath) }
				} catch let SFTPError.status(status) {
					throw try await operation.withChannel { try await $0.moveError(for: status, from: sourcePath, to: targetPath) }
				} catch let error where error.leavesOutcomeUnknown {
					guard await client.provesRename(of: source.ownAttributes, from: sourcePath, to: targetPath) else {
						throw error
					}
				}
			}
		}
	}

	// MARK: - Internal

	/// Throws `CloudProviderError.invalidPath` also for a path with a NUL character, because OpenSSH ends the connection for one.
	private func checkResolvable(_ cloudPath: CloudPath) throws {
		try cloudPath.checkResolvable()
		guard !cloudPath.path.utf8.contains(0) else {
			throw CloudProviderError.invalidPath
		}
	}

	private func perform<T>(_ name: String, onlyReads: Bool, _ body: (SFTPOperation) async throws -> T) async throws -> T {
		return try await performLogged(name, by: "SFTPCloudProvider", convert: SFTPCloudProvider.convertStandardError) {
			try await client.perform(onlyReads: onlyReads) { operation in
				do {
					return try await body(operation)
				} catch CloudProviderError.itemNotFound {
					// It means "gone" to the caller, which isn't true for the items of a drive that was removed.
					try await operation.requireBasePath()
					throw CloudProviderError.itemNotFound
				}
			}
		}
	}

	static func convertStandardError(_ error: any Error) -> any Error {
		if error is SSHConnectionLoss || error is LocalNetworkAccessDeniedError {
			return CloudProviderError.noInternetConnection
		}
		return convertingNetworkConnectionError(error)
	}
}
