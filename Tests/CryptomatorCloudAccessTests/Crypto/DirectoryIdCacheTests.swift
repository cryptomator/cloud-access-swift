//
//  DirectoryIdCacheTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Sebastian Stenzel on 15.05.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension DirectoryIdCache {
	/// Seeds the cache for a test, through the guarded write that production code uses.
	func addOrUpdate(_ cleartextPath: CloudPath, dirId: Data) throws {
		try addOrUpdate(cleartextPath, dirId: dirId, unlessInvalidatedSince: invalidationGeneration())
	}
}

/// An invalidation that a lookup of `/old` can race while its read, which returns the dir ID `moved`, is held. `dirId` runs it as a cleanup does, and `path` as a move of `/old` does.
enum RacingInvalidation: CaseIterable, CustomTestStringConvertible {
	case dirId
	case path

	var testDescription: String {
		return "\(self)"
	}

	func run(on cache: DirectoryIdCache) throws {
		switch self {
		case .dirId:
			try cache.invalidate(dirId: Data("moved".utf8))
		case .path:
			try cache.invalidate(CloudPath("/old"))
		}
	}
}

extension UnitTests {
	struct DirectoryIdCacheTests {
		let cache: DirectoryIdCache

		init() throws {
			self.cache = try DirectoryIdCache()
		}

		@Test
		func containsRootPath() throws {
			let path = CloudPath("/")

			#expect(try Data([]) == cache.get(path))
		}

		@Test
		func testGet() throws {
			let path = CloudPath("/foo/bar")
			let dirId = Data("foobar".utf8)

			try cache.addOrUpdate(path, dirId: dirId)

			#expect(try dirId == cache.get(path))
		}

		@Test(arguments: ["/..", "one/two"])
		func getOfPathThatNeverReachesRootThrowsInvalidPathWithoutLookup(path: String) async throws {
			let lookups = OSAllocatedUnfairLock(initialState: 0)
			await #expect(throws: CloudProviderError.invalidPath) {
				_ = try await cache.get(CloudPath(path), onMiss: { _, _ in
					lookups.withLock { $0 += 1 }
					return .directory(Data("ID".utf8))
				})
			}
			#expect(lookups.withLock { $0 } == 0)
		}

		@Test
		func testInvalidate() throws {
			let path = CloudPath("/foo")
			let subPath1 = CloudPath("/foo/bar")
			let subPath2 = CloudPath("/foo/baz")
			let siblingPath = CloudPath("/bar/foo")
			let dirId = Data("foobar".utf8)

			try cache.addOrUpdate(path, dirId: dirId)
			try cache.addOrUpdate(subPath1, dirId: dirId)
			try cache.addOrUpdate(subPath2, dirId: dirId)
			try cache.addOrUpdate(siblingPath, dirId: dirId)
			try cache.invalidate(path)

			#expect(try cache.get(path) == nil)
			#expect(try cache.get(subPath1) == nil)
			#expect(try cache.get(subPath2) == nil)
			#expect(try dirId == cache.get(siblingPath))
		}

		@Test
		func invalidateMatchesPathsLiterally() throws {
			let dirId = Data("foobar".utf8)
			let cases: [(invalidated: String, kept: [String])] = [
				("/a", ["/ab", "/A/x", "/a_b", "/a.", "/a0"]),
				("/a_b", ["/aXb/x"]),
				("/a%", ["/abc"])
			]
			for (invalidated, kept) in cases {
				let cache = try DirectoryIdCache()
				for path in [invalidated, invalidated + "/x"] + kept {
					try cache.addOrUpdate(CloudPath(path), dirId: dirId)
				}

				try cache.invalidate(CloudPath(invalidated))

				#expect(try cache.get(CloudPath(invalidated)) == nil, "\(invalidated)")
				#expect(try cache.get(CloudPath(invalidated + "/x")) == nil, "\(invalidated)")
				for path in kept {
					#expect(try dirId == cache.get(CloudPath(path)), "\(path) after invalidating \(invalidated)")
				}
			}
		}

		@Test
		func invalidateDirIdRemovesEveryPathThatMapsToItWithDescendants() async throws {
			let dirId = Data("moved".utf8)
			try cache.addOrUpdate(CloudPath("/old"), dirId: dirId)
			try cache.addOrUpdate(CloudPath("/old/sub"), dirId: Data("sub".utf8))
			try cache.addOrUpdate(CloudPath("/new"), dirId: dirId)
			try cache.addOrUpdate(CloudPath("/other"), dirId: Data("other".utf8))

			try cache.invalidate(dirId: dirId)

			#expect(try cache.get(CloudPath("/old")) == nil)
			#expect(try cache.get(CloudPath("/old/sub")) == nil)
			#expect(try cache.get(CloudPath("/new")) == nil)
			#expect(try Data("other".utf8) == cache.get(CloudPath("/other")))
			#expect(try Data() == cache.get(.root))
			let result = try await cache.get(CloudPath("/one"), onMiss: { _, parentDirId in .directory(parentDirId + Data("ONE".utf8)) })
			#expect(result == .directory(Data("ONE".utf8)))
		}

		/// The root's empty dir ID is never removed, because every lookup starts from it.
		@Test
		func invalidateEmptyDirIdKeepsRoot() throws {
			try cache.invalidate(dirId: Data())
			#expect(try Data() == cache.get(.root))
		}

		/// A lookup whose read is suspended across an invalidation caches nothing from its first read, resolves its path again and caches the fresh result.
		@Test(arguments: RacingInvalidation.allCases)
		func getRacingInvalidationCachesOnlyFreshResult(invalidation: RacingInvalidation) async throws {
			let cache: DirectoryIdCache = cache
			let held = TestSignal("lookup holds its read")
			let released = TestSignal("invalidation is done")
			let misses = OSAllocatedUnfairLock(initialState: 0)
			let lookup = Task {
				try await cache.get(CloudPath("/old"), onMiss: { _, _ in
					let miss = misses.withLock { count in
						count += 1
						return count
					}
					guard miss == 1 else {
						return .directory(Data("fresh".utf8))
					}
					held.fulfill()
					await released.wait()
					return .directory(Data("moved".utf8))
				})
			}
			await held.wait()
			try await releasingOnError(lookup, by: released) {
				try invalidation.run(on: cache)
			}
			released.fulfill()
			#expect(try await cancellingValue(of: lookup) == .directory(Data("fresh".utf8)))
			#expect(misses.withLock { $0 } == 2)
			#expect(try Data("fresh".utf8) == cache.get(CloudPath("/old")))
		}

		/// A write refused after a cleanup also drops the dir ID cached at its path before, which may be stale, e.g., after the folder was replaced.
		@Test
		func addOrUpdateRefusedAfterCleanupDropsCachedPath() throws {
			try cache.addOrUpdate(CloudPath("/P"), dirId: Data("old".utf8))
			try cache.addOrUpdate(CloudPath("/P/sub"), dirId: Data("sub".utf8))
			#expect(try cache.get(CloudPath("/P")) == Data("old".utf8))
			let generation = cache.invalidationGeneration()
			try cache.invalidate(dirId: Data("other".utf8))
			#expect(try !cache.addOrUpdate(CloudPath("/P"), dirId: Data("new".utf8), unlessInvalidatedSince: generation))
			#expect(try cache.get(CloudPath("/P")) == nil)
			#expect(try cache.get(CloudPath("/P/sub")) == nil)
		}

		/// A write refused over the dir ID that is cached already changes nothing, so that a retry still finds the dir IDs it compares fresh reads with.
		@Test
		func addOrUpdateRefusedOverSameDirIdKeepsCachedPaths() throws {
			try cache.addOrUpdate(CloudPath("/P"), dirId: Data("same".utf8))
			try cache.addOrUpdate(CloudPath("/P/sub"), dirId: Data("sub".utf8))
			let generation = cache.invalidationGeneration()
			try cache.invalidate(dirId: Data("other".utf8))
			#expect(try !cache.addOrUpdate(CloudPath("/P"), dirId: Data("same".utf8), unlessInvalidatedSince: generation))
			#expect(try cache.get(CloudPath("/P")) == Data("same".utf8))
			#expect(try cache.get(CloudPath("/P/sub")) == Data("sub".utf8))
		}

		/// A cleanup during a verification makes it read again from the root. The retry still compares the folder's fresh dir ID with the cached one, so a folder that was replaced meanwhile is reported as gone.
		@Test
		func verifiedDirectoryRetriedAfterCleanupDetectsReplacedFolder() async throws {
			let cache: DirectoryIdCache = cache
			try cache.addOrUpdate(CloudPath("/A"), dirId: Data("a".utf8))
			try cache.addOrUpdate(CloudPath("/A/P"), dirId: Data("x".utf8))
			let ancestorReads = OSAllocatedUnfairLock(initialState: 0)
			await #expect(throws: CloudProviderError.itemNotFound) {
				try await cache.verifiedDirectory(CloudPath("/A/P"), readDirId: { cleartextPath, _ in
					guard cleartextPath == CloudPath("/A") else {
						return .directory(Data("y".utf8))
					}
					if ancestorReads.withLock({ count in
						count += 1
						return count == 1
					}) {
						try cache.invalidate(dirId: Data("other".utf8))
					}
					return .directory(Data("a".utf8))
				}, treatingAsMissing: { _ in false })
			}
			#expect(ancestorReads.withLock { $0 } == 2)
		}

		/// A write that replaces another cached dir ID drops the descendants cached below that other directory.
		@Test
		func addOrUpdateReplacingDirIdDropsDescendants() throws {
			try cache.addOrUpdate(CloudPath("/P"), dirId: Data("old".utf8))
			try cache.addOrUpdate(CloudPath("/P/sub"), dirId: Data("sub".utf8))
			#expect(try cache.addOrUpdate(CloudPath("/P"), dirId: Data("new".utf8), unlessInvalidatedSince: cache.invalidationGeneration()))
			#expect(try cache.get(CloudPath("/P")) == Data("new".utf8))
			#expect(try cache.get(CloudPath("/P/sub")) == nil)
		}

		/// A write that replaces another cached dir ID refuses the writes of operations that read the generation before it, because they may have resolved a path below the replaced folder.
		@Test
		func addOrUpdateReplacingDirIdRefusesWritesMarkedBefore() throws {
			try cache.addOrUpdate(CloudPath("/P"), dirId: Data("old".utf8))
			let generation = cache.invalidationGeneration()
			#expect(try cache.addOrUpdate(CloudPath("/P"), dirId: Data("new".utf8), unlessInvalidatedSince: generation))
			#expect(try !cache.addOrUpdate(CloudPath("/P/sub"), dirId: Data("sub".utf8), unlessInvalidatedSince: generation))
			#expect(try cache.get(CloudPath("/P/sub")) == nil)
		}

		/// A lookup whose writes an invalidation elsewhere refuses on every attempt returns its last read uncached, so that a stream of invalidations can't make it read again without end.
		@Test
		func getRefusedOnEveryAttemptReturnsLastReadUncached() async throws {
			let cache: DirectoryIdCache = cache
			let misses = OSAllocatedUnfairLock(initialState: 0)
			let result = try await cache.get(CloudPath("/old"), onMiss: { _, _ in
				misses.withLock { $0 += 1 }
				try cache.invalidate(CloudPath("/elsewhere"))
				return .directory(Data("fresh".utf8))
			})
			#expect(result == .directory(Data("fresh".utf8)))
			#expect(misses.withLock { $0 } == 3)
			#expect(try cache.get(CloudPath("/old")) == nil)
		}

		/// A verification whose writes an invalidation elsewhere refuses on every attempt returns its last reads uncached.
		@Test
		func verifiedDirectoryRefusedOnEveryAttemptReturnsLastReadUncached() async throws {
			let cache: DirectoryIdCache = cache
			let reads = OSAllocatedUnfairLock(initialState: 0)
			let directory = try await cache.verifiedDirectory(CloudPath("/old"), readDirId: { _, _ in
				reads.withLock { $0 += 1 }
				try cache.invalidate(CloudPath("/elsewhere"))
				return .directory(Data("fresh".utf8))
			}, treatingAsMissing: { _ in false })
			#expect(directory.dirId == Data("fresh".utf8))
			#expect(reads.withLock { $0 } == 3)
			#expect(try cache.get(CloudPath("/old")) == nil)
		}

		/// A verification whose read is suspended across an invalidation caches nothing from its first read, reads again from the root and caches the fresh result.
		@Test(arguments: RacingInvalidation.allCases)
		func verifiedDirectoryRacingInvalidationCachesOnlyFreshResult(invalidation: RacingInvalidation) async throws {
			let cache: DirectoryIdCache = cache
			let held = TestSignal("verification holds its read")
			let released = TestSignal("invalidation is done")
			let reads = OSAllocatedUnfairLock(initialState: 0)
			let verification = Task {
				try await cache.verifiedDirectory(CloudPath("/old"), readDirId: { _, _ in
					let read = reads.withLock { count in
						count += 1
						return count
					}
					guard read == 1 else {
						return .directory(Data("fresh".utf8))
					}
					held.fulfill()
					await released.wait()
					return .directory(Data("moved".utf8))
				}, treatingAsMissing: { _ in false })
			}
			await held.wait()
			try await releasingOnError(verification, by: released) {
				try invalidation.run(on: cache)
			}
			released.fulfill()
			#expect(try await cancellingValue(of: verification).dirId == Data("fresh".utf8))
			#expect(reads.withLock { $0 } == 2)
			#expect(try Data("fresh".utf8) == cache.get(CloudPath("/old")))
		}

		@Test
		func invalidateRootRemovesEveryPath() throws {
			try cache.addOrUpdate(CloudPath("/foo/bar"), dirId: Data("foobar".utf8))

			try cache.invalidate(CloudPath("/"))

			#expect(try cache.get(CloudPath("/")) == nil)
			#expect(try cache.get(CloudPath("/foo/bar")) == nil)
		}

		@Test(arguments: [("/cafe\u{301}", "/caf\u{E9}"), ("/caf\u{E9}", "/cafe\u{301}")])
		func keysCanonicallyEquivalentSpellingsAlike(writtenSpelling: String, readSpelling: String) throws {
			let writtenPath = CloudPath(writtenSpelling)
			let readPath = CloudPath(readSpelling)
			let dirId = Data("foobar".utf8)

			try cache.addOrUpdate(writtenPath, dirId: dirId)
			try cache.addOrUpdate(writtenPath.appendingPathComponent("sub"), dirId: dirId)

			#expect(try dirId == cache.get(readPath))
			#expect(try dirId == cache.get(readPath.appendingPathComponent("sub")))
			try cache.invalidate(readPath)
			#expect(try cache.get(writtenPath) == nil)
			#expect(try cache.get(writtenPath.appendingPathComponent("sub")) == nil)
		}

		@Test
		func verifiedDirectoryReadsEachDirFileInItsParentsDirectory() async throws {
			let reads = OSAllocatedUnfairLock(initialState: [String]())
			let directory = try await cache.verifiedDirectory(CloudPath("/one/two/three"), readDirId: { cleartextPath, parentDirId in
				reads.withLock { $0.append("\(cleartextPath.path) in \(String(bytes: parentDirId, encoding: .utf8)!)") }
				return .directory(Data(cleartextPath.lastPathComponent.uppercased().utf8))
			}, treatingAsMissing: { _ in false })

			#expect(reads.withLock { $0 } == ["/one in ", "/one/two in ONE", "/one/two/three in TWO"])
			#expect(Data("TWO".utf8) == directory.parentDirId)
			#expect(Data("THREE".utf8) == directory.dirId)
			#expect(directory.containingDirIds == [Data(), Data("ONE".utf8), Data("TWO".utf8)])
			#expect(try Data("TWO".utf8) == cache.get(CloudPath("/one/two")))
		}

		@Test
		func verifiedDirectoryWithAncestorRepeatingDirIdReadsNoFurtherDirFile() async throws {
			let reads = OSAllocatedUnfairLock(initialState: [String]())
			await #expect(throws: VaultFormatError.invalidDirectoryReference) {
				_ = try await cache.verifiedDirectory(CloudPath("/one/two/three"), readDirId: { cleartextPath, _ in
					reads.withLock { $0.append(cleartextPath.path) }
					return .directory(Data("ONE".utf8))
				}, treatingAsMissing: { _ in false })
			}
			#expect(reads.withLock { $0 } == ["/one", "/one/two"])
		}

		@Test
		func verifiedDirectoryWithMissingAncestorDirFileThrowsItemNotFound() async throws {
			await #expect(throws: CloudProviderError.itemNotFound) {
				_ = try await cache.verifiedDirectory(CloudPath("/one/two"), readDirId: { _, _ in
					throw CloudProviderError.itemNotFound
				}, treatingAsMissing: { _ in true })
			}
		}

		@Test
		func verifiedDirectoryWithMissingDirFileReturnsNoDirId() async throws {
			let directory = try await cache.verifiedDirectory(CloudPath("/one/two"), readDirId: { cleartextPath, _ in
				guard cleartextPath.lastPathComponent == "one" else {
					throw CloudProviderError.itemNotFound
				}
				return .directory(Data("ONE".utf8))
			}, treatingAsMissing: { error in error as? CloudProviderError == .itemNotFound })

			#expect(Data("ONE".utf8) == directory.parentDirId)
			#expect(directory.dirId == nil)
			#expect(directory.containingDirIds == [Data(), Data("ONE".utf8)])
		}

		@Test
		func verifiedDirectoryRejectsRoot() async throws {
			let reads = OSAllocatedUnfairLock(initialState: 0)
			await #expect(throws: VaultFormatError.invalidDirectoryReference) {
				_ = try await cache.verifiedDirectory(.root, readDirId: { _, _ in
					reads.withLock { $0 += 1 }
					return .directory(Data("ID".utf8))
				}, treatingAsMissing: { _ in false })
			}
			#expect(reads.withLock { $0 } == 0)
		}

		@Test(arguments: ["/..", "one/two"])
		func verifiedDirectoryRejectsUnresolvablePath(path: String) async throws {
			let reads = OSAllocatedUnfairLock(initialState: 0)
			await #expect(throws: CloudProviderError.invalidPath) {
				_ = try await cache.verifiedDirectory(CloudPath(path), readDirId: { _, _ in
					reads.withLock { $0 += 1 }
					return .directory(Data("ID".utf8))
				}, treatingAsMissing: { _ in false })
			}
			#expect(reads.withLock { $0 } == 0)
		}

		/// Another device moved the folder away and created a new one at its path, which the cache doesn't know.
		@Test(arguments: ["/one", "/one/two"])
		func verifiedDirectoryWithStaleCachedDirIdInvalidatesPathAndThrowsItemNotFound(path: String) async throws {
			try cache.addOrUpdate(CloudPath("/one"), dirId: Data("OLD".utf8))
			try cache.addOrUpdate(CloudPath("/one/sub"), dirId: Data("SUB".utf8))
			let reads = OSAllocatedUnfairLock(initialState: [String]())
			await #expect(throws: CloudProviderError.itemNotFound) {
				_ = try await cache.verifiedDirectory(CloudPath(path), readDirId: { cleartextPath, _ in
					reads.withLock { $0.append(cleartextPath.path) }
					return .directory(Data(cleartextPath.lastPathComponent.uppercased().utf8))
				}, treatingAsMissing: { _ in false })
			}
			#expect(reads.withLock { $0 } == ["/one"])
			#expect(try cache.get(CloudPath("/one")) == nil)
			#expect(try cache.get(CloudPath("/one/sub")) == nil)
		}

		@Test(arguments: ["", "ONE"])
		func verifiedDirectoryWithDirIdRepeatingContainingOneThrowsInvalidDirectoryReference(repeatedDirId: String) async throws {
			await #expect(throws: VaultFormatError.invalidDirectoryReference) {
				_ = try await cache.verifiedDirectory(CloudPath("/one/two"), readDirId: { cleartextPath, _ in
					return .directory(Data((cleartextPath.lastPathComponent == "one" ? "ONE" : repeatedDirId).utf8))
				}, treatingAsMissing: { _ in false })
			}
			#expect(try cache.get(CloudPath("/one/two")) == nil)
		}

		/// The dir IDs read before the cancelled read stay cached, and the cancelled read changes nothing, although its ID differs from the cached one.
		@Test(arguments: ["/one", "/one/two"])
		func verifiedDirectoryCancelledDuringReadKeepsCache(cancelledReadPath: String) async throws {
			try cache.addOrUpdate(CloudPath(cancelledReadPath), dirId: Data("OLD".utf8))
			let cache: DirectoryIdCache = cache
			let verification = Task {
				_ = try await cache.verifiedDirectory(CloudPath("/one/two"), readDirId: { cleartextPath, _ in
					if cleartextPath.path == cancelledReadPath {
						withUnsafeCurrentTask { $0?.cancel() }
					}
					return .directory(Data(cleartextPath.lastPathComponent.uppercased().utf8))
				}, treatingAsMissing: { _ in false })
			}
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: verification) }
			#expect(try Data("OLD".utf8) == cache.get(CloudPath(cancelledReadPath)))
			if cancelledReadPath == "/one/two" {
				#expect(try Data("ONE".utf8) == cache.get(CloudPath("/one")))
			} else {
				#expect(try cache.get(CloudPath("/one/two")) == nil)
			}
		}

		/// A read that confirms a file in a cancelled task changes nothing, although it would invalidate the path.
		@Test(arguments: ["/one", "/one/two"])
		func verifiedDirectoryCancelledDuringConfirmingReadKeepsCache(confirmingReadPath: String) async throws {
			try cache.addOrUpdate(CloudPath("/one"), dirId: Data("ONE".utf8))
			try cache.addOrUpdate(CloudPath("/one/two"), dirId: Data("TWO".utf8))
			let cache: DirectoryIdCache = cache
			let verification = Task {
				_ = try await cache.verifiedDirectory(CloudPath("/one/two"), readDirId: { cleartextPath, _ in
					guard cleartextPath.path == confirmingReadPath else {
						return .directory(Data(cleartextPath.lastPathComponent.uppercased().utf8))
					}
					withUnsafeCurrentTask { $0?.cancel() }
					return .confirmedFile
				}, treatingAsMissing: { _ in true })
			}
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: verification) }
			#expect(try Data("ONE".utf8) == cache.get(CloudPath("/one")))
			#expect(try Data("TWO".utf8) == cache.get(CloudPath("/one/two")))
		}

		@Test
		func recursiveGet() async throws {
			let path = CloudPath("/one/two/three")

			let misses = OSAllocatedUnfairLock(initialState: [String]())
			let data = try await cache.get(path, onMiss: { cleartextPath, parentDirId in
				let dirId: String = {
					switch cleartextPath.lastPathComponent {
					case "one":
						#expect(Data() == parentDirId)
						return "ONE"
					case "two":
						#expect(Data("ONE".utf8) == parentDirId)
						return "TWO"
					case "three":
						#expect(Data("TWO".utf8) == parentDirId)
						return "THREE"
					default:
						Issue.record("Unexpected path component: \(cleartextPath.lastPathComponent)")
						return "UNEXPECTED"
					}
				}()
				misses.withLock { $0.append(dirId) }
				return .directory(Data(dirId.utf8))
			})
			#expect(.directory(Data("THREE".utf8)) == data)

			#expect(misses.withLock { $0 } == ["ONE", "TWO", "THREE"])
		}

		@Test
		func getBelowConfirmedFileThrowsItemNotFound() async throws {
			let misses = OSAllocatedUnfairLock(initialState: [String]())
			await #expect(throws: CloudProviderError.itemNotFound) {
				_ = try await cache.get(CloudPath("/one/two"), onMiss: { cleartextPath, _ in
					misses.withLock { $0.append(cleartextPath.path) }
					return .confirmedFile
				})
			}
			#expect(misses.withLock { $0 } == ["/one"])
			#expect(try cache.get(CloudPath("/one")) == nil)
		}

		@Test
		func getOfConfirmedFileReturnsItWithoutCaching() async throws {
			let result = try await cache.get(CloudPath("/one"), onMiss: { _, _ in .confirmedFile })
			#expect(result == .confirmedFile)
			#expect(try cache.get(CloudPath("/one")) == nil)
		}

		/// Another device replaced the cached folder `/one` with a file.
		@Test
		func verifiedDirectoryBelowConfirmedFileInvalidatesItAndThrowsItemNotFound() async throws {
			try cache.addOrUpdate(CloudPath("/one"), dirId: Data("ONE".utf8))
			try cache.addOrUpdate(CloudPath("/one/two"), dirId: Data("TWO".utf8))
			let reads = OSAllocatedUnfairLock(initialState: [String]())
			await #expect(throws: CloudProviderError.itemNotFound) {
				_ = try await cache.verifiedDirectory(CloudPath("/one/two"), readDirId: { cleartextPath, _ in
					reads.withLock { $0.append(cleartextPath.path) }
					return .confirmedFile
				}, treatingAsMissing: { _ in true })
			}
			#expect(reads.withLock { $0 } == ["/one"])
			#expect(try cache.get(CloudPath("/one")) == nil)
			#expect(try cache.get(CloudPath("/one/two")) == nil)
		}

		/// A confirmed file never counts as a missing dir file, which would let the delete go on.
		@Test
		func verifiedDirectoryOfConfirmedFileInvalidatesItAndThrowsItemTypeMismatch() async throws {
			try cache.addOrUpdate(CloudPath("/one"), dirId: Data("ONE".utf8))
			try cache.addOrUpdate(CloudPath("/one/sub"), dirId: Data("SUB".utf8))
			await #expect(throws: CloudProviderError.itemTypeMismatch) {
				_ = try await cache.verifiedDirectory(CloudPath("/one"), readDirId: { _, _ in .confirmedFile }, treatingAsMissing: { _ in true })
			}
			#expect(try cache.get(CloudPath("/one")) == nil)
			#expect(try cache.get(CloudPath("/one/sub")) == nil)
		}
	}
}
