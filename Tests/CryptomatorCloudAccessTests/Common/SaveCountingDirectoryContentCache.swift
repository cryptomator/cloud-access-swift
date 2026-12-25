//
//  SaveCountingDirectoryContentCache.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import os
@testable import CryptomatorCloudAccessCore

/// Forwards to a cache, and runs a hook before each save with the number of saves so far, this one included.
final class SaveCountingDirectoryContentCache: DirectoryContentCache {
	let cache: DirectoryContentDBCache
	private let saves = OSAllocatedUnfairLock(initialState: 0)
	private let onSave: @Sendable (_ count: Int) -> Void

	var saveCount: Int {
		return saves.withLock { $0 }
	}

	init(cache: DirectoryContentDBCache, onSave: @escaping @Sendable (_ count: Int) -> Void) {
		self.cache = cache
		self.onSave = onSave
	}

	func save(_ element: CloudItemMetadata, in snapshot: DirectoryContentSnapshot, index: Int64) throws {
		let count = saves.withLock {
			$0 += 1
			return $0
		}
		onSave(count)
		try cache.save(element, in: snapshot, index: index)
	}

	func discard(_ snapshot: DirectoryContentSnapshot) throws {
		try cache.discard(snapshot)
	}

	func publish(_ snapshot: DirectoryContentSnapshot) throws -> CloudItemList {
		return try cache.publish(snapshot)
	}

	func getPage(for folderPath: CloudPath, pageToken: String) throws -> CloudItemList {
		return try cache.getPage(for: folderPath, pageToken: pageToken)
	}
}
