//
//  LocalFileSystemTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 20.07.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class LocalFileSystemTests {
		let tmpDirURL: URL
		let provider: LocalFileSystemProvider
		private var lockedURLs: [URL] = []

		init() throws {
			let tmpDirURL = try makeTemporaryDirectory()
			self.provider = try LocalFileSystemProvider(rootURL: tmpDirURL)
			self.tmpDirURL = tmpDirURL
		}

		deinit {
			for lockedURL in lockedURLs {
				do {
					try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedURL.path)
				} catch {
					Issue.record(error)
				}
			}
			removeItemRecordingFailure(at: tmpDirURL)
		}

		@Test
		func testFetchItemMetadata() async throws {
			_ = try makeLocalFile(in: tmpDirURL, named: "file", content: "hello world")
			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/file"))
			#expect(metadata.name == "file")
			#expect(metadata.cloudPath.path == "/file")
			#expect(metadata.itemType == .file)
			#expect(metadata.lastModifiedDate != nil)
			#expect(metadata.size == 11)
		}

		/// The root has no parent, so its metadata can't name it by the parent's path and the root folder's name.
		@Test
		func fetchItemMetadataOfRootReturnsRootPath() async throws {
			try makeFile()
			let metadata = try await provider.fetchItemMetadata(at: .root)
			#expect(metadata.cloudPath == .root)
			#expect(metadata.itemType == .folder)
			let itemList = try await provider.fetchItemList(forFolderAt: metadata.cloudPath, withPageToken: nil)
			#expect(itemList.items.map(\.cloudPath) == [CloudPath("/file")])
		}

		@Test
		func fetchItemMetadataWithNotFoundError() async {
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/file")) }
		}

		@Test(arguments: ["/file/child", "/file/child/grandchild"])
		func fetchItemMetadataBelowFile(path: String) async throws {
			try makeFile()
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath(path)) }
			#expect(try await !provider.checkForItemExistence(at: CloudPath(path)))
		}

		@Test
		func testFetchItemList() async throws {
			let dirURL = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: false, attributes: nil)
			let fileURL = tmpDirURL.appending(component: "file", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			let items = itemList.items.sorted { $0.name < $1.name }
			#expect(items.map(\.name) == ["dir", "file"])
			#expect(items.map(\.cloudPath) == [CloudPath("/dir"), CloudPath("/file")])
			#expect(itemList.nextPageToken == nil)
			try assertDirectoryContentCacheIsEmpty(provider.cache)
		}

		@Test
		func fetchItemListInterleavedWithAnotherListingOfTheSameFolder() async throws {
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, maxPageSize: 2)
			let names = (0 ..< 5).map { "file \($0)" }
			for name in names {
				FileManager.default.createFile(atPath: tmpDirURL.appending(component: name, directoryHint: .notDirectory).path, contents: nil, attributes: nil)
			}

			let firstPage = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			let deletedName = try #require(firstPage.items.first).name
			try FileManager.default.removeItem(at: tmpDirURL.appending(component: deletedName, directoryHint: .notDirectory))
			let otherItemList = try await provider.fetchItemListExhaustively(forFolderAt: CloudPath("/"))
			let itemList = try await provider.fetchItemListExhaustively(forFolderAt: CloudPath("/"), appendTo: firstPage)

			#expect(names == itemList.items.map(\.name).sorted())
			#expect(names.filter { $0 != deletedName } == otherItemList.items.map(\.name).sorted())
		}

		/// The listing reads the metadata of its items in groups. The deleted item is in the middle of the second one, whose metadata is read only after the first one was saved.
		@Test
		func fetchItemListLeavesOutOnlyItemDeletedMeanwhile() async throws {
			let groupSize = LocalFileSystemProvider.maxItemsPerCoordination
			for index in 0 ..< groupSize * 2 + 1 {
				_ = try makeLocalFile(in: tmpDirURL, named: "file \(index)", content: "")
			}
			let enumerator = try #require(FileManager.default.enumerator(at: tmpDirURL, includingPropertiesForKeys: [], options: .skipsSubdirectoryDescendants))
			let names = enumerator.compactMap { ($0 as? URL)?.lastPathComponent }
			let deletedName = names[groupSize + groupSize / 2]
			let deletedURL = tmpDirURL.appending(component: deletedName, directoryHint: .notDirectory)
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max)) { count in
				if count == 1 {
					try? FileManager.default.removeItem(at: deletedURL)
				}
			}
			let provider = LocalFileSystemProvider(rootURL: tmpDirURL, cache: cache, securityScopedAccess: SecurityScopedAccessRecorder().securityScopedAccess)

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)

			#expect(!FileManager.default.fileExists(atPath: deletedURL.path))
			#expect(itemList.items.map(\.name).sorted() == names.filter { $0 != deletedName }.sorted())
		}

		@Test(arguments: ["dir/renamed", "link/renamed"])
		func fetchItemListLeavesOutItemMovedToAnotherFolderButNotRenamedOne(newPath: String) async throws {
			let items = try await fetchItemList(whileMoving: ["dir/a": "other/a", "dir/b": newPath], reaching: "renamed")
			#expect(items.map(\.cloudPath) == [CloudPath("/dir/renamed")])
		}

		@Test
		func fetchItemListReturnsItemThatTookPlaceOfMovedOne() async throws {
			let items = try await fetchItemList(whileMoving: ["dir/a": "other/a", "dir/b": "dir/renamed"], thenCreating: "dir/a", reaching: "renamed")
			#expect(items.map(\.cloudPath) == [CloudPath("/dir/a"), CloudPath("/dir/renamed")])
			#expect(items.first?.size == "new file".utf8.count)
		}

		@Test
		func fetchItemListReturnsRenamedItemAndTheOneThatTookItsPlace() async throws {
			let items = try await fetchItemList(whileMoving: ["dir/a": "dir/renamed"], thenCreating: "dir/a", reaching: "renamed")
			#expect(items.map(\.cloudPath) == [CloudPath("/dir/a"), CloudPath("/dir/b"), CloudPath("/dir/renamed")])
			#expect(items.map(\.size) == ["new file".utf8.count, 0, 0])
		}

		@Test
		func fetchItemListReturnsItemOnceThatTookNameOfAnotherListedOne() async throws {
			let items = try await fetchItemList(whileMoving: ["dir/a": "dir/renamed", "dir/b": "dir/a"], reaching: "renamed")
			#expect(items.map(\.cloudPath) == [CloudPath("/dir/a"), CloudPath("/dir/renamed")])
		}

		/// The other program renames the file, writes a new one under the old name and deletes the renamed one. That leaves nothing at the URL to which the listing's access followed the file.
		@Test
		func fetchItemListReturnsItemThatTookPlaceOfRenamedAndDeletedOne() async throws {
			let folderURL = try makeFolder(withFileNamed: "a")
			let fileURL = folderURL.appending(component: "a", directoryHint: .notDirectory)
			let renamedURL = folderURL.appending(component: "renamed", directoryHint: .notDirectory)
			let mover = FilePresenterThatMoves(fileURL, from: fileURL, to: renamedURL) {
				try Data("new file".utf8).write(to: fileURL)
				try FileManager.default.removeItem(at: renamedURL)
			}
			NSFileCoordinator.addFilePresenter(mover)
			defer { NSFileCoordinator.removeFilePresenter(mover) }
			let items = try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil).items
			#expect(items.map(\.name) == ["a"])
			#expect(items.map(\.size) == ["new file".utf8.count])
			#expect(mover.moveCount == 1)
		}

		/// The listing follows the rename. Before it can look for the item that took the old name, the folder is gone, so that it can't tell whether there is one.
		@Test
		func fetchItemListOfFolderMovedAfterItsItemWasReplacedThrowsNotFound() async throws {
			let folderURL = try makeFolder(withFileNamed: "a")
			let fileURL = folderURL.appending(component: "a", directoryHint: .notDirectory)
			let movedURL = tmpDirURL.appending(component: "moved", directoryHint: .isDirectory)
			let mover = FilePresenterThatMoves(fileURL, from: fileURL, to: folderURL.appending(component: "renamed", directoryHint: .notDirectory)) {
				try Data("new file".utf8).write(to: fileURL)
				// This access waits for the listing's first one, and the listing's second one waits for this. The move isn't reported, so that the listing can't follow it.
				NSFileCoordinator().coordinate(with: [.writingIntent(with: folderURL, options: .forMoving)], queue: OperationQueue()) { error in
					#expect(error == nil)
					#expect(throws: Never.self) { try FileManager.default.moveItem(at: folderURL, to: movedURL) }
				}
			}
			NSFileCoordinator.addFilePresenter(mover)
			defer { NSFileCoordinator.removeFilePresenter(mover) }
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil) }
			#expect(mover.moveCount == 1)
			#expect(try snapshot(of: movedURL).keys.sorted() == ["/a", "/renamed"])
		}

		/// The listing gives up on the item and starts over. Leaving out the item would tell the iOS app that it is deleted.
		@Test
		func fetchItemListStartsOverIfItemIsReplacedOnEachAccess() async throws {
			let fileURL = try makeFolder(withFileNamed: "a").appending(component: "a", directoryHint: .notDirectory)
			let movers = addPresentersThatReplaceFile(at: fileURL)
			defer { movers.forEach { NSFileCoordinator.removeFilePresenter($0) } }
			let items = try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil).items
			// Only a new enumeration finds the file that the last presenter adds.
			#expect(items.map(\.name).sorted() == ["a", "added"])
			#expect(items.first { $0.name == "a" }?.size == "new file".utf8.count)
			#expect(movers.map(\.moveCount) == movers.map { _ in 1 })
		}

		/// The access that followed the renamed item doesn't protect its old URL, where the other program is still writing.
		@Test
		func fetchItemListWaitsForWriterOfItemThatTookPlaceOfRenamedOne() async throws {
			let folderURL = try makeFolder(withFileNamed: "a")
			let fileURL = folderURL.appending(component: "a", directoryHint: .notDirectory)
			let mover = FilePresenterThatMoves(fileURL, from: fileURL, to: folderURL.appending(component: "renamed", directoryHint: .notDirectory)) {
				NSFileCoordinator().coordinate(with: [.writingIntent(with: fileURL)], queue: OperationQueue()) { error in
					#expect(error == nil)
					#expect(throws: Never.self) {
						try Data().write(to: fileURL)
						Thread.sleep(forTimeInterval: 0.2)
						try Data("new file".utf8).write(to: fileURL)
					}
				}
			}
			NSFileCoordinator.addFilePresenter(mover)
			defer { NSFileCoordinator.removeFilePresenter(mover) }
			let items = try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil).items
			#expect(items.map(\.name).sorted() == ["a", "renamed"])
			#expect(items.first { $0.name == "a" }?.size == "new file".utf8.count)
			#expect(mover.moveCount == 1)
		}

		/// The deleted folder can't show anymore that the item was moved out of it.
		@Test
		func fetchItemListOfFolderDeletedAfterItsItemWasMovedOutThrowsNotFound() async throws {
			let folderURL = try makeFolder(withFileNamed: "a")
			let fileURL = folderURL.appending(component: "a", directoryHint: .notDirectory)
			let mover = FilePresenterThatMoves(fileURL, from: fileURL, to: tmpDirURL.appending(component: "moved", directoryHint: .notDirectory)) {
				try FileManager.default.removeItem(at: folderURL)
			}
			NSFileCoordinator.addFilePresenter(mover)
			defer { NSFileCoordinator.removeFilePresenter(mover) }
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil) }
			#expect(mover.moveCount == 1)
		}

		/// The iOS app takes a missing item for a deleted one and drops its downloaded copy.
		@Test
		func fetchItemListKeepsItemsOfFolderMovedMeanwhile() async throws {
			let items = try await fetchItemList(whileMoving: ["dir": "other/dir"], reaching: "a")
			#expect(items.map(\.cloudPath) == [CloudPath("/dir/a"), CloudPath("/dir/b")])
		}

		/// The first group of items is read before the folder changes. The items of the second one can't be found afterwards, except in a fuller copy, where only the folder's identity shows the change.
		@Test(arguments: FolderChange.allCases)
		func fetchItemListOfFolderThatChangesBetweenTwoGroups(change: FolderChange) async throws {
			let folderURL = try makeFolderWithTwoGroups()
			let movedURL = tmpDirURL.appending(component: "moved", directoryHint: .isDirectory)
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max)) { count in
				if count == 1 {
					#expect(throws: Never.self) { try change.apply(to: folderURL, movedURL: movedURL) }
				}
			}
			let provider = LocalFileSystemProvider(rootURL: tmpDirURL, cache: cache, securityScopedAccess: SecurityScopedAccessRecorder().securityScopedAccess)
			let names = await Result { try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil).items.map(\.name) }
			switch change {
			case .moved, .deleted:
				#expect(throws: CloudProviderError.itemNotFound) { try names.get() }
			case .replaced:
				#expect(try names.get() == ["new"])
			case .replacedByFullerCopy:
				#expect(try names.get().count == LocalFileSystemProvider.maxItemsPerCoordination + 2)
				#expect(try names.get().contains("new"))
			case .replacedByFile:
				#expect(throws: CloudProviderError.itemTypeMismatch) { try names.get() }
			}
			#expect(cache.saveCount >= LocalFileSystemProvider.maxItemsPerCoordination)
		}

		/// Another program moves the folder away when the listing asks for the item of the second group, and back once the listing has looked for it. The folder is the same at the end, so only the lookup of the item can notice that it was gone.
		@Test
		func fetchItemListOfFolderMovedAwayAndBackReturnsAllItems() async throws {
			let folderURL = try makeFolderWithTwoGroups()
			let movedURL = tmpDirURL.appending(component: "moved", directoryHint: .isDirectory)
			let enumerator = try #require(FileManager.default.enumerator(at: folderURL, includingPropertiesForKeys: [], options: .skipsSubdirectoryDescendants))
			let itemURLs = enumerator.compactMap { $0 as? URL }
			let lastItemURL = try folderURL.appending(component: #require(itemURLs.last).lastPathComponent, directoryHint: .notDirectory)
			let mover = FilePresenterThatMoves(lastItemURL, from: folderURL, to: movedURL, reportsMove: false) {
				// The listing asked first, so this access waits until the listing has looked for the item.
				NSFileCoordinator().coordinate(with: [.writingIntent(with: folderURL, options: .forMoving)], queue: OperationQueue()) { error in
					#expect(error == nil)
					#expect(throws: Never.self) { try FileManager.default.moveItem(at: movedURL, to: folderURL) }
				}
			}
			defer { NSFileCoordinator.removeFilePresenter(mover) }
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max)) { count in
				if count == 1 {
					NSFileCoordinator.addFilePresenter(mover)
				}
			}
			let provider = LocalFileSystemProvider(rootURL: tmpDirURL, cache: cache, securityScopedAccess: SecurityScopedAccessRecorder().securityScopedAccess)
			let items = try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil).items
			#expect(items.map(\.name).sorted() == itemURLs.map(\.lastPathComponent).sorted())
			#expect(mover.moveCount == 1)
		}

		/// The last step of a listing waits for a program that holds the folder, and that wait can't be cancelled. The listing must therefore notice a cancellation before it.
		@Test
		func cancelledFetchItemListDoesNotWaitForWriterOfFolder() async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let isListingFinished = DispatchSemaphore(value: 0)
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max)) { _ in
				let isWriting = DispatchSemaphore(value: 0)
				NSFileCoordinator().coordinate(with: [.writingIntent(with: folderURL, options: .forReplacing)], queue: OperationQueue()) { error in
					#expect(error == nil)
					isWriting.signal()
					#expect(isListingFinished.wait(timeout: testWaitDeadline()) == .success, "The listing waits for the writer")
				}
				#expect(isWriting.wait(timeout: testWaitDeadline()) == .success)
				withUnsafeCurrentTask { $0?.cancel() }
			}
			let provider = LocalFileSystemProvider(rootURL: tmpDirURL, cache: cache, securityScopedAccess: SecurityScopedAccessRecorder().securityScopedAccess)
			let listing = Task { try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil) }
			defer { isListingFinished.signal() }
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: listing) }
			#expect(cache.saveCount == 1)
		}

		/// The other program starts once the listing has read the only item, and nothing is at the folder's path while it works.
		@Test
		func fetchItemListWaitsForWriterThatReplacesFolder() async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let movedURL = tmpDirURL.appending(component: "moved", directoryHint: .isDirectory)
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max)) { count in
				guard count == 1 else {
					return
				}
				let isFolderGone = DispatchSemaphore(value: 0)
				NSFileCoordinator().coordinate(with: [.writingIntent(with: folderURL, options: .forReplacing)], queue: OperationQueue()) { error in
					#expect(error == nil)
					#expect(throws: Never.self) {
						try FolderChange.moved.apply(to: folderURL, movedURL: movedURL)
						isFolderGone.signal()
						Thread.sleep(forTimeInterval: 0.2)
						try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)
						try Data().write(to: folderURL.appending(component: "new", directoryHint: .notDirectory))
					}
				}
				#expect(isFolderGone.wait(timeout: testWaitDeadline()) == .success)
			}
			let provider = LocalFileSystemProvider(rootURL: tmpDirURL, cache: cache, securityScopedAccess: SecurityScopedAccessRecorder().securityScopedAccess)
			let items = try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil).items
			#expect(items.map(\.name) == ["new"])
		}

		/// The folder is replaced after the first group of each attempt was read.
		@Test
		func fetchItemListOfFolderThatIsReplacedOnEachAttemptThrowsBusy() async throws {
			let folderURL = try makeFolderWithTwoGroups()
			// Each copy holds this file too, so every attempt saves the same number of items.
			_ = try makeLocalFile(in: folderURL, named: "new", content: "")
			let savesPerAttempt = LocalFileSystemProvider.maxItemsPerCoordination + 2
			let tmpDirURL = tmpDirURL
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max)) { count in
				if (count - 1).isMultiple(of: savesPerAttempt) {
					#expect(throws: Never.self) { try FolderChange.replacedByFullerCopy.apply(to: folderURL, movedURL: tmpDirURL.appending(component: "moved \(count)", directoryHint: .isDirectory)) }
				}
			}
			let provider = LocalFileSystemProvider(rootURL: tmpDirURL, cache: cache, securityScopedAccess: SecurityScopedAccessRecorder().securityScopedAccess)
			let error = await #expect(throws: POSIXError.self) { try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil) }
			#expect(error?.code == .EBUSY)
			#expect(cache.saveCount == savesPerAttempt * LocalFileSystemProvider.maxAttemptsForMovedItem)
			try assertDirectoryContentCacheIsEmpty(cache.cache)
		}

		@Test(arguments: [false, true])
		func fetchItemListOfFolderMovedBeforeItWasRead(isReplaced: Bool) async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let mover = FilePresenterThatMoves(folderURL, from: folderURL, to: tmpDirURL.appending(component: "moved", directoryHint: .isDirectory)) {
				if isReplaced {
					try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)
					try Data().write(to: folderURL.appending(component: "new", directoryHint: .notDirectory))
				}
			}
			NSFileCoordinator.addFilePresenter(mover)
			defer { NSFileCoordinator.removeFilePresenter(mover) }
			let names = await Result { try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil).items.map(\.name) }
			if isReplaced {
				#expect(try names.get() == ["new"])
			} else {
				#expect(throws: CloudProviderError.itemNotFound) { try names.get() }
			}
			#expect(mover.moveCount == 1)
		}

		@Test
		func fetchItemListGivesWayToWriterThatAsksForSecondItem() async throws {
			#expect(try await fetchItemListWithStuckWriter() == ["a", "b", "c"])
		}

		@Test
		func fetchItemListThatGivesWayLeavesOutOnlyDeletedItem() async throws {
			let deletedURL = tmpDirURL.appending(component: "c", directoryHint: .notDirectory)
			let names = try await fetchItemListWithStuckWriter { removeItemRecordingFailure(at: deletedURL) }
			#expect(names == ["a", "b"])
		}

		/// Something else writes `a` until the listing ended, so a listing that asked for `a` again would never end.
		@Test
		func fetchItemListCancelledWhileItWaitsForWriterEnds() async throws {
			let urls = try ["a", "b"].map { try makeLocalFile(in: tmpDirURL, named: $0, content: "") }
			let isWriting = TestSignal("The writer has the item")
			let isListingEnded = DispatchSemaphore(value: 0)
			let isListingWaiting = TestSignal("The listing waits")
			let isListingCancelled = TestSignal("The listing is cancelled")
			let provider = try makeProvider { _ in
				isListingWaiting.fulfill()
				await isListingCancelled.wait()
			}
			Thread.detachNewThread {
				NSFileCoordinator().coordinate(writingItemAt: urls[0], options: [], error: nil) { _ in
					isWriting.fulfill()
					isListingEnded.wait()
				}
			}
			defer {
				isListingEnded.signal()
			}
			await isWriting.wait()
			let listing = Task {
				try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			}
			await isListingWaiting.wait()
			listing.cancel()
			isListingCancelled.fulfill()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: listing) }
		}

		/// A timer that ran on would keep its file coordinator alive for seconds.
		@Test
		func fetchItemListEndsTimerOfGrantedAccess() async throws {
			for name in ["a", "b"] {
				_ = try makeLocalFile(in: tmpDirURL, named: name, content: "")
			}
			let isTimerCancelled = TestSignal("The timer is cancelled")
			let provider = try makeProvider { _ in
				do {
					// Outlasts the wait below, so that only the cancellation can end it.
					try await Task.sleep(for: testWaitTimeout * 10)
				} catch {
					isTimerCancelled.fulfill()
					throw error
				}
			}
			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			await isTimerCancelled.wait()
		}

		@Test
		func fetchItemListWithNotFoundError() async {
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil) }
		}

		@Test
		func fetchItemListWithTypeMismatchError() async {
			let dirURL = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory)
			FileManager.default.createFile(atPath: dirURL.path, contents: nil, attributes: nil)
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil) }
		}

		@Test(arguments: ["/file/child", "/file/child/grandchild"])
		func fetchItemListBelowFile(path: String) async throws {
			try makeFile()
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemList(forFolderAt: CloudPath(path), withPageToken: nil) }
		}

		@Test
		func fetchItemListFiltersHiddenItems() async throws {
			let dirURL = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: false, attributes: nil)
			let hiddenDirURL = tmpDirURL.appending(component: ".hiddenDir", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: hiddenDirURL, withIntermediateDirectories: false, attributes: nil)
			let fileURL = tmpDirURL.appending(component: "file", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
			let hiddenFileURL = tmpDirURL.appending(component: ".hiddenFile", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: hiddenFileURL.path, contents: nil, attributes: nil)
			var flaggedFileURL = try makeLocalFile(in: tmpDirURL, named: "flaggedFile", content: "")
			var resourceValues = URLResourceValues()
			resourceValues.isHidden = true
			try flaggedFileURL.setResourceValues(resourceValues)
			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			let items = itemList.items.sorted { $0.name < $1.name }
			#expect(items.map(\.name) == ["dir", "file"])
			#expect(items.map(\.cloudPath) == [CloudPath("/dir"), CloudPath("/file")])
		}

		@Test
		func fetchItemListContinuesAfterManyHiddenItems() async throws {
			for index in 0 ..< LocalFileSystemProvider.maxItemsPerCoordination * 10 {
				_ = try makeLocalFile(in: tmpDirURL, named: ".\(index)", content: "")
			}
			let names = ["a", "b", "c"]
			for name in names {
				_ = try makeLocalFile(in: tmpDirURL, named: name, content: "")
			}
			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			#expect(itemList.items.map(\.name).sorted() == names)
		}

		/// Nothing in a temporary folder is in iCloud Drive, so the test itself reports the placeholder as an iCloud item. It then also creates the file under its real name, because the listing reads the metadata there. The enumeration is over by then, so it doesn't list that file.
		@Test
		func fetchItemListKeepsPlaceholderOfOffloadedItem() async throws {
			let tmpDirURL: URL = tmpDirURL
			for name in [".file.icloud", ".hiddenFile"] {
				_ = try makeLocalFile(in: tmpDirURL, named: name, content: "")
			}
			let cache = try DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max)
			let provider = LocalFileSystemProvider(rootURL: tmpDirURL, cache: cache, securityScopedAccess: SecurityScopedAccessRecorder().securityScopedAccess, isUbiquitousItem: { url in
				guard url.lastPathComponent == ".file.icloud" else {
					return false
				}
				return FileManager.default.createFile(atPath: tmpDirURL.appending(component: "file", directoryHint: .notDirectory).path, contents: nil)
			})
			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			#expect(itemList.items.map(\.cloudPath) == [CloudPath("/file")])
		}

		@Test
		func fetchItemListKeepsSpecialCharactersOfNames() async throws {
			let names = Set(["a\nb", "a\r\nb", "a\u{2028}b", "e\u{301}", "%20", "a:b", "🔐"])
			for name in names {
				_ = try makeLocalFile(in: tmpDirURL, named: name, content: "")
			}
			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			#expect(Set(itemList.items.map(\.name)) == names)
			#expect(itemList.items.count == names.count)
		}

		@Test
		func testDownloadFile() async throws {
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "file", content: "hello world")
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			let progress = Progress(totalUnitCount: 1)
			let metadata = try await provider.downloadFile(from: CloudPath("/file"), to: localURL, progress: progress, onTaskCreation: nil)
			let expectedData = try Data(contentsOf: fileURL)
			let actualData = try Data(contentsOf: localURL)
			#expect(expectedData == actualData)
			#expect(metadata.name == "file")
			#expect(metadata.cloudPath.path == "/file")
			#expect(metadata.itemType == .file)
			#expect(try fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == metadata.lastModifiedDate)
			#expect(metadata.size == 11)
			#expect(progress.fractionCompleted == 1)
		}

		@Test
		func downloadFileWithNotFoundError() async {
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.downloadFile(from: CloudPath("/file"), to: localURL) }
		}

		@Test(arguments: ["/file/child", "/file/child/grandchild"])
		func downloadFileWithNotFoundErrorBelowFile(path: String) async throws {
			try makeFile()
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.downloadFile(from: CloudPath(path), to: localURL) }
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		@Test
		func downloadFileWithAlreadyExistsError() async {
			let fileURL = tmpDirURL.appending(component: "file", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: localURL.path, contents: nil, attributes: nil)
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.downloadFile(from: CloudPath("/file"), to: localURL) }
		}

		@Test
		func downloadFileWithTypeMismatchError() async throws {
			let fileURL = tmpDirURL.appending(component: "file", directoryHint: .notDirectory)
			try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false, attributes: nil)
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.downloadFile(from: CloudPath("/file"), to: localURL) }
		}

		@Test
		func testUploadFile() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let metadata = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: .createOnly)
			#expect(metadata.name == "file")
			#expect(metadata.cloudPath.path == "/file")
			#expect(metadata.itemType == .file)
			#expect(metadata.lastModifiedDate != nil)
			#expect(metadata.size == 11)
		}

		@Test
		func uploadFileWithReplaceExistingOnMissingRemoteFile() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let metadata = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: .replace)
			#expect(metadata.name == "file")
			#expect(metadata.cloudPath.path == "/file")
			#expect(metadata.itemType == .file)
			#expect(metadata.lastModifiedDate != nil)
			#expect(metadata.size == 11)
		}

		@Test
		func uploadFileWithReplaceExistingOnExistingRemoteFile() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			_ = try makeLocalFile(in: tmpDirURL, named: "file", content: "foo bar")
			let metadata = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: .replace)
			#expect(metadata.name == "file")
			#expect(metadata.cloudPath.path == "/file")
			#expect(metadata.itemType == .file)
			#expect(metadata.lastModifiedDate != nil)
			#expect(metadata.size == 11)
		}

		/// A file system name holds at most 255 bytes, so a temporary name that extends the file's name wouldn't fit for the longer ones.
		@Test(arguments: [218, 219, 255])
		func uploadFileWithReplaceExistingOnLongName(length: Int) async throws {
			let name = String(repeating: "a", count: length)
			let folderURL = try makeFolder(withFileNamed: name)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/dir/\(name)"), mode: .replace)
			#expect(try snapshot(of: folderURL) == ["/\(name)": Data("hello world".utf8)])
		}

		/// The process can end at any time during the copy, so until then the original has to be complete under its name.
		@Test
		func uploadFileWithReplaceExistingKeepsOriginalUntilCopyIsComplete() async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let contents = OSAllocatedUnfairLock(initialState: [String: String]())
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: (start: { _ in false }, stop: { _ in })) { _ in
				let items = try? FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil)
				for itemURL in items ?? [] {
					let name = TemporaryUploadName.matches(itemURL.lastPathComponent) ? "copy" : itemURL.lastPathComponent
					contents.withLock { $0[name] = try? String(contentsOf: itemURL, encoding: .utf8) }
				}
			}
			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .replace)
			#expect(contents.withLock { $0 } == ["file": "foo bar", "copy": "hello world"])
			#expect(try snapshot(of: folderURL) == ["/file": Data("hello world".utf8)])
		}

		/// Something else can take the name after the check of the item type. A folder can't be replaced, so the last step fails.
		@Test
		func uploadFileWithReplaceExistingLeavesNoCopyIfReplacingFails() async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: (start: { _ in false }, stop: { _ in })) { fileURL in
				removeItemRecordingFailure(at: fileURL)
				#expect(throws: Never.self) { try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false) }
			}
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .replace) }
			#expect(try snapshot(of: folderURL) == ["/file": nil])
		}

		@Test
		func uploadFileWithReplaceExistingToFolderDeletedDuringCopy() async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: (start: { _ in false }, stop: { _ in })) { _ in
				removeItemRecordingFailure(at: folderURL)
			}
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .replace) }
			#expect(!FileManager.default.fileExists(atPath: folderURL.path))
		}

		@Test
		func uploadFileWithReplaceExistingKeepsLockedOriginal() async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let filePath = folderURL.appending(component: "file", directoryHint: .notDirectory).path
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: filePath)
			let error = await #expect(throws: CocoaError.self) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .replace) }
			try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: filePath)
			#expect(error?.code == .fileWriteNoPermission)
			#expect(try snapshot(of: folderURL) == ["/file": Data("foo bar".utf8)])
		}

		/// A copy keeps the lock of its source.
		@Test(arguments: [FileAttributeKey.immutable, .appendOnly])
		func uploadLockedFileWithReplaceExisting(lock: FileAttributeKey) async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			try FileManager.default.setAttributes([lock: true], ofItemAtPath: localURL.path)
			#expect(try FileManager.default.attributesOfItem(atPath: localURL.path)[lock] as? Bool == true)
			defer {
				#expect(throws: Never.self) { try FileManager.default.setAttributes([lock: false], ofItemAtPath: localURL.path) }
			}
			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .replace)
			#expect(try snapshot(of: folderURL) == ["/file": Data("hello world".utf8)])
		}

		/// The folder refuses new names, so no copy can be made, but lets its items be deleted, so a cleanup could delete the original.
		@Test
		func uploadFileWithReplaceExistingKeepsOriginalIfFolderTakesNoNewFile() async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			// On a folder, `write` is the permission to create or rename files.
			try deny("write", at: folderURL)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let error = try await #require(throws: (any Error).self) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .replace) }
			#expect((error as? CocoaError)?.code == .fileWriteNoPermission, "\(error)")
			#expect(try snapshot(of: folderURL) == ["/file": Data("foo bar".utf8)])
		}

		/// The local file disappears after the upload has checked it, so only the copy fails.
		@Test
		func uploadFileWithReplaceExistingKeepsOriginalIfCopyFails() async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: (start: { url in
				if url.lastPathComponent == "file" {
					removeItemRecordingFailure(at: localURL)
				}
				return false
			}, stop: { _ in }))
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .replace) }
			#expect(try snapshot(of: folderURL) == ["/file": Data("foo bar".utf8)])
		}

		@Test
		func uploadFileWithVersionOfUnchangedFileReplacesIt() async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let cloudPath = CloudPath("/dir/file")
			let downloadURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			let version = try #require(try await provider.fetchItemMetadata(at: cloudPath).version)
			#expect(try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil).items.map(\.version) == [version])
			#expect(try await provider.downloadFile(from: cloudPath, to: downloadURL).version == version)
			#expect(try await provider.fetchItemMetadata(at: CloudPath("/dir")).version == nil)

			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let metadata = try await provider.uploadFile(from: localURL, to: cloudPath, mode: .replaceVersion(version))

			#expect(metadata.version == nil)
			#expect(try await provider.fetchItemMetadata(at: cloudPath).replacingVersion(with: nil) == metadata)
			#expect(try snapshot(of: folderURL) == ["/file": Data("hello world".utf8)])
		}

		@Test(arguments: [("foo", 0), ("bar foo", 0.001)])
		func uploadFileWithVersionOfChangedFileIsRefused(newContent: String, delay: TimeInterval) async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let fileURL = folderURL.appending(component: "file", directoryHint: .notDirectory)
			let date = Date(timeIntervalSinceReferenceDate: 800_000_000.5)
			try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fileURL.path)
			let version = try #require(try await provider.fetchItemMetadata(at: CloudPath("/dir/file")).version)
			try Data(newContent.utf8).write(to: fileURL)
			try FileManager.default.setAttributes([.modificationDate: date + delay], ofItemAtPath: fileURL.path)

			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .replaceVersion(version)) }

			#expect(try snapshot(of: folderURL) == ["/file": Data(newContent.utf8)])
		}

		/// The other writer saves when it learns of the upload's coordinated write, which waits for that. A comparison before the coordinated write would miss it.
		@Test
		func uploadFileWithVersionSeesChangeOfWriterThatItWaitsFor() async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let version = try #require(try await provider.fetchItemMetadata(at: CloudPath("/dir/file")).version)
			let writer = FilePresenterThatSaves("newer version", to: folderURL.appending(component: "file", directoryHint: .notDirectory))
			NSFileCoordinator.addFilePresenter(writer)
			defer { NSFileCoordinator.removeFilePresenter(writer) }

			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .replaceVersion(version)) }

			#expect(try snapshot(of: folderURL) == ["/file": Data("newer version".utf8)])
		}

		/// A writer that doesn't use file coordination saves while the upload copies the file, which takes long on another volume.
		@Test
		func uploadFileWithVersionSeesChangeDuringCopy() async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let version = try #require(try await provider.fetchItemMetadata(at: CloudPath("/dir/file")).version)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: (start: { _ in false }, stop: { _ in })) { fileURL in
				#expect(throws: Never.self) { try Data("newer version".utf8).write(to: fileURL) }
			}
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .replaceVersion(version)) }
			#expect(try snapshot(of: folderURL) == ["/file": Data("newer version".utf8)])
		}

		@Test(arguments: [false, true])
		func uploadFileWithVersionOfMissingFileIsRefused(isFolder: Bool) async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let fileURL = folderURL.appending(component: "file", directoryHint: .notDirectory)
			let version = try #require(try await provider.fetchItemMetadata(at: CloudPath("/dir/file")).version)
			try FileManager.default.removeItem(at: fileURL)
			if isFolder {
				try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false)
			}
			let items = try snapshot(of: folderURL)

			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .replaceVersion(version)) }

			#expect(try snapshot(of: folderURL) == items)
		}

		@Test
		func uploadFileThroughSymbolicLinkCopiesTarget() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let linkURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: localURL)
			let metadata = try await provider.uploadFile(from: linkURL, to: CloudPath("/file"), mode: .createOnly)
			let fileURL = tmpDirURL.appending(component: "file", directoryHint: .notDirectory)
			#expect(try fileURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false)
			#expect(try String(contentsOf: fileURL, encoding: .utf8) == "hello world")
			#expect(metadata.size == 11)
		}

		@Test
		func uploadFileWithNotFoundError() async {
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: .createOnly) }
		}

		@Test
		func uploadFileWithAlreadyExistsError() async {
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: localURL.path, contents: nil, attributes: nil)
			let fileURL = tmpDirURL.appending(component: "file", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: .createOnly) }
		}

		@Test
		func uploadFileWithTypeMismatchError() async throws {
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: false, attributes: nil)
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: .createOnly) }
		}

		@Test
		func uploadFileWithReplaceExistingAndAlreadyExistsError() async throws {
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: localURL.path, contents: nil, attributes: nil)
			let fileURL = tmpDirURL.appending(component: "dir", directoryHint: .notDirectory)
			try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false, attributes: nil)
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir"), mode: .replace) }
		}

		@Test
		func uploadFileWithParentFolderDoesNotExistError() async {
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: localURL.path, contents: nil, attributes: nil)
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: .createOnly) }
		}

		@Test(arguments: ["/file/child", "/file/child/grandchild"], [CloudUploadMode.createOnly, .replace])
		func uploadFileBelowFile(path: String, mode: CloudUploadMode) async throws {
			try makeFile()
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.uploadFile(from: localURL, to: CloudPath(path), mode: mode) }
		}

		@Test
		func testCreateFolder() async throws {
			let dirURL = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory)
			try await provider.createFolder(at: CloudPath("/dir"))
			var isDirectory: ObjCBool = false
			#expect(FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDirectory))
			#expect(isDirectory.boolValue)
		}

		@Test
		func createFolderWithAlreadyExistsError() async throws {
			let dirURL = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: false, attributes: nil)
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.createFolder(at: CloudPath("/dir")) }
		}

		@Test
		func createFolderWithParentFolderDoesNotExistError() async {
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.createFolder(at: CloudPath("/dir/dir")) }
		}

		@Test(arguments: ["/file/child", "/file/child/grandchild"])
		func createFolderBelowFile(path: String) async throws {
			try makeFile()
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.createFolder(at: CloudPath(path)) }
		}

		@Test
		func testDeleteFile() async throws {
			let fileURL = tmpDirURL.appending(component: "file", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
			try await provider.deleteFile(at: CloudPath("/file"))
			#expect(!FileManager.default.fileExists(atPath: fileURL.path))
		}

		@Test
		func deleteFileWithNotFoundError() async {
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.deleteFile(at: CloudPath("/file")) }
		}

		@Test(arguments: ["/file/child", "/file/child/grandchild"])
		func deleteFileBelowFile(path: String) async throws {
			try makeFile()
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.deleteFile(at: CloudPath(path)) }
		}

		@Test
		func testDeleteFolder() async throws {
			let dirURL = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: false, attributes: nil)
			let fileURL = tmpDirURL.appending(path: "dir/file", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
			try await provider.deleteFolder(at: CloudPath("/dir"))
			#expect(!FileManager.default.fileExists(atPath: dirURL.path))
		}

		@Test
		func testMoveFile() async throws {
			let sourceURL = tmpDirURL.appending(component: "foo", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: sourceURL.path, contents: nil, attributes: nil)
			let destinationURL = tmpDirURL.appending(component: "bar", directoryHint: .notDirectory)
			try await provider.moveFile(from: CloudPath("/foo"), to: CloudPath("/bar"))
			#expect(!FileManager.default.fileExists(atPath: sourceURL.path))
			#expect(FileManager.default.fileExists(atPath: destinationURL.path))
		}

		@Test
		func moveFileWithNotFoundError() async {
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.moveFile(from: CloudPath("/foo"), to: CloudPath("/bar")) }
		}

		@Test
		func moveFileWithAlreadyExistsError() async {
			let sourceURL = tmpDirURL.appending(component: "foo", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: sourceURL.path, contents: nil, attributes: nil)
			let destinationURL = tmpDirURL.appending(component: "bar", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: destinationURL.path, contents: nil, attributes: nil)
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.moveFile(from: CloudPath("/foo"), to: CloudPath("/bar")) }
		}

		@Test
		func moveFileWithParentFolderDoesNotExistError() async {
			let sourceURL = tmpDirURL.appending(component: "foo", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: sourceURL.path, contents: nil, attributes: nil)
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.moveFile(from: CloudPath("/foo"), to: CloudPath("/bar/baz")) }
		}

		@Test(arguments: ["/file/child", "/file/child/grandchild"])
		func moveFileWithSourceBelowFile(path: String) async throws {
			try makeFile()
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.moveFile(from: CloudPath(path), to: CloudPath("/bar")) }
			FileManager.default.createFile(atPath: tmpDirURL.appending(component: "bar", directoryHint: .notDirectory).path, contents: nil, attributes: nil)
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.moveFile(from: CloudPath(path), to: CloudPath("/bar")) }
		}

		@Test(arguments: ["/file/child", "/file/child/grandchild"])
		func moveFileWithTargetBelowFile(path: String) async throws {
			try makeFile()
			let sourceURL = tmpDirURL.appending(component: "foo", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: sourceURL.path, contents: nil, attributes: nil)
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.moveFile(from: CloudPath("/foo"), to: CloudPath(path)) }
			#expect(FileManager.default.fileExists(atPath: sourceURL.path))
		}

		@Test(arguments: ["/file/child", "/file/child/grandchild"])
		func moveFileWithMissingSourceAndTargetBelowFile(path: String) async throws {
			try makeFile()
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.moveFile(from: CloudPath("/foo"), to: CloudPath(path)) }
		}

		@Test(arguments: ["/file/child", "/file/child/grandchild"])
		func moveFolderWithTargetBelowFile(path: String) async throws {
			try makeFile()
			let sourceURL = tmpDirURL.appending(component: "foo", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: sourceURL, withIntermediateDirectories: false, attributes: nil)
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.moveFolder(from: CloudPath("/foo"), to: CloudPath(path)) }
			#expect(FileManager.default.fileExists(atPath: sourceURL.path))
		}

		@Test(arguments: [MutationGuardCase.Kind.deleteFileOfFolder, .deleteFolderOfFile, .moveFileOfFolder, .moveFolderOfFile])
		func wrongTypeMutationIsRefused(kind: MutationGuardCase.Kind) async throws {
			let childURL = tmpDirURL.appending(path: "folder/child", directoryHint: .notDirectory)
			try FileManager.default.createDirectory(at: childURL.deletingLastPathComponent(), withIntermediateDirectories: false, attributes: nil)
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "file.txt", content: "hello world")
			try "hello world".write(to: childURL, atomically: true, encoding: .utf8)
			let operation = kind.operation(localURL: fileURL)

			await #expect(throws: kind.expected) { try await operation(provider) }

			#expect(FileManager.default.fileExists(atPath: fileURL.path))
			#expect(FileManager.default.fileExists(atPath: childURL.path))
			#expect(!FileManager.default.fileExists(atPath: tmpDirURL.appending(component: "renamed", directoryHint: .notDirectory).path))
		}

		/// The root holds `/file.txt`, `/folder` and `/b`, which `/a/../b` would reach, and a file lies next to the root, which `/..` would reach. `appending(path:)` drops a NUL at the end of the path, so `/..` followed by a NUL would reach that file too, and `/` followed by a NUL would name the root. A refused operation changes nothing below the root or next to it, and `deleteFolder` of the root keeps the root.
		@Test
		func rootAndInvalidPathsAreRefusedWithoutAccess() async throws {
			let rootURL = tmpDirURL.appending(component: "root", directoryHint: .isDirectory)
			for folderName in ["folder", "b"] {
				try FileManager.default.createDirectory(at: rootURL.appending(component: folderName, directoryHint: .isDirectory), withIntermediateDirectories: true, attributes: nil)
			}
			_ = try makeLocalFile(in: rootURL, named: "file.txt", content: "hello world")
			try "hello world".write(to: rootURL.appending(path: "b/child", directoryHint: .notDirectory), atomically: true, encoding: .utf8)
			let localURL = try makeLocalFile(in: tmpDirURL, named: "sibling.txt", content: "hello world")
			let provider = try LocalFileSystemProvider(rootURL: rootURL)
			let nulPaths = ["..", "", ".", "file.txt"].map { CloudPath("/" + $0 + "\u{0}") }
			let invalidPathCases = try MutationGuardCases.makeInvalidPathCases(localURL: localURL, downloadURL: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), paths: MutationGuardCases.unresolvablePaths() + nulPaths)
			let itemsBefore = try snapshot(of: tmpDirURL)

			for testCase in MutationGuardCases.makeRootCases(localURL: localURL) + invalidPathCases {
				await #expect(throws: testCase.expected, "\(testCase.name)") { try await testCase.operation(provider) }
			}

			#expect(try snapshot(of: tmpDirURL) == itemsBefore)
		}

		/// A file operation acts on a symbolic link itself, also on one to a folder or one whose target is missing, and never on its target.
		@Test(arguments: [false, true], [false, true])
		func fileOperationOnSymbolicLinkActsOnLink(isDangling: Bool, moves: Bool) async throws {
			let dirURL = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: false, attributes: nil)
			let childURL = try makeLocalFile(in: dirURL, named: "child", content: "hello world")
			let destinationURL = isDangling ? tmpDirURL.appending(component: "missing", directoryHint: .notDirectory) : dirURL
			let linkURL = tmpDirURL.appending(component: "link", directoryHint: .notDirectory)
			let movedURL = tmpDirURL.appending(component: "moved", directoryHint: .notDirectory)
			try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: destinationURL)

			if moves {
				try await provider.moveFile(from: CloudPath("/link"), to: CloudPath("/moved"))
			} else {
				try await provider.deleteFile(at: CloudPath("/link"))
			}

			#expect((try? FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path)) == nil)
			#expect((try? FileManager.default.destinationOfSymbolicLink(atPath: movedURL.path)) == (moves ? destinationURL.path : nil))
			#expect(FileManager.default.fileExists(atPath: childURL.path))
		}

		@Test
		func deleteFolderOfSymbolicLinkToFolderThrowsItemTypeMismatch() async throws {
			let dirURL = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: false, attributes: nil)
			let childURL = try makeLocalFile(in: dirURL, named: "child", content: "hello world")
			let linkURL = tmpDirURL.appending(component: "link", directoryHint: .notDirectory)
			try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: dirURL)

			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.deleteFolder(at: CloudPath("/link")) }

			#expect(try FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path) == dirURL.path)
			#expect(FileManager.default.fileExists(atPath: childURL.path))
		}

		/// A source whose type can't be read is left as it is, and the system's error passes through.
		@Test(arguments: [false, true])
		func mutationWithUnreadableSourceTypeChangesNothing(moves: Bool) async throws {
			try makeLockedFolder()
			let error = try await #require(throws: (any Error).self) {
				if moves {
					try await provider.moveFile(from: CloudPath("/locked/file"), to: CloudPath("/moved"))
				} else {
					try await provider.deleteFile(at: CloudPath("/locked/file"))
				}
			}
			try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmpDirURL.appending(component: "locked", directoryHint: .isDirectory).path)

			#expect((error as? CocoaError)?.code == .fileReadNoPermission, "\(error)")
			#expect(FileManager.default.fileExists(atPath: tmpDirURL.appending(path: "locked/file", directoryHint: .notDirectory).path))
			#expect(!FileManager.default.fileExists(atPath: tmpDirURL.appending(component: "moved", directoryHint: .notDirectory).path))
		}

		/// A local folder that the system refuses to read can't be fixed by signing in, so the system's error passes through.
		@Test
		func fetchItemMetadataWithReadPermissionError() async throws {
			try makeLockedFolder()
			let error = try await #require(throws: (any Error).self) { try await provider.fetchItemMetadata(at: CloudPath("/locked/file")) }
			#expect((error as? CocoaError)?.code == .fileReadNoPermission, "\(error)")
		}

		/// See the rationale on the metadata variant.
		@Test
		func fetchItemListWithReadPermissionError() async throws {
			try makeLockedFolder()
			let error = try await #require(throws: (any Error).self) { try await provider.fetchItemList(forFolderAt: CloudPath("/locked/dir"), withPageToken: nil) }
			#expect((error as? CocoaError)?.code == .fileReadNoPermission, "\(error)")
		}

		/// The folder's own type can still be read, so only the enumeration of its items fails. An empty listing would tell a caller that every item was deleted.
		@Test
		func fetchItemListOfUnreadableFolder() async throws {
			try makeLockedFolder()
			let error = try await #require(throws: (any Error).self) { try await provider.fetchItemList(forFolderAt: CloudPath("/locked"), withPageToken: nil) }
			#expect((error as? CocoaError)?.code == .fileReadNoPermission, "\(error)")
			try assertDirectoryContentCacheIsEmpty(provider.cache)
		}

		@Test
		func fetchItemListWithUnreadableSubfolder() async throws {
			try makeLockedFolder()
			try makeFile()
			let itemList = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			#expect(itemList.items.map(\.name).sorted() == ["file", "locked"])
		}

		/// The listing must fail instead of leaving the item out, because the iOS app takes a missing item for a deleted one.
		@Test
		func fetchItemListWithUnreadableAttributesOfOneItem() async throws {
			for name in ["file 0", "file 1", "file 2"] {
				_ = try makeLocalFile(in: tmpDirURL, named: name, content: "")
			}
			try deny("readattr,readextattr", at: tmpDirURL.appending(component: "file 1", directoryHint: .notDirectory))
			let error = try await #require(throws: (any Error).self) { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }
			#expect((error as? CocoaError)?.code == .fileReadNoPermission, "\(error)")
			try assertDirectoryContentCacheIsEmpty(provider.cache)
		}

		/// See the rationale on the metadata variant.
		@Test
		func downloadFileWithReadPermissionError() async throws {
			try makeLockedFolder()
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			let error = try await #require(throws: (any Error).self) { try await provider.downloadFile(from: CloudPath("/locked/file"), to: localURL) }
			#expect((error as? CocoaError)?.code == .fileReadNoPermission, "\(error)")
		}

		/// See the rationale on the metadata variant.
		@Test
		func uploadFileWithReadPermissionError() async throws {
			try makeLockedFolder()
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let error = try await #require(throws: (any Error).self) { try await provider.uploadFile(from: localURL, to: CloudPath("/locked/file"), mode: .replace) }
			#expect((error as? CocoaError)?.code == .fileReadNoPermission, "\(error)")
		}

		@Test
		func securityScopedAccessIsStoppedAfterEachOperation() async throws {
			let tmpDirURL: URL = tmpDirURL
			let filePath = tmpDirURL.appending(component: "file", directoryHint: .notDirectory).path
			let movedFilePath = tmpDirURL.appending(component: "movedFile", directoryHint: .notDirectory).path
			let dirPath = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory).path
			let movedDirPath = tmpDirURL.appending(component: "movedDir", directoryHint: .isDirectory).path
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let downloadURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			let recorder = SecurityScopedAccessRecorder()
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
			#expect([.start(tmpDirURL.path)] == recorder.takeEvents())
			let fileExists: @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }

			recorder.isOperationFinished = { fileExists(filePath) }
			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: .createOnly)
			#expect([.start(filePath), .stop(filePath, isOperationFinished: true)] == recorder.takeEvents())

			recorder.isOperationFinished = { true }
			_ = try await provider.fetchItemMetadata(at: CloudPath("/file"))
			#expect([.start(filePath), .stop(filePath, isOperationFinished: true)] == recorder.takeEvents())

			recorder.isOperationFinished = { fileExists(downloadURL.path) }
			_ = try await provider.downloadFile(from: CloudPath("/file"), to: downloadURL)
			#expect([.start(filePath), .stop(filePath, isOperationFinished: true)] == recorder.takeEvents())

			recorder.isOperationFinished = { fileExists(movedFilePath) && !fileExists(filePath) }
			try await provider.moveFile(from: CloudPath("/file"), to: CloudPath("/movedFile"))
			#expect([.start(filePath), .stop(filePath, isOperationFinished: true)] == recorder.takeEvents())

			recorder.isOperationFinished = { !fileExists(movedFilePath) }
			try await provider.deleteFile(at: CloudPath("/movedFile"))
			#expect([.start(movedFilePath), .stop(movedFilePath, isOperationFinished: true)] == recorder.takeEvents())

			recorder.isOperationFinished = { fileExists(dirPath) }
			try await provider.createFolder(at: CloudPath("/dir"))
			#expect([.start(dirPath), .stop(dirPath, isOperationFinished: true)] == recorder.takeEvents())

			recorder.isOperationFinished = { true }
			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil)
			#expect([.start(dirPath), .stop(dirPath, isOperationFinished: true)] == recorder.takeEvents())

			recorder.isOperationFinished = { fileExists(movedDirPath) && !fileExists(dirPath) }
			try await provider.moveFolder(from: CloudPath("/dir"), to: CloudPath("/movedDir"))
			#expect([.start(dirPath), .stop(dirPath, isOperationFinished: true)] == recorder.takeEvents())

			recorder.isOperationFinished = { !fileExists(movedDirPath) }
			try await provider.deleteFolder(at: CloudPath("/movedDir"))
			#expect([.start(movedDirPath), .stop(movedDirPath, isOperationFinished: true)] == recorder.takeEvents())
		}

		@Test
		func securityScopedAccessIsStoppedAfterUploadCompletedItsProgress() async throws {
			let filePath = tmpDirURL.appending(component: "file", directoryHint: .notDirectory).path
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let recorder = SecurityScopedAccessRecorder()
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
			_ = recorder.takeEvents()
			let progress = Progress(totalUnitCount: 1)
			recorder.isOperationFinished = { progress.fractionCompleted == 1 }
			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: .createOnly, progress: progress, onTaskCreation: nil)
			#expect([.start(filePath), .stop(filePath, isOperationFinished: true)] == recorder.takeEvents())
		}

		@Test
		func securityScopedAccessIsStoppedAfterDownloadCompletedItsProgress() async throws {
			try makeFile()
			let filePath = tmpDirURL.appending(component: "file", directoryHint: .notDirectory).path
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			let recorder = SecurityScopedAccessRecorder()
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
			_ = recorder.takeEvents()
			let progress = Progress(totalUnitCount: 1)
			recorder.isOperationFinished = { progress.fractionCompleted == 1 }
			_ = try await provider.downloadFile(from: CloudPath("/file"), to: localURL, progress: progress, onTaskCreation: nil)
			#expect([.start(filePath), .stop(filePath, isOperationFinished: true)] == recorder.takeEvents())
		}

		@Test
		func securityScopedAccessIsStoppedAfterListingFilledItsSnapshot() async throws {
			let dirURL = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: false, attributes: nil)
			for name in ["file 0", "file 1"] {
				FileManager.default.createFile(atPath: dirURL.appending(component: name, directoryHint: .notDirectory).path, contents: nil, attributes: nil)
			}
			let recorder = SecurityScopedAccessRecorder()
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max))
			let provider = LocalFileSystemProvider(rootURL: tmpDirURL, cache: cache, securityScopedAccess: recorder.securityScopedAccess)
			_ = recorder.takeEvents()
			// A snapshot that fits on its first page is deleted when it's published, so its rows exist only until then.
			recorder.isOperationFinished = { (try? rowCount(of: "entries", in: cache.cache)) == 2 }
			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil)
			#expect([.start(dirURL.path), .stop(dirURL.path, isOperationFinished: true)] == recorder.takeEvents())
		}

		@Test
		func securityScopedAccessIsStoppedAfterFailedOperation() async throws {
			let filePath = tmpDirURL.appending(component: "file", directoryHint: .notDirectory).path
			let recorder = SecurityScopedAccessRecorder()
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
			_ = recorder.takeEvents()
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/file")) }
			#expect([.start(filePath), .stop(filePath, isOperationFinished: true)] == recorder.takeEvents())
		}

		@Test
		func throwsCancellationErrorInCancelledTask() async throws {
			let recorder = SecurityScopedAccessRecorder()
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
			_ = recorder.takeEvents()
			await assertThrowsCancellationErrorInCancelledTask(provider)
			#expect(recorder.takeEvents() == [])
		}

		@Test
		func downloadFileWithCancellationDuringDownload() async throws {
			_ = try makeLocalFile(in: tmpDirURL, named: "file", content: "hello world")
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			let recorder = SecurityScopedAccessRecorder()
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
			recorder.cancelsTaskOnStart = true
			let download = Task {
				try await provider.downloadFile(from: CloudPath("/file"), to: localURL)
			}
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: download) }
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		@Test
		func uploadFileWithCancellationDuringUpload() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let recorder = SecurityScopedAccessRecorder()
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
			recorder.cancelsTaskOnStart = true
			let upload = Task {
				try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: .createOnly)
			}
			let metadata = try await cancellingValue(of: upload)
			#expect(metadata.name == "file")
			#expect(metadata.size == 11)
		}

		/// The original stays complete until the copy replaces it, so the upload can be cancelled until then.
		@Test(arguments: [false, true])
		func uploadFileWithReplaceExistingAndCancellationDuringCopy(namesVersion: Bool) async throws {
			let folderURL = try makeFolder(withFileNamed: "file")
			let version = try #require(try await provider.fetchItemMetadata(at: CloudPath("/dir/file")).version)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let copied = TestSignal("The file is copied")
			let released = DispatchSemaphore(value: 0)
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: (start: { _ in false }, stop: { _ in })) { _ in
				copied.fulfill()
				_ = released.wait(timeout: testWaitDeadline())
			}
			let upload = Task {
				try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), mode: namesVersion ? .replaceVersion(version) : .replace)
			}
			await copied.wait()
			upload.cancel()
			released.signal()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: upload) }
			#expect(try snapshot(of: folderURL) == ["/file": Data("foo bar".utf8)])
		}

		@Test
		func fetchItemListWithCancellationDuringListing() async throws {
			let fileURL = tmpDirURL.appending(component: "file", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
			let recorder = SecurityScopedAccessRecorder()
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
			recorder.cancelsTaskOnStart = true
			let listing = Task {
				try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			}
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: listing) }
			recorder.cancelsTaskOnStart = false
			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			#expect(itemList.items.map(\.name) == ["file"])
		}

		@Test
		func fetchItemListWithCancellationAfterFillLeavesNoRows() async throws {
			let dirURL = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: false, attributes: nil)
			for name in ["file 0", "file 1", "file 2"] {
				FileManager.default.createFile(atPath: dirURL.appending(component: name, directoryHint: .notDirectory).path, contents: nil, attributes: nil)
			}
			let recorder = SecurityScopedAccessRecorder()
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max))
			let provider = LocalFileSystemProvider(rootURL: tmpDirURL, cache: cache, securityScopedAccess: recorder.securityScopedAccess)
			// Stopping the access to the folder is the last step of the fill, after every child was saved.
			recorder.isOperationFinished = {
				withUnsafeCurrentTask { $0?.cancel() }
				return true
			}
			let listing = Task {
				try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil)
			}
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: listing) }
			recorder.isOperationFinished = { true }

			#expect(cache.saveCount == 3)
			try assertDirectoryContentCacheIsEmpty(cache.cache)
		}

		@Test
		func fetchItemListWithCancellationDuringFillStopsAtNextChild() async throws {
			for name in ["file 0", "file 1", "file 2"] {
				_ = try makeLocalFile(in: tmpDirURL, named: name, content: "")
			}
			let temporaryFiles = try uuidNamedTemporaryFiles()
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max)) { _ in
				withUnsafeCurrentTask { $0?.cancel() }
			}
			let provider = LocalFileSystemProvider(rootURL: tmpDirURL, cache: cache, securityScopedAccess: SecurityScopedAccessRecorder().securityScopedAccess)
			let listing = Task {
				try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			}
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: listing) }

			#expect(cache.saveCount == 1)
			try assertDirectoryContentCacheIsEmpty(cache.cache)
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
		}

		/// The listing saves the first item only after it enumerated the whole folder, so the memory at that save includes every child that the listing keeps in memory. An array of the names would already take more than the bytes of their suffixes.
		@Test
		func fetchItemListKeepsNoChildrenInMemory() async throws {
			let fileCount = 5000
			let nameSuffix = String(repeating: "x", count: 240)
			for index in 0 ..< fileCount {
				FileManager.default.createFile(atPath: tmpDirURL.appending(component: "\(index)\(nameSuffix)", directoryHint: .notDirectory).path, contents: nil)
			}
			let footprintAtFirstSave = OSAllocatedUnfairLock<Int?>(initialState: nil)
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: 1)) { _ in
				let footprint = try? memoryFootprint()
				footprintAtFirstSave.withLock { $0 = footprint }
				withUnsafeCurrentTask { $0?.cancel() }
			}
			let provider = LocalFileSystemProvider(rootURL: tmpDirURL, cache: cache, securityScopedAccess: SecurityScopedAccessRecorder().securityScopedAccess)
			let footprintBefore = try memoryFootprint()
			let listing = Task {
				try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			}
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: listing) }

			let growth = try #require(footprintAtFirstSave.withLock { $0 }) - footprintBefore
			#expect(growth < fileCount * nameSuffix.utf8.count)
		}

		/// The listing suspends for no hidden item, so the memory that they leave behind adds up until the access to the folder is stopped.
		@Test
		func fetchItemListKeepsNoMemoryOfHiddenItems() async throws {
			let fileCount = 5000
			for index in 0 ..< fileCount {
				FileManager.default.createFile(atPath: tmpDirURL.appending(component: ".\(index)", directoryHint: .notDirectory).path, contents: nil)
			}
			let recorder = SecurityScopedAccessRecorder()
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
			let footprintAfterFill = OSAllocatedUnfairLock<Int?>(initialState: nil)
			recorder.isOperationFinished = {
				let footprint = try? memoryFootprint()
				footprintAfterFill.withLock { $0 = footprint }
				return true
			}
			let footprintBefore = try memoryFootprint()

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			recorder.isOperationFinished = { true }

			#expect(itemList.items.isEmpty)
			let growth = try #require(footprintAfterFill.withLock { $0 }) - footprintBefore
			#expect(growth < fileCount * 1024)
		}

		@Test
		func convertNotDirectoryErrors() {
			let notDirectory = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR))
			let ioError = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
			#expect((provider.convertStandardError(CocoaError(.fileReadUnknown, userInfo: [NSUnderlyingErrorKey: notDirectory])) as? CloudProviderError) == .itemNotFound)
			#expect((provider.convertStandardError(CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: notDirectory])) as? CloudProviderError) == .itemNotFound)
			let unchangedErrors = [
				CocoaError(.fileReadUnknown, userInfo: [NSUnderlyingErrorKey: ioError]),
				CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: ioError]),
				CocoaError(.fileReadUnknown),
				CocoaError(.fileReadNoPermission),
				CocoaError(.fileWriteOutOfSpace)
			]
			for error in unchangedErrors {
				#expect((provider.convertStandardError(error) as? CocoaError) == error, "\(error)")
			}
			#expect((provider.convertCreationError(CocoaError(.fileWriteOutOfSpace)) as? CloudProviderError) == .quotaInsufficient)
			#expect((provider.convertCreationError(CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: notDirectory])) as? CloudProviderError) == .parentFolderDoesNotExist)
			let ioWriteError = CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: ioError])
			#expect((provider.convertCreationError(ioWriteError) as? CocoaError) == ioWriteError)
		}

		@Test
		func appendingCloudPathAddsNoSlashForExistingFolder() throws {
			try FileManager.default.createDirectory(at: tmpDirURL.appending(path: "dir/sub", directoryHint: .isDirectory), withIntermediateDirectories: true)
			#expect(!tmpDirURL.appending(cloudPath: CloudPath("/dir")).hasDirectoryPath)
			#expect(!tmpDirURL.appending(cloudPath: CloudPath("/dir/sub")).hasDirectoryPath)
		}

		/// Placeholder names as CloudDocs' `-[NSString br_sideFaultName]` builds them: one leading dot, and a second one for a name that starts with `_`. A line terminator is an ordinary character of the name.
		@Test(arguments: [
			(".test.txt.icloud", "test.txt"),
			("..test.txt.icloud", ".test.txt"),
			("...test.txt.icloud", "..test.txt"),
			(".._test.txt.icloud", "_test.txt"),
			("..__test.txt.icloud", "__test.txt"),
			(".a\nb.icloud", "a\nb"),
			(".a\u{2028}b.icloud", "a\u{2028}b")
		])
		func getItemNameRestoresPlaceholderName(placeholderName: String, expectedName: String) {
			#expect(provider.getItemName(forItemAt: tmpDirURL.appending(component: placeholderName, directoryHint: .notDirectory)) == expectedName)
		}

		/// Names that aren't `.<name>.icloud`, `.icloud` ending the name, and placeholders whose stripped name would address the folder or its parent.
		@Test(arguments: ["test.txt", "Foo", ".test.txt", ".Foo", "test.txt.icloud", ".test.txt.icloud\n", ".icloud", "..icloud", "...icloud", "....icloud"])
		func getItemNameKeepsName(name: String) {
			#expect(provider.getItemName(forItemAt: tmpDirURL.appending(component: name, directoryHint: .notDirectory)) == name)
		}

		// MARK: - Items That Another Program Moves Meanwhile

		@Test(arguments: OperationOnMovedItem.allCases, ["other/a", "dir/renamed"])
		func operationDoesNotFollowMovedItem(operation: OperationOnMovedItem, newPath: String) async throws {
			let error: CloudProviderError? = operation.needsItem ? .itemNotFound : nil
			let items = operation.needsItem ? [:] : ["/dir/a": operation.newContent]
			try await expect(operation, whileMoving: "dir/a", to: newPath, error: error, items: items.merging(["/\(newPath)": "old"]) { $1 })
		}

		@Test(arguments: OperationOnMovedItem.allCases, ["other/a", "dir/renamed"])
		func operationActsOnItemThatTookPlaceOfMovedOne(operation: OperationOnMovedItem, newPath: String) async throws {
			let items: [String: String?] = switch operation {
			case .fetchItemMetadata, .downloadFile, .createFile, .createFolder:
				["/dir/a": "new file"]
			case .replaceFile:
				["/dir/a": operation.newContent]
			case .deleteFile:
				[:]
			case .moveFile:
				["/target": "new file"]
			}
			let error: CloudProviderError? = [.createFile, .createFolder].contains(operation) ? .itemAlreadyExists : nil
			try await expect(operation, whileMoving: "dir/a", to: newPath, thenCreating: "dir/a", error: error, items: items.merging(["/\(newPath)": "old"]) { $1 })
		}

		@Test(arguments: OperationOnMovedItem.allCases)
		func operationDoesNotFollowMovedParentFolder(operation: OperationOnMovedItem) async throws {
			let error = operation.needsItem ? CloudProviderError.itemNotFound : .parentFolderDoesNotExist
			try await expect(operation, whileMoving: "dir", to: "other/dir", error: error, items: ["/other/dir": nil, "/other/dir/a": "old"], keepsFolder: false)
		}

		/// `CloudProviderError.itemNotFound` would say that the item is deleted.
		@Test
		func deleteFileThatIsReplacedOnEachAttemptThrowsBusy() async throws {
			let fileURL = try makeFolder(withFileNamed: "a").appending(component: "a", directoryHint: .notDirectory)
			let movers = addPresentersThatReplaceFile(at: fileURL)
			defer { movers.forEach { NSFileCoordinator.removeFilePresenter($0) } }
			let error = await #expect(throws: POSIXError.self) { try await provider.deleteFile(at: CloudPath("/dir/a")) }
			#expect(error?.code == .EBUSY)
			#expect(movers.map(\.moveCount) == movers.map { _ in 1 })
			#expect(try snapshot(of: tmpDirURL).keys.sorted() == ["/0", "/1", "/2", "/dir", "/dir/a", "/dir/added"])
		}

		/// Without the identities, nothing shows that the coordinated URL is in another folder.
		@Test(arguments: [OperationOnMovedItem.replaceFile, .deleteFile, .moveFile])
		func operationDoesNotFollowMovedItemIfFoldersCanNotBeIdentified(operation: OperationOnMovedItem) async throws {
			let items = operation.needsItem ? [:] : ["/dir/a": operation.newContent]
			try await expect(operation, whileMoving: "dir/a", to: "other/a", error: operation.needsItem ? .itemNotFound : nil, items: items.merging(["/other/a": "old"]) { $1 }, hidingFolderIdentities: true)
		}

		/// The task is cancelled once the deletion has begun, so only the check before the next access can notice it.
		@Test
		func cancelledDeleteFileKeepsItemThatTookPlaceOfMovedOne() async throws {
			let folderURL = try makeFolder(withFileNamed: "a")
			let fileURL = folderURL.appending(component: "a", directoryHint: .notDirectory)
			let mover = FilePresenterThatMoves(fileURL, from: fileURL, to: tmpDirURL.appending(component: "moved", directoryHint: .notDirectory)) {
				try Data("new file".utf8).write(to: fileURL)
			}
			NSFileCoordinator.addFilePresenter(mover)
			defer { NSFileCoordinator.removeFilePresenter(mover) }
			let recorder = SecurityScopedAccessRecorder()
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
			recorder.cancelsTaskOnStart = true
			let deletion = Task { try await provider.deleteFile(at: CloudPath("/dir/a")) }
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: deletion) }
			#expect(mover.moveCount == 1)
			#expect(try snapshot(of: folderURL) == ["/a": Data("new file".utf8)])
		}

		/// The other program moves the file as soon as somebody asks to read it, which is after the upload has stored it.
		@Test(arguments: [CloudUploadMode.createOnly, .replace])
		func finishedUploadDoesNotFailIfFileIsMovedAway(mode: CloudUploadMode) async throws {
			let folderURL = try makeFolder(withFileNamed: "other")
			let fileURL = folderURL.appending(component: "a", directoryHint: .notDirectory)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let mover = FilePresenterThatMoves(fileURL, from: fileURL, to: tmpDirURL.appending(component: "moved", directoryHint: .notDirectory), onlyForReaders: true)
			NSFileCoordinator.addFilePresenter(mover)
			defer { NSFileCoordinator.removeFilePresenter(mover) }
			let metadata = try await provider.uploadFile(from: localURL, to: CloudPath("/dir/a"), mode: mode)
			#expect(metadata.cloudPath == CloudPath("/dir/a"))
			#expect(metadata.size == "hello world".utf8.count)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/dir/a")) }
			#expect(mover.moveCount == 1)
		}

		/**
		 Runs the operation on `/dir/a`, a file with the content `old`. Another program moves an item as soon as the operation asks for access.

		 - Parameter newFilePath: Where the program creates a file with the content `new file` after the move.
		 - Parameter items: The content of each file afterwards by its path, and `nil` for a folder. The folders `/dir` and `/other` are left out.
		 - Parameter hidingFolderIdentities: Whether the identities of `/dir` and `/other` can't be read during the operation.
		 */
		private func expect(_ operation: OperationOnMovedItem, whileMoving oldPath: String, to newPath: String, thenCreating newFilePath: String? = nil, error expectedError: CloudProviderError?, items expectedItems: [String: String?], keepsFolder: Bool = true, hidingFolderIdentities: Bool = false) async throws {
			let rootURL = tmpDirURL.appending(component: "root", directoryHint: .isDirectory)
			let folderURLs = ["dir", "other"].map { rootURL.appending(component: $0, directoryHint: .isDirectory) }
			for folderURL in folderURLs {
				try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
			}
			let fileURL = try makeLocalFile(in: folderURLs[0], named: "a", content: "old")
			let mover = FilePresenterThatMoves(fileURL, from: rootURL.appending(path: oldPath), to: rootURL.appending(path: newPath)) {
				if let newFilePath {
					try Data("new file".utf8).write(to: rootURL.appending(path: newFilePath))
				}
			}
			NSFileCoordinator.addFilePresenter(mover)
			defer { NSFileCoordinator.removeFilePresenter(mover) }
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local", content: operation.newContent ?? "")

			for folderURL in folderURLs where hidingFolderIdentities {
				try deny("readattr", at: folderURL)
				#expect(throws: CocoaError.self) { try folderURL.promisedItemResourceValues(forKeys: [.fileResourceIdentifierKey]) }
			}
			let result = await Result { try await operation.run(with: LocalFileSystemProvider(rootURL: rootURL), localURL: localURL) }
			for folderURL in folderURLs where hidingFolderIdentities {
				try removeAccessControlList(at: folderURL)
			}

			if let expectedError {
				#expect(throws: expectedError, "\(operation)") { try result.get() }
			} else {
				#expect(try result.get() == operation.readSize(of: "new file"), "\(operation)")
			}
			#expect(mover.moveCount == 1, "\(operation)")
			var items = expectedItems.mapValues { $0.map { Data($0.utf8) } }
			items.updateValue(nil, forKey: "/other")
			if keepsFolder {
				items.updateValue(nil, forKey: "/dir")
			}
			#expect(try snapshot(of: rootURL) == items, "\(operation)")
		}

		/// Registers a presenter that moves the file to `/0` and creates a new one with the content `new file` in its place. It then registers the next presenter, which moves the new file to `/1`, and so on. There is one presenter for each time that an operation may ask for the file. The last one also creates the file `added` next to it.
		private func addPresentersThatReplaceFile(at fileURL: URL) -> [FilePresenterThatMoves] {
			let count = LocalFileSystemProvider.maxAttemptsForMovedItem
			let movers = (0 ..< count).map { index in
				FilePresenterThatMoves(fileURL, from: fileURL, to: tmpDirURL.appending(component: "\(index)", directoryHint: .notDirectory)) {
					try Data("new file".utf8).write(to: fileURL)
					if index == count - 1 {
						try Data().write(to: fileURL.deletingLastPathComponent().appending(component: "added", directoryHint: .notDirectory))
					}
				}
			}
			// A presenter stays with the file that it moved, so the next file gets the next one.
			for (mover, next) in zip(movers, movers.dropFirst()) {
				mover.next = next
			}
			NSFileCoordinator.addFilePresenter(movers[0])
			return movers
		}

		/// Creates the regular file `/file`.
		private func makeFile() throws {
			_ = try makeLocalFile(in: tmpDirURL, named: "file", content: "hello world")
		}

		/// Creates the folder `/dir` that holds one file with the content `foo bar`.
		private func makeFolder(withFileNamed fileName: String) throws -> URL {
			let folderURL = tmpDirURL.appending(component: "dir", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)
			_ = try makeLocalFile(in: folderURL, named: fileName, content: "foo bar")
			return folderURL
		}

		/// Creates the folder `/dir` with one file more than a listing reads in one access.
		private func makeFolderWithTwoGroups() throws -> URL {
			let folderURL = try makeFolder(withFileNamed: "file")
			for index in 0 ..< LocalFileSystemProvider.maxItemsPerCoordination {
				_ = try makeLocalFile(in: folderURL, named: "file \(index)", content: "")
			}
			return folderURL
		}

		/**
		 Lists the folder `/dir`, which holds the files `a` and `b`, and returns the listed items, sorted by name. Once the listing has enumerated the folder and waits for the items' metadata, another writer moves items. The writer has access to them by then, so the listing's coordinated URLs follow the moves.

		 The writer can move the items before the listing asks for them. Such an attempt doesn't reach the case, so it is repeated.

		 - Parameter moves: The new path of each item that the writer moves, by its path. The folder `other` exists, and `link` is a symbolic link to `dir`.
		 - Parameter newFilePath: Where the writer creates a file with the content `new file` after the moves.
		 - Parameter followedName: The name of an item that is listed only if its coordinated URL followed its move.
		 */
		private func fetchItemList(whileMoving moves: KeyValuePairs<String, String>, thenCreating newFilePath: String? = nil, reaching followedName: String) async throws -> [CloudItemMetadata] {
			for attempt in 0 ..< 10 {
				let rootURL = tmpDirURL.appending(component: "\(attempt)", directoryHint: .isDirectory)
				let folderURL = rootURL.appending(component: "dir", directoryHint: .isDirectory)
				for url in [folderURL, rootURL.appending(component: "other", directoryHint: .isDirectory)] {
					try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
				}
				try FileManager.default.createSymbolicLink(at: rootURL.appending(component: "link", directoryHint: .notDirectory), withDestinationURL: folderURL)
				for name in ["a", "b", ".hidden"] {
					_ = try makeLocalFile(in: folderURL, named: name, content: "")
				}
				let isWriting = DispatchSemaphore(value: 0)
				let isListingWaiting = DispatchSemaphore(value: 0)
				// The listing asks whether the hidden file is in iCloud between the enumeration and the coordinated access to the other files.
				let provider = try makeProvider(rootURL: rootURL, isUbiquitousItem: { _ in
					Self.moveItems(moves, in: rootURL, thenCreating: newFilePath) {
						isWriting.signal()
						Self.waitUntilListingAskedForItems(isListingWaiting)
					}
					_ = isWriting.wait(timeout: testWaitDeadline())
					return false
				}, sleep: { _ in
					isListingWaiting.signal()
					try await Task.sleep(for: testWaitTimeout * 10)
				})
				do {
					let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/dir"), withPageToken: nil)
					if itemList.items.contains(where: { $0.name == followedName }) {
						return itemList.items.sorted { $0.name < $1.name }
					}
				} catch CloudProviderError.itemNotFound where moves.contains(where: { $0.key == "dir" }) {
					// The writer moved the folder before the listing asked for its items.
				}
			}
			Issue.record("No listing returned \(followedName): it left the item out or never waited for the writer")
			return []
		}

		/// Moves the items in one coordinated access without waiting for it. Runs `beforeMoving` once the access is granted.
		private static func moveItems(_ moves: KeyValuePairs<String, String>, in rootURL: URL, thenCreating newFilePath: String?, beforeMoving: @escaping @Sendable () -> Void) {
			// After the call that asks for the access, only its accessor uses the coordinator.
			nonisolated(unsafe) let coordinator = NSFileCoordinator()
			let targetURLs = moves.map { rootURL.appending(path: $0.value) }
			let intents = moves.map { NSFileAccessIntent.writingIntent(with: rootURL.appending(path: $0.key), options: .forMoving) }
			coordinator.coordinate(with: intents, queue: OperationQueue()) { error in
				beforeMoving()
				do {
					if let error {
						throw error
					}
					for (sourceURL, targetURL) in zip(intents.map(\.url), targetURLs) {
						try FileManager.default.moveItem(at: sourceURL, to: targetURL)
						coordinator.item(at: sourceURL, didMoveTo: targetURL)
					}
					if let newFilePath {
						try Data("new file".utf8).write(to: rootURL.appending(path: newFilePath))
					}
				} catch {
					Issue.record(error)
				}
			}
		}

		/**
		 Lists the files `a`, `b` and `c` while something else writes `a` and then asks to write `b` through a second file coordinator, and returns the listed names.

		 The writer can get `b` before the listing asks for it. Such an attempt doesn't reach the case, so it is repeated.

		 - Parameter whileStuck: Runs while the writer and the listing wait for each other.
		 */
		private func fetchItemListWithStuckWriter(whileStuck: @escaping @Sendable () -> Void = { /* Nothing changes meanwhile. */ }) async throws -> [String] {
			for _ in 0 ..< 10 {
				let urls = try ["a", "b", "c"].map { try makeLocalFile(in: tmpDirURL, named: $0, content: "") }
				let isWritingFirst = TestSignal("The writer has the first item")
				let isListingWaiting = DispatchSemaphore(value: 0)
				// Only the read of the whole group may limit its wait. If a read of a single item did too, it would fulfill this a second time, which fails the test.
				let isWaitLimited = TestSignal("The listing limits its wait")
				let isAskingForSecond = TestSignal("The writer asks for the second item")
				let isWritingSecond = TestSignal("The writer has the second item")
				let isStuck = OSAllocatedUnfairLock(initialState: false)
				let provider = try makeProvider { _ in
					isWaitLimited.fulfill()
					isListingWaiting.signal()
					await isAskingForSecond.wait()
					try await Task.sleep(for: .milliseconds(200))
					if isWritingSecond.fulfillmentCount == 0 {
						isStuck.withLock { $0 = true }
						whileStuck()
					}
				}
				Thread.detachNewThread {
					NSFileCoordinator().coordinate(writingItemAt: urls[0], options: [], error: nil) { _ in
						isWritingFirst.fulfill()
						Self.waitUntilListingAskedForItems(isListingWaiting)
						isAskingForSecond.fulfill()
						NSFileCoordinator().coordinate(writingItemAt: urls[1], options: [], error: nil) { _ in
							isWritingSecond.fulfill()
						}
					}
				}
				await isWritingFirst.wait()
				let listing = Task {
					try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
				}
				let itemList = try await cancellingValue(of: listing)
				await isWritingSecond.wait()
				if isStuck.withLock({ $0 }) {
					return itemList.items.map(\.name).sorted()
				}
			}
			Issue.record("The writer never had to wait for the listing")
			return []
		}

		/// Waits in a writer that holds an item until the listing waits for it. `isListingWaiting` is signaled by the timer that limits the listing's wait.
		private static func waitUntilListingAskedForItems(_ isListingWaiting: DispatchSemaphore) {
			_ = isListingWaiting.wait(timeout: testWaitDeadline())
			// The timer starts before the listing asks for its items, so give the listing time to ask.
			Thread.sleep(forTimeInterval: 0.2)
		}

		private func makeProvider(rootURL: URL? = nil, isUbiquitousItem: @escaping @Sendable (URL) -> Bool = { _ in false }, sleep: @escaping @Sendable (Duration) async throws -> Void) throws -> LocalFileSystemProvider {
			let cache = try DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max)
			return LocalFileSystemProvider(rootURL: rootURL ?? tmpDirURL, cache: cache, securityScopedAccess: SecurityScopedAccessRecorder().securityScopedAccess, isUbiquitousItem: isUbiquitousItem, sleep: sleep)
		}

		/// Denies everyone the permissions of an access control list, which are finer than the POSIX ones.
		private func deny(_ permissions: String, at url: URL) throws {
			// The UUID stands for the group `everyone`.
			let accessControlList = try #require(acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:::deny:\(permissions)\n"))
			defer { acl_free(UnsafeMutableRawPointer(accessControlList)) }
			try #require(acl_set_file(url.path, ACL_TYPE_EXTENDED, accessControlList) == 0, "errno \(errno)")
		}

		private func removeAccessControlList(at url: URL) throws {
			let accessControlList = try #require(acl_init(0))
			defer { acl_free(UnsafeMutableRawPointer(accessControlList)) }
			try #require(acl_set_file(url.path, ACL_TYPE_EXTENDED, accessControlList) == 0, "errno \(errno)")
		}

		/// Creates the file `/locked/file` and the folder `/locked/dir`, and takes every permission from `/locked` until the test ends.
		private func makeLockedFolder() throws {
			let lockedURL = tmpDirURL.appending(component: "locked", directoryHint: .isDirectory)
			try FileManager.default.createDirectory(at: lockedURL.appending(component: "dir", directoryHint: .isDirectory), withIntermediateDirectories: true)
			_ = try makeLocalFile(in: lockedURL, named: "file", content: "hello world")
			try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: lockedURL.path)
			lockedURLs.append(lockedURL)
		}

		/// The path of every item below the folder, relative to it, with the content of each file and `nil` for each folder.
		private func snapshot(of folderURL: URL) throws -> [String: Data?] {
			let folderPath = folderURL.resolvingSymlinksInPath().path
			let enumerator = try #require(FileManager.default.enumerator(at: folderURL, includingPropertiesForKeys: nil))
			var items: [String: Data?] = [:]
			for case let itemURL as URL in enumerator {
				// A `nil` that is assigned to the subscript would remove the entry of a folder.
				items.updateValue(try? Data(contentsOf: itemURL), forKey: String(itemURL.resolvingSymlinksInPath().path.dropFirst(folderPath.count)))
			}
			return items
		}
	}
}

/// Another writer that uses file coordination. It saves its version when somebody else wants to write the file.
private final class FilePresenterThatSaves: NSObject, NSFilePresenter, Sendable {
	let presentedItemOperationQueue = OperationQueue()
	private let content: String
	private let fileURL: URL

	var presentedItemURL: URL? {
		return fileURL
	}

	init(_ content: String, to fileURL: URL) {
		self.content = content
		self.fileURL = fileURL
	}

	func relinquishPresentedItem(toWriter writer: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
		do {
			try Data(content.utf8).write(to: fileURL)
		} catch {
			Issue.record(error)
		}
		writer(nil)
	}
}

/// Another program that uses file coordination. The first time that somebody else asks for access to the item at its URL, it moves an item and only then lets the access go on.
private final class FilePresenterThatMoves: NSObject, NSFilePresenter, Sendable {
	let presentedItemOperationQueue = OperationQueue()
	private let presentedURL: URL
	private let sourceURL: URL
	private let targetURL: URL
	private let onlyForReaders: Bool
	/// If `false`, the move doesn't use file coordination, so the URL of the access that asked doesn't follow it.
	private let reportsMove: Bool
	private let afterMove: @Sendable () throws -> Void
	private let state = OSAllocatedUnfairLock<(moveCount: Int, next: FilePresenterThatMoves?)>(initialState: (0, nil))

	var presentedItemURL: URL? {
		return presentedURL
	}

	var moveCount: Int {
		return state.withLock { $0.moveCount }
	}

	/// The presenter to register after a move that is reported.
	var next: FilePresenterThatMoves? {
		get { state.withLock { $0.next } }
		set { state.withLock { $0.next = newValue } }
	}

	init(_ presentedURL: URL, from sourceURL: URL, to targetURL: URL, onlyForReaders: Bool = false, reportsMove: Bool = true, afterMove: @escaping @Sendable () throws -> Void = { /* Nothing takes the item's place. */ }) {
		self.presentedURL = presentedURL
		self.sourceURL = sourceURL
		self.targetURL = targetURL
		self.onlyForReaders = onlyForReaders
		self.reportsMove = reportsMove
		self.afterMove = afterMove
	}

	func relinquishPresentedItem(toReader reader: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
		moveOnce()
		reader(nil)
	}

	func relinquishPresentedItem(toWriter writer: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
		if !onlyForReaders {
			moveOnce()
		}
		writer(nil)
	}

	private func moveOnce() {
		guard moveCount == 0 else {
			return
		}
		func move(from url: URL, reportingTo coordinator: NSFileCoordinator? = nil) {
			do {
				try FileManager.default.moveItem(at: url, to: targetURL)
				coordinator?.item(at: url, didMoveTo: targetURL)
				try afterMove()
				state.withLock { $0.moveCount += 1 }
			} catch {
				Issue.record(error)
			}
		}
		guard reportsMove else {
			return move(from: sourceURL)
		}
		var coordinationError: NSError?
		let coordinator = NSFileCoordinator(filePresenter: self)
		coordinator.coordinate(writingItemAt: sourceURL, options: .forMoving, error: &coordinationError) { url in
			move(from: url, reportingTo: coordinator)
		}
		if let coordinationError {
			Issue.record(coordinationError)
		}
		if let next {
			NSFileCoordinator.addFilePresenter(next)
		}
	}
}

/// What happens to a folder while it is listed.
enum FolderChange: CaseIterable {
	case moved
	case deleted
	case replaced
	case replacedByFullerCopy
	case replacedByFile

	/// A folder that replaces the old one holds the file `new`, and a copy of the old one also holds everything that the old one held.
	fileprivate func apply(to folderURL: URL, movedURL: URL) throws {
		guard self != .deleted else {
			return try FileManager.default.removeItem(at: folderURL)
		}
		try FileManager.default.moveItem(at: folderURL, to: movedURL)
		switch self {
		case .moved, .deleted:
			return
		case .replaced:
			try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)
		case .replacedByFullerCopy:
			try FileManager.default.copyItem(at: movedURL, to: folderURL)
		case .replacedByFile:
			return try Data().write(to: URL(filePath: folderURL.path, directoryHint: .notDirectory))
		}
		try Data().write(to: folderURL.appending(component: "new", directoryHint: .notDirectory))
	}
}

/// An operation on `/dir/a`.
enum OperationOnMovedItem: CaseIterable {
	case fetchItemMetadata
	case downloadFile
	case createFile
	case replaceFile
	case createFolder
	case deleteFile
	case moveFile

	/// Whether the operation fails if nothing is at the path.
	var needsItem: Bool {
		return ![.createFile, .replaceFile, .createFolder].contains(self)
	}

	/// The content of the file that the operation creates, or `nil` for a folder.
	var newContent: String? {
		return self == .createFolder ? nil : "hello world"
	}

	/// The size that the operation reports if it reads the file with this content.
	func readSize(of content: String) -> Int? {
		return [.fetchItemMetadata, .downloadFile].contains(self) ? content.utf8.count : nil
	}

	/// Returns the size of the file that the operation read, or `nil` if it reads none.
	fileprivate func run(with provider: LocalFileSystemProvider, localURL: URL) async throws -> Int? {
		let cloudPath = CloudPath("/dir/a")
		switch self {
		case .fetchItemMetadata:
			return try await provider.fetchItemMetadata(at: cloudPath).size
		case .downloadFile:
			let downloadURL = localURL.appendingPathExtension("download")
			_ = try await provider.downloadFile(from: cloudPath, to: downloadURL)
			return try Data(contentsOf: downloadURL).count
		case .createFile:
			_ = try await provider.uploadFile(from: localURL, to: cloudPath, mode: .createOnly)
		case .replaceFile:
			_ = try await provider.uploadFile(from: localURL, to: cloudPath, mode: .replace)
		case .createFolder:
			try await provider.createFolder(at: cloudPath)
		case .deleteFile:
			try await provider.deleteFile(at: cloudPath)
		case .moveFile:
			try await provider.moveFile(from: cloudPath, to: CloudPath("/target"))
		}
		return nil
	}
}

/// Records the calls that a `LocalFileSystemProvider` makes to start and stop accessing security-scoped resources.
private final class SecurityScopedAccessRecorder: Sendable {
	enum Event: Equatable {
		case start(String)
		case stop(String, isOperationFinished: Bool)
	}

	private struct State {
		var events: [Event] = []
		var isOperationFinished: @Sendable () -> Bool = { true }
		var cancelsTaskOnStart = false
	}

	private let state = OSAllocatedUnfairLock(initialState: State())

	/// Evaluated when the access is stopped, to tell whether the effect of the running operation is already visible.
	var isOperationFinished: @Sendable () -> Bool {
		get { state.withLock { $0.isOperationFinished } }
		set { state.withLock { $0.isOperationFinished = newValue } }
	}

	/// Cancels the task of an operation after it passed its initial cancellation check.
	var cancelsTaskOnStart: Bool {
		get { state.withLock { $0.cancelsTaskOnStart } }
		set { state.withLock { $0.cancelsTaskOnStart = newValue } }
	}

	var securityScopedAccess: (start: @Sendable (URL) -> Bool, stop: @Sendable (URL) -> Void) {
		return (start: { url in
			self.state.withLock { $0.events.append(.start(url.path)) }
			if self.cancelsTaskOnStart {
				withUnsafeCurrentTask { $0?.cancel() }
			}
			return true
		}, stop: { url in
			let isOperationFinished = self.isOperationFinished()
			self.state.withLock { $0.events.append(.stop(url.path, isOperationFinished: isOperationFinished)) }
		})
	}

	func takeEvents() -> [Event] {
		return state.withLock { state in
			defer { state.events = [] }
			return state.events
		}
	}
}
