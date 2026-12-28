//
//  GoogleDriveCloudProvider.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 24.04.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

public final class GoogleDriveCloudProvider: CloudProvider {
	private typealias Preflight = IdentifierAddressedPreflight<GoogleDriveItem>

	private static let metadataFields = "name,modifiedTime,size,headRevisionId,mimeType,parents,trashed"
	private static let listingFields = "nextPageToken,files(id,name,modifiedTime,size,headRevisionId,mimeType,shortcutDetails)"
	private static let shortcutTargetFields = "modifiedTime,size,headRevisionId,mimeType"
	private static let lookupFields = "nextPageToken,files(id,name,mimeType,shortcutDetails)"
	private static let moveFields = "id,name,modifiedTime,mimeType,shortcutDetails"
	private static let versionCheckFields = "etag,headRevisionId,labels(trashed)"
	private static let folderCheckFields = "trashed"
	private static let storedItemCheckFields = "headRevisionId,mimeType,parents"
	private static let emptinessCheckFields = "nextPageToken,files(id)"

	private let client: GoogleDriveClient
	private let identifierCache: IdentifierCache<GoogleDriveItem>
	private let maxPageSize: Int

	init(client: GoogleDriveClient, maxPageSize: Int = .max) throws {
		self.client = client
		self.identifierCache = try IdentifierCache<GoogleDriveItem>()
		let maxAllowedItemLimit = 1000
		self.maxPageSize = min(max(1, maxPageSize), maxAllowedItemLimit)
	}

	/**
	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing, capped at 1000.
	 - Throws: An error of the file system or of SQLite if the provider can't create its cache in the temporary folder, e.g., when the disk is full.
	 */
	public convenience init(credential: GoogleDriveCredential, maxPageSize: Int = .max) throws {
		try self.init(client: .foreground(tokenSource: credential.tokenSource), maxPageSize: maxPageSize)
	}

	/**
	 Creates a Google Drive provider whose downloads and uploads run on the background URL session of `sessionIdentifier`, and whose other requests run on a foreground URL session.

	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing, capped at 1000.
	 - Parameter sessionIdentifier: The identifier of the background URL session. Providers created with the same identifier share one session, which the first of them configures, so use a separate identifier for each account.
	 - Parameter sharedContainerIdentifier: The container into which the background URL session downloads files, which an app extension must share with its app, or `nil` in the app.
	 - Throws: An error of the file system or of SQLite if the provider can't create its cache in the temporary folder, e.g., when the disk is full.
	 */
	public static func withBackgroundSession(credential: GoogleDriveCredential, maxPageSize: Int = .max, sessionIdentifier: String, sharedContainerIdentifier: String?) throws -> GoogleDriveCloudProvider {
		return try GoogleDriveCloudProvider(client: .background(tokenSource: credential.tokenSource, sessionIdentifier: sessionIdentifier, sharedContainerIdentifier: sharedContainerIdentifier), maxPageSize: maxPageSize)
	}

	@concurrent
	public func fetchItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		return try await preflight.read(at: cloudPath) { try await fetchItemMetadata(for: $0) }
	}

	@concurrent
	public func fetchItemList(forFolderAt cloudPath: CloudPath, withPageToken pageToken: String?) async throws -> CloudItemList {
		try Task.checkCancellation()
		let changeMark = try identifierCache.changeMark()
		let item = try await resolvePath(forItemAt: cloudPath)
		try Task.checkCancellation()
		return try await fetchItemList(for: item, pageToken: pageToken, changeMark: changeMark)
	}

	@concurrent
	public func downloadFile(from cloudPath: CloudPath, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		let phases = Progress.phases(of: progress, 999)
		let metadata = try await preflight.read(at: cloudPath) { try await downloadFile(for: $0, to: localURL, progress: phases[0], onTaskCreation: onTaskCreation) }
		phases.completeTransfer()
		return metadata
	}

	/**
	 With `.replaceVersion`, an additional request compares the version before the transfer, and Google Drive checks when it stores the file that it hasn't changed since. Because Google Drive also counts a change of the metadata, a file that is renamed in between is refused, too. An upload session that expired looks like a file that is gone, so it is also reported as `CloudProviderError.itemAlreadyExists`.

	 If another client moves the file to the trash in between, Google Drive stores the content in the trashed file. The upload throws `CloudProviderError.itemAlreadyExists` then, too.

	 With any other mode and below the root, an additional request checks after the transfer whether the parent folder is in the trash, because Google Drive accepts files into a trashed folder. If the folder is in the trash, the upload throws `CloudProviderError.parentFolderDoesNotExist` and tries to delete the file, unless it replaced one or another client moved or changed it meanwhile. If the folder is gone, the upload throws the same error and leaves the file, which is usually gone with the folder. If the check fails, the upload throws its error and leaves the file. Google Drive reports a folder that went to the trash with a folder that contains it only after some seconds, so the upload can miss that.
	 */
	@concurrent
	public func uploadFile(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		return try await preflight.performUpload(to: cloudPath, mode: mode) {
			let upload = try await preflight.prepareUpload(from: localURL, to: cloudPath, mode: mode)
			let phases = Progress.phases(of: progress, 999)
			let metadata = try await uploadFile(upload, to: cloudPath, mode: mode, progress: phases[0], onTaskCreation: onTaskCreation)
			phases.completeTransfer()
			return metadata
		}
	}

	/// Below the root, an additional request checks afterwards whether the parent folder is in the trash, as after an upload. If the folder is in the trash, the call throws `CloudProviderError.parentFolderDoesNotExist` and tries to delete the new folder, unless another client moved it or put an item into it meanwhile. If the folder is gone, the call throws the same error and leaves the new folder, which is usually gone with it. If the check fails, the call throws its error and leaves the new folder. It can miss a parent folder that went to the trash some seconds ago with a folder that contains it.
	@concurrent
	public func createFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let creation = try await preflight.prepareCreateFolder(at: cloudPath)
		try await createFolder(creation, with: cloudPath.lastPathComponent)
	}

	@concurrent
	public func deleteFile(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let item = try await preflight.resolveSource(at: cloudPath, type: .file, operation: "deleteFile")
		try await deleteItem(for: item)
	}

	@concurrent
	public func deleteFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let item = try await preflight.resolveSource(at: cloudPath, type: .folder, operation: "deleteFolder")
		try await deleteItem(for: item)
	}

	/// Right before a move to another folder below the root, an additional request checks whether that folder is in the trash, because Google Drive would accept the move, and the file would disappear with the folder. If the folder is in the trash or gone, the call throws `CloudProviderError.parentFolderDoesNotExist`. If the check fails, the call throws its error. In both cases, nothing is moved. The call can miss a folder that another client trashes meanwhile, or that went to the trash some seconds ago with a folder that contains it.
	@concurrent
	public func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let move = try await preflight.prepareMove(from: sourceCloudPath, to: targetCloudPath, type: .file, operation: "moveFile")
		try await moveItem(move, to: targetCloudPath)
	}

	/// Checks the target's parent folder like `moveFile(from:to:)`.
	@concurrent
	public func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let move = try await preflight.prepareMove(from: sourceCloudPath, to: targetCloudPath, type: .folder, operation: "moveFolder")
		try await moveItem(move, to: targetCloudPath)
	}

	// MARK: - Operations

	private func fetchItemMetadata(for read: Preflight.Read, isAlias: Bool = false) async throws -> CloudItemMetadata {
		let item = read.item
		return try await perform("fetchItemMetadata(for: \(item.identifier))") {
			let file = try await client.file(id: item.resolvedIdentifier, fields: GoogleDriveCloudProvider.metadataFields)
			try Self.checkIsAtPath(file, of: read)
			return try convertToCloudItemMetadata(file, at: item.cloudPath, isAlias: isAlias)
		}
	}

	private func fetchItemList(for item: GoogleDriveItem, pageToken: String?, changeMark: ChangeMark) async throws -> CloudItemList {
		guard item.effectiveItemType == .folder else {
			throw CloudProviderError.itemTypeMismatch
		}
		return try await perform("fetchItemList(for: \(item.identifier), pageToken: \(pageToken ?? "nil"))") {
			let fileList: GoogleDriveFileList
			do {
				fileList = try await client.files(query: GoogleDriveClient.query(inFolder: item.resolvedIdentifier), pageSize: maxPageSize, pageToken: pageToken, fields: GoogleDriveCloudProvider.listingFields)
			} catch GoogleDriveError.apiError(statusCode: 400, _, _) where pageToken != nil {
				throw CloudProviderError.pageTokenInvalid
			}
			var items = [CloudItemMetadata]()
			for file in fileList.files ?? [] {
				guard let name = file.name else {
					throw GoogleDriveError.missingItemName
				}
				guard name.isSinglePathComponent else {
					CloudAccessDDLogDebug("GoogleDriveCloudProvider: skipping item \(name) in \(item.cloudPath.path), because its name is no single path component")
					continue
				}
				let child = try GoogleDriveItem(cloudPath: item.cloudPath.appendingPathComponent(name), file: file)
				try identifierCache.addOrUpdate(child, ifStillBelow: item, unchangedSince: changeMark)
				guard let shortcut = child.shortcut else {
					try items.append(convertToCloudItemMetadata(file, at: child.cloudPath, isAlias: file.mimeType == GoogleDriveJSON.shortcutMimeType))
					continue
				}
				try Task.checkCancellation()
				do {
					try await items.append(resolveShortcut(shortcut, at: child.cloudPath))
				} catch let error where isTargetUnavailable(error) {
					// A shortcut whose target is unavailable is left out. Any other failure fails the listing, which would otherwise look complete without the shortcut.
					continue
				}
			}
			return CloudItemList(items: items, nextPageToken: fileList.nextPageToken)
		}
	}

	/// Whether the item, or the folder that holds it, is a shortcut, in which case the request reaches the shortcut's target or an item inside it.
	private func isReachedThroughShortcut(_ read: Preflight.Read) -> Bool {
		return read.item.shortcut != nil || read.parent?.shortcut != nil
	}

	private func downloadFile(for read: Preflight.Read, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		let item = read.item
		guard item.effectiveItemType == .file else {
			throw CloudProviderError.itemTypeMismatch
		}
		let remoteMetadata = try await fetchItemMetadata(for: read, isAlias: isReachedThroughShortcut(read))
		try Task.checkCancellation()
		return try await DownloadOperation.download(to: localURL, transfer: { stagedFile in
			try await perform("downloadFile(for: \(item.identifier), to: \(localURL))") {
				try await client.download(fileID: item.resolvedIdentifier, to: stagedFile, progress: progress, onTaskCreation: onTaskCreation)
			}
			return remoteMetadata
		})
	}

	private func uploadFile(_ upload: Preflight.Upload, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		let parentItem = upload.parent
		let localFile = upload.file
		return try await performUpload("uploadFile(for: \(parentItem.identifier), from: \(localFile.url), to: \(cloudPath.path))", mode: mode) {
			if let version = mode.expectedVersion {
				let file = try await uploadFile(from: localFile, replacing: version, of: upload.existing, progress: progress, onTaskCreation: onTaskCreation)
				return try commit(upload, of: file, to: cloudPath)
			}
			return try await preflight.uncachingFoldersOnFailure(along: parentItem.cloudPath, unless: isQuotaRefusal) {
				let file = try await client.upload(from: localFile, name: cloudPath.lastPathComponent, parentID: parentItem.resolvedIdentifier, existingFileID: upload.existing?.resolvedIdentifier, progress: progress, onTaskCreation: onTaskCreation)
				try await checkFolder(parentItem, ofStoredItem: file, isNew: upload.existing == nil)
				return try commit(upload, of: file, to: cloudPath)
			}
		}
	}

	/// The cache keeps a replaced shortcut at its path, so that deleting the path deletes the shortcut, not the target that received the content.
	private func commit(_ upload: Preflight.Upload, of file: GoogleDriveFile, to cloudPath: CloudPath) throws -> CloudItemMetadata {
		try identifierCache.commitMutation(upload.existing ?? GoogleDriveItem(cloudPath: cloudPath, file: file), ifStillBelow: upload.parent, unchangedSince: upload.changeMark)
		return try convertToCloudItemMetadata(file, at: cloudPath).replacingVersion(with: nil)
	}

	/// Uploads the file as new content of the existing file, or of a shortcut's target, if it is still the version. The version is the revision of the content, but Drive takes only an `etag` as the condition of an upload, so one request reads both together.
	private func uploadFile(from localFile: LocalUploadFile, replacing version: CloudItemVersion, of existingItem: GoogleDriveItem?, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> GoogleDriveFile {
		guard let fileID = existingItem?.resolvedIdentifier else {
			throw CloudProviderError.itemAlreadyExists
		}
		let currentFile = try await client.v2File(id: fileID, fields: GoogleDriveCloudProvider.versionCheckFields)
		guard !currentFile.isTrashed, currentFile.headRevisionId == version.value else {
			throw CloudProviderError.itemAlreadyExists
		}
		guard let eTag = currentFile.etag else {
			throw GoogleDriveError.unexpectedContent
		}
		let uploadedFile = try await client.uploadFileVersion(from: localFile, fileID: fileID, ifMatch: eTag, progress: progress, onTaskCreation: onTaskCreation)
		guard !uploadedFile.isTrashed else {
			throw CloudProviderError.itemAlreadyExists
		}
		return GoogleDriveFile(uploadedFile)
	}

	private func createFolder(_ creation: Preflight.CreateFolder, with name: String) async throws {
		let parentItem = creation.parent
		try await perform("createFolder(for: \(parentItem.identifier), with: \(name))") {
			try await preflight.uncachingFoldersOnFailure(along: parentItem.cloudPath) {
				let folder = try await withoutCancellation {
					try await self.client.createFolder(name: name, parentID: parentItem.resolvedIdentifier)
				}
				try await checkFolder(parentItem, ofStoredItem: folder, isNew: true)
				try identifierCache.commitMutation(GoogleDriveItem(cloudPath: parentItem.cloudPath.appendingPathComponent(name), file: folder), ifStillBelow: parentItem, unchangedSince: creation.changeMark)
			}
		}
	}

	/// Whether Google Drive refused an upload for its storage quota. The upload stored nothing then, so the cached folders can stay. Without this exception, a queue of uploads into a full Drive would drop them again and again, and other operations would have to look them up each time.
	private func isQuotaRefusal(_ error: Error) -> Bool {
		guard case GoogleDriveError.apiError(statusCode: 403, reason: "storageQuotaExceeded", _) = error else {
			return false
		}
		return true
	}

	/**
	 Checks after an upload or a folder creation that the folder isn't in the trash or gone, and otherwise throws `CloudProviderError.parentFolderDoesNotExist`. The item is stored, so this runs to its end even if the task is cancelled meanwhile. It asks for the folder, because a new item in a trashed folder never reports the trash itself, and a replaced one does so late.

	 A new item in a trashed folder is deleted, while a replaced one belongs to the folder and stays there. If the folder was erased, nothing is deleted, because Google Drive erases a folder's items with it. An item that still exists can have been moved away before. It can also be left over in a shared folder that another account erased, because erasing a folder erases only the items in it that the erasing account owns.
	 */
	private func checkFolder(_ folderItem: GoogleDriveItem, ofStoredItem storedItem: GoogleDriveFile, isNew: Bool) async throws {
		guard folderItem.cloudPath != .root else {
			return
		}
		try await withoutCancellation {
			guard try await self.isTrashed(folderItem) else {
				return
			}
			if isNew {
				await self.deleteStoredItem(storedItem, in: folderItem)
			}
			throw CloudProviderError.parentFolderDoesNotExist
		}
	}

	/// Checks before a move that the folder it goes into isn't in the trash or gone, and otherwise throws `CloudProviderError.parentFolderDoesNotExist` and drops the cached rows of the folder's path. If the check itself fails, its error is thrown and the rows stay, because it says nothing about the folder.
	private func checkFolder(beforeMoveInto folderItem: GoogleDriveItem) async throws {
		guard folderItem.cloudPath != .root else {
			return
		}
		try await preflight.uncachingFoldersOnFailure(along: folderItem.cloudPath, unless: isFailedFolderCheck) {
			guard try await !isTrashed(folderItem) else {
				throw CloudProviderError.parentFolderDoesNotExist
			}
		}
		try Task.checkCancellation()
	}

	private func isFailedFolderCheck(_ error: Error) -> Bool {
		return error as? CloudProviderError != .parentFolderDoesNotExist
	}

	/// Whether the folder is in the trash. Throws `CloudProviderError.parentFolderDoesNotExist` if it is gone.
	private func isTrashed(_ folderItem: GoogleDriveItem) async throws -> Bool {
		let folder: GoogleDriveFile
		do {
			folder = try await client.file(id: folderItem.resolvedIdentifier, fields: GoogleDriveCloudProvider.folderCheckFields)
		} catch GoogleDriveError.apiError(statusCode: 404, _, _) {
			throw CloudProviderError.parentFolderDoesNotExist
		}
		guard let isTrashed = folder.trashed else {
			throw GoogleDriveError.unexpectedContent
		}
		return isTrashed
	}

	/// Deletes an item that was stored in a trashed folder, unless another client moved it out of the folder or changed its content since, because the deletion is final and takes everything in a folder with it. A failure is only logged, so that the mutation reports the missing folder.
	private func deleteStoredItem(_ storedItem: GoogleDriveFile, in folderItem: GoogleDriveItem) async {
		guard let identifier = storedItem.id else {
			return
		}
		try? await perform("deleteStoredItem(\(identifier), in: \(folderItem.identifier))") {
			let currentItem = try await client.file(id: identifier, fields: GoogleDriveCloudProvider.storedItemCheckFields)
			guard currentItem.parents?.contains(folderItem.resolvedIdentifier) == true, try await hasUnchangedContent(currentItem, withID: identifier, since: storedItem) else {
				CloudAccessDDLogDebug("GoogleDriveCloudProvider: deleteStoredItem(\(identifier), in: \(folderItem.identifier)) keeps the item, because it was moved or changed")
				return
			}
			try await client.delete(id: identifier, isSentOnce: true)
		}
	}

	/// Whether a file still has the revision that was stored, or a new folder is still empty. A folder has no revision, so its items are listed. Without an answer, the content counts as changed.
	private func hasUnchangedContent(_ currentItem: GoogleDriveFile, withID identifier: String, since storedItem: GoogleDriveFile) async throws -> Bool {
		guard currentItem.mimeType == GoogleDriveJSON.folderMimeType else {
			return currentItem.headRevisionId != nil && currentItem.headRevisionId == storedItem.headRevisionId
		}
		let children = try await client.files(query: GoogleDriveClient.query(inFolderIncludingTrash: identifier), pageSize: 1, pageToken: nil, fields: GoogleDriveCloudProvider.emptinessCheckFields)
		return children.files?.isEmpty == true && children.nextPageToken == nil
	}

	/// Deletes a shortcut itself, not its target.
	private func deleteItem(for item: GoogleDriveItem) async throws {
		try await perform("deleteItem(for: \(item.identifier))") {
			try await preflight.commitDelete(item) {
				try await withoutCancellation {
					try await self.client.delete(id: item.identifier)
				}
			}
		}
	}

	/**
	 Moves a shortcut itself, not its target, and moves out of and into the target of a shortcut to a folder.

	 It sends no parent change if the source's folder and the target's folder resolve to the same identifier, so that a move through a shortcut to the folder that holds the item is a rename too.

	 Before a move into another folder below the root, it checks that folder. A check after the move would have to move the item back, which could fail or meet another client's change, and the item can be the only copy.
	 */
	private func moveItem(_ move: Preflight.Move, to targetCloudPath: CloudPath) async throws {
		let sourceItem = move.source
		let isRename = move.sourceParent.resolvedIdentifier == move.targetParent.resolvedIdentifier
		let addParents = isRename ? nil : move.targetParent.resolvedIdentifier
		let removeParents = isRename ? nil : move.sourceParent.resolvedIdentifier
		try await perform("moveItem(for: \(sourceItem.identifier), from: \(sourceItem.cloudPath.path), to: \(targetCloudPath.path))") {
			if !isRename {
				try await checkFolder(beforeMoveInto: move.targetParent)
			}
			try await preflight.commitMove(move, to: targetCloudPath) {
				let file = try await withoutCancellation {
					try await self.client.update(id: sourceItem.identifier, name: targetCloudPath.lastPathComponent, addParents: addParents, removeParents: removeParents, fields: GoogleDriveCloudProvider.moveFields)
				}
				return try GoogleDriveItem(cloudPath: targetCloudPath, file: file)
			}
		}
	}

	// MARK: - Resolve Path

	private var preflight: Preflight {
		return Preflight(cache: identifierCache, providerName: "GoogleDriveCloudProvider", lookUp: getGoogleDriveItem(name:parentItem:))
	}

	private func resolvePath(forItemAt cloudPath: CloudPath) async throws -> GoogleDriveItem {
		return try await preflight.resolve(at: cloudPath)
	}

	/**
	 Searches the folder that `parentItem` leads to (`resolvedIdentifier`) for an item named `name`, and returns `nil` if it holds none.

	 This is necessary because Google Drive does not use normal paths, but only works with (parent-)identifiers.

	 Shortcuts are supported by resolving them transparently to the target.

	 The search follows page tokens until it finds the item, because the query's `contains` also matches other names and Drive can return a short or empty page before the list ends.

	 Workaround for cyrillic names: https://stackoverflow.com/a/47282129/1759462
	 */
	private func getGoogleDriveItem(name: String, parentItem: GoogleDriveItem) async throws -> GoogleDriveItem? {
		let query = GoogleDriveClient.query(inFolder: parentItem.resolvedIdentifier, named: name)
		var pageToken: String?
		while true {
			let fileList = try await perform("getGoogleDriveItem(name: \(name), parentItem: \(parentItem.identifier), pageToken: \(pageToken ?? "nil"))") {
				try await client.files(query: query, pageSize: nil, pageToken: pageToken, fields: GoogleDriveCloudProvider.lookupFields)
			}
			if let file = fileList.files?.first(where: { $0.name == name }) {
				return try GoogleDriveItem(cloudPath: parentItem.cloudPath.appendingPathComponent(name), file: file)
			}
			guard let nextPageToken = fileList.nextPageToken else {
				return nil
			}
			try Task.checkCancellation()
			pageToken = nextPageToken
		}
	}

	// MARK: - Resolve Shortcut

	private func resolveShortcut(_ shortcut: GoogleDriveShortcut, at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		CloudAccessDDLogDebug("GoogleDriveCloudProvider: resolveShortcut(\(shortcut.targetIdentifier), at: \(cloudPath.path)) called")
		let file = try await client.file(id: shortcut.targetIdentifier, fields: GoogleDriveCloudProvider.shortcutTargetFields)
		return try convertToCloudItemMetadata(file, at: cloudPath, isAlias: true)
	}

	// MARK: - Helpers

	/**
	 Checks that Google Drive still reports the item of a read at the read's path: not in the trash, and with the path's name and folder.

	 The trash is checked, because a request by identifier still returns an item in it, while a lookup leaves it out.

	 The root isn't checked, because its path has no name to compare, and neither is a shortcut, because its read returns the target. An item directly in the root is compared without its folder, because the root's cached identifier is an alias that Google Drive doesn't report. An item in a shortcut's target reports the target as its folder, so the folder is compared by its `resolvedIdentifier`. A missing folder is no contradiction, because Google Drive leaves out a folder that the user can't access.

	 - Throws: `ItemLeftPathError` if the item is in the trash, or if the name or the folder differs.
	 */
	private static func checkIsAtPath(_ file: GoogleDriveFile, of read: Preflight.Read) throws {
		guard let parentItem = read.parent, read.item.shortcut == nil else {
			return
		}
		if file.trashed == true {
			throw ItemLeftPathError()
		}
		try read.checkIsAtPath(name: file.name, parentIdentifier: nil)
		if parentItem.cloudPath != .root, let parents = file.parents, !parents.contains(parentItem.resolvedIdentifier) {
			throw ItemLeftPathError()
		}
	}

	/**
	 Checks whether a shortcut's target request failed in a way that leaves the shortcut out of the listing: a 404, or a 403 that `convertStandardError` passes through raw and that isn't retried.

	 Such a 403 usually refuses the target itself, e.g., one that isn't shared with the user. A project's daily limit or a domain policy that begins between the folder request and the target request also leaves the shortcut out.
	 */
	private func isTargetUnavailable(_ error: Error) -> Bool {
		switch error {
		case GoogleDriveError.apiError(statusCode: 404, _, _):
			return true
		case let GoogleDriveError.apiError(statusCode: 403, reason, _):
			return !GoogleDriveError.isRetryable(statusCode: 403, reason: reason) && Self.convertStandardError(error) is GoogleDriveError
		default:
			return false
		}
	}

	private func convertToCloudItemMetadata(_ file: GoogleDriveFile, at cloudPath: CloudPath, isAlias: Bool = false) throws -> CloudItemMetadata {
		return try CloudItemMetadata(name: cloudPath.lastPathComponent, cloudPath: cloudPath, itemType: file.cloudItemType, lastModifiedDate: file.lastModifiedDate, size: file.sizeValue, version: file.headRevisionId.map { CloudItemVersion($0) }, isAlias: isAlias)
	}

	/// Logs the operation and converts the errors that it throws.
	private func perform<T>(_ operation: String, _ body: () async throws -> T) async throws -> T {
		try await performLogged(operation, by: "GoogleDriveCloudProvider", convert: Self.convertStandardError, body)
	}

	/// Logs an upload and converts the errors that it throws (see `convertUploadError(_:mode:)`).
	private func performUpload<T>(_ operation: String, mode: CloudUploadMode, _ body: () async throws -> T) async throws -> T {
		try await performLogged(operation, by: "GoogleDriveCloudProvider", convert: { Self.convertUploadError($0, mode: mode) }, body)
	}

	/// Converts an error of an upload's requests. If the upload replaces only a version, a 412 means that the file has changed and a 404 that it is gone, so both are `CloudProviderError.itemAlreadyExists`. An expired upload session also answers 404 and can't be told apart from that.
	private static func convertUploadError(_ error: Error, mode: CloudUploadMode) -> Error {
		switch (mode, error) {
		case (.replaceVersion, GoogleDriveError.apiError(statusCode: 404, _, _)), (.replaceVersion, GoogleDriveError.apiError(statusCode: 412, _, _)):
			return CloudProviderError.itemAlreadyExists
		default:
			return convertStandardError(error)
		}
	}

	static func convertStandardError(_ error: Error) -> Error {
		switch error {
		case _ where isCancellationError(error):
			return CancellationError()
		case GoogleDriveError.apiError(statusCode: 403, reason: "storageQuotaExceeded", _):
			return CloudProviderError.quotaInsufficient
		case let GoogleDriveError.apiError(statusCode: 403, reason, _) where GoogleDriveError.isRetryable(statusCode: 403, reason: reason):
			// The requests were retried until no attempt was left, and a rate limit is no login failure.
			return error
		case GoogleDriveError.apiError(statusCode: 401, _, _), GoogleDriveError.apiError(statusCode: 403, reason: "insufficientPermissions", _):
			// Google's 403 for a token without the needed scope is the only 403 that signing in again fixes. Its other 403 reasons concern an item, an action, a policy or a limit.
			return CloudProviderError.unauthorized
		case GoogleDriveError.apiError(statusCode: 404, _, _):
			return CloudProviderError.itemNotFound
		case GoogleDriveError.apiError(statusCode: 507, _, _):
			// This has never been verified and Google Drive API documentation is sparse.
			return CloudProviderError.quotaInsufficient
		default:
			return error
		}
	}
}
