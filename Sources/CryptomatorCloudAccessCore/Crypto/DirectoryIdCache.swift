//
//  DirectoryIdCache.swift
//  CryptomatorCloudAccessCore
//
//  Created by Sebastian Stenzel on 15.05.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation
import GRDB
import os

private struct CachedEntry: Decodable, FetchableRecord, TableRecord {
	static let databaseTableName = "entries"
	static let cleartextPathKey = "cleartextPath"
	static let dirIdKey = "dirId"
	let cleartextPath: String
	let dirId: Data
}

extension CachedEntry: PersistableRecord {
	func encode(to container: inout PersistenceContainer) throws {
		container[CachedEntry.cleartextPathKey] = cleartextPath
		container[CachedEntry.dirIdKey] = dirId
	}
}

/**
 Caches the dir IDs of cleartext paths. It keys a path by its NFC form, because the cryptor encrypts a name in that form, so canonically equivalent spellings of a path name the same folder.

 `invalidate(dirId:)` advances a cleanup generation, which path invalidations don't. A lookup that started before a cleanup caches nothing and resolves its path again. A mutation that read the generation (`cleanupGeneration()`) before resolving its parent caches nothing either (`addOrUpdate(_:dirId:unlessCleanedUpSince:)`). So neither can cache a path that the cleanup removed, e.g., the source of a move whose leftover reference was just deleted, or a folder below it.
 */
final class DirectoryIdCache: Sendable {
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
	/// Advanced, and compared before a row is saved, only inside the database's serialized writes, so that a guarded save can't interleave with a cleanup. An operation reads its snapshot outside them, through `cleanupGeneration()`.
	private let generation = OSAllocatedUnfairLock(initialState: 0)

	init() throws {
		self.inMemoryDB = try DatabaseQueue()
		try inMemoryDB.write { db in
			try db.create(table: CachedEntry.databaseTableName) { table in
				table.column(CachedEntry.cleartextPathKey, .text).notNull().primaryKey()
				table.column(CachedEntry.dirIdKey, .blob).notNull()
			}
			try CachedEntry(cleartextPath: "/", dirId: Data([])).save(db)
		}
	}

	/**
	 Returns the folder's cached dir ID, or else what `onMiss` finds at the folder's path in its parent's directory, which can be a confirmed file. Only a dir ID is cached.

	 - Throws: `CloudProviderError.itemNotFound` if `onMiss` confirms a file at an ancestor's path. `CloudProviderError.invalidPath` if the path isn't `isResolvable` (e.g., `/..`). Any error of `onMiss` unchanged.
	 */
	func get(_ cleartextPath: CloudPath, onMiss: @Sendable (_ cleartextPath: CloudPath, _ parentDirId: Data) async throws -> DirIdReadResult) async throws -> DirIdReadResult {
		try cleartextPath.checkResolvable()
		return try await retryingAfterCleanup { try await self.get(cleartextPath, onMiss: onMiss, generation: $0) }
	}

	/// Returns `nil` if a cleanup ran since the generation was read, without caching anything from then on.
	private func get(_ cleartextPath: CloudPath, onMiss: @Sendable (_ cleartextPath: CloudPath, _ parentDirId: Data) async throws -> DirIdReadResult, generation: Int) async throws -> DirIdReadResult? {
		if let cached = try get(cleartextPath) {
			return .directory(cached)
		}
		guard let parentResult = try await get(cleartextPath.deletingLastPathComponent(), onMiss: onMiss, generation: generation) else {
			return nil
		}
		guard case let .directory(parentDirId) = parentResult else {
			throw CloudProviderError.itemNotFound
		}
		let result = try await onMiss(cleartextPath, parentDirId)
		if case let .directory(dirId) = result, try !addOrUpdate(cleartextPath, dirId: dirId, unlessCleanedUpSince: generation) {
			return nil
		}
		return result
	}

	/**
	 Reads the dir IDs of a folder and of its ancestors from their dir files, bypassing this cache, and checks each against the cached one and against the dir IDs of the folders that contain it before caching it. A caller thereby learns when a dir file names a different directory than the cached one, e.g., after another device moved the folder away and created a new one at its path. A provider that resolves paths through cached item IDs can still read a moved dir file, though.

	 Cancellation is checked after each read, so that a call cancelled during a read throws without changing the cache, even if the read succeeded, and a caller can commit right after it returns.

	 - Parameter isMissing: Whether an error of reading the folder's own dir file means that the folder has none, e.g., because it's gone.
	 - Throws: `CloudProviderError.itemNotFound` if the cache holds another dir ID for a path, or if a read confirms a file at an ancestor's path. That path and its descendants are invalidated first, so that the caller looks the folder up again. `CloudProviderError.itemTypeMismatch` if a read confirms a file at the folder's own path, after invalidating the path and its descendants. `VaultFormatError.invalidDirectoryReference` if a dir ID repeats the root's or an ancestor's, or if the path is the root. `CloudProviderError.invalidPath` if the path isn't `isResolvable` (e.g., `/..`). Any other error of a read unchanged, e.g., `CloudProviderError.itemNotFound` for a missing ancestor's dir file.
	 */
	func verifiedDirectory(_ cleartextPath: CloudPath, readDirId: @Sendable (_ cleartextPath: CloudPath, _ parentDirId: Data) async throws -> DirIdReadResult, treatingAsMissing isMissing: (Error) -> Bool) async throws -> VerifiedDirectory {
		try cleartextPath.checkResolvable()
		guard cleartextPath != .root else {
			throw VaultFormatError.invalidDirectoryReference
		}
		return try await retryingAfterCleanup { try await self.verifiedDirectory(cleartextPath, readDirId: readDirId, treatingAsMissing: isMissing, generation: $0) }
	}

	/// Runs the attempt with the current cleanup generation until it returns a result, i.e., until no cleanup ran during an attempt.
	private func retryingAfterCleanup<T>(_ attempt: (_ generation: Int) async throws -> T?) async throws -> T {
		while true {
			if let result = try await attempt(cleanupGeneration()) {
				return result
			}
		}
	}

	/// Returns `nil` if a cleanup ran since the generation was read, without caching anything from then on.
	private func verifiedDirectory(_ cleartextPath: CloudPath, readDirId: @Sendable (_ cleartextPath: CloudPath, _ parentDirId: Data) async throws -> DirIdReadResult, treatingAsMissing isMissing: (Error) -> Bool, generation: Int) async throws -> VerifiedDirectory? {
		var containingDirIds = [Data()]
		var ancestorPath = CloudPath.root
		for component in cleartextPath.pathComponents.dropFirst().dropLast() {
			ancestorPath = ancestorPath.appendingPathComponent(component)
			guard case let .directory(dirId) = try await readDirId(ancestorPath, containingDirIds[containingDirIds.count - 1]) else {
				try Task.checkCancellation()
				try invalidate(ancestorPath)
				throw CloudProviderError.itemNotFound
			}
			guard try addVerified(ancestorPath, dirId: dirId, containingDirIds: containingDirIds, generation: generation) else {
				return nil
			}
			containingDirIds.append(dirId)
		}
		let parentDirId = containingDirIds[containingDirIds.count - 1]
		let result: DirIdReadResult?
		do {
			result = try await readDirId(cleartextPath, parentDirId)
		} catch where isMissing(error) {
			result = nil
		}
		switch result {
		case let .directory(dirId):
			guard try addVerified(cleartextPath, dirId: dirId, containingDirIds: containingDirIds, generation: generation) else {
				return nil
			}
			return VerifiedDirectory(parentDirId: parentDirId, dirId: dirId, containingDirIdChain: containingDirIds)
		case .confirmedFile:
			try Task.checkCancellation()
			try invalidate(cleartextPath)
			throw CloudProviderError.itemTypeMismatch
		case nil:
			try Task.checkCancellation()
			return VerifiedDirectory(parentDirId: parentDirId, dirId: nil, containingDirIdChain: containingDirIds)
		}
	}

	/// Caches a dir ID that was just read from its dir file, after checking cancellation, the cached dir ID and the containing dir IDs as `verifiedDirectory` documents. Returns `false` without caching it if a cleanup ran since the generation was read.
	private func addVerified(_ cleartextPath: CloudPath, dirId: Data, containingDirIds: [Data], generation: Int) throws -> Bool {
		try Task.checkCancellation()
		if let cached = try get(cleartextPath), cached != dirId {
			try invalidate(cleartextPath)
			throw CloudProviderError.itemNotFound
		}
		guard !containingDirIds.contains(dirId) else {
			throw VaultFormatError.invalidDirectoryReference
		}
		return try addOrUpdate(cleartextPath, dirId: dirId, unlessCleanedUpSince: generation)
	}

	func get(_ cleartextPath: CloudPath) throws -> Data? {
		let entry: CachedEntry? = try inMemoryDB.read { db in
			return try CachedEntry.fetchOne(db, key: key(cleartextPath))
		}
		return entry?.dirId
	}

	/// Removes the directory ID of the path and those of its descendants.
	func invalidate(_ cleartextPath: CloudPath) throws {
		try inMemoryDB.write { db in
			try DirectoryIdCache.deleteSubtree(atKey: key(cleartextPath), in: db)
		}
	}

	/// Removes every path that maps to the dir ID, with its descendants, and advances the cleanup generation, so that a lookup that is still running caches none of them again. The root's empty dir ID is ignored, so that the root always stays.
	func invalidate(dirId: Data) throws {
		guard !dirId.isEmpty else {
			return
		}
		try inMemoryDB.write { db in
			let paths = try String.fetchAll(db, CachedEntry.select(Column(CachedEntry.cleartextPathKey)).filter(Column(CachedEntry.dirIdKey) == dirId))
			for path in paths {
				try DirectoryIdCache.deleteSubtree(atKey: path, in: db)
			}
			generation.withLock { $0 += 1 }
		}
	}

	/// The cleanup generation, which a mutation reads before it resolves the parent of a folder that it caches.
	func cleanupGeneration() -> Int {
		return generation.withLock { $0 }
	}

	/**
	 Caches the dir ID in the same write that checks the cleanup generation, and returns `false` without caching it if a cleanup ran since the generation was read.

	 If the path holds another cached dir ID, e.g., of a folder that was replaced, the path and its descendants are removed first, whether the write is refused or not, because they were cached below that other directory. A refused write over the same or no cached dir ID changes nothing, so that a lookup's retry still finds the dir ID it compares a fresh read with.
	 */
	@discardableResult
	func addOrUpdate(_ cleartextPath: CloudPath, dirId: Data, unlessCleanedUpSince generation: Int) throws -> Bool {
		return try inMemoryDB.write { db in
			let pathKey = key(cleartextPath)
			if let cached = try CachedEntry.fetchOne(db, key: pathKey), cached.dirId != dirId {
				try DirectoryIdCache.deleteSubtree(atKey: pathKey, in: db)
			}
			guard cleanupGeneration() == generation else {
				return false
			}
			try CachedEntry(cleartextPath: pathKey, dirId: dirId).save(db)
			return true
		}
	}

	private static func deleteSubtree(atKey key: String, in db: Database) throws {
		_ = try CachedEntry.filter(CloudPathSubtree.condition(Column(CachedEntry.cleartextPathKey), path: key)).deleteAll(db)
	}

	private func key(_ cleartextPath: CloudPath) -> String {
		return cleartextPath.path.precomposedStringWithCanonicalMapping
	}
}
