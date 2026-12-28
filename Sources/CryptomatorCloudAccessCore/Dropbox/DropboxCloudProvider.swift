//
//  DropboxCloudProvider.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 29.05.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

public final class DropboxCloudProvider: CloudProvider {
	/// The most corrected offsets that an upload session accepts while the highest offset that Dropbox confirmed doesn't rise.
	private static let maxStaleOffsetCorrections = 3

	private let client: DropboxClient
	private let maxPageSize: Int
	/// The file size from which an upload goes through an upload session. It defaults to 150 MiB, the most that Dropbox accepts in a single upload.
	private let uploadSessionThreshold: Int
	private let uploadSessionChunkLength: Int

	init(client: DropboxClient, maxPageSize: Int, uploadSessionThreshold: Int = 150 * 1024 * 1024, uploadSessionChunkLength: Int = 24 * 1024 * 1024) {
		self.client = client
		self.maxPageSize = max(1, min(maxPageSize, 2000))
		self.uploadSessionThreshold = uploadSessionThreshold
		self.uploadSessionChunkLength = uploadSessionChunkLength
	}

	/// - Parameter maxPageSize: The number of items that a listing asks Dropbox for per page, capped at 2000. Dropbox treats it as approximate, so a page can hold slightly more items.
	public convenience init(credential: DropboxCredential, maxPageSize: Int = .max) {
		self.init(client: .foreground(tokenSource: credential.tokenSource), maxPageSize: maxPageSize)
	}

	/**
	 Creates a Dropbox provider whose downloads and uploads run on the background URL session of `sessionIdentifier`, and whose other requests run on a foreground URL session.

	 - Parameter maxPageSize: The number of items that a listing asks Dropbox for per page, capped at 2000. Dropbox treats it as approximate, so a page can hold slightly more items.
	 - Parameter sessionIdentifier: The identifier of the background URL session. Providers created with the same identifier share one session, which the first of them configures, so use a separate identifier for each account.
	 - Parameter sharedContainerIdentifier: The container into which the background URL session downloads files, which an app extension must share with its app, or `nil` in the app.
	 */
	public static func withBackgroundSession(credential: DropboxCredential, maxPageSize: Int = .max, sessionIdentifier: String, sharedContainerIdentifier: String?) -> DropboxCloudProvider {
		return DropboxCloudProvider(client: .background(tokenSource: credential.tokenSource, sessionIdentifier: sessionIdentifier, sharedContainerIdentifier: sharedContainerIdentifier), maxPageSize: maxPageSize)
	}

	@concurrent
	public func fetchItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		return try await perform("fetchItemMetadata(at: \(cloudPath.path))") {
			try cloudPath.checkResolvable()
			return try await convertToCloudItemMetadata(client.metadata(path: cloudPath.path), at: cloudPath, untaggedAs: nil)
		}
	}

	@concurrent
	public func fetchItemList(forFolderAt cloudPath: CloudPath, withPageToken pageToken: String?) async throws -> CloudItemList {
		try Task.checkCancellation()
		return try await perform("fetchItemList(forFolderAt: \(cloudPath.path), withPageToken: \(pageToken ?? "nil"))") {
			try cloudPath.checkResolvable()
			let result: DropboxListFolderResult
			if let pageToken {
				do {
					result = try await client.listFolderContinue(cursor: pageToken)
				} catch DropboxError.apiError(statusCode: 400, _) {
					// Dropbox answers a malformed cursor with 400.
					throw CloudProviderError.pageTokenInvalid
				}
			} else {
				// Dropbox lists the root at "" instead of "/".
				result = try await client.listFolder(path: cloudPath == .root ? "" : cloudPath.path, limit: maxPageSize)
			}
			let items = try result.entries.compactMap { entry -> CloudItemMetadata? in
				guard entry.name.isSinglePathComponent else {
					CloudAccessDDLogDebug("DropboxCloudProvider: skipping item \(entry.name) in \(cloudPath.path), because its name is no single path component")
					return nil
				}
				return try convertToCloudItemMetadata(entry, at: cloudPath.appendingPathComponent(entry.name), untaggedAs: nil)
			}
			return CloudItemList(items: items, nextPageToken: result.hasMore ? result.cursor : nil)
		}
	}

	@concurrent
	public func downloadFile(from cloudPath: CloudPath, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		let phases = Progress.phases(of: progress, 999)
		let metadata = try await perform("downloadFile(from: \(cloudPath.path), to: \(localURL))") {
			try cloudPath.checkResolvable()
			return try await DownloadOperation.download(to: localURL, transfer: { stagedFile in
				let file = try await client.download(path: cloudPath.path, to: stagedFile, progress: phases[0], onTaskCreation: onTaskCreation)
				return try convertToCloudItemMetadata(file, at: cloudPath, untaggedAs: .file)
			})
		}
		phases.completeTransfer()
		return metadata
	}

	/**
	 A file of 150 MiB or more is uploaded through an upload session, whose chunk tasks aren't passed to `onTaskCreation`.

	 With `.replaceVersion`, Dropbox checks the version when it stores the file, for an upload session once all chunks are sent.

	 With any other mode and below the root, the parent folder is checked before and after the transfer, because Dropbox creates a folder again that is deleted in between. If the folder is gone afterwards or is another one, the upload throws `CloudProviderError.parentFolderDoesNotExist`, also if another client created the other folder. It then tries to delete the uploaded file, unless another client changed it meanwhile, together with the new folder if that holds nothing else. With `.replace`, the file stays in a folder that holds other items, because it can have replaced a file that another client created there. If the check after the transfer fails, the upload throws its error and leaves the file.

	 - Warning: This function is not atomic, because the existence of the parent folder is checked first, otherwise Dropbox creates the missing folders automatically.
	 */
	@concurrent
	public func uploadFile(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		let localFile = try LocalUploadFile(localURL)
		let phases = Progress.phases(of: progress, 999)
		let writeMode: DropboxClient.WriteMode = switch mode {
		case .createOnly:
			.add
		case .replace:
			.overwrite
		case let .replaceVersion(version):
			.update(rev: version.value)
		}
		let metadata = try await perform("uploadFile(from: \(localURL), to: \(cloudPath.path), mode: \(writeMode), fileSize: \(localFile.size))") {
			let folder = try await checkTarget(at: cloudPath)
			let folderID = try mode.expectedVersion == nil ? folder.map(DropboxCloudProvider.requiredID(of:)) : nil
			try Task.checkCancellation()
			let file = if localFile.size >= uploadSessionThreshold {
				try await uploadLargeFile(from: localFile, to: cloudPath, mode: writeMode, progress: phases[0])
			} else {
				try await client.upload(from: localFile.url, path: cloudPath.path, mode: writeMode, progress: phases[0], onTaskCreation: onTaskCreation)
			}
			if let folderID {
				try await checkFolder(ofUploadedFile: file, at: cloudPath, mode: mode, stillHasID: folderID)
			}
			return try convertToCloudItemMetadata(file, at: cloudPath, untaggedAs: .file).replacingVersion(with: nil)
		}
		phases.completeTransfer()
		return metadata
	}

	/**
	 - Warning: This function is not atomic, because the existence of the parent folder is checked first, otherwise Dropbox creates the missing folders automatically.
	 */
	@concurrent
	public func createFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await perform("createFolder(at: \(cloudPath.path))") {
			try await checkTarget(at: cloudPath)
			try Task.checkCancellation()
			try await withoutCancellation {
				try await self.client.createFolder(path: cloudPath.path)
			}
		}
	}

	@concurrent
	public func deleteFile(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await deleteItem(at: cloudPath)
	}

	@concurrent
	public func deleteFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await deleteItem(at: cloudPath)
	}

	/**
	 - Warning: This function is not atomic, because the existence of the parentFolder of the target must be checked, otherwise Dropbox creates the missing folders automatically.
	 */
	@concurrent
	public func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await moveItem(from: sourceCloudPath, to: targetCloudPath)
	}

	/**
	 - Warning: This function is not atomic, because the existence of the parentFolder of the target must be checked, otherwise Dropbox creates the missing folders automatically.
	 */
	@concurrent
	public func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await moveItem(from: sourceCloudPath, to: targetCloudPath)
	}

	// MARK: - Operations

	private func deleteItem(at cloudPath: CloudPath) async throws {
		try await perform("deleteItem(at: \(cloudPath.path))") {
			try cloudPath.checkAsSource()
			try await withoutCancellation {
				try await self.client.delete(path: cloudPath.path)
			}
		}
	}

	private func moveItem(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try await perform("moveItem(from: \(sourceCloudPath.path), to: \(targetCloudPath.path))") {
			try sourceCloudPath.checkAsSource()
			try await checkTarget(at: targetCloudPath)
			try Task.checkCancellation()
			try await withoutCancellation {
				try await self.client.move(from: sourceCloudPath.path, to: targetCloudPath.path)
			}
		}
	}

	/**
	 Uploads the file through an upload session, one chunk after the other, each from a temporary file, so that no chunk is held in memory. The progress counts bytes, and each chunk gets a share of its length.

	 An append that Dropbox rejects for its offset continues from the offset that Dropbox expects. The upload gives up after more than `maxStaleOffsetCorrections` corrections since the highest confirmed offset last rose, or for an expected offset outside the file.
	 */
	private func uploadLargeFile(from localFile: LocalUploadFile, to cloudPath: CloudPath, mode: DropboxClient.WriteMode, progress: Progress?) async throws -> DropboxMetadata {
		let fileSize = localFile.size
		progress?.totalUnitCount = fileSize
		let sessionID = try await client.startUploadSession()
		let chunks = try LocalFileChunks(localFile)
		var offset: Int64 = 0
		var highestConfirmedOffset: Int64 = 0
		var staleCorrectionCount = 0
		var sentLength: Int64 = 0
		while offset < fileSize {
			try Task.checkCancellation()
			let chunk = try chunks.chunk(at: offset, maxLength: Int64(uploadSessionChunkLength))
			defer {
				try? FileManager.default.removeItem(at: chunk.url)
			}
			let chunkProgress = progress?.makeExplicitChild(pendingUnitCount: chunk.length)
			sentLength += chunk.length
			if let correctOffset = try await client.appendToUploadSession(sessionID: sessionID, offset: offset, from: chunk.url, progress: chunkProgress) {
				guard (0 ... fileSize).contains(correctOffset) else {
					throw DropboxError.unexpectedContent
				}
				if correctOffset > highestConfirmedOffset {
					highestConfirmedOffset = correctOffset
					staleCorrectionCount = 0
				} else {
					staleCorrectionCount += 1
					guard staleCorrectionCount <= DropboxCloudProvider.maxStaleOffsetCorrections else {
						throw DropboxError.unexpectedContent
					}
				}
				offset = correctOffset
				// The bytes from the new offset are sent again, on top of those sent so far.
				progress?.totalUnitCount = sentLength + fileSize - offset
			} else {
				offset += chunk.length
				if offset > highestConfirmedOffset {
					highestConfirmedOffset = offset
					staleCorrectionCount = 0
				}
			}
		}
		try Task.checkCancellation()
		// The commit creates the file, so it runs to its end, with its retries, even if the task is cancelled meanwhile.
		return try await withoutCancellation { [offset] in
			try await self.client.finishUploadSession(sessionID: sessionID, offset: offset, path: cloudPath.path, mode: mode)
		}
	}

	/// Checks after an upload that its folder is still the one with the ID, and otherwise throws `CloudProviderError.parentFolderDoesNotExist`. The upload has committed, so this runs to its end even if the task is cancelled meanwhile.
	private func checkFolder(ofUploadedFile file: DropboxMetadata, at cloudPath: CloudPath, mode: CloudUploadMode, stillHasID folderID: String) async throws {
		try await withoutCancellation {
			guard let folder = try await self.folder(at: cloudPath.deletingLastPathComponent()) else {
				throw CloudProviderError.parentFolderDoesNotExist
			}
			let currentFolderID = try DropboxCloudProvider.requiredID(of: folder)
			guard currentFolderID != folderID else {
				return
			}
			await self.deleteUploadedFile(file, mode: mode, inFolderWithID: currentFolderID)
			throw CloudProviderError.parentFolderDoesNotExist
		}
	}

	/**
	 Deletes the file of an upload whose folder was deleted or replaced meanwhile, and the new folder with it if that holds nothing else. It deletes only what a listing of the folder shows to be the unchanged upload. A failure is only logged, so that the upload reports the missing folder.

	 An upload with `.replace` can have replaced the file of another client that created the folder again, e.g., a file with a long name in a vault, which always has its name file next to it. So its file is deleted only if the folder holds nothing else.
	 */
	private func deleteUploadedFile(_ file: DropboxMetadata, mode: CloudUploadMode, inFolderWithID folderID: String) async {
		try? await perform("deleteUploadedFile(\(file.name), inFolderWithID: \(folderID))") {
			let listing = try await client.listFolder(path: folderID, limit: 2)
			guard let fileID = file.id, let rev = file.rev, listing.entries.contains(where: { $0.id == fileID && $0.rev == rev }) else {
				CloudAccessDDLogDebug("DropboxCloudProvider: deleteUploadedFile(\(file.name), inFolderWithID: \(folderID)) keeps the file, because the folder doesn't list it unchanged")
				return
			}
			let isOnlyEntry = listing.entries.count == 1 && !listing.hasMore
			guard isOnlyEntry || mode == .createOnly else {
				CloudAccessDDLogDebug("DropboxCloudProvider: deleteUploadedFile(\(file.name), inFolderWithID: \(folderID)) keeps the file, because it can have replaced one in a folder that holds other items")
				return
			}
			try await client.delete(path: isOnlyEntry ? folderID : fileID, isSentOnce: true)
		}
	}

	// MARK: - Helpers

	/// Logs the operation and converts the errors that it throws.
	private func perform<T>(_ operation: String, _ body: () async throws -> T) async throws -> T {
		try await performLogged(operation, by: "DropboxCloudProvider", convert: convertStandardError, body)
	}

	/// Throws `CloudProviderError.itemAlreadyExists` for the root as the target, which always exists, `CloudProviderError.invalidPath` for a target that isn't `isResolvable`, and `CloudProviderError.parentFolderDoesNotExist` if the target's parent is missing or no folder. Dropbox would otherwise create missing parent folders, and it reports a file parent as a conflict, which reads as `itemAlreadyExists`. Returns the parent, or `nil` if the parent is the root, which has no metadata.
	@discardableResult
	private func checkTarget(at cloudPath: CloudPath) async throws -> DropboxMetadata? {
		try cloudPath.checkAsTarget()
		let parentCloudPath = cloudPath.deletingLastPathComponent()
		if parentCloudPath == .root {
			return nil
		}
		guard let folder = try await folder(at: parentCloudPath) else {
			throw CloudProviderError.parentFolderDoesNotExist
		}
		return folder
	}

	/// Returns the folder at the path, or `nil` if the path holds nothing or a file.
	private func folder(at cloudPath: CloudPath) async throws -> DropboxMetadata? {
		do {
			return try await perform("folder(at: \(cloudPath.path))") {
				let metadata = try await client.metadata(path: cloudPath.path)
				return try metadata.cloudItemType(untaggedAs: nil) == .folder ? metadata : nil
			}
		} catch CloudProviderError.itemNotFound, CloudProviderError.itemTypeMismatch {
			return nil
		}
	}

	private static func requiredID(of folder: DropboxMetadata) throws -> String {
		guard let id = folder.id else {
			throw DropboxError.unexpectedContent
		}
		return id
	}

	/// Dropbox reports no size or date for a folder.
	private func convertToCloudItemMetadata(_ metadata: DropboxMetadata, at cloudPath: CloudPath, untaggedAs untaggedType: CloudItemType?) throws -> CloudItemMetadata {
		if try metadata.cloudItemType(untaggedAs: untaggedType) == .folder {
			return CloudItemMetadata(name: metadata.name, cloudPath: cloudPath, itemType: .folder, lastModifiedDate: nil, size: nil)
		}
		guard let size = metadata.size else {
			throw DropboxError.unexpectedContent
		}
		return try CloudItemMetadata(name: metadata.name, cloudPath: cloudPath, itemType: .file, lastModifiedDate: metadata.lastModifiedDate, size: Int(size), version: metadata.rev.map(CloudItemVersion.init))
	}

	/// Maps a 401 to `unauthorized`, except one for a suspended account, which signing in again can't lift.
	static func convertUnauthorizedError(_ error: Error) -> Error {
		guard case let DropboxError.apiError(statusCode: 401, summary) = error, !DropboxErrorResponse.isUserSuspended(summary: summary) else {
			return error
		}
		return CloudProviderError.unauthorized
	}

	/// Maps an unauthorized request and the route errors of a 409, whose `error_summary` starts with the tags of the route's argument, e.g., `path_lookup/not_found/..` for a missing item to delete.
	func convertStandardError(_ error: Error) -> Error {
		guard case let DropboxError.apiError(statusCode, summary) = error, statusCode != 401 else {
			return DropboxCloudProvider.convertUnauthorizedError(error)
		}
		guard statusCode == 409 else {
			return error
		}
		if let error = error as? DropboxError, error.isNameTaken {
			return CloudProviderError.itemAlreadyExists
		}
		let tags = DropboxErrorResponse.tags(of: summary)
		switch (tags.first ?? "", tags.dropFirst().first ?? "") {
		case ("path", "not_found"), ("path_lookup", "not_found"), ("from_lookup", "not_found"):
			return CloudProviderError.itemNotFound
		case ("path", "not_file"), ("path", "not_folder"), ("path_lookup", "not_file"), ("path_lookup", "not_folder"), ("from_lookup", "not_file"), ("from_lookup", "not_folder"):
			return CloudProviderError.itemTypeMismatch
		case ("path", "insufficient_space"), ("path_write", "insufficient_space"), ("from_write", "insufficient_space"), ("to", "insufficient_space"), ("insufficient_quota", _):
			return CloudProviderError.quotaInsufficient
		case ("reset", _):
			return CloudProviderError.pageTokenInvalid
		default:
			return error
		}
	}
}
