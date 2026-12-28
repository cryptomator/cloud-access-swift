//
//  IdentifierAddressedPreflight.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 22.11.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// A read's request throws this if the service reports the item in the trash, under another name or in another folder than that of its path. It never leaves `IdentifierAddressedPreflight.read(at:rereadDelays:sleep:_:)`.
struct ItemLeftPathError: Error {}

/**
 Resolves the paths of a provider that addresses its items by identifiers, and decides whether a mutation may proceed, before the provider sends its request. It also drops or corrects cached items after a request that moved or deleted an item, failed, or showed that an item or a folder isn't at its path, so that no later operation starts from an outdated identifier. Each method says which rows it changes.

 A target is judged by a fresh lookup in the parent folder that the write goes to, not by the item that the cache holds at its path, because another client may have moved, renamed, trashed or replaced that item. There are two exceptions: an upload's `fastPath`, and a `lookUp` for a service whose listing can leave out an existing file. Both may start from the cached item, but must confirm it with a request. Each method returns the items that it judged, so that the request names exactly them.

 A read starts from the cached item, too, but the service's answer shows whether the item is still at the path. If it isn't, `read(at:rereadDelays:sleep:_:)` looks the path up again. The source of a delete or a move isn't checked that way, so it can be an item that another client has moved away.

 It checks for cancellation before every lookup that it sends, `read(at:rereadDelays:sleep:_:)` also before every request, and each `prepare…` and `resolveSource` method checks once more before it returns. `commitMove` and `commitDelete` don't check, because the request is the commit point, and neither do `performUpload` and `uncachingFoldersOnFailure`, because the `prepare…` methods, the transfer and the provider do.
 */
struct IdentifierAddressedPreflight<Item: IdentifierCacheItem> {
	/// The item that a read requests and the folder that it was found in, which is `nil` for the root, with the mark taken before the read resolved anything.
	struct Read {
		let item: Item
		let parent: Item?
		let changeMark: ChangeMark

		/**
		 Compares the name and the folder that the service reports for the item with its path. Names are compared with `==`, so this fits a service whose lookup compares them the same way. A missing name or folder is no contradiction, because a mismatch can fail the read. The root isn't checked, because services give it a name of their own.

		 - Throws: `ItemLeftPathError` if the name or the folder differs.
		 */
		func checkIsAtPath(name: String?, parentIdentifier: Item.Identifier?) throws {
			guard let parent else {
				return
			}
			if let name, name != item.cloudPath.lastPathComponent {
				throw ItemLeftPathError()
			}
			if let parentIdentifier, parentIdentifier != parent.identifier {
				throw ItemLeftPathError()
			}
		}
	}

	/// The items that a move names: the source, the folder that it was found in and the folder that it moves into, with the mark taken before they were resolved.
	struct Move {
		let source: Item
		let sourceParent: Item
		let targetParent: Item
		let changeMark: ChangeMark
	}

	/// The local file of an upload, the folder that it is written into and the file that it replaces, if any, with the mark taken before they were resolved.
	struct Upload {
		let file: LocalUploadFile
		let parent: Item
		let existing: Item?
		let changeMark: ChangeMark
	}

	/// The folder that a new folder goes into, with the mark taken before it was resolved.
	struct CreateFolder {
		let parent: Item
		let changeMark: ChangeMark
	}

	let cache: IdentifierCache<Item>
	/// The name that the log lines start with.
	let providerName: String
	/// Returns the item that holds the name in the folder, or `nil` if the name is free. Throws `CloudProviderError.itemNotFound` if the provider can tell that the folder itself is gone. It must not write to the cache, because the resolution caches a found item only through a guarded write (`IdentifierCache.addOrUpdate(_:ifStillBelow:unchangedSince:)` or `commitLookup(of:found:replacing:ifStillBelow:unchangedSince:)`), and a target check caches nothing.
	let lookUp: (_ name: String, _ folderItem: Item) async throws -> Item?

	/// Resolves the path. A path below an item that is no folder throws `CloudProviderError.itemNotFound` without a lookup in that item.
	func resolve(at cloudPath: CloudPath) async throws -> Item {
		return try await cache.resolvePath(forItemAt: cloudPath, lookUpChild: lookUpChild(named:in:))
	}

	/**
	 Resolves the path and reads its item together with its parent's in one cache read. If the pair isn't cached and connected to the root once the path is resolved, because a concurrent write removed or replaced an item on the path, it resolves once more.

	 - Throws: `CloudProviderError.itemTypeMismatch` for the root, which has no parent, without a lookup, and `Item.inconsistentCacheError` if the second resolution doesn't leave the pair cached either.
	 */
	func resolveWithParent(at cloudPath: CloudPath) async throws -> (item: Item, parent: Item) {
		guard cloudPath != .root else {
			throw CloudProviderError.itemTypeMismatch
		}
		for _ in 0 ..< 2 {
			_ = try await resolve(at: cloudPath)
			if let itemWithParent = cache.itemWithParent(at: cloudPath) {
				return itemWithParent
			}
		}
		throw Item.inconsistentCacheError
	}

	/**
	 Resolves the path and runs a read's request on its item. If the request throws `ItemLeftPathError`, the cached row of the item or of a folder on the path is outdated, or the service's answer is. This first repeats the request on the same item after each delay. If the item still isn't at the path after the last delay, it looks every component of the path up from the root, because the mismatch doesn't show which row is outdated, and runs the request once more on the item found.

	 The vault folder delete and the app take `CloudProviderError.itemNotFound` for deleted. After a mismatch, it is therefore thrown only if that lookup found nothing at the path, or an item that is no folder further up.

	 The whole read uses one mark. With a newer one, a lagging answer could remove or replace the row that a mutation of this provider object wrote during the read. The rows stay until a lookup's result replaces them, because the `lookUp` of a service whose listing can leave out an existing file starts from the cached one.

	 - Parameter rereadDelays: The waits before each repetition, for a service that can report an item's old name or folder for a while after a move. All of them pass before the lookup, also if the item is gone earlier, because the lookup could get an outdated answer, too.
	 - Parameter request: Requests the item and throws `ItemLeftPathError` if the answer reports it in the trash, under another name or in another folder. It can run several times, and must not publish anything before it compared the answer.
	 - Throws: `Item.inconsistentCacheError` if the item found by the lookup isn't at the path either or is gone, or if something on the path changed since the read began. The next read starts from the rows that are cached by then. Any other error of `request`, of `lookUp` or of a write to the cache is rethrown at once.
	 */
	func read<Result>(at cloudPath: CloudPath, rereadDelays: [Duration] = [], sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }, _ request: (Read) async throws -> Result) async throws -> Result {
		let cachedRead = try await resolveRead(at: cloudPath)
		try Task.checkCancellation()
		do {
			return try await request(cachedRead)
		} catch is ItemLeftPathError {}
		var isGone = false
		for delay in rereadDelays {
			try await sleep(delay)
			try Task.checkCancellation()
			guard !isGone else {
				continue
			}
			do {
				return try await request(cachedRead)
			} catch is ItemLeftPathError {
				continue
			} catch CloudProviderError.itemNotFound {
				// The item had already left the path, so its absence says nothing about the path.
				isGone = true
			}
		}
		let freshRead = try await lookUpFromRoot(cloudPath, changeMark: cachedRead.changeMark)
		try Task.checkCancellation()
		do {
			return try await request(freshRead)
		} catch is ItemLeftPathError, CloudProviderError.itemNotFound {
			try cache.uncache(freshRead.item, unchangedSince: freshRead.changeMark)
			throw Item.inconsistentCacheError
		}
	}

	private func resolveRead(at cloudPath: CloudPath) async throws -> Read {
		let changeMark = try cache.changeMark()
		guard cloudPath != .root else {
			return try await Read(item: resolve(at: cloudPath), parent: nil, changeMark: changeMark)
		}
		let (item, parentItem) = try await resolveWithParent(at: cloudPath)
		return Read(item: item, parent: parentItem, changeMark: changeMark)
	}

	/// Looks up every component of the path in the folder that this lookup just found, whatever the cache holds there, and commits each result to the cache. See `read(at:rereadDelays:sleep:_:)` for the errors.
	private func lookUpFromRoot(_ cloudPath: CloudPath, changeMark: ChangeMark) async throws -> Read {
		var item = Item.rootItem
		var parentItem: Item?
		var path = CloudPath.root
		for name in cloudPath.pathComponents.dropFirst() {
			guard item.effectiveItemType == .folder else {
				throw CloudProviderError.itemNotFound
			}
			try Task.checkCancellation()
			path = path.appendingPathComponent(name)
			let cachedItem = cache.get(path)
			let foundItem: Item?
			do {
				foundItem = try await lookUp(name, item)
			} catch CloudProviderError.itemNotFound {
				try cache.uncache(item, unchangedSince: changeMark)
				throw Item.inconsistentCacheError
			}
			guard try cache.commitLookup(of: path, found: foundItem, replacing: cachedItem, ifStillBelow: item, unchangedSince: changeMark) else {
				throw Item.inconsistentCacheError
			}
			guard let foundItem else {
				throw CloudProviderError.itemNotFound
			}
			(item, parentItem) = (foundItem, item)
		}
		return Read(item: item, parent: parentItem, changeMark: changeMark)
	}

	/**
	 Resolves the source of a delete.

	 - Parameter type: `.folder` requires a folder, and `.file` a file or a symbolic link.
	 - Parameter operation: The name of the provider's method, for the log.
	 - Throws: `CloudProviderError.itemTypeMismatch` for the root, without a lookup, and if the item is of another type.
	 */
	func resolveSource(at cloudPath: CloudPath, type: CloudItemType, operation: String) async throws -> Item {
		guard cloudPath != .root else {
			throw typeMismatch(at: cloudPath, operation: operation)
		}
		let item = try await resolveWithParent(at: cloudPath).item
		try checkType(of: item, at: cloudPath, type: type, operation: operation)
		try Task.checkCancellation()
		return item
	}

	/// Resolves the folder that the new folder goes into, and throws `CloudProviderError.itemAlreadyExists` if an item holds its name.
	func prepareCreateFolder(at cloudPath: CloudPath) async throws -> CreateFolder {
		let changeMark = try cache.changeMark()
		let parentItem = try await resolveTargetParent(of: cloudPath, unchangedSince: changeMark)
		if try await occupant(named: cloudPath.lastPathComponent, in: parentItem, unchangedSince: changeMark) != nil {
			throw CloudProviderError.itemAlreadyExists
		}
		try Task.checkCancellation()
		return CreateFolder(parent: parentItem, changeMark: changeMark)
	}

	/**
	 Resolves the target's parent folder, then the source with its type and the folder that it was found in, then looks up the target.

	 - Throws: `Item.inconsistentCacheError` if, once the source is resolved, the target's folder is no longer the connected item at its path, or the source's folder has the target folder's path but is another item, because the move would then go into or out of a folder that left the path.
	 */
	func prepareMove(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, type: CloudItemType, operation: String) async throws -> Move {
		let changeMark = try cache.changeMark()
		guard sourceCloudPath != .root else {
			throw typeMismatch(at: sourceCloudPath, operation: operation)
		}
		try sourceCloudPath.checkResolvable()
		let targetParentItem = try await resolveTargetParent(of: targetCloudPath, unchangedSince: changeMark)
		let (sourceItem, sourceParentItem) = try await resolveWithParent(at: sourceCloudPath)
		try checkType(of: sourceItem, at: sourceCloudPath, type: type, operation: operation)
		let isSameParentPath = sourceParentItem.cloudPath.path.utf8.elementsEqual(targetParentItem.cloudPath.path.utf8)
		guard cache.isConnected(targetParentItem), !isSameParentPath || sourceParentItem.isSameItem(as: targetParentItem) else {
			throw Item.inconsistentCacheError
		}
		if try await occupant(named: targetCloudPath.lastPathComponent, in: targetParentItem, unchangedSince: changeMark) != nil {
			throw CloudProviderError.itemAlreadyExists
		}
		try Task.checkCancellation()
		return Move(source: sourceItem, sourceParent: sourceParentItem, targetParent: targetParentItem, changeMark: changeMark)
	}

	/**
	 Sends a move's request and commits it to the cache.

	 Any error of `request` still commits the move, without a target item, because the server may have applied it. A transport failure or a response that can't be decoded or can't build the target item leaves the outcome open, and a refusal may answer a resend of an attempt that the server applied. Where the move wasn't applied, dropping the rows costs only a lookup. The request's error is rethrown unchanged. A failed write of that commit is only logged.

	 - Parameter request: Sends the move and returns the moved item at the target.
	 */
	func commitMove(_ move: Move, to targetCloudPath: CloudPath, request: () async throws -> Item) async throws {
		let targetItem: Item
		do {
			targetItem = try await request()
		} catch {
			commitAfterFailedRequest(operation: "commitMove(of: \(move.source.cloudPath.path), to: \(targetCloudPath.path))") {
				try cache.commitMove(of: move.source, to: targetCloudPath, as: nil, ifStillBelow: move.targetParent, unchangedSince: move.changeMark)
			}
			throw error
		}
		try cache.commitMove(of: move.source, to: targetCloudPath, as: targetItem, ifStillBelow: move.targetParent, unchangedSince: move.changeMark)
	}

	/**
	 Sends a delete's request and commits it to the cache.

	 Any error of `request` still commits the delete, as `commitMove(_:to:request:)` does for a move. The request's error is rethrown unchanged, and a failed write of that commit is only logged.
	 */
	func commitDelete(_ item: Item, request: () async throws -> Void) async throws {
		do {
			try await request()
		} catch {
			commitAfterFailedRequest(operation: "commitDelete(of: \(item.cloudPath.path))") {
				try cache.invalidate(item)
			}
			throw error
		}
		try cache.invalidate(item)
	}

	/**
	 Runs an upload, from its `prepareUpload(from:to:mode:fastPath:)` to its last request.

	 If a `.replaceVersion` upload is refused, the file cached at the path can be another one than the cloud's, so this drops its row, and the next operation looks the path up. A refusal is `CloudProviderError.itemAlreadyExists`, or `CloudProviderError.parentFolderDoesNotExist` if the file's folder is gone too, whether the preflight or the service refused. Any other error, and any error of another mode, leaves the row as it is. The error is rethrown unchanged, and a failed write of the cache is only logged.

	 - Parameter mode: The mode that the caller of the provider passed, also if `prepareUpload` gets another one.
	 */
	func performUpload<Result>(to cloudPath: CloudPath, mode: CloudUploadMode, _ upload: () async throws -> Result) async throws -> Result {
		do {
			return try await upload()
		} catch let error as CloudProviderError where [.itemAlreadyExists, .parentFolderDoesNotExist].contains(error) {
			if mode.expectedVersion != nil {
				commitAfterFailedRequest(operation: "performUpload(to: \(cloudPath.path))") {
					try cache.invalidatePath(cloudPath)
				}
			}
			throw error
		}
	}

	/**
	 Runs the requests that store an item in the folder at the path, or that check the folder before a move into it.

	 If they fail, the folder can be in the trash or gone, and the item can exist although its response was lost. A cached identifier would still lead a later operation to both, so this drops the rows of the folder and of all folders that contain it, and the next use of the path looks every level up. The error is rethrown unchanged, and a failed write of the cache is only logged.

	 - Parameter isHarmless: Whether the error proves that nothing was stored and says nothing against the folder, so that the rows can stay.
	 */
	func uncachingFoldersOnFailure<Result>(along folderPath: CloudPath, unless isHarmless: (Error) -> Bool = { _ in false }, _ requests: () async throws -> Result) async throws -> Result {
		do {
			return try await requests()
		} catch {
			if !isHarmless(error) {
				commitAfterFailedRequest(operation: "uncachingFoldersOnFailure(along: \(folderPath.path))") {
					try cache.invalidateFolders(along: folderPath)
				}
			}
			throw error
		}
	}

	/**
	 Runs a write, from its `prepare…` method to its last request, for a service that answers alike for a missing folder and for a free name, so that neither a lookup nor the write's request shows which cached folder is gone.

	 If it throws `CloudProviderError.itemNotFound` or `CloudProviderError.parentFolderDoesNotExist`, this looks up every folder on the target's path from the root and corrects the rows of those that were replaced or are gone, so that the next operation starts from the right ones. The other rows stay, because the error can also be about the source of a move or the local file, and because dropping them would make concurrent operations on other items fail. It costs one lookup per folder and never repeats the write.

	 The lookups get a mark of their own, taken after the write failed, so that a change from before, which their answers already contain, doesn't refuse them. That fits only a service whose answers don't lag behind its changes. `read(at:rereadDelays:sleep:_:)` therefore keeps the mark from its start.

	 The write's error is rethrown unchanged, also after a failed lookup, which is only logged. If the task is cancelled before the lookups end, it throws `CancellationError` instead. An outdated row that the lookups didn't reach can stay until the next failed write.
	 */
	func correctingFoldersIfMissing<Result>(onPathOf targetCloudPath: CloudPath, _ write: () async throws -> Result) async throws -> Result {
		do {
			return try await write()
		} catch let error as CloudProviderError where [.itemNotFound, .parentFolderDoesNotExist].contains(error) {
			do {
				// The write can fail with a missing local file before it checks the path.
				try targetCloudPath.checkAsTarget()
				_ = try await lookUpFromRoot(targetCloudPath.deletingLastPathComponent(), changeMark: cache.changeMark())
			} catch let lookupError as NSError {
				// Only the domain and the code, because the description of an MSAL error can hold the account's email address.
				CloudAccessDDLogDebug("\(providerName): correctingFoldersIfMissing(onPathOf: \(targetCloudPath.path)) stopped with error: \(lookupError.domain) \(lookupError.code)")
			}
			try Task.checkCancellation()
			throw error
		}
	}

	/**
	 Reads the local file, resolves the target's parent folder and finds the file that the upload replaces, if any.

	 - Parameter fastPath: Confirms the file that the cache holds at the target, given the parent folder, or returns `nil` if it can't. It isn't tried for `.createOnly`, and a `nil` falls back to the lookup.
	 - Throws: `CloudProviderError.itemAlreadyExists` if an item holds the target's name and either `mode` is `.createOnly` or the item is no file, and also if `mode` is `.replaceVersion` and the name is free.
	 */
	func prepareUpload(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode, fastPath: ((_ cachedItem: Item, _ parentItem: Item) async throws -> Item?)? = nil) async throws -> Upload {
		let changeMark = try cache.changeMark()
		let localFile = try LocalUploadFile(localURL)
		let parentItem = try await resolveTargetParent(of: cloudPath, unchangedSince: changeMark)
		var existingItem: Item?
		if mode != .createOnly, let fastPath, let cachedItem = cache.get(cloudPath), cachedItem.effectiveItemType == .file {
			try Task.checkCancellation()
			existingItem = try await fastPath(cachedItem, parentItem)
		}
		if existingItem == nil {
			existingItem = try await occupant(named: cloudPath.lastPathComponent, in: parentItem, unchangedSince: changeMark)
		}
		let isAllowed = switch mode {
		case .createOnly:
			existingItem == nil
		case .replace:
			existingItem == nil || existingItem?.effectiveItemType == .file
		case .replaceVersion:
			existingItem?.effectiveItemType == .file
		}
		guard isAllowed else {
			throw CloudProviderError.itemAlreadyExists
		}
		try Task.checkCancellation()
		return Upload(file: localFile, parent: parentItem, existing: existingItem, changeMark: changeMark)
	}

	// MARK: - Steps

	/// Resolves the path's parent folder. The root has none, so it throws `CloudProviderError.itemAlreadyExists` as the target that exists. It drops the row of a folder on the path that turns out to be gone.
	private func resolveTargetParent(of cloudPath: CloudPath, unchangedSince changeMark: ChangeMark) async throws -> Item {
		try cloudPath.checkAsTarget()
		let parentItem = try await cache.resolveParentPath(forItemAt: cloudPath) { name, folderItem in
			try await child(of: folderItem) {
				try await lookUpForTarget(name, in: folderItem, unchangedSince: changeMark)
			}
		}
		guard parentItem.effectiveItemType == .folder else {
			throw CloudProviderError.parentFolderDoesNotExist
		}
		return parentItem
	}

	/// Looks up the item that holds the name in the folder. If the folder is gone, it drops the folder's row and throws `CloudProviderError.parentFolderDoesNotExist`.
	private func occupant(named name: String, in parentItem: Item, unchangedSince changeMark: ChangeMark) async throws -> Item? {
		try Task.checkCancellation()
		do {
			return try await lookUpForTarget(name, in: parentItem, unchangedSince: changeMark)
		} catch CloudProviderError.itemNotFound {
			throw CloudProviderError.parentFolderDoesNotExist
		}
	}

	/**
	 Looks up the name in a folder on a target's path. If the folder is gone, this drops its row with the rows below it, so that the next operation looks the folder up in its own parent. The rows of its siblings and of the folders above it stay, and so does a folder that a mutation cached at the path since the mark of the `prepare…` method. A failed write of the cache is only logged.

	 A lookup for a read or for a delete's or move's source must never drop a missing folder and then throw `CloudProviderError.itemNotFound`. Otherwise a vault folder delete could take the old folder's answer for "holds no `dir.c9r`" and then delete the folder that another client created again at the path.
	 */
	private func lookUpForTarget(_ name: String, in folderItem: Item, unchangedSince changeMark: ChangeMark) async throws -> Item? {
		do {
			return try await lookUp(name, folderItem)
		} catch CloudProviderError.itemNotFound {
			commitAfterFailedRequest(operation: "lookUpForTarget(\(name), in: \(folderItem.cloudPath.path))") {
				try cache.uncache(folderItem, unchangedSince: changeMark)
			}
			throw CloudProviderError.itemNotFound
		}
	}

	/// Writes the commit of a failed request. A failed write is logged, so that the request's error is the one thrown.
	private func commitAfterFailedRequest(operation: String, _ write: () throws -> Void) {
		do {
			try write()
		} catch let writeError {
			CloudAccessDDLogDebug("\(providerName): \(operation) failed to clear the cache with error: \(writeError)")
		}
	}

	private func checkType(of item: Item, at cloudPath: CloudPath, type: CloudItemType, operation: String) throws {
		guard item.effectiveItemType.isTaken(byOperationOn: type) else {
			throw typeMismatch(at: cloudPath, operation: operation)
		}
	}

	private func lookUpChild(named name: String, in folderItem: Item) async throws -> Item {
		return try await child(of: folderItem) { try await lookUp(name, folderItem) }
	}

	/// Returns the item that the lookup in the folder finds. Throws `CloudProviderError.itemNotFound` if it finds none, and without a lookup if the item is no folder.
	private func child(of folderItem: Item, _ lookUpInFolder: () async throws -> Item?) async throws -> Item {
		guard folderItem.effectiveItemType == .folder, let item = try await lookUpInFolder() else {
			throw CloudProviderError.itemNotFound
		}
		return item
	}

	private func typeMismatch(at cloudPath: CloudPath, operation: String) -> Error {
		let error = CloudProviderError.itemTypeMismatch
		CloudAccessDDLogDebug("\(providerName): \(operation)(at: \(cloudPath.path)) failed with error: \(error)")
		return error
	}
}

extension IdentifierAddressedPreflight.Read: Sendable where Item: Sendable {}

extension IdentifierAddressedPreflight.Move: Sendable where Item: Sendable {}

extension IdentifierAddressedPreflight.Upload: Sendable where Item: Sendable {}

extension IdentifierAddressedPreflight.CreateFolder: Sendable where Item: Sendable {}
