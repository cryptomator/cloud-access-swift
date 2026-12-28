//
//  S3CloudProvider.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 30.05.22.
//  Copyright © 2022 Skymatic GmbH. All rights reserved.
//

import Foundation

public final class S3CloudProvider: CloudProvider, CommitPointMoving {
	/// What the start of a folder's recursive listing shows. S3 has no folders, so an upload compares it before and after its transfer to notice that the folder was deleted in between.
	private struct FolderTrace {
		/// Whether the folder has a marker object. It sorts first, so the start of the listing shows it.
		let hasMarker: Bool
		/// Whether the folder holds a key other than its marker and the uploaded one. A further page counts as one.
		let hasOtherKey: Bool
		/// Whether the listing shows any key of the folder, the uploaded one included.
		let showsKey: Bool
		/// The ETag of the object at the uploaded key, or `nil` if the listing doesn't show the key or names no ETag.
		let uploadedETag: String?

		init(_ listing: S3ListObjectsResult, prefix: String, uploadedKey: String) {
			let keys = listing.contents.map(\.key)
			self.hasMarker = keys.contains { $0.utf8.elementsEqual(prefix.utf8) }
			self.hasOtherKey = listing.nextContinuationToken != nil || keys.contains { !$0.utf8.elementsEqual(prefix.utf8) && !$0.utf8.elementsEqual(uploadedKey.utf8) }
			self.showsKey = !keys.isEmpty
			self.uploadedETag = listing.contents.first { $0.key.utf8.elementsEqual(uploadedKey.utf8) }?.eTag
		}
	}

	private let client: S3Client
	private let copyUtility: S3CopyTaskUtility
	private let maxPageSize: Int
	/// The file size above which an upload is a multipart upload. It defaults to the largest part, so that every file up to that size is uploaded in a single task, which can run on while an app extension is suspended.
	private let multipartUploadThreshold: Int
	private let minPartSize: Int
	private let maxPartCount: Int
	fileprivate static let delimiter = "/"
	private static let fileContentType = "application/octet-stream"
	private static let folderContentType = "application/x-directory"
	private static let s3MaxPageSize = 1000

	init(client: S3Client, maxPageSize: Int, multipartUploadThreshold: Int = S3Client.maxPartSize, minPartSize: Int = 32 * 1024 * 1024, maxPartCount: Int = S3Client.maxPartCount) {
		self.client = client
		self.copyUtility = S3CopyTaskUtility(client: client)
		self.maxPageSize = min(max(1, maxPageSize), S3CloudProvider.s3MaxPageSize)
		self.multipartUploadThreshold = multipartUploadThreshold
		self.minPartSize = minPartSize
		self.maxPartCount = maxPartCount
	}

	/**
	 Creates an S3 provider whose downloads and uploads run on the background URL session of `sessionIdentifier`, and whose other requests run on a foreground URL session.

	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing, capped at 1000. A folder's marker object counts toward the page size, so the page that holds it has one item fewer.
	 - Parameter sessionIdentifier: The identifier of the background URL session. Providers created with the same identifier share one session, which the first of them configures, so use a separate identifier for each account.
	 - Parameter sharedContainerIdentifier: The container into which the background URL session downloads files, which an app extension must share with its app, or `nil` in the app.
	 - Throws: `URLError(.badURL)` if the credential's URL isn't an absolute HTTP or HTTPS URL with a host.
	 */
	public static func withBackgroundSession(credential: S3Credential, maxPageSize: Int = .max, sessionIdentifier: String, sharedContainerIdentifier: String?) throws -> S3CloudProvider {
		return try S3CloudProvider(client: .background(credential: credential, sessionIdentifier: sessionIdentifier, sharedContainerIdentifier: sharedContainerIdentifier), maxPageSize: maxPageSize)
	}

	/**
	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing, capped at 1000. A folder's marker object counts toward the page size, so the page that holds it has one item fewer.
	 - Throws: `URLError(.badURL)` if the credential's URL isn't an absolute HTTP or HTTPS URL with a host.
	 */
	public convenience init(credential: S3Credential, maxPageSize: Int = .max) throws {
		try self.init(client: .foreground(credential: credential), maxPageSize: maxPageSize)
	}

	@concurrent
	public func fetchItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		return try await getItemMetadata(at: cloudPath)
	}

	private func getItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		return try await getItem(at: cloudPath).metadata
	}

	/**
	 Returns the metadata of the item and, for a file, the ETag of its object if the server named one.

	 Lists the item's key as prefix (without trailing slash) instead of sending a `HEAD` request, because some providers don't respond to that with an access denied error. Only if the server doesn't support this listing for an item below the root, `getItemWithoutListingKey(at:)` sends one.

	 A sibling such as `a/b 2/` or `a/b.txt` sorts before the folder `a/b/`, so when the first page holds only a sibling, the folder's own prefix is listed as well.
	 */
	private func getItem(at cloudPath: CloudPath) async throws -> (metadata: CloudItemMetadata, eTag: String?) {
		return try await perform("fetchItemMetadata(at: \(cloudPath.path))") {
			try cloudPath.checkResolvable()
			let key = getKey(for: cloudPath)
			let output: S3ListObjectsResult
			do {
				output = try await listObjects(withPrefix: key, recursive: false, pageToken: nil, maxKeys: 1)
			} catch let error as S3Error where error.isNotImplemented && cloudPath != .root {
				return try await getItemWithoutListingKey(at: cloudPath)
			}
			CloudAccessDDLogDebug("S3CloudProvider: fetchItemMetadata(at: \(cloudPath.path)) received output: \(output)")
			if let item = CloudItemList(listObjects: output, reportsVersions: client.endpoint.supportsConditionalWrites).items.first(where: { $0.cloudPath == cloudPath }) {
				let eTag = output.contents.first { $0.key.utf8.elementsEqual(key.utf8) }?.eTag
				return (item, eTag)
			}
			guard cloudPath != .root, output.nextContinuationToken != nil else {
				throw CloudProviderError.itemNotFound
			}
			return try await (getFolderMetadata(at: cloudPath), nil)
		}
	}

	/**
	 Looks the item up with a `HEAD` request for its key and, if there is no such object, a listing of the folder's prefix.

	 Storj refuses to list a key as prefix if neither an object nor a folder is there. It does so in projects with self-managed encryption created after November 2025, and in older ones if the parent folder holds too many items. The refusal alone isn't taken for a missing item: if it ever came for an existing file, an upload could replace that file unnoticed.
	 */
	private func getItemWithoutListingKey(at cloudPath: CloudPath) async throws -> (metadata: CloudItemMetadata, eTag: String?) {
		try Task.checkCancellation()
		guard let object = try await client.headObject(key: getKey(for: cloudPath)) else {
			return try await (getFolderMetadata(at: cloudPath), nil)
		}
		let version = client.endpoint.supportsConditionalWrites ? object.eTag.map(CloudItemVersion.init) : nil
		return (CloudItemMetadata(name: cloudPath.lastPathComponent, cloudPath: cloudPath, itemType: .file, lastModifiedDate: object.lastModified, size: object.size, version: version), object.eTag)
	}

	private func getFolderMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		guard try await folderExists(at: cloudPath) else {
			throw CloudProviderError.itemNotFound
		}
		return CloudItemMetadata(name: cloudPath.lastPathComponent, cloudPath: cloudPath, itemType: .folder, lastModifiedDate: nil, size: nil)
	}

	@concurrent
	public func fetchItemList(forFolderAt cloudPath: CloudPath, withPageToken pageToken: String?) async throws -> CloudItemList {
		try Task.checkCancellation()
		return try await perform("fetchItemList(forFolderAt: \(cloudPath.path), withPageToken: \(pageToken ?? "nil"))") {
			try cloudPath.checkResolvable()
			let prefix = getPrefix(for: cloudPath)
			let output: S3ListObjectsResult
			do {
				// A folder's marker counts toward `max-keys`, so the first page of a folder that has one holds one item fewer. Asking for one more key would let every other page exceed `maxPageSize`.
				output = try await listObjects(withPrefix: prefix, recursive: false, pageToken: pageToken, maxKeys: maxPageSize)
			} catch {
				throw await checkContinuationTokenForInvalidity(continuationToken: pageToken, folderPath: cloudPath, error: error)
			}
			CloudAccessDDLogDebug("S3CloudProvider: fetchItemList(forFolderAt: \(cloudPath.path), withPageToken: \(pageToken ?? "nil")) received output: \(output)")
			let itemList = CloudItemList(listObjects: output, listedPrefix: prefix, reportsVersions: client.endpoint.supportsConditionalWrites)
			// Any listed key, also one that the item list leaves out, proves that the folder exists, although the page may hold no item. Without one, the folder may also be missing or a file.
			let hasKeyWithPrefix = !output.contents.isEmpty || !output.commonPrefixes.isEmpty
			if !hasKeyWithPrefix, cloudPath != .root {
				try await assertFolderExists(at: cloudPath)
			}
			return itemList
		}
	}

	@concurrent
	public func downloadFile(from cloudPath: CloudPath, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		return try await perform("downloadFile(from: \(cloudPath.path), to: \(localURL))") {
			let key = getKey(for: cloudPath)
			let phases = Progress.phases(of: progress, 999)
			let (remoteMetadata, listedETag) = try await getItem(at: cloudPath)
			guard remoteMetadata.itemType == .file else {
				throw CloudProviderError.itemTypeMismatch
			}
			try Task.checkCancellation()
			let metadata = try await DownloadOperation.download(to: localURL, transfer: { stagedFile in
				do {
					try await client.download(key: key, listedETag: listedETag, to: stagedFile, progress: phases[0], onTaskCreation: onTaskCreation)
				} catch let error as S3Error where error.isObjectGone {
					throw CloudProviderError.itemNotFound
				}
				return remoteMetadata
			})
			CloudAccessDDLogDebug("S3CloudProvider: downloadFile(from: \(cloudPath.path), to: \(localURL)) finished")
			phases.completeTransfer()
			return metadata
		}
	}

	/**
	 A file of more than 4768 MiB is uploaded as a multipart upload, whose part tasks aren't passed to `onTaskCreation`.

	 With `.replaceVersion`, S3 checks the version when it stores the file, for a multipart upload once all parts are sent. This works on the ordinary endpoints of AWS (`s3.amazonaws.com` and `s3.<region>.amazonaws.com`, also with `dualstack` and in China with `.com.cn`), Cloudflare R2, Scaleway and OVHcloud (`s3.<region>.io.cloud.ovh.net`). On any other host, e.g., a FIPS or accelerate endpoint of AWS, files have no version, and the upload throws `itemAlreadyExists` without sending a request.

	 With any other mode and below the root, the parent folder is listed before and after the transfer, because S3 accepts a file in a folder that is deleted in between. If the folder is gone afterwards, the upload throws `CloudProviderError.parentFolderDoesNotExist`. If the check after the transfer fails, the upload throws its error and leaves the file.

	 If the folder had a marker object, as the folders that `createFolder` creates have, the upload then tries to delete the uploaded file. It leaves the file if another client replaced it meanwhile. It also leaves the file next to other files, because it can have replaced one that another client created there.

	 A folder without a marker object counts as gone once its other files are gone. The upload then throws the same error but leaves its file, because another client may have deleted just the other files. If the uploaded file replaces the only file of such a folder, the deletion goes unnoticed.
	 */
	@concurrent
	public func uploadFile(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		return try await perform("uploadFile(from: \(localURL), to: \(cloudPath.path), mode: \(mode))") {
			let localFile = try LocalUploadFile(localURL)
			try cloudPath.checkAsTarget()
			let fileSize = Int(localFile.size)
			let partSize = try multipartUploadPartSize(forFileSize: fileSize)
			let key = getKey(for: cloudPath)
			let phases = Progress.phases(of: progress, 999)
			let expectedETag = mode.expectedVersion?.value
			let folderTrace = try await checkUploadTarget(at: cloudPath, mode: mode)
			try Task.checkCancellation()
			CloudAccessDDLogDebug("S3CloudProvider: uploadFile(from: \(localURL), to: \(cloudPath.path), mode: \(mode)) precondition done, uploading file…")
			let eTag: String?
			do {
				eTag = if let partSize {
					try await uploadLargeFile(from: localFile, key: key, partSize: partSize, ifMatch: expectedETag, progress: phases[0])
				} else {
					try await client.upload(key: key, fromFile: localFile.url, contentType: S3CloudProvider.fileContentType, ifMatch: expectedETag, progress: phases[0], onTaskCreation: onTaskCreation)
				}
			} catch let error as S3Error where expectedETag != nil && error.isRefusedCondition {
				throw CloudProviderError.itemAlreadyExists
			}
			CloudAccessDDLogDebug("S3CloudProvider: uploadFile(from: \(localURL), to: \(cloudPath.path), mode: \(mode)) finished, fetching metadata…")
			// The upload committed with its PUT or its completion, so its folder is checked and the metadata is fetched even if the task is cancelled meanwhile.
			let metadata = try await withoutCancellation {
				if let folderTrace {
					try await self.checkFolder(ofUploadedFileAt: cloudPath, eTag: eTag, since: folderTrace)
				}
				return try await self.getItemMetadata(at: cloudPath)
			}
			phases.completeTransfer()
			return metadata.replacingVersion(with: nil)
		}
	}

	@concurrent
	public func createFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await perform("createFolder(at: \(cloudPath.path))") {
			try cloudPath.checkAsTarget()
			if try await checkForItemExistence(at: cloudPath) {
				throw CloudProviderError.itemAlreadyExists
			}
			try await assertParentFolderExists(for: cloudPath)
			try Task.checkCancellation()
			// S3 has no folders, so a folder is a 0-byte object whose key is the folder path with a trailing slash.
			let key = getKey(for: cloudPath) + S3CloudProvider.delimiter
			try await withoutCancellation {
				try await self.client.putEmptyObject(key: key, contentType: S3CloudProvider.folderContentType)
			}
			CloudAccessDDLogDebug("S3CloudProvider: createFolder(at: \(cloudPath.path)) finished")
		}
	}

	@concurrent
	public func deleteFile(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await perform("deleteFile(at: \(cloudPath.path))") {
			try cloudPath.checkAsSource()
			_ = try await requireFile(at: cloudPath)
			try Task.checkCancellation()
			let key = getKey(for: cloudPath)
			try await withoutCancellation {
				if try await self.isDeletionRefused(self.client.deleteObject(key: key)) {
					throw CloudProviderError.deletionIncomplete
				}
			}
			CloudAccessDDLogDebug("S3CloudProvider: deleteFile(at: \(cloudPath.path)) finished")
		}
	}

	/// Stays cancellable between the pages of the folder, because a partly deleted folder can be deleted again.
	@concurrent
	public func deleteFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await perform("deleteFolder(at: \(cloudPath.path))") {
			try cloudPath.checkAsSource()
			let firstPage = try await requireFolder(at: cloudPath)
			try await deleteFolderAfterCheck(at: cloudPath, firstPage: firstPage)
			CloudAccessDDLogDebug("S3CloudProvider: deleteFolder(at: \(cloudPath.path)) finished")
		}
	}

	/// Checks the target's parent, then the source, then the target, so that a missing source throws `parentFolderDoesNotExist` into a missing parent and `itemNotFound` onto an existing target.
	@concurrent
	public func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try await moveFile(from: sourceCloudPath, to: targetCloudPath, beforeFirstChange: {})
	}

	/// Refuses a target below the source without a request, then checks the target's parent, the source and the target, so that a missing source throws `parentFolderDoesNotExist` into a missing parent and `itemNotFound` onto an existing target.
	@concurrent
	public func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try await moveFolder(from: sourceCloudPath, to: targetCloudPath, beforeFirstChange: {})
	}

	@concurrent
	func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, beforeFirstChange: @escaping MoveCommitHook) async throws {
		try Task.checkCancellation()
		try await perform("moveFile(from: \(sourceCloudPath.path), to: \(targetCloudPath.path))") {
			try sourceCloudPath.checkAsSource()
			try targetCloudPath.checkAsTarget()
			try await assertParentFolderExists(for: targetCloudPath)
			let metadata = try await requireFile(at: sourceCloudPath)
			try await assertItemDoesNotExist(at: targetCloudPath)
			let itemSize = metadata.size ?? 0
			let sourceKey = getKey(for: sourceCloudPath)
			let targetKey = getKey(for: targetCloudPath)
			let copyRequest = S3CopyRequest(sourceKey: sourceKey, targetKey: targetKey, itemSize: itemSize)
			try Task.checkCancellation()
			try await beforeFirstChange()
			try await withoutCancellation {
				try await self.copyUtility.copy(copyRequest)
				if try await self.isDeletionRefused(self.client.deleteObject(key: sourceKey)) {
					throw CloudProviderError.moveCompletedWithSourceRemaining
				}
			}
			CloudAccessDDLogDebug("S3CloudProvider: moveFile(from: \(sourceCloudPath.path), to: \(targetCloudPath.path)) finished")
		}
	}

	@concurrent
	func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, beforeFirstChange: @escaping MoveCommitHook) async throws {
		try Task.checkCancellation()
		try await perform("moveFolder(from: \(sourceCloudPath.path), to: \(targetCloudPath.path))") {
			try sourceCloudPath.checkAsSource()
			try targetCloudPath.checkAsTarget()
			// Otherwise the move would copy the folder's keys into the prefix it is still listing.
			try targetCloudPath.checkIsOutside(sourceCloudPath)
			try await assertParentFolderExists(for: targetCloudPath)
			let firstPage = try await requireFolder(at: sourceCloudPath)
			try await assertItemDoesNotExist(at: targetCloudPath)
			try Task.checkCancellation()
			try await beforeFirstChange()
			try await withoutCancellation {
				try await self.moveFolderAfterCheck(from: sourceCloudPath, to: targetCloudPath, firstPage: firstPage)
			}
			CloudAccessDDLogDebug("S3CloudProvider: moveFolder(from: \(sourceCloudPath.path), to: \(targetCloudPath.path)) finished")
		}
	}

	/**
	 Moves a folder from `sourceCloudPath` to `targetCloudPath` after various preconditions have already been met.

	 Since S3 does not support move directly, this must be realized via a copy followed by a delete of the source object. For folders, this needs to be done for each individual object with the prefix of `sourceCloudPath`, and only objects that were copied are deleted. An object without a size is copied in a single request, as `moveFile` does.

	 S3 refusing to delete source objects, or a whole `DeleteObjects` request, doesn't stop the move, so that every page is copied.

	 - Parameter firstPage: The page of the recursive listing of the source to start with, which isn't listed again.
	 - Throws: `CloudProviderError.moveCompletedWithSourceRemaining` after copying every page if S3 refused to delete source objects. A failed listing or copy, or a transport failure of a `DeleteObjects` request, is thrown at once.
	 */
	func moveFolderAfterCheck(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, firstPage: S3ListObjectsResult) async throws {
		let sourcePrefix = getPrefix(for: sourceCloudPath)
		let targetPrefix = getPrefix(for: targetCloudPath)
		var hasSourceRemaining = false
		try await forEachRecursivePage(prefix: sourcePrefix, firstPage: firstPage) { objects in
			let copyRequests: [S3CopyRequest] = objects.compactMap {
				guard let name = $0.key.removingUTF8Prefix(sourcePrefix) else {
					return nil
				}
				let targetKey = targetPrefix + name
				return .init(sourceKey: $0.key, targetKey: targetKey, itemSize: $0.size ?? 0)
			}
			try await copyUtility.copy(copyRequests)
			if try await isDeletionRefused(client.deleteObjects(keys: copyRequests.map(\.sourceKey))) {
				hasSourceRemaining = true
			}
		}
		if hasSourceRemaining {
			throw CloudProviderError.moveCompletedWithSourceRemaining
		}
	}

	/**
	 Checks for continuation token invalidity.

	 As not every S3 provider returns the same error message if the continuation token is invalid, we first try to convert the passed error to a `CloudProviderError.pageTokenInvalid`.
	 Rejected credentials and a missing connection say nothing about the continuation token, so `unauthorized` and `noInternetConnection` are returned as they are.
	 For every other error, we check if the folder exists at the passed `folderPath`, which the root always does. If this is the case, we assume that the request failed because of an invalid continuation token.

	 - Returns: The error with which the request for the item list fails.
	 */
	func checkContinuationTokenForInvalidity(continuationToken: String?, folderPath: CloudPath, error: Error) async -> Error {
		let convertedError = convertStandardError(error)
		guard continuationToken != nil, !(convertedError is CancellationError) else {
			return convertedError
		}
		switch convertedError {
		case CloudProviderError.pageTokenInvalid, CloudProviderError.unauthorized, CloudProviderError.noInternetConnection:
			return convertedError
		default:
			break
		}
		if folderPath == .root {
			return CloudProviderError.pageTokenInvalid
		}
		do {
			_ = try await fetchItemMetadata(at: folderPath)
			return CloudProviderError.pageTokenInvalid
		} catch let metadataError {
			return metadataError
		}
	}

	// - MARK: Upload

	/// Checks that the mode allows an upload to the path and, unless it names a version, that the parent folder exists. A version is refused without a request if the host can't check it when it stores the upload. Returns the trace of the parent folder, or `nil` for the root and for a version, after whose upload the folder isn't checked.
	private func checkUploadTarget(at cloudPath: CloudPath, mode: CloudUploadMode) async throws -> FolderTrace? {
		guard mode.expectedVersion == nil || client.endpoint.supportsConditionalWrites else {
			throw CloudProviderError.itemAlreadyExists
		}
		do {
			try await mode.checkTarget(getItemMetadata(at: cloudPath))
		} catch CloudProviderError.itemNotFound {
			try mode.checkTarget(nil)
		}
		guard mode.expectedVersion == nil, cloudPath.deletingLastPathComponent() != .root else {
			return nil
		}
		let folderTrace = try await folderTrace(forUploadTo: cloudPath)
		guard folderTrace.showsKey || folderTrace.hasOtherKey else {
			throw CloudProviderError.parentFolderDoesNotExist
		}
		return folderTrace
	}

	/// Two keys are enough, because the marker sorts first and the uploaded key takes only one place.
	private func folderTrace(forUploadTo cloudPath: CloudPath) async throws -> FolderTrace {
		try Task.checkCancellation()
		let prefix = getPrefix(for: cloudPath.deletingLastPathComponent())
		let listing = try await listObjects(withPrefix: prefix, recursive: true, pageToken: nil, maxKeys: 2)
		return FolderTrace(listing, prefix: prefix, uploadedKey: getKey(for: cloudPath))
	}

	/**
	 Checks after an upload that its folder wasn't deleted since the trace was taken, and otherwise throws `CloudProviderError.parentFolderDoesNotExist`.

	 The uploaded file is deleted only if the folder's marker is gone and one listing shows nothing in the folder but the object with the ETag of the upload. Another ETag means that another client has replaced the file, e.g., while the app was suspended after the transfer. Next to other keys, the file stays in either mode. S3 stores a `.createOnly` upload without a condition, too, so the upload can have replaced the file of another client that created the folder again without a marker.

	 A folder without a marker whose other keys are gone can be healthy. Without the uploaded key it would no longer exist, so every retry would fail. If such a folder held no other key before, no listing could tell whether it was deleted, so it isn't listed.
	 */
	private func checkFolder(ofUploadedFileAt cloudPath: CloudPath, eTag: String?, since earlierTrace: FolderTrace) async throws {
		guard earlierTrace.hasMarker || earlierTrace.hasOtherKey else {
			return
		}
		let trace = try await folderTrace(forUploadTo: cloudPath)
		guard earlierTrace.hasMarker ? !trace.hasMarker : !trace.hasOtherKey else {
			return
		}
		if earlierTrace.hasMarker, !trace.hasOtherKey, let eTag, trace.uploadedETag == eTag {
			await deleteUploadedFile(at: cloudPath)
		} else {
			CloudAccessDDLogDebug("S3CloudProvider: checkFolder(ofUploadedFileAt: \(cloudPath.path)) deletes nothing, because the folder had no marker or holds something else than the unchanged upload")
		}
		throw CloudProviderError.parentFolderDoesNotExist
	}

	/// Deletes the file of an upload whose folder is gone. A failure is only logged, so that the upload reports the missing folder.
	private func deleteUploadedFile(at cloudPath: CloudPath) async {
		try? await perform("deleteUploadedFile(at: \(cloudPath.path))") {
			_ = try await isDeletionRefused(client.deleteObject(key: getKey(for: cloudPath), isSentOnce: true))
		}
	}

	/**
	 Returns the part size of a multipart upload of a file with the given size, or `nil` if the file is uploaded with one request.

	 - Throws: `URLError(.dataLengthExceedsMaximum)` if the file needs parts larger than `S3Client.maxPartSize`.
	 */
	private func multipartUploadPartSize(forFileSize fileSize: Int) throws -> Int? {
		guard fileSize > multipartUploadThreshold else {
			return nil
		}
		let partSize = S3CloudProvider.partSize(forFileSize: fileSize, minPartSize: minPartSize, maxPartCount: maxPartCount)
		guard partSize <= S3Client.maxPartSize else {
			throw URLError(.dataLengthExceedsMaximum)
		}
		return partSize
	}

	/// Returns the part size of a multipart upload of a file with the given size: `minPartSize`, or, if the file needs more than `maxPartCount` parts of that size, the smallest whole number of MiB that fits it into `maxPartCount` parts.
	static func partSize(forFileSize fileSize: Int, minPartSize: Int, maxPartCount: Int) -> Int {
		let mebibyte = 1024 * 1024
		let partSize = (fileSize + maxPartCount - 1) / maxPartCount
		guard partSize > minPartSize else {
			return minPartSize
		}
		return (partSize + mebibyte - 1) / mebibyte * mebibyte
	}

	/// Uploads the file as a multipart upload, one part after the other, each from a temporary file, so that no part is held in memory. The progress counts bytes, so each part's share is its length. Returns the ETag of the object, or `nil` if S3 names none.
	private func uploadLargeFile(from localFile: LocalUploadFile, key: String, partSize: Int, ifMatch eTag: String?, progress: Progress?) async throws -> String? {
		progress?.totalUnitCount = localFile.size
		return try await client.multipartUpload(key: key, contentType: S3CloudProvider.fileContentType, ifMatch: eTag) { uploadID in
			let chunks = try LocalFileChunks(localFile)
			var parts = [S3CompletedPart]()
			var offset: Int64 = 0
			while offset < localFile.size {
				try Task.checkCancellation()
				let part = try chunks.chunk(at: offset, maxLength: Int64(partSize))
				defer {
					try? FileManager.default.removeItem(at: part.url)
				}
				let partNumber = parts.count + 1
				let eTag = try await client.uploadPart(key: key, uploadID: uploadID, partNumber: partNumber, fromFile: part.url, progress: progress?.makeExplicitChild(pendingUnitCount: part.length))
				parts.append((partNumber: partNumber, eTag: eTag))
				offset += part.length
			}
			return parts
		}
	}

	// - MARK: Requests

	/// Leaves out the keys and common prefixes that don't start with the prefix, which only a server that ignores the prefix returns, so that a folder move or deletion never touches a key outside its folder.
	private func listObjects(withPrefix prefix: String, recursive: Bool, pageToken: String?, maxKeys: Int = S3CloudProvider.s3MaxPageSize) async throws -> S3ListObjectsResult {
		let result = try await client.listObjectsV2(prefix: prefix, delimiter: recursive ? nil : S3CloudProvider.delimiter, continuationToken: pageToken, maxKeys: maxKeys)
		let hasPrefix: (String) -> Bool = { key in
			guard key.hasUTF8Prefix(prefix) else {
				CloudAccessDDLogDebug("S3CloudProvider: skipping key \(key), because it doesn't start with the listed prefix \(prefix)")
				return false
			}
			return true
		}
		return S3ListObjectsResult(contents: result.contents.filter { hasPrefix($0.key) }, commonPrefixes: result.commonPrefixes.filter(hasPrefix), nextContinuationToken: result.nextContinuationToken)
	}

	func getKey(for cloudPath: CloudPath) -> String {
		return cloudPath.path.removingUTF8Prefix("/") ?? cloudPath.path
	}

	func getPrefix(for cloudPath: CloudPath) -> String {
		let key = getKey(for: cloudPath)
		if cloudPath == .root {
			return key
		}
		return key + S3CloudProvider.delimiter
	}

	// - MARK: Error Conversion

	/// Logs the operation and converts the errors that it throws.
	private func perform<T>(_ operation: String, _ body: () async throws -> T) async throws -> T {
		try await performLogged(operation, by: "S3CloudProvider", convert: convertStandardError, body)
	}

	func convertStandardError(_ error: Error) -> Error {
		if error is CloudProviderError || error is CancellationError {
			return error
		}
		if isNetworkConnectionError(error) {
			return CloudProviderError.noInternetConnection
		}
		if let s3Error = error as? S3Error {
			return convertS3Error(s3Error)
		}
		let nsError = error as NSError
		if nsError.domain == kCFErrorDomainCFNetwork as String, nsError.code == CFNetworkErrors.cfErrorHTTPParseFailure.rawValue {
			// workaround as some providers (e.g. Scaleway) return sometimes an 303 HTTP Error instead of an access denied
			return CloudProviderError.unauthorized
		}
		return error
	}

	func convertS3Error(_ error: S3Error) -> Error {
		switch error.code {
		case "AccessDenied", "InvalidAccessKeyId", "SignatureDoesNotMatch", "InvalidSignatureException", "AuthFailure", "AccessDeniedException", "AuthMissingFailure", "InvalidClientTokenId", "MissingAuthenticationToken", "ExpiredToken", "InvalidToken", "TokenRefreshRequired", "InvalidTokenId", "InvalidSecurity":
			return CloudProviderError.unauthorized
		case "Unauthorized" where error.statusCode == 401:
			// Cloudflare R2's code for rejected credentials. With a 403, it was reported for a CORS failure.
			return CloudProviderError.unauthorized
		case S3Error.noSuchKeyCode:
			return CloudProviderError.itemNotFound
		case "InvalidArgument" where error.argumentName == "continuation-token":
			return CloudProviderError.pageTokenInvalid
		case "InternalError" where error.reason == "Incorrect padding":
			return CloudProviderError.pageTokenInvalid
		case nil where error.statusCode == 401 || error.statusCode == 403:
			return CloudProviderError.unauthorized
		default:
			return error
		}
	}

	// - MARK: Delete

	/**
	 Recursively deletes a folder at the given path after its existence has already been checked.

	 Since S3 has no folders, this needs to be done for each individual object with the prefix of the given `cloudPath`.

	 S3 refusing to delete objects, or a whole `DeleteObjects` request, doesn't stop the deletion, so that every page is deleted that can be.

	 - Throws: `CloudProviderError.deletionIncomplete` after every page if S3 refused to delete objects. Once S3 refused, any later failure but cancellation throws it as well. An error answer to an earlier attempt of a batch counts as a refusal, so a failure without an answer that ends that batch throws it too.

	 - Parameter firstPage: The page of the recursive listing of the folder to start with, which isn't listed again.
	 */
	func deleteFolderAfterCheck(at cloudPath: CloudPath, firstPage: S3ListObjectsResult) async throws {
		var isIncomplete = false
		do {
			try await forEachRecursivePage(prefix: getPrefix(for: cloudPath), firstPage: firstPage) { objects in
				let outcome = try await client.deleteObjects(keys: objects.map(\.key))
				if case let .unknown(error, answeredBefore: true) = outcome {
					isIncomplete = true
					throw error
				}
				if try isDeletionRefused(outcome) {
					isIncomplete = true
				}
			}
		} catch where isIncomplete && !(error is CancellationError) {
			CloudAccessDDLogDebug("S3CloudProvider: deleteFolder(at: \(cloudPath.path)) failed after S3 refused to delete objects: \(error)")
			throw CloudProviderError.deletionIncomplete
		}
		if isIncomplete {
			throw CloudProviderError.deletionIncomplete
		}
	}

	/**
	 Passes each page of the recursive listing below the prefix to `body`. It checks for cancellation before each listing and each `body`, so a caller past its commit point runs it in `withoutCancellation`.

	 - Parameter firstPage: The page to start with, which isn't listed again.
	 */
	private func forEachRecursivePage(prefix: String, firstPage: S3ListObjectsResult, _ body: ([S3Object]) async throws -> Void) async throws {
		var page = firstPage
		while true {
			try Task.checkCancellation()
			try await body(page.contents)
			guard let nextContinuationToken = page.nextContinuationToken else {
				return
			}
			page = try await recursivePage(prefix: prefix, pageToken: nextContinuationToken)
		}
	}

	/// Lists the recursive pages below the prefix up to the first one that holds objects, or up to the last one. `listObjects` drops keys outside the prefix, so a server that ignores the prefix can return pages without objects before the last.
	private func firstRecursivePageWithObjects(prefix: String) async throws -> S3ListObjectsResult {
		var page = try await recursivePage(prefix: prefix, pageToken: nil)
		while page.contents.isEmpty, let nextContinuationToken = page.nextContinuationToken {
			page = try await recursivePage(prefix: prefix, pageToken: nextContinuationToken)
		}
		return page
	}

	private func recursivePage(prefix: String, pageToken: String?) async throws -> S3ListObjectsResult {
		try Task.checkCancellation()
		return try await listObjects(withPrefix: prefix, recursive: true, pageToken: pageToken)
	}

	/**
	 Returns whether S3 refused the deletion, which it logs.

	 - Throws: The failure of a deletion whose outcome is unknown.
	 */
	private func isDeletionRefused(_ outcome: S3DeletionOutcome) throws -> Bool {
		switch outcome {
		case .deleted:
			return false
		case let .refused(.members(failures)):
			let examples = failures.prefix(10).map { "\($0.key ?? "nil") (\($0.code ?? "nil"))" }.joined(separator: ", ")
			CloudAccessDDLogDebug("S3CloudProvider: S3 refused to delete \(failures.count) objects, e.g., \(examples)")
			return true
		case let .refused(.request(error)):
			CloudAccessDDLogDebug("S3CloudProvider: S3 refused the deletion request: \(error)")
			return true
		case let .unknown(error, _):
			throw error
		}
	}

	// - MARK: Assertions

	/// Returns the metadata of the file at the path, judged by its key, so that a folder of the same name beside it doesn't count. Throws `CloudProviderError.itemTypeMismatch` if only a folder is there.
	private func requireFile(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		// ListObjectsV2 lists keys in ascending UTF-8 order, so an object `a` comes before the folder `a/`.
		let metadata = try await getItemMetadata(at: cloudPath)
		guard metadata.itemType.isTaken(byOperationOn: .file) else {
			throw CloudProviderError.itemTypeMismatch
		}
		return metadata
	}

	/**
	 Returns the first page of the folder's recursive listing that holds objects, which proves that a folder is at the path. The folder is judged by its prefix, so that a file of the same name beside it doesn't count.

	 If the prefix holds nothing but the key's lookup finds a folder, the prefix is listed again instead of throwing `itemNotFound`, because a vault folder delete takes `itemNotFound` for a folder that is gone.

	 - Throws: `CloudProviderError.itemTypeMismatch` if only a file is at the path, and `CloudProviderError.itemNotFound` if nothing is, also once a folder that appeared is gone again.
	 */
	private func requireFolder(at cloudPath: CloudPath) async throws -> S3ListObjectsResult {
		let prefix = getPrefix(for: cloudPath)
		let firstPage = try await firstRecursivePageWithObjects(prefix: prefix)
		if !firstPage.contents.isEmpty {
			return firstPage
		}
		try await assertFolderExists(at: cloudPath)
		let page = try await firstRecursivePageWithObjects(prefix: prefix)
		guard !page.contents.isEmpty else {
			throw CloudProviderError.itemNotFound
		}
		return page
	}

	/// Whether any key starts with the folder's prefix, the folder's marker included.
	private func folderExists(at cloudPath: CloudPath) async throws -> Bool {
		try Task.checkCancellation()
		let output = try await listObjects(withPrefix: getPrefix(for: cloudPath), recursive: false, pageToken: nil, maxKeys: 1)
		return !output.contents.isEmpty || !output.commonPrefixes.isEmpty
	}

	/// Judges the parent folder by its prefix, so that a file of the same name beside it doesn't count.
	func assertParentFolderExists(for cloudPath: CloudPath) async throws {
		CloudAccessDDLogDebug("S3CloudProvider: assertParentFolderExists(for: \(cloudPath.path)) called")
		let parentPath = cloudPath.deletingLastPathComponent()
		if parentPath == .root {
			return
		}
		guard try await folderExists(at: parentPath) else {
			throw CloudProviderError.parentFolderDoesNotExist
		}
	}

	func assertItemDoesNotExist(at cloudPath: CloudPath) async throws {
		CloudAccessDDLogDebug("S3CloudProvider: assertItemDoesNotExist(at: \(cloudPath.path)) called")
		if try await checkForItemExistence(at: cloudPath) {
			throw CloudProviderError.itemAlreadyExists
		}
	}

	func assertFolderExists(at cloudPath: CloudPath) async throws {
		let metadata = try await fetchItemMetadata(at: cloudPath)
		guard metadata.itemType == .folder else {
			throw CloudProviderError.itemTypeMismatch
		}
	}
}

extension CloudItemMetadata {
	/// - Parameter reportsVersion: Whether a file's version is its ETag. Otherwise it is `nil`.
	init(object: S3Object, reportsVersion: Bool) {
		let itemType: CloudItemType = object.key.unicodeScalars.last == "/" ? .folder : .file
		let cloudPath = CloudPath(S3CloudProvider.delimiter + object.key)
		let version = reportsVersion && itemType == .file ? object.eTag.map(CloudItemVersion.init) : nil
		self.init(name: cloudPath.lastPathComponent, cloudPath: cloudPath, itemType: itemType, lastModifiedDate: object.lastModified.flatMap(Date.date(fromISO8601:)), size: object.size, version: version)
	}
}

extension CloudItemList {
	/// Leaves out the keys and common prefixes that no cloud path addresses. For the listing of a prefix, it also leaves out the folder's own marker, which S3 lists with the folder's items. It leaves out those that aren't directly below the prefix, too, which only a server that ignores the delimiter returns.
	init(listObjects: S3ListObjectsResult, listedPrefix: String? = nil, reportsVersions: Bool) {
		let subFolders: [CloudItemMetadata] = listObjects.commonPrefixes.filter { CloudItemList.isAddressable($0, listedPrefix: listedPrefix) }.map { prefix in
			let subFolderCloudPath = CloudPath(S3CloudProvider.delimiter + prefix)
			return CloudItemMetadata(name: subFolderCloudPath.lastPathComponent, cloudPath: subFolderCloudPath, itemType: .folder, lastModifiedDate: nil, size: nil)
		}
		var items = listObjects.contents.filter { CloudItemList.isAddressable($0.key, listedPrefix: listedPrefix) }.map { CloudItemMetadata(object: $0, reportsVersion: reportsVersions) }
		items.append(contentsOf: subFolders)
		self.init(items: items, nextPageToken: listObjects.nextContinuationToken)
	}

	/// Whether a cloud path addresses the key: every segment, after dropping one trailing slash, is a single path component. Any other key, e.g., `a//b`, `a/../b` or `/a`, would standardize to a cloud path that names another key. With a listed prefix, the key must also be an item of that listing: directly below the prefix, and not the folder's own marker.
	private static func isAddressable(_ key: String, listedPrefix: String?) -> Bool {
		var segments = key.pathSegments()
		if segments.count > 1, segments.last == "" {
			segments.removeLast()
		}
		guard segments.allSatisfy(\.isSinglePathComponent) else {
			CloudAccessDDLogDebug("S3CloudProvider: skipping key \(key), because one of its segments is no single path component")
			return false
		}
		guard let listedPrefix else {
			return true
		}
		// `listObjects(withPrefix:recursive:pageToken:maxKeys:)` has already logged and left out the keys outside the prefix.
		guard let remainder = key.removingUTF8Prefix(listedPrefix) else {
			return false
		}
		// The remainder is empty for the folder's marker.
		guard !remainder.isEmpty else {
			return false
		}
		// A key directly below the prefix holds a slash at most at its end.
		guard !remainder.unicodeScalars.dropLast().contains("/") else {
			CloudAccessDDLogDebug("S3CloudProvider: skipping key \(key), because it isn't directly below the listed prefix \(listedPrefix)")
			return false
		}
		return true
	}
}
