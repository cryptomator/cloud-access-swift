//
//  PCloudCloudProviderTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 13.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class PCloudCloudProviderTests {
		private let provider: PCloudCloudProvider
		private let tmpDirURL: URL

		init() throws {
			URLProtocolMock.requestHandler = []
			self.provider = try PCloudCloudProvider(client: .mocked())
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		@Test
		func throwsCancellationErrorInCancelledTask() async {
			await assertThrowsCancellationErrorInCancelledTask(provider)
		}

		// MARK: - Error Mapping

		/// An unmapped code, e.g., a connection that broke during an upload, doesn't ask for a new login.
		@Test
		func uploadFileWithUnmappedCodeThrowsAPIError() async {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0)),
				URLProtocolMock.handler(body: PCloudMockResponse.result(2041))
			]

			await #expect(throws: PCloudError.apiError(code: 2041, message: "Error 2041.")) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, named: "local.txt"), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
		}

		/// Each API error code that a method maps, scripted after the listings that resolve its paths.
		@Test
		func mapsAPIErrorCodesPerMethod() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			let downloadURL = tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory)
			let rootWithFolder = PCloudProviderTestResponse.rootWithFolder
			let rootWithFile = PCloudProviderTestResponse.rootWithFile
			let cases = [
				ProviderCase(name: "stat", responses: [rootWithFile, PCloudMockResponse.result(2009)], operation: { _ = try await $0.fetchItemMetadata(at: CloudPath("/file.txt")) }, expected: CloudProviderError.itemNotFound),
				ProviderCase(name: "listfolder of an upload's parent", responses: [PCloudMockResponse.result(2005)], operation: { _ = try await $0.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }, expected: CloudProviderError.parentFolderDoesNotExist),
				ProviderCase(name: "listfolder of a folder", responses: [rootWithFolder, PCloudMockResponse.result(2005)], operation: { _ = try await $0.fetchItemMetadata(at: CloudPath("/folder")) }, expected: CloudProviderError.itemNotFound),
				ProviderCase(name: "listfolder of a listing", responses: [rootWithFolder, PCloudMockResponse.result(2005)], operation: { _ = try await $0.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil) }, expected: CloudProviderError.itemNotFound),
				ProviderCase(name: "listfolder of a path", responses: [rootWithFolder, PCloudMockResponse.result(2005)], operation: { _ = try await $0.fetchItemMetadata(at: CloudPath("/folder/file.txt")) }, expected: CloudProviderError.itemNotFound),
				ProviderCase(name: "listfolder of a collision check", responses: [rootWithFolder, PCloudMockResponse.result(2005)], operation: { try await $0.createFolder(at: CloudPath("/folder/sub")) }, expected: CloudProviderError.parentFolderDoesNotExist),
				ProviderCase(name: "getfilelink", responses: [rootWithFile, PCloudMockResponse.file(id: 5), PCloudMockResponse.result(2009)], operation: { _ = try await $0.downloadFile(from: CloudPath("/file.txt"), to: downloadURL, progress: nil, onTaskCreation: nil) }, expected: CloudProviderError.itemNotFound),
				ProviderCase(name: "deletefile", responses: [rootWithFile, PCloudMockResponse.result(2009)], operation: { try await $0.deleteFile(at: CloudPath("/file.txt")) }, expected: CloudProviderError.itemNotFound),
				ProviderCase(name: "deletefile 2003", responses: [rootWithFile, PCloudMockResponse.result(2003)], operation: { try await $0.deleteFile(at: CloudPath("/file.txt")) }, expected: CloudProviderError.deletionIncomplete),
				ProviderCase(name: "deletefolderrecursive", responses: [rootWithFolder, PCloudMockResponse.result(2005)], operation: { try await $0.deleteFolder(at: CloudPath("/folder")) }, expected: CloudProviderError.itemNotFound),
				ProviderCase(name: "deletefolderrecursive 2003", responses: [rootWithFolder, PCloudMockResponse.result(2003)], operation: { try await $0.deleteFolder(at: CloudPath("/folder")) }, expected: CloudProviderError.deletionIncomplete),
				ProviderCase(name: "deletefolderrecursive 2028", responses: [rootWithFolder, PCloudMockResponse.result(2028)], operation: { try await $0.deleteFolder(at: CloudPath("/folder")) }, expected: CloudProviderError.deletionIncomplete),
				ProviderCase(name: "createfolder 2004", responses: [PCloudMockResponse.folder(id: 0), PCloudMockResponse.result(2004)], operation: { try await $0.createFolder(at: CloudPath("/folder")) }, expected: CloudProviderError.itemAlreadyExists),
				ProviderCase(name: "createfolder 2002", responses: [PCloudMockResponse.folder(id: 0), PCloudMockResponse.result(2002)], operation: { try await $0.createFolder(at: CloudPath("/folder")) }, expected: CloudProviderError.parentFolderDoesNotExist),
				ProviderCase(name: "createfolder 2008", responses: [PCloudMockResponse.folder(id: 0), PCloudMockResponse.result(2008)], operation: { try await $0.createFolder(at: CloudPath("/folder")) }, expected: CloudProviderError.quotaInsufficient),
				ProviderCase(name: "uploadfile 2005", responses: [PCloudMockResponse.folder(id: 0), PCloudMockResponse.result(2005)], operation: { _ = try await $0.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }, expected: CloudProviderError.parentFolderDoesNotExist),
				ProviderCase(name: "uploadfile 2008", responses: [PCloudMockResponse.folder(id: 0), PCloudMockResponse.result(2008)], operation: { _ = try await $0.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }, expected: CloudProviderError.quotaInsufficient),
				ProviderCase(name: "renamefile 2005", responses: [rootWithFile, rootWithFile, PCloudMockResponse.result(2005)], operation: { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt")) }, expected: CloudProviderError.parentFolderDoesNotExist),
				ProviderCase(name: "renamefile 2009", responses: [rootWithFile, rootWithFile, PCloudMockResponse.result(2009)], operation: { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt")) }, expected: CloudProviderError.itemNotFound),
				ProviderCase(name: "renamefile 2008", responses: [rootWithFile, rootWithFile, PCloudMockResponse.result(2008)], operation: { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt")) }, expected: CloudProviderError.quotaInsufficient),
				ProviderCase(name: "renamefolder 2004", responses: [rootWithFolder, rootWithFolder, PCloudMockResponse.result(2004)], operation: { try await $0.moveFolder(from: CloudPath("/folder"), to: CloudPath("/renamed")) }, expected: CloudProviderError.itemAlreadyExists),
				ProviderCase(name: "renamefolder 2005", responses: [rootWithFolder, rootWithFolder, PCloudMockResponse.result(2005)], operation: { try await $0.moveFolder(from: CloudPath("/folder"), to: CloudPath("/renamed")) }, expected: CloudProviderError.itemNotFound),
				ProviderCase(name: "renamefolder 2008", responses: [rootWithFolder, rootWithFolder, PCloudMockResponse.result(2008)], operation: { try await $0.moveFolder(from: CloudPath("/folder"), to: CloudPath("/renamed")) }, expected: CloudProviderError.quotaInsufficient)
			]

			try await expectErrorsConsumingAllResponses(cases)
		}

		/// The content host's message could name the file link's path, so the failure logs show only the code, while the thrown error keeps the message.
		@Test
		func failedDownloadThrowsErrorOfResultAndLeavesNoFileOrMessageInLog() async {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			URLProtocolMock.requestHandler = PCloudProviderTestResponse.downloadPreparation + [URLProtocolMock.handler(statusCode: 410, body: #"{"result":2009,"error":"Cannot serve /SECRETPATH/file.txt"}"#)]

			await #expect(throws: PCloudError.apiError(code: 2009, message: "Cannot serve /SECRETPATH/file.txt")) { try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil) }
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
			let messages = logCapture.messages
			#expect(messages.filter { $0.hasPrefix("PCloudClient: file link download failed with ") } == ["PCloudClient: file link download failed with pCloud API error 2009"])
			#expect(messages.filter { $0.hasPrefix("PCloudCloudProvider: downloadFileLink(") && $0.hasSuffix(" failed with error: pCloud API error 2009") }.count == 1)
			#expect(!logCapture.joinedMessages.contains("SECRETPATH"), "\(logCapture.joinedMessages)")
		}

		/// The client's failure log keeps the code of a rejected login, which the provider throws as `unauthorized`.
		@Test
		func downloadRejectedForLoginThrowsUnauthorizedAndLogsCode() async {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			URLProtocolMock.requestHandler = PCloudProviderTestResponse.downloadPreparation + [URLProtocolMock.handler(statusCode: 403, body: PCloudMockResponse.result(2094))]

			await #expect(throws: CloudProviderError.unauthorized) { try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil) }
			#expect(logCapture.messages.filter { $0.hasPrefix("PCloudClient: file link download failed with ") } == ["PCloudClient: file link download failed with pCloud API error 2094"])
		}

		/// Only `deletefolderrecursive` documents 2028 (active shares), so `deletefile` passes it through.
		@Test
		func deleteFileWithActiveSharesCodeThrowsAPIError() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile), URLProtocolMock.handler(body: PCloudMockResponse.result(2028))]

			await #expect(throws: PCloudError.apiError(code: 2028, message: "Error 2028.")) { try await provider.deleteFile(at: CloudPath("/file.txt")) }
		}

		// MARK: - Metadata

		@Test
		func fetchItemMetadataConvertsFileAndFolder() async throws {
			let root = PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 5, name: "file.txt"), PCloudMockResponse.folderEntry(id: 3, name: "folder")])
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: root),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5)),
				URLProtocolMock.handler(body: root),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3))
			]

			let fileMetadata = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))
			let folderMetadata = try await provider.fetchItemMetadata(at: CloudPath("/folder"))

			PCloudProviderTestResponse.assertMetadata(fileMetadata, cloudPath: CloudPath("/file.txt"), itemType: .file, size: 7, version: CloudItemVersion("9876543210987654321"))
			PCloudProviderTestResponse.assertMetadata(folderMetadata, cloudPath: CloudPath("/folder"), itemType: .folder, size: nil, version: nil)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func fetchItemListConvertsAndCachesChildren() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 5, name: "file.txt"), PCloudMockResponse.folderEntry(id: 3, name: "folder")])),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5))
			]

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(itemList.items.count == 2)
			#expect(itemList.nextPageToken == nil)
			PCloudProviderTestResponse.assertMetadata(itemList.items[0], cloudPath: CloudPath("/file.txt"), itemType: .file, size: 7, version: CloudItemVersion("9876543210987654321"))
			PCloudProviderTestResponse.assertMetadata(itemList.items[1], cloudPath: CloudPath("/folder"), itemType: .folder, size: nil, version: nil)
			#expect(URLProtocolMock.requestHandler.isEmpty, "The listed file was resolved through another listing")
		}

		@Test
		func incompleteMetadataThrowsUnexpectedContent() async throws {
			let cases = [
				ProviderCase(name: "listing without contents", responses: [#"{"result":0,"metadata":{"isfolder":true,"name":"","folderid":0,"modified":1792056600}}"#], operation: { _ = try await $0.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }, expected: PCloudError.unexpectedContent),
				ProviderCase(name: "child without identifier", responses: [#"{"result":0,"metadata":{"isfolder":true,"name":"","folderid":0,"modified":1792056600,"contents":[{"isfolder":false,"name":"file.txt","modified":1792056600,"size":7}]}}"#], operation: { _ = try await $0.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }, expected: PCloudError.unexpectedContent),
				ProviderCase(name: "file without size", responses: [PCloudProviderTestResponse.rootWithFile, #"{"result":0,"metadata":{"isfolder":false,"name":"file.txt","fileid":5,"modified":1792056600}}"#], operation: { _ = try await $0.fetchItemMetadata(at: CloudPath("/file.txt")) }, expected: PCloudError.unexpectedContent),
				ProviderCase(name: "identifier above Int64.max", responses: [PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: UInt64(Int64.max) + 1, name: "file.txt")])], operation: { _ = try await $0.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }, expected: PCloudError.unexpectedContent)
			]

			for testCase in cases {
				let provider = try PCloudCloudProvider(client: .mocked())
				URLProtocolMock.requestHandler = testCase.responses.map { URLProtocolMock.handler(body: $0) }

				await #expect(throws: testCase.expected, "\(testCase.name)") { try await testCase.operation(provider) }
			}
		}

		@Test
		func listingWithNullContentsIsOnlyFolderMetadata() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.folderEntry(id: 3, name: "folder")])),
				URLProtocolMock.handler(body: PCloudProviderTestResponse.folderWithNullContents),
				URLProtocolMock.handler(body: PCloudProviderTestResponse.folderWithNullContents)
			]

			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/folder"))
			await #expect(throws: PCloudError.unexpectedContent) { try await provider.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil) }

			PCloudProviderTestResponse.assertMetadata(metadata, cloudPath: CloudPath("/folder"), itemType: .folder, size: nil, version: nil)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func looksUpFolderByNameWithoutDecodingLaterChildren() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 1, name: "a.txt"), PCloudMockResponse.folderEntry(id: 2, name: "b"), #"{"isfolder":false,"name":"c.txt"}"#])),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 2, name: "b"), onRequest: requests.record)
			]

			_ = try await provider.fetchItemMetadata(at: CloudPath("/b"))

			#expect(try requests.requests.first.map { try URLProtocolMock.queryParameter("folderid", of: $0) } == "2")
		}

		@Test(arguments: [false, true])
		func lookupPrefersFolderOfSameName(fileFirst: Bool) async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFileAndFolderNamedX(fileFirst: fileFirst)),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3, name: "x"), onRequest: requests.record)
			]

			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/x"))

			PCloudProviderTestResponse.assertMetadata(metadata, cloudPath: CloudPath("/x"), itemType: .folder, size: nil, version: nil)
			#expect(try requests.requests.first.map { try URLProtocolMock.queryParameter("folderid", of: $0) } == "3")
		}

		@Test(arguments: [false, true])
		func listingCachesFolderOfSameName(fileFirst: Bool) async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFileAndFolderNamedX(fileFirst: fileFirst)),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3, name: "x"), onRequest: requests.record)
			]

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			_ = try await provider.fetchItemMetadata(at: CloudPath("/x"))

			#expect(itemList.items.map(\.itemType) == (fileFirst ? [.file, .folder] : [.folder, .file]))
			#expect(try requests.requests.first.map { try URLProtocolMock.queryParameter("folderid", of: $0) } == "3")
		}

		@Test
		func listingReplacesCachedFolderWithFileOfSameName() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.folderEntry(id: 3, name: "x")])),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 5, name: "x")])),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, name: "x"), onRequest: requests.record)
			]

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			_ = try await provider.fetchItemMetadata(at: CloudPath("/x"))

			#expect(try requests.requests.first.map { try URLProtocolMock.queryParameter("fileid", of: $0) } == "5")
		}

		@Test
		func failedListingStillCachesFolderOfSameName() async throws {
			let requests = RequestRecorder()
			let undecodableChild = #"{"isfolder":false,"name":"c.txt"}"#
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.folderEntry(id: 3, name: "x"), PCloudMockResponse.fileEntry(id: 5, name: "x"), undecodableChild])),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3, name: "x"), onRequest: requests.record)
			]

			await #expect(throws: (any Error).self) { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }
			_ = try await provider.fetchItemMetadata(at: CloudPath("/x"))

			#expect(try requests.requests.first.map { try URLProtocolMock.queryParameter("folderid", of: $0) } == "3")
		}

		/// The file overwrites the folder of its name in the first of three groups, and the listing's last group is incomplete.
		@Test
		func listingCachesItemsOfEveryGroupAndFolderOfSameName() async throws {
			let requests = RequestRecorder()
			let groupSize = provider.directoryContentCache.maxElementsPerSave
			let files = (1 ... 2 * groupSize).map { PCloudMockResponse.fileEntry(id: UInt64(100 + $0), name: "file\($0)") }
			let children = [PCloudMockResponse.folderEntry(id: 3, name: "x"), PCloudMockResponse.fileEntry(id: 5, name: "x")] + files
			let fileNumbers = [1, groupSize, 2 * groupSize]
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: children)),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3, name: "x"), onRequest: requests.record)
			] + fileNumbers.map { URLProtocolMock.handler(body: PCloudMockResponse.file(id: UInt64(100 + $0), name: "file\($0)"), onRequest: requests.record) }

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			for name in ["x"] + fileNumbers.map({ "file\($0)" }) {
				_ = try await provider.fetchItemMetadata(at: CloudPath("/\(name)"))
			}

			let parameters = try requests.requests.map { try URLProtocolMock.queryParameters(of: $0) }
			#expect(parameters.map { $0["folderid"] ?? $0["fileid"] } == ["3"] + fileNumbers.map { "\(100 + $0)" })
		}

		@Test
		func createFolderFindsCollidingFolder() async {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 1, name: "a.txt"), PCloudMockResponse.folderEntry(id: 2, name: "b"), PCloudMockResponse.fileEntry(id: 3, name: "c.txt")])),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 4, name: "b"))
			]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.createFolder(at: CloudPath("/b")) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func uploadFileOntoFileAndFolderOfSameNameThrowsItemAlreadyExists() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFileAndFolderNamedX(fileFirst: true))]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { _ = try await provider.uploadFile(from: localURL, to: CloudPath("/x"), mode: .replace, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// pCloud numbers files and folders separately, so a file's identifier sent as a folder's, or the reverse, would name another item. Its lookups list the whole folder, so the missing source's listing holds the existing target.
		@Test
		func mutationGuardsSendNoRequestBeyondResolution() async throws {
			let rootWithFile = PCloudProviderTestResponse.rootWithFile
			let cases = try MutationGuardCases.make(localURL: makeLocalFile(in: tmpDirURL, named: "local.txt"), file: URLProtocolMock.handler(body: rootWithFile), folder: URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFolder), missing: URLProtocolMock.handler(body: rootWithFile))

			try await MutationGuardCases.expectErrorsConsumingAllResponses(cases) { try PCloudCloudProvider(client: .mocked()) }
			try await expectErrorsConsumingAllResponses([
				ProviderCase(name: "lookup below a file", responses: [rootWithFile], operation: { _ = try await $0.fetchItemMetadata(at: CloudPath("/file.txt/sub")) }, expected: CloudProviderError.itemNotFound)
			])
		}

		/// A listing with a page token reads the snapshot without resolving the folder, so it checks the path itself.
		@Test
		func unresolvablePathsThrowWithoutRequest() async throws {
			let cases = try MutationGuardCases.makeInvalidPathCases(localURL: makeLocalFile(in: tmpDirURL, named: "local.txt"), downloadURL: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), paths: MutationGuardCases.unresolvablePaths())
			try await MutationGuardCases.expectErrorsConsumingAllResponses(cases) { try PCloudCloudProvider(client: .mocked()) }
		}

		/// The folder lookup prefers the folder of the name even though the cache holds the file of that name.
		@Test
		func replacingUploadOntoCachedFileWithFolderOfSameNameThrowsItemAlreadyExists() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 5, name: "x")])),
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFileAndFolderNamedX(fileFirst: true))
			]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)

			await #expect(throws: CloudProviderError.itemAlreadyExists) { _ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, named: "local.txt"), to: CloudPath("/x"), mode: .replace, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// A mutation's request is its commit point, so it runs outside the task, whose cancellation it doesn't see.
		@Test
		func cancelledMutationsSendTheirRequestsOutsideCancelledTask() async throws {
			let rootWithFile = PCloudProviderTestResponse.rootWithFile
			let rootWithFolder = PCloudProviderTestResponse.rootWithFolder
			let cases = [
				MutationRequestCase(name: "createFolder", responses: [PCloudMockResponse.folder(id: 0), PCloudMockResponse.folder(id: 3)], operation: { try await $0.createFolder(at: CloudPath("/folder")) }),
				MutationRequestCase(name: "deleteFile", responses: [rootWithFile, #"{"result":0}"#], operation: { try await $0.deleteFile(at: CloudPath("/file.txt")) }),
				MutationRequestCase(name: "deleteFolder", responses: [rootWithFolder, #"{"result":0}"#], operation: { try await $0.deleteFolder(at: CloudPath("/folder")) }),
				MutationRequestCase(name: "moveFile", responses: [rootWithFile, rootWithFile, PCloudMockResponse.file(id: 5, name: "renamed.txt")], operation: { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt")) }),
				MutationRequestCase(name: "moveFolder", responses: [rootWithFolder, rootWithFolder, PCloudMockResponse.folder(id: 3, name: "renamed")], operation: { try await $0.moveFolder(from: CloudPath("/folder"), to: CloudPath("/renamed")) })
			]
			for testCase in cases {
				let tokenSource = PausingTokenSource(pausedCall: testCase.responses.count)
				let provider = try PCloudCloudProvider(client: .mocked(tokenSource: tokenSource))
				URLProtocolMock.requestHandler = testCase.responses.map { URLProtocolMock.handler(body: $0) }

				let task = Task {
					try await testCase.operation(provider)
				}
				await tokenSource.entered.wait()
				task.cancel()
				tokenSource.resume()

				try await cancellingValue(of: task)
				#expect(tokenSource.wasCancelled == false, "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.name)")
			}
		}

		// MARK: - Items That Left Their Path

		@Test(arguments: CheckedRead.allCases)
		func unchangedItemIsReadWithoutFurtherRequest(read: CheckedRead) async throws {
			let sleeps = SleepRecorder()
			let provider = try PCloudCloudProvider(client: .mocked(sleeps: sleeps))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, name: "/", contents: [PCloudMockResponse.folderEntry(id: 7, name: "parent")]), onRequest: requests.record),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 7, name: "parent", parentFolderID: 0, contents: [read.entry(id: 5)]), onRequest: requests.record),
				URLProtocolMock.handler(body: read.answer(id: 5, parentFolderID: 7), onRequest: requests.record)
			] + read.transferHandlers(onLinkRequest: requests.record)

			let items = try await perform(read, on: provider, inFolderAt: CloudPath("/parent"))

			#expect(items.map(\.version) == [read.version(id: 5)])
			#expect(try sentCommands(requests) == ["/listfolder 0", "/listfolder 7", read.command(id: 5)] + (read == .download ? ["/getfilelink 5"] : []))
			#expect(sleeps.durations.isEmpty)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The lookup accepts either normalization of a name, so the read must not take the other one for another name.
		@Test
		func nameInOtherNormalizationIsNoMismatch() async throws {
			let decomposedName = "e\u{301}.txt"
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 5, name: decomposedName)])),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, name: decomposedName))
			]

			_ = try await provider.fetchItemMetadata(at: CloudPath("/\u{E9}.txt"))

			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Another device renamed the item or moved it to the folder 9, and then created another item at the path.
		@Test(arguments: CheckedRead.allCases, [false, true])
		func readOfItemThatLeftPathReturnsNewItem(read: CheckedRead, isRename: Bool) async throws {
			let sleeps = SleepRecorder()
			let provider = try PCloudCloudProvider(client: .mocked(sleeps: sleeps))
			let requests = RequestRecorder()
			let movedAnswer = URLProtocolMock.handler(body: isRename ? read.answer(id: 5, name: "renamed", parentFolderID: 0) : read.answer(id: 5, parentFolderID: 9), onRequest: requests.record)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [read.entry(id: 5)])),
				movedAnswer,
				movedAnswer,
				movedAnswer,
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [read.entry(id: 8)]), onRequest: requests.record),
				URLProtocolMock.handler(body: read.answer(id: 8, parentFolderID: 0), onRequest: requests.record)
			] + read.transferHandlers(onLinkRequest: requests.record)

			let items = try await perform(read, on: provider, inFolderAt: .root)

			#expect(items.map(\.version) == [read.version(id: 8)])
			#expect(try sentCommands(requests) == Array(repeating: read.command(id: 5), count: 3) + ["/listfolder 0", read.command(id: 8)] + (read == .download ? ["/getfilelink 8"] : []))
			#expect(sleeps.durations == [.milliseconds(500), .milliseconds(1500)])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// For about a second after a move, pCloud can still report the item at its old place.
		@Test(arguments: [1, 2])
		func readWaitsUntilPCloudReportsMovedItemAtPath(outdatedAnswers: Int) async throws {
			let sleeps = SleepRecorder()
			let provider = try PCloudCloudProvider(client: .mocked(sleeps: sleeps))
			let requests = RequestRecorder()
			let outdatedAnswer = URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, name: "old.txt"), onRequest: requests.record)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile)]
				+ Array(repeating: outdatedAnswer, count: outdatedAnswers)
				+ [URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5), onRequest: requests.record)]

			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			PCloudProviderTestResponse.assertMetadata(metadata, cloudPath: CloudPath("/file.txt"), itemType: .file, size: 7, version: CloudItemVersion("9876543210987654321"))
			#expect(try sentCommands(requests) == Array(repeating: "/stat 5", count: outdatedAnswers + 1))
			#expect(sleeps.durations == Array([.milliseconds(500), .milliseconds(1500)].prefix(outdatedAnswers)))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func downloadOfFileThatLeftPathRequestsNoLinkAndLeavesNoFile() async throws {
			let provider = try PCloudCloudProvider(client: .mocked(sleeps: SleepRecorder()))
			let requests = RequestRecorder()
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			let movedAnswer = URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, name: "renamed.txt"), onRequest: requests.record)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				movedAnswer,
				movedAnswer,
				movedAnswer,
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0), onRequest: requests.record),
				movedAnswer
			]

			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil) }

			#expect(try sentCommands(requests) == ["/stat 5", "/stat 5", "/stat 5", "/listfolder 0", "/stat 5"])
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The file moves away while the download waits for the link to serve the reported version.
		@Test
		func downloadChecksRepeatedMetadataBeforeItUsesLink() async throws {
			let sleeps = SleepRecorder()
			let provider = try PCloudCloudProvider(client: .mocked(sleeps: sleeps))
			let contentRequests = RequestRecorder()
			let movedAnswer = URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, name: "renamed.txt", hash: 2))
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, hash: 2)),
				URLProtocolMock.handler(body: PCloudMockResponse.fileLink(path: "/old", hash: 1)),
				movedAnswer,
				movedAnswer,
				movedAnswer,
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 8, name: "file.txt", hash: 3)])),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 8, hash: 3)),
				URLProtocolMock.handler(body: PCloudMockResponse.fileLink(path: "/new", hash: 3)),
				URLProtocolMock.handler(body: "content", onRequest: contentRequests.record)
			]

			let metadata = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(metadata.version == CloudItemVersion("3"))
			#expect(contentRequests.requests.map(\.url?.path) == ["/new"])
			#expect(sleeps.durations == [.milliseconds(250), .milliseconds(500), .milliseconds(1500)])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Only the root's child and the new folder's child are saved, not the child in the three answers for the moved folder.
		@Test
		func listingOfFolderThatLeftPathFillsNoSnapshot() async throws {
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max))
			let provider = try PCloudCloudProvider(client: .mocked(sleeps: SleepRecorder()), temporaryDirectory: TemporaryDirectory(), directoryContentCache: cache)
			let movedAnswer = URLProtocolMock.handler(body: CheckedRead.listing.answer(id: 5, name: "renamed", parentFolderID: 0))
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [CheckedRead.listing.entry(id: 5)])),
				movedAnswer,
				movedAnswer,
				movedAnswer,
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [CheckedRead.listing.entry(id: 8)])),
				URLProtocolMock.handler(body: CheckedRead.listing.answer(id: 8, parentFolderID: 0))
			]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil)

			#expect(cache.saveCount == 2)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Uploads of a Version

		/// A second device can save the file between the caller's lookup and the upload, so the condition is the hash of the caller's version, not the one that the upload's own lookup returned.
		@Test
		func uploadOfOutdatedVersionSendsItsHashAndDeletesConflictedCopy() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5)),
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithChangedFile),
				URLProtocolMock.handler(body: PCloudMockResponse.conflictedFile(id: 9), onRequest: requests.record),
				URLProtocolMock.handler(body: PCloudMockResponse.conflictedCopy(id: 9), onRequest: requests.record),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 9), onRequest: requests.record)
			]
			let version = try #require(await provider.fetchItemMetadata(at: CloudPath("/file.txt")).version)

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(mode: .replaceVersion(version)) }

			let sent = requests.requests
			try #require(sent.map(\.url?.path) == ["/uploadfile", "/stat", "/deletefile"])
			#expect(try URLProtocolMock.queryParameter("ifhash", of: sent[0]) == "9876543210987654321")
			#expect(try URLProtocolMock.queryParameter("fileid", of: sent[1]) == "9")
			#expect(try URLProtocolMock.formParameters(of: sent[2])["fileid"] == "9")
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Another device renames, edits or moves the copy before the process gets to delete it, or its state can't be read. A failed look isn't repeated, because that would delay the refusal. The queue's last response would answer a deletion or a repeated look.
		@Test(arguments: [
			PCloudMockResponse.conflictedCopy(id: 9, name: "file (conflicted).txt"),
			PCloudMockResponse.conflictedCopy(id: 9, hash: 2),
			PCloudMockResponse.conflictedCopy(id: 9, parentFolderID: 7),
			PCloudMockResponse.result(2009),
			PCloudMockResponse.result(5000)
		])
		func conflictedCopyThatIsNotAsUploadedStays(currentCopy: String) async {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithChangedFile),
				URLProtocolMock.handler(body: PCloudMockResponse.conflictedFile(id: 9)),
				URLProtocolMock.handler(body: currentCopy),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 9))
			]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(mode: .replaceVersion(CloudItemVersion("1"))) }

			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		/// Without a hash, an edited copy would look unchanged. The queue's last response would answer a request about the copy.
		@Test
		func conflictedCopyWithoutHashStays() async {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithChangedFile),
				URLProtocolMock.handler(body: PCloudMockResponse.conflictedFile(id: 9, hash: nil)),
				URLProtocolMock.handler(body: PCloudMockResponse.conflictedCopy(id: 9))
			]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(mode: .replaceVersion(CloudItemVersion("1"))) }

			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test(arguments: [(CloudUploadMode.createOnly, nil), (.replace, nil), (.replaceVersion(CloudItemVersion("9876543210987654321")), "9876543210987654321")] as [(CloudUploadMode, String?)])
		func onlyUploadOfVersionIsConditionalAndNoneReportsVersion(mode: CloudUploadMode, ifHash: String?) async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: mode == .createOnly ? PCloudMockResponse.folder(id: 0) : PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 5), onRequest: requests.record)
			]

			let metadata = try await upload(mode: mode)

			PCloudProviderTestResponse.assertMetadata(metadata, cloudPath: CloudPath("/file.txt"), itemType: .file, size: 7, version: nil)
			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("ifhash", of: $0) } == [ifHash])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Only the key `conflicted` and another identifier together mark a copy. An unmarked file with another identifier was created, because the version's file was deleted meanwhile. The queue's last response would answer a deletion.
		@Test(arguments: [
			(PCloudMockResponse.conflictedFile(id: 5), UInt64(5)),
			(PCloudMockResponse.uploadedFile(id: 8, name: "file [conflicted].txt"), UInt64(8))
		])
		func uploadOfVersionThatStoredNoCopySucceeds(response: String, fileID: UInt64) async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: response),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: fileID), onRequest: requests.record)
			]

			_ = try await upload(mode: .replaceVersion(CloudItemVersion("9876543210987654321")))
			#expect(URLProtocolMock.requestHandler.count == 1)
			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(requests.requests.map(\.url?.path) == ["/stat"])
			#expect(try requests.requests.first.map { try URLProtocolMock.queryParameter("fileid", of: $0) } == String(fileID))
		}

		/// The queue's last response would answer a repeated deletion.
		@Test
		func failedDeletionOfConflictedCopyIsLoggedOnceAndRefusalIsThrown() async {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithChangedFile),
				URLProtocolMock.handler(body: PCloudMockResponse.conflictedFile(id: 9)),
				URLProtocolMock.handler(body: PCloudMockResponse.conflictedCopy(id: 9)),
				URLProtocolMock.handler(body: PCloudMockResponse.result(5000)),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 9))
			]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(mode: .replaceVersion(CloudItemVersion("1"))) }

			#expect(logCapture.messages.count(where: { $0.hasPrefix("PCloudCloudProvider: deleteConflictedCopy(9) failed with error:") }) == 1)
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func cancelledUploadStillDeletesConflictedCopyAndThrowsRefusal() async throws {
			let tokenSource = PausingTokenSource(pausedCall: 3)
			let provider = try PCloudCloudProvider(client: .mocked(tokenSource: tokenSource))
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithChangedFile),
				URLProtocolMock.handler(body: PCloudMockResponse.conflictedFile(id: 9)),
				URLProtocolMock.handler(body: PCloudMockResponse.conflictedCopy(id: 9)),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 9))
			]

			let task = Task {
				try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .replaceVersion(CloudItemVersion("1")), progress: nil, onTaskCreation: nil)
			}
			await tokenSource.entered.wait()
			task.cancel()
			tokenSource.resume()

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await cancellingValue(of: task) }
			#expect(tokenSource.wasCancelled == false)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Another file takes the path before the upload's own lookup or during the transfer.
		@Test(arguments: [true, false])
		func lookupAfterRefusalReportsFileThatTookPath(beforeUpload: Bool) async throws {
			let requests = RequestRecorder()
			let rootWithOtherFile = PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 6, name: "file.txt", hash: 2)])
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5)),
				URLProtocolMock.handler(body: beforeUpload ? rootWithOtherFile : PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.conflictedFile(id: 9)),
				URLProtocolMock.handler(body: PCloudMockResponse.conflictedCopy(id: 9)),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 9), onRequest: requests.record),
				URLProtocolMock.handler(body: rootWithOtherFile),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 6, hash: 2), onRequest: requests.record)
			]
			let version = try #require(await provider.fetchItemMetadata(at: CloudPath("/file.txt")).version)

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(mode: .replaceVersion(version)) }
			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(metadata.version == CloudItemVersion("2"))
			#expect(requests.requests.map(\.url?.path) == ["/deletefile", "/stat"])
			#expect(try requests.requests.first.map(URLProtocolMock.formParameters)?["fileid"] == "9")
			#expect(try requests.requests.last.map { try URLProtocolMock.queryParameter("fileid", of: $0) } == "6")
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// pCloud ignores the condition at a free name, so the upload would create the file. The file that the listing lacks was deleted, renamed or moved to another folder.
		@Test(arguments: [PCloudMockResponse.result(2009), PCloudMockResponse.file(id: 5, name: "renamed.txt"), PCloudMockResponse.file(id: 5, parentFolderID: 3)])
		func versionOfMissingFileIsRefusedWithoutUploadAndLookedUpAgain(cachedFile: String) async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5)),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0)),
				URLProtocolMock.handler(body: cachedFile),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 6, name: "file.txt", hash: 2)])),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 6, hash: 2))
			]
			let version = try #require(await provider.fetchItemMetadata(at: CloudPath("/file.txt")).version)

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(mode: .replaceVersion(version)) }
			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(metadata.version == CloudItemVersion("2"))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// pCloud's listing can leave out a file for a moment after its upload.
		@Test
		func uploadOfVersionReplacesFileThatListingStillLacks() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0)),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 5)),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5)),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0), onRequest: requests.record),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5), onRequest: requests.record),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 5), onRequest: requests.record)
			]
			_ = try await upload(mode: .createOnly)
			let version = try #require(await provider.fetchItemMetadata(at: CloudPath("/file.txt")).version)

			_ = try await upload(mode: .replaceVersion(version))

			let sent = requests.requests
			try #require(sent.map(\.url?.path) == ["/listfolder", "/stat", "/uploadfile"])
			#expect(try URLProtocolMock.queryParameter("fileid", of: sent[1]) == "5")
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Without the look at the file, pCloud would replace it. The queue's last response would answer the upload or the move.
		@Test(arguments: [false, true])
		func fileThatListingStillLacksTakesItsName(isMove: Bool) async throws {
			let source = PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 6, name: "source.txt")])
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0)),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 5))
			] + (isMove ? [URLProtocolMock.handler(body: source)] : []) + [
				URLProtocolMock.handler(body: source),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5)),
				URLProtocolMock.handler(body: isMove ? PCloudMockResponse.file(id: 6) : PCloudMockResponse.uploadedFile(id: 5))
			]
			_ = try await upload(mode: .createOnly)

			await #expect(throws: CloudProviderError.itemAlreadyExists) {
				if isMove {
					try await provider.moveFile(from: CloudPath("/source.txt"), to: CloudPath("/file.txt"))
				} else {
					_ = try await upload(mode: .createOnly)
				}
			}
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		/// A failed look at the file doesn't prove that its name is free. The queue's last response would answer the upload, which would replace the file.
		@Test
		func failedLookAtFileThatListingLacksStopsUpload() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0)),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 5)),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0)),
				URLProtocolMock.handler(body: PCloudMockResponse.result(2003)),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 5))
			]
			_ = try await upload(mode: .createOnly)

			await #expect(throws: PCloudError.apiError(code: 2003, message: "Error 2003.")) { try await upload(mode: .createOnly) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		/// pCloud numbers folders and files separately, so a `stat` of the folder's ID could answer for any file.
		@Test
		func cachedFolderThatListingLacksIsNotLookedUpAsFile() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFolder),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0), onRequest: requests.record),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 4), onRequest: requests.record)
			]
			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)

			try await provider.createFolder(at: CloudPath("/folder"))

			#expect(requests.requests.map(\.url?.path) == ["/listfolder", "/createfolder"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// pCloud could take an unreadable hash for no condition. The queue's last response would answer an upload.
		@Test
		func versionThatIsNoHashIsRefusedWithoutUpload() async {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 5))
			]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(mode: .replaceVersion(CloudItemVersion(""))) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		// MARK: - Paging

		@Test
		func fetchItemListPagesThroughSnapshotWithoutRequests() async throws {
			let provider = try PCloudCloudProvider(client: .mocked(), maxPageSize: 2)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFiles(["a", "b", "c", "d", "e"]))]

			let firstPage = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			let secondPage = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: #require(firstPage.nextPageToken) as String)
			let thirdPage = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: #require(secondPage.nextPageToken) as String)

			#expect(firstPage.items.map(\.name) == ["a", "b"])
			#expect(secondPage.items.map(\.name) == ["c", "d"])
			#expect(thirdPage.items.map(\.name) == ["e"])
			#expect(thirdPage.nextPageToken == nil)
			PCloudProviderTestResponse.assertMetadata(thirdPage.items[0], cloudPath: CloudPath("/e"), itemType: .file, size: 7, version: CloudItemVersion("9876543210987654321"))
		}

		/// An item whose name is no single path component gets no snapshot position, because a gap in the positions would drop a later item from the pages. It gets no cached identifier either, so that it shadows no path and doesn't replace the cached root.
		@Test
		func listingSkipsNamesThatAreNoSinglePathComponent() async throws {
			let provider = try PCloudCloudProvider(client: .mocked(), maxPageSize: 2)
			let requests = RequestRecorder()
			let root = PCloudProviderTestResponse.rootWithFiles(["a", "b", ".", "x/y", "c"])
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: root), URLProtocolMock.handler(body: root, onRequest: requests.record)]

			let firstPage = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			let secondPage = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: #require(firstPage.nextPageToken) as String)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/x/y")) }

			#expect(firstPage.items.map(\.name) == ["a", "b"])
			#expect(secondPage.items.map(\.name) == ["c"])
			#expect(secondPage.nextPageToken == nil)
			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("folderid", of: $0) } == ["0"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func interleavedListingsOfSameFolderSeeTheirOwnItems() async throws {
			let provider = try PCloudCloudProvider(client: .mocked(), maxPageSize: 2)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFiles(["a", "b", "c"])),
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFiles(["x", "y", "z"]))
			]

			let firstListing = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			let secondListing = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			let firstListingRest = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: #require(firstListing.nextPageToken) as String)
			let secondListingRest = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: #require(secondListing.nextPageToken) as String)

			#expect((firstListing.items + firstListingRest.items).map(\.name) == ["a", "b", "c"])
			#expect((secondListing.items + secondListingRest.items).map(\.name) == ["x", "y", "z"])
		}

		@Test
		func unpublishedPageTokensThrowPageTokenInvalid() async throws {
			let provider = try PCloudCloudProvider(client: .mocked(), maxPageSize: 1)
			let listings = DirectoryContentDBCache.retainedSnapshotsPerFolder + 1
			URLProtocolMock.requestHandler = Array(repeating: URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.folderEntry(id: 3, name: "folder"), PCloudMockResponse.fileEntry(id: 5, name: "file.txt")])), count: listings)
			var pageTokens = [String]()
			for _ in 0 ..< listings {
				let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
				try pageTokens.append(#require(itemList.nextPageToken))
			}

			let cases = [(CloudPath("/folder"), pageTokens[listings - 1]), (CloudPath("/"), "invalid"), (CloudPath("/"), pageTokens[0])]
			for (cloudPath, pageToken) in cases {
				await #expect(throws: CloudProviderError.pageTokenInvalid, "\(pageToken)") { try await provider.fetchItemList(forFolderAt: cloudPath, withPageToken: pageToken) }
			}
			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: pageTokens[1])
		}

		@Test
		func temporaryDirectoryLiesInProcessFolder() throws {
			let provider = try PCloudCloudProvider(client: .mocked())

			#expect(try ProcessTemporaryDirectory.shared.directoryURL().path == provider.temporaryDirectory.url.deletingLastPathComponent().path)
		}

		@Test
		func listingsLeaveNoFilesAndReleaseRemovesTemporaryDirectory() async throws {
			var provider: PCloudCloudProvider? = try PCloudCloudProvider(client: .mocked())
			let tmpDirURL = try #require(provider?.temporaryDirectory.url)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFiles(["a"])), URLProtocolMock.handler(body: PCloudMockResponse.result(2005))]

			_ = try await provider?.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider?.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
			#expect(try FileManager.default.contentsOfDirectory(atPath: tmpDirURL.path).filter { !$0.hasPrefix("db.sqlite") } == [])

			provider = nil
			#expect(!FileManager.default.fileExists(atPath: tmpDirURL.path))
		}

		@Test
		func failedFillLeavesNoRows() async throws {
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max))
			let provider = try PCloudCloudProvider(client: .mocked(), temporaryDirectory: TemporaryDirectory(), directoryContentCache: cache)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 5, name: "a.txt"), #"{"isfolder":false,"name":"b.txt","modified":1792056600,"size":7}"#]))]

			await #expect(throws: PCloudError.unexpectedContent) { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }

			#expect(cache.saveCount == 1)
			try assertDirectoryContentCacheIsEmpty(cache.cache)
		}

		@Test
		func cancelledFillStopsAtNextChild() async throws {
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max)) { count in
				if count == 1 {
					withUnsafeCurrentTask { $0?.cancel() }
				}
			}
			let provider = try PCloudCloudProvider(client: .mocked(), temporaryDirectory: TemporaryDirectory(), directoryContentCache: cache)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFiles(["a", "b", "c"]))]

			let listing = Task {
				try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			}
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: listing) }

			#expect(cache.saveCount == 1)
			try assertDirectoryContentCacheIsEmpty(cache.cache)
		}

		@Test
		func fetchItemListOfFileThrowsItemTypeMismatchWithoutListing() async {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 5))
			]

			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.fetchItemList(forFolderAt: CloudPath("/file.txt"), withPageToken: nil) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		// MARK: - Logging

		@Test
		func downloadFileLeavesNoFileLinkInLog() async throws {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			URLProtocolMock.requestHandler = PCloudProviderTestResponse.downloadPreparation + [URLProtocolMock.handler(body: "content")]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			let log = logCapture.joinedMessages
			for secret in [PCloudCredential.stubAccessToken, PCloudMockResponse.link.path, PCloudMockResponse.link.dwltag] {
				#expect(!log.contains(secret), "\(secret) in \(log)")
			}
		}

		/// The failure is logged once, with pCloud's code before it is mapped.
		@Test
		func refusedDeleteFileLogsRawCodeOnce() async {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile), URLProtocolMock.handler(body: PCloudMockResponse.result(2003))]

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFile(at: CloudPath("/file.txt")) }

			let failures = logCapture.messages.filter { $0.hasPrefix("PCloudCloudProvider: deleteFile(for: 5) failed with error:") }
			#expect(failures.count == 1, "\(failures)")
			#expect(failures.first?.contains("2003") == true, "\(failures)")
		}

		@Test
		func deleteFileOfFolderLogsTypeMismatchOnce() async {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFolder)]

			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.deleteFile(at: CloudPath("/folder")) }

			#expect(logCapture.messages.filter { $0.hasPrefix("PCloudCloudProvider: deleteFile(at: /folder) failed with error:") }.count == 1)
		}

		// MARK: - Transfers

		/// Right after a replacement, the link can still serve the old version. The file can also be replaced after the metadata was read.
		@Test(arguments: [(2, 1), (1, 2)] as [(UInt64, UInt64)])
		func downloadRequestsMetadataAndLinkAgainUntilTheyNameSameVersion(reportedHash: UInt64, linkedHash: UInt64) async throws {
			let sleeps = SleepRecorder()
			let provider = try PCloudCloudProvider(client: .mocked(sleeps: sleeps))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, modified: 1_792_056_500, hash: reportedHash)),
				URLProtocolMock.handler(body: PCloudMockResponse.fileLink(path: "/first", hash: linkedHash)),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, hash: 2)),
				URLProtocolMock.handler(body: PCloudMockResponse.fileLink(path: "/second", hash: 2)),
				URLProtocolMock.handler(body: "content", onRequest: requests.record)
			]

			let metadata = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(metadata.version == CloudItemVersion("2"))
			#expect(metadata.lastModifiedDate == Date(timeIntervalSince1970: 1_792_056_600))
			#expect(requests.requests.map(\.url?.path) == ["/second"])
			#expect(sleeps.durations == [.milliseconds(250)])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The app would otherwise take the old content for current and later overwrite the newer version with it.
		@Test
		func downloadThroughLinkOfOtherVersionReportsNeitherDateNorVersion() async throws {
			let sleeps = SleepRecorder()
			let provider = try PCloudCloudProvider(client: .mocked(sleeps: sleeps))
			let requests = RequestRecorder()
			let attempts = (1 ... 5).flatMap { [URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, hash: 2)), URLProtocolMock.handler(body: PCloudMockResponse.fileLink(path: "/\($0)", hash: 1))] }
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile)] + attempts + [URLProtocolMock.handler(body: "content", onRequest: requests.record)]
			let downloadURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)

			let metadata = try await provider.downloadFile(from: CloudPath("/file.txt"), to: downloadURL, progress: nil, onTaskCreation: nil)

			#expect(metadata.version == nil)
			#expect(metadata.lastModifiedDate == nil)
			#expect(metadata.size == 7)
			#expect(try String(contentsOf: downloadURL, encoding: .utf8) == "content")
			#expect(requests.requests.map(\.url?.path) == ["/5"])
			#expect(sleeps.durations == [.milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2)])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Without both hashes, nothing tells whether the link serves the reported version, so the download doesn't wait for a match.
		@Test
		func downloadWithoutReportedHashKeepsDate() async throws {
			let sleeps = SleepRecorder()
			let provider = try PCloudCloudProvider(client: .mocked(sleeps: sleeps))
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, hash: 2).replacingOccurrences(of: #","hash":2"#, with: "")),
				URLProtocolMock.handler(body: PCloudMockResponse.fileLink(hash: 1)),
				URLProtocolMock.handler(body: "content")
			]

			let metadata = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(metadata.version == nil)
			#expect(metadata.lastModifiedDate == Date(timeIntervalSince1970: 1_792_056_600))
			#expect(sleeps.durations.isEmpty)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The version comes from the metadata request before the download. Without a hash in the link, the content can still be older.
		@Test
		func downloadReportsVersionOfPrecedingMetadataRequest() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, hash: 2)),
				URLProtocolMock.handler(body: PCloudMockResponse.fileLink()),
				URLProtocolMock.handler(body: "content")
			]

			let metadata = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(metadata.version == CloudItemVersion("2"))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func downloadFileAwaitsOnTaskCreationBeforeResumingTask() async throws {
			let provider = provider
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			let probe = OnTaskCreationProbe()
			URLProtocolMock.requestHandler = PCloudProviderTestResponse.downloadPreparation + [URLProtocolMock.handler(body: "content", onRequest: { _ in probe.expectOnTaskCreationReturned() })]

			let metadata = try await cancellingValue(of: Task {
				try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: probe.onTaskCreation())
			})

			probe.expectAwaited()
			#expect(try Data("content".utf8) == Data(contentsOf: localURL))
			#expect(metadata.size == 7)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func uploadFileAwaitsOnTaskCreationBeforeResumingTask() async throws {
			let provider = provider
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			let probe = OnTaskCreationProbe()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0)),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 5), onRequest: { _ in probe.expectOnTaskCreationReturned() })
			]

			let metadata = try await cancellingValue(of: Task {
				try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: probe.onTaskCreation())
			})

			probe.expectAwaited()
			#expect(CloudPath("/file.txt") == metadata.cloudPath)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func downloadFileWithCancellationDuringOnTaskCreation() async {
			let provider = provider
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			URLProtocolMock.requestHandler = PCloudProviderTestResponse.downloadPreparation + [URLProtocolMock.handler(body: "content")]

			await expectCancelledBeforeResume {
				try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: cancellingOnTaskCreation())
			}

			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		@Test
		func uploadFileWithCancellationDuringOnTaskCreation() async throws {
			let provider = provider
			let localURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0)),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 5))
			]

			await expectCancelledBeforeResume {
				try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: cancellingOnTaskCreation())
			}
		}

		@Test
		func downloadFileReportsBytesOfTask() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let provider = try PCloudCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions, excluding: PCloudProviderTestResponse.isListing)))
			URLProtocolMock.requestHandler = PCloudProviderTestResponse.downloadPreparation + [URLProtocolMock.handler(body: "content", headerFields: ["Content-Length": "7"])]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: progress, onTaskCreation: nil)

			assertTransferProgress(fractions.withLock { $0 })
			#expect(progress.fractionCompleted == 1)
		}

		@Test
		func uploadFileReportsBytesOfTask() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let provider = try PCloudCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions, excluding: PCloudProviderTestResponse.isListing)))
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0)),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 5))
			]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, named: "local.txt"), to: CloudPath("/file.txt"), mode: .createOnly, progress: progress, onTaskCreation: nil)

			assertTransferProgress(fractions.withLock { $0 })
			#expect(progress.fractionCompleted == 1)
		}

		// MARK: - Late Responses

		/// The listing's response names the file at the path that a rename freed and a new folder took, so it must not cache the file there, or deleting the folder would delete the renamed file.
		@Test
		func lateListingKeepsChildOutOfPathThatChanged() async throws {
			let tokenSource = PausingTokenSource(pausedCall: 2)
			let provider = try PCloudCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			let rootWithFile = URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile)
			URLProtocolMock.requestHandler = [
				rootWithFile,
				rootWithFile,
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5, name: "renamed.txt")),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 5, name: "renamed.txt")])),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 8, name: "file.txt")),
				rootWithFile,
				URLProtocolMock.handler(body: #"{"result":0}"#, onRequest: requests.record)
			]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)

			let itemList = try await runningWhilePaused(tokenSource) {
				try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			} intervening: {
				try await provider.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt"))
				try await provider.createFolder(at: CloudPath("/file.txt"))
			}
			try await provider.deleteFolder(at: CloudPath("/file.txt"))

			#expect(itemList.items.map(\.name) == ["file.txt"])
			#expect(try requests.requests.map { try URLProtocolMock.formParameters(of: $0)["folderid"] } == ["8"])
		}

		/// The listed folder moved and a new folder took its path. No record names the child's path, so only the parent check keeps the moved folder's child out of the new folder.
		@Test
		func lateListingOfMovedFolderKeepsChildOut() async throws {
			let tokenSource = PausingTokenSource(pausedCall: 2)
			let provider = try PCloudCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFolder),
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFolder),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3, name: "moved")),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.folderEntry(id: 3, name: "moved")])),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 8, name: "folder")),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3, contents: [PCloudMockResponse.fileEntry(id: 5, name: "x")])),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 8), onRequest: requests.record)
			]

			_ = try await runningWhilePaused(tokenSource) {
				try await provider.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil)
			} intervening: {
				try await provider.moveFolder(from: CloudPath("/folder"), to: CloudPath("/moved"))
				try await provider.createFolder(at: CloudPath("/folder"))
			}
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.deleteFile(at: CloudPath("/folder/x")) }

			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("folderid", of: $0) } == ["8"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The listing's mark precedes the lookup of its folder, so a change during that lookup refuses the listing's rows.
		@Test
		func listingWhoseFolderLookupSeesChangeKeepsChildOut() async throws {
			let tokenSource = PausingTokenSource(pausedCall: 1)
			let provider = try PCloudCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFolder),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3)),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 8, name: "new")),
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFolder),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3, contents: [PCloudMockResponse.folderEntry(id: 9, name: "new")])),
				URLProtocolMock.handler(body: #"{"result":0}"#, onRequest: requests.record)
			]

			_ = try await runningWhilePaused(tokenSource) {
				try await provider.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil)
			} intervening: {
				try await provider.createFolder(at: CloudPath("/folder/new"))
			}
			try await provider.deleteFolder(at: CloudPath("/folder/new"))

			#expect(try requests.requests.map { try URLProtocolMock.formParameters(of: $0)["folderid"] } == ["8"])
		}

		/// A file and a folder of one name make the listing write its folders a second time, even if a later child fails the fill. That second write must not bring back a folder that was renamed meanwhile.
		@Test(arguments: [false, true])
		func replayOfFoldersKeepsRenamedFolderOut(fillFails: Bool) async throws {
			let tokenSource = PausingTokenSource(pausedCall: 2)
			let provider = try PCloudCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			let rootWithY = PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.folderEntry(id: 7, name: "y")])
			let childWithoutIdentifier = #"{"isfolder":false,"name":"broken","modified":1792056600,"size":7}"#
			let lateChildren = [PCloudMockResponse.folderEntry(id: 7, name: "y"), PCloudMockResponse.folderEntry(id: 3, name: "x"), PCloudMockResponse.fileEntry(id: 5, name: "x")] + (fillFails ? [childWithoutIdentifier] : [])
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: rootWithY),
				URLProtocolMock.handler(body: rootWithY),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 7, name: "z")),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.folderEntry(id: 7, name: "z")])),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 8, name: "y")),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: lateChildren)),
				URLProtocolMock.handler(body: #"{"result":0}"#, onRequest: requests.record)
			]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)

			try await runningWhilePaused(tokenSource) {
				do {
					_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
					#expect(!fillFails)
				} catch PCloudError.unexpectedContent {
					#expect(fillFails)
				}
			} intervening: {
				try await provider.moveFolder(from: CloudPath("/y"), to: CloudPath("/z"))
				try await provider.createFolder(at: CloudPath("/y"))
			}
			try await provider.deleteFolder(at: CloudPath("/y"))

			#expect(try requests.requests.map { try URLProtocolMock.formParameters(of: $0)["folderid"] } == ["8"])
		}

		/// The listed folder moves away and a new folder takes its path while the listing fills, after a file overwrote the folder of its name. No record names the children's paths, so only the parent check keeps the second write of the folders out of the new folder.
		@Test
		func replayOfFoldersKeepsChildrenOutOfReplacedFolder() async throws {
			let overwritten = TestSignal("file overwrote the folder of its name")
			let replaced = DispatchSemaphore(value: 0)
			let cache = try SaveCountingDirectoryContentCache(cache: DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: .max)) { count in
				// The listing writes an item to the identifier cache before it saves it here, so by the third save the file `x` has overwritten the folder `x`.
				guard count == 3 else {
					return
				}
				overwritten.fulfill()
				if replaced.wait(timeout: testWaitDeadline()) == .timedOut {
					Issue.record("The listed folder wasn't replaced while the listing filled")
				}
			}
			let provider = try PCloudCloudProvider(client: .mocked(), temporaryDirectory: TemporaryDirectory(), directoryContentCache: cache)
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFolder),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3, contents: [PCloudMockResponse.folderEntry(id: 7, name: "y"), PCloudMockResponse.folderEntry(id: 4, name: "x"), PCloudMockResponse.fileEntry(id: 5, name: "x")])),
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFolder),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3, name: "moved")),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.folderEntry(id: 3, name: "moved")])),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 8, name: "folder")),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 8), onRequest: requests.record)
			]
			let listing = Task {
				try await provider.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil)
			}
			await overwritten.wait()
			do {
				try await provider.moveFolder(from: CloudPath("/folder"), to: CloudPath("/moved"))
				try await provider.createFolder(at: CloudPath("/folder"))
			} catch {
				replaced.signal()
				_ = try? await listing.value
				throw error
			}
			replaced.signal()
			_ = try await listing.value

			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.deleteFolder(at: CloudPath("/folder/y")) }

			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("folderid", of: $0) } == ["8"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test(arguments: LateMutationKind.allCases)
		func lateMutationResponseLeavesMovedAwayTargetUncached(kind: LateMutationKind) async throws {
			let testCase = try lateMutationCase(kind)
			let tokenSource = PausingTokenSource(pausedCall: testCase.preparation.count + 1)
			let provider = try PCloudCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = testCase.responses + [URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0), onRequest: requests.record)]

			try await runningWhilePaused(tokenSource) {
				try await testCase.perform(on: provider)
			} intervening: {
				try await testCase.rename(on: provider)
			}

			await testCase.expectTargetIsLookedUp(on: provider, requests: requests, lookupPath: "/listfolder")
		}

		/// The item was deleted while its metadata was on the way, so the late response must not bring its row back.
		@Test(arguments: [false, true])
		func lateMetadataLeavesInvalidatedRowAlone(isDownload: Bool) async throws {
			let tokenSource = PausingTokenSource(pausedCall: 2)
			let provider = try PCloudCloudProvider(client: .mocked(tokenSource: tokenSource))
			let localURL = tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory)
			let requests = RequestRecorder()
			let transfer = isDownload ? [URLProtocolMock.handler(body: PCloudMockResponse.fileLink()), URLProtocolMock.handler(body: "content")] : []
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: #"{"result":0}"#),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5))
			] + transfer + [URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0), onRequest: requests.record)]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)

			try await runningWhilePaused(tokenSource) {
				if isDownload {
					_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil)
				} else {
					_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))
				}
			} intervening: {
				try await provider.deleteFile(at: CloudPath("/file.txt"))
			}
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/file.txt")) }

			#expect(requests.requests.map(\.url?.path) == ["/listfolder"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// A folder's metadata comes from its listing, which is a request of its own kind.
		@Test
		func lateFolderMetadataLeavesInvalidatedRowAlone() async throws {
			let tokenSource = PausingTokenSource(pausedCall: 2)
			let provider = try PCloudCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFolder),
				URLProtocolMock.handler(body: #"{"result":0}"#),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3)),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0), onRequest: requests.record)
			]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)

			_ = try await runningWhilePaused(tokenSource) {
				try await provider.fetchItemMetadata(at: CloudPath("/folder"))
			} intervening: {
				try await provider.deleteFolder(at: CloudPath("/folder"))
			}
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/folder")) }

			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("folderid", of: $0) } == ["0"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func metadataReadOfColdPathWarmsCache() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudProviderTestResponse.rootWithFile),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5)),
				URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5))
			]

			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))
			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// pCloud may have applied the move, so the item's rows go although the response is unusable, and a listing that began before the move can't cache the item that the target held.
		@Test(arguments: [
			("{", false),
			(#"{"result":0,"metadata":{"isfolder":false,"name":"b","modified":1792056600,"size":7}}"#, false),
			(PCloudMockResponse.file(id: UInt64(Int64.max) + 1, name: "b"), false),
			("{", true),
			(#"{"result":0,"metadata":{"isfolder":true,"name":"b","modified":1792056600}}"#, true),
			(PCloudMockResponse.folder(id: UInt64(Int64.max) + 1, name: "b"), true)
		])
		func moveWithUnusableResponseEvictsItemAndRefusesOlderListing(body: String, isFolder: Bool) async throws {
			let tokenSource = PausingTokenSource(pausedCall: 2)
			let provider = try PCloudCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			let entry: (UInt64, String) -> String = { id, name in
				isFolder ? PCloudMockResponse.folderEntry(id: id, name: name) : PCloudMockResponse.fileEntry(id: id, name: name)
			}
			let root = PCloudMockResponse.folder(id: 0, contents: [entry(5, "a"), entry(5, "alias")])
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: root),
				URLProtocolMock.handler(body: root),
				URLProtocolMock.handler(body: body),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [entry(9, "b")])),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0), onRequest: requests.record),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [entry(5, "b")])),
				URLProtocolMock.handler(body: #"{"result":0}"#, onRequest: requests.record)
			]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)

			_ = try await runningWhilePaused(tokenSource) {
				try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			} intervening: {
				await #expect(throws: PCloudError.unexpectedContent) {
					if isFolder {
						try await provider.moveFolder(from: CloudPath("/a"), to: CloudPath("/b"))
					} else {
						try await provider.moveFile(from: CloudPath("/a"), to: CloudPath("/b"))
					}
				}
			}
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/alias")) }
			if isFolder {
				try await provider.deleteFolder(at: CloudPath("/b"))
			} else {
				try await provider.deleteFile(at: CloudPath("/b"))
			}

			#expect(requests.requests.map(\.url?.path) == ["/listfolder", isFolder ? "/deletefolderrecursive" : "/deletefile"])
			#expect(try requests.requests.last.map { try URLProtocolMock.formParameters(of: $0)[isFolder ? "folderid" : "fileid"] } == "5")
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// pCloud may have applied a delete whose response was lost, so the next read lists the parent instead of reaching the item by its old identifier.
		@Test(arguments: [false, true])
		func deleteWithLostResponseLeavesPathUncached(isFolder: Bool) async throws {
			let cloudPath = CloudPath(isFolder ? "/folder" : "/file.txt")
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: isFolder ? PCloudProviderTestResponse.rootWithFolder : PCloudProviderTestResponse.rootWithFile),
				{ _ in throw URLError(.networkConnectionLost) },
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0), onRequest: requests.record)
			]

			await #expect(throws: CloudProviderError.noInternetConnection) {
				if isFolder {
					try await provider.deleteFolder(at: cloudPath)
				} else {
					try await provider.deleteFile(at: cloudPath)
				}
			}
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: cloudPath) }

			#expect(requests.requests.map(\.url?.path) == ["/listfolder"])
			#expect(try requests.requests.first.map { try URLProtocolMock.queryParameter("folderid", of: $0) } == "0")
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Helpers

		private func upload(mode: CloudUploadMode) async throws -> CloudItemMetadata {
			return try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, named: "local.txt"), to: CloudPath("/file.txt"), mode: mode, progress: nil, onTaskCreation: nil)
		}

		/// Performs the read on the item of its name in the folder. Returns the listed items for a listing, and otherwise the metadata of the item.
		private func perform(_ read: CheckedRead, on provider: PCloudCloudProvider, inFolderAt folderPath: CloudPath) async throws -> [CloudItemMetadata] {
			let cloudPath = folderPath.appendingPathComponent(read.name)
			switch read {
			case .fileMetadata, .folderMetadata:
				return try await [provider.fetchItemMetadata(at: cloudPath)]
			case .listing:
				return try await provider.fetchItemList(forFolderAt: cloudPath, withPageToken: nil).items
			case .download:
				return try await [provider.downloadFile(from: cloudPath, to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)]
			}
		}

		/// The commands of the reads that were sent, each with the identifier that it names.
		private func sentCommands(_ recorder: RequestRecorder) throws -> [String] {
			return try recorder.requests.map { request in
				let identifier = try URLProtocolMock.queryParameter("fileid", of: request) ?? URLProtocolMock.queryParameter("folderid", of: request)
				return try "\(#require(request.url).path) \(#require(identifier))"
			}
		}

		/// Runs `operation` until its request is paused at its login, runs `intervening` meanwhile, and then lets the request go on, so that its response is processed after `intervening`.
		private func runningWhilePaused<Value: Sendable>(_ tokenSource: PausingTokenSource, _ operation: @escaping @Sendable () async throws -> Value, intervening: () async throws -> Void) async throws -> Value {
			let task = Task {
				try await operation()
			}
			await tokenSource.entered.wait()
			try await releasingOnError(task, by: tokenSource.resume, intervening)
			tokenSource.resume()
			return try await cancellingValue(of: task)
		}

		private func lateMutationCase(_ kind: LateMutationKind) throws -> LateMutationCase {
			let isFolder = kind == .createFolder
			let entry: (String) -> String = { name in
				isFolder ? PCloudMockResponse.folderEntry(id: 8, name: name) : PCloudMockResponse.fileEntry(id: 8, name: name)
			}
			let result: (String) -> String = { name in
				isFolder ? PCloudMockResponse.folder(id: 8, name: name) : PCloudMockResponse.file(id: 8, name: name)
			}
			let source = URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [entry("src")]))
			let atTarget = URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0, contents: [entry("new")]))
			let mutationBody = kind == .upload ? PCloudMockResponse.uploadedFile(id: 8, name: "new") : result("new")
			return try LateMutationCase(kind: kind, localURL: makeLocalFile(in: tmpDirURL, named: "local.txt"), preparation: kind == .move ? [source, source] : [URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0))], renameResponses: [atTarget, atTarget, URLProtocolMock.handler(body: result("moved"))], mutationResponses: [URLProtocolMock.handler(body: mutationBody)])
		}

		/// Runs each case on a provider of its own and expects its error and every scripted response to be consumed.
		private func expectErrorsConsumingAllResponses(_ cases: [ProviderCase<some Error & Equatable>], sourceLocation: SourceLocation = #_sourceLocation) async throws {
			for testCase in cases {
				let provider = try PCloudCloudProvider(client: .mocked())
				URLProtocolMock.requestHandler = testCase.responses.map { URLProtocolMock.handler(body: $0) }

				await #expect(throws: testCase.expected, "\(testCase.name)", sourceLocation: sourceLocation) { try await testCase.operation(provider) }
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.name)", sourceLocation: sourceLocation)
			}
		}
	}
}

/// A read that compares pCloud's answer with the path, with the responses that it gets. The hash of a file, or of a listing's only child, is the identifier of the item that the answer is about.
enum CheckedRead: CaseIterable {
	case fileMetadata
	case folderMetadata
	case listing
	case download

	private var isOfFolder: Bool {
		return self == .folderMetadata || self == .listing
	}

	var name: String {
		return isOfFolder ? "folder" : "file.txt"
	}

	/// The item in the listing of its folder.
	func entry(id: UInt64) -> String {
		return isOfFolder ? PCloudMockResponse.folderEntry(id: id, name: name) : PCloudMockResponse.fileEntry(id: id, name: name, hash: id)
	}

	/// The answer to the request that `command(id:)` names.
	func answer(id: UInt64, name: String? = nil, parentFolderID: UInt64) -> String {
		if isOfFolder {
			return PCloudMockResponse.folder(id: id, name: name ?? self.name, parentFolderID: parentFolderID, contents: [PCloudMockResponse.fileEntry(id: 100, name: "child", hash: id)])
		}
		return PCloudMockResponse.file(id: id, name: name ?? self.name, parentFolderID: parentFolderID, hash: id)
	}

	func command(id: UInt64) -> String {
		return isOfFolder ? "/listfolder \(id)" : "/stat \(id)"
	}

	/// The version of what the read returns for the item, which is `nil` for a folder.
	func version(id: UInt64) -> CloudItemVersion? {
		return self == .folderMetadata ? nil : CloudItemVersion(String(id))
	}

	/// The responses that a download gets after its metadata.
	func transferHandlers(onLinkRequest: @escaping @Sendable (URLRequest) -> Void) -> [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)] {
		guard self == .download else {
			return []
		}
		return [URLProtocolMock.handler(body: PCloudMockResponse.fileLink(), onRequest: onLinkRequest), URLProtocolMock.handler(body: "content")]
	}
}

/// A mutation whose request is the last of `responses`.
private struct MutationRequestCase: Sendable {
	let name: String
	let responses: [String]
	let operation: @Sendable (PCloudCloudProvider) async throws -> Void
}

private struct ProviderCase<Expected: Error & Equatable>: Sendable {
	let name: String
	let responses: [String]
	let operation: @Sendable (PCloudCloudProvider) async throws -> Void
	let expected: Expected
}

private enum PCloudProviderTestResponse {
	static let rootWithFile = PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 5, name: "file.txt")])
	/// The listing's file is another version than the default one of `PCloudMockResponse`.
	static let rootWithChangedFile = PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.fileEntry(id: 5, name: "file.txt", hash: 2)])
	static let rootWithFolder = PCloudMockResponse.folder(id: 0, contents: [PCloudMockResponse.folderEntry(id: 3, name: "folder")])

	static let isListing: @Sendable (URLSessionTask) -> Bool = { $0.originalRequest?.url?.path == "/listfolder" }
	static let folderWithNullContents = #"{"result":0,"metadata":{"isfolder":true,"name":"folder","folderid":3,"modified":1792056600,"contents":null}}"#

	/// The root folder with a file of each name, whose identifiers count from 1.
	static func rootWithFiles(_ names: [String]) -> String {
		return PCloudMockResponse.folder(id: 0, contents: names.enumerated().map { PCloudMockResponse.fileEntry(id: UInt64($0 + 1), name: $1) })
	}

	/// The root folder with the file 5 and the folder 3, both named `x`, which pCloud allows in one folder.
	static func rootWithFileAndFolderNamedX(fileFirst: Bool) -> String {
		let file = PCloudMockResponse.fileEntry(id: 5, name: "x")
		let folder = PCloudMockResponse.folderEntry(id: 3, name: "x")
		return PCloudMockResponse.folder(id: 0, contents: fileFirst ? [file, folder] : [folder, file])
	}

	/// The listing, `stat` and `getfilelink` that precede the download of `/file.txt`.
	static var downloadPreparation: [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)] {
		return [
			URLProtocolMock.handler(body: rootWithFile),
			URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5)),
			URLProtocolMock.handler(body: PCloudMockResponse.fileLink())
		]
	}

	static func assertMetadata(_ metadata: CloudItemMetadata, cloudPath: CloudPath, itemType: CloudItemType, size: Int?, version: CloudItemVersion?, sourceLocation: SourceLocation = #_sourceLocation) {
		#expect(cloudPath.lastPathComponent == metadata.name, sourceLocation: sourceLocation)
		#expect(cloudPath == metadata.cloudPath, sourceLocation: sourceLocation)
		#expect(itemType == metadata.itemType, sourceLocation: sourceLocation)
		#expect(Date(timeIntervalSince1970: 1_792_056_600) == metadata.lastModifiedDate, sourceLocation: sourceLocation)
		#expect(size == metadata.size, sourceLocation: sourceLocation)
		#expect(version == metadata.version, sourceLocation: sourceLocation)
	}
}

/// Hands out the stub login, and pauses the request of one call until the test resumes it, recording whether that request's task was cancelled then. A pCloud request reads its login inside its task.
private final class PausingTokenSource: PCloudTokenSource {
	let entered = TestSignal("login of the paused request")
	private let pausedCall: Int
	private let release = DispatchSemaphore(value: 0)
	private let state = OSAllocatedUnfairLock<(callCount: Int, wasCancelled: Bool?)>(initialState: (0, nil))

	init(pausedCall: Int) {
		self.pausedCall = pausedCall
	}

	var wasCancelled: Bool? {
		return state.withLock { $0.wasCancelled }
	}

	func resume() {
		release.signal()
	}

	func login() throws -> PCloudLogin {
		let call = state.withLock { state in
			state.callCount += 1
			return state.callCount
		}
		if call == pausedCall {
			entered.fulfill()
			if release.wait(timeout: testWaitDeadline()) == .timedOut {
				Issue.record("The paused request was never resumed")
			} else {
				let isCancelled = Task.isCancelled
				state.withLock { $0.wasCancelled = isCancelled }
			}
		}
		return try PCloudCredential.stubTokenSource.login()
	}
}
