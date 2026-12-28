//
//  MicrosoftGraphCloudProvider.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 16.04.21.
//  Copyright © 2021 Skymatic GmbH. All rights reserved.
//

import Foundation

public final class MicrosoftGraphCloudProvider: CloudProvider {
	private typealias Preflight = IdentifierAddressedPreflight<MicrosoftGraphItem>

	/// Graph requires each chunk of an upload session but the last to be a multiple of this length.
	static let uploadSessionChunkGranularity = 320 * 1024

	private let client: MicrosoftGraphHTTPClient
	private let driveIdentifier: String?
	private let identifierCache: IdentifierCache<MicrosoftGraphItem>
	private let maxPageSize: Int
	/// The length of an upload session's chunks, a multiple of `uploadSessionChunkGranularity`, and the largest size of a new file that is uploaded with one request instead of an upload session. It defaults to 5 MiB.
	private let uploadSessionChunkLength: Int

	init(client: MicrosoftGraphHTTPClient, driveIdentifier: String? = nil, maxPageSize: Int = .max, uploadSessionChunkLength: Int = 16 * MicrosoftGraphCloudProvider.uploadSessionChunkGranularity) throws {
		self.client = client
		self.driveIdentifier = driveIdentifier
		self.identifierCache = try IdentifierCache<MicrosoftGraphItem>()
		self.maxPageSize = min(max(1, maxPageSize), 1000)
		self.uploadSessionChunkLength = uploadSessionChunkLength
	}

	/**
	 - Parameter driveIdentifier: The drive to access, e.g., a SharePoint document library that `MicrosoftGraphDiscovery` found. With `nil`, the signed-in user's OneDrive.
	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing, capped at 1000.
	 - Throws: An error of the file system or of SQLite if the provider can't create its cache in the temporary folder, e.g., when the disk is full.
	 */
	public convenience init(credential: MicrosoftGraphCredential, driveIdentifier: String? = nil, maxPageSize: Int = .max) throws {
		try self.init(client: .foreground(tokenSource: credential.tokenSource), driveIdentifier: driveIdentifier, maxPageSize: maxPageSize)
	}

	/**
	 Creates a Microsoft Graph provider whose downloads and uploads run on the background URL session of `sessionIdentifier`, and whose other requests run on a foreground URL session.

	 - Parameter driveIdentifier: The drive to access, e.g., a SharePoint document library that `MicrosoftGraphDiscovery` found. With `nil`, the signed-in user's OneDrive.
	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing, capped at 1000.
	 - Parameter sessionIdentifier: The identifier of the background URL session. Providers created with the same identifier share one session, which the first of them configures, so use a separate identifier for each account.
	 - Parameter sharedContainerIdentifier: The container into which the background URL session downloads files, which an app extension must share with its app, or `nil` in the app.
	 - Throws: An error of the file system or of SQLite if the provider can't create its cache in the temporary folder, e.g., when the disk is full.
	 */
	public static func withBackgroundSession(credential: MicrosoftGraphCredential, driveIdentifier: String? = nil, maxPageSize: Int = .max, sessionIdentifier: String, sharedContainerIdentifier: String?) throws -> MicrosoftGraphCloudProvider {
		return try MicrosoftGraphCloudProvider(client: .background(tokenSource: credential.tokenSource, sessionIdentifier: sessionIdentifier, sharedContainerIdentifier: sharedContainerIdentifier), driveIdentifier: driveIdentifier, maxPageSize: maxPageSize)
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
	 A file of more than 5 MiB is uploaded in chunks through an upload session, and their tasks aren't passed to `onTaskCreation`. Any other file is uploaded by a single task. If its name is free, or if it is empty, it goes up in one request, which leaves nothing behind if it breaks off. Otherwise it replaces a file through an upload session with one chunk.

	 If a file of at most 5 MiB starts at a free name that is then taken, an upload with `.replace` doesn't replace the item there. It throws Microsoft Graph's 409 as an error other than a `CloudProviderError`, because the system can send a file twice on its own, so the file there may be a newer version of the uploaded one. A new call of this method replaces it.

	 If Microsoft Graph answered an earlier attempt with a 5xx, that attempt may have taken the free name itself. An upload that needs a free name then throws the error of that 5xx instead of reporting the name as taken, also with `.createOnly`.

	 While an upload session is unfinished, Microsoft Graph keeps an empty file at a name that was free. A failed or cancelled upload tries to cancel its session, which removes that file. The file stays if the cancellation fails too, if the response that names the new session is lost, or if the process ends during the upload. An empty file therefore doesn't count as existing for an upload of more than 5 MiB, which replaces it even with `.createOnly`, unless the empty file changes during the upload.

	 With `.replaceVersion`, Microsoft Graph checks the version when the upload starts, and it ends the upload session when another client saves the file during the transfer. An upload session that expired looks the same, so it is also reported as `CloudProviderError.itemAlreadyExists`. A file that another user shared and that was added to My files has no version, so an upload with `.replaceVersion` doesn't replace it.
	 */
	@concurrent
	public func uploadFile(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		return try await preflight.performUpload(to: cloudPath, mode: mode) {
			try await preflight.correctingFoldersIfMissing(onPathOf: cloudPath) {
				// For `.createOnly`, the preflight only reports the file at the name, because `uploadLargeFile` may replace an empty one. It refuses any other file, and `uploadSmallFile` refuses every file.
				let upload = try await preflight.prepareUpload(from: localURL, to: cloudPath, mode: mode == .createOnly ? .replace : mode)
				let phases = Progress.phases(of: progress, 999)
				let metadata = try await uploadFile(upload, to: cloudPath, mode: mode, progress: phases[0], onTaskCreation: onTaskCreation)
				phases.completeTransfer()
				return metadata
			}
		}
	}

	@concurrent
	public func createFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await preflight.correctingFoldersIfMissing(onPathOf: cloudPath) {
			let creation = try await preflight.prepareCreateFolder(at: cloudPath)
			try await createFolder(creation, with: cloudPath.lastPathComponent)
		}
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

	@concurrent
	public func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await preflight.correctingFoldersIfMissing(onPathOf: targetCloudPath) {
			let move = try await preflight.prepareMove(from: sourceCloudPath, to: targetCloudPath, type: .file, operation: "moveFile")
			try await moveItem(move, to: targetCloudPath)
		}
	}

	@concurrent
	public func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await preflight.correctingFoldersIfMissing(onPathOf: targetCloudPath) {
			let move = try await preflight.prepareMove(from: sourceCloudPath, to: targetCloudPath, type: .folder, operation: "moveFolder")
			try await moveItem(move, to: targetCloudPath)
		}
	}

	// MARK: - Operations

	private func fetchItemMetadata(for read: Preflight.Read) async throws -> CloudItemMetadata {
		let driveItem = try await perform { try await client.item(at: address(of: read.item)) }
		try Self.checkIsAtPath(driveItem, of: read)
		return try convertToCloudItemMetadata(driveItem, for: read.item)
	}

	private func fetchItemList(for item: MicrosoftGraphItem, pageToken: String?, changeMark: ChangeMark) async throws -> CloudItemList {
		guard item.effectiveItemType == .folder else {
			throw CloudProviderError.itemTypeMismatch
		}
		if let pageToken {
			return try await fetchItemList(for: item, withPageToken: pageToken, changeMark: changeMark)
		}
		let collection = try await perform { try await client.children(of: address(of: item), pageSize: maxPageSize) }
		return try cacheItemList(collection, in: item, changeMark: changeMark)
	}

	/// Accepts only a page token on a Graph host, because its request carries the access token.
	private func fetchItemList(for item: MicrosoftGraphItem, withPageToken pageToken: String, changeMark: ChangeMark) async throws -> CloudItemList {
		guard let url = HTTPClientSupport.httpsURL(pageToken, onDomain: MicrosoftGraphAPI.host) else {
			throw CloudProviderError.pageTokenInvalid
		}
		let collection: MicrosoftGraphAPI.Collection<MicrosoftGraphAPI.DriveItem>
		do {
			collection = try await perform { try await client.children(nextLink: url) }
		} catch MicrosoftGraphError.unexpectedHTTPStatusCode(code: 400) {
			throw CloudProviderError.pageTokenInvalid
		}
		return try cacheItemList(collection, in: item, changeMark: changeMark)
	}

	private func cacheItemList(_ collection: MicrosoftGraphAPI.Collection<MicrosoftGraphAPI.DriveItem>, in folderItem: MicrosoftGraphItem, changeMark: ChangeMark) throws -> CloudItemList {
		let cloudPath = folderItem.cloudPath
		var items = [CloudItemMetadata]()
		for driveItem in collection.value {
			guard let name = driveItem.name else {
				throw MicrosoftGraphError.missingItemName
			}
			guard name.isSinglePathComponent else {
				CloudAccessDDLogDebug("MicrosoftGraphCloudProvider: skipping item \(name) in \(cloudPath.path), because its name is no single path component")
				continue
			}
			let child = MicrosoftGraphItem(cloudPath: cloudPath.appendingPathComponent(name), driveItem: driveItem)
			try identifierCache.addOrUpdate(child, ifStillBelow: folderItem, unchangedSince: changeMark)
			try items.append(convertToCloudItemMetadata(driveItem, for: child, isAlias: child.isRemoteItem))
		}
		return CloudItemList(items: items, nextPageToken: collection.nextLink)
	}

	/// Whether the item, or the folder that holds it, is a remote item, in which case the request reaches the remote item's target or an item inside it.
	private func isReachedThroughRemoteItem(_ read: Preflight.Read) -> Bool {
		return read.item.isRemoteItem || read.parent?.isRemoteItem == true
	}

	private func downloadFile(for read: Preflight.Read, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		guard read.item.effectiveItemType == .file else {
			throw CloudProviderError.itemTypeMismatch
		}
		let itemAddress = address(of: read.item)
		let driveItem = try await perform { try await client.itemWithDownloadURL(at: itemAddress) }
		try Self.checkIsAtPath(driveItem, of: read)
		let remoteMetadata = try convertToCloudItemMetadata(driveItem, for: read.item, isAlias: isReachedThroughRemoteItem(read))
		try Task.checkCancellation()
		return try await DownloadOperation.download(to: localURL, transfer: { stagedFile in
			if let downloadURL = MicrosoftGraphAPI.preAuthenticatedURL(driveItem.downloadURL) {
				try await download(from: downloadURL, fallingBackTo: itemAddress, to: stagedFile, progress: progress, onTaskCreation: onTaskCreation)
			} else {
				try await perform { try await client.downloadContent(of: itemAddress, to: stagedFile, progress: progress, onTaskCreation: onTaskCreation) }
			}
			return remoteMetadata
		})
	}

	/// Downloads from the pre-authenticated download URL without the access token. If the content host answers with a status outside 2xx, e.g., because the URL expired, it downloads once more through Graph with the access token. A 2xx that doesn't complete the file throws instead, because its body already occupies the staging file.
	private func download(from downloadURL: URL, fallingBackTo itemAddress: MicrosoftGraphAPI.ItemAddress, to stagingURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws {
		let response = try await perform { try await client.download(fromDownloadURL: downloadURL, to: stagingURL, progress: progress, onTaskCreation: onTaskCreation) }
		guard !(200 ... 299).contains(response.statusCode) else {
			return
		}
		CloudAccessDDLogDebug("MicrosoftGraphCloudProvider: the download URL answered \(response.statusCode), downloading the content through Graph")
		try Task.checkCancellation()
		// The fallback's task adds a unit, so that its progress doesn't push the total past complete.
		progress?.totalUnitCount += 1
		try await perform { try await client.downloadContent(of: itemAddress, to: stagingURL, progress: progress, onTaskCreation: nil) }
	}

	private func uploadFile(_ upload: Preflight.Upload, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		if mode.expectedVersion != nil, upload.existing?.isRemoteItem == true {
			// A remote item has no version, so the caller's version is that of another file.
			throw CloudProviderError.itemAlreadyExists
		}
		let name = cloudPath.lastPathComponent
		let driveItem: MicrosoftGraphAPI.DriveItem
		do {
			driveItem = if upload.file.size <= uploadSessionChunkLength {
				try await uploadSmallFile(upload, named: name, mode: mode, progress: progress, onTaskCreation: onTaskCreation)
			} else {
				try await uploadLargeFile(upload, named: name, mode: mode, progress: progress)
			}
		} catch {
			throw Self.convertTransferError(error, mode: mode)
		}
		let item = MicrosoftGraphItem(cloudPath: cloudPath, driveItem: driveItem)
		try identifierCache.commitMutation(item, ifStillBelow: upload.parent, unchangedSince: upload.changeMark)
		return try convertToCloudItemMetadata(driveItem, for: item).replacingVersion(with: nil)
	}

	/// Uploads a file that fits in one chunk. Only an empty one replaces a file with one request, because an upload session's `Content-Range` can't express it. Any other edit goes through a session, because without a condition, a repeated request could overwrite a version that another client saved after the first attempt.
	private func uploadSmallFile(_ upload: Preflight.Upload, named name: String, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> MicrosoftGraphAPI.DriveItem {
		guard upload.existing != nil else {
			do {
				return try await uploadWholeFile(upload, named: name, condition: .free, progress: progress, onTaskCreation: onTaskCreation)
			} catch CloudProviderError.itemAlreadyExists where mode == .replace {
				// The system may have sent the file twice, so the file at the name can be a newer version of this upload's own file.
				throw MicrosoftGraphError.unexpectedHTTPStatusCode(code: 409)
			}
		}
		let condition: MicrosoftGraphHTTPClient.WriteCondition = switch mode {
		case .createOnly:
			throw CloudProviderError.itemAlreadyExists
		case .replace:
			.none
		case let .replaceVersion(version):
			.unchanged(tag: version.value)
		}
		if upload.file.size == 0 {
			return try await uploadWholeFile(upload, named: name, condition: condition, progress: progress, onTaskCreation: onTaskCreation)
		}
		return try await uploadThroughSession(upload, named: name, condition: condition, progress: progress, onTaskCreation: onTaskCreation)
	}

	private func uploadLargeFile(_ upload: Preflight.Upload, named name: String, mode: CloudUploadMode, progress: Progress?) async throws -> MicrosoftGraphAPI.DriveItem {
		let condition: MicrosoftGraphHTTPClient.WriteCondition = switch mode {
		case .createOnly where upload.existing == nil:
			.free
		case .createOnly:
			try await conditionForReplacingEmptyFile(named: name, in: upload.parent)
		case .replace:
			.none
		case let .replaceVersion(version):
			.unchanged(tag: version.value)
		}
		try Task.checkCancellation()
		return try await uploadThroughSession(upload, named: name, condition: condition, progress: progress, onTaskCreation: nil)
	}

	/// Looks up whether the file at the name is empty, as an unfinished upload session leaves it behind, and returns the condition for replacing it: the file stays unchanged, or the name is free if the file is gone meanwhile. Throws `CloudProviderError.itemAlreadyExists` for any other item and for an empty file without an `eTag`.
	private func conditionForReplacingEmptyFile(named name: String, in parentItem: MicrosoftGraphItem) async throws -> MicrosoftGraphHTTPClient.WriteCondition {
		do {
			let occupant = try await perform { try await client.uploadOccupant(named: name, in: address(of: parentItem)) }
			guard let eTag = occupant.emptyFileTag else {
				throw CloudProviderError.itemAlreadyExists
			}
			return .unchanged(tag: eTag)
		} catch CloudProviderError.itemNotFound {
			return .free
		}
	}

	/// Uploads the whole file with one request. It sends a copy instead of the local file, so that no change of the local file after its check can be sent, also not by a retry.
	private func uploadWholeFile(_ upload: Preflight.Upload, named name: String, condition: MicrosoftGraphHTTPClient.WriteCondition, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> MicrosoftGraphAPI.DriveItem {
		let copy = try LocalFileChunks(upload.file).chunk(at: 0, maxLength: max(1, upload.file.size))
		defer {
			try? FileManager.default.removeItem(at: copy.url)
		}
		return try await perform { try await client.uploadContent(named: name, in: address(of: upload.parent), fromFile: copy.url, condition: condition, progress: progress, onTaskCreation: onTaskCreation) }
	}

	/// Uploads the file through an upload session. Once the session is created, it tries to cancel the session after any failure or cancellation, so that no empty file stays at a name that was free. That includes an unreadable response to the final chunk, although the session has finished then.
	private func uploadThroughSession(_ upload: Preflight.Upload, named name: String, condition: MicrosoftGraphHTTPClient.WriteCondition, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> MicrosoftGraphAPI.DriveItem {
		let uploadURL = try await perform { try await client.createUploadSession(named: name, in: address(of: upload.parent), condition: condition) }
		do {
			return try await uploadFileChunks(from: upload.file, to: uploadURL, progress: progress, onTaskCreation: onTaskCreation)
		} catch {
			await client.cancelUploadSession(uploadURL)
			throw error
		}
	}

	/**
	 Uploads the chunks one by one, each from a temporary file, so that no chunk is held in memory. The progress counts bytes, and each chunk gets a share of its length.

	 - Parameter onTaskCreation: Gets the task of each chunk, so pass it only for a file that fits in one chunk.
	 - Throws: `MicrosoftGraphError.unexpectedHTTPStatusCode` if Graph answers the final chunk with 202, as if it expected more.
	 */
	private func uploadFileChunks(from localFile: LocalUploadFile, to uploadURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> MicrosoftGraphAPI.DriveItem {
		let fileSize = localFile.size
		progress?.totalUnitCount = fileSize
		let chunks = try LocalFileChunks(localFile)
		var offset: Int64 = 0
		while offset < fileSize {
			try Task.checkCancellation()
			let chunk = try chunks.chunk(at: offset, maxLength: Int64(uploadSessionChunkLength))
			defer {
				try? FileManager.default.removeItem(at: chunk.url)
			}
			let chunkProgress = progress?.makeExplicitChild(pendingUnitCount: chunk.length)
			if let driveItem = try await perform({ try await client.uploadChunk(to: uploadURL, fromFile: chunk.url, offset: offset, length: chunk.length, totalLength: fileSize, progress: chunkProgress, onTaskCreation: onTaskCreation) }) {
				return driveItem
			}
			offset += chunk.length
		}
		throw MicrosoftGraphError.unexpectedHTTPStatusCode(code: 202)
	}

	private func createFolder(_ creation: Preflight.CreateFolder, with name: String) async throws {
		let parentItem = creation.parent
		let parentAddress = address(of: parentItem)
		let driveItem = try await perform {
			try await withoutCancellation {
				try await self.client.createFolder(named: name, in: parentAddress)
			}
		}
		let item = MicrosoftGraphItem(cloudPath: parentItem.cloudPath.appendingPathComponent(name), driveItem: driveItem)
		try identifierCache.commitMutation(item, ifStillBelow: parentItem, unchangedSince: creation.changeMark)
	}

	private func deleteItem(for item: MicrosoftGraphItem) async throws {
		let itemAddress = address(of: item)
		try await preflight.commitDelete(item) {
			try await perform {
				try await withoutCancellation {
					try await self.client.delete(itemAddress)
				}
			}
		}
	}

	private func moveItem(_ move: Preflight.Move, to targetCloudPath: CloudPath) async throws {
		let sourceAddress = address(of: move.source)
		let targetParentItem = move.targetParent
		try await preflight.commitMove(move, to: targetCloudPath) {
			let driveItem = try await perform {
				try await withoutCancellation {
					try await self.client.move(sourceAddress, named: targetCloudPath.lastPathComponent, toParentID: targetParentItem.identifier, parentDriveID: targetParentItem.driveIdentifier)
				}
			}
			return MicrosoftGraphItem(cloudPath: targetCloudPath, driveItem: driveItem)
		}
	}

	// MARK: - Execution

	/// Converts the cancellation and connection errors of a client call with `convertStandardError(_:)`.
	private func perform<T>(_ request: () async throws -> T) async throws -> T {
		do {
			return try await request()
		} catch {
			throw Self.convertStandardError(error)
		}
	}

	// MARK: - Resolve Path

	private var preflight: Preflight {
		return Preflight(cache: identifierCache, providerName: "MicrosoftGraphCloudProvider", lookUp: getMicrosoftGraphItem(for:withParentItem:))
	}

	private func resolvePath(forItemAt cloudPath: CloudPath) async throws -> MicrosoftGraphItem {
		return try await preflight.resolve(at: cloudPath)
	}

	/// Returns the item of the name in the folder, or `nil` if Graph finds none. Graph answers 404 for a missing folder too, so a missing folder returns `nil` as well.
	private func getMicrosoftGraphItem(for name: String, withParentItem parentItem: MicrosoftGraphItem) async throws -> MicrosoftGraphItem? {
		do {
			let driveItem = try await perform { try await client.child(named: name, in: address(of: parentItem)) }
			return MicrosoftGraphItem(cloudPath: parentItem.cloudPath.appendingPathComponent(name), driveItem: driveItem)
		} catch CloudProviderError.itemNotFound {
			return nil
		}
	}

	// MARK: - Helpers

	private func address(of item: MicrosoftGraphItem) -> MicrosoftGraphAPI.ItemAddress {
		return MicrosoftGraphAPI.ItemAddress(driveIdentifier: item.driveIdentifier ?? driveIdentifier, itemIdentifier: item.identifier)
	}

	/**
	 Checks that Graph doesn't report the item of a read under another name or in another folder than the read's path has.

	 The root has no name of its own, and a remote item's read returns the name and folder of its target, so neither is checked. An item directly in the root or in a remote folder is compared by name only, because the root's cached identifier isn't the one that Graph reports, and because nobody observed whether both drives spell a remote folder's identifier the same. A missing name or folder is no contradiction.

	 The folder's identifier is compared without regard to case, although `isSameItem(as:)` compares it exactly, because a wrong mismatch would fail the reads of an item that is at its path. The opposite mistake isn't expected, because no two folders whose identifiers differ only in case are known.

	 - Throws: `ItemLeftPathError` if the name or the folder differs.
	 */
	private static func checkIsAtPath(_ driveItem: MicrosoftGraphAPI.DriveItem, of read: Preflight.Read) throws {
		guard let parentItem = read.parent, !read.item.isRemoteItem else {
			return
		}
		if let name = driveItem.name, !isSameName(name, read.item.cloudPath.lastPathComponent) {
			throw ItemLeftPathError()
		}
		guard parentItem.cloudPath != .root, !parentItem.isRemoteItem else {
			return
		}
		if let parentIdentifier = driveItem.parentReference?.id, parentIdentifier.caseInsensitiveCompare(parentItem.identifier) != .orderedSame {
			throw ItemLeftPathError()
		}
	}

	/// Compares names without regard to case and Unicode normalization, because Graph also finds an item by a name that differs in these.
	private static func isSameName(_ name: String, _ otherName: String) -> Bool {
		return caseFolded(name) == caseFolded(otherName)
	}

	/// Decomposes the name and then maps it to lowercase and to uppercase. Both mappings together take case variants such as `ẞ`, `ß` and `SS` for equal, while either one alone misses some. The decomposition comes first, because uppercasing turns a combining iota into a letter, whose place among the other marks must not depend on the normalization or the case.
	private static func caseFolded(_ name: String) -> String {
		return name.decomposedStringWithCanonicalMapping.lowercased().uppercased()
	}

	/// - Parameter item: The item at the path that `driveItem` was requested for. If it is a remote item, the metadata has no version. A listing reads such an item in the user's drive and a lookup in the drive that shares it, and it isn't known whether either `cTag` is the one that Graph compares for an upload to the path.
	private func convertToCloudItemMetadata(_ driveItem: MicrosoftGraphAPI.DriveItem, for item: MicrosoftGraphItem, isAlias: Bool = false) throws -> CloudItemMetadata {
		guard let name = driveItem.name else {
			throw MicrosoftGraphError.missingItemName
		}
		let itemType = driveItem.cloudItemType
		let lastModifiedDate = driveItem.fileSystemInfo?.lastModifiedDate
		let size = Int(driveItem.size ?? 0)
		let version = itemType == .file && !item.isRemoteItem ? driveItem.cTag.map { CloudItemVersion($0) } : nil
		return CloudItemMetadata(name: name, cloudPath: item.cloudPath, itemType: itemType, lastModifiedDate: lastModifiedDate, size: size, version: version, isAlias: isAlias)
	}

	/// Converts an error of an upload's requests. If the upload replaces only a version, a 404 means that the file or its folder is gone, or that Graph ended the upload session because another client saved the file. An expired session can't be told apart from that. All of these are `CloudProviderError.itemAlreadyExists`. Reading the local file for these requests throws neither error.
	private static func convertTransferError(_ error: Error, mode: CloudUploadMode) -> Error {
		switch (mode, error) {
		case (.replaceVersion, CloudProviderError.itemNotFound), (.replaceVersion, MicrosoftGraphError.unexpectedHTTPStatusCode(code: 404)):
			return CloudProviderError.itemAlreadyExists
		default:
			return error
		}
	}

	static func convertStandardError(_ error: Error) -> Error {
		if isCancellationError(error) {
			return CancellationError()
		}
		return convertingNetworkConnectionError(error)
	}
}
