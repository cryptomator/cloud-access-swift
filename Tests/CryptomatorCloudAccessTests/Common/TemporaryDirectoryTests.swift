//
//  TemporaryDirectoryTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 22.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	struct TemporaryDirectoryTests {
		@Test
		func identifierCacheReleasesDatabaseBeforeFolderIsDeleted() throws {
			let observer = DatabaseObserver()
			var cache: IdentifierCache<PCloudItem>? = try IdentifierCache<PCloudItem>(in: observer.makeTemporaryDirectory())
			observer.database = cache?.dbQueue
			#expect(observer.database != nil)

			cache = nil
			#expect(observer.wasReleasedBeforeDeletion == true)
		}

		@Test
		func directoryContentCacheReleasesDatabaseBeforeFolderIsDeleted() throws {
			let observer = DatabaseObserver()
			var cache: DirectoryContentDBCache? = try DirectoryContentDBCache(in: observer.makeTemporaryDirectory(), maxPageSize: 1)
			observer.database = cache?.dbWriter
			#expect(observer.database != nil)

			cache = nil
			#expect(observer.wasReleasedBeforeDeletion == true)
		}

		@Test
		func copyOfDirectoryContentCacheKeepsFolder() throws {
			var cache: DirectoryContentDBCache? = try DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: 1)
			let url = try #require(cache?.temporaryDirectory.url)
			var copy = cache

			cache = nil
			#expect(FileManager.default.fileExists(atPath: url.path))
			#expect(copy != nil)
			copy = nil
			#expect(!FileManager.default.fileExists(atPath: url.path))
		}
	}
}

/// Records whether the database was already released, and so closed, when its folder was about to be deleted.
///
/// `@unchecked Sendable`: each test sets the database and releases the cache on one thread, and the release runs `willDelete` synchronously on it.
private final class DatabaseObserver: @unchecked Sendable {
	weak var database: AnyObject?
	private(set) var wasReleasedBeforeDeletion: Bool?

	func makeTemporaryDirectory() throws -> TemporaryDirectory {
		return try TemporaryDirectory(events: .init(willDelete: { self.wasReleasedBeforeDeletion = self.database == nil }))
	}
}
