//
//  VaultFormat6ShorteningProviderDecorator.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 26.08.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

/// Thrown for a listed item whose legacy name couldn't be restored to its original name, because the move failed or the original name's lookup found no item or another name. The listing skips it like `invalidNameFile`, so such an item never fails the listing.
private struct LegacyNameNotMoved: Error {}

private func isLeftOutOfListing(_ error: Error) -> Bool {
	return isInvalidNameFile(error) || error is LegacyNameNotMoved
}

/**
 Cloud provider decorator for Cryptomator vaults in vault format 6 (only name shortening).

 With this decorator, it is expected that the cloud provider methods are being called with ciphertext paths. It transparently deflates/inflates filenames according to vault format 6, see the name shortening section at the [security architecture page of the 1.4 documentation](https://github.com/cryptomator/docs/blob/1.4.17/docs/security/architecture.md#name-shortening).

 It's meaningless to use this shortening decorator without being decorated by an instance of `VaultFormat6ProviderDecorator` (crypto decorator). This shortening decorator explicitly only shortens the fourth path component relative to `vaultPath`.
 */
final class VaultFormat6ShorteningProviderDecorator: VaultShorteningDecorator {
	let delegate: CloudProvider
	let vaultPath: CloudPath
	let shortenedNameCache: VaultFormat6ShortenedNameCache
	let tmpDirURL: URL

	init(delegate: CloudProvider, vaultPath: CloudPath) throws {
		self.delegate = delegate
		self.vaultPath = vaultPath
		self.shortenedNameCache = VaultFormat6ShortenedNameCache(vaultPath: vaultPath)
		self.tmpDirURL = try ProcessTemporaryDirectory.shared.makeDirectory()
	}

	deinit {
		try? FileManager.default.removeItem(at: tmpDirURL)
	}

	// MARK: - CloudProvider API

	@concurrent
	func fetchItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		let shortened = shortenedNameCache.getShortenedPath(cloudPath)
		if shortened.pointsToLNG {
			let shortenedMetadata = try await delegate.fetchItemMetadata(at: shortened.cloudPath)
			return try await getOriginalMetadata(shortenedMetadata)
		} else {
			return try await delegate.fetchItemMetadata(at: shortened.cloudPath)
		}
	}

	@concurrent
	func fetchItemList(forFolderAt cloudPath: CloudPath, withPageToken pageToken: String?) async throws -> CloudItemList {
		try Task.checkCancellation()
		let shortened = shortenedNameCache.getShortenedPath(cloudPath)
		let itemList = try await delegate.fetchItemList(forFolderAt: shortened.cloudPath, withPageToken: pageToken)
		let originalItemList = try await itemList.restoringItems(leavingOut: isLeftOutOfListing) { try await self.getOriginalMetadataOfListedItem($0) }
		// A page can hold a legacy name and its original name, which restore to the same path, e.g., if it was listed while another listing moved the item on a provider that copies and then deletes. Paths are compared by bytes, because a `String` set would merge a name file's canonically equivalent spelling with the original name. Cryptolib can't decrypt that spelling, so it must not take the place of the item's own entry.
		var returnedPaths = Set<[UInt8]>()
		let uniqueItems = originalItemList.items.filter { returnedPaths.insert(Array($0.cloudPath.path.utf8)).inserted }
		return originalItemList.replacingItems(uniqueItems)
	}

	@concurrent
	func downloadFile(from cloudPath: CloudPath, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		let shortened = shortenedNameCache.getShortenedPath(cloudPath)
		let shortenedMetadata = try await delegate.downloadFile(from: shortened.cloudPath, to: localURL, progress: progress, onTaskCreation: onTaskCreation)
		if shortened.pointsToLNG {
			return getOriginalMetadata(shortenedMetadata, originalPath: cloudPath)
		} else {
			return shortenedMetadata
		}
	}

	@concurrent
	func uploadFile(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		let shortened = shortenedNameCache.getShortenedPath(cloudPath)
		if shortened.pointsToLNG {
			try await uploadNameFile(shortened.cloudPath.lastPathComponent, originalName: cloudPath.lastPathComponent)
			let shortenedMetadata = try await delegate.uploadFile(from: localURL, to: shortened.cloudPath, mode: mode, progress: progress, onTaskCreation: onTaskCreation)
			return getOriginalMetadata(shortenedMetadata, originalPath: cloudPath)
		} else {
			return try await delegate.uploadFile(from: localURL, to: shortened.cloudPath, mode: mode, progress: progress, onTaskCreation: onTaskCreation)
		}
	}

	@concurrent
	func createFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let shortened = shortenedNameCache.getShortenedPath(cloudPath)
		if shortened.pointsToLNG {
			try await uploadNameFile(shortened.cloudPath.lastPathComponent, originalName: cloudPath.lastPathComponent)
		}
		try await delegate.createFolder(at: shortened.cloudPath)
	}

	@concurrent
	func deleteFile(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let shortened = shortenedNameCache.getShortenedPath(cloudPath)
		try await delegate.deleteFile(at: shortened.cloudPath)
	}

	@concurrent
	func deleteFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let shortened = shortenedNameCache.getShortenedPath(cloudPath)
		try await delegate.deleteFolder(at: shortened.cloudPath)
	}

	@concurrent
	func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try await moveFile(from: sourceCloudPath, to: targetCloudPath, beforeFirstChange: nil)
	}

	/// Moves the file like `moveFile(from:to:)` and passes the hook to the provider below, which calls it before its first remote change if it is `CommitPointMoving`. It writes the target's name file before the hook runs, which is harmless because a name file refers to no directory.
	@concurrent
	func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, beforeFirstChange: MoveCommitHook?) async throws {
		try Task.checkCancellation()
		let shortenedSource = shortenedNameCache.getShortenedPath(sourceCloudPath)
		let shortenedTarget = shortenedNameCache.getShortenedPath(targetCloudPath)
		if shortenedTarget.pointsToLNG {
			try await uploadNameFile(shortenedTarget.cloudPath.lastPathComponent, originalName: targetCloudPath.lastPathComponent)
		}
		try await delegate.moveFile(from: shortenedSource.cloudPath, to: shortenedTarget.cloudPath, committingWith: beforeFirstChange)
	}

	@concurrent
	func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		let shortenedSource = shortenedNameCache.getShortenedPath(sourceCloudPath)
		let shortenedTarget = shortenedNameCache.getShortenedPath(targetCloudPath)
		if shortenedTarget.pointsToLNG {
			try await uploadNameFile(shortenedTarget.cloudPath.lastPathComponent, originalName: targetCloudPath.lastPathComponent)
		}
		try await delegate.moveFolder(from: shortenedSource.cloudPath, to: shortenedTarget.cloudPath)
	}

	// MARK: - Internal

	/**
	 Restores the name of an item that the delegate listed, without moving a legacy name.

	 - Throws: `VaultFormatError.invalidNameFile` as `VaultFormat6ShortenedNameCache.getOriginalPath(_:lngFileLoader:)` does, or if the name file is larger than `vaultNameFileMaxLength`. Other failures of the name file's download unchanged.
	 */
	func originalName(ofPhysicalItemAt cloudPath: CloudPath) async throws -> String {
		return try await getOriginalPath(cloudPath).lastPathComponent
	}

	private func getOriginalMetadata(_ shortenedMetadata: CloudItemMetadata) async throws -> CloudItemMetadata {
		let originalPath = try await getOriginalPath(shortenedMetadata.cloudPath)
		return getOriginalMetadata(shortenedMetadata, originalPath: originalPath)
	}

	/**
	 Restores the name of a listed item. Old Cryptomator versions also shortened names of exactly the longest length that is kept today. A listed item whose original name is no longer shortened is moved to that name, because every other operation addresses it by that name. Cryptomator for Android does the same, as did cryptofs up to 1.8. A move that throws `moveCompletedWithSourceRemaining` counts as completed. Over a `CommitPointMoving` provider, a folder's `.lng` dir file that a move left behind, after `itemAlreadyExists` or `moveCompletedWithSourceRemaining`, is deleted if it names the same directory as the original name's dir file.

	 - Throws: `LegacyNameNotMoved` if the move fails, e.g., with `unauthorized`. After `itemNotFound` or `itemAlreadyExists`, it is thrown only if the lookup of the original name finds no item or reports another name. Any other error of that lookup is thrown unchanged, because the item may be at its original name. A missing internet connection and cancellation are thrown unchanged, too. `VaultFormatError.invalidNameFile` and the name file's download errors are thrown as `originalName(ofPhysicalItemAt:)` throws them.
	 */
	private func getOriginalMetadataOfListedItem(_ shortenedMetadata: CloudItemMetadata) async throws -> CloudItemMetadata {
		let originalPath = try await getOriginalPath(shortenedMetadata.cloudPath)
		guard originalPath != shortenedMetadata.cloudPath, !shortenedNameCache.needsShortening(originalPath) else {
			return getOriginalMetadata(shortenedMetadata, originalPath: originalPath)
		}
		try Task.checkCancellation()
		do {
			try await delegate.moveFile(from: shortenedMetadata.cloudPath, to: originalPath)
		} catch let error as CloudProviderError where [.itemNotFound, .itemAlreadyExists].contains(error) {
			// Another listing or client may have moved the item after this page was listed, which a provider that checks the target first reports as `itemAlreadyExists`. The item at the original name is the one that the vault addresses under that name, so it is returned even if the listed name still exists. It is returned only if it reports the original name byte for byte, because the crypto decorator decrypts the reported name. A provider can report another name there (see `reportsName(of:)`), and cryptolib's Base32 decoder rejects a canonically equivalent spelling. Such an entry would take the original's place in the page's duplicate filter. The check covers only the name. Another client can move the item right after the lookup, and Google Drive reports the requested name even if a cached ID reaches an item that has left the path.
			try Task.checkCancellation()
			let metadata: CloudItemMetadata
			do {
				metadata = try await delegate.fetchItemMetadata(at: originalPath)
			} catch CloudProviderError.itemNotFound {
				throw LegacyNameNotMoved()
			}
			guard metadata.reportsName(of: originalPath) else {
				throw LegacyNameNotMoved()
			}
			if error == .itemAlreadyExists {
				try await removeLegacyDuplicate(at: shortenedMetadata.cloudPath, of: originalPath)
			}
			return metadata
		} catch CloudProviderError.moveCompletedWithSourceRemaining {
			// The item is at its original name, and only leftovers remain at the listed one.
			try await removeLegacyDuplicate(at: shortenedMetadata.cloudPath, of: originalPath)
		} catch let error where !(error is CancellationError) && error as? CloudProviderError != .noInternetConnection {
			throw LegacyNameNotMoved()
		}
		// The listed version may be outdated, because some providers change a file's version when it is moved.
		return CloudItemMetadata(name: originalPath.lastPathComponent, cloudPath: originalPath, itemType: shortenedMetadata.itemType, lastModifiedDate: shortenedMetadata.lastModifiedDate, size: shortenedMetadata.size, version: nil, isAlias: shortenedMetadata.isAlias)
	}

	/**
	 Deletes a folder's legacy `.lng` dir file that a move to its original name left behind, if both dir files name the same directory. A leftover that stays would make a delete of it, or of a folder that contains it, delete the moved folder's content.

	 It runs only on a provider that is `CommitPointMoving`, because only that one leaves the source of a move behind. On a provider that addresses items by cached IDs, both paths can reach one item, so a delete could remove the folder's only reference.

	 - Throws: Only cancellation. Any other failure leaves the leftover for a later listing.
	 */
	private func removeLegacyDuplicate(at lngPath: CloudPath, of originalPath: CloudPath) async throws {
		guard delegate is CommitPointMoving, parseVaultFormat6CiphertextName(originalPath.lastPathComponent).itemType == .folder else {
			return
		}
		do {
			let lngDirId = try await delegate.downloadDirFile(at: lngPath, refusingAlias: true)
			let originalDirId = try await delegate.downloadDirFile(at: originalPath, refusingAlias: true)
			guard lngDirId == originalDirId else {
				return
			}
			try Task.checkCancellation()
			try await delegate.deleteFile(at: lngPath)
		} catch where !(error is CancellationError) {
			// The listing's result stands.
		}
	}

	private func getOriginalPath(_ shortenedPath: CloudPath) async throws -> CloudPath {
		return try await shortenedNameCache.getOriginalPath(shortenedPath, lngFileLoader: { try await self.downloadNameFile($0) })
	}

	/// Doesn't request anything, so that a download and an upload can still build the metadata to return after their commit point.
	private func getOriginalMetadata(_ shortenedMetadata: CloudItemMetadata, originalPath: CloudPath) -> CloudItemMetadata {
		if shortenedNameCache.needsShortening(originalPath) {
			let originalItemType = parseVaultFormat6CiphertextName(originalPath.lastPathComponent).itemType
			return CloudItemMetadata(name: originalPath.lastPathComponent, cloudPath: originalPath, itemType: originalItemType, lastModifiedDate: shortenedMetadata.lastModifiedDate, size: shortenedMetadata.size, version: shortenedMetadata.version, isAlias: shortenedMetadata.isAlias)
		} else {
			return CloudItemMetadata(name: shortenedMetadata.name, cloudPath: originalPath, itemType: shortenedMetadata.itemType, lastModifiedDate: shortenedMetadata.lastModifiedDate, size: shortenedMetadata.size, version: shortenedMetadata.version, isAlias: shortenedMetadata.isAlias)
		}
	}

	private func downloadNameFile(_ lngFileName: String) async throws -> Data {
		return try await delegate.downloadNameFile(at: nameFilePath(ofShortenedName: lngFileName))
	}

	/// The path of the name file of a `.lng` name, below the decorator.
	func nameFilePath(ofShortenedName lngFileName: String) -> CloudPath {
		let lngFileNamePrefix = lngFileName.prefix(4)
		return vaultPath
			.appendingPathComponent("m")
			.appendingPathComponent(String(lngFileNamePrefix.prefix(2)))
			.appendingPathComponent(String(lngFileNamePrefix.suffix(2)))
			.appendingPathComponent(lngFileName)
	}

	private func uploadNameFile(_ lngFileName: String, originalName: String) async throws {
		let localNameFileURL = ProcessTemporaryDirectory.makeFileURL(in: tmpDirURL)
		defer {
			try? FileManager.default.removeItem(at: localNameFileURL)
		}
		try originalName.write(to: localNameFileURL, atomically: true, encoding: .utf8)
		let nameFileCloudPath = nameFilePath(ofShortenedName: lngFileName)
		let lvl2Path = nameFileCloudPath.deletingLastPathComponent()
		let lvl1Path = lvl2Path.deletingLastPathComponent()
		let mPath = lvl1Path.deletingLastPathComponent()
		try await delegate.createFolderIfMissing(at: mPath)
		try await delegate.createFolderIfMissing(at: lvl1Path)
		try await delegate.createFolderIfMissing(at: lvl2Path)
		_ = try await delegate.uploadFile(from: localNameFileURL, to: nameFileCloudPath, mode: .replace)
	}
}
