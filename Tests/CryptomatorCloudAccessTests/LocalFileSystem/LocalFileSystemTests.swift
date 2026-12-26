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
			let metadata = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: false)
			#expect(metadata.name == "file")
			#expect(metadata.cloudPath.path == "/file")
			#expect(metadata.itemType == .file)
			#expect(metadata.lastModifiedDate != nil)
			#expect(metadata.size == 11)
		}

		@Test
		func uploadFileWithReplaceExistingOnMissingRemoteFile() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let metadata = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: true)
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
			let metadata = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: true)
			#expect(metadata.name == "file")
			#expect(metadata.cloudPath.path == "/file")
			#expect(metadata.itemType == .file)
			#expect(metadata.lastModifiedDate != nil)
			#expect(metadata.size == 11)
		}

		@Test
		func uploadFileThroughSymbolicLinkCopiesTarget() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			let linkURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: localURL)
			let metadata = try await provider.uploadFile(from: linkURL, to: CloudPath("/file"), replaceExisting: false)
			let fileURL = tmpDirURL.appending(component: "file", directoryHint: .notDirectory)
			#expect(try fileURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false)
			#expect(try String(contentsOf: fileURL, encoding: .utf8) == "hello world")
			#expect(metadata.size == 11)
		}

		@Test
		func uploadFileWithNotFoundError() async {
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: false) }
		}

		@Test
		func uploadFileWithAlreadyExistsError() async {
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: localURL.path, contents: nil, attributes: nil)
			let fileURL = tmpDirURL.appending(component: "file", directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: false) }
		}

		@Test
		func uploadFileWithTypeMismatchError() async throws {
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: false, attributes: nil)
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: false) }
		}

		@Test
		func uploadFileWithReplaceExistingAndAlreadyExistsError() async throws {
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: localURL.path, contents: nil, attributes: nil)
			let fileURL = tmpDirURL.appending(component: "dir", directoryHint: .notDirectory)
			try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false, attributes: nil)
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir"), replaceExisting: true) }
		}

		@Test
		func uploadFileWithParentFolderDoesNotExistError() async {
			let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			FileManager.default.createFile(atPath: localURL.path, contents: nil, attributes: nil)
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.uploadFile(from: localURL, to: CloudPath("/dir/file"), replaceExisting: false) }
		}

		@Test(arguments: ["/file/child", "/file/child/grandchild"], [false, true])
		func uploadFileBelowFile(path: String, replaceExisting: Bool) async throws {
			try makeFile()
			let localURL = try makeLocalFile(in: tmpDirURL, content: "hello world")
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.uploadFile(from: localURL, to: CloudPath(path), replaceExisting: replaceExisting) }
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
			let error = try await #require(throws: (any Error).self) { try await provider.uploadFile(from: localURL, to: CloudPath("/locked/file"), replaceExisting: true) }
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
			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: false)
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
			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: false, progress: progress, onTaskCreation: nil)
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
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
			_ = recorder.takeEvents()
			let cache = try #require(provider.cache as? DirectoryContentDBCache)
			// A snapshot that fits on its first page is deleted when it's published, so its rows exist only until then.
			recorder.isOperationFinished = { (try? rowCount(of: "entries", in: cache)) == 2 }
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
				try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: false)
			}
			let metadata = try await cancellingValue(of: upload)
			#expect(metadata.name == "file")
			#expect(metadata.size == 11)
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
			let provider = try LocalFileSystemProvider(rootURL: tmpDirURL, securityScopedAccess: recorder.securityScopedAccess)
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

			try assertDirectoryContentCacheIsEmpty(provider.cache)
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

		/// Creates the regular file `/file`.
		private func makeFile() throws {
			_ = try makeLocalFile(in: tmpDirURL, named: "file", content: "hello world")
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
				items[String(itemURL.resolvingSymlinksInPath().path.dropFirst(folderPath.count))] = try? Data(contentsOf: itemURL)
			}
			return items
		}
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
