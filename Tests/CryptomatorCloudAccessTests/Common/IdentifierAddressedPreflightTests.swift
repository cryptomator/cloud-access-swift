//
//  IdentifierAddressedPreflightTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 22.11.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import GRDB
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	/// Runs the preflight on a cache of Box items, which holds the folder `/folder` (`D`), the file `/file` (`F`), the symbolic link `/link` (`L`) and the item `/unknown` (`U`) of an unknown type.
	final class IdentifierAddressedPreflightTests {
		private let cache: IdentifierCache<BoxItem>
		private let lookups = LookupRecorder()
		private let requests = LookupRecorder()
		private let sleeps = SleepRecorder()
		private let rereadDelays: [Duration] = [.milliseconds(500), .milliseconds(1500)]
		private let tmpDirURL: URL

		init() throws {
			self.cache = try IdentifierCache<BoxItem>()
			for (path, identifier, itemType) in [("/folder", "D", CloudItemType.folder), ("/file", "F", .file), ("/link", "L", .symlink), ("/unknown", "U", .unknown)] {
				try cache.addOrUpdate(BoxItem(cloudPath: CloudPath(path), identifier: identifier, itemType: itemType))
			}
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		// MARK: - Root and Paths

		@Test
		func rootTargetThrowsItemAlreadyExistsAndRootSourceItemTypeMismatchWithoutLookup() async throws {
			let preflight = makePreflight()
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await preflight.prepareCreateFolder(at: .root) }
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await preflight.prepareUpload(from: localURL, to: .root, mode: .replace) }
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await preflight.prepareMove(from: CloudPath("/file"), to: .root, type: .file, operation: "moveFile") }
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await preflight.prepareMove(from: .root, to: CloudPath("/x"), type: .folder, operation: "moveFolder") }
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await preflight.prepareMove(from: .root, to: .root, type: .folder, operation: "moveFolder") }
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await preflight.resolveSource(at: .root, type: .folder, operation: "deleteFolder") }
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await preflight.resolveSource(at: .root, type: .file, operation: "deleteFile") }
			#expect(lookups.calls.isEmpty)
		}

		@Test
		func missingLocalFileThrowsItemNotFoundBeforeRootTarget() async {
			await #expect(throws: CloudProviderError.itemNotFound) { try await makePreflight().prepareUpload(from: tmpDirURL.appending(component: "missing", directoryHint: .notDirectory), to: .root, mode: .replace) }
		}

		@Test
		func pathsThatNeverReachRootThrowWithoutLookup() async {
			let preflight = makePreflight()

			for path in ["/../x", "a/b", "x"] {
				await #expect(throws: CloudProviderError.invalidPath, "\(path)") { try await preflight.prepareCreateFolder(at: CloudPath(path)) }
				await #expect(throws: CloudProviderError.invalidPath, "\(path)") { try await preflight.resolve(at: CloudPath(path)) }
				await #expect(throws: CloudProviderError.invalidPath, "\(path)") { try await preflight.prepareMove(from: CloudPath(path), to: CloudPath("/other/new"), type: .file, operation: "moveFile") }
			}
			#expect(lookups.calls.isEmpty)
		}

		/// A decoded path keeps its spelling, whereas its parent is standardized: the parents of `/folder/../new` and `/./x` would become the root, and the parent of `/folder/.` is `..`, which never reaches it.
		@Test(arguments: ["/folder/../new", "/folder/.", "/./x", "/folder//new", "/folder/new/"])
		func decodedPathThatIsNoCanonicalPathThrowsWithoutLookup(path: String) async throws {
			let decodedPath = try JSONDecoder().decode(CloudPath.self, from: Data(#"{"path":"\#(path)"}"#.utf8))
			try #require(decodedPath.path == path)
			let preflight = makePreflight()

			await #expect(throws: CloudProviderError.invalidPath) { try await preflight.prepareCreateFolder(at: decodedPath) }
			await #expect(throws: CloudProviderError.invalidPath) { try await preflight.resolve(at: decodedPath) }
			await #expect(throws: CloudProviderError.invalidPath) { try await preflight.resolveSource(at: decodedPath, type: .file, operation: "deleteFile") }
			#expect(lookups.calls.isEmpty)
			#expect(cache.get(.root) == BoxItem.rootItem)
		}

		// MARK: - Folders on the Path

		@Test
		func itemOnPathThatIsNoFolderIsNeverLookedIn() async throws {
			let preflight = makePreflight()
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")

			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await preflight.prepareCreateFolder(at: CloudPath("/file/new")) }
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await preflight.prepareCreateFolder(at: CloudPath("/file/x/new")) }
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await preflight.prepareUpload(from: localURL, to: CloudPath("/link/new"), mode: .createOnly) }
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await preflight.prepareMove(from: CloudPath("/folder"), to: CloudPath("/unknown/new"), type: .folder, operation: "moveFolder") }
			await #expect(throws: CloudProviderError.itemNotFound) { try await preflight.resolve(at: CloudPath("/file/x")) }
			#expect(lookups.calls.isEmpty)
		}

		// MARK: - Sources

		@Test
		func sourceOfOtherTypeThrowsItemTypeMismatchAndLogsOnce() async {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			let preflight = makePreflight()
			let mismatches: [(path: String, type: CloudItemType)] = [("/folder", .file), ("/file", .folder), ("/link", .folder), ("/unknown", .file), ("/unknown", .folder)]

			for (path, type) in mismatches {
				let operation = "delete\(type)"
				await #expect(throws: CloudProviderError.itemTypeMismatch, "\(path) as \(type)") { try await preflight.resolveSource(at: CloudPath(path), type: type, operation: operation) }
				#expect(logCapture.messages.count(where: { $0.hasPrefix("TestProvider: \(operation)(at: \(path)) failed with error:") }) == 1, "\(path) as \(type)")
			}
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await preflight.prepareMove(from: CloudPath("/folder"), to: CloudPath("/moved"), type: .file, operation: "moveFile") }
			#expect(logCapture.messages.count(where: { $0.hasPrefix("TestProvider: moveFile(at: /folder) failed with error:") }) == 1)
			#expect(lookups.calls.isEmpty)
		}

		@Test
		func symbolicLinkIsSourceOfFileOperation() async throws {
			let item = try await makePreflight().resolveSource(at: CloudPath("/link"), type: .file, operation: "deleteFile")

			#expect(item.identifier == "L")
		}

		/// The folder's cached row changes while the source is looked up in it, so the source is looked up again in the new folder, and the returned parent is the folder that it was found in.
		@Test
		func sourceIsPairedWithFolderItWasFoundIn() async throws {
			let cache = cache
			let preflight = makePreflight { name, folderItem in
				if folderItem.identifier == "D" {
					try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder"), identifier: "E", itemType: .folder))
				}
				return name == "b" ? nil : BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "\(folderItem.identifier)/\(name)", itemType: .file)
			}

			let move = try await preflight.prepareMove(from: CloudPath("/folder/a"), to: CloudPath("/b"), type: .file, operation: "moveFile")

			#expect(lookups.calls == ["D/a", "E/a", "0/b"])
			#expect(move.source.identifier == "E/a")
			#expect(move.sourceParent.identifier == "E")
		}

		/// The folder at the path was replaced after the target's folder was resolved, while the source was looked up, so the move would enter or leave a folder that is no longer at the path.
		@Test
		func moveWithinReplacedFolderThrowsInconsistentCacheBeforeTargetLookup() async {
			let cache = cache
			let preflight = makePreflight { name, folderItem in
				if folderItem.identifier == "D" {
					try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder"), identifier: "E", itemType: .folder))
				}
				return BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "\(folderItem.identifier)/\(name)", itemType: .file)
			}

			await #expect(throws: BoxError.inconsistentCache) { try await preflight.prepareMove(from: CloudPath("/folder/a"), to: CloudPath("/folder/b"), type: .file, operation: "moveFile") }
			#expect(lookups.calls == ["D/a", "E/a"])
		}

		/// An item whose folder has no row isn't connected, and the move looks the missing rows up instead of failing.
		@Test
		func sourceCachedWithoutFolderRowIsLookedUpAgain() async throws {
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/gone/x"), identifier: "X", itemType: .file))
			let preflight = makePreflight { name, folderItem in
				switch name {
				case "gone": BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "G", itemType: .folder)
				case "x": BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "G/x", itemType: .file)
				default: nil
				}
			}

			let move = try await preflight.prepareMove(from: CloudPath("/gone/x"), to: CloudPath("/y"), type: .file, operation: "moveFile")

			#expect(lookups.calls == ["0/gone", "G/x", "0/y"])
			#expect(move.source.identifier == "G/x")
			#expect(move.sourceParent.identifier == "G")
		}

		/// A shared ancestor of the source and the target's folder was replaced while the source was looked up, so the target's folder left the path although the two folders have different paths.
		@Test
		func moveIntoFolderBelowReplacedAncestorThrowsInconsistentCacheBeforeTargetLookup() async throws {
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder/sub"), identifier: "S", itemType: .folder))
			let cache = cache
			let preflight = makePreflight { name, folderItem in
				if folderItem.identifier == "D" {
					try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder"), identifier: "E", itemType: .folder))
				}
				return BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "\(folderItem.identifier)/\(name)", itemType: .file)
			}

			await #expect(throws: BoxError.inconsistentCache) { try await preflight.prepareMove(from: CloudPath("/folder/a"), to: CloudPath("/folder/sub/b"), type: .file, operation: "moveFile") }
			#expect(lookups.calls == ["D/a", "E/a"])
		}

		/// Folder names that are canonically equivalent but spelled with other bytes name two folders, so a move between them is no rename within one folder.
		@Test
		func moveBetweenCanonicallyEquivalentFolderNamesUsesBothFolders() async throws {
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/\u{E9}"), identifier: "E1", itemType: .folder))
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/e\u{301}"), identifier: "E2", itemType: .folder))
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/\u{E9}/a"), identifier: "A", itemType: .file))

			let move = try await makePreflight().prepareMove(from: CloudPath("/\u{E9}/a"), to: CloudPath("/e\u{301}/b"), type: .file, operation: "moveFile")

			#expect(move.sourceParent.identifier == "E1")
			#expect(move.targetParent.identifier == "E2")
			#expect(lookups.calls == ["E2/b"])
		}

		/// The ancestor of the target's folder was removed while the source was looked up, and the target's folder is back at its path without the ancestor's row, so it may have moved with the ancestor.
		@Test
		func moveIntoFolderLeftWithoutAncestorRowThrowsInconsistentCacheBeforeTargetLookup() async throws {
			let folder = BoxItem(cloudPath: CloudPath("/folder"), identifier: "D", itemType: .folder)
			let subfolder = BoxItem(cloudPath: CloudPath("/folder/sub"), identifier: "S", itemType: .folder)
			try cache.addOrUpdate(subfolder)
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/other"), identifier: "O", itemType: .folder))
			let cache = cache
			let preflight = makePreflight { name, folderItem in
				try cache.invalidate(folder)
				try cache.addOrUpdate(subfolder)
				return BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "\(folderItem.identifier)/\(name)", itemType: .file)
			}

			await #expect(throws: BoxError.inconsistentCache) { try await preflight.prepareMove(from: CloudPath("/other/a"), to: CloudPath("/folder/sub/b"), type: .file, operation: "moveFile") }
			#expect(cache.get(subfolder.cloudPath) == subfolder)
			#expect(lookups.calls == ["O/a"])
		}

		/// The target's folder is looked up and cached at a path that held no row while an item remains below it, so that item is dropped and looked up in the folder.
		@Test
		func folderCachedIntoEmptySlotDropsItemsLeftBelowIt() async throws {
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/p/x"), identifier: "X", itemType: .file))
			let preflight = makePreflight { name, folderItem in
				switch name {
				case "p": BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "P", itemType: .folder)
				case "x": BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "P/x", itemType: .file)
				default: nil
				}
			}

			let move = try await preflight.prepareMove(from: CloudPath("/p/x"), to: CloudPath("/p/y"), type: .file, operation: "moveFile")

			#expect(lookups.calls == ["0/p", "P/x", "P/y"])
			#expect(move.source.identifier == "P/x")
		}

		/// A delete never addresses an item cached without its folder's row, which may have moved with a folder that left the path.
		@Test
		func deleteLooksUpItemCachedWithoutFolderRow() async throws {
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/gone/x"), identifier: "X", itemType: .file))
			let preflight = makePreflight { name, folderItem in
				switch name {
				case "gone": BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "G", itemType: .folder)
				case "x": BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "G/x", itemType: .file)
				default: nil
				}
			}

			let item = try await preflight.resolveSource(at: CloudPath("/gone/x"), type: .file, operation: "deleteFile")

			#expect(lookups.calls == ["0/gone", "G/x"])
			#expect(item.identifier == "G/x")
		}

		/// A folder cached without its folder's row may have moved with a folder that left the path, so a delete below it never looks in it.
		@Test
		func deleteBelowFolderCachedWithoutFolderRowLooksUpWholePath() async throws {
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/gone/sub"), identifier: "S", itemType: .folder))
			let preflight = makePreflight { name, folderItem in
				BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "\(folderItem.identifier)/\(name)", itemType: name == "x" ? .file : .folder)
			}

			let item = try await preflight.resolveSource(at: CloudPath("/gone/sub/x"), type: .file, operation: "deleteFile")

			#expect(lookups.calls == ["0/gone", "0/gone/sub", "0/gone/sub/x"])
			#expect(item.identifier == "0/gone/sub/x")
		}

		/// A write never goes into a folder cached without its folder's row, which may have moved with a folder that left the path.
		@Test
		func writeIntoFolderCachedWithoutFolderRowLooksUpWholePath() async throws {
			let orphan = BoxItem(cloudPath: CloudPath("/gone/sub"), identifier: "S", itemType: .folder)
			try cache.addOrUpdate(orphan)
			let preflight = makePreflight { name, folderItem in
				name == "new" ? nil : BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "\(folderItem.identifier)/\(name)", itemType: .folder)
			}

			let parentItem = try await preflight.prepareCreateFolder(at: CloudPath("/gone/sub/new")).parent
			try cache.invalidate(BoxItem(cloudPath: CloudPath("/gone"), identifier: "0/gone", itemType: .folder))
			try cache.addOrUpdate(orphan)
			let move = try await preflight.prepareMove(from: CloudPath("/file"), to: CloudPath("/gone/sub/new"), type: .file, operation: "moveFile")

			#expect(parentItem.identifier == "0/gone/sub")
			#expect(move.targetParent.identifier == "0/gone/sub")
			#expect(lookups.calls == ["0/gone", "0/gone/sub", "0/gone/sub/new", "0/gone", "0/gone/sub", "0/gone/sub/new"])
		}

		/// A folder cached below a file is never resolved, read or written into.
		@Test
		func folderCachedBelowFileIsNeverUsed() async throws {
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/file/sub"), identifier: "S", itemType: .folder))
			let preflight = makePreflight { name, folderItem in
				BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "\(folderItem.identifier)/\(name)", itemType: .folder)
			}

			await #expect(throws: CloudProviderError.itemNotFound) { try await preflight.resolve(at: CloudPath("/file/sub")) }
			await #expect(throws: CloudProviderError.itemNotFound) { try await preflight.resolveSource(at: CloudPath("/file/sub/x"), type: .file, operation: "deleteFile") }
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await preflight.prepareCreateFolder(at: CloudPath("/file/sub/new")) }
			#expect(lookups.calls.isEmpty)
		}

		// MARK: - Checked Reads

		@Test
		func readOfItemAtItsPathRunsOneRequestWithoutLookup() async throws {
			let preflight = makePreflight(finding: [:])

			let read = try await preflight.read(at: CloudPath("/file"), rereadDelays: rereadDelays, sleep: sleeps.sleep(for:)) { read in
				requests.record(read.item.identifier)
				return read
			}

			#expect(read.item.identifier == "F")
			#expect(read.parent == BoxItem.rootItem)
			#expect(requests.calls == ["F"])
			#expect(lookups.calls.isEmpty)
			#expect(sleeps.durations.isEmpty)
		}

		@Test
		func readOfRootRunsOneRequestWithoutParent() async throws {
			let read = try await makePreflight().read(at: .root) { read in
				requests.record(read.item.identifier)
				return read
			}

			#expect(read.item == BoxItem.rootItem)
			#expect(read.parent == nil)
			#expect(requests.calls == ["0"])
			#expect(lookups.calls.isEmpty)
		}

		/// The root has no name or folder that could differ, so a mismatch can only be a mistake of the request. It must neither look like a missing root nor remove the root's row.
		@Test
		func mismatchOfRootThrowsInconsistentCacheAndKeepsRoot() async {
			await #expect(throws: BoxError.inconsistentCache) { try await read("/", with: makePreflight(), leftBy: ["0"]) }

			#expect(lookups.calls.isEmpty)
			#expect(cache.get(.root) == BoxItem.rootItem)
			#expect(cache.get(CloudPath("/file")) != nil)
		}

		@Test(arguments: [CloudProviderError.itemNotFound, .noInternetConnection])
		func errorOfFirstRequestIsRethrownAndKeepsRow(error: CloudProviderError) async {
			await #expect(throws: error) {
				try await makePreflight().read(at: CloudPath("/file"), rereadDelays: rereadDelays, sleep: sleeps.sleep(for:)) { read in
					requests.record(read.item.identifier)
					throw error
				}
			}

			#expect(requests.calls == ["F"])
			#expect(lookups.calls.isEmpty)
			#expect(sleeps.durations.isEmpty)
			#expect(cache.get(CloudPath("/file"))?.identifier == "F")
		}

		/// The outdated row stays until the lookup's result replaces it, because a lookup can start from it.
		@Test
		func mismatchReturnsItemFoundAtPath() async throws {
			let cache = cache
			let preflight = makePreflight { _, _ in
				#expect(cache.get(CloudPath("/file"))?.identifier == "F")
				return BoxItem(cloudPath: CloudPath("/file"), identifier: "N", itemType: .file)
			}

			#expect(try await read("/file", with: preflight, leftBy: ["F"]) == "N")
			#expect(requests.calls == ["F", "N"])
			#expect(lookups.calls == ["0/file"])
			#expect(cache.get(CloudPath("/file"))?.identifier == "N")
		}

		@Test
		func missingItemIsReportedOnlyAfterLookupFromRootAndUnchangedFolderKeepsOtherRows() async throws {
			try seedNestedItems()
			let preflight = makePreflight(finding: ["0/folder": ("D", .folder), "D/sub": ("S", .folder)])

			await #expect(throws: CloudProviderError.itemNotFound) { try await read("/folder/sub/a", with: preflight, leftBy: ["A"]) }

			#expect(requests.calls == ["A"])
			#expect(lookups.calls == ["0/folder", "D/sub", "S/a"])
			#expect(cache.get(CloudPath("/folder/sub/a")) == nil)
			#expect(cache.get(CloudPath("/folder/sub/b"))?.identifier == "B")
		}

		/// The mismatch doesn't show which row is outdated, so each folder is looked up whatever the cache holds. That includes a file that was only renamed in an outdated folder and therefore still names the cached folder as its own.
		@Test(arguments: [
			(["0/folder": "E", "E/sub": "S2", "S2/a": "A2"], ["0/folder", "E/sub", "S2/a"]),
			(["0/folder": "D", "D/sub": "S2", "S2/a": "A2"], ["0/folder", "D/sub", "S2/a"]),
			(["0/folder": "E", "E/sub": "S", "S/a": "A2"], ["0/folder", "E/sub", "S/a"])
		])
		func itemBelowReplacedFolderIsFound(cloud: [String: String], expectedLookups: [String]) async throws {
			try seedNestedItems()
			let preflight = makePreflight(finding: cloud.mapValues { ($0, $0.hasPrefix("A") ? .file : .folder) })

			#expect(try await read("/folder/sub/a", with: preflight, leftBy: ["A"]) == "A2")

			#expect(requests.calls == ["A", "A2"])
			#expect(lookups.calls == expectedLookups)
			#expect(cache.get(CloudPath("/folder/sub/b")) == nil)
		}

		/// The folder was replaced and the file moved into the new one, so the lookup finds the same file, and only the request with the new folder matches.
		@Test
		func requestAfterLookupGetsFolderThatItemWasFoundIn() async throws {
			try seedNestedItems()
			let preflight = makePreflight(finding: ["0/folder": ("D", .folder), "D/sub": ("S2", .folder), "S2/a": ("A", .file)])

			let parentItem = try await preflight.read(at: CloudPath("/folder/sub/a")) { read in
				guard read.parent?.identifier == "S2" else {
					throw ItemLeftPathError()
				}
				return read.parent
			}

			#expect(parentItem == BoxItem(cloudPath: CloudPath("/folder/sub"), identifier: "S2", itemType: .folder))
		}

		/// The item found contradicts its path, too, or is gone, which says nothing about the path. So the read fails without reporting a missing item, and the next one looks the path up again.
		@Test(arguments: [true, false])
		func contradictionAfterLookupThrowsInconsistentCacheAndUncachesPath(isGone: Bool) async throws {
			var identifierAtPath = "N"
			let preflight = makePreflight { _, _ in
				BoxItem(cloudPath: CloudPath("/file"), identifier: identifierAtPath, itemType: .file)
			}

			await #expect(throws: BoxError.inconsistentCache) { try await read("/file", with: preflight, leftBy: isGone ? ["F"] : ["F", "N"], gone: isGone ? ["N"] : []) }
			#expect(requests.calls == ["F", "N"])
			#expect(cache.get(CloudPath("/file")) == nil)
			identifierAtPath = "M"

			#expect(try await read("/file", with: preflight) == "M")
			#expect(lookups.calls == ["0/file", "0/file"])
		}

		/// The provider's own move caches the item again while the last request runs, so the request's contradicting answer is outdated.
		@Test
		func itemThatMoveCachedDuringLastRequestKeepsItsRow() async {
			let cache = cache
			let movedItem = BoxItem(cloudPath: CloudPath("/file"), identifier: "N", itemType: .file)
			let preflight = makePreflight(finding: ["0/file": ("N", .file)])

			await #expect(throws: BoxError.inconsistentCache) {
				try await preflight.read(at: movedItem.cloudPath) { read in
					if read.item == movedItem {
						let sourceItem = BoxItem(cloudPath: CloudPath("/folder/x"), identifier: "N", itemType: .file)
						try cache.commitMove(of: sourceItem, to: movedItem.cloudPath, as: movedItem, ifStillBelow: BoxItem.rootItem, unchangedSince: cache.changeMark())
					}
					throw ItemLeftPathError()
				}
			}

			#expect(cache.get(movedItem.cloudPath) == movedItem)
		}

		/// Only a contradiction shows that the row is outdated. After any other error, the caller learns what failed, and the item found stays cached.
		@Test(arguments: [CloudProviderError.noInternetConnection, CancellationError()] as [any Error])
		func otherErrorOfRequestAfterLookupIsRethrownAndKeepsRow(requestError: any Error) async throws {
			let preflight = makePreflight(finding: ["0/file": ("N", .file)])

			let error = try await #require(throws: (any Error).self) {
				try await preflight.read(at: CloudPath("/file")) { read in
					requests.record(read.item.identifier)
					throw read.item.identifier == "N" ? requestError : ItemLeftPathError()
				}
			}

			#expect(String(describing: error) == String(describing: requestError))
			#expect(requests.calls == ["F", "N"])
			#expect(cache.get(CloudPath("/file"))?.identifier == "N")
		}

		@Test(arguments: [1, 2])
		func repeatedReadThatFindsItemAtItsPathSendsNoLookup(outdatedAnswers: Int) async throws {
			let identifier = try await makePreflight().read(at: CloudPath("/file"), rereadDelays: rereadDelays, sleep: sleeps.sleep(for:)) { read in
				requests.record(read.item.identifier)
				guard requests.calls.count > outdatedAnswers else {
					throw ItemLeftPathError()
				}
				return read.item.identifier
			}

			#expect(identifier == "F")
			#expect(requests.calls.count == outdatedAnswers + 1)
			#expect(sleeps.durations == Array(rereadDelays.prefix(outdatedAnswers)))
			#expect(lookups.calls.isEmpty)
		}

		@Test
		func lookupFollowsLastRepeatedRead() async throws {
			let preflight = makePreflight(finding: ["0/file": ("N", .file)])

			#expect(try await read("/file", with: preflight, rereadDelays: rereadDelays, leftBy: ["F"]) == "N")

			#expect(requests.calls == ["F", "F", "F", "N"])
			#expect(sleeps.durations == rereadDelays)
			#expect(lookups.calls == ["0/file"])
		}

		/// The item is deleted while the read waits. It had left the path before, so another item can be there. The remaining wait still passes, because the lookup's answer could be outdated until then.
		@Test(arguments: [true, false])
		func itemGoneAtRepeatedReadLeadsToLookup(isPathTaken: Bool) async throws {
			let (sleeps, rereadDelays) = (sleeps, rereadDelays)
			let preflight = makePreflight { _, _ in
				#expect(sleeps.durations == rereadDelays)
				return isPathTaken ? BoxItem(cloudPath: CloudPath("/file"), identifier: "N", itemType: .file) : nil
			}
			let readFile = {
				try await preflight.read(at: CloudPath("/file"), rereadDelays: self.rereadDelays, sleep: self.sleeps.sleep(for:)) { read in
					self.requests.record(read.item.identifier)
					switch self.requests.calls {
					case ["F"]: throw ItemLeftPathError()
					case ["F", "F"]: throw CloudProviderError.itemNotFound
					default: return read.item.identifier
					}
				}
			}

			if isPathTaken {
				#expect(try await readFile() == "N")
			} else {
				await #expect(throws: CloudProviderError.itemNotFound) { try await readFile() }
			}

			#expect(requests.calls == (isPathTaken ? ["F", "F", "N"] : ["F", "F"]))
			#expect(lookups.calls == ["0/file"])
		}

		@Test
		func otherErrorOfRepeatedReadIsRethrownWithoutLookup() async {
			await #expect(throws: CloudProviderError.unauthorized) {
				try await makePreflight().read(at: CloudPath("/file"), rereadDelays: rereadDelays, sleep: sleeps.sleep(for:)) { read in
					requests.record(read.item.identifier)
					throw requests.calls.count == 1 ? ItemLeftPathError() : CloudProviderError.unauthorized
				}
			}

			#expect(requests.calls == ["F", "F"])
			#expect(lookups.calls.isEmpty)
			#expect(cache.get(CloudPath("/file"))?.identifier == "F")
		}

		/// The provider's own move puts the item back at the path during the read, and a lagging answer to the lookup still omits it. Only the read's mark protects the row, because the row was already there when the lookup was sent.
		@Test
		func ownMoveToPathDuringReadKeepsRowAlthoughLookupOmitsItem() async {
			let cache = cache
			let movedItem = BoxItem(cloudPath: CloudPath("/file"), identifier: "F", itemType: .file)

			await #expect(throws: BoxError.inconsistentCache) {
				try await makePreflight().read(at: movedItem.cloudPath) { _ in
					let sourceItem = BoxItem(cloudPath: CloudPath("/folder/x"), identifier: "F", itemType: .file)
					try cache.commitMove(of: sourceItem, to: movedItem.cloudPath, as: movedItem, ifStillBelow: BoxItem.rootItem, unchangedSince: cache.changeMark())
					throw ItemLeftPathError()
				}
			}

			#expect(lookups.calls == ["0/file"])
			#expect(cache.get(movedItem.cloudPath) == movedItem)
		}

		/// Another listing caches a folder at the path during the lookup, which then finds nothing or another item.
		@Test(arguments: [true, false])
		func rowCachedDuringLookupIsKept(findsItem: Bool) async {
			let cache = cache
			let listedItem = BoxItem(cloudPath: CloudPath("/file"), identifier: "Y", itemType: .folder)
			let preflight = makePreflight { _, _ in
				try cache.addOrUpdate(listedItem)
				return findsItem ? BoxItem(cloudPath: CloudPath("/file"), identifier: "N", itemType: .file) : nil
			}

			await #expect(throws: BoxError.inconsistentCache) { try await read("/file", with: preflight, leftBy: ["F"]) }

			#expect(requests.calls == ["F"])
			#expect(cache.get(listedItem.cloudPath) == listedItem)
		}

		/// The folder was there one lookup before, so its absence doesn't show that the path is free.
		@Test
		func folderGoneBetweenTwoLookupsThrowsInconsistentCacheAndIsUncached() async throws {
			try seedNestedItems()
			let preflight = makePreflight { name, folderItem in
				guard name == "folder" else {
					throw CloudProviderError.itemNotFound
				}
				return BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "D", itemType: .folder)
			}

			await #expect(throws: BoxError.inconsistentCache) { try await read("/folder/sub/a", with: preflight, leftBy: ["A"]) }

			#expect(lookups.calls == ["0/folder", "D/sub"])
			#expect(cache.get(CloudPath("/folder")) == nil)
			#expect(cache.get(CloudPath("/file")) != nil)
		}

		/// The provider's own mutation caches the folder again while the lookup in it runs, so the answer that the folder is gone is outdated.
		@Test
		func folderThatMutationCachedDuringLookupInItKeepsItsRow() async throws {
			try seedNestedItems()
			let cache = cache
			let foundFolder = BoxItem(cloudPath: CloudPath("/folder"), identifier: "D", itemType: .folder)
			let preflight = makePreflight { name, _ in
				guard name == "folder" else {
					try cache.commitMutation(foundFolder, ifStillBelow: BoxItem.rootItem, unchangedSince: cache.changeMark())
					throw CloudProviderError.itemNotFound
				}
				return foundFolder
			}

			await #expect(throws: BoxError.inconsistentCache) { try await read("/folder/sub/a", with: preflight, leftBy: ["A"]) }

			#expect(lookups.calls == ["0/folder", "D/sub"])
			#expect(cache.get(foundFolder.cloudPath) == foundFolder)
		}

		@Test
		func fileInPlaceOfFolderThrowsItemNotFoundWithoutLookupInIt() async throws {
			try seedNestedItems()
			let preflight = makePreflight(finding: ["0/folder": ("X", .file)])

			await #expect(throws: CloudProviderError.itemNotFound) { try await read("/folder/sub/a", with: preflight, leftBy: ["A"]) }

			#expect(lookups.calls == ["0/folder"])
			#expect(cache.get(CloudPath("/folder")) == BoxItem(cloudPath: CloudPath("/folder"), identifier: "X", itemType: .file))
		}

		@Test
		func failedLookupIsRethrownAndKeepsRow() async {
			let preflight = makePreflight { _, _ in throw CloudProviderError.noInternetConnection }

			await #expect(throws: CloudProviderError.noInternetConnection) { try await read("/file", with: preflight, leftBy: ["F"]) }

			#expect(cache.get(CloudPath("/file"))?.identifier == "F")
		}

		/// The next read would start from the same outdated row, so a failed write isn't only logged.
		@Test
		func failedCacheWriteAfterMismatchIsThrown() async throws {
			try seedNestedItems()
			try await refuseChangeRecords()

			await #expect(throws: DatabaseError.self) { try await read("/folder/sub/a", with: makePreflight(), leftBy: ["A"]) }

			#expect(cache.get(CloudPath("/folder"))?.identifier == "D")
		}

		/// The mark precedes the resolution and stays the same after the lookup, so that a listing caches nothing that a mutation changed since the read began.
		@Test
		func everyRequestGetsMarkTakenBeforeResolution() async throws {
			let cache = cache
			let child = BoxItem(cloudPath: CloudPath("/cold/x"), identifier: "X", itemType: .file)
			var identifierAtPath = "C1"
			let preflight = makePreflight { name, _ in
				if identifierAtPath == "C1" {
					try cache.invalidatePath(child.cloudPath)
				}
				return BoxItem(cloudPath: CloudPath("/\(name)"), identifier: identifierAtPath, itemType: .folder)
			}

			let read = try await preflight.read(at: CloudPath("/cold")) { read in
				requests.record(read.item.identifier)
				#expect(try !cache.addOrUpdate(child, ifStillBelow: read.item, unchangedSince: read.changeMark).didSave, "\(read.item.identifier)")
				guard read.item.identifier == "C2" else {
					identifierAtPath = "C2"
					throw ItemLeftPathError()
				}
				return read
			}

			#expect(requests.calls == ["C1", "C2"])
			#expect(try cache.addOrUpdate(child, ifStillBelow: read.item, unchangedSince: cache.changeMark()).didSave)
		}

		/// Cancels the read at one step and checks that it sends nothing after that.
		@Test(arguments: [
			(path: "/cold", step: "0/cold", expectedLookups: ["0/cold"], expectedRequests: []),
			(path: "/folder/sub/a", step: "sleep", expectedLookups: [], expectedRequests: ["A"]),
			(path: "/folder/sub/a", step: "D/sub", expectedLookups: ["0/folder", "D/sub"], expectedRequests: ["A", "A"]),
			(path: "/folder/sub/a", step: "S/a", expectedLookups: ["0/folder", "D/sub", "S/a"], expectedRequests: ["A", "A"])
		])
		func cancelledReadSendsNothingMore(path: String, step: String, expectedLookups: [String], expectedRequests: [String]) async throws {
			try seedNestedItems()
			let (cache, lookups, requests) = (cache, lookups, requests)
			let task = Task {
				let cancel = { (currentStep: String) in
					if currentStep == step {
						withUnsafeCurrentTask { $0?.cancel() }
					}
				}
				let preflight = IdentifierAddressedPreflight<BoxItem>(cache: cache, providerName: "TestProvider") { name, folderItem in
					let call = "\(folderItem.identifier)/\(name)"
					lookups.record(call)
					cancel(call)
					let identifier = ["folder": "D", "sub": "S"][name] ?? "N"
					return BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: identifier, itemType: identifier == "N" ? .file : .folder)
				}
				let sleep: (Duration) async throws -> Void = { _ in cancel("sleep") }
				try await preflight.read(at: CloudPath(path), rereadDelays: [.seconds(1)], sleep: sleep) { read in
					requests.record(read.item.identifier)
					throw ItemLeftPathError()
				}
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(lookups.calls == expectedLookups)
			#expect(requests.calls == expectedRequests)
		}

		// MARK: - Moves

		@Test
		func missingTargetParentThrowsBeforeSourceIsResolved() async {
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await makePreflight().prepareMove(from: CloudPath("/a"), to: CloudPath("/missing/b"), type: .file, operation: "moveFile") }
			#expect(lookups.calls == ["0/missing"])
		}

		@Test
		func missingSourceThrowsItemNotFoundWithoutTargetLookup() async {
			await #expect(throws: CloudProviderError.itemNotFound) { try await makePreflight().prepareMove(from: CloudPath("/a"), to: CloudPath("/folder/b"), type: .file, operation: "moveFile") }
			#expect(lookups.calls == ["0/a"])
		}

		@Test
		func moveLooksUpTargetAfterSource() async throws {
			let preflight = makePreflight { name, folderItem in
				name == "a" ? BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "A", itemType: .file) : nil
			}

			let move = try await preflight.prepareMove(from: CloudPath("/a"), to: CloudPath("/folder/b"), type: .file, operation: "moveFile")

			#expect(lookups.calls == ["0/a", "D/b"])
			#expect(move.source.identifier == "A")
			#expect(move.sourceParent == BoxItem.rootItem)
			#expect(move.targetParent.identifier == "D")
		}

		/// The server may have applied a move whose request failed, e.g., with a refusal after an earlier attempt. Its source's and target's rows therefore go, and a read that began before the move can't cache the target path.
		@Test
		func moveWithFailedRequestEvictsRowsAndRefusesOlderRead() async throws {
			let preflight = makePreflight()
			let move = try await preflight.prepareMove(from: CloudPath("/file"), to: CloudPath("/folder/new"), type: .file, operation: "moveFile")
			let targetItem = BoxItem(cloudPath: CloudPath("/folder/new"), identifier: "T", itemType: .file)
			try cache.addOrUpdate(targetItem)
			try #require(cache.get(CloudPath("/file")) != nil)

			await #expect(throws: CloudProviderError.quotaInsufficient) {
				try await preflight.commitMove(move, to: targetItem.cloudPath, request: {
					throw CloudProviderError.quotaInsufficient
				})
			}

			#expect(cache.get(CloudPath("/file")) == nil)
			#expect(cache.get(targetItem.cloudPath) == nil)
			let readItem = BoxItem(cloudPath: targetItem.cloudPath, identifier: "R", itemType: .file)
			#expect(try !cache.addOrUpdate(readItem, ifStillBelow: move.targetParent, unchangedSince: move.changeMark).didSave)
		}

		// MARK: - Commits

		/// The server may have applied a delete whose request failed, so the item's row goes, and a read that began before the delete can't cache it again.
		@Test
		func deleteWithFailedRequestEvictsRowAndRefusesOlderRead() async throws {
			let item = try #require(cache.get(CloudPath("/file")))
			let mark = try cache.changeMark()

			await #expect(throws: CloudProviderError.quotaInsufficient) {
				try await makePreflight().commitDelete(item, request: {
					throw CloudProviderError.quotaInsufficient
				})
			}

			#expect(cache.get(item.cloudPath) == nil)
			#expect(try !cache.addOrUpdate(item, ifStillBelow: BoxItem.rootItem, unchangedSince: mark).didSave)
		}

		@Test
		func deleteWithSuccessfulRequestEvictsRow() async throws {
			let item = try #require(cache.get(CloudPath("/file")))

			try await makePreflight().commitDelete(item, request: {})

			#expect(cache.get(item.cloudPath) == nil)
		}

		@Test(arguments: [true, false])
		func failedCommitOfFailedRequestIsLoggedAndRequestErrorIsThrown(isMove: Bool) async throws {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			let preflight = makePreflight()
			let move = try await preflight.prepareMove(from: CloudPath("/file"), to: CloudPath("/folder/new"), type: .file, operation: "moveFile")
			let item = try #require(cache.get(CloudPath("/link")))
			try await refuseChangeRecords()

			await #expect(throws: CloudProviderError.quotaInsufficient) {
				if isMove {
					try await preflight.commitMove(move, to: CloudPath("/folder/new"), request: {
						throw CloudProviderError.quotaInsufficient
					})
				} else {
					try await preflight.commitDelete(item, request: {
						throw CloudProviderError.quotaInsufficient
					})
				}
			}

			#expect(logCapture.messages.count(where: { $0.hasPrefix("TestProvider: commit") && $0.contains("failed to clear the cache with error:") }) == 1)
		}

		/// A failed write of a successful request's commit is thrown, so that the caller doesn't take the mutation for committed while the old identifier is still cached.
		@Test(arguments: [true, false])
		func failedCommitOfSuccessfulRequestThrowsCacheError(isMove: Bool) async throws {
			let preflight = makePreflight()
			let move = try await preflight.prepareMove(from: CloudPath("/file"), to: CloudPath("/folder/new"), type: .file, operation: "moveFile")
			let item = try #require(cache.get(CloudPath("/link")))
			try await refuseChangeRecords()

			await #expect(throws: DatabaseError.self) {
				if isMove {
					try await preflight.commitMove(move, to: CloudPath("/folder/new"), request: {
						BoxItem(cloudPath: CloudPath("/folder/new"), identifier: "F", itemType: .file)
					})
				} else {
					try await preflight.commitDelete(item, request: {})
				}
			}
		}

		// MARK: - Targets

		/// The folder's cached row changes during the target's lookup, and the returned folder is still the one that the target was looked up in.
		@Test
		func targetIsJudgedInReturnedFolder() async throws {
			let cache = cache
			let preflight = makePreflight { _, _ in
				try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder"), identifier: "E", itemType: .folder))
				return nil
			}

			let parentItem = try await preflight.prepareCreateFolder(at: CloudPath("/folder/new")).parent

			#expect(lookups.calls == ["D/new"])
			#expect(parentItem.identifier == "D")
		}

		@Test
		func targetCheckIgnoresAndKeepsCachedRow() async throws {
			let cachedItem = BoxItem(cloudPath: CloudPath("/folder/gone"), identifier: "G", itemType: .folder)
			try cache.addOrUpdate(cachedItem)
			let preflight = makePreflight { name, folderItem in
				name == "taken" ? BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "T", itemType: .file) : nil
			}

			_ = try await preflight.prepareCreateFolder(at: CloudPath("/folder/gone"))
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await preflight.prepareCreateFolder(at: CloudPath("/folder/taken")) }

			#expect(lookups.calls == ["D/gone", "D/taken"])
			#expect(cache.get(cachedItem.cloudPath) == cachedItem)
			#expect(cache.get(CloudPath("/folder/taken")) == nil)
		}

		/// The target's folder was deleted and created again (`E`), so the first call drops the outdated row, and the second one looks the folder up in its parent.
		@Test
		func folderMissingAtTargetLookupThrowsParentFolderDoesNotExistAndIsLookedUpByNextCall() async throws {
			let folderItem = try #require(cache.get(CloudPath("/folder")))
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			let operations: [(name: String, prepare: (IdentifierAddressedPreflight<BoxItem>) async throws -> BoxItem)] = [
				("createFolder", { try await $0.prepareCreateFolder(at: CloudPath("/folder/new")).parent }),
				("upload", { try await $0.prepareUpload(from: localURL, to: CloudPath("/folder/new"), mode: .replace).parent }),
				("move", { try await $0.prepareMove(from: CloudPath("/file"), to: CloudPath("/folder/new"), type: .file, operation: "moveFile").targetParent })
			]
			for (name, prepare) in operations {
				try cache.addOrUpdate(folderItem)
				let lookups = LookupRecorder()
				let preflight = makePreflight(recordingIn: lookups, lookUp: lookUp(in: ["0": ["folder": "E"], "E": [:]]))

				await #expect(throws: CloudProviderError.parentFolderDoesNotExist, "\(name)") { try await prepare(preflight) }
				#expect(lookups.calls == ["D/new"], "\(name)")
				#expect(cache.get(folderItem.cloudPath) == nil, "\(name)")
				#expect(cache.get(CloudPath("/file")) != nil, "\(name)")

				let parentItem = try await prepare(preflight)
				#expect(lookups.calls == ["D/new", "0/folder", "E/new"], "\(name)")
				#expect(parentItem.identifier == "E", "\(name)")
			}
		}

		/// Every folder on the target's path was replaced. Each call finds the deepest cached folder missing and drops only its row, until one starts at the root.
		@Test
		func missingFoldersOnTargetPathAreDroppedOneLevelPerCall() async throws {
			for (path, identifier) in [("/folder/sibling", "S"), ("/folder/a", "A"), ("/folder/a/sibling", "T"), ("/folder/a/b", "B")] {
				try cache.addOrUpdate(BoxItem(cloudPath: CloudPath(path), identifier: identifier, itemType: .folder))
			}
			let preflight = makePreflight(lookUp: lookUp(in: ["0": ["folder": "D2"], "D2": ["a": "A2"], "A2": ["b": "B2"], "B2": [:]]))
			let steps: [(lookup: String, droppedPath: String)] = [("B/new", "/folder/a/b"), ("A/b", "/folder/a"), ("D/a", "/folder")]
			let cachedPaths = ["/file", "/folder", "/folder/sibling", "/folder/a", "/folder/a/sibling", "/folder/a/b"]
			var keptPaths = cachedPaths

			for (lookup, droppedPath) in steps {
				keptPaths.removeAll { $0 == droppedPath || $0.hasPrefix(droppedPath + "/") }

				await #expect(throws: CloudProviderError.parentFolderDoesNotExist, "\(lookup)") { try await preflight.prepareCreateFolder(at: CloudPath("/folder/a/b/new")) }

				#expect(lookups.calls.last == lookup)
				#expect(cachedPaths.filter { cache.get(CloudPath($0)) != nil } == keptPaths, "\(lookup)")
			}
			let parentItem = try await preflight.prepareCreateFolder(at: CloudPath("/folder/a/b/new")).parent

			#expect(parentItem.identifier == "B2")
			#expect(lookups.calls == ["B/new", "A/b", "D/a", "0/folder", "D2/a", "A2/b", "B2/new"])
		}

		/// Neither a free name of a folder on the path nor an error other than `itemNotFound` shows that the searched folder is gone.
		@Test
		func freeNameOnTargetPathAndOtherErrorKeepSearchedFolder() async {
			let cases: [(targetPath: String, lookUpError: CloudProviderError?)] = [("/folder/a/new", nil), ("/folder/a/new", .unauthorized), ("/folder/new", .unauthorized)]
			for (targetPath, lookUpError) in cases {
				let name = "\(targetPath), \(lookUpError.map { "\($0)" } ?? "free name")"
				let preflight = makePreflight { _, _ in
					if let lookUpError {
						throw lookUpError
					}
					return nil
				}

				await #expect(throws: lookUpError ?? .parentFolderDoesNotExist, "\(name)") { try await preflight.prepareCreateFolder(at: CloudPath(targetPath)) }
				#expect(cache.get(CloudPath("/folder"))?.identifier == "D", "\(name)")
			}
			#expect(lookups.calls == ["D/a", "D/a", "D/new"])
		}

		/// If the lookup of a read or a source dropped the missing folder and still threw `itemNotFound`, a caller that takes this for a missing item could then delete the folder that was created again at the path.
		@Test
		func readAndSourceBelowMissingFolderKeepItsRow() async {
			let preflight = makePreflight { _, _ in throw CloudProviderError.itemNotFound }
			let operations: [(name: String, run: () async throws -> Void)] = [
				("read", { _ = try await preflight.resolve(at: CloudPath("/folder/x")) }),
				("read with parent", { _ = try await preflight.resolveWithParent(at: CloudPath("/folder/x")) }),
				("delete", { _ = try await preflight.resolveSource(at: CloudPath("/folder/x"), type: .file, operation: "deleteFile") }),
				("move", { _ = try await preflight.prepareMove(from: CloudPath("/folder/x"), to: CloudPath("/new"), type: .file, operation: "moveFile") })
			]
			for (name, run) in operations {
				await #expect(throws: CloudProviderError.itemNotFound, "\(name)") { try await run() }
				#expect(cache.get(CloudPath("/folder"))?.identifier == "D", "\(name)")
			}
			#expect(lookups.calls == Array(repeating: "D/x", count: operations.count))
		}

		/// A mutation of this provider caches the folder at its path again while the target's lookup is running, so the lookup's answer is outdated. The first path needs a lookup in the folder to resolve the target's parent, the second one only for the target itself.
		@Test(arguments: ["/folder/a/new", "/folder/new"])
		func missingFolderThatMutationCachedMeanwhileKeepsItsRow(targetPath: String) async throws {
			let cache = cache
			let folderItem = try #require(cache.get(CloudPath("/folder")))
			let preflight = makePreflight { _, _ in
				try cache.commitMutation(folderItem, ifStillBelow: BoxItem.rootItem, unchangedSince: cache.changeMark())
				throw CloudProviderError.itemNotFound
			}

			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await preflight.prepareCreateFolder(at: CloudPath(targetPath)) }

			#expect(lookups.calls.count == 1)
			#expect(cache.get(folderItem.cloudPath) == folderItem)
		}

		@Test
		func failedCacheWriteOfMissingFolderIsLoggedAndLookupErrorIsThrown() async throws {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			let preflight = makePreflight { _, _ in throw CloudProviderError.itemNotFound }
			try await refuseChangeRecords()

			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await preflight.prepareCreateFolder(at: CloudPath("/folder/new")) }

			#expect(logCapture.messages.count(where: { $0.hasPrefix("TestProvider: lookUpForTarget") && $0.contains("failed to clear the cache with error:") }) == 1)
		}

		// MARK: - Folders After a Failed Write

		/// Only the rows of folders that were replaced or are gone go. The write isn't repeated, and its error is the one thrown.
		@Test(arguments: [CloudProviderError.itemNotFound, .parentFolderDoesNotExist], [
			FolderCorrectionCase(folders: ["0/folder": "D", "D/sub": "S"], lookups: ["0/folder", "D/sub"], cachedPaths: ["/folder", "/folder/sub", "/folder/sub/a", "/folder/sub/b", "/folder/other"]),
			FolderCorrectionCase(folders: ["0/folder": "D", "D/sub": "S2"], lookups: ["0/folder", "D/sub"], cachedPaths: ["/folder", "/folder/sub", "/folder/other"]),
			FolderCorrectionCase(folders: ["0/folder": "D"], lookups: ["0/folder", "D/sub"], cachedPaths: ["/folder", "/folder/other"]),
			FolderCorrectionCase(folders: ["0/folder": "D2", "D2/sub": "S2"], lookups: ["0/folder", "D2/sub"], cachedPaths: ["/folder", "/folder/sub"])
		])
		func missingItemDuringWriteCorrectsOnlyChangedFolders(writeError: CloudProviderError, testCase: FolderCorrectionCase) async throws {
			try seedNestedItems()
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder/other"), identifier: "O", itemType: .folder))
			let preflight = makePreflight(finding: testCase.folders.mapValues { ($0, .folder) })

			await #expect(throws: writeError) {
				try await preflight.correctingFoldersIfMissing(onPathOf: CloudPath("/folder/sub/new")) {
					requests.record("write")
					throw writeError
				}
			}

			#expect(requests.calls == ["write"])
			#expect(lookups.calls == testCase.lookups)
			let paths = ["/folder", "/folder/sub", "/folder/sub/a", "/folder/sub/b", "/folder/other"]
			#expect(paths.filter { cache.get(CloudPath($0)) != nil } == testCase.cachedPaths)
			#expect(cache.get(CloudPath("/folder/sub"))?.identifier == testCase.folders.first { $0.key.hasSuffix("/sub") }?.value)
		}

		/// A concurrent move whose target folder is on the same path isn't disturbed, because no row changes and no change is recorded.
		@Test
		func failedWriteLetsOlderReadStillCacheBelowUnchangedFolder() async throws {
			let folderItem = try #require(cache.get(CloudPath("/folder")))
			let mark = try cache.changeMark()
			let preflight = makePreflight(finding: ["0/folder": ("D", .folder)])

			await #expect(throws: CloudProviderError.itemNotFound) {
				try await preflight.correctingFoldersIfMissing(onPathOf: CloudPath("/folder/new")) { throw CloudProviderError.itemNotFound }
			}

			#expect(cache.isConnected(folderItem))
			#expect(try cache.addOrUpdate(folderItem, ifStillBelow: BoxItem.rootItem, unchangedSince: mark).didSave)
		}

		@Test
		func writeWithoutMissingItemOrFolderToCheckLooksUpNothing() async throws {
			let preflight = makePreflight()
			// Its parent is standardized to the valid path `/sub`.
			let decodedPath = try JSONDecoder().decode(CloudPath.self, from: Data(#"{"path":"/folder/../sub/new"}"#.utf8))
			try #require(decodedPath.path == "/folder/../sub/new")

			#expect(try await preflight.correctingFoldersIfMissing(onPathOf: CloudPath("/folder/new")) { 1 } == 1)
			for path in [.root, CloudPath("folder/sub/new"), decodedPath] {
				await #expect(throws: CloudProviderError.itemNotFound, "\(path.path)") {
					try await preflight.correctingFoldersIfMissing(onPathOf: path) { throw CloudProviderError.itemNotFound }
				}
			}
			await #expect(throws: CloudProviderError.itemAlreadyExists) {
				try await preflight.correctingFoldersIfMissing(onPathOf: CloudPath("/folder/new")) { throw CloudProviderError.itemAlreadyExists }
			}
			await #expect(throws: CloudProviderError.itemNotFound) {
				try await preflight.correctingFoldersIfMissing(onPathOf: CloudPath("/new")) { throw CloudProviderError.itemNotFound }
			}

			#expect(lookups.calls.isEmpty)
			#expect(cache.get(CloudPath("/folder"))?.identifier == "D")
		}

		/// The description of an MSAL error can hold the account's email address, so only the error's domain and code are logged.
		@Test
		func failedLookupAfterFailedWriteIsLoggedAndWriteErrorIsThrown() async {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			let preflight = makePreflight { _, _ in throw NSError(domain: "TestDomain", code: 7, userInfo: ["account": "user@example.com"]) }

			await #expect(throws: CloudProviderError.itemNotFound) {
				try await preflight.correctingFoldersIfMissing(onPathOf: CloudPath("/folder/new")) { throw CloudProviderError.itemNotFound }
			}

			#expect(cache.get(CloudPath("/folder"))?.identifier == "D")
			#expect(logCapture.messages.count(where: { $0.hasPrefix("TestProvider: correctingFoldersIfMissing") && $0.hasSuffix("TestDomain 7") }) == 1)
			#expect(!logCapture.messages.contains { $0.contains("user@example.com") })
		}

		/// The task is cancelled during the first lookup, which is the only one for the first path, and which finds the folder or not.
		@Test(arguments: ["/folder/new", "/folder/sub/new"], [true, false])
		func cancellationDuringLookupAfterFailedWriteIsThrown(path: String, findsFolder: Bool) async throws {
			try seedNestedItems()
			let (cache, lookups) = (cache, lookups)
			let task = Task {
				let preflight = IdentifierAddressedPreflight<BoxItem>(cache: cache, providerName: "TestProvider") { name, folderItem in
					lookups.record("\(folderItem.identifier)/\(name)")
					withUnsafeCurrentTask { $0?.cancel() }
					return findsFolder ? BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "D", itemType: .folder) : nil
				}
				try await preflight.correctingFoldersIfMissing(onPathOf: CloudPath(path)) { throw CloudProviderError.itemNotFound }
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(lookups.calls == ["0/folder"])
		}

		/// The provider's own mutation caches a folder on the path again while the write runs. The lookups' answers already contain that change, so it doesn't refuse them.
		@Test
		func folderThatMutationCachedDuringFailedWriteDoesNotStopCorrection() async throws {
			try seedNestedItems()
			let cache = cache
			let folderItem = try #require(cache.get(CloudPath("/folder")))
			let preflight = makePreflight(finding: ["0/folder": ("D", .folder), "D/sub": ("S2", .folder)])

			await #expect(throws: CloudProviderError.itemNotFound) {
				try await preflight.correctingFoldersIfMissing(onPathOf: CloudPath("/folder/sub/new")) {
					try cache.commitMutation(folderItem, ifStillBelow: BoxItem.rootItem, unchangedSince: cache.changeMark())
					throw CloudProviderError.itemNotFound
				}
			}

			#expect(lookups.calls == ["0/folder", "D/sub"])
			#expect(cache.get(CloudPath("/folder/sub"))?.identifier == "S2")
		}

		// MARK: - Uploads

		@Test
		func uploadReplacesOnlyFileAndOnlyIfModeAllows() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			let preflight = makePreflight { name, folderItem in
				let itemType: CloudItemType = switch name {
				case "folder": .folder
				case "link": .symlink
				default: .file
				}
				return BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: name, itemType: itemType)
			}

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await preflight.prepareUpload(from: localURL, to: CloudPath("/folder/file"), mode: .createOnly) }
			for mode in [CloudUploadMode.replace, .replaceVersion(CloudItemVersion("1"))] {
				await #expect(throws: CloudProviderError.itemAlreadyExists, "\(mode)") { try await preflight.prepareUpload(from: localURL, to: CloudPath("/folder/folder"), mode: mode) }
				await #expect(throws: CloudProviderError.itemAlreadyExists, "\(mode)") { try await preflight.prepareUpload(from: localURL, to: CloudPath("/folder/link"), mode: mode) }
				let upload = try await preflight.prepareUpload(from: localURL, to: CloudPath("/folder/file"), mode: mode)

				#expect(upload.file.size == 7, "\(mode)")
				#expect(upload.parent.identifier == "D", "\(mode)")
				#expect(upload.existing?.identifier == "file", "\(mode)")
			}
		}

		@Test
		func uploadToFreeNameIsRefusedOnlyForVersion() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			let preflight = makePreflight()

			for mode in [CloudUploadMode.createOnly, .replace] {
				let upload = try await preflight.prepareUpload(from: localURL, to: CloudPath("/folder/new"), mode: mode)
				#expect(upload.existing == nil, "\(mode)")
			}
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await preflight.prepareUpload(from: localURL, to: CloudPath("/folder/new"), mode: .replaceVersion(CloudItemVersion("1"))) }
		}

		@Test
		func fastPathIsTriedOnlyForReplacingCachedFile() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder/cached"), identifier: "C", itemType: .file))
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder/sub"), identifier: "S", itemType: .folder))
			let fastPathCalls = LookupRecorder()
			let fastPath: (BoxItem, BoxItem) async throws -> BoxItem? = { cachedItem, parentItem in
				fastPathCalls.record("\(parentItem.identifier)/\(cachedItem.identifier)")
				return cachedItem
			}
			let preflight = makePreflight()

			let existingItem = try await preflight.prepareUpload(from: localURL, to: CloudPath("/folder/cached"), mode: .replace, fastPath: fastPath).existing
			let existingItemOfVersion = try await preflight.prepareUpload(from: localURL, to: CloudPath("/folder/cached"), mode: .replaceVersion(CloudItemVersion("1")), fastPath: fastPath).existing
			_ = try await preflight.prepareUpload(from: localURL, to: CloudPath("/folder/sub"), mode: .replace, fastPath: fastPath)
			_ = try await preflight.prepareUpload(from: localURL, to: CloudPath("/folder/cached"), mode: .createOnly, fastPath: fastPath)
			_ = try await preflight.prepareUpload(from: localURL, to: CloudPath("/folder/new"), mode: .replace, fastPath: fastPath)

			#expect(existingItem?.identifier == "C")
			#expect(existingItemOfVersion?.identifier == "C")
			#expect(fastPathCalls.calls == ["D/C", "D/C"])
			#expect(lookups.calls == ["D/sub", "D/cached", "D/new"])
		}

		@Test
		func unconfirmedFastPathFallsBackToLookup() async throws {
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder/cached"), identifier: "C", itemType: .file))
			let preflight = makePreflight { name, folderItem in
				BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "N", itemType: .file)
			}

			let existingItem = try await preflight.prepareUpload(from: makeLocalFile(in: tmpDirURL, named: "local.txt"), to: CloudPath("/folder/cached"), mode: .replace, fastPath: { _, _ in nil }).existing

			#expect(existingItem?.identifier == "N")
			#expect(lookups.calls == ["D/cached"])
		}

		@Test
		func fastPathErrorIsThrownWithoutLookup() async throws {
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder/cached"), identifier: "C", itemType: .file))

			await #expect(throws: CloudProviderError.unauthorized) { try await makePreflight().prepareUpload(from: makeLocalFile(in: tmpDirURL, named: "local.txt"), to: CloudPath("/folder/cached"), mode: .replace, fastPath: { _, _ in throw CloudProviderError.unauthorized }) }
			#expect(lookups.calls.isEmpty)
		}

		// MARK: - Refused Uploads

		/// The cached file isn't the one in the cloud, so the next operation has to look the path up, and a listing that is still running must not cache the file again.
		@Test(arguments: [CloudProviderError.itemAlreadyExists, .parentFolderDoesNotExist])
		func refusedUploadOfVersionDropsRowAndRefusesOlderRead(refusal: CloudProviderError) async throws {
			let item = BoxItem(cloudPath: CloudPath("/folder/cached"), identifier: "C", itemType: .file)
			try cache.addOrUpdate(item)
			let folderItem = try #require(cache.get(CloudPath("/folder")))
			let mark = try cache.changeMark()

			await #expect(throws: refusal) { try await makePreflight().performUpload(to: item.cloudPath, mode: .replaceVersion(CloudItemVersion("1"))) { throw refusal } }

			#expect(cache.get(item.cloudPath) == nil)
			#expect(try !cache.addOrUpdate(item, ifStillBelow: folderItem, unchangedSince: mark).didSave)
		}

		@Test(arguments: [
			(CloudUploadMode.createOnly, CloudProviderError.itemAlreadyExists),
			(.replace, .itemAlreadyExists),
			(.replaceVersion(CloudItemVersion("1")), .quotaInsufficient)
		])
		func otherFailureOfUploadKeepsRow(mode: CloudUploadMode, error: CloudProviderError) async throws {
			let item = try #require(cache.get(CloudPath("/file")))

			await #expect(throws: error) { try await makePreflight().performUpload(to: item.cloudPath, mode: mode) { throw error } }

			#expect(cache.get(item.cloudPath) == item)
		}

		@Test
		func failedCacheWriteOfRefusedUploadIsLoggedAndRefusalIsThrown() async throws {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			try await refuseChangeRecords()

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await makePreflight().performUpload(to: CloudPath("/file"), mode: .replaceVersion(CloudItemVersion("1"))) { throw CloudProviderError.itemAlreadyExists } }

			#expect(logCapture.messages.count(where: { $0.hasPrefix("TestProvider: performUpload") && $0.contains("failed to clear the cache with error:") }) == 1)
		}

		// MARK: - Change Marks

		/// The mark precedes the resolution, so that a change during the lookup of the target's folder refuses the mutation's commit.
		@Test(arguments: ["createFolder", "upload", "move"])
		func markPrecedesResolutionOfColdParent(operation: String) async throws {
			let cache = cache
			let target = BoxItem(cloudPath: CloudPath("/cold/new"), identifier: "N", itemType: .file)
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			let preflight = makePreflight { name, _ in
				guard name == "cold" else {
					return nil
				}
				try cache.invalidate(target)
				return BoxItem(cloudPath: CloudPath("/cold"), identifier: "C", itemType: .folder)
			}

			let (parent, mark): (BoxItem, ChangeMark)
			switch operation {
			case "createFolder":
				let creation = try await preflight.prepareCreateFolder(at: target.cloudPath)
				(parent, mark) = (creation.parent, creation.changeMark)
			case "upload":
				let upload = try await preflight.prepareUpload(from: localURL, to: target.cloudPath, mode: .createOnly)
				(parent, mark) = (upload.parent, upload.changeMark)
			default:
				let move = try await preflight.prepareMove(from: CloudPath("/file"), to: target.cloudPath, type: .file, operation: "moveFile")
				(parent, mark) = (move.targetParent, move.changeMark)
			}
			try cache.commitMutation(target, ifStillBelow: parent, unchangedSince: mark)

			#expect(cache.get(target.cloudPath) == nil)
		}

		// MARK: - Cancellation

		/// A cancellation during the last lookup stops the mutation, which would otherwise send its request next.
		@Test
		func cancellationDuringLastLookupThrowsCancellationError() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			let operations: [(name: String, run: @Sendable (IdentifierAddressedPreflight<BoxItem>) async throws -> Void)] = [
				("createFolder", { _ = try await $0.prepareCreateFolder(at: CloudPath("/folder/new")) }),
				("upload", { _ = try await $0.prepareUpload(from: localURL, to: CloudPath("/folder/new"), mode: .replace) }),
				("move", { _ = try await $0.prepareMove(from: CloudPath("/file"), to: CloudPath("/folder/new"), type: .file, operation: "moveFile") }),
				("delete", { _ = try await $0.resolveSource(at: CloudPath("/folder/a"), type: .file, operation: "deleteFile") })
			]
			for (name, run) in operations {
				let cache = cache
				let task = Task {
					let preflight = IdentifierAddressedPreflight(cache: cache, providerName: "TestProvider") { name, folderItem in
						withUnsafeCurrentTask { $0?.cancel() }
						return name == "a" ? BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: "A", itemType: .file) : nil
					}
					try await run(preflight)
				}

				await #expect(throws: CancellationError.self, "\(name)") { try await cancellingValue(of: task) }
			}
		}

		/// A move's or a delete's request that throws `CancellationError` in a cancelled task, e.g., after its session was invalidated, may have been applied, so it still commits. The commit's write doesn't check for cancellation.
		@Test(arguments: [true, false])
		func cancellationDuringRequestThrowsCancellationErrorAndEvictsRows(isMove: Bool) async throws {
			let move = try await makePreflight().prepareMove(from: CloudPath("/file"), to: CloudPath("/folder/new"), type: .file, operation: "moveFile")
			let item = try #require(cache.get(CloudPath("/file")))
			let cache = cache
			let task = Task {
				let preflight = IdentifierAddressedPreflight(cache: cache, providerName: "TestProvider") { _, _ in nil }
				let cancellingRequest: () async throws -> Void = {
					withUnsafeCurrentTask { $0?.cancel() }
					throw CancellationError()
				}
				if isMove {
					try await preflight.commitMove(move, to: CloudPath("/folder/new"), request: {
						try await cancellingRequest()
						return item
					})
				} else {
					try await preflight.commitDelete(item, request: cancellingRequest)
				}
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(cache.get(item.cloudPath) == nil)
		}

		// MARK: - Helpers

		/// Creates a preflight whose lookups are recorded as `<folder identifier>/<name>`. Without `lookUp`, every name is free.
		private func makePreflight(lookUp: @escaping (String, BoxItem) async throws -> BoxItem? = { _, _ in nil }) -> IdentifierAddressedPreflight<BoxItem> {
			return makePreflight(recordingIn: lookups, lookUp: lookUp)
		}

		private func makePreflight(recordingIn lookups: LookupRecorder, lookUp: @escaping (String, BoxItem) async throws -> BoxItem?) -> IdentifierAddressedPreflight<BoxItem> {
			return IdentifierAddressedPreflight(cache: cache, providerName: "TestProvider") { name, folderItem in
				lookups.record("\(folderItem.identifier)/\(name)")
				return try await lookUp(name, folderItem)
			}
		}

		/// Looks names up in the folders of a cloud, which are given by their identifiers with the identifiers of their subfolders by name. A folder that isn't among them is gone.
		private func lookUp(in folders: [String: [String: String]]) -> (String, BoxItem) async throws -> BoxItem? {
			return { name, folderItem in
				guard let subfolders = folders[folderItem.identifier] else {
					throw CloudProviderError.itemNotFound
				}
				return subfolders[name].map { BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: $0, itemType: .folder) }
			}
		}

		/// Creates a preflight that finds the items of the given identifiers and types under `<folder identifier>/<name>` and no others.
		private func makePreflight(finding items: [String: (identifier: String, itemType: CloudItemType)]) -> IdentifierAddressedPreflight<BoxItem> {
			return makePreflight { name, folderItem in
				items["\(folderItem.identifier)/\(name)"].map { BoxItem(cloudPath: folderItem.cloudPath.appendingPathComponent(name), identifier: $0.identifier, itemType: $0.itemType) }
			}
		}

		/// Reads the item at the path and returns its identifier. Each request is recorded as the identifier of its item, and it reports the items of `leftItems` elsewhere and those of `goneItems` as missing.
		private func read(_ path: String, with preflight: IdentifierAddressedPreflight<BoxItem>, rereadDelays: [Duration] = [], leftBy leftItems: Set<String> = [], gone goneItems: Set<String> = []) async throws -> String {
			return try await preflight.read(at: CloudPath(path), rereadDelays: rereadDelays, sleep: sleeps.sleep(for:)) { read in
				requests.record(read.item.identifier)
				if leftItems.contains(read.item.identifier) {
					throw ItemLeftPathError()
				}
				if goneItems.contains(read.item.identifier) {
					throw CloudProviderError.itemNotFound
				}
				return read.item.identifier
			}
		}

		/// Caches the folder `/folder/sub` (`S`) with the files `a` (`A`) and `b` (`B`).
		private func seedNestedItems() throws {
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder/sub"), identifier: "S", itemType: .folder))
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder/sub/a"), identifier: "A", itemType: .file))
			try cache.addOrUpdate(BoxItem(cloudPath: CloudPath("/folder/sub/b"), identifier: "B", itemType: .file))
		}

		/// Makes every write that records a change fail, as a full disk would.
		private func refuseChangeRecords() async throws {
			try await cache.dbQueue.write { db in
				try db.execute(sql: "CREATE TRIGGER refuseChangeRecords BEFORE INSERT ON ChangeRecords BEGIN SELECT RAISE(ABORT, 'refused'); END")
			}
		}
	}
}

struct FolderCorrectionCase {
	/// The identifiers of the folders in the cloud, by the calls that look them up.
	let folders: [String: String]
	let lookups: [String]
	/// The paths that are still cached after the lookups.
	let cachedPaths: [String]
}

private final class LookupRecorder: Sendable {
	private let recordedCalls = OSAllocatedUnfairLock(initialState: [String]())

	var calls: [String] {
		return recordedCalls.withLock { $0 }
	}

	func record(_ call: String) {
		recordedCalls.withLock { $0.append(call) }
	}
}
