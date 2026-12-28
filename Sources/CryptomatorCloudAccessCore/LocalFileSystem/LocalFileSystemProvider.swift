//
//  LocalFileSystemProvider.swift
//  CryptomatorCloudAccessCore
//
//  Created by Wahid Ali on 27.05.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation
import os

private extension FileManager {
	/**
	 Copies a file to `dstURL`, where it replaces an existing file in one step. The copy is completed under a temporary name first, so that an error, or the end of the process, leaves the existing file as it is.

	 - Parameter checkBeforeReplacing: Runs once the copy is complete, which can take long if `dstURL` is on another volume. If it throws, nothing is replaced.
	 */
	func copyItemWithOverwrite(at srcURL: URL, to dstURL: URL, checkBeforeReplacing: () throws -> Void) throws {
		let copyURL = dstURL.deletingLastPathComponent().appending(component: TemporaryUploadName.make(), directoryHint: .notDirectory)
		do {
			try copyItem(at: srcURL, to: copyURL)
			// The copy of a locked file is locked too, so it could neither be renamed nor deleted.
			try? setAttributes([.immutable: false, .appendOnly: false], ofItemAtPath: copyURL.path(percentEncoded: false))
			try checkBeforeReplacing()
			try renameItem(at: copyURL, replacing: dstURL)
		} catch {
			try? removeItem(at: copyURL)
			throw error
		}
	}

	/// Renames a file and thereby replaces an existing file at `dstURL`, which `moveItem(at:to:)` refuses. A failure changes neither file and throws a `CocoaError`, as `FileManager` does.
	private func renameItem(at srcURL: URL, replacing dstURL: URL) throws {
		let errorCode = srcURL.withUnsafeFileSystemRepresentation { source in
			dstURL.withUnsafeFileSystemRepresentation { destination in
				guard let source, let destination else {
					return EINVAL
				}
				return rename(source, destination) == 0 ? 0 : errno
			}
		}
		guard errorCode != 0 else {
			return
		}
		let code: CocoaError.Code = switch errorCode {
		case ENOENT:
			.fileNoSuchFile
		case EEXIST, EISDIR:
			.fileWriteFileExists
		case ENOSPC, EDQUOT:
			.fileWriteOutOfSpace
		case EACCES, EPERM:
			.fileWriteNoPermission
		default:
			.fileWriteUnknown
		}
		throw CocoaError(code, userInfo: [NSURLErrorKey: dstURL, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errorCode) ?? .EIO)])
	}
}

/**
 Cloud provider for local file system.

 Since the local file system is not actually a cloud, the naming might be confusing. However, iCloud Drive can be accessed via the local file system and this provider contains code to handle offloaded items.

 Cloud paths are absolute and resolve against the root URL, so `CloudPath("/")` names the root URL itself and `CloudPath("/Documents/file.txt")` names `Documents/file.txt` below it. Every operation coordinates its access to the item at its cloud path with `NSFileCoordinator`. A move coordinates only its source.

 If another program moves or renames the item while the operation waits for its access, the operation doesn't follow it, but acts on what is at the cloud path by then. A listing starts over if its folder is moved or replaced while the listing reads it. If either happens three times in a row, the operation changes nothing and throws `POSIXError.EBUSY`. A later call can succeed.
 */
public final class LocalFileSystemProvider: CloudProvider {
	/// A coordinated read that waits for one of its items makes later writers of the others wait too, so the groups stay small. Larger ones are hardly faster.
	static let maxItemsPerCoordination = 50
	/// How long a coordinated read of several items waits before the items are read one by one. A program that writes one of them and then asks to write another one through a second file coordinator would otherwise wait for the read forever, and the read for the program.
	private static let maxWaitForSeveralItems = Duration.seconds(5)
	/// How often an operation asks for access to its item in total, and how often a listing starts in total, if another program moves the item or replaces the folder each time.
	static let maxAttemptsForMovedItem = 3

	private let rootURL: URL
	private let queue = OperationQueue()
	private let shouldStopAccessingRootURL: Bool
	let cache: DirectoryContentCache
	private let securityScopedAccess: (start: @Sendable (URL) -> Bool, stop: @Sendable (URL) -> Void)
	/// Observes that the copy of an upload is complete and about to replace the file at the URL.
	private let willReplaceFile: @Sendable (URL) -> Void
	private let isUbiquitousItem: @Sendable (URL) -> Bool
	private let sleep: @Sendable (Duration) async throws -> Void

	/**
	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing. The first page of a listing reads the whole folder, whose items the provider saves on disk and returns page by page.
	 - Precondition: `rootURL` must be a file URL.
	 - Throws: An error of the file system or of SQLite if the provider can't create its cache in the temporary folder, e.g., when the disk is full.
	 */
	public convenience init(rootURL: URL, maxPageSize: Int = .max) throws {
		try self.init(rootURL: rootURL, maxPageSize: maxPageSize, securityScopedAccess: (start: { $0.startAccessingSecurityScopedResource() }, stop: { $0.stopAccessingSecurityScopedResource() }))
	}

	convenience init(rootURL: URL, maxPageSize: Int = .max, securityScopedAccess: (start: @Sendable (URL) -> Bool, stop: @Sendable (URL) -> Void), willReplaceFile: @escaping @Sendable (URL) -> Void = { _ in }) throws {
		try self.init(rootURL: rootURL, cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: maxPageSize), securityScopedAccess: securityScopedAccess, willReplaceFile: willReplaceFile)
	}

	init(rootURL: URL, cache: DirectoryContentCache, securityScopedAccess: (start: @Sendable (URL) -> Bool, stop: @Sendable (URL) -> Void), willReplaceFile: @escaping @Sendable (URL) -> Void = { _ in }, isUbiquitousItem: @escaping @Sendable (URL) -> Bool = { FileManager.default.isUbiquitousItem(at: $0) }, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
		precondition(rootURL.isFileURL)
		self.rootURL = rootURL
		self.securityScopedAccess = securityScopedAccess
		self.willReplaceFile = willReplaceFile
		self.isUbiquitousItem = isUbiquitousItem
		self.sleep = sleep
		self.shouldStopAccessingRootURL = securityScopedAccess.start(rootURL)
		self.cache = cache
	}

	deinit {
		if shouldStopAccessingRootURL {
			securityScopedAccess.stop(rootURL)
		}
	}

	// MARK: - CloudProvider API

	@concurrent
	public func fetchItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		try cloudPath.checkResolvable()
		let url = try fileURL(for: cloudPath)
		let operation = "fetchItemMetadata(at: \(cloudPath.path))"
		return try await withSecurityScopedAccess(to: url, operation) {
			try await coordinated(.reading(.immediatelyAvailableMetadataOnly), at: url, operation, convert: convertStandardError) { coordinatedURL in
				try self.readItemMetadata(forItemAt: url, coordinatedURL: coordinatedURL, parentCloudPath: cloudPath == .root ? nil : cloudPath.deletingLastPathComponent())
			}
		}
	}

	@concurrent
	public func fetchItemList(forFolderAt cloudPath: CloudPath, withPageToken pageToken: String?) async throws -> CloudItemList {
		try Task.checkCancellation()
		try cloudPath.checkResolvable()
		let url = try fileURL(for: cloudPath)
		if let pageToken {
			return try cache.getPage(for: cloudPath, pageToken: pageToken)
		}
		return try await startingOverIfMoved {
			try await cache.publishSnapshot(of: cloudPath) { writer in
				try await fillCache(writer, url: url)
			}
		}
	}

	private func fillCache(_ writer: DirectoryContentWriter, url: URL) async throws {
		let cloudPath = writer.folderEnumerationPath
		let operation = "fillCache(\(cloudPath.path))"
		try await withSecurityScopedAccess(to: url, operation) {
			let (childNames, folderIdentifier) = try await coordinated(.reading([]), at: url, operation, convert: convertStandardError) { coordinatedURL in
				try self.validateIsFolder(at: coordinatedURL)
				// Read before the names, because a program that doesn't use file coordination can replace the folder while they are read.
				let folderIdentifier = FileIdentifier(ofItemAt: coordinatedURL)
				return try (self.readNames(ofFolderAt: coordinatedURL), folderIdentifier)
			}
			try await fillCacheAfterCheck(writer, url: url, childNames: childNames, folderIdentifier: folderIdentifier)
		}
	}

	private func validateIsFolder(at url: URL) throws {
		let attributes = try url.withoutCachedResourceValues.promisedItemResourceValues(forKeys: [.isDirectoryKey])
		guard attributes.isDirectory ?? false else {
			throw CloudProviderError.itemTypeMismatch
		}
	}

	/**
	 Returns the names of the folder's items. A slash in front marks the name of a hidden item, because no name holds a slash itself. The enumerator reads whether an item is hidden along with its name, which is much faster than reading it for each item later.

	 Reads each item in an autorelease pool of its own, because the enumerator returns autoreleased URLs. Without it, the URLs of the whole folder would stay in memory, which can exceed the memory limit of the File Provider extension.
	 */
	private func readNames(ofFolderAt url: URL) throws -> TemporaryNameFile {
		// The enumerator doesn't descend into subfolders, so it reports only an error of reading this folder. Without the handler, a folder that can't be read would list as empty.
		var enumerationError: Error?
		guard let directoryEnumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isHiddenKey], options: .skipsSubdirectoryDescendants, errorHandler: { _, error in
			enumerationError = error
			return false
		}) else {
			throw CloudProviderError.pageTokenInvalid
		}
		let names = try TemporaryNameFile { append in
			while true {
				let isFinished = try autoreleasepool {
					guard let childURL = directoryEnumerator.nextObject() as? URL else {
						return true
					}
					try append((childURL.isHidden ? "/" : "") + childURL.lastPathComponent)
					return false
				}
				if isFinished {
					return
				}
			}
		}
		if let enumerationError {
			throw enumerationError
		}
		return names
	}

	/// - Parameter folderIdentifier: The identifier of the folder that the names were read from, or `nil` if it is unknown.
	private func fillCacheAfterCheck(_ writer: DirectoryContentWriter, url: URL, childNames: TemporaryNameFile, folderIdentifier: FileIdentifier?) async throws {
		let cloudPath = writer.folderEnumerationPath
		do {
			while let childURLs = try nextChildURLs(from: childNames, in: url) {
				for childItemMetadata in try await getItemMetadata(forChildrenAt: childURLs, ofFolderWith: folderIdentifier, parentCloudPath: cloudPath) {
					try Task.checkCancellation()
					try writer.append(childItemMetadata)
				}
			}
			try Task.checkCancellation()
			try await checkFolder(at: url, isNotReplacedSince: folderIdentifier)
			CloudAccessDDLogDebug("LocalFileSystemProvider: fillCache(\(cloudPath.path)) finished")
		} catch {
			CloudAccessDDLogDebug("LocalFileSystemProvider: fillCache(\(cloudPath.path)) failed with error: \(error)")
			throw error
		}
	}

	/**
	 Checks that no other folder has taken the listed folder's place, because the listing would then leave out the items that only the new folder holds. The iOS app would take them for deleted and drop their downloaded copies.

	 A folder that is gone passes, because the listing found every child or missed it while the folder was still there. A folder whose identity is unknown passes too, because nothing shows that it was replaced.

	 - Throws: `CloudProviderError.itemTypeMismatch` if the item at the URL is no folder, or `ItemMovedError` if it is another folder.
	 */
	private func checkFolder(at url: URL, isNotReplacedSince folderIdentifier: FileIdentifier?) async throws {
		let currentIdentifier: FileIdentifier?
		do {
			currentIdentifier = try await coordinated(.reading(.immediatelyAvailableMetadataOnly), at: url, "checkFolder(at: \(url))", convert: convertStandardError) { coordinatedURL in
				try self.validateIsFolder(at: coordinatedURL)
				return FileIdentifier(ofItemAt: coordinatedURL)
			}
		} catch CloudProviderError.itemNotFound {
			return
		}
		if let folderIdentifier, let currentIdentifier, folderIdentifier != currentIdentifier {
			throw ItemMovedError()
		}
	}

	/// Returns the URLs of the next children that a listing doesn't leave out, at most `maxItemsPerCoordination`, or `nil` after the last one.
	private func nextChildURLs(from childNames: TemporaryNameFile, in url: URL) throws -> [URL]? {
		var childURLs = [URL]()
		while childURLs.count < LocalFileSystemProvider.maxItemsPerCoordination, let childName = try childNames.next() {
			try Task.checkCancellation()
			if let childURL = iCloudCompatibleURL(ofChildNamed: childName, in: url) {
				childURLs.append(childURL)
			}
		}
		return childURLs.isEmpty ? nil : childURLs
	}

	/**
	 Returns `nil` for an item that a listing leaves out: a hidden one, unless it is in iCloud and its name there has no leading dot.

	 Runs in an autorelease pool of its own, because `FileManager.isUbiquitousItem(at:)` leaves several kilobytes of autoreleased memory per call. A listing doesn't suspend between hidden items, so nothing else would release it.

	 - Parameter childName: A name as `readNames(ofFolderAt:)` returns it.
	 */
	private func iCloudCompatibleURL(ofChildNamed childName: String, in url: URL) -> URL? {
		return autoreleasepool {
			let hiddenName = childName.removingUTF8Prefix("/")
			let childURL = url.appending(component: hiddenName ?? childName, directoryHint: .notDirectory)
			guard hiddenName == nil || isUbiquitousItem(childURL) else {
				return nil
			}
			let iCloudCompatibleChildURL = url.appending(component: getItemName(forItemAt: childURL))
			return iCloudCompatibleChildURL.lastPathComponent.hasUTF8Prefix(".") ? nil : iCloudCompatibleChildURL
		}
	}

	@concurrent
	public func downloadFile(from cloudPath: CloudPath, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		try cloudPath.checkResolvable()
		let url = try fileURL(for: cloudPath)
		let operation = "downloadFile(from: \(cloudPath.path) to: \(localURL))"
		return try await withSecurityScopedAccess(to: url, operation) {
			let phases = Progress.phases(of: progress, 999)
			let metadata = try await DownloadOperation.download(to: localURL, transfer: { stagedFile in
				try await coordinated(.reading(.withoutChanges), at: url, operation, convert: convertStandardError) { coordinatedURL in
					guard try self.validateItemType(at: coordinatedURL, with: .file) else {
						throw CloudProviderError.itemTypeMismatch
					}
					// The modification date is read before the content is copied, so that it's never newer than the copy
					let sourceMetadata = try self.readItemMetadata(forItemAt: url, coordinatedURL: coordinatedURL, parentCloudPath: cloudPath.deletingLastPathComponent())
					try FileManager.default.copyItem(at: coordinatedURL, to: stagedFile)
					return sourceMetadata
				}
			})
			CloudAccessDDLogDebug("LocalFileSystemProvider: \(operation) finished")
			phases.completeTransfer()
			return metadata
		}
	}

	/**
	 A replaced file stays complete until the new one takes its place in one step. If the process ends before that, a copy with a hidden temporary name can stay in the folder.

	 With `CloudUploadMode.replaceVersion(_:)`, the file's size and modification date are compared within the coordinated write that replaces it, right before the replacement. The check isn't atomic for a writer that doesn't use file coordination, and it misses a change that keeps both.
	 */
	@concurrent
	public func uploadFile(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		let localFile = try LocalUploadFile(localURL)
		try cloudPath.checkAsTarget()
		let url = try fileURL(for: cloudPath)
		let operation = "uploadFile(from: \(localURL) to: \(cloudPath.path), mode: \(mode))"
		return try await withSecurityScopedAccess(to: url, operation) {
			let phases = Progress.phases(of: progress, 999)
			// The coordinated write runs on an operation queue, where the task's cancellation can't be read.
			let isCancelled = OSAllocatedUnfairLock(initialState: false)
			let metadata = try await withTaskCancellationHandler {
				try await coordinated(.writing(mode == .createOnly ? [] : .forReplacing), at: url, operation, convert: convertCreationError) { coordinatedURL in
					try self.validateAndCopyFile(from: localFile, to: coordinatedURL, mode: mode, isCancelled: { isCancelled.withLock { $0 } })
					CloudAccessDDLogDebug("LocalFileSystemProvider: \(operation) finished, getting metadata…")
					// Another access could find that another program has moved the uploaded file meanwhile.
					return try self.readItemMetadata(forItemAt: url, coordinatedURL: coordinatedURL, parentCloudPath: cloudPath.deletingLastPathComponent())
				}
			} onCancel: {
				isCancelled.withLock { $0 = true }
			}
			phases.completeTransfer()
			return metadata.replacingVersion(with: nil)
		}
	}

	@concurrent
	public func createFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try cloudPath.checkAsTarget()
		let url = try fileURL(for: cloudPath)
		let operation = "createFolder(at: \(cloudPath.path))"
		try await withSecurityScopedAccess(to: url, operation) {
			try await coordinated(.writing([]), at: url, operation, convert: convertCreationError) { coordinatedURL in
				try FileManager.default.createDirectory(at: coordinatedURL, withIntermediateDirectories: false, attributes: nil)
				CloudAccessDDLogDebug("LocalFileSystemProvider: \(operation) finished")
			}
		}
	}

	@concurrent
	public func deleteFile(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await deleteItem(at: cloudPath, type: .file)
	}

	@concurrent
	public func deleteFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await deleteItem(at: cloudPath, type: .folder)
	}

	private func deleteItem(at cloudPath: CloudPath, type: CloudItemType) async throws {
		try cloudPath.checkAsSource()
		let url = try fileURL(for: cloudPath)
		let operation = "deleteItem(at: \(cloudPath.path))"
		try await withSecurityScopedAccess(to: url, operation) {
			try await coordinated(.writing(.forDeleting), at: url, operation, convert: { error in
				switch error {
				case _ where isNotDirectoryError(error), CocoaError.fileNoSuchFile:
					return CloudProviderError.itemNotFound
				default:
					return error
				}
			}, body: { coordinatedURL in
				try self.checkSourceType(at: coordinatedURL, type: type)
				try FileManager.default.removeItem(at: coordinatedURL)
				CloudAccessDDLogDebug("LocalFileSystemProvider: \(operation) finished")
			})
		}
	}

	@concurrent
	public func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await moveItem(from: sourceCloudPath, to: targetCloudPath, type: .file)
	}

	@concurrent
	public func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await moveItem(from: sourceCloudPath, to: targetCloudPath, type: .folder)
	}

	private func moveItem(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, type: CloudItemType) async throws {
		try sourceCloudPath.checkAsSource()
		try targetCloudPath.checkAsTarget()
		let sourceURL = try fileURL(for: sourceCloudPath)
		let targetURL = try fileURL(for: targetCloudPath)
		let operation = "moveItem(from: \(sourceCloudPath.path), to: \(targetCloudPath.path))"
		try await withSecurityScopedAccess(to: sourceURL, operation) {
			try await coordinated(.writing(.forMoving), at: sourceURL, operation, convert: { error in
				switch error {
				case _ where isNotDirectoryError(error), CocoaError.fileNoSuchFile:
					var isDirectory: ObjCBool = false
					let targetParentIsFolder = FileManager.default.fileExists(atPath: targetURL.deletingLastPathComponent().path, isDirectory: &isDirectory) && isDirectory.boolValue
					return targetParentIsFolder ? CloudProviderError.itemNotFound : CloudProviderError.parentFolderDoesNotExist
				case CocoaError.fileWriteFileExists:
					return CloudProviderError.itemAlreadyExists
				case CocoaError.fileWriteOutOfSpace:
					return CloudProviderError.quotaInsufficient
				default:
					return error
				}
			}, body: { coordinatedURL in
				try self.checkSourceType(at: coordinatedURL, type: type)
				try FileManager.default.moveItem(at: coordinatedURL, to: targetURL)
				CloudAccessDDLogDebug("LocalFileSystemProvider: \(operation) finished")
			})
		}
	}

	// MARK: - Internal

	/**
	 Coordinates one access to the item at the URL and runs `body` only if the access is for that location. Otherwise it ends the access and asks again for one at the URL, because `body` must not act on an item that was moved away, and the granted access doesn't protect the old URL.

	 The URL of a coordinated access follows an item that another program moves or renames before the access is granted, if that program reports the move to its file coordinator. Apple documents this in general, but not that it includes the move of a parent folder or that the old URL is unprotected. For a write with `.forReplacing`, Apple even documents the opposite. All three were observed on iOS 27.3 and macOS.
	 */
	private func coordinated<T>(_ access: CoordinatedAccess, at url: URL, _ operation: String, convert: @escaping @Sendable (Error) -> Error, body: @escaping @Sendable (URL) throws -> T) async throws -> T {
		return try await startingOverIfMoved {
			try await coordinated([access.intent(with: url)], operation, convert: convert) { coordinatedURLs in
				guard self.isSameLocation(url, coordinatedURLs[0]) else {
					throw ItemMovedError()
				}
				return try body(coordinatedURLs[0])
			}
		}
	}

	/// - Throws: `POSIXError.EBUSY` if every attempt throws `ItemMovedError`. It is no `CloudProviderError.itemNotFound`, which a caller would take for a deleted item.
	private func startingOverIfMoved<T>(_ attempt: () async throws -> T) async throws -> T {
		for _ in 0 ..< LocalFileSystemProvider.maxAttemptsForMovedItem {
			do {
				return try await attempt()
			} catch is ItemMovedError {
				try Task.checkCancellation()
			}
		}
		throw POSIXError(.EBUSY)
	}

	/**
	 Coordinates one access to several items, whose URLs `body` gets in the order of the intents. Throws an error of the file coordinator itself as it is, and an error that `body` throws as `convert` maps it.

	 Uses a file coordinator per access, because accesses through the same file coordinator never wait for each other.

	 - Parameter maxWait: How long to wait for the access, or `nil` for no limit. After that, the access is cancelled and the call throws `CocoaError.userCancelled`, unless `body` already runs.
	 */
	private func coordinated<T>(_ intents: [NSFileAccessIntent], _ operation: String, maxWait: Duration? = nil, convert: @escaping @Sendable (Error) -> Error, body: @escaping @Sendable ([URL]) throws -> T) async throws -> T {
		return try await withSDKContinuation { (resumer: Resumer<T>) in
			// `cancel()` can be called on any thread.
			nonisolated(unsafe) let coordinator = NSFileCoordinator()
			let timeout = maxWait.map { maxWait in
				Task { @Sendable in
					try await sleep(maxWait)
					coordinator.cancel()
				}
			}
			coordinator.coordinate(with: intents, queue: queue) { error in
				timeout?.cancel()
				if let error {
					CloudAccessDDLogDebug("LocalFileSystemProvider: \(operation) failed coordinated access with error: \(error)")
					resumer.resume(throwing: error)
					return
				}
				do {
					try resumer.resume(returning: body(intents.map(\.url)))
				} catch {
					CloudAccessDDLogDebug("LocalFileSystemProvider: \(operation) failed with error: \(error)")
					resumer.resume(throwing: convert(error))
				}
			}
		}
	}

	/// Throws `CloudProviderError.invalidPath` for a path with a NUL character, which no file name holds. `appending(path:)` drops a NUL at the end of the path, so `/..` followed by one would pass `isResolvable` and still name the root's parent.
	private func fileURL(for cloudPath: CloudPath) throws -> URL {
		guard !cloudPath.path.unicodeScalars.contains("\u{0}") else {
			throw CloudProviderError.invalidPath
		}
		return rootURL.appending(cloudPath: cloudPath)
	}

	private func withSecurityScopedAccess<T>(to url: URL, _ operation: String, _ body: () async throws -> T) async rethrows -> T {
		let shouldStopAccessing = securityScopedAccess.start(url)
		defer {
			if shouldStopAccessing {
				securityScopedAccess.stop(url)
			}
		}
		CloudAccessDDLogDebug("LocalFileSystemProvider: \(operation) called with startAccessingSecurityScopedResource: \(shouldStopAccessing)")
		return try await body()
	}

	private func getItemType(from url: URL) throws -> CloudItemType {
		// `.path` drops a trailing slash, with which `attributesOfItem` would follow a symbolic link.
		let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
		return getItemType(from: attributes[FileAttributeKey.type] as? FileAttributeType)
	}

	private func getItemType(from fileAttributeType: FileAttributeType?) -> CloudItemType {
		switch fileAttributeType {
		case FileAttributeType.typeDirectory:
			return CloudItemType.folder
		case FileAttributeType.typeRegular:
			return CloudItemType.file
		default:
			return CloudItemType.unknown
		}
	}

	private func getItemType(from fileResourceType: URLFileResourceType?) -> CloudItemType {
		switch fileResourceType {
		case URLFileResourceType.directory:
			return CloudItemType.folder
		case URLFileResourceType.regular:
			return CloudItemType.file
		default:
			return CloudItemType.unknown
		}
	}

	private func validateItemType(at url: URL, with itemType: CloudItemType) throws -> Bool {
		return try getItemType(from: url) == itemType
	}

	/**
	 Checks that an operation on items of `type` accepts the item at the URL, which must be the URL of a coordinated delete or move. The item's own type counts, so a symbolic link to a folder is no folder. It is read as a promised item, whose content need not be on disk, e.g., an evicted iCloud file.

	 A missing item, or one below a file, is left to the delete or move, whose error mapping reports it. The check and the delete or move are separate calls, so only file coordination keeps another writer from changing the item in between.

	 - Throws: `CloudProviderError.itemTypeMismatch` if the operation doesn't accept the item, or the error of reading its type for any other reason.
	 */
	private func checkSourceType(at url: URL, type: CloudItemType) throws {
		let resourceType: URLFileResourceType?
		do {
			resourceType = try url.promisedItemResourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType
		} catch CocoaError.fileReadNoSuchFile {
			return
		} catch where isNotDirectoryError(error) {
			return
		}
		let itemType = resourceType == .symbolicLink ? CloudItemType.symlink : getItemType(from: resourceType)
		guard itemType.isTaken(byOperationOn: type) else {
			throw CloudProviderError.itemTypeMismatch
		}
	}

	func getItemName(forItemAt url: URL) -> String {
		CloudAccessDDLogDebug("LocalFileSystemProvider: getItemName(forItemAt: \(url)) called")
		let name = url.lastPathComponent
		// iOS 27.3.1 keeps an offloaded iCloud Drive file under its own name, as a dataless file, which Apple's iOS 16.4 release notes mention too. Whether an earlier version still replaces it by a placeholder is unchecked. Placeholders are therefore decoded, because an app can take a file for deleted if the listing leaves it out.
		// A placeholder is named `.<name>.icloud`, so a dot-named `.foo` becomes `..foo.icloud` and keeps its leading dot. A name that starts with `_` gets a second leading dot, presumably so that the placeholder doesn't start with AppleDouble's `._`. That makes `._foo` share the placeholder of `_foo`. It is read as `_foo`, because the listing leaves out a dot-named item anyway.
		// See: https://github.com/cryptomator/cloud-access-swift/issues/19
		guard var originalName = name.removingUTF8Suffix(".icloud")?.removingUTF8Prefix(".") else {
			return name
		}
		if let underscoredName = originalName.removingUTF8Prefix("."), underscoredName.hasUTF8Prefix("_") {
			originalName = underscoredName
		}
		// A placeholder whose stripped name is empty, `.` or `..` (`..icloud` to `....icloud`) keeps its name, because the stripped name would address the folder or its parent.
		return originalName.isSinglePathComponent ? originalName : name
	}

	/**
	 Returns the metadata of a listed folder's children.

	 A child that another program renamed within the folder is returned under its new name. The item that took the old name is returned too, and so is one that took the place of a child that was moved to another folder. The access that followed the child doesn't protect its old URL, so that URL gets another access.

	 - Parameter folderIdentifier: The identifier of the folder, or `nil` if it is unknown. A child counts as renamed only if it is still in that folder.
	 - Returns: The items, no two with the same name. A child that can't be found is left out only if the folder was still there when it was looked up.
	 - Throws: `ItemMovedError` if the folder may have been gone when a child couldn't be found, or if an item was moved away from the same URL in each access.
	 */
	private func getItemMetadata(forChildrenAt urls: [URL], ofFolderWith folderIdentifier: FileIdentifier?, parentCloudPath: CloudPath) async throws -> [CloudItemMetadata] {
		var items = [CloudItemMetadata]()
		var foundURLs = Set<URL>()
		var remainingURLs = urls
		for _ in 0 ..< LocalFileSystemProvider.maxAttemptsForMovedItem {
			let lookups = try await lookUpChildren(at: remainingURLs, ofFolderWith: folderIdentifier, parentCloudPath: parentCloudPath)
			for lookup in lookups {
				switch lookup.result {
				case let .found(item):
					// A child that was renamed says nothing about its old name, which another item can have.
					if item.name == lookup.url.lastPathComponent {
						foundURLs.insert(lookup.url)
					}
					// A child that was renamed to the name of another one is found through both URLs. The later lookup counts, because another item can have taken the name since.
					if let index = items.firstIndex(where: { $0.name.utf8.elementsEqual(item.name.utf8) }) {
						items[index] = item
					} else {
						items.append(item)
					}
				case .missing(isFolderThere: false) where !lookup.isMoved && !foundURLs.contains(lookup.url):
					throw ItemMovedError()
				case .missing:
					break
				}
			}
			remainingURLs = lookups.filter(\.isMoved).map(\.url)
			guard !remainingURLs.isEmpty else {
				return items
			}
			try Task.checkCancellation()
		}
		throw ItemMovedError()
	}

	/// Looks up several children in one coordinated access, because the coordination of an access takes far longer than reading an item's metadata. Looks them up one by one if that access isn't granted within `maxWaitForSeveralItems`.
	private func lookUpChildren(at urls: [URL], ofFolderWith folderIdentifier: FileIdentifier?, parentCloudPath: CloudPath) async throws -> [ChildLookup] {
		let operation = "lookUpChildren(at: \(urls.count) URLs, parentCloudPath: \(parentCloudPath.path))"
		CloudAccessDDLogDebug("LocalFileSystemProvider: \(operation) called")
		let readingIntents = urls.map { NSFileAccessIntent.readingIntent(with: $0, options: .immediatelyAvailableMetadataOnly) }
		do {
			return try await coordinated(readingIntents, operation, maxWait: urls.count > 1 ? LocalFileSystemProvider.maxWaitForSeveralItems : nil, convert: convertStandardError) { coordinatedURLs in
				try zip(urls, coordinatedURLs).map { url, coordinatedURL in
					let isMoved = !self.isSameLocation(url, coordinatedURL)
					guard !isMoved || self.isItem(at: coordinatedURL, inFolderWith: folderIdentifier) else {
						return ChildLookup(url: url, isMoved: true, result: .missing(isFolderThere: false))
					}
					if let item = try self.findItemMetadata(forItemAt: url, coordinatedURL: coordinatedURL, parentCloudPath: parentCloudPath) {
						return ChildLookup(url: url, isMoved: isMoved, result: .found(item))
					}
					let isFolderThere = self.isItem(at: coordinatedURL, inFolderWith: folderIdentifier)
					// The folder can have been away during the first look and be back since, so only a second look shows that the child is deleted.
					if isFolderThere, let item = try self.findItemMetadata(forItemAt: url, coordinatedURL: coordinatedURL, parentCloudPath: parentCloudPath) {
						return ChildLookup(url: url, isMoved: isMoved, result: .found(item))
					}
					CloudAccessDDLogDebug("LocalFileSystemProvider: \(operation) can't find item \(url), folder is there: \(isFolderThere)")
					return ChildLookup(url: url, isMoved: isMoved, result: .missing(isFolderThere: isFolderThere))
				}
			}
		} catch CocoaError.userCancelled where urls.count > 1 {
			var lookups = [ChildLookup]()
			for url in urls {
				try Task.checkCancellation()
				lookups += try await lookUpChildren(at: [url], ofFolderWith: folderIdentifier, parentCloudPath: parentCloudPath)
			}
			return lookups
		}
	}

	/// Compares the folders of different URLs by their identity, because the coordinated URL can spell the same folder differently, e.g., through a symbolic link. If an identity is unknown then, the item counts as moved, so that no operation acts on an item in another folder.
	private func isSameLocation(_ url: URL, _ coordinatedURL: URL) -> Bool {
		guard coordinatedURL != url else {
			return true
		}
		return coordinatedURL.lastPathComponent == url.lastPathComponent && isItem(at: coordinatedURL, inFolderWith: FileIdentifier(ofItemAt: url.deletingLastPathComponent()))
	}

	private func isItem(at url: URL, inFolderWith folderIdentifier: FileIdentifier?) -> Bool {
		guard let folderIdentifier else {
			return false
		}
		return folderIdentifier == FileIdentifier(ofItemAt: url.deletingLastPathComponent())
	}

	private func findItemMetadata(forItemAt url: URL, coordinatedURL: URL, parentCloudPath: CloudPath?) throws -> CloudItemMetadata? {
		do {
			return try readItemMetadata(forItemAt: url, coordinatedURL: coordinatedURL, parentCloudPath: parentCloudPath)
		} catch where convertStandardError(error) as? CloudProviderError == .itemNotFound {
			return nil
		}
	}

	private func readItemMetadata(forItemAt url: URL, coordinatedURL: URL, parentCloudPath: CloudPath?) throws -> CloudItemMetadata {
		let attributes = try coordinatedURL.withoutCachedResourceValues.promisedItemResourceValues(forKeys: [.nameKey, .fileSizeKey, .contentModificationDateKey, .fileResourceTypeKey])
		CloudAccessDDLogDebug("LocalFileSystemProvider: readItemMetadata(forItemAt: \(url), parentCloudPath: \(parentCloudPath?.path ?? "nil")) read attributes: \(attributes.allValues.reduce(into: [:]) { $0[$1.key.rawValue] = $1.value })")
		let name = attributes.name ?? url.lastPathComponent
		let size = attributes.fileSize
		let lastModifiedDate = attributes.contentModificationDate
		let itemType = getItemType(from: attributes.fileResourceType)
		return CloudItemMetadata(name: name, cloudPath: parentCloudPath?.appendingPathComponent(name) ?? .root, itemType: itemType, lastModifiedDate: lastModifiedDate, size: size, version: version(ofItemWith: attributes))
	}

	/// The size and the modification date of a file, whose bit pattern keeps all of its precision. It is `nil` for anything but a file and if one of them is missing.
	private func version(ofItemWith attributes: URLResourceValues) -> CloudItemVersion? {
		guard getItemType(from: attributes.fileResourceType) == .file, let size = attributes.fileSize, let modificationDate = attributes.contentModificationDate else {
			return nil
		}
		return CloudItemVersion("\(size)-\(modificationDate.timeIntervalSinceReferenceDate.bitPattern)")
	}

	/// Replacing a file commits when the copy takes its place, so a cancellation is noticed until then.
	private func validateAndCopyFile(from sourceFile: LocalUploadFile, to targetURL: URL, mode: CloudUploadMode, isCancelled: () -> Bool) throws {
		func checkCancellation() throws {
			willReplaceFile(targetURL)
			guard !isCancelled() else {
				throw CancellationError()
			}
		}
		switch mode {
		case .createOnly:
			try FileManager.default.copyItem(at: sourceFile.url, to: targetURL)
		case .replace:
			do {
				guard try validateItemType(at: targetURL, with: .file) else {
					throw CloudProviderError.itemAlreadyExists
				}
			} catch CocoaError.fileReadNoSuchFile {
				// no-op
			}
			try FileManager.default.copyItemWithOverwrite(at: sourceFile.url, to: targetURL, checkBeforeReplacing: checkCancellation)
		case let .replaceVersion(version):
			try checkVersion(version, ofFileAt: targetURL)
			try FileManager.default.copyItemWithOverwrite(at: sourceFile.url, to: targetURL, checkBeforeReplacing: {
				try checkCancellation()
				// A writer that doesn't use file coordination can have saved the file while it was copied.
				try self.checkVersion(version, ofFileAt: targetURL)
			})
		}
	}

	private func checkVersion(_ version: CloudItemVersion, ofFileAt url: URL) throws {
		do {
			guard try readItemMetadata(forItemAt: url, coordinatedURL: url, parentCloudPath: nil).version == version else {
				throw CloudProviderError.itemAlreadyExists
			}
		} catch CocoaError.fileReadNoSuchFile {
			throw CloudProviderError.itemAlreadyExists
		}
	}

	func convertStandardError(_ error: Error) -> Error {
		switch error {
		case _ where isNotDirectoryError(error), CocoaError.fileReadNoSuchFile:
			return CloudProviderError.itemNotFound
		default:
			return error
		}
	}

	func convertCreationError(_ error: Error) -> Error {
		switch error {
		case CocoaError.fileReadNoSuchFile:
			return CloudProviderError.itemNotFound
		case CocoaError.fileWriteFileExists:
			return CloudProviderError.itemAlreadyExists
		case _ where isNotDirectoryError(error), CocoaError.fileNoSuchFile:
			return CloudProviderError.parentFolderDoesNotExist
		case CocoaError.fileWriteOutOfSpace:
			return CloudProviderError.quotaInsufficient
		default:
			return error
		}
	}
}

private enum CoordinatedAccess {
	case reading(NSFileCoordinator.ReadingOptions)
	case writing(NSFileCoordinator.WritingOptions)

	func intent(with url: URL) -> NSFileAccessIntent {
		switch self {
		case let .reading(options):
			return .readingIntent(with: url, options: options)
		case let .writing(options):
			return .writingIntent(with: url, options: options)
		}
	}
}

/// Says that another program moved the item of an operation, or that a listed folder was replaced or may have been gone meanwhile. The operation has to start over.
private struct ItemMovedError: Error {}

/// What a listing found through the URL of a child.
private struct ChildLookup {
	enum Result {
		case found(CloudItemMetadata)
		/// The child can't be found or was moved to another folder. It counts as deleted only if the listed folder was there during the lookup, because a folder that is gone has no children to find. For a child that was moved to another folder, `isFolderThere` is always `false`.
		case missing(isFolderThere: Bool)
	}

	let url: URL
	/// Whether the child was moved or renamed, so that another item can be at the URL.
	let isMoved: Bool
	let result: Result
}

/// The identity of the item at a URL. A symbolic link has the identity of its target.
private struct FileIdentifier: Equatable, @unchecked Sendable {
	/// Immutable, although its type doesn't say so.
	private let identifier: any NSObjectProtocol

	/// Returns `nil` if the item can't be found or read, or if its volume has no such identifiers.
	init?(ofItemAt url: URL) {
		// A symbolic link has an identifier of its own.
		guard let identifier = try? url.resolvingSymlinksInPath().withoutCachedResourceValues.promisedItemResourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier else {
			return nil
		}
		self.identifier = identifier
	}

	static func == (lhs: FileIdentifier, rhs: FileIdentifier) -> Bool {
		return lhs.identifier.isEqual(rhs.identifier)
	}
}

private extension URL {
	var isHidden: Bool {
		return (try? resourceValues(forKeys: [.isHiddenKey]))?.isHidden == true
	}

	/// A URL keeps the values that were read through it, although the item can have changed or another one can have taken its place since.
	var withoutCachedResourceValues: URL {
		var url = self
		url.removeAllCachedResourceValues()
		return url
	}
}

/// Tells whether the error says that an item above the target on its path is no folder. Foundation reports that as `ENOTDIR`, nested as the underlying error of a Cocoa error such as `fileReadUnknown` or `fileWriteUnknown`.
private func isNotDirectoryError(_ error: Error) -> Bool {
	let posixError = underlyingErrorChain(of: error).lazy.compactMap { $0 as? POSIXError }.first
	return posixError?.code == .ENOTDIR
}
