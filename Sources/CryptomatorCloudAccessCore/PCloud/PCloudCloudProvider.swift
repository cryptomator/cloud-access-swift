//
//  PCloudCloudProvider.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 16.02.22.
//  Copyright © 2022 Skymatic GmbH. All rights reserved.
//

import Foundation

public final class PCloudCloudProvider: CloudProvider {
	private typealias Preflight = IdentifierAddressedPreflight<PCloudItem>

	/// The API error codes that the provider maps to a `CloudProviderError`.
	private enum APIErrorCode {
		static let componentOfParentDirectoryDoesNotExist = 2002
		static let accessDenied = 2003
		static let folderAlreadyExists = 2004
		static let folderDoesNotExist = 2005
		static let userIsOverQuota = 2008
		static let fileDoesNotExist = 2009
		static let folderHasActiveShares = 2028
	}

	/// The waits before the metadata and the link of a file are requested again because they name different versions. After a replacement, a link served the old version for up to 0.8 s.
	private static let versionMismatchDelays: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2)]

	/// The waits before a read requests an item again that pCloud reports under another name or in another folder than its path has. After a move, pCloud answered from the state before it for up to about 1.1 s.
	private static let outdatedAnswerDelays: [Duration] = [.milliseconds(500), .milliseconds(1500)]

	private let client: PCloudClient
	private let identifierCache: IdentifierCache<PCloudItem>
	let directoryContentCache: DirectoryContentCache
	let temporaryDirectory: TemporaryDirectory

	/**
	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing. pCloud lists a folder in one response, whose items the provider saves on disk and returns page by page.
	 - Throws: An error of the file system or of SQLite if the provider can't create its caches in the temporary folder, e.g., when the disk is full.
	 */
	public convenience init(credential: PCloudCredential, maxPageSize: Int = .max) throws {
		try self.init(client: .foreground(tokenSource: credential.tokenSource), maxPageSize: maxPageSize)
	}

	/**
	 Creates a pCloud provider whose downloads and uploads run on the background URL session of `sessionIdentifier`, and whose other requests, including folder listings, run on foreground URL sessions.

	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing. pCloud lists a folder in one response, whose items the provider saves on disk and returns page by page.
	 - Parameter sessionIdentifier: The identifier of the background URL session. Providers created with the same identifier share one session, which the first of them configures, so use a separate identifier for each account.
	 - Parameter sharedContainerIdentifier: The container into which the background URL session downloads files, which an app extension must share with its app, or `nil` in the app.
	 - Throws: An error of the file system or of SQLite if the provider can't create its caches in the temporary folder, e.g., when the disk is full.
	 */
	public static func withBackgroundSession(credential: PCloudCredential, maxPageSize: Int = .max, sessionIdentifier: String, sharedContainerIdentifier: String?) throws -> PCloudCloudProvider {
		return try PCloudCloudProvider(client: .background(tokenSource: credential.tokenSource, sessionIdentifier: sessionIdentifier, sharedContainerIdentifier: sharedContainerIdentifier), maxPageSize: maxPageSize)
	}

	convenience init(client: PCloudClient, maxPageSize: Int = .max) throws {
		let temporaryDirectory = try TemporaryDirectory()
		try self.init(client: client, temporaryDirectory: temporaryDirectory, directoryContentCache: DirectoryContentDBCache(in: temporaryDirectory, maxPageSize: maxPageSize))
	}

	init(client: PCloudClient, temporaryDirectory: TemporaryDirectory, directoryContentCache: DirectoryContentCache) throws {
		self.client = client
		self.identifierCache = try IdentifierCache<PCloudItem>()
		self.temporaryDirectory = temporaryDirectory
		self.directoryContentCache = directoryContentCache
	}

	@concurrent
	public func fetchItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		return try await read(at: cloudPath, fetchItemMetadata(for:))
	}

	@concurrent
	public func fetchItemList(forFolderAt cloudPath: CloudPath, withPageToken pageToken: String?) async throws -> CloudItemList {
		try Task.checkCancellation()
		try cloudPath.checkResolvable()
		if let pageToken {
			return try directoryContentCache.getPage(for: cloudPath, pageToken: pageToken)
		}
		return try await read(at: cloudPath, fetchItemList(for:))
	}

	@concurrent
	public func downloadFile(from cloudPath: CloudPath, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		let phases = Progress.phases(of: progress, 999)
		let metadata = try await read(at: cloudPath) { read in
			try await downloadFile(for: read, to: localURL, progress: phases[0], onTaskCreation: onTaskCreation)
		}
		phases.completeTransfer()
		return metadata
	}

	/**
	 With `.replaceVersion`, pCloud checks the version when it stores the file. If the file is another version, pCloud stores the upload beside it as a conflicted copy, which the provider then deletes. The copy remains if its deletion fails, if the response of the upload is lost, or if another client moved, renamed or edited it before the provider could delete it.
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
		try await deleteFile(for: item)
	}

	@concurrent
	public func deleteFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let item = try await preflight.resolveSource(at: cloudPath, type: .folder, operation: "deleteFolder")
		try await deleteFolder(for: item)
	}

	@concurrent
	public func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let move = try await preflight.prepareMove(from: sourceCloudPath, to: targetCloudPath, type: .file, operation: "moveFile")
		try await moveFile(move, to: targetCloudPath)
	}

	@concurrent
	public func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let move = try await preflight.prepareMove(from: sourceCloudPath, to: targetCloudPath, type: .folder, operation: "moveFolder")
		try await moveFolder(move, to: targetCloudPath)
	}

	// MARK: - Operations

	private func fetchItemMetadata(for read: Preflight.Read) async throws -> CloudItemMetadata {
		let item = read.item
		if item.effectiveItemType == .file {
			return try await fetchFileMetadata(for: read)
		} else if item.effectiveItemType == .folder {
			return try await fetchFolderMetadata(for: read)
		} else {
			let error = CloudProviderError.itemTypeMismatch
			CloudAccessDDLogDebug("PCloudCloudProvider: fetchItemMetadata(for: \(item.identifier)) failed with error: \(error)")
			throw error
		}
	}

	private func fetchFileMetadata(for read: Preflight.Read) async throws -> CloudItemMetadata {
		let item = read.item
		assert(item.effectiveItemType == .file)
		return try await perform("fetchFileMetadata(for: \(item.identifier))", mapping: [APIErrorCode.fileDoesNotExist: .itemNotFound]) {
			let metadata = try await client.stat(fileID: item.identifier)
			CloudAccessDDLogDebug("PCloudCloudProvider: fetchFileMetadata(for: \(item.identifier)) received metadata: \(metadata)")
			try Self.checkIsAtPath(metadata, of: read)
			return try convertToCloudItemMetadata(metadata, at: item.cloudPath)
		}
	}

	private func fetchFolderMetadata(for read: Preflight.Read) async throws -> CloudItemMetadata {
		let item = read.item
		assert(item.effectiveItemType == .folder)
		return try await perform("fetchFolderMetadata(for: \(item.identifier))", mapping: [APIErrorCode.folderDoesNotExist: .itemNotFound]) {
			let metadata = try await withListing(of: item) { listing in listing.folder }
			CloudAccessDDLogDebug("PCloudCloudProvider: fetchFolderMetadata(for: \(item.identifier)) received metadata: \(metadata)")
			try Self.checkIsAtPath(metadata, of: read)
			return try convertToCloudItemMetadata(metadata, at: item.cloudPath)
		}
	}

	private func fetchItemList(for read: Preflight.Read) async throws -> CloudItemList {
		let item = read.item
		return try await perform("fetchItemList(for: \(item.identifier))", mapping: [APIErrorCode.folderDoesNotExist: .itemNotFound]) {
			guard item.effectiveItemType == .folder else {
				throw CloudProviderError.itemTypeMismatch
			}
			let itemList = try await withListing(of: item) { listing in
				try Self.checkIsAtPath(listing.folder, of: read)
				return try await directoryContentCache.publishSnapshot(of: item.cloudPath) { writer in
					try fillSnapshot(with: writer, from: listing, of: item, changeMark: read.changeMark)
				}
			}
			CloudAccessDDLogDebug("PCloudCloudProvider: fetchItemList(for: \(item.identifier)) received first page of \(itemList.items.count) items")
			return itemList
		}
	}

	private func downloadFile(for read: Preflight.Read, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		let item = read.item
		CloudAccessDDLogDebug("PCloudCloudProvider: downloadFile(for: \(item.identifier), to: \(localURL)) called")
		guard item.effectiveItemType == .file else {
			let error = CloudProviderError.itemTypeMismatch
			CloudAccessDDLogDebug("PCloudCloudProvider: downloadFile(for: \(item.identifier), to: \(localURL)) failed with error: \(error)")
			throw error
		}
		let (remoteMetadata, fileLink) = try await fetchFileMetadataAndLink(for: read)
		let metadata = try await DownloadOperation.download(to: localURL, transfer: { stagedFile in
			try await downloadFileLink(fileLink, of: item, to: stagedFile, progress: progress, onTaskCreation: onTaskCreation)
			return remoteMetadata
		})
		CloudAccessDDLogDebug("PCloudCloudProvider: downloadFile(for: \(item.identifier), to: \(localURL)) finished")
		return metadata
	}

	/**
	 Returns the metadata of the file and a link to its content.

	 Shortly after a replacement, pCloud can report the new version and still link to the old one. If the file is replaced between the two requests, the link is the newer one instead. Both are therefore requested again after each of the `versionMismatchDelays` until their hashes match. If the hashes still differ after the last one, the metadata has neither a date nor a version, because the content can be older than the version that the cloud reports. If either hash is missing, the metadata and the link are returned unchecked.

	 - Throws: `ItemLeftPathError` if any of the metadata requests reports the file under another name or in another folder.
	 */
	private func fetchFileMetadataAndLink(for read: Preflight.Read) async throws -> (metadata: CloudItemMetadata, link: PCloudFileLink) {
		let item = read.item
		var delays = Self.versionMismatchDelays[...]
		while true {
			let metadata = try await fetchFileMetadata(for: read)
			try Task.checkCancellation()
			let fileLink = try await getFileLink(for: item)
			try Task.checkCancellation()
			guard let version = metadata.version, let linkedHash = fileLink.hash, version != CloudItemVersion(String(linkedHash)) else {
				return (metadata, fileLink)
			}
			guard let delay = delays.popFirst() else {
				CloudAccessDDLogDebug("PCloudCloudProvider: fetchFileMetadataAndLink(for: \(item.identifier)) leaves out date and version, because the link still serves another version")
				return (CloudItemMetadata(name: metadata.name, cloudPath: metadata.cloudPath, itemType: .file, lastModifiedDate: nil, size: metadata.size), fileLink)
			}
			try await client.sleep(delay)
		}
	}

	private func getFileLink(for item: PCloudItem) async throws -> PCloudFileLink {
		assert(item.effectiveItemType == .file)
		return try await perform("getFileLink(for: \(item.identifier))", mapping: [APIErrorCode.fileDoesNotExist: .itemNotFound]) {
			let fileLink = try await client.getFileLink(fileID: item.identifier)
			// The file link grants access to the file's content, so it isn't logged.
			CloudAccessDDLogDebug("PCloudCloudProvider: getFileLink(for: \(item.identifier)) received file link")
			return fileLink
		}
	}

	private func downloadFileLink(_ fileLink: PCloudFileLink, of item: PCloudItem, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws {
		try await perform("downloadFileLink(of: \(item.identifier), to: \(localURL))", mapping: [:], describe: PCloudError.descriptionWithoutMessage(of:)) {
			try await client.download(fileLink, to: localURL, progress: progress, onTaskCreation: onTaskCreation)
			CloudAccessDDLogDebug("PCloudCloudProvider: downloadFileLink(of: \(item.identifier), to: \(localURL)) finished")
		}
	}

	private func uploadFile(_ upload: Preflight.Upload, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		let parentItem = upload.parent
		let localURL = upload.file.url
		let hash = try Self.requiredHash(of: mode)
		return try await perform("uploadFile(for: \(parentItem.identifier), from: \(localURL), to: \(cloudPath.path))", mapping: [APIErrorCode.folderDoesNotExist: .parentFolderDoesNotExist, APIErrorCode.userIsOverQuota: .quotaInsufficient]) {
			let uploadedFile = try await client.upload(fromFile: localURL, parentID: parentItem.identifier, name: cloudPath.lastPathComponent, ifHash: hash, progress: progress, onTaskCreation: onTaskCreation)
			CloudAccessDDLogDebug("PCloudCloudProvider: uploadFile(for: \(parentItem.identifier), from: \(localURL), to: \(cloudPath.path)) received file: \(uploadedFile)")
			if hash != nil, let existingItem = upload.existing, let copyID = uploadedFile.conflictedCopyID(insteadOf: existingItem.identifier) {
				await deleteConflictedCopy(copyID, storedAs: uploadedFile.metadata)
				throw CloudProviderError.itemAlreadyExists
			}
			let metadata = uploadedFile.metadata
			let item = try PCloudItem(cloudPath: cloudPath, metadata: metadata)
			try identifierCache.commitMutation(item, ifStillBelow: parentItem, unchangedSince: upload.changeMark)
			return try convertToCloudItemMetadata(metadata, at: cloudPath).replacingVersion(with: nil)
		}
	}

	/**
	 Returns the hash that the replaced file must still have, or `nil` if the mode names no version.

	 - Throws: `CloudProviderError.itemAlreadyExists` if the version is no hash, which no file of pCloud can have.
	 */
	private static func requiredHash(of mode: CloudUploadMode) throws -> UInt64? {
		guard let version = mode.expectedVersion else {
			return nil
		}
		guard let hash = UInt64(version.value) else {
			throw CloudProviderError.itemAlreadyExists
		}
		return hash
	}

	/**
	 Deletes the copy that pCloud stored for a refused upload. A failure is only logged, so that the upload reports its refusal.

	 A suspended process can get here long after the upload. Another client can have moved, renamed or edited the copy until then, e.g., Cryptomator Desktop, which gives a conflicted file a name of its own. Such a copy stays, and so does one that can't be compared. Both requests are sent only once, so that they don't delay the refusal.
	 */
	private func deleteConflictedCopy(_ copyID: UInt64, storedAs metadata: PCloudMetadata) async {
		try? await perform("deleteConflictedCopy(\(copyID))", mapping: [:]) {
			try await withoutCancellation {
				guard metadata.hash != nil, try await self.client.stat(fileID: copyID, isRepeatable: false) == metadata else {
					CloudAccessDDLogDebug("PCloudCloudProvider: deleteConflictedCopy(\(copyID)) keeps the copy, because it has changed")
					return
				}
				try await self.client.deleteFile(copyID)
				CloudAccessDDLogDebug("PCloudCloudProvider: deleteConflictedCopy(\(copyID)) finished")
			}
		}
	}

	private func createFolder(_ creation: Preflight.CreateFolder, with name: String) async throws {
		let parentItem = creation.parent
		try await perform("createFolder(for: \(parentItem.identifier), with: \(name))", mapping: [APIErrorCode.componentOfParentDirectoryDoesNotExist: .parentFolderDoesNotExist, APIErrorCode.folderAlreadyExists: .itemAlreadyExists, APIErrorCode.userIsOverQuota: .quotaInsufficient]) {
			let metadata = try await withoutCancellation {
				try await self.client.createFolder(name: name, parentID: parentItem.identifier)
			}
			CloudAccessDDLogDebug("PCloudCloudProvider: createFolder(for: \(parentItem.identifier), with: \(name)) received metadata: \(metadata)")
			let cloudPath = parentItem.cloudPath.appendingPathComponent(name)
			let item = try PCloudItem(cloudPath: cloudPath, metadata: metadata)
			try identifierCache.commitMutation(item, ifStillBelow: parentItem, unchangedSince: creation.changeMark)
		}
	}

	private func deleteFile(for item: PCloudItem) async throws {
		try await perform("deleteFile(for: \(item.identifier))", mapping: [APIErrorCode.fileDoesNotExist: .itemNotFound, APIErrorCode.accessDenied: .deletionIncomplete]) {
			try await preflight.commitDelete(item) {
				try await withoutCancellation {
					try await self.client.deleteFile(item.identifier)
				}
				CloudAccessDDLogDebug("PCloudCloudProvider: deleteFile(for: \(item.identifier)) finished")
			}
		}
	}

	/// A refused delete throws `deletionIncomplete`, because pCloud doesn't document whether a refused recursive delete removed part of the folder.
	private func deleteFolder(for item: PCloudItem) async throws {
		try await perform("deleteFolder(for: \(item.identifier))", mapping: [APIErrorCode.folderDoesNotExist: .itemNotFound, APIErrorCode.accessDenied: .deletionIncomplete, APIErrorCode.folderHasActiveShares: .deletionIncomplete]) {
			try await preflight.commitDelete(item) {
				try await withoutCancellation {
					try await self.client.deleteFolderRecursive(item.identifier)
				}
				CloudAccessDDLogDebug("PCloudCloudProvider: deleteFolder(for: \(item.identifier)) finished")
			}
		}
	}

	private func moveFile(_ move: Preflight.Move, to targetCloudPath: CloudPath) async throws {
		let sourceItem = move.source
		let targetParentItem = move.targetParent
		try await perform("moveFile(from: \(sourceItem.identifier), toParent: \(targetParentItem.identifier), targetCloudPath: \(targetCloudPath.path))", mapping: [APIErrorCode.folderDoesNotExist: .parentFolderDoesNotExist, APIErrorCode.fileDoesNotExist: .itemNotFound, APIErrorCode.userIsOverQuota: .quotaInsufficient]) {
			try await preflight.commitMove(move, to: targetCloudPath) {
				// `renamefile` replaces a file at the target and has no parameter to refuse, whereas `renamefolder` refuses with 2004. A file that another client creates at the target after the preflight's target lookup is therefore replaced.
				let metadata = try await withoutCancellation {
					try await self.client.renameFile(sourceItem.identifier, toParent: targetParentItem.identifier, name: targetCloudPath.lastPathComponent)
				}
				CloudAccessDDLogDebug("PCloudCloudProvider: moveFile(from: \(sourceItem.identifier), toParent: \(targetParentItem.identifier), targetCloudPath: \(targetCloudPath.path)) received metadata: \(metadata)")
				return try PCloudItem(cloudPath: targetCloudPath, metadata: metadata)
			}
		}
	}

	private func moveFolder(_ move: Preflight.Move, to targetCloudPath: CloudPath) async throws {
		let sourceItem = move.source
		let targetParentItem = move.targetParent
		try await perform("moveFolder(from: \(sourceItem.identifier), toParent: \(targetParentItem.identifier), targetCloudPath: \(targetCloudPath.path))", mapping: [APIErrorCode.folderAlreadyExists: .itemAlreadyExists, APIErrorCode.folderDoesNotExist: .itemNotFound, APIErrorCode.userIsOverQuota: .quotaInsufficient]) {
			try await preflight.commitMove(move, to: targetCloudPath) {
				let metadata = try await withoutCancellation {
					try await self.client.renameFolder(sourceItem.identifier, toParent: targetParentItem.identifier, name: targetCloudPath.lastPathComponent)
				}
				CloudAccessDDLogDebug("PCloudCloudProvider: moveFolder(from: \(sourceItem.identifier), toParent: \(targetParentItem.identifier), targetCloudPath: \(targetCloudPath.path)) received metadata: \(metadata)")
				return try PCloudItem(cloudPath: targetCloudPath, metadata: metadata)
			}
		}
	}

	// MARK: - Resolve Path

	private var preflight: Preflight {
		return Preflight(cache: identifierCache, providerName: "PCloudCloudProvider", lookUp: getPCloudItem(for:withParentItem:))
	}

	/// Resolves the path and runs a read's request on its item. The request passes pCloud's answer to `checkIsAtPath(_:of:)` before it publishes anything, because a mismatch runs it again.
	private func read<Result>(at cloudPath: CloudPath, _ request: (Preflight.Read) async throws -> Result) async throws -> Result {
		return try await preflight.read(at: cloudPath, rereadDelays: Self.outdatedAnswerDelays, sleep: client.sleep, request)
	}

	private static func checkIsAtPath(_ metadata: PCloudMetadata, of read: Preflight.Read) throws {
		try read.checkIsAtPath(name: metadata.name, parentIdentifier: metadata.parentFolderID)
	}

	/// Returns the child of the name in the folder, preferring a folder as `child(named:in:)` does, or `nil` if the folder holds none. If its listing has no such child, a file that the cache holds there still counts if pCloud confirms it. A missing folder throws `CloudProviderError.itemNotFound`.
	private func getPCloudItem(for name: String, withParentItem parentItem: PCloudItem) async throws -> PCloudItem? {
		return try await perform("getPCloudItem(for: \(name), withParentItem: \(parentItem.identifier))", mapping: [APIErrorCode.folderDoesNotExist: .itemNotFound]) {
			guard let content = try await child(named: name, in: parentItem) else {
				return try await confirmCachedFile(named: name, in: parentItem)
			}
			CloudAccessDDLogDebug("PCloudCloudProvider: getPCloudItem(for: \(name), withParentItem: \(parentItem.identifier)) received metadata: \(content)")
			return try PCloudItem(cloudPath: parentItem.cloudPath.appendingPathComponent(name), metadata: content)
		}
	}

	/// Returns the file that the cache holds under the name in the folder if pCloud confirms by its identifier that it is still there. A listing can leave out a file for about a second after its upload. Returns `nil` if the cache holds no file there, or if pCloud reports it as deleted, renamed or moved. Any other error is thrown, because the name may then be taken.
	private func confirmCachedFile(named name: String, in parentItem: PCloudItem) async throws -> PCloudItem? {
		let cloudPath = parentItem.cloudPath.appendingPathComponent(name)
		guard let cachedItem = identifierCache.get(cloudPath), cachedItem.itemType == .file else {
			return nil
		}
		try Task.checkCancellation()
		let metadata: PCloudMetadata
		do {
			metadata = try await perform("confirmCachedFile(\(cachedItem.identifier), in: \(parentItem.identifier))", mapping: [APIErrorCode.fileDoesNotExist: .itemNotFound]) {
				try await client.stat(fileID: cachedItem.identifier)
			}
		} catch CloudProviderError.itemNotFound {
			return nil
		}
		guard metadata.name == name, metadata.parentFolderID == parentItem.identifier else {
			return nil
		}
		CloudAccessDDLogDebug("PCloudCloudProvider: confirmCachedFile(\(cachedItem.identifier), in: \(parentItem.identifier)) received metadata: \(metadata)")
		return try PCloudItem(cloudPath: cloudPath, metadata: metadata)
	}

	// MARK: - Helpers

	/// Downloads the folder's listing to a temporary file, which `body` reads and which is deleted afterwards.
	private func withListing<T>(of folderItem: PCloudItem, _ body: (PCloudFolderListing) async throws -> T) async throws -> T {
		let listingURL = ProcessTemporaryDirectory.makeFileURL(in: temporaryDirectory.url)
		defer {
			try? FileManager.default.removeItem(at: listingURL)
		}
		let listing = try await client.listFolder(folderItem.identifier, to: listingURL)
		try Task.checkCancellation()
		return try await body(listing)
	}

	/**
	 Passes the children of a listing, in order, to `body` until it returns false. A child after that isn't decoded.

	 - Throws: `PCloudError.unexpectedContent` if the listing has no `contents`.
	 */
	private func forEachChild(of listing: PCloudFolderListing, _ body: (PCloudMetadata) throws -> Bool) throws {
		guard listing.hasContents else {
			throw PCloudError.unexpectedContent
		}
		try PCloudListingReader.forEachChild(inFileAt: listing.fileURL) { element in
			try body(PCloudJSON.child(in: element))
		}
	}

	/// Returns the child of the given name, preferring a folder, because pCloud allows a file and a folder of the same name in one folder. A child after a folder of that name isn't decoded.
	private func child(named name: String, in folderItem: PCloudItem) async throws -> PCloudMetadata? {
		return try await withListing(of: folderItem) { listing in
			var match: PCloudMetadata?
			try forEachChild(of: listing) { child in
				guard child.name == name else {
					return true
				}
				match = child
				return !child.isFolder
			}
			return match
		}
	}

	/**
	 Appends the children of the listing to the snapshot and caches the items that the cache accepts (see `IdentifierCache.addOrUpdate(_:ifStillBelow:unchangedSince:)`), stopping at the next child once the task is cancelled. The items before that child, or before one that fails the fill, are cached, except those of a group that can't be saved.

	 A name that a file and a folder share caches the folder, as `child(named:in:)` resolves it. Once a file overwrites a cached folder, the listing's folders are cached again, because that folder may be listed before the file. The overwrite drops the items cached below that folder, so they are looked up again. This happens even if the fill fails or is cancelled, and the fill's error is thrown afterwards. A cached folder that the listing no longer holds stays overwritten by the file.
	 */
	private func fillSnapshot(with writer: DirectoryContentWriter, from listing: PCloudFolderListing, of folderItem: PCloudItem, changeMark: ChangeMark) throws {
		let folderPath = writer.folderEnumerationPath
		// With groups as large as the snapshot's, each item is cached before the snapshot saves its element. A test that acts between two elements relies on that.
		var itemWriter = PCloudItemWriter(cache: identifierCache, folderItem: folderItem, changeMark: changeMark, maxItemsPerSave: directoryContentCache.maxElementsPerSave)
		do {
			try forEachChild(of: listing) { child in
				try Task.checkCancellation()
				guard child.name.isSinglePathComponent else {
					CloudAccessDDLogDebug("PCloudCloudProvider: skipping item \(child.name) in \(folderPath.path), because its name is no single path component")
					return true
				}
				let childPath = folderPath.appendingPathComponent(child.name)
				try itemWriter.append(PCloudItem(cloudPath: childPath, metadata: child))
				try writer.append(convertToCloudItemMetadata(child, at: childPath))
				return true
			}
			try itemWriter.saveUnsavedItems()
		} catch {
			try? itemWriter.saveUnsavedItems()
			if itemWriter.overwroteCachedFolder {
				try? cacheFolders(of: listing, in: folderItem, changeMark: changeMark)
			}
			throw error
		}
		if itemWriter.overwroteCachedFolder {
			try cacheFolders(of: listing, in: folderItem, changeMark: changeMark)
		}
	}

	private func cacheFolders(of listing: PCloudFolderListing, in folderItem: PCloudItem, changeMark: ChangeMark) throws {
		try forEachChild(of: listing) { child in
			if child.isFolder, child.name.isSinglePathComponent {
				try identifierCache.addOrUpdate(PCloudItem(cloudPath: folderItem.cloudPath.appendingPathComponent(child.name), metadata: child), ifStillBelow: folderItem, unchangedSince: changeMark)
			}
			return true
		}
	}

	/// Logs the request and maps the API error codes that `mapping` lists. Any other error passes through unchanged.
	private func perform<T>(_ operation: String, mapping: [Int: CloudProviderError], describe: (Error) -> String = { "\($0)" }, _ body: () async throws -> T) async throws -> T {
		try await performLogged(operation, by: "PCloudCloudProvider", convert: { PCloudCloudProvider.convertAPIError($0, mapping: mapping) }, describe: describe, body)
	}

	private static func convertAPIError(_ error: Error, mapping: [Int: CloudProviderError]) -> Error {
		guard case let PCloudError.apiError(code, _) = error, let mappedError = mapping[code] else {
			return error
		}
		return mappedError
	}

	private func convertToCloudItemMetadata(_ metadata: PCloudMetadata, at cloudPath: CloudPath) throws -> CloudItemMetadata {
		let lastModifiedDate = Date(timeIntervalSince1970: TimeInterval(metadata.modified))
		if metadata.isFolder {
			return CloudItemMetadata(name: metadata.name, cloudPath: cloudPath, itemType: .folder, lastModifiedDate: lastModifiedDate, size: nil)
		}
		guard let size = metadata.size else {
			throw PCloudError.unexpectedContent
		}
		return CloudItemMetadata(name: metadata.name, cloudPath: cloudPath, itemType: .file, lastModifiedDate: lastModifiedDate, size: Int(truncatingIfNeeded: size), version: metadata.hash.map { CloudItemVersion(String($0)) })
	}
}

/// Caches the listed children of a folder in groups, because each save costs a transaction and a check of the folder and of all folders above it.
private struct PCloudItemWriter {
	private let cache: IdentifierCache<PCloudItem>
	private let folderItem: PCloudItem
	private let changeMark: ChangeMark
	private let maxItemsPerSave: Int
	private var unsavedItems = [PCloudItem]()
	/// Whether a saved file took the row of a folder of its name.
	private(set) var overwroteCachedFolder = false

	init(cache: IdentifierCache<PCloudItem>, folderItem: PCloudItem, changeMark: ChangeMark, maxItemsPerSave: Int) {
		self.cache = cache
		self.folderItem = folderItem
		self.changeMark = changeMark
		self.maxItemsPerSave = maxItemsPerSave
	}

	/// Saves the item once its group is complete. The caller saves an incomplete last group.
	mutating func append(_ item: PCloudItem) throws {
		unsavedItems.append(item)
		if unsavedItems.count >= maxItemsPerSave {
			try saveUnsavedItems()
		}
	}

	/// Drops the items also if saving them fails. Their paths then keep the rows that they had.
	mutating func saveUnsavedItems() throws {
		guard !unsavedItems.isEmpty else {
			return
		}
		defer {
			unsavedItems.removeAll(keepingCapacity: true)
		}
		let outcomes = try cache.addOrUpdate(unsavedItems, ifStillBelow: folderItem, unchangedSince: changeMark)
		for (item, outcome) in zip(unsavedItems, outcomes) {
			if item.itemType == .file, outcome.replacedItem?.itemType == .folder {
				overwroteCachedFolder = true
			}
		}
	}
}
