//
//  IdentifierCache.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 22.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import GRDB

/// An item of a provider that addresses its items by identifiers, which `IdentifierCache` keeps under its cloud path.
protocol IdentifierCacheItem: FetchableRecord, PersistableRecord, Equatable {
	associatedtype Identifier: DatabaseValueConvertible & Equatable

	/// The item of the root folder, which a new cache holds.
	static var rootItem: Self { get }
	/// The provider's error for a cache whose rows contradict each other or the service, so that an operation can't tell which item is at a path. A repeated operation starts from the rows that are cached by then.
	static var inconsistentCacheError: Error { get }
	var cloudPath: CloudPath { get }
	var identifier: Identifier { get }
	var itemType: CloudItemType { get }
	/// The type of what a request through the item reaches, e.g., a shortcut's target. It decides whether the item can hold items and whether it is listed, downloaded, deleted, moved or replaced as a file or as a folder. It defaults to `itemType`.
	var effectiveItemType: CloudItemType { get }
	/// Names the item that a delete, a move or an upload reported elsewhere acts on, so that the cache can find the item's rows at other paths and refuse a late response about it. Items with the same value count as one item, and they must share their `identifier`, because the cache finds an item's rows by identifier first.
	var changeIdentity: String { get }
	/// Adds the columns of the item's properties besides its cloud path, identifier and item type.
	static func addExtraColumns(to table: TableDefinition)
	/// Whether the item is the same as the other, so that the items cached below the other stay valid. It compares only what a request for a descendant goes through, never a value that changes with the item's content.
	func isSameItem(as other: Self) -> Bool
}

extension IdentifierCacheItem {
	static var databaseTableName: String {
		return "CachedEntries"
	}

	static var cloudPathKey: String {
		return "cloudPath"
	}

	static var identifierKey: String {
		return "identifier"
	}

	static var itemTypeKey: String {
		return "itemType"
	}

	static func addExtraColumns(to table: TableDefinition) {}

	var effectiveItemType: CloudItemType {
		return itemType
	}

	func isSameItem(as other: Self) -> Bool {
		return self == other
	}
}

/// Matches a cloud path and its descendants, comparing the paths literally and case-sensitively, so that no character of a path acts as a wildcard.
enum CloudPathSubtree {
	/// Deletes the rows of the path and its descendants and returns their number. It runs a cached statement with a constant text, because building and compiling the statement for every item of a large folder takes longer than running it.
	@discardableResult
	static func deleteRows(from table: String, pathColumn column: String, path: String, in db: Database) throws -> Int {
		// A descendant starts with `<base>/`, where `base` drops the root's slash. Under the column's default `BINARY` collation in a UTF-8 database, these are exactly the paths from `<base>/` up to, but excluding, `<base>0` (`0` is the byte after `/`). The column's index can search that range.
		let base = path == "/" ? "" : path
		let statement = try db.cachedStatement(sql: "DELETE FROM \(table) WHERE \(column) = ? OR (\(column) >= ? AND \(column) < ?)")
		try statement.execute(arguments: [path, base + "/", base + "0"])
		return db.changesCount
	}
}

extension DatabaseQueue {
	/// Creates a database file in the temporary directory. It is written without durability (`synchronous = OFF`), so it must never be reopened. The caller stores the temporary directory after the database (see `TemporaryDirectory`). The page cache is capped at 500 KiB.
	static func withoutDurability(in temporaryDirectory: TemporaryDirectory, named name: String) throws -> DatabaseQueue {
		var configuration = Configuration()
		// WAL, because a rollback journal is created and deleted for every commit, and a `MEMORY` journal would hold every page that a large transaction changes.
		configuration.journalMode = .wal
		let path = temporaryDirectory.url.appending(component: name, directoryHint: .notDirectory).path(percentEncoded: false)
		let dbQueue = try DatabaseQueue(path: path, configuration: configuration)
		// `synchronous` is set after opening, because GRDB's WAL setup sets it to `NORMAL`.
		try dbQueue.writeWithoutTransaction { db in
			try db.execute(sql: "PRAGMA synchronous = OFF")
			try db.execute(sql: "PRAGMA cache_size = -500")
		}
		return dbQueue
	}
}

/// A point in a cache's history of mutations. An operation takes it before it resolves anything, so that the cache can tell whether a mutation changed a path or an item since.
struct ChangeMark: Sendable {
	fileprivate let generation: Int64
}

/**
 Keeps the items of the paths that a provider resolved in a database file of its own, so that a large folder's items don't stay in memory. The file is deleted when the cache is released.

 A response can be processed long after its request was sent. A delete or move trusts the cached row without a request, so a row that a late response wrote could direct it at the wrong item. Each committed mutation therefore records what it changed. A delete or move records its paths and its item, also when its request fails, because the server may have applied it. An upload or folder creation records its path, and also its item if the response reports the item elsewhere. An upload that was refused because the file isn't the expected version records its path. A failed mutation in a folder that may be in the trash or gone records the paths of the folder and of all folders that contain it, except the root. A read's write is refused, and a mutation's commit leaves its path uncached, if the path or the item has a newer record than the `ChangeMark` that the operation took. The records outlive the rows, because invalidation deletes rows. They cover only the mutations of this cache's provider object.

 `commitLookup(of:found:replacing:ifStillBelow:unchangedSince:)` and `uncache(_:unchangedSince:)` correct rows that turned out to be outdated. They aren't mutations and record only a displaced folder (see `commitLookup`).
 */
final class IdentifierCache<Item: IdentifierCacheItem>: Sendable {
	/// What a guarded write of a read's response did.
	enum WriteOutcome {
		case refused
		case saved(replacing: Item?)

		var didSave: Bool {
			guard case .saved = self else {
				return false
			}
			return true
		}

		/// The item whose row the write replaced, or `nil` if there was none or the write was refused.
		var replacedItem: Item? {
			guard case let .saved(replacedItem) = self else {
				return nil
			}
			return replacedItem
		}
	}

	let dbQueue: DatabaseQueue
	/// Declared after the database, so that the database is closed before the folder is deleted.
	let temporaryDirectory: TemporaryDirectory

	convenience init() throws {
		try self.init(in: TemporaryDirectory())
	}

	init(in temporaryDirectory: TemporaryDirectory) throws {
		self.temporaryDirectory = temporaryDirectory
		self.dbQueue = try DatabaseQueue.withoutDurability(in: temporaryDirectory, named: "identifiers.sqlite")
		try dbQueue.write { db in
			try db.create(table: Item.databaseTableName) { table in
				table.column(Item.cloudPathKey, .text).notNull().primaryKey()
				table.column(Item.identifierKey, .text).notNull().indexed()
				table.column(Item.itemTypeKey, .text).notNull()
				Item.addExtraColumns(to: table)
			}
			// With `AUTOINCREMENT`, a key that `INSERT OR REPLACE` records again gets a higher generation than any before, even if its old row held the highest.
			try db.create(table: "ChangeRecords") { table in
				table.autoIncrementedPrimaryKey("generation")
				table.column("key", .text).notNull().unique()
			}
			try Item.rootItem.save(db)
		}
	}

	func get(_ cloudPath: CloudPath) -> Item? {
		try? dbQueue.read { db in
			return try cachedItem(at: cloudPath, in: db)
		}
	}

	/// Returns the item of the row at the path. It runs a cached statement, because `Item.fetchOne(_:key:)` builds and compiles a new one on every call, which takes longer than running it. A listing of a large folder reads a row for each of its items.
	private func cachedItem(at cloudPath: CloudPath, in db: Database) throws -> Item? {
		let statement = try db.cachedStatement(sql: "SELECT * FROM \(Item.databaseTableName) WHERE \(Item.cloudPathKey) = ?")
		return try Item.fetchOne(statement, arguments: [cloudPath])
	}

	/// Returns the mark of the latest change.
	func changeMark() throws -> ChangeMark {
		try dbQueue.read { db in
			try changeMark(in: db)
		}
	}

	/// Caches an item that a read found, unless the parent is no longer the item cached at its path and connected to the root (see `connectedItems(along:in:)`), a mutation changed the item's path or the item since the mark, or the item is a folder that was displaced since (see `commitLookup(of:found:replacing:ifStillBelow:unchangedSince:)`). A refusal leaves the row at the path as it is.
	@discardableResult
	func addOrUpdate(_ item: Item, ifStillBelow parentItem: Item, unchangedSince mark: ChangeMark) throws -> WriteOutcome {
		return try addOrUpdate([item], ifStillBelow: parentItem, unchangedSince: mark)[0]
	}

	/**
	 Caches items that a read found in the parent, in their order and each under the conditions of the overload for a single item. It runs one transaction and checks the parent once, because in a deep folder these two take most of the time of a single write.

	 - Returns: The outcome of each item, in the order of the items.
	 - Throws: An error of SQLite, after which none of the items is cached by this call.
	 */
	func addOrUpdate(_ items: [Item], ifStillBelow parentItem: Item, unchangedSince mark: ChangeMark) throws -> [WriteOutcome] {
		try dbQueue.write { db in
			// Both checks hold for all items, because saving an item changes no row of the parent or of a folder above it and records no change.
			guard try isConnected(parentItem, in: db) else {
				return items.map { _ in .refused }
			}
			let hasNewerChange = try changeMark(in: db).generation > mark.generation
			return try items.map { item in
				guard try !hasNewerChange || !hasChangedOrBeenDisplaced(item, since: mark, in: db) else {
					return .refused
				}
				return try .saved(replacing: save(item, in: db))
			}
		}
	}

	/**
	 Commits what a fresh lookup of a path found, because its cached row may be outdated. A found item is cached. If the lookup found nothing, the row at the path is removed with the rows below it.

	 It refuses and changes nothing
	 - if the parent is no longer connected (see `addOrUpdate(_:ifStillBelow:unchangedSince:)`),
	 - if a mutation changed the path or the found item since the mark, or the found item is a folder that was displaced since, or
	 - if the path's row is neither the one that was cached when the lookup was sent nor the found item. Otherwise an outdated "nothing" could remove a folder that another listing cached meanwhile, together with a file just uploaded into it.

	 If the row that was cached when the lookup was sent is a folder's and the lookup didn't find that folder, it records that the folder was displaced, also if another listing has replaced the row meanwhile. An older listing or lookup can then not write the folder back. `commitMutation` and `commitMove` ignore that record, because a running move of the same folder back to the path must still be cached.

	 It never records the path or a file, because a running upload to the path would then stay uncached. On pCloud, the uploaded file would thereby lose the row that protects it while listings still omit it.

	 - Parameter foundItem: The item that the lookup found at the path, or `nil` if it found nothing.
	 - Parameter cachedItem: The item that was cached at the path when the lookup was sent, or `nil` if there was none.
	 - Parameter parentItem: The folder that the lookup searched.
	 - Returns: Whether it committed the lookup.
	 */
	func commitLookup(of cloudPath: CloudPath, found foundItem: Item?, replacing cachedItem: Item?, ifStillBelow parentItem: Item, unchangedSince mark: ChangeMark) throws -> Bool {
		return try dbQueue.write { db in
			let currentItem = try self.cachedItem(at: cloudPath, in: db)
			guard Self.isSameRow(currentItem, foundItem) || Self.isSameRow(currentItem, cachedItem),
			      try isConnected(parentItem, in: db),
			      try !hasRecord(of: Self.recordKey(of: cloudPath), foundItem.map { Self.recordKey(of: $0) }, foundItem.map { Self.displacementKey(of: $0) }, since: mark, in: db) else {
				return false
			}
			if let foundItem {
				_ = try save(foundItem, in: db)
			} else {
				try deleteSubtree(of: cloudPath, in: db)
			}
			if let cachedItem, !Self.isSameRow(cachedItem, foundItem) {
				try recordDisplacement(of: cachedItem, in: db)
			}
			return true
		}
	}

	/// Removes the row at the item's path and the rows below it after a request showed that the item has left the path or is gone. It does nothing if another item is cached there or if a mutation changed the path since the mark. It also does nothing for the root, because every path resolves from its row. The item's rows at other paths stay. If the item is a folder, it records that the folder was displaced (see `commitLookup(of:found:replacing:ifStillBelow:unchangedSince:)`).
	func uncache(_ item: Item, unchangedSince mark: ChangeMark) throws {
		guard item.cloudPath != .root else {
			return
		}
		try dbQueue.write { db in
			guard let currentItem = try cachedItem(at: item.cloudPath, in: db), currentItem.isSameItem(as: item),
			      try !hasRecord(of: Self.recordKey(of: item.cloudPath), since: mark, in: db) else {
				return
			}
			try deleteSubtree(of: item.cloudPath, in: db)
			try recordDisplacement(of: currentItem, in: db)
		}
	}

	/// Commits an upload or a folder creation. If the parent is no longer connected (see `addOrUpdate(_:ifStillBelow:unchangedSince:)`), the row at the path stays. Otherwise it caches the item. If a mutation changed the item's path or the item since the mark, it leaves the path uncached instead, so that the next operation looks it up.
	func commitMutation(_ item: Item, ifStillBelow parentItem: Item, unchangedSince mark: ChangeMark) throws {
		try dbQueue.write { db in
			let savableItem = try hasChanged(item, since: mark, in: db) ? nil : item
			try commitTarget(savableItem, at: item.cloudPath, ifStillBelow: parentItem, in: db)
		}
	}

	/// Commits an upload whose response reports the item elsewhere than at its path, e.g., a file that another client renamed while its new version was uploaded. It removes every row of the item and leaves the path uncached if the parent is still connected (see `addOrUpdate(_:ifStillBelow:unchangedSince:)`).
	func commitMutation(ofItemThatLeft item: Item, ifStillBelow parentItem: Item) throws {
		try dbQueue.write { db in
			try retire(item, in: db)
			try commitTarget(nil, at: item.cloudPath, ifStillBelow: parentItem, in: db)
		}
	}

	/**
	 Commits a move after a successful response or a failed request. It removes every row of the moved item, the source path's row and the rows below them. If the response reports another item than the source, it removes that item's rows too. It caches the target item under the same conditions as `commitMutation(_:ifStillBelow:unchangedSince:)`.

	 - Parameter targetItem: The moved item at its target, or `nil` if the request failed, which leaves the target path uncached if its parent is still connected.
	 */
	func commitMove(of sourceItem: Item, to targetCloudPath: CloudPath, as targetItem: Item?, ifStillBelow targetParentItem: Item, unchangedSince mark: ChangeMark) throws {
		try dbQueue.write { db in
			// Read before the move's own records, which would refuse its target.
			let savableTargetItem = try targetItem.flatMap { try hasChanged($0, since: mark, in: db) ? nil : $0 }
			try retire(sourceItem, in: db)
			// Compared by bytes, as SQLite compares the keys and identifiers that `retire` reads.
			if let targetItem, !targetItem.changeIdentity.utf8.elementsEqual(sourceItem.changeIdentity.utf8) {
				try retire(targetItem, in: db)
			}
			try deleteSubtree(of: sourceItem.cloudPath, in: db)
			try recordChange(at: sourceItem.cloudPath, in: db)
			try commitTarget(savableTargetItem, at: targetCloudPath, ifStillBelow: targetParentItem, in: db)
		}
	}

	/// Caches the item at the path, or leaves the path uncached if there is no item. If the parent is no longer connected, it keeps the row at the path instead. It records the path either way, because the parent can return to its path, and a response older than this mutation must not be cached there then.
	private func commitTarget(_ savableItem: Item?, at cloudPath: CloudPath, ifStillBelow parentItem: Item, in db: Database) throws {
		if try isConnected(parentItem, in: db) {
			if let savableItem {
				_ = try save(savableItem, in: db)
			} else {
				try deleteSubtree(of: cloudPath, in: db)
			}
		}
		try recordChange(at: cloudPath, in: db)
	}

	/// Returns whether the item is still the item cached at its path and connected to the root (see `connectedItems(along:in:)`).
	func isConnected(_ item: Item) -> Bool {
		let isConnected = try? dbQueue.read { db in
			try self.isConnected(item, in: db)
		}
		return isConnected == true
	}

	private func isConnected(_ item: Item, in db: Database) throws -> Bool {
		return try connectedItem(at: item.cloudPath, in: db)?.isSameItem(as: item) == true
	}

	/// Returns the item of the path together with the item cached at its parent's path, read at once, or `nil` unless both are cached and connected to the root (see `connectedItems(along:in:)`).
	func itemWithParent(at cloudPath: CloudPath) -> (item: Item, parent: Item)? {
		guard let items = try? connectedItems(along: cloudPath), items.count >= 2, items.count == cloudPath.pathComponents.count else {
			return nil
		}
		return (items[items.count - 1], items[items.count - 2])
	}

	/// Returns the items cached along the path, starting at the root and stopping before the first path without a cached item or below an item that is no folder, where no item can have been found, so that each item is cached together with the items of all its ancestors, which are folders. A path that isn't `isResolvable` returns no items.
	private func connectedItems(along cloudPath: CloudPath, in db: Database) throws -> [Item] {
		guard cloudPath.isResolvable, let rootItem = try cachedItem(at: .root, in: db) else {
			return []
		}
		var items = [rootItem]
		var path = CloudPath.root
		for name in cloudPath.pathComponents.dropFirst() {
			guard items.last?.effectiveItemType == .folder else {
				break
			}
			path = path.appendingPathComponent(name)
			guard let item = try cachedItem(at: path, in: db) else {
				break
			}
			items.append(item)
		}
		return items
	}

	/// Reads the items like `connectedItems(along:in:)` at once.
	private func connectedItems(along cloudPath: CloudPath) throws -> [Item] {
		try dbQueue.read { db in
			try connectedItems(along: cloudPath, in: db)
		}
	}

	/// Reads the items like `connectedItems(along:in:)` and, if they don't reach the path, the mark for looking up the rest, in one read.
	private func connectedItemsWithMark(along cloudPath: CloudPath) throws -> (items: [Item], mark: ChangeMark?) {
		try dbQueue.read { db in
			let items = try connectedItems(along: cloudPath, in: db)
			return try (items, items.count < cloudPath.pathComponents.count ? changeMark(in: db) : nil)
		}
	}

	/// Returns the item cached at the path if it is connected to the root (see `connectedItems(along:in:)`).
	private func connectedItem(at cloudPath: CloudPath, in db: Database) throws -> Item? {
		let items = try connectedItems(along: cloudPath, in: db)
		return items.count == cloudPath.pathComponents.count ? items.last : nil
	}

	/// Whether both are the same item or both are missing.
	private static func isSameRow(_ item: Item?, _ otherItem: Item?) -> Bool {
		guard let item, let otherItem else {
			return item == nil && otherItem == nil
		}
		return item.isSameItem(as: otherItem)
	}

	/// Saves the item and returns the item that was cached at its path before, if any. Unless the same item was cached there, it removes the items below the path, because they weren't cached below this item, e.g., inside a shortcut's target.
	func save(_ item: Item, in db: Database) throws -> Item? {
		let replacedItem = try cachedItem(at: item.cloudPath, in: db)
		if let replacedItem, replacedItem.isSameItem(as: item) {
			try item.update(db)
		} else {
			try deleteSubtree(of: item.cloudPath, in: db)
			try item.insert(db)
		}
		return replacedItem
	}

	/// Commits a delete, also one whose request failed: removes every row of the item, the row at its path and the rows below them.
	func invalidate(_ item: Item) throws {
		try dbQueue.write { db in
			try retire(item, in: db)
			try deleteSubtree(of: item.cloudPath, in: db)
			try recordChange(at: item.cloudPath, in: db)
		}
	}

	/// Commits an upload that was refused because the file at the path isn't the expected version: removes the row at the path, whatever item it holds, and the rows below it. The item's rows at other paths stay. It does nothing for the root, because every path resolves from its row.
	func invalidatePath(_ cloudPath: CloudPath) throws {
		guard cloudPath != .root else {
			return
		}
		try dbQueue.write { db in
			try deleteSubtree(of: cloudPath, in: db)
			try recordChange(at: cloudPath, in: db)
		}
	}

	/// Commits a failed mutation after which a folder on the path may be in the trash or gone: removes the rows of the folder at the path, of all folders that contain it except the root, and of everything below them. It records a change of each of these folders' paths, because a listing that began before can still return such a folder, and its parent can be cached again by then.
	func invalidateFolders(along folderPath: CloudPath) throws {
		try dbQueue.write { db in
			var path = CloudPath.root
			for name in folderPath.pathComponents.dropFirst() {
				path = path.appendingPathComponent(name)
				try deleteSubtree(of: path, in: db)
				try recordChange(at: path, in: db)
			}
		}
	}

	/// Records a change of the item and removes its rows at any path, with the rows below them. It keeps the root's row, because every path resolves from it.
	private func retire(_ item: Item, in db: Database) throws {
		try recordChange(key: Self.recordKey(of: item), in: db)
		// The identifier can be shared by items of another identity, e.g., a pCloud file and folder.
		let rows = try Item.filter(Column(Item.identifierKey) == item.identifier).fetchAll(db)
		for row in rows where row.changeIdentity == item.changeIdentity && row.cloudPath != .root {
			try deleteSubtree(of: row.cloudPath, in: db)
		}
	}

	private func deleteSubtree(of cloudPath: CloudPath, in db: Database) throws {
		try CloudPathSubtree.deleteRows(from: Item.databaseTableName, pathColumn: Item.cloudPathKey, path: cloudPath.path, in: db)
	}

	// MARK: - Change Records

	private func changeMark(in db: Database) throws -> ChangeMark {
		let generation = try Int64.fetchOne(db.cachedStatement(sql: "SELECT MAX(generation) FROM ChangeRecords"))
		return ChangeMark(generation: generation ?? 0)
	}

	/// Whether a mutation changed the item's path or the item since the mark. It checks no ancestor, because every caller also requires the parent to be connected. Replacing or removing a row drops its subtree, so the parent stays connected only while each ancestor's row is the same item.
	private func hasChanged(_ item: Item, since mark: ChangeMark, in db: Database) throws -> Bool {
		return try hasRecord(of: Self.recordKey(of: item.cloudPath), Self.recordKey(of: item), since: mark, in: db)
	}

	/// Whether `hasChanged(_:since:in:)` holds for the item or its row was displaced as a folder's since the mark. One statement answers both, because a listing asks for each of its items.
	private func hasChangedOrBeenDisplaced(_ item: Item, since mark: ChangeMark, in db: Database) throws -> Bool {
		return try hasRecord(of: Self.recordKey(of: item.cloudPath), Self.recordKey(of: item), Self.displacementKey(of: item), since: mark, in: db)
	}

	/// Whether any of the keys has a record newer than the mark. A missing key is bound as `NULL`, which matches no record, so that the text of the cached statement stays constant.
	private func hasRecord(of key: String, _ secondKey: String? = nil, _ thirdKey: String? = nil, since mark: ChangeMark, in db: Database) throws -> Bool {
		let arguments: StatementArguments = [key, secondKey, thirdKey, mark.generation]
		return try Bool.fetchOne(db.cachedStatement(sql: "SELECT EXISTS(SELECT 1 FROM ChangeRecords WHERE key IN (?, ?, ?) AND generation > ?)"), arguments: arguments) ?? false
	}

	private func recordChange(at cloudPath: CloudPath, in db: Database) throws {
		try recordChange(key: Self.recordKey(of: cloudPath), in: db)
	}

	/// Records that the item has left the path of its row, if the item is a folder.
	private func recordDisplacement(of item: Item, in db: Database) throws {
		if item.effectiveItemType == .folder {
			try recordChange(key: Self.displacementKey(of: item), in: db)
		}
	}

	private func recordChange(key: String, in db: Database) throws {
		try db.execute(sql: "INSERT OR REPLACE INTO ChangeRecords (key) VALUES (?)", arguments: [key])
	}

	private static func recordKey(of cloudPath: CloudPath) -> String {
		return "path:\(cloudPath.path)"
	}

	private static func recordKey(of item: Item) -> String {
		return "item:\(item.changeIdentity)"
	}

	private static func displacementKey(of item: Item) -> String {
		return "displaced:\(item.changeIdentity)"
	}

	// MARK: - Path Resolution

	/**
	 Returns the item of the path, starting at the deepest item cached along it that is connected to the root (see `connectedItems(along:in:)`) and looking up each further component in its parent folder. It caches each item it looked up through `addOrUpdate(_:ifStillBelow:unchangedSince:)`, with a mark taken before the first lookup.

	 If that write is refused, it starts over once from the deepest connected item with a new mark, because a caller uses the returned item without another check. If that happens again, it throws `Item.inconsistentCacheError`.

	 A path that isn't `isResolvable` throws `CloudProviderError.invalidPath` without a lookup.

	 - Parameter lookUpChild: Returns the item of the given name in the given folder, or throws `CloudProviderError.itemNotFound`.
	 */
	func resolvePath(forItemAt cloudPath: CloudPath, lookUpChild: (_ name: String, _ parentItem: Item) async throws -> Item) async throws -> Item {
		try cloudPath.checkResolvable()
		for _ in 0 ..< 2 {
			if let item = try await attemptToResolvePath(forItemAt: cloudPath, lookUpChild: lookUpChild) {
				return item
			}
		}
		throw Item.inconsistentCacheError
	}

	/// Resolves the path like `resolvePath(forItemAt:lookUpChild:)`, or returns `nil` if the write of a looked-up item was refused.
	private func attemptToResolvePath(forItemAt cloudPath: CloudPath, lookUpChild: (_ name: String, _ parentItem: Item) async throws -> Item) async throws -> Item? {
		let (connectedItems, mark) = try connectedItemsWithMark(along: cloudPath)
		guard var item = connectedItems.last else {
			throw Item.inconsistentCacheError
		}
		guard let mark else {
			return item
		}
		for name in cloudPath.pathComponents.dropFirst(connectedItems.count) {
			try Task.checkCancellation()
			let childItem = try await lookUpChild(name, item)
			guard try addOrUpdate(childItem, ifStillBelow: item, unchangedSince: mark).didSave else {
				return nil
			}
			item = childItem
		}
		return item
	}

	/// Returns the item of the path's parent folder, or throws `CloudProviderError.parentFolderDoesNotExist` if a folder on its path doesn't exist. A path that isn't `isResolvable` throws `CloudProviderError.invalidPath`. It is checked before its last component is removed, because the removal standardizes what remains.
	func resolveParentPath(forItemAt cloudPath: CloudPath, lookUpChild: (_ name: String, _ parentItem: Item) async throws -> Item) async throws -> Item {
		try cloudPath.checkResolvable()
		do {
			return try await resolvePath(forItemAt: cloudPath.deletingLastPathComponent(), lookUpChild: lookUpChild)
		} catch CloudProviderError.itemNotFound {
			throw CloudProviderError.parentFolderDoesNotExist
		}
	}
}
