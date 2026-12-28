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

/// Forwards to a cache, and runs a hook before each save with the number of saves so far, this one included. A listing saves each element on its own, so that a test can act between two elements.
final class SaveCountingDirectoryContentCache: DirectoryContentCache {
	let cache: DirectoryContentDBCache
	let maxElementsPerSave = 1
	private let saves = OSAllocatedUnfairLock(initialState: 0)
	private let onSave: @Sendable (_ count: Int) -> Void

	var saveCount: Int {
		return saves.withLock { $0 }
	}

	init(cache: DirectoryContentDBCache, onSave: @escaping @Sendable (_ count: Int) -> Void = { _ in /* Nothing observes the saves. */ }) {
		self.cache = cache
		self.onSave = onSave
	}

	func save(_ elements: [CloudItemMetadata], in snapshot: DirectoryContentSnapshot, startingAt index: Int64) throws {
		let count = saves.withLock {
			$0 += 1
			return $0
		}
		onSave(count)
		try cache.save(elements, in: snapshot, startingAt: index)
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
