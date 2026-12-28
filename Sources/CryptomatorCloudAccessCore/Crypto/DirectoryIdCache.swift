//
//  DirectoryIdCache.swift
//  CryptomatorCloudAccessCore
//
//  Created by Sebastian Stenzel on 15.05.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import CryptomatorCryptoLib
import Foundation
import GRDB
import os

private struct CachedEntry: Decodable, FetchableRecord, TableRecord {
	static let databaseTableName = "entries"
	static let cleartextPathKey = "cleartextPath"
	static let parentPathKey = "parentPath"
	static let dirIdKey = "dirId"
	static let markKey = "mark"
	static let confirmedMarkKey = "confirmedMark"
	let cleartextPath: String
	/// The path of the folder that contains the folder, or `nil` for the root.
	let parentPath: String?
	let dirId: Data
	/// The number of the folder's latest mark. A new row gets that of the cache's latest mark, because a folder without a row can't be marked.
	let mark: Int
	/// The number of the cache's latest mark before the folder's dir file was read or, by a folder creation, written.
	let confirmedMark: Int

	/// Whether the folder was, or can have been, marked since its dir file was read or written.
	var needsConfirmation: Bool {
		return mark > confirmedMark
	}
}

extension CachedEntry: PersistableRecord {
	func encode(to container: inout PersistenceContainer) throws {
		container[CachedEntry.cleartextPathKey] = cleartextPath
		container[CachedEntry.parentPathKey] = parentPath
		container[CachedEntry.dirIdKey] = dirId
		container[CachedEntry.markKey] = mark
		container[CachedEntry.confirmedMarkKey] = confirmedMark
	}
}

/**
 Caches the dir IDs of cleartext paths. It keys a path by its NFC form, because the cryptor encrypts a name in that form, so canonically equivalent spellings of a path name the same folder.

 Another device can move a folder away and create a new one at its path, so a cached dir ID can be outdated. A folder is therefore marked once its parent was listed (`markSubfolders(of:)`), and once an operation in it failed that can have left something in a directory that no folder refers to anymore (`markFolder(_:)`). Before a marked folder is used again, its dir file is read once more. The same dir ID confirms the folder, and the rows below it stay, each with its own mark. Another dir ID drops the folder's row and everything below it.

 A read confirms only the marks that were set before it began, because the dir file can have been read before a later one. Marks are therefore numbered across the cache, and a row keeps the numbers of its latest mark and of the latest one that its read can confirm, also once it is confirmed. Otherwise a slower read couldn't tell that a faster one confirmed a later mark. A folder without a row can't be marked, so any mark that was set in the cache during the read counts as one of its own. A folder creation confirms the marks that were set before it wrote the dir file. A mark refuses no write.

 Every invalidation advances a generation, and so does every read or write that drops a cached row because its folder is gone or was replaced. A lookup's write is refused if the generation advanced since the lookup began, and the lookup then resolves its path again. A folder creation that read the generation (`invalidationGeneration()`) before resolving its parent caches nothing in that case (`addOrUpdate(_:dirId:confirmingMarksUpTo:unlessInvalidatedSince:)`). So neither can cache a path below a folder that was moved or deleted meanwhile. Such a path would point into the moved folder, or at a directory that no longer exists.

 The generation is shared by the whole vault, so an invalidation anywhere refuses every write in flight. A lookup therefore makes at most three attempts, and the last one caches nothing, so that a stream of deletes or moves elsewhere can't make it read again without end.
 */
final class DirectoryIdCache: Sendable {
	/// Reads the dir ID of the folder at the cleartext path from its dir file in the directory of the given dir ID.
	typealias DirIdReader = @Sendable (_ cleartextPath: CloudPath, _ parentDirId: Data) async throws -> DirIdReadResult

	/// A folder on the path of a lookup.
	private struct Level {
		let path: CloudPath
		/// The dir ID that was cached when the lookup began and that the folder must still have, or `nil` if any will do. A comparison with the row at the time of a read wouldn't notice a replaced folder whose row another lookup corrected meanwhile.
		let expectedDirId: Data?

		func checkIsNotReplaced(by dirId: Data) throws {
			guard expectedDirId == nil || expectedDirId == dirId else {
				throw CloudProviderError.itemNotFound
			}
		}
	}

	/// The dir IDs of a folder and of the folders that contain it, read from their dir files by `verifiedDirectory(_:readDirId:treatingAsMissing:)`.
	struct VerifiedDirectory {
		/// The dir ID of the folder's parent.
		let parentDirId: Data
		/// The folder's own dir ID, or `nil` if reading its dir file failed with an error that counts as missing.
		let dirId: Data?
		/// The dir IDs of the vault root and of the folder's ancestors, from the root down.
		let containingDirIdChain: [Data]

		/// `containingDirIdChain` as a set.
		var containingDirIds: Set<Data> {
			return Set(containingDirIdChain)
		}
	}

	private let inMemoryDB: DatabaseQueue
	/// Advanced, and compared before a row is saved, only inside the database's serialized writes, so that a guarded save can't interleave with an invalidation. An operation reads its snapshot outside them, through `invalidationGeneration()`.
	private let generation = OSAllocatedUnfairLock(initialState: 0)
	/// Advanced only inside the database's serialized writes, too.
	private let latestMark = OSAllocatedUnfairLock(initialState: 0)
	private static let maxLookupAttempts = 3

	init() throws {
		self.inMemoryDB = try DatabaseQueue()
		try inMemoryDB.write { db in
			try db.create(table: CachedEntry.databaseTableName) { table in
				table.column(CachedEntry.cleartextPathKey, .text).notNull().primaryKey()
				table.column(CachedEntry.parentPathKey, .text).indexed()
				table.column(CachedEntry.dirIdKey, .blob).notNull()
				table.column(CachedEntry.markKey, .integer).notNull()
				table.column(CachedEntry.confirmedMarkKey, .integer).notNull()
			}
			try CachedEntry(cleartextPath: "/", parentPath: nil, dirId: Data([]), mark: 0, confirmedMark: 0).save(db)
		}
	}

	/**
	 Returns the folder's cached dir ID, or else what `onMiss` finds at the folder's path in its parent's directory, which can be a confirmed file. Only a dir ID is cached.

	 It goes from the root down, so that a marked ancestor is read again before anything cached below it is used. If the read names the same dir ID, the folder is confirmed and the rows below stay. If it names another one, or finds no dir file or a confirmed file, the row and its descendants are dropped. After any other error, the mark stays.

	 - Parameter refusingReplaced: Whether to throw if the folder or an ancestor was replaced, i.e., if its dir ID isn't the one that was cached when the call began. The cache is corrected first, so that the next call goes to the new folder.
	 - Throws: `CloudProviderError.itemNotFound` if `onMiss` confirms a file at an ancestor's path, and with `refusingReplaced` for a replaced folder. `CloudProviderError.invalidPath` if the path isn't `isResolvable` (e.g., `/..`). `VaultFormatError.invalidDirectoryReference` if a dir ID that was read repeats the root's or an ancestor's. Any error of `onMiss` unchanged.
	 */
	func get(_ cleartextPath: CloudPath, refusingReplaced: Bool = false, onMiss: DirIdReader) async throws -> DirIdReadResult {
		try cleartextPath.checkResolvable()
		let levels = try levels(along: cleartextPath, comparingWithCachedDirIds: refusingReplaced)
		return try await retryingAfterInvalidation { generation in
			guard let generation else {
				return try await self.readUncached(levels, onMiss: onMiss)
			}
			return try await self.get(levels, onMiss: onMiss, generation: generation)
		}
	}

	/// Returns `nil` once a write is refused because an invalidation ran since the generation was read.
	private func get(_ levels: [Level], onMiss: DirIdReader, generation: Int) async throws -> DirIdReadResult? {
		var generation = generation
		var containingDirIds = [Data()]
		for level in levels {
			// Another operation can mark or drop the row while an ancestor's dir file is read.
			if let entry = try entry(at: level.path), !entry.needsConfirmation {
				try level.checkIsNotReplaced(by: entry.dirId)
				containingDirIds.append(entry.dirId)
				continue
			}
			let markBeforeRead = latestMarkNumber()
			guard case let .directory(dirId) = try await readDirId(of: level, containingDirIds: containingDirIds, onMiss: onMiss) else {
				return try confirmedFile(at: level, in: levels)
			}
			let generationAfterWrite = try addOrUpdate(level.path, dirId: dirId, confirmingMarksUpTo: markBeforeRead, unlessInvalidatedSince: generation)
			try level.checkIsNotReplaced(by: dirId)
			guard let generationAfterWrite else {
				return nil
			}
			generation = generationAfterWrite
			containingDirIds.append(dirId)
		}
		return .directory(containingDirIds[containingDirIds.count - 1])
	}

	/// Reads every level's dir file and caches nothing, so that no invalidation can make it start over. It drops a cached row that names another dir ID.
	private func readUncached(_ levels: [Level], onMiss: DirIdReader) async throws -> DirIdReadResult {
		var containingDirIds = [Data()]
		for level in levels {
			guard case let .directory(dirId) = try await readDirId(of: level, containingDirIds: containingDirIds, onMiss: onMiss) else {
				return try confirmedFile(at: level, in: levels)
			}
			try dropEntry(at: level.path, unlessItNames: dirId)
			try level.checkIsNotReplaced(by: dirId)
			containingDirIds.append(dirId)
		}
		return .directory(containingDirIds[containingDirIds.count - 1])
	}

	/// Reads the level's dir file in the last of the containing directories. If the level has none or is a confirmed file, it drops the cached row and its descendants. A dir ID that repeats a containing one is refused, because the path would lead back into the directory of the root or of an ancestor.
	private func readDirId(of level: Level, containingDirIds: [Data], onMiss: DirIdReader) async throws -> DirIdReadResult {
		let result: DirIdReadResult
		do {
			result = try await onMiss(level.path, containingDirIds[containingDirIds.count - 1])
		} catch CloudProviderError.itemNotFound {
			try dropEntry(at: level.path)
			throw CloudProviderError.itemNotFound
		}
		switch result {
		case let .directory(dirId):
			guard !containingDirIds.contains(dirId) else {
				throw VaultFormatError.invalidDirectoryReference
			}
		case .confirmedFile:
			try dropEntry(at: level.path)
		}
		return result
	}

	/// The result for a confirmed file at the path that was looked up. No item lies below a file, so one at an ancestor's path throws `CloudProviderError.itemNotFound`.
	private func confirmedFile(at level: Level, in levels: [Level]) throws -> DirIdReadResult {
		guard level.path == levels.last?.path else {
			throw CloudProviderError.itemNotFound
		}
		return .confirmedFile
	}

	/**
	 Reads the dir IDs of a folder and of its ancestors from their dir files, bypassing this cache, and checks each against the one that was cached when the call began, against the one that is cached now, and against the dir IDs of the folders that contain it before caching it. A caller thereby learns when a dir file names a different directory than the cached one, e.g., after another device moved the folder away and created a new one at its path. A provider that resolves paths through cached item IDs can still read a moved dir file, though.

	 Cancellation is checked after each read, so that a call cancelled during a read throws without changing the cache, even if the read succeeded, and a caller can commit right after it returns.

	 - Parameter isMissing: Whether an error of reading the folder's own dir file means that the folder has none, e.g., because it's gone.
	 - Throws: `CloudProviderError.itemNotFound` if a path had or has another cached dir ID, or if a read confirms a file at an ancestor's path. That path and its descendants are invalidated first, unless another lookup has corrected them already, so that the caller looks the folder up again. `CloudProviderError.itemTypeMismatch` if a read confirms a file at the folder's own path, after invalidating the path and its descendants. `VaultFormatError.invalidDirectoryReference` if a dir ID repeats the root's or an ancestor's, or if the path is the root. `CloudProviderError.invalidPath` if the path isn't `isResolvable` (e.g., `/..`). Any other error of a read unchanged, e.g., `CloudProviderError.itemNotFound` for a missing ancestor's dir file.
	 */
	func verifiedDirectory(_ cleartextPath: CloudPath, readDirId: DirIdReader, treatingAsMissing isMissing: (Error) -> Bool) async throws -> VerifiedDirectory {
		try cleartextPath.checkResolvable()
		let levels = try levels(along: cleartextPath, comparingWithCachedDirIds: true)
		guard let folder = levels.last else {
			throw VaultFormatError.invalidDirectoryReference
		}
		return try await retryingAfterInvalidation { try await self.verifiedDirectory(folder, below: levels.dropLast(), readDirId: readDirId, treatingAsMissing: isMissing, generation: $0) }
	}

	/// Runs the attempt with the current generation until none of its writes is refused, and makes the last of `maxLookupAttempts` attempts with a `nil` generation, which caches nothing and is never refused.
	private func retryingAfterInvalidation<T>(_ attempt: (_ generation: Int?) async throws -> T?) async throws -> T {
		for _ in 1 ..< DirectoryIdCache.maxLookupAttempts {
			if let result = try await attempt(invalidationGeneration()) {
				return result
			}
		}
		guard let result = try await attempt(nil) else {
			preconditionFailure("An attempt that caches nothing returned no result")
		}
		return result
	}

	/// Returns `nil` once a write is refused because an invalidation ran since the generation was read. A `nil` generation caches nothing.
	private func verifiedDirectory(_ folder: Level, below ancestors: [Level], readDirId: DirIdReader, treatingAsMissing isMissing: (Error) -> Bool, generation: Int?) async throws -> VerifiedDirectory? {
		var containingDirIds = [Data()]
		for ancestor in ancestors {
			let markBeforeRead = latestMarkNumber()
			guard case let .directory(dirId) = try await readDirId(ancestor.path, containingDirIds[containingDirIds.count - 1]) else {
				try Task.checkCancellation()
				try invalidate(ancestor.path)
				throw CloudProviderError.itemNotFound
			}
			guard try addVerified(ancestor, dirId: dirId, confirmingMarksUpTo: markBeforeRead, containingDirIds: containingDirIds, generation: generation) else {
				return nil
			}
			containingDirIds.append(dirId)
		}
		let parentDirId = containingDirIds[containingDirIds.count - 1]
		let markBeforeRead = latestMarkNumber()
		let result: DirIdReadResult?
		do {
			result = try await readDirId(folder.path, parentDirId)
		} catch where isMissing(error) {
			result = nil
		}
		switch result {
		case let .directory(dirId):
			guard try addVerified(folder, dirId: dirId, confirmingMarksUpTo: markBeforeRead, containingDirIds: containingDirIds, generation: generation) else {
				return nil
			}
			return VerifiedDirectory(parentDirId: parentDirId, dirId: dirId, containingDirIdChain: containingDirIds)
		case .confirmedFile:
			try Task.checkCancellation()
			try invalidate(folder.path)
			throw CloudProviderError.itemTypeMismatch
		case nil:
			try Task.checkCancellation()
			return VerifiedDirectory(parentDirId: parentDirId, dirId: nil, containingDirIdChain: containingDirIds)
		}
	}

	/// Caches a dir ID that was just read from its dir file, after checking cancellation, the earlier and the current cached dir ID and the containing dir IDs as `verifiedDirectory` documents. Returns `false` without caching it if an invalidation ran since the generation was read. A `nil` generation caches nothing.
	private func addVerified(_ level: Level, dirId: Data, confirmingMarksUpTo markBeforeRead: Int, containingDirIds: [Data], generation: Int?) throws -> Bool {
		try Task.checkCancellation()
		if let cached = try get(level.path), cached != dirId {
			try invalidate(level.path)
			throw CloudProviderError.itemNotFound
		}
		try level.checkIsNotReplaced(by: dirId)
		guard !containingDirIds.contains(dirId) else {
			throw VaultFormatError.invalidDirectoryReference
		}
		guard let generation else {
			return true
		}
		return try addOrUpdate(level.path, dirId: dirId, confirmingMarksUpTo: markBeforeRead, unlessInvalidatedSince: generation) != nil
	}

	/// Returns the cached dir ID, whether the folder is marked or not.
	func get(_ cleartextPath: CloudPath) throws -> Data? {
		return try entry(at: cleartextPath)?.dirId
	}

	private func entry(at cleartextPath: CloudPath) throws -> CachedEntry? {
		return try inMemoryDB.read { db in
			try CachedEntry.fetchOne(db, key: key(cleartextPath))
		}
	}

	/// Returns the folders on the path from the root's child down, each expected to keep its cached dir ID if `comparingWithCachedDirIds` is set. It reads all of these dir IDs at once, so that they belong together.
	private func levels(along cleartextPath: CloudPath, comparingWithCachedDirIds: Bool) throws -> [Level] {
		var path = CloudPath.root
		let levels = cleartextPath.pathComponents.dropFirst().map { component in
			path = path.appendingPathComponent(component)
			return Level(path: path, expectedDirId: nil)
		}
		guard comparingWithCachedDirIds else {
			return levels
		}
		return try inMemoryDB.read { db in
			try levels.map { try Level(path: $0.path, expectedDirId: CachedEntry.fetchOne(db, key: key($0.path))?.dirId) }
		}
	}

	// MARK: - Marks

	/// Marks every cached folder directly below the folder, once a page of its listing arrived.
	func markSubfolders(of cleartextPath: CloudPath) throws {
		try mark(CachedEntry.filter(Column(CachedEntry.parentPathKey) == key(cleartextPath)))
	}

	/// Marks the folder itself, unless it is the root, whose dir ID never changes.
	func markFolder(_ cleartextPath: CloudPath) throws {
		guard cleartextPath != .root else {
			return
		}
		try mark(CachedEntry.filter(key: key(cleartextPath)))
	}

	private func mark(_ entries: QueryInterfaceRequest<CachedEntry>) throws {
		_ = try inMemoryDB.write { db in
			let mark = latestMark.withLock { latestMark in
				latestMark += 1
				return latestMark
			}
			return try entries.updateAll(db, Column(CachedEntry.markKey).set(to: mark))
		}
	}

	/// The number of the latest mark, which a read of a dir file takes before it begins, and a folder creation before it writes the dir file.
	func latestMarkNumber() -> Int {
		return latestMark.withLock { $0 }
	}

	// MARK: - Invalidation

	/// Removes the directory ID of the path and those of its descendants, and advances the generation.
	func invalidate(_ cleartextPath: CloudPath) throws {
		try inMemoryDB.write { db in
			try DirectoryIdCache.deleteSubtree(atKey: key(cleartextPath), in: db)
			advanceGeneration()
		}
	}

	/// Removes every path that maps to the dir ID, with its descendants, and advances the generation. The root's empty dir ID is ignored, so that the root always stays.
	func invalidate(dirId: Data) throws {
		guard !dirId.isEmpty else {
			return
		}
		try inMemoryDB.write { db in
			let paths = try String.fetchAll(db, CachedEntry.select(Column(CachedEntry.cleartextPathKey)).filter(Column(CachedEntry.dirIdKey) == dirId))
			for path in paths {
				try DirectoryIdCache.deleteSubtree(atKey: path, in: db)
			}
			advanceGeneration()
		}
	}

	/// Removes the row of a path whose folder turned out to be gone, and its descendants. Unlike `invalidate(_:)`, it advances the generation only if it removed anything.
	private func dropEntry(at cleartextPath: CloudPath) throws {
		try inMemoryDB.write { db in
			if try DirectoryIdCache.deleteSubtree(atKey: key(cleartextPath), in: db) > 0 {
				advanceGeneration()
			}
		}
	}

	/// Drops the row like `dropEntry(at:)` if it names another dir ID.
	private func dropEntry(at cleartextPath: CloudPath, unlessItNames dirId: Data) throws {
		try inMemoryDB.write { db in
			try dropEntry(CachedEntry.fetchOne(db, key: key(cleartextPath)), unlessItNames: dirId, in: db)
		}
	}

	private func dropEntry(_ entry: CachedEntry?, unlessItNames dirId: Data, in db: Database) throws {
		if let entry, entry.dirId != dirId {
			try DirectoryIdCache.deleteSubtree(atKey: entry.cleartextPath, in: db)
			advanceGeneration()
		}
	}

	/// The invalidation generation, which a folder creation reads before it resolves the parent of the folder that it caches.
	func invalidationGeneration() -> Int {
		return generation.withLock { $0 }
	}

	/**
	 Caches a dir ID that was just read or written, in the same write that checks the generation, and returns `nil` without caching it if an invalidation ran since the generation was read.

	 If the path holds another cached dir ID, e.g., of a folder that was replaced, the path and its descendants are invalidated first, whether the write is refused or not, because they were cached below that other directory. A refused write over the same or no cached dir ID changes nothing, so that a lookup's retry still finds the dir ID it compares a fresh read with.

	 - Parameter earlierMark: The number of the latest mark before the read of the dir file began, or before a created folder's dir file was written. A folder that was marked later still needs confirmation, also if a faster read confirmed it meanwhile, because another device can have replaced it since.
	 - Returns: The generation after the write, or `nil` if it was refused. A write that replaces another dir ID advances the generation itself, and the caller can go on with the new one, because nothing else was invalidated until then.
	 */
	@discardableResult
	func addOrUpdate(_ cleartextPath: CloudPath, dirId: Data, confirmingMarksUpTo earlierMark: Int, unlessInvalidatedSince generation: Int) throws -> Int? {
		return try inMemoryDB.write { db in
			let pathKey = key(cleartextPath)
			let isCurrent = invalidationGeneration() == generation
			let cached = try CachedEntry.fetchOne(db, key: pathKey)
			try dropEntry(cached, unlessItNames: dirId, in: db)
			guard isCurrent else {
				return nil
			}
			try CachedEntry(cleartextPath: pathKey, parentPath: key(cleartextPath.deletingLastPathComponent()), dirId: dirId, mark: cached?.mark ?? latestMarkNumber(), confirmedMark: earlierMark).save(db)
			return invalidationGeneration()
		}
	}

	/// Returns the number of removed rows.
	@discardableResult
	private static func deleteSubtree(atKey key: String, in db: Database) throws -> Int {
		return try CloudPathSubtree.deleteRows(from: CachedEntry.databaseTableName, pathColumn: CachedEntry.cleartextPathKey, path: key, in: db)
	}

	/// Called only inside a database write, see `generation`.
	private func advanceGeneration() {
		generation.withLock { $0 += 1 }
	}

	private func key(_ cleartextPath: CloudPath) -> String {
		return cleartextPath.path.nfcNormalized()
	}
}
