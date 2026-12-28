//
//  MicrosoftGraphCloudProviderTests.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Philipp Schmid on 26.04.21.
//  Copyright © 2021 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class MicrosoftGraphCloudProviderTests {
		private static let fileItem = #"{"id":"F","name":"file.txt","size":7,"file":{}}"#
		private static let emptyFileItem = #"{"id":"F","name":"file.txt","size":0,"file":{}}"#
		private static let nameAlreadyExists = #"{"error":{"code":"nameAlreadyExists","message":"Name already exists"}}"#
		private static let notAllowed = #"{"error":{"code":"notAllowed"}}"#
		private static let itemNotFound = #"{"error":{"code":"itemNotFound"}}"#
		private static let folderItem = #"{"id":"D","name":"folder","folder":{}}"#
		private static let remoteFolderItem = #"{"id":"shortcut","name":"shared","remoteItem":{"id":"remote","folder":{},"parentReference":{"driveId":"remoteDrive"}}}"#
		private static let remoteFileItem = #"{"id":"fileShortcut","name":"shared.txt","remoteItem":{"id":"remoteFile","file":{},"parentReference":{"driveId":"remoteDrive"}}}"#
		private static let inRoot = ReadLocation(path: "/file.txt", folders: [], lookups: ["root:/file.txt:"])
		private static let inFolder = ReadLocation(path: "/folder/file.txt", folders: [folderItem], lookups: ["root:/folder:", "D:/file.txt:"])
		private static let remoteFile = ReadLocation(path: "/shared.txt", folders: [], lookups: ["root:/shared.txt:"])
		private static let inRemoteFolder = ReadLocation(path: "/shared/file.txt", folders: [remoteFolderItem], lookups: ["root:/shared:", "remote:/file.txt:"])
		private static let inSubfolderOfRemoteFolder = ReadLocation(path: "/shared/folder/file.txt", folders: [remoteFolderItem, folderItem], lookups: ["root:/shared:", "remote:/folder:", "D:/file.txt:"])
		private static let versionedRemoteFileItem = #"{"id":"fileShortcut","name":"shared.txt","size":7,"cTag":"C","remoteItem":{"id":"remoteFile","file":{},"parentReference":{"driveId":"remoteDrive"}}}"#
		private static let downloadURL = "https://content.example.com/dl/SECRET%2FPATH?tempauth=SECRET%3D"
		private static let fileItemWithDownloadURL = #"{"id":"F","name":"file.txt","size":7,"file":{},"fileSystemInfo":{"lastModifiedDateTime":"2026-11-16T10:00:00Z"},"@microsoft.graph.downloadUrl":"\#(MicrosoftGraphCloudProviderTests.downloadURL)"}"#
		private static let folderItemOnOtherDrive = #"{"id":"P","name":"Folder","folder":{},"parentReference":{"driveId":"D2"}}"#

		let provider: MicrosoftGraphCloudProvider
		let maxPageSize = 100
		private let tmpDirURL: URL

		init() throws {
			URLProtocolMock.requestHandler = []
			self.provider = try MicrosoftGraphCloudProvider(client: .mocked(), maxPageSize: maxPageSize)
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		@Test
		func throwsCancellationErrorInCancelledTask() async {
			await assertThrowsCancellationErrorInCancelledTask(provider)
		}

		@Test
		func testConvertStandardError() {
			let cancellationError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
			#expect(MicrosoftGraphCloudProvider.convertStandardError(cancellationError) is CancellationError)
			#expect(MicrosoftGraphCloudProvider.convertStandardError(NSError(domain: "Test", code: 0, userInfo: [NSUnderlyingErrorKey: cancellationError])) is CancellationError)
			#expect((MicrosoftGraphCloudProvider.convertStandardError(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)) as? CloudProviderError) == .noInternetConnection)
		}

		@Test
		func uploadSessionURLIsNotLogged() async throws {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			let localURL = try makeLocalFile(in: tmpDirURL)
			let folderBody = "{\"id\":\"FolderIdentifier\",\"name\":\"folder\",\"folder\":{}}"
			URLProtocolMock.requestHandler = [
				{ request in (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(folderBody.utf8)) },
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem),
				{ request in (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{\"uploadUrl\":\"https://upload.example.com/up/SECRET-PATH-TOKEN?tempauth=SECRET-TEMPAUTH\"}".utf8)) },
				{ request in (HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!, Data("{\"id\":\"FileIdentifier\",\"name\":\"file.txt\",\"size\":7}".utf8)) }
			]

			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/folder/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil)

			#expect(URLProtocolMock.requestHandler.isEmpty)
			#expect(!logCapture.joinedMessages.contains("SECRET"))
			#expect(logCapture.messages.contains { $0.hasPrefix("--> PUT https://upload.example.com") })
		}

		// MARK: - Listings

		@Test
		func listingRequestsTopAndSelectedFields() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: #"{"value":[]}"#, onRequest: requests.record)]

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)

			let request = try #require(requests.requests.first)
			#expect(request.httpMethod == "GET")
			#expect(request.url?.path == "/v1.0/me/drive/items/root/children")
			#expect(try URLProtocolMock.queryParameter("$top", of: request) == "100")
			#expect(try URLProtocolMock.queryParameter("$select", of: request) == "id,name,size,cTag,folder,fileSystemInfo,parentReference,remoteItem")
			#expect(request.url?.query(percentEncoded: true) == "%24top=100&%24select=id%2Cname%2Csize%2CcTag%2Cfolder%2CfileSystemInfo%2CparentReference%2CremoteItem")
		}

		@Test
		func pageTokenIsSentUnchanged() async throws {
			let pageToken = "https://graph.microsoft.com/v1.0/me/drive/items/root/children?$top=3&$skiptoken=a%3Db%2Bc"
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: #"{"value":[]}"#, onRequest: requests.record)]

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: pageToken)

			#expect(requests.requests.map(\.url?.absoluteString) == [pageToken])
		}

		/// A remote item's requests go to its own drive, whatever drive the provider addresses.
		@Test
		func itemDriveTakesPrecedenceOverProviderDrive() async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), driveIdentifier: "D1")
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: #"{"value":[\#(MicrosoftGraphCloudProviderTests.remoteFolderItem)]}"#, onRequest: requests.record),
				URLProtocolMock.handler(body: #"{"value":[]}"#, onRequest: requests.record)
			]

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/shared"), withPageToken: nil)

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/drives/D1/items/root/children", "/v1.0/drives/remoteDrive/items/remote/children"])
		}

		@Test
		func driveIdentifiersAreEscaped() async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), driveIdentifier: "b!D")
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: #"{"value":[]}"#, onRequest: requests.record)]

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)

			#expect(requests.requests.map { $0.url?.path(percentEncoded: true) } == ["/v1.0/drives/b%21D/items/root/children"])
		}

		@Test
		func pageTokenOutsideGraphIsInvalidWithoutRequest() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: #"{"value":[]}"#)]

			for pageToken in ["https://evil.example/v1.0/me/drive/items/D/children?$skiptoken=X", "http://graph.microsoft.com/v1.0/me/drive/items/D/children", "https://graph.microsoft.com.evil.example/v1.0", "not a URL"] {
				await #expect(throws: CloudProviderError.pageTokenInvalid, "\(pageToken)") { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: pageToken) }
			}
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func badRequestForPageTokenIsPageTokenInvalid() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 400)]

			await #expect(throws: CloudProviderError.pageTokenInvalid) { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: "https://graph.microsoft.com/v1.0/me/drive/items/D/children?$skiptoken=STALE") }
		}

		/// A page of 1000 items without `$select` is about 1.5 MB, which the metadata body limit must allow.
		@Test
		func fullPageOfChildrenIsListed() async throws {
			let padding = String(repeating: "x", count: 1360)
			let items = (0 ..< 1000).map { #"{"id":"ID\#($0)","name":"file\#($0).txt","size":7,"file":{"mimeType":"text/plain"},"description":"\#(padding)"}"# }
			let body = #"{"value":[\#(items.joined(separator: ","))]}"#
			#expect(body.utf8.count > 1_400_000)
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), maxPageSize: 1000)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: body)]

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)

			#expect(itemList.items.count == 1000)
		}

		/// A shared item added to My files lists as its target's type, and requests for its path reach the target.
		@Test
		func listingMarksRemoteItemAsAlias() async throws {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: #"{"value":[\#(MicrosoftGraphCloudProviderTests.remoteFolderItem),\#(MicrosoftGraphCloudProviderTests.remoteFileItem),\#(MicrosoftGraphCloudProviderTests.fileItem)]}"#)]

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)

			#expect(itemList.items.map(\.cloudPath) == [CloudPath("/shared"), CloudPath("/shared.txt"), CloudPath("/file.txt")])
			#expect(itemList.items.map(\.itemType) == [.folder, .file, .file])
			#expect(itemList.items.map(\.isAlias) == [true, true, false])
		}

		@Test
		func downloadThroughRemoteItemIsMarkedAsAlias() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: #"{"value":[\#(MicrosoftGraphCloudProviderTests.remoteFileItem),\#(MicrosoftGraphCloudProviderTests.fileItem)]}"#),
				URLProtocolMock.handler(body: #"{"id":"remoteFile","name":"shared.txt","size":7,"file":{}}"#),
				URLProtocolMock.handler(body: "content"),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem),
				URLProtocolMock.handler(body: "content")
			]

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			let remoteItemMetadata = try await provider.downloadFile(from: CloudPath("/shared.txt"), to: tmpDirURL.appending(component: "shared.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)
			let fileMetadata = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(remoteItemMetadata.isAlias)
			#expect(!fileMetadata.isAlias)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func downloadBelowRemoteItemIsMarkedAsAlias() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: #"{"value":[\#(MicrosoftGraphCloudProviderTests.remoteFolderItem)]}"#),
				URLProtocolMock.handler(body: #"{"value":[\#(MicrosoftGraphCloudProviderTests.fileItem)]}"#),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem),
				URLProtocolMock.handler(body: "content")
			]

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/shared"), withPageToken: nil)
			let metadata = try await provider.downloadFile(from: CloudPath("/shared/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(metadata.isAlias)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// A provider that lists a folder only through a page token, e.g. in a relaunched process, caches the folder's row before its children.
		@Test
		func downloadBelowRemoteItemListedThroughPageTokenIsMarkedAsAlias() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.remoteFolderItem),
				URLProtocolMock.handler(body: #"{"value":[\#(MicrosoftGraphCloudProviderTests.fileItem)]}"#),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem),
				URLProtocolMock.handler(body: "content")
			]

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/shared"), withPageToken: "https://graph.microsoft.com/v1.0/drives/remoteDrive/items/remote/children?$skiptoken=NEXT")
			let metadata = try await provider.downloadFile(from: CloudPath("/shared/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(metadata.isAlias)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func rootDownloadThrowsItemTypeMismatchWithoutRequest() async {
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.downloadFile(from: .root, to: tmpDirURL.appending(component: "root", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil) }
		}

		/// An item whose name is no single path component is neither listed nor cached, so that it shadows no path and doesn't replace the cached root.
		@Test
		func listingSkipsNamesThatAreNoSinglePathComponent() async throws {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: #"{"value":[{"id":"X1","name":".","folder":{}},{"id":"X2","name":"a/b","size":7,"file":{}},\#(MicrosoftGraphCloudProviderTests.fileItem)],"@odata.nextLink":"https://graph.microsoft.com/v1.0/me/drive/items/root/children?$skiptoken=NEXT"}"#),
				URLProtocolMock.handler(statusCode: 404, onRequest: requests.record)
			]

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			await #expect(throws: (any Error).self) { try await provider.fetchItemMetadata(at: CloudPath("/a/b")) }

			#expect([CloudPath("/file.txt")] == itemList.items.map(\.cloudPath))
			#expect(itemList.nextPageToken == "https://graph.microsoft.com/v1.0/me/drive/items/root/children?$skiptoken=NEXT")
			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/a:"])
			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("$select", of: $0) } == [MicrosoftGraphAPI.DriveItem.selectedFields])
			#expect(logCapture.messages.count(where: { $0.hasSuffix("because its name is no single path component") }) == 2)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func listingOfItemWithoutNameThrowsMissingItemName() async throws {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: #"{"value":[{"id":"F","size":7,"file":{}}]}"#)]

			let error = try await #require(throws: (any Error).self) { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }
			guard case MicrosoftGraphError.missingItemName = error else {
				Issue.record("Unexpected error: \(error)")
				return
			}
		}

		// MARK: - Metadata

		@Test
		func itemMetadataSelectsFields() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: requests.record),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: requests.record)
			]

			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(metadata.size == 7)
			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/file.txt:", "/v1.0/me/drive/items/F"])
			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("$select", of: $0) } == [MicrosoftGraphAPI.DriveItem.selectedFields, MicrosoftGraphAPI.DriveItem.selectedFields])
		}

		@Test
		func pathLookupEscapesNameAsOneComponent() async {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 404, onRequest: requests.record)]

			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/a=b #%.txt")) }

			#expect(requests.requests.map { $0.url?.path(percentEncoded: true) } == ["/v1.0/me/drive/items/root:/a%3Db%20%23%25.txt:"])
		}

		@Test
		func itemIdentifiersAreEscaped() async throws {
			let item = #"{"id":"A!1","name":"file.txt","file":{}}"#
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: item), URLProtocolMock.handler(body: item, onRequest: requests.record)]

			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(requests.requests.map { $0.url?.path(percentEncoded: true) } == ["/v1.0/me/drive/items/A%211"])
		}

		/// An inaccessible item answers 403, which signing in again wouldn't fix.
		@Test
		func forbiddenItemThrowsRawError() async throws {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 403)]

			let error = try await #require(throws: (any Error).self) { try await provider.fetchItemMetadata(at: CloudPath("/file.txt")) }
			guard case MicrosoftGraphError.unexpectedHTTPStatusCode(code: 403) = error else {
				Issue.record("Unexpected error: \(error)")
				return
			}
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Items That Left Their Path

		/// A name or folder that only seems to differ from the path sends no lookup.
		@Test(arguments: [false, true])
		func readOfItemAtItsPathSendsNoLookup(isDownload: Bool) async throws {
			let cases = [
				ReadCase(name: "same folder", location: MicrosoftGraphCloudProviderTests.inFolder, answer: #"{"id":"F","name":"file.txt","file":{},"parentReference":{"id":"D"}}"#),
				ReadCase(name: "folder ID in another case", location: MicrosoftGraphCloudProviderTests.inFolder, answer: #"{"id":"F","name":"file.txt","file":{},"parentReference":{"id":"d"}}"#),
				ReadCase(name: "no folder ID", location: MicrosoftGraphCloudProviderTests.inFolder, answer: #"{"id":"F","name":"file.txt","file":{},"parentReference":{"driveId":"X"}}"#),
				ReadCase(name: "item in the root", location: MicrosoftGraphCloudProviderTests.inRoot, answer: #"{"id":"F","name":"file.txt","file":{},"parentReference":{"id":"R"}}"#),
				ReadCase(name: "remote item", location: MicrosoftGraphCloudProviderTests.remoteFile, item: MicrosoftGraphCloudProviderTests.remoteFileItem, identifier: "remoteFile", answer: #"{"id":"remoteFile","name":"target.txt","file":{},"parentReference":{"id":"T"}}"#),
				ReadCase(name: "item in a remote folder", location: MicrosoftGraphCloudProviderTests.inRemoteFolder, answer: #"{"id":"F","name":"file.txt","file":{},"parentReference":{"id":"T"}}"#),
				ReadCase(name: "item in a subfolder of a remote folder", location: MicrosoftGraphCloudProviderTests.inSubfolderOfRemoteFolder, answer: #"{"id":"F","name":"file.txt","file":{},"parentReference":{"id":"D"}}"#)
			]
			for testCase in cases {
				let provider = try MicrosoftGraphCloudProvider(client: .mocked())
				let requests = RequestRecorder()
				let responses = testCase.location.folders + [testCase.item, testCase.answer] + (isDownload ? ["content"] : [])
				URLProtocolMock.requestHandler = responses.map { URLProtocolMock.handler(body: $0, onRequest: requests.record) } + [URLProtocolMock.handler(statusCode: 404)]

				let metadata = try await read(testCase.location.path, from: provider, isDownload: isDownload, to: makeDownloadURL())

				#expect(metadata.cloudPath == CloudPath(testCase.location.path), "\(testCase.name)")
				#expect(MicrosoftGraphCloudProviderTests.addressedItems(of: requests) == testCase.location.lookups + [testCase.identifier] + (isDownload ? ["\(testCase.identifier)/content"] : []), "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.count == 1, "\(testCase.name)")
			}
		}

		/// The cached identifier leads to an item that another client renamed or moved, so the read returns the item that a new lookup finds at the path.
		@Test(arguments: [false, true])
		func readOfItemThatLeftItsPathReturnsItemFoundThere(isDownload: Bool) async throws {
			let cases = [
				ReadCase(name: "renamed", location: MicrosoftGraphCloudProviderTests.inFolder, answer: #"{"id":"F","name":"renamed.txt","file":{},"parentReference":{"id":"D"}}"#),
				ReadCase(name: "moved", location: MicrosoftGraphCloudProviderTests.inFolder, answer: #"{"id":"F","name":"file.txt","file":{},"parentReference":{"id":"E"}}"#),
				ReadCase(name: "renamed without a folder ID", location: MicrosoftGraphCloudProviderTests.inFolder, answer: #"{"id":"F","name":"renamed.txt","file":{}}"#),
				ReadCase(name: "renamed in the root", location: MicrosoftGraphCloudProviderTests.inRoot, answer: #"{"id":"F","name":"renamed.txt","file":{},"parentReference":{"id":"R"}}"#),
				ReadCase(name: "renamed in a remote folder", location: MicrosoftGraphCloudProviderTests.inRemoteFolder, answer: #"{"id":"F","name":"renamed.txt","file":{},"parentReference":{"id":"remote"}}"#),
				ReadCase(name: "moved out of a subfolder of a remote folder", location: MicrosoftGraphCloudProviderTests.inSubfolderOfRemoteFolder, answer: #"{"id":"F","name":"file.txt","file":{},"parentReference":{"id":"remote"}}"#)
			]
			let newItem = #"{"id":"N","name":"file.txt","size":3,"file":{}}"#
			for testCase in cases {
				let provider = try MicrosoftGraphCloudProvider(client: .mocked())
				let requests = RequestRecorder()
				let localURL = makeDownloadURL()
				let responses = testCase.location.folders + [testCase.item, testCase.answer] + testCase.location.folders + [newItem, newItem] + (isDownload ? ["new"] : [])
				URLProtocolMock.requestHandler = responses.map { URLProtocolMock.handler(body: $0, onRequest: requests.record) } + [URLProtocolMock.handler(statusCode: 404)]

				let metadata = try await read(testCase.location.path, from: provider, isDownload: isDownload, to: localURL)

				#expect(metadata.size == 3, "\(testCase.name)")
				#expect(MicrosoftGraphCloudProviderTests.addressedItems(of: requests) == testCase.location.lookups + ["F"] + testCase.location.lookups + ["N"] + (isDownload ? ["N/content"] : []), "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.count == 1, "\(testCase.name)")
				if isDownload {
					#expect(try Data("new".utf8) == Data(contentsOf: localURL), "\(testCase.name)")
				}
			}
		}

		@Test(arguments: [false, true])
		func readOfItemThatLeftItsPathThrowsItemNotFoundIfNothingIsThere(isDownload: Bool) async {
			let requests = RequestRecorder()
			let localURL = makeDownloadURL()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: requests.record),
				URLProtocolMock.handler(body: #"{"id":"F","name":"renamed.txt","file":{}}"#, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 404, onRequest: requests.record),
				URLProtocolMock.handler(body: "content")
			]

			await #expect(throws: CloudProviderError.itemNotFound) { try await read("/file.txt", from: provider, isDownload: isDownload, to: localURL) }

			#expect(MicrosoftGraphCloudProviderTests.addressedItems(of: requests) == ["root:/file.txt:", "F", "root:/file.txt:"])
			#expect(URLProtocolMock.requestHandler.count == 1)
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		/// Another client replaced the folder of the cached item by a shared one, or the other way round. The download goes to the drive of the new item and is marked by the new folder, because a vault folder delete must not follow a directory ID that it reached through a remote item.
		@Test(arguments: [true, false])
		func downloadAfterFolderChangedItsKindUsesNewFolder(becomesRemote: Bool) async throws {
			let ownFolder = #"{"id":"D","name":"folder","folder":{},"parentReference":{"driveId":"ownDrive"}}"#
			let remoteFolder = #"{"id":"shortcut","name":"folder","remoteItem":{"id":"remote","folder":{},"parentReference":{"driveId":"remoteDrive"}}}"#
			let ownFile = #"{"id":"F","name":"file.txt","file":{},"parentReference":{"id":"D","driveId":"ownDrive"}}"#
			let remoteFile = #"{"id":"N","name":"file.txt","file":{},"parentReference":{"id":"remote","driveId":"remoteDrive"}}"#
			let movedFile = #"{"id":"X","name":"renamed.txt","file":{}}"#
			let requests = RequestRecorder()
			let responses = becomesRemote ? [ownFolder, ownFile, movedFile, remoteFolder, remoteFile, remoteFile, "new"] : [remoteFolder, remoteFile, movedFile, ownFolder, ownFile, ownFile, "new"]
			URLProtocolMock.requestHandler = responses.map { URLProtocolMock.handler(body: $0, onRequest: requests.record) }

			let metadata = try await read("/folder/file.txt", from: provider, isDownload: true, to: makeDownloadURL())

			#expect(metadata.isAlias == becomesRemote)
			let newItemPath = becomesRemote ? "/v1.0/drives/remoteDrive/items/N" : "/v1.0/drives/ownDrive/items/F"
			#expect(requests.requests.suffix(2).map(\.url?.path) == [newItemPath, "\(newItemPath)/content"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Graph finds an item by its name in another case or normalization and reports the stored name. In the last pair, uppercasing turns a combining iota into a letter, whose place among the other marks must not depend on how the name is written.
		@Test(arguments: [
			("file.txt", "File.TXT"),
			("\u{e4}.txt", "a\u{308}.txt"),
			("a\u{308}.txt", "\u{c4}.txt"),
			("STRASSE", "stra\u{df}e"),
			("STRA\u{1e9e}E", "stra\u{df}e"),
			("\u{130}.txt", "i\u{307}.txt"),
			("\u{3a3}", "\u{3c2}"),
			("\u{1fb3}\u{308}", "\u{391}\u{308}\u{399}")
		])
		func nameInOtherCaseOrNormalizationIsAtPath(pathName: String, reportedName: String) async throws {
			let item = URLProtocolMock.handler(body: #"{"id":"F","name":"\#(reportedName)","file":{}}"#)
			URLProtocolMock.requestHandler = [item, item, URLProtocolMock.handler(statusCode: 404)]

			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/\(pathName)"))

			#expect(metadata.name == reportedName)
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test(arguments: [("a.txt", "\u{e4}.txt"), ("x2", "x\u{b2}"), ("file.txt", "file.txt "), ("\u{3b1}\u{308}\u{345}", "\u{391}\u{399}\u{308}")])
		func nameThatDiffersInMoreThanCaseAndNormalizationLeftPath(pathName: String, reportedName: String) async {
			let item = URLProtocolMock.handler(body: #"{"id":"F","name":"\#(reportedName)","file":{}}"#)
			URLProtocolMock.requestHandler = [item, item, URLProtocolMock.handler(statusCode: 404)]

			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/\(pathName)")) }

			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func rootIsAtItsPathWhateverNameGraphReports() async throws {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: #"{"id":"R","name":"root","folder":{},"parentReference":{"id":"X"}}"#), URLProtocolMock.handler(statusCode: 404)]

			let metadata = try await provider.fetchItemMetadata(at: .root)

			#expect(metadata.itemType == .folder)
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		// MARK: - Transfers

		@Test
		func downloadAwaitsOnTaskCreationBeforeResumingTask() async throws {
			let provider = provider
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			let probe = OnTaskCreationProbe()
			URLProtocolMock.requestHandler = downloadPreparation() + [URLProtocolMock.handler(body: "content", onRequest: { _ in probe.expectOnTaskCreationReturned() })]

			let metadata = try await cancellingValue(of: Task {
				try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: probe.onTaskCreation())
			})

			probe.expectAwaited()
			#expect(try Data("content".utf8) == Data(contentsOf: localURL))
			#expect(metadata.size == 7)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func uploadAwaitsOnTaskCreationBeforeResumingTask() async throws {
			let provider = provider
			let localURL = try makeLocalFile(in: tmpDirURL)
			let probe = OnTaskCreationProbe()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 404), URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: { _ in probe.expectOnTaskCreationReturned() })]

			let metadata = try await cancellingValue(of: Task {
				try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: probe.onTaskCreation())
			})

			probe.expectAwaited()
			#expect(metadata.size == 7)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func uploadThroughSymbolicLinkSendsTarget() async throws {
			let linkURL = tmpDirURL.appending(component: "link.txt", directoryHint: .notDirectory)
			try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: makeLocalFile(in: tmpDirURL))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 404), URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: requests.record)]

			_ = try await provider.uploadFile(from: linkURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)

			#expect(requests.requests.map(\.httpBody) == [Data("content".utf8)])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// An edit of a small file goes through a session, because a repeated content upload could overwrite a version saved meanwhile. The chunks go to the upload URL exactly as the response spells it.
		@Test
		func uploadCreatesSessionByPath() async throws {
			let uploadURL = "https://upload.example.com/up/a%2Fb?tempauth=x%3Dy"
			let requests = RequestRecorder()
			let taskCount = OSAllocatedUnfairLock(initialState: 0)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem),
				URLProtocolMock.handler(body: #"{"uploadUrl":"\#(uploadURL)"}"#, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: requests.record)
			]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/a=b.txt"), mode: .replace, progress: nil, onTaskCreation: { _ in
				taskCount.withLock { $0 += 1 }
			})

			let sentRequests = requests.requests
			try #require(sentRequests.count == 2)
			#expect(sentRequests[0].httpMethod == "POST")
			#expect(sentRequests[0].httpBody?.isEmpty ?? true)
			#expect(sentRequests[0].url?.path == "/v1.0/me/drive/items/root:/a=b.txt:/createUploadSession")
			#expect(sentRequests[0].url?.path(percentEncoded: true) == "/v1.0/me/drive/items/root:/a%3Db.txt:/createUploadSession")
			#expect(sentRequests[1].url?.absoluteString == uploadURL)
			#expect(sentRequests[1].httpMethod == "PUT")
			#expect(sentRequests[1].value(forHTTPHeaderField: "Content-Length") == "7")
			#expect(sentRequests[1].value(forHTTPHeaderField: "Content-Range") == "bytes 0-6/7")
			#expect(taskCount.withLock { $0 } == 1)
		}

		@Test
		func downloadWithCancellationDuringOnTaskCreation() async {
			let provider = provider
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			URLProtocolMock.requestHandler = downloadPreparation() + [URLProtocolMock.handler(body: "content")]

			await expectCancelledBeforeResume {
				try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: cancellingOnTaskCreation())
			}

			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		@Test
		func uploadWithCancellationDuringOnTaskCreation() async throws {
			let provider = provider
			let localURL = try makeLocalFile(in: tmpDirURL)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 404), URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.fileItem)]

			await expectCancelledBeforeResume {
				try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: cancellingOnTaskCreation())
			}
		}

		@Test
		func uploadOfSeveralChunksSendsEachChunkOnceAndHandsOverNoTask() async throws {
			let chunkLength = 5 * 1024 * 1024
			let content = Data((0 ..< chunkLength * 3 / 2).map { UInt8($0 % 251) })
			let localURL = try makeLocalFile(in: tmpDirURL, data: content)
			let temporaryFiles = try uuidNamedTemporaryFiles()
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)))
			let requests = RequestRecorder()
			let fractionBeforeSecondChunk = OSAllocatedUnfairLock<Double?>(initialState: nil)
			let taskCount = OSAllocatedUnfairLock(initialState: 0)
			URLProtocolMock.requestHandler = uploadPreparation() + [
				URLProtocolMock.handler(statusCode: 202, body: "{}", onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 201, body: #"{"id":"F","name":"file.txt","size":7864320,"file":{}}"#, onRequest: { request in
					fractionBeforeSecondChunk.withLock { $0 = progress.fractionCompleted }
					requests.record(request)
				})
			]

			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: progress, onTaskCreation: { _ in
				taskCount.withLock { $0 += 1 }
			})

			let sentChunks = requests.requests
			#expect(sentChunks.map(\.httpMethod) == ["PUT", "PUT"])
			#expect(sentChunks.map { $0.value(forHTTPHeaderField: "Content-Range") } == ["bytes 0-5242879/7864320", "bytes 5242880-7864319/7864320"])
			#expect([content.prefix(chunkLength), content.suffix(from: chunkLength)] == sentChunks.map(\.httpBody))
			// The first chunk holds two thirds of the bytes.
			#expect(try abs(0.999 * 2 / 3 - #require(fractionBeforeSecondChunk.withLock { $0 })) <= 0.001)
			// The last chunk holds the remaining third, so the upload's share isn't exceeded.
			#expect(try abs(0.999 - #require(fractions.withLock { $0 }.last)) <= 0.001)
			#expect(taskCount.withLock { $0 } == 0)
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The file's size changes while its second chunk is uploaded, so the last chunk, which would complete the upload, isn't sent.
		@Test(arguments: [false, true])
		func uploadOfFileWhoseSizeChangesStopsBeforeLastChunk(grows: Bool) async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789")
			let temporaryFiles = try uuidNamedTemporaryFiles()
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = uploadPreparation() + [
				URLProtocolMock.handler(statusCode: 202, body: "{}", onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 202, body: "{}", onRequest: { request in
					requests.record(request)
					if grows {
						try? appendToLocalFile(at: localURL, content: "A")
					} else {
						try? truncateLocalFile(at: localURL, toLength: 9)
					}
				}),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 201, body: #"{"id":"F","name":"file.txt","size":10,"file":{}}"#, onRequest: requests.record)
			]

			await #expect(throws: CloudProviderError.uploadSourceSizeMismatch) { try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
			#expect(requests.requests.map { $0.value(forHTTPHeaderField: "Content-Range") } == ["bytes 0-3/10", "bytes 4-7/10", nil])
			#expect(requests.requests.last?.httpMethod == "DELETE")
			#expect(URLProtocolMock.requestHandler.count == 1)
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
		}

		/// Graph documents that it completes an upload session with the final chunk, so a 202 to it isn't followed by an empty chunk.
		@Test
		func acceptedFinalChunkThrows() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			let temporaryFiles = try uuidNamedTemporaryFiles()
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = uploadPreparation(replacingFile: true) + [
				URLProtocolMock.handler(statusCode: 202, body: "{}"),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.fileItem)
			]

			let error = try await #require(throws: (any Error).self) { try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil) }
			guard case MicrosoftGraphError.unexpectedHTTPStatusCode(code: 202) = error else {
				Issue.record("Unexpected error: \(error)")
				return
			}
			#expect(requests.requests.map(\.httpMethod) == ["DELETE"])
			#expect(URLProtocolMock.requestHandler.count == 1)
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
		}

		@Test(arguments: [CloudUploadMode.createOnly, .replace])
		func emptyFileIsUploadedWithOneRequest(mode: CloudUploadMode) async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "")
			let temporaryFiles = try uuidNamedTemporaryFiles()
			let requests = RequestRecorder()
			let taskCount = OSAllocatedUnfairLock(initialState: 0)
			URLProtocolMock.requestHandler = [
				mode == .replace ? URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem) : URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: mode == .replace ? 200 : 201, body: MicrosoftGraphCloudProviderTests.emptyFileItem, onRequest: requests.record)
			]

			let metadata = try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: mode, progress: nil, onTaskCreation: { _ in
				taskCount.withLock { $0 += 1 }
			})

			#expect(metadata.size == 0)
			let request = try #require(requests.requests.first)
			#expect(request.httpMethod == "PUT")
			#expect(request.url?.absoluteString == "https://graph.microsoft.com/v1.0/me/drive/items/root:/file.txt:/content" + (mode == .replace ? "" : "?%40microsoft.graph.conflictBehavior=fail"))
			#expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer TOKEN")
			#expect(request.value(forHTTPHeaderField: "Content-Type") == "text/plain")
			#expect(request.value(forHTTPHeaderField: "Content-Range") == nil)
			#expect((request.httpBody ?? Data()).isEmpty)
			#expect(taskCount.withLock { $0 } == 1)
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func emptyFileUploadEscapesNameAsOneComponent() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "")
			let temporaryFiles = try uuidNamedTemporaryFiles()
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.emptyFileItem, onRequest: requests.record)
			]

			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/a=b #%.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)

			#expect(requests.requests.map { $0.url?.path(percentEncoded: true) } == ["/v1.0/me/drive/items/root:/a%3Db%20%23%25.txt:/content"])
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func emptyFileThatGrewBeforeUploadThrows() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "")
			let temporaryFiles = try uuidNamedTemporaryFiles()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(statusCode: 404, onRequest: { _ in
					try? appendToLocalFile(at: localURL, content: "A")
				}),
				URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.emptyFileItem)
			]

			await #expect(throws: CloudProviderError.uploadSourceSizeMismatch) { try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.count == 1)
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
		}

		/// A byte written to the local file after its check isn't sent by a retry, which sends the library's own empty file again.
		@Test
		func retriedUploadOfEmptyFileSendsNoByteWrittenAfterCheck() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "")
			let temporaryFiles = try uuidNamedTemporaryFiles()
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: 401, onRequest: { _ in
					try? appendToLocalFile(at: localURL, content: "A")
				}),
				URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.emptyFileItem, onRequest: requests.record)
			]

			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)

			let retry = try #require(requests.requests.first)
			#expect(retry.value(forHTTPHeaderField: "Authorization") == "Bearer REFRESHED")
			#expect((retry.httpBody ?? Data()).isEmpty)
			#expect(try Data(contentsOf: localURL) == Data("A".utf8), "The local file didn't grow before the retry")
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The upload URL is pre-authenticated, so signing in again can't fix a refused chunk. A 404 concerns the upload session, not the item.
		@Test
		func refusedChunkThrowsErrorOfItsStatus() async throws {
			let cases: [(statusCode: Int, expectedError: Error)] = [
				(401, MicrosoftGraphError.unexpectedHTTPStatusCode(code: 401)),
				(403, MicrosoftGraphError.unexpectedHTTPStatusCode(code: 403)),
				(404, MicrosoftGraphError.unexpectedHTTPStatusCode(code: 404)),
				(507, CloudProviderError.quotaInsufficient)
			]
			let localURL = try makeLocalFile(in: tmpDirURL)
			for testCase in cases {
				URLProtocolMock.requestHandler = uploadPreparation(replacingFile: true) + [URLProtocolMock.handler(statusCode: testCase.statusCode), URLProtocolMock.handler(statusCode: 204)]

				let error = try await #require(throws: (any Error).self, "\(testCase.statusCode)") { try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil) }
				#expect(String(describing: testCase.expectedError) == String(describing: error), "\(testCase.statusCode)")
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.statusCode)")
			}
		}

		@Test
		func uploadSessionErrorsStopBeforeAnyChunk() async throws {
			let cases: [(sessionBody: String, expectsDecodingError: Bool)] = [("{}", false), (#"{"uploadUrl":""}"#, false), (#"{"uploadUrl":"http://upload.example.com/up/TOKEN"}"#, false), (#"{"uploadUrl":"https:/up/TOKEN"}"#, false), (#"{"uploadUrl":42}"#, true)]
			let localURL = try makeLocalFile(in: tmpDirURL)
			for testCase in cases {
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem), URLProtocolMock.handler(body: testCase.sessionBody), URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.fileItem)]

				let error = try await #require(throws: (any Error).self, "\(testCase.sessionBody)") { try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil) }
				switch error {
				case is DecodingError where testCase.expectsDecodingError, MicrosoftGraphError.unexpectedContent where !testCase.expectsDecodingError:
					break
				default:
					Issue.record("\(testCase.sessionBody): unexpected error \(error)")
				}
				#expect(URLProtocolMock.requestHandler.count == 1, "\(testCase.sessionBody)")
			}
		}

		// MARK: - Choice of the Upload's Request

		@Test(arguments: [CloudUploadMode.createOnly, .replace])
		func newFileUpToChunkLengthIsUploadedWithOneRequest(mode: CloudUploadMode) async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123")
			let temporaryFiles = try uuidNamedTemporaryFiles()
			let requests = RequestRecorder()
			let taskCount = OSAllocatedUnfairLock(initialState: 0)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: requests.record),
				URLProtocolMock.handler()
			]

			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: mode, progress: nil, onTaskCreation: { _ in
				taskCount.withLock { $0 += 1 }
			})

			#expect(requests.requests.map(\.url?.absoluteString) == ["https://graph.microsoft.com/v1.0/me/drive/items/root:/file.txt:/content?%40microsoft.graph.conflictBehavior=fail"])
			#expect(requests.requests.map(\.httpBody) == [Data("0123".utf8)])
			#expect(taskCount.withLock { $0 } == 1)
			#expect(URLProtocolMock.requestHandler.count == 1)
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
		}

		/// Only a create-only session needs a free name.
		@Test(arguments: [(false, CloudUploadMode.createOnly), (false, .replace), (true, .replace)])
		func fileOverChunkLengthCreatesSession(replacesFile: Bool, mode: CloudUploadMode) async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "01234")
			let requests = RequestRecorder()
			let taskCount = OSAllocatedUnfairLock(initialState: 0)
			URLProtocolMock.requestHandler = [
				replacesFile ? URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem) : URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(body: #"{"uploadUrl":"https://upload.example.com/up/TOKEN"}"#, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 202, body: "{}"),
				URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.fileItem)
			]

			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: mode, progress: nil, onTaskCreation: { _ in
				taskCount.withLock { $0 += 1 }
			})

			let request = try #require(requests.requests.first)
			#expect(request.url?.path == "/v1.0/me/drive/items/root:/file.txt:/createUploadSession")
			#expect(request.value(forHTTPHeaderField: "If-Match") == nil)
			if mode == .replace {
				#expect(request.httpBody?.isEmpty ?? true)
			} else {
				#expect(try (["item": ["@microsoft.graph.conflictBehavior": "fail"]] as NSDictionary) == MicrosoftGraphCloudProviderTests.jsonBody(of: request))
			}
			#expect(taskCount.withLock { $0 } == 0)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The name file of a shortened name goes up without a session, whose placeholder would stay as an empty `name.c9s` if the process ended.
		@Test
		func nameFileOfShortenedNameIsUploadedWithOneRequest() async throws {
			let decorator = try VaultFormat7ShorteningProviderDecorator(delegate: provider, vaultPath: .root)
			let folder: (String) -> @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?) = { URLProtocolMock.handler(body: #"{"id":"\#($0)","name":"\#($0)","folder":{}}"#) }
			let requests = RequestRecorder()
			let directoryName = "CDEFGHIJKLMNOPQRSTUVWXYZ234567"
			URLProtocolMock.requestHandler = [
				folder("d"), folder("AB"), folder(directoryName),
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: 201, body: #"{"id":"S","name":"S.c9s","folder":{}}"#),
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: 201, body: #"{"id":"N","name":"name.c9s","size":7,"file":{}}"#, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: 201, body: #"{"id":"C","name":"contents.c9r","size":7,"file":{}}"#, onRequest: requests.record)
			]

			_ = try await decorator.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/d/AB/\(directoryName)/\(String(repeating: "a", count: 217)).c9r"), mode: .createOnly, progress: nil, onTaskCreation: nil)

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/S:/name.c9s:/content", "/v1.0/me/drive/items/S:/contents.c9r:/content"])
			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("@microsoft.graph.conflictBehavior", of: $0) } == ["fail", "fail"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Name Taken During an Upload

		/// The system may have sent the file twice, so the file at the name can be a newer version of the uploaded one.
		@Test(arguments: ["content", ""])
		func replacingUploadDoesNotReplaceFileThatTookFreeName(content: String) async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 404), URLProtocolMock.handler(statusCode: 409, body: MicrosoftGraphCloudProviderTests.nameAlreadyExists, onRequest: requests.record), URLProtocolMock.handler()]

			let error = try await #require(throws: (any Error).self) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: content), to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil) }

			guard case MicrosoftGraphError.unexpectedHTTPStatusCode(code: 409) = error else {
				Issue.record("Unexpected error: \(error)")
				return
			}
			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("@microsoft.graph.conflictBehavior", of: $0) } == ["fail"])
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func createOnlyUploadRefusesNameTakenMeanwhile() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 404), URLProtocolMock.handler(statusCode: 409, body: MicrosoftGraphCloudProviderTests.nameAlreadyExists), URLProtocolMock.handler()]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		/// The first attempt may have created the file itself, so the 409 to the second one doesn't prove that another client took the name.
		@Test
		func nameTakenAfterServerErrorIsNotReplaced() async throws {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 404), URLProtocolMock.handler(statusCode: 503), URLProtocolMock.handler(statusCode: 409, body: MicrosoftGraphCloudProviderTests.nameAlreadyExists), URLProtocolMock.handler()]

			let error = try await #require(throws: (any Error).self) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil) }

			guard case MicrosoftGraphError.unexpectedHTTPStatusCode(code: 503) = error else {
				Issue.record("Unexpected error: \(error)")
				return
			}
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		// MARK: - Cancelled Upload Sessions

		/// The last scripted response is left over unless a second `DELETE` takes it. With an empty queue, a second `DELETE` would only fail, which the cancellation ignores, so the test wouldn't notice it.
		@Test(arguments: [false, true], UploadInterruption.allCases)
		func interruptedUploadCancelsItsSessionOnce(replacesFile: Bool, interruption: UploadInterruption) async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			let cancellationResponses: [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)] = [URLProtocolMock.handler(statusCode: 204), URLProtocolMock.handler(statusCode: 503), { _ in throw URLError(.networkConnectionLost) }]
			for cancellationResponse in cancellationResponses {
				let localURL = try makeLocalFile(in: tmpDirURL, content: "01234567")
				let temporaryFiles = try uuidNamedTemporaryFiles()
				let canceller = TaskCanceller<CloudItemMetadata>()
				let requests = RequestRecorder()
				URLProtocolMock.requestHandler = uploadPreparation(replacingFile: replacesFile) + chunkResponses(of: interruption, localURL: localURL, canceller: canceller) + [
					{ request in
						requests.record(request)
						return try cancellationResponse(request)
					},
					URLProtocolMock.handler(statusCode: 204)
				]

				let upload = canceller.start {
					try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: replacesFile ? .replace : .createOnly, progress: nil, onTaskCreation: nil)
				}
				let error = try await #require(throws: (any Error).self) { try await cancellingValue(of: upload) }

				#expect(interruption.matches(error), "\(error)")
				#expect(requests.requests.map(\.httpMethod) == ["DELETE"])
				#expect(requests.requests.map(\.url?.absoluteString) == ["https://upload.example.com/up/TOKEN"])
				#expect(requests.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
				#expect(requests.requests.map(\.timeoutInterval) == [10])
				#expect(URLProtocolMock.requestHandler.count == 1)
				#expect(try temporaryFiles == uuidNamedTemporaryFiles())
			}
		}

		@Test
		func cancellationDuringOnTaskCreationCancelsSession() async throws {
			let provider = provider
			let localURL = try makeLocalFile(in: tmpDirURL)
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = uploadPreparation(replacingFile: true) + [URLProtocolMock.handler(statusCode: 204, onRequest: requests.record), URLProtocolMock.handler()]

			let upload = Task {
				try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: cancellingOnTaskCreation())
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: upload) }
			#expect(requests.requests.map(\.httpMethod) == ["DELETE"])
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		/// The local file is opened only once the session exists.
		@Test
		func missingLocalFileCancelsSession() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem),
				URLProtocolMock.handler(body: #"{"uploadUrl":"https://upload.example.com/up/TOKEN"}"#, onRequest: { _ in
					try? FileManager.default.removeItem(at: localURL)
				}),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record),
				URLProtocolMock.handler()
			]

			await #expect(throws: CocoaError.self) { try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil) }

			#expect(requests.requests.map(\.httpMethod) == ["DELETE"])
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func failedCancellationLogsOnlyOriginOfSessionURL() async {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			URLProtocolMock.requestHandler = uploadPreparation(replacingFile: true) + [URLProtocolMock.handler(statusCode: 403), { _ in throw URLError(.networkConnectionLost) }]

			await #expect(throws: (any Error).self) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil) }

			#expect(logCapture.messages.contains { $0.hasPrefix("--> DELETE https://upload.example.com/<redacted>") }, "\(logCapture.joinedMessages)")
			#expect(logCapture.messages.contains { $0.hasPrefix("MicrosoftGraphHTTPClient: DELETE https://upload.example.com/<redacted> failed with") }, "\(logCapture.joinedMessages)")
			#expect(!logCapture.joinedMessages.contains("up/TOKEN"), "\(logCapture.joinedMessages)")
		}

		/// An item without a name fails the upload only after its commit, like a failed cache write.
		@Test(arguments: [(#"{"id":"F","name":"file.txt","size":7,"file":{}}"#, false), (#"{"id":"F"}"#, true)])
		func finishedSessionIsNotCancelled(itemBody: String, throwsMissingItemName: Bool) async throws {
			URLProtocolMock.requestHandler = uploadPreparation(replacingFile: true) + [URLProtocolMock.handler(body: itemBody), URLProtocolMock.handler(statusCode: 204)]
			var hasMissingItemName = false

			do {
				_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil)
			} catch MicrosoftGraphError.missingItemName {
				hasMissingItemName = true
			}

			#expect(hasMissingItemName == throwsMissingItemName)
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		// MARK: - Empty File at the Name

		@Test
		func createOnlyUploadOverChunkLengthReplacesUnchangedEmptyFile() async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.emptyFileItem),
				URLProtocolMock.handler(body: #"{"size":0,"eTag":"\"{F},1\"","file":{}}"#, onRequest: requests.record),
				URLProtocolMock.handler(body: #"{"uploadUrl":"https://upload.example.com/up/TOKEN"}"#, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 202, body: "{}"),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem)
			]

			let metadata = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/a=b #%.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)

			#expect(metadata.cloudPath == CloudPath("/a=b #%.txt"))
			let sentRequests = requests.requests
			#expect(sentRequests.map { $0.url?.path(percentEncoded: true) } == ["/v1.0/me/drive/items/root:/a%3Db%20%23%25.txt:", "/v1.0/me/drive/items/root:/a%3Db%20%23%25.txt:/createUploadSession"])
			#expect(try sentRequests.first.map { try URLProtocolMock.queryParameter("$select", of: $0) } == "size,eTag,file,remoteItem")
			#expect(sentRequests.last?.value(forHTTPHeaderField: "If-Match") == #""{F},1""#)
			#expect(sentRequests.last?.httpBody?.isEmpty ?? true)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test(arguments: [
			#"{"size":1,"eTag":"T","file":{}}"#,
			#"{"eTag":"T","file":{}}"#,
			#"{"size":0,"file":{}}"#,
			#"{"size":0,"eTag":"T","folder":{}}"#,
			#"{"size":0,"eTag":"T","file":{},"remoteItem":{"id":"R"}}"#
		])
		func createOnlyUploadOverChunkLengthRefusesOtherOccupant(occupantBody: String) async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.emptyFileItem), URLProtocolMock.handler(body: occupantBody), URLProtocolMock.handler()]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func createOnlyUploadUpToChunkLengthRefusesEmptyFileWithoutLookup() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.emptyFileItem), URLProtocolMock.handler()]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func createOnlyUploadNeedsFreeNameOnceEmptyFileIsGone() async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.emptyFileItem),
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(body: #"{"uploadUrl":"https://upload.example.com/up/TOKEN"}"#, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 202, body: "{}"),
				URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.fileItem)
			]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)

			let request = try #require(requests.requests.first)
			#expect(try (["item": ["@microsoft.graph.conflictBehavior": "fail"]] as NSDictionary) == MicrosoftGraphCloudProviderTests.jsonBody(of: request))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// A lookup that fails says nothing about the item at the name.
		@Test
		func failedLookupOfEmptyFileIsThrown() async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.emptyFileItem)] + Array(repeating: URLProtocolMock.handler(statusCode: 503), count: 5) + [URLProtocolMock.handler()]

			let error = try await #require(throws: (any Error).self) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }

			guard case MicrosoftGraphError.unexpectedHTTPStatusCode(code: 503) = error else {
				Issue.record("Unexpected error: \(error)")
				return
			}
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func createOnlyUploadRefusesEmptyFileThatChanged() async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.emptyFileItem),
				URLProtocolMock.handler(body: #"{"size":0,"eTag":"T","file":{}}"#),
				URLProtocolMock.handler(statusCode: 412, body: MicrosoftGraphCloudProviderTests.notAllowed),
				URLProtocolMock.handler()
			]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		// MARK: - Versions

		/// The tags of a remote item in the user's drive can differ from those of its target.
		@Test
		func listingReportsVersionOnlyOfFilesThatAreNoRemoteItems() async throws {
			let folder = #"{"id":"D","name":"folder","cTag":"C","folder":{}}"#
			let fileWithoutTag = #"{"id":"N","name":"untagged.txt","size":7,"file":{}}"#
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: #"{"value":[\#(MicrosoftGraphCloudProviderTests.versionedFileItem()),\#(MicrosoftGraphCloudProviderTests.versionedRemoteFileItem),\#(folder),\#(fileWithoutTag)]}"#)]

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)

			#expect(itemList.items.map(\.version) == [MicrosoftGraphCloudProviderTests.version(), nil, nil, nil])
		}

		/// A request for a remote item returns its target without `remoteItem`, so only the cached item tells it apart.
		@Test
		func lookupReportsVersionOnlyOfFileThatIsNoRemoteItem() async throws {
			let item = URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem())
			URLProtocolMock.requestHandler = [item, item, URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedRemoteFileItem), item]

			let fileMetadata = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))
			let remoteItemMetadata = try await provider.fetchItemMetadata(at: CloudPath("/shared.txt"))

			#expect(fileMetadata.version == MicrosoftGraphCloudProviderTests.version())
			#expect(remoteItemMetadata.version == nil)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The version comes from the metadata request before the download, so it is never newer than the content.
		@Test
		func downloadReportsVersionOfPrecedingMetadataRequest() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem()),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem(revision: 2)),
				URLProtocolMock.handler(body: "content")
			]

			let metadata = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(metadata.version == MicrosoftGraphCloudProviderTests.version(revision: 2))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Requests for a file in a shared folder all go to the drive that shares it, so its tags are the ones that an upload is checked against.
		@Test
		func downloadReportsVersionOfFileInRemoteFolderButNotOfRemoteItem() async throws {
			let item = URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem())
			let content = URLProtocolMock.handler(body: "content")
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.remoteFolderItem), item, item, content, URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedRemoteFileItem), item, content]

			let fileMetadata = try await provider.downloadFile(from: CloudPath("/shared/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)
			let remoteItemMetadata = try await provider.downloadFile(from: CloudPath("/shared.txt"), to: tmpDirURL.appending(component: "shared.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(fileMetadata.version == MicrosoftGraphCloudProviderTests.version())
			#expect(remoteItemMetadata.version == nil)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Uploads of a Version

		/// A second device can save the file between the caller's lookup and the upload, so the condition is the tag of the caller's version, not the one that the upload's own lookup returned.
		@Test(arguments: ["", "0123", "01234567"])
		func uploadOfOutdatedVersionSendsItsTagAndIsRefused(content: String) async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			let requests = RequestRecorder()
			let item = URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem())
			URLProtocolMock.requestHandler = [
				item, item,
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem(revision: 2)),
				URLProtocolMock.handler(statusCode: 412, body: MicrosoftGraphCloudProviderTests.notAllowed, onRequest: requests.record)
			]
			let version = try #require(await provider.fetchItemMetadata(at: CloudPath("/file.txt")).version)

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: content), to: CloudPath("/file.txt"), mode: .replaceVersion(version), progress: nil, onTaskCreation: nil) }

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/file.txt:/" + (content.isEmpty ? "content" : "createUploadSession")])
			#expect(requests.requests.map { $0.value(forHTTPHeaderField: "If-Match") } == [#""c:{F},1""#])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Graph checks the version when the session is created, so the chunks carry no condition.
		@Test(arguments: ["", "0123", "01234567"], [CloudUploadMode.createOnly, .replace, .replaceVersion(MicrosoftGraphCloudProviderTests.version())])
		func onlyFirstRequestOfVersionIsConditional(content: String, mode: CloudUploadMode) async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			let requests = RequestRecorder()
			let usesSession = content.count > 4 || !content.isEmpty && mode != .createOnly
			let chunkCount = usesSession ? content.count / 4 : 0
			let session = usesSession ? [URLProtocolMock.handler(body: #"{"uploadUrl":"https://upload.example.com/up/TOKEN"}"#, onRequest: requests.record)] : []
			URLProtocolMock.requestHandler = [mode == .createOnly ? URLProtocolMock.handler(statusCode: 404) : URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem())]
				+ session
				+ Array(repeating: URLProtocolMock.handler(statusCode: 202, body: "{}", onRequest: requests.record), count: max(0, chunkCount - 1))
				+ [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem(revision: 2), onRequest: requests.record)]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: content), to: CloudPath("/file.txt"), mode: mode, progress: nil, onTaskCreation: nil)

			let isConditional = mode.expectedVersion != nil
			#expect(requests.requests.map { $0.value(forHTTPHeaderField: "If-Match") } == [isConditional ? #""c:{F},1""# : nil] + Array(repeating: nil, count: chunkCount))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test(arguments: [CloudUploadMode.createOnly, .replace, .replaceVersion(MicrosoftGraphCloudProviderTests.version())])
		func metadataOfUploadHasNoVersion(mode: CloudUploadMode) async throws {
			URLProtocolMock.requestHandler = [
				mode == .createOnly ? URLProtocolMock.handler(statusCode: 404) : URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem()),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem(revision: 2))
			]

			let metadata = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: ""), to: CloudPath("/file.txt"), mode: mode, progress: nil, onTaskCreation: nil)

			#expect(metadata.size == 7)
			#expect(metadata.version == nil)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// After a 5xx, the refused request can have met the result of its own earlier attempt, which is reported as a refusal too. A 404 to a chunk ends the session, which still gets its `DELETE`.
		@Test
		func refusedUploadOfVersionThrowsItemAlreadyExists() async throws {
			let outdated = URLProtocolMock.handler(statusCode: 412, body: MicrosoftGraphCloudProviderTests.notAllowed)
			let gone = URLProtocolMock.handler(statusCode: 404, body: MicrosoftGraphCloudProviderTests.itemNotFound)
			let serverError = URLProtocolMock.handler(statusCode: 503)
			let session = URLProtocolMock.handler(body: #"{"uploadUrl":"https://upload.example.com/up/TOKEN"}"#)
			let acceptedChunk = URLProtocolMock.handler(statusCode: 202, body: "{}")
			let cancellation = URLProtocolMock.handler(statusCode: 204)
			let cases = [
				RefusalCase(name: "gone at content upload", content: "", responses: [gone]),
				RefusalCase(name: "outdated at content upload after server error", content: "", responses: [serverError, outdated]),
				RefusalCase(name: "gone at session creation", content: "01234567", responses: [gone]),
				RefusalCase(name: "outdated at session creation after server error", content: "01234567", responses: [serverError, outdated]),
				RefusalCase(name: "session ended before only chunk", content: "0123", responses: [session, gone, cancellation]),
				RefusalCase(name: "session ended before first chunk", content: "01234567", responses: [session, gone, cancellation]),
				RefusalCase(name: "session ended before final chunk", content: "01234567", responses: [session, acceptedChunk, gone, cancellation]),
				RefusalCase(name: "session ended after server error", content: "0123", responses: [session, serverError, gone, cancellation])
			]
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			for testCase in cases {
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem())] + testCase.responses

				await #expect(throws: CloudProviderError.itemAlreadyExists, "\(testCase.name)") { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: testCase.content), to: CloudPath("/file.txt"), mode: .replaceVersion(MicrosoftGraphCloudProviderTests.version()), progress: nil, onTaskCreation: nil) }
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.name)")
			}
		}

		/// Without a version, a 404 is no refusal, also if the upload replaces an empty file under a condition.
		@Test
		func missingItemDuringUploadWithoutVersionKeepsItsError() async throws {
			let gone = URLProtocolMock.handler(statusCode: 404, body: MicrosoftGraphCloudProviderTests.itemNotFound)
			let file = URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem)
			let emptyFile = [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.emptyFileItem), URLProtocolMock.handler(body: #"{"size":0,"eTag":"T","file":{}}"#)]
			let session = URLProtocolMock.handler(body: #"{"uploadUrl":"https://upload.example.com/up/TOKEN"}"#)
			let cancellation = URLProtocolMock.handler(statusCode: 204)
			let cases = [
				UploadErrorCase(name: "content upload to free name", content: "", mode: .createOnly, responses: [gone, gone], expectedError: CloudProviderError.itemNotFound),
				UploadErrorCase(name: "content upload over file", content: "", mode: .replace, responses: [file, gone], expectedError: CloudProviderError.itemNotFound),
				UploadErrorCase(name: "session creation over file", content: "0123", mode: .replace, responses: [file, gone], expectedError: CloudProviderError.itemNotFound),
				UploadErrorCase(name: "session creation over empty file", content: "01234567", mode: .createOnly, responses: emptyFile + [gone], expectedError: CloudProviderError.itemNotFound),
				UploadErrorCase(name: "chunk over empty file", content: "01234567", mode: .createOnly, responses: emptyFile + [session, gone, cancellation], expectedError: MicrosoftGraphError.unexpectedHTTPStatusCode(code: 404))
			]
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), uploadSessionChunkLength: 4)
			for testCase in cases {
				URLProtocolMock.requestHandler = testCase.responses

				let error = try await #require(throws: (any Error).self, "\(testCase.name)") { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: testCase.content), to: CloudPath("/file.txt"), mode: testCase.mode, progress: nil, onTaskCreation: nil) }
				#expect(String(describing: testCase.expectedError) == String(describing: error), "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.name)")
			}
		}

		@Test
		func uploadOfVersionFromMissingLocalFileThrowsItemNotFound() async {
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.uploadFile(from: tmpDirURL.appending(component: "missing.txt", directoryHint: .notDirectory), to: CloudPath("/file.txt"), mode: .replaceVersion(MicrosoftGraphCloudProviderTests.version()), progress: nil, onTaskCreation: nil) }
		}

		@Test
		func versionOfFileThatRemoteItemReplacedIsRefusedWithoutUpload() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedRemoteFileItem), URLProtocolMock.handler()]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/shared.txt"), mode: .replaceVersion(MicrosoftGraphCloudProviderTests.version()), progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		/// Graph ignores the condition at a free name, so the upload would create the file.
		@Test
		func versionOfMissingFileIsRefusedWithoutUploadAndLookedUpAgain() async throws {
			let item = URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem())
			let otherItem = URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem(id: "G"))
			URLProtocolMock.requestHandler = [item, item, URLProtocolMock.handler(statusCode: 404, body: MicrosoftGraphCloudProviderTests.itemNotFound), otherItem, otherItem]
			let version = try #require(await provider.fetchItemMetadata(at: CloudPath("/file.txt")).version)

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .replaceVersion(version), progress: nil, onTaskCreation: nil) }
			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(metadata.version == MicrosoftGraphCloudProviderTests.version(id: "G"))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Another file takes the path either before the upload, whose lookup then finds it, or during the transfer, which ends the session.
		@Test(arguments: [false, true])
		func lookupAfterRefusalReportsFileThatTookPath(isDuringTransfer: Bool) async throws {
			let item = URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.versionedFileItem())
			let requests = RequestRecorder()
			let otherItem = MicrosoftGraphCloudProviderTests.versionedFileItem(id: "G")
			let upload = if isDuringTransfer {
				[item, URLProtocolMock.handler(body: #"{"uploadUrl":"https://upload.example.com/up/TOKEN"}"#), URLProtocolMock.handler(statusCode: 404, body: MicrosoftGraphCloudProviderTests.itemNotFound), URLProtocolMock.handler(statusCode: 204)]
			} else {
				[URLProtocolMock.handler(body: otherItem), URLProtocolMock.handler(statusCode: 412, body: MicrosoftGraphCloudProviderTests.notAllowed)]
			}
			URLProtocolMock.requestHandler = [item, item] + upload + [
				URLProtocolMock.handler(body: otherItem, onRequest: requests.record),
				URLProtocolMock.handler(body: otherItem, onRequest: requests.record)
			]
			let version = try #require(await provider.fetchItemMetadata(at: CloudPath("/file.txt")).version)

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .replaceVersion(version), progress: nil, onTaskCreation: nil) }
			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(metadata.version == MicrosoftGraphCloudProviderTests.version(id: "G"))
			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/file.txt:", "/v1.0/me/drive/items/G"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Transfer Progress

		@Test
		func downloadReportsBytesOfTask() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)))
			URLProtocolMock.requestHandler = downloadPreparation() + [URLProtocolMock.handler(body: "content", headerFields: ["Content-Length": "7"])]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: progress, onTaskCreation: nil)

			assertTransferProgress(fractions.withLock { $0 })
		}

		@Test
		func uploadReportsBytesOfTask() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)))
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 404), URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.fileItem)]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .createOnly, progress: progress, onTaskCreation: nil)

			assertTransferProgress(fractions.withLock { $0 })
		}

		// MARK: - Download URL

		/// The date comes from the metadata request, because the path lookup's item has none.
		@Test
		func downloadFromDownloadURL() async throws {
			let requests = RequestRecorder()
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: requests.record),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItemWithDownloadURL, onRequest: requests.record),
				URLProtocolMock.handler(body: "content", onRequest: requests.record)
			]

			let metadata = try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil)

			let sentRequests = requests.requests
			try #require(sentRequests.count == 3)
			#expect(sentRequests[0].url?.path == "/v1.0/me/drive/items/root:/file.txt:")
			#expect(try URLProtocolMock.queryParameter("$select", of: sentRequests[0]) == MicrosoftGraphAPI.DriveItem.selectedFields)
			#expect(["https://graph.microsoft.com/v1.0/me/drive/items/F", MicrosoftGraphCloudProviderTests.downloadURL] == sentRequests.dropFirst().map(\.url?.absoluteString))
			#expect(requests.requests.last?.value(forHTTPHeaderField: "Authorization") == nil)
			#expect(try Data("content".utf8) == Data(contentsOf: localURL))
			#expect(Date(timeIntervalSince1970: 1_794_823_200) == metadata.lastModifiedDate)
		}

		@Test
		func downloadWithoutUsableDownloadURLGoesThroughGraph() async throws {
			for metadataBody in [MicrosoftGraphCloudProviderTests.fileItem, MicrosoftGraphCloudProviderTests.fileItemWithDownloadURL.replacingOccurrences(of: "https://", with: "http://"), MicrosoftGraphCloudProviderTests.fileItemWithDownloadURL.replacingOccurrences(of: "https://", with: "https:/")] {
				let provider = try MicrosoftGraphCloudProvider(client: .mocked())
				let requests = RequestRecorder()
				let localURL = tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
				URLProtocolMock.requestHandler = [
					URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem),
					URLProtocolMock.handler(body: metadataBody),
					URLProtocolMock.handler(body: "content", onRequest: requests.record)
				]

				_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil)

				#expect([URL(string: "https://graph.microsoft.com/v1.0/me/drive/items/F/content")] == requests.requests.map(\.url), "\(metadataBody)")
				#expect(requests.requests.first?.httpMethod == "GET", "\(metadataBody)")
				#expect(requests.requests.first?.httpBody?.isEmpty ?? true, "\(metadataBody)")
				#expect(requests.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer TOKEN", "\(metadataBody)")
				#expect(try Data("content".utf8) == Data(contentsOf: localURL), "\(metadataBody)")
			}
		}

		@Test
		func refusedDownloadURLFallsBackToGraph() async throws {
			let requests = RequestRecorder()
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			URLProtocolMock.requestHandler = directDownloadPreparation() + [
				URLProtocolMock.handler(statusCode: 401),
				URLProtocolMock.handler(body: "content", onRequest: requests.record)
			]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil)

			#expect([URL(string: "https://graph.microsoft.com/v1.0/me/drive/items/F/content")] == requests.requests.map(\.url))
			#expect(requests.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer TOKEN")
			#expect(try Data("content".utf8) == Data(contentsOf: localURL))
		}

		@Test
		func deletedFileThrowsItemNotFoundAfterFallback() async {
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			URLProtocolMock.requestHandler = directDownloadPreparation() + [URLProtocolMock.handler(statusCode: 404), URLProtocolMock.handler(statusCode: 404)]

			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		/// A background download that iOS resumed after an interruption ends with a 206, although the file is complete.
		@Test(arguments: [false, true])
		func resumedDownloadSucceeds(afterFallback: Bool) async throws {
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			let refusal = afterFallback ? [URLProtocolMock.handler(statusCode: 401)] : []
			URLProtocolMock.requestHandler = directDownloadPreparation() + refusal + [URLProtocolMock.handler(statusCode: 206, body: "content", headerFields: ["Content-Range": "bytes 3-6/7"])]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil)

			#expect(try Data("content".utf8) == Data(contentsOf: localURL))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func incompleteDownloadFromDownloadURLFailsWithoutFallback() async throws {
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			URLProtocolMock.requestHandler = directDownloadPreparation() + [URLProtocolMock.handler(statusCode: 206, body: "con", headerFields: ["Content-Range": "bytes 0-2/7"]), URLProtocolMock.handler(body: "content")]

			let error = try await #require(throws: (any Error).self) { try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil) }
			guard case MicrosoftGraphError.unexpectedHTTPStatusCode(code: 206) = error else {
				Issue.record("Unexpected error: \(error)")
				return
			}
			#expect(URLProtocolMock.requestHandler.count == 1)
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		@Test
		func downloadURLIsNotLogged() async throws {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			URLProtocolMock.requestHandler = directDownloadPreparation() + [URLProtocolMock.handler(statusCode: 401), URLProtocolMock.handler(body: "content")]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(logCapture.messages.contains { $0.hasPrefix("--> GET https://content.example.com") }, "\(logCapture.joinedMessages)")
			#expect(!logCapture.joinedMessages.contains("SECRET"), "\(logCapture.joinedMessages)")
		}

		@Test
		func downloadFromDownloadURLReportsBytesOfTask() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)))
			URLProtocolMock.requestHandler = directDownloadPreparation() + [URLProtocolMock.handler(body: "content", headerFields: ["Content-Length": "7"])]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: progress, onTaskCreation: nil)

			assertTransferProgress(fractions.withLock { $0 })
		}

		@Test
		func fallbackHandsOverNoTask() async throws {
			let taskHosts = OSAllocatedUnfairLock(initialState: [String?]())
			URLProtocolMock.requestHandler = directDownloadPreparation() + [URLProtocolMock.handler(statusCode: 401), URLProtocolMock.handler(body: "content")]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: { task in
				taskHosts.withLock { $0.append(task.originalRequest?.url?.host()) }
			})

			#expect(taskHosts.withLock { $0 } == ["content.example.com"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func fallbackReportsProgressOfItsTransfer() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractionBeforeFallback = OSAllocatedUnfairLock<Double?>(initialState: nil)
			let fractionsOfFallback = OSAllocatedUnfairLock(initialState: [Double]())
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks(willProcessCompletion: { task in
				if task is URLSessionDownloadTask, task.originalRequest?.url?.path.hasSuffix("/content") == true {
					fractionsOfFallback.withLock { $0.append(progress.fractionCompleted) }
				}
			})))
			URLProtocolMock.requestHandler = directDownloadPreparation() + [
				URLProtocolMock.handler(statusCode: 401, body: "refused", headerFields: ["Content-Length": "7"]),
				URLProtocolMock.handler(body: "content", headerFields: ["Content-Length": "7"], onRequest: { _ in
					fractionBeforeFallback.withLock { $0 = progress.fractionCompleted }
				})
			]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: progress, onTaskCreation: nil)

			let before = try #require(fractionBeforeFallback.withLock { $0 })
			let fallbackFractions = fractionsOfFallback.withLock { $0 }
			#expect(before < 0.9, "The refused transfer completed the download's progress")
			#expect(fallbackFractions.count == 1)
			#expect((fallbackFractions.first ?? 0) > before, "The progress of the fallback's task isn't part of the download's progress")
			#expect((fallbackFractions.first ?? 1) < 1, "The progress completed before the download returned")
		}

		@Test
		func cancellationBeforeFallbackStopsDownload() async {
			let provider = provider
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			let canceller = TaskCanceller<CloudItemMetadata>()
			URLProtocolMock.requestHandler = directDownloadPreparation() + [
				URLProtocolMock.handler(statusCode: 401, onRequest: { _ in
					canceller.cancel()
				}),
				URLProtocolMock.handler(body: "content")
			]

			let download = canceller.start {
				try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil)
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: download) }
			#expect(URLProtocolMock.requestHandler.count == 1)
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		// MARK: - Mutations

		@Test
		func createFolderPostsNameAndFolderFacet() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: 201, body: #"{"id":"S","name":"subFolder","folder":{}}"#, onRequest: requests.record)
			]

			try await provider.createFolder(at: CloudPath("/subFolder"))

			let request = try #require(requests.requests.first)
			#expect(request.httpMethod == "POST")
			#expect(request.url?.path == "/v1.0/me/drive/items/root/children")
			#expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
			#expect(try (["@odata.type": "#microsoft.graph.driveItem", "name": "subFolder", "folder": NSDictionary()] as NSDictionary) == MicrosoftGraphCloudProviderTests.jsonBody(of: request))
		}

		@Test
		func createFolderThrowsItemAlreadyExistsIfNameIsTakenAfterLookup() async {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: 409, body: MicrosoftGraphCloudProviderTests.nameAlreadyExists)
			]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.createFolder(at: CloudPath("/subFolder")) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func deleteSendsDeleteForItem() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]

			try await provider.deleteFile(at: CloudPath("/file.txt"))

			let request = try #require(requests.requests.first)
			#expect(request.httpMethod == "DELETE")
			#expect(request.url?.path == "/v1.0/me/drive/items/F")
			#expect(request.httpBody?.isEmpty ?? true)
		}

		/// The client can't tell whether an earlier attempt of a refused delete was applied, so the cached identifier is dropped, and the next read looks the path up.
		@Test
		func refusedDeleteThrowsAndDropsCachedItem() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem),
				URLProtocolMock.handler(statusCode: 403),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: requests.record),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: requests.record)
			]

			let error = try await #require(throws: (any Error).self) { try await provider.deleteFile(at: CloudPath("/file.txt")) }
			guard case MicrosoftGraphError.unexpectedHTTPStatusCode(code: 403) = error else {
				Issue.record("Unexpected error: \(error)")
				return
			}
			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/file.txt:", "/v1.0/me/drive/items/F"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Graph may have applied a delete whose response was lost, so the next read looks the path up instead of reaching the item by its old identifier.
		@Test
		func deleteWithLostResponseLeavesPathUncached() async {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem),
				{ _ in throw URLError(.networkConnectionLost) },
				URLProtocolMock.handler(statusCode: 404, onRequest: requests.record)
			]

			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.deleteFile(at: CloudPath("/file.txt")) }
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/file.txt")) }

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/file.txt:"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The new parent reference names the target folder's own drive.
		@Test
		func movePatchesNameAndParentsOwnDrive() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = movePreparation(folderItem: MicrosoftGraphCloudProviderTests.folderItemOnOtherDrive, onRequest: requests.record) + [
				URLProtocolMock.handler(body: #"{"id":"F","name":"renamed.txt","file":{},"parentReference":{"driveId":"D2"}}"#, onRequest: requests.record)
			]

			try await provider.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/Folder/renamed.txt"))

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/Folder:", "/v1.0/me/drive/items/root:/file.txt:", "/v1.0/drives/D2/items/P:/renamed.txt:", "/v1.0/me/drive/items/F"])
			let request = try #require(requests.requests.last)
			#expect(request.httpMethod == "PATCH")
			#expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
			#expect(try (["@odata.type": "#microsoft.graph.driveItem", "name": "renamed.txt", "parentReference": ["id": "P", "driveId": "D2"]] as NSDictionary) == MicrosoftGraphCloudProviderTests.jsonBody(of: request))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The provider's drive is never written into the new parent reference.
		@Test
		func moveIntoParentWithoutDriveOmitsDriveID() async throws {
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(), driveIdentifier: "D")
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = movePreparation(folderItem: #"{"id":"P","name":"Folder","folder":{}}"#, onRequest: requests.record) + [
				URLProtocolMock.handler(body: #"{"id":"F","name":"renamed.txt","file":{}}"#, onRequest: requests.record)
			]

			try await provider.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/Folder/renamed.txt"))

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/drives/D/items/root:/Folder:", "/v1.0/drives/D/items/root:/file.txt:", "/v1.0/drives/D/items/P:/renamed.txt:", "/v1.0/drives/D/items/F"])
			let request = try #require(requests.requests.last)
			#expect(try (["@odata.type": "#microsoft.graph.driveItem", "name": "renamed.txt", "parentReference": ["id": "P"]] as NSDictionary) == MicrosoftGraphCloudProviderTests.jsonBody(of: request))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Graph accepted the move, so the source's cached item is gone even though the response can't be decoded.
		@Test
		func moveWithUndecodableResponseInvalidatesSource() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = movePreparation(folderItem: MicrosoftGraphCloudProviderTests.folderItemOnOtherDrive, onRequest: { _ in }) + [
				URLProtocolMock.handler(body: "{"),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: requests.record),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: requests.record)
			]

			await #expect(throws: DecodingError.self) { try await provider.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/Folder/renamed.txt")) }
			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/file.txt:", "/v1.0/me/drive/items/F"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Mutation Guards

		@Test
		func mutationGuardsSendNoRequestBeyondResolution() async throws {
			let cases = try MutationGuardCases.make(localURL: makeLocalFile(in: tmpDirURL), file: URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem), folder: URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.folderItem), missing: URLProtocolMock.handler(statusCode: 404))

			try await MutationGuardCases.expectErrorsConsumingAllResponses(cases) { try MicrosoftGraphCloudProvider(client: .mocked()) }
		}

		@Test
		func unresolvablePathsThrowWithoutRequest() async throws {
			let cases = try MutationGuardCases.makeInvalidPathCases(localURL: makeLocalFile(in: tmpDirURL), downloadURL: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), paths: MutationGuardCases.unresolvablePaths())
			try await MutationGuardCases.expectErrorsConsumingAllResponses(cases) { try MicrosoftGraphCloudProvider(client: .mocked()) }
		}

		/// The target is looked up in its folder, so an item that replaced the cached one is found there without a request by the cached identifier.
		@Test
		func createFolderJudgesTargetByLookupNotCachedItem() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.folderItem),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.folderItem),
				URLProtocolMock.handler(body: #"{"id":"X","name":"folder","folder":{}}"#, onRequest: requests.record)
			]
			_ = try await provider.fetchItemMetadata(at: CloudPath("/folder"))

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.createFolder(at: CloudPath("/folder")) }
			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/folder:"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Missing Target Folder

		/// Graph answers a write into a missing folder with 404, so the write looks up every folder on the path before it fails. A chunk's 404 concerns the upload session, so it leads to no lookup.
		@Test
		func missingItemDuringWriteLooksUpFoldersOnTargetPath() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			let missing = URLProtocolMock.handler(statusCode: 404, body: MicrosoftGraphCloudProviderTests.itemNotFound)
			let file = URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem)
			let folder = URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.folderItem)
			let session = URLProtocolMock.handler(body: #"{"uploadUrl":"https://upload.example.com/up/TOKEN"}"#)
			let itemNotFound = CloudProviderError.itemNotFound
			let cases = [
				MissingFolderCase(name: "small upload", responses: [missing, missing], expectedError: itemNotFound, looksUpFolders: true) { _ = try await $0.uploadFile(from: localURL, to: CloudPath("/a/b/c"), mode: .createOnly, progress: nil, onTaskCreation: nil) },
				MissingFolderCase(name: "session creation", responses: [file, missing], expectedError: itemNotFound, looksUpFolders: true) { _ = try await $0.uploadFile(from: localURL, to: CloudPath("/a/b/c"), mode: .replace, progress: nil, onTaskCreation: nil) },
				MissingFolderCase(name: "folder creation", responses: [missing, missing], expectedError: itemNotFound, looksUpFolders: true) { try await $0.createFolder(at: CloudPath("/a/b/c")) },
				MissingFolderCase(name: "file move", responses: [file, missing, missing], expectedError: itemNotFound, looksUpFolders: true) { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/a/b/c")) },
				MissingFolderCase(name: "folder move", responses: [folder, missing, missing], expectedError: itemNotFound, looksUpFolders: true) { try await $0.moveFolder(from: CloudPath("/folder"), to: CloudPath("/a/b/c")) },
				MissingFolderCase(name: "chunk", responses: [file, session, missing, URLProtocolMock.handler(statusCode: 204)], expectedError: MicrosoftGraphError.unexpectedHTTPStatusCode(code: 404), looksUpFolders: false) { _ = try await $0.uploadFile(from: localURL, to: CloudPath("/a/b/c"), mode: .replace, progress: nil, onTaskCreation: nil) }
			]
			for testCase in cases {
				let provider = try MicrosoftGraphCloudProvider(client: .mocked())
				let requests = RequestRecorder()
				let folderLookups = [URLProtocolMock.handler(body: #"{"id":"A","name":"a","folder":{}}"#, onRequest: requests.record), URLProtocolMock.handler(body: #"{"id":"B","name":"b","folder":{}}"#, onRequest: requests.record)]
				let folderMetadata = URLProtocolMock.handler(body: #"{"id":"B","name":"b","folder":{}}"#, onRequest: requests.record)
				URLProtocolMock.requestHandler = folderLookups + [folderMetadata] + testCase.responses + (testCase.looksUpFolders ? folderLookups : []) + [folderMetadata]
				_ = try await provider.fetchItemMetadata(at: CloudPath("/a/b"))

				let error = try await #require(throws: (any Error).self, "\(testCase.name)") { try await testCase.operation(provider) }
				#expect(URLProtocolMock.requestHandler.count == 1, "\(testCase.name)")
				_ = try await provider.fetchItemMetadata(at: CloudPath("/a/b"))

				#expect(String(describing: testCase.expectedError) == String(describing: error), "\(testCase.name)")
				let lookupPaths = ["/v1.0/me/drive/items/root:/a:", "/v1.0/me/drive/items/A:/b:"]
				let metadataPath = "/v1.0/me/drive/items/B"
				#expect(requests.requests.map(\.url?.path) == lookupPaths + [metadataPath] + (testCase.looksUpFolders ? lookupPaths : []) + [metadataPath], "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.name)")
			}
		}

		/// Another client replaced both folders on the path. The upload's 404 doesn't show which folder is missing, so the upload looks both up before it fails.
		@Test
		func uploadIntoReplacedFoldersSucceedsAtSecondCall() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			let requests = RequestRecorder()
			let missing = URLProtocolMock.handler(statusCode: 404, body: MicrosoftGraphCloudProviderTests.itemNotFound)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: #"{"id":"A","name":"a","folder":{}}"#),
				URLProtocolMock.handler(body: #"{"id":"B","name":"b","folder":{}}"#),
				missing,
				missing,
				URLProtocolMock.handler(body: #"{"id":"A2","name":"a","folder":{}}"#, onRequest: requests.record),
				URLProtocolMock.handler(body: #"{"id":"B2","name":"b","folder":{}}"#, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 404, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 201, body: #"{"id":"C","name":"c","size":7,"file":{}}"#, onRequest: requests.record)
			]

			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.uploadFile(from: localURL, to: CloudPath("/a/b/c"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.count == 2)
			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/a/b/c"), mode: .createOnly, progress: nil, onTaskCreation: nil)

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/a:", "/v1.0/me/drive/items/A2:/b:", "/v1.0/me/drive/items/B2:/c:", "/v1.0/me/drive/items/B2:/c:/content"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The lookup of an uncached folder on the path fails in a cached folder that another client replaced, before the write sends its request.
		@Test
		func missingFolderAtLookupOfTargetParentIsLookedUpBeforeCallFails() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			let missing = URLProtocolMock.handler(statusCode: 404, body: MicrosoftGraphCloudProviderTests.itemNotFound)
			let file = #"{"id":"C","name":"c","size":7,"file":{}}"#
			let folder = #"{"id":"C","name":"c","folder":{}}"#
			let sourceFile = #"{"id":"C","name":"x","file":{}}"#
			let sourceFolder = #"{"id":"C","name":"x","folder":{}}"#
			let cases = [
				MissingParentCase(name: "upload", responses: [(404, ""), (201, file)], addressedItems: ["B2:/c:", "B2:/c:/content"]) { _ = try await $0.uploadFile(from: localURL, to: CloudPath("/a/b/c"), mode: .createOnly, progress: nil, onTaskCreation: nil) },
				MissingParentCase(name: "folder creation", responses: [(404, ""), (201, folder)], addressedItems: ["B2:/c:", "B2/children"]) { try await $0.createFolder(at: CloudPath("/a/b/c")) },
				MissingParentCase(name: "file move", responses: [(200, sourceFile), (404, ""), (200, file)], addressedItems: ["root:/x:", "B2:/c:", "C"]) { try await $0.moveFile(from: CloudPath("/x"), to: CloudPath("/a/b/c")) },
				MissingParentCase(name: "folder move", responses: [(200, sourceFolder), (404, ""), (200, folder)], addressedItems: ["root:/x:", "B2:/c:", "C"]) { try await $0.moveFolder(from: CloudPath("/x"), to: CloudPath("/a/b/c")) }
			]
			for testCase in cases {
				let provider = try MicrosoftGraphCloudProvider(client: .mocked())
				let requests = RequestRecorder()
				URLProtocolMock.requestHandler = [
					URLProtocolMock.handler(body: #"{"id":"A","name":"a","folder":{}}"#),
					URLProtocolMock.handler(body: #"{"id":"A","name":"a","folder":{}}"#),
					missing,
					URLProtocolMock.handler(body: #"{"id":"A2","name":"a","folder":{}}"#, onRequest: requests.record),
					URLProtocolMock.handler(body: #"{"id":"B2","name":"b","folder":{}}"#, onRequest: requests.record)
				] + testCase.responses.map { URLProtocolMock.handler(statusCode: $0.statusCode, body: $0.body, onRequest: requests.record) }
				_ = try await provider.fetchItemMetadata(at: CloudPath("/a"))

				await #expect(throws: CloudProviderError.parentFolderDoesNotExist, "\(testCase.name)") { try await testCase.operation(provider) }
				#expect(URLProtocolMock.requestHandler.count == testCase.responses.count, "\(testCase.name)")
				try await testCase.operation(provider)

				#expect(requests.requests.map(\.url?.path) == (["root:/a:", "A2:/b:"] + testCase.addressedItems).map { "/v1.0/me/drive/items/\($0)" }, "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.name)")
			}
		}

		/// Another client replaced the folder, so the source isn't found in the cached one. The next call finds it in the new one.
		@Test
		func renameWithinReplacedFolderSucceedsAtSecondCall() async throws {
			let requests = RequestRecorder()
			let missing = URLProtocolMock.handler(statusCode: 404, body: MicrosoftGraphCloudProviderTests.itemNotFound)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: #"{"id":"A","name":"a","folder":{}}"#),
				URLProtocolMock.handler(body: #"{"id":"A","name":"a","folder":{}}"#),
				missing,
				URLProtocolMock.handler(body: #"{"id":"A2","name":"a","folder":{}}"#, onRequest: requests.record),
				URLProtocolMock.handler(body: #"{"id":"B","name":"b","file":{}}"#, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 404, onRequest: requests.record),
				URLProtocolMock.handler(body: #"{"id":"B","name":"c","file":{}}"#, onRequest: requests.record)
			]
			_ = try await provider.fetchItemMetadata(at: CloudPath("/a"))

			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.moveFile(from: CloudPath("/a/b"), to: CloudPath("/a/c")) }
			try await provider.moveFile(from: CloudPath("/a/b"), to: CloudPath("/a/c"))

			#expect(MicrosoftGraphCloudProviderTests.addressedItems(of: requests) == ["root:/a:", "A2:/b:", "A2:/c:", "B"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Cancellation

		/// A mutation's request is its commit point, so it runs with its retries also if the task is cancelled during the first attempt.
		@Test
		func cancelledMutationsStillFinishTheirRequests() async throws {
			let file = URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem)
			let folder = URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.folderItem)
			let notFound = URLProtocolMock.handler(statusCode: 404)
			let cases = [
				MicrosoftGraphMutationCase(name: "create folder", preparation: [notFound], success: URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.folderItem)) { try await $0.createFolder(at: CloudPath("/folder")) },
				MicrosoftGraphMutationCase(name: "delete file", preparation: [file], success: URLProtocolMock.handler(statusCode: 204)) { try await $0.deleteFile(at: CloudPath("/file.txt")) },
				MicrosoftGraphMutationCase(name: "delete folder", preparation: [folder], success: URLProtocolMock.handler(statusCode: 204)) { try await $0.deleteFolder(at: CloudPath("/folder")) },
				MicrosoftGraphMutationCase(name: "move file", preparation: [file, notFound], success: URLProtocolMock.handler(body: #"{"id":"F","name":"renamed.txt","file":{}}"#)) { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt")) },
				MicrosoftGraphMutationCase(name: "move folder", preparation: [folder, notFound], success: URLProtocolMock.handler(body: #"{"id":"D","name":"renamed","folder":{}}"#)) { try await $0.moveFolder(from: CloudPath("/folder"), to: CloudPath("/renamed")) }
			]
			for mutationCase in cases {
				let provider = try MicrosoftGraphCloudProvider(client: .mocked())
				let canceller = TaskCanceller<Void>()
				URLProtocolMock.requestHandler = mutationCase.preparation + [
					URLProtocolMock.handler(statusCode: 503, onRequest: { _ in
						canceller.cancel()
					}),
					mutationCase.success
				]

				let task = canceller.start {
					try await mutationCase.operation(provider)
				}

				try await cancellingValue(of: task)
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(mutationCase.name)")
			}
		}

		/// A cancellation that arrives with the last lookup's response stops the mutation before its request.
		@Test
		func cancellationDuringLastLookupStopsMutationBeforeRequest() async throws {
			let cases = [
				MicrosoftGraphLookupCase(name: "createFolder", lookupPath: "/v1.0/me/drive/items/root:/subFolder:", response: URLProtocolMock.handler(statusCode: 404)) { try await $0.createFolder(at: CloudPath("/subFolder")) },
				MicrosoftGraphLookupCase(name: "deleteFile", lookupPath: "/v1.0/me/drive/items/root:/file.txt:", response: URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem)) { try await $0.deleteFile(at: CloudPath("/file.txt")) }
			]
			for testCase in cases {
				let provider = try MicrosoftGraphCloudProvider(client: .mocked())
				let canceller = TaskCanceller<Void>()
				let requests = RequestRecorder()
				URLProtocolMock.requestHandler = [
					{ request in
						requests.record(request)
						canceller.cancel()
						return try testCase.response(request)
					},
					URLProtocolMock.handler(statusCode: 201, body: MicrosoftGraphCloudProviderTests.folderItem)
				]

				let task = canceller.start {
					try await testCase.operation(provider)
				}

				await #expect(throws: CancellationError.self, "\(testCase.name)") { try await cancellingValue(of: task) }
				#expect(requests.requests.map { [$0.httpMethod, $0.url?.path] } == [["GET", testCase.lookupPath]], "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.count == 1, "\(testCase.name)")
			}
		}

		// MARK: - Late Responses

		/// The listing's response names the file at the path that a rename freed and a new folder took, so it must not cache the file there, or deleting the folder would delete the renamed file.
		@Test(arguments: [nil, "https://graph.microsoft.com/v1.0/me/drive/items/root/children?$skiptoken=NEXT"] as [String?])
		func lateListingKeepsChildOutOfPathThatChanged(pageToken: String?) async throws {
			let tokenSource = HookedTokenSource()
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			let listing = #"{"value":[\#(MicrosoftGraphCloudProviderTests.fileItem)]}"#
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: listing),
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(body: #"{"id":"F","name":"renamed.txt","file":{}}"#),
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: 201, body: #"{"id":"N","name":"file.txt","folder":{}}"#),
				URLProtocolMock.handler(body: listing),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			tokenSource.setHook(atCall: 2) {
				try await provider.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt"))
				try await provider.createFolder(at: CloudPath("/file.txt"))
			}

			let itemList = try await provider.fetchItemList(forFolderAt: .root, withPageToken: pageToken)
			try await provider.deleteFolder(at: CloudPath("/file.txt"))

			#expect(itemList.items.map(\.name) == ["file.txt"])
			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/N"])
		}

		/// The listed folder moved and a new folder took its path. No record names the child's path, so only the parent check keeps the moved folder's child out of the new folder.
		@Test
		func lateListingOfMovedFolderKeepsChildOut() async throws {
			let tokenSource = HookedTokenSource()
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: #"{"id":"D","name":"folder","folder":{}}"#),
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(body: #"{"id":"D","name":"moved","folder":{}}"#),
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: 201, body: #"{"id":"N","name":"folder","folder":{}}"#),
				URLProtocolMock.handler(body: #"{"value":[{"id":"C","name":"x","file":{}}]}"#),
				URLProtocolMock.handler(statusCode: 404, onRequest: requests.record)
			]
			tokenSource.setHook(atCall: 2) {
				try await provider.moveFolder(from: CloudPath("/folder"), to: CloudPath("/moved"))
				try await provider.createFolder(at: CloudPath("/folder"))
			}

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.deleteFile(at: CloudPath("/folder/x")) }

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/N:/x:"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The listing's mark precedes the lookup of its folder, so a change during that lookup refuses the listing's rows.
		@Test
		func listingWhoseFolderLookupSeesChangeKeepsChildOut() async throws {
			let tokenSource = HookedTokenSource()
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.folderItem),
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(statusCode: 201, body: #"{"id":"N","name":"new","folder":{}}"#),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.folderItem),
				URLProtocolMock.handler(body: #"{"value":[{"id":"X","name":"new","folder":{}}]}"#),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]
			tokenSource.setHook(atCall: 1) {
				try await provider.createFolder(at: CloudPath("/folder/new"))
			}

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil)
			try await provider.deleteFolder(at: CloudPath("/folder/new"))

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/N"])
		}

		@Test(arguments: LateMutationKind.allCases)
		func lateMutationResponseLeavesMovedAwayTargetUncached(kind: LateMutationKind) async throws {
			let tokenSource = HookedTokenSource()
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(tokenSource: tokenSource))
			let testCase = try lateMutationCase(kind)
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = testCase.responses + [URLProtocolMock.handler(statusCode: 404, onRequest: requests.record)]
			tokenSource.setHook(atCall: testCase.preparation.count + 1) {
				try await testCase.rename(on: provider)
			}

			try await testCase.perform(on: provider)

			await testCase.expectTargetIsLookedUp(on: provider, requests: requests, lookupPath: "/v1.0/me/drive/items/root:/new:")
		}

		/// The item was deleted while its metadata was on the way, so the late response must not bring its row back.
		@Test(arguments: [false, true])
		func lateMetadataLeavesInvalidatedRowAlone(isDownload: Bool) async throws {
			let tokenSource = HookedTokenSource()
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(tokenSource: tokenSource))
			let localURL = tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory)
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: #"{"value":[\#(MicrosoftGraphCloudProviderTests.fileItem)]}"#),
				URLProtocolMock.handler(statusCode: 204),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem)
			] + (isDownload ? [URLProtocolMock.handler(body: "content")] : []) + [URLProtocolMock.handler(statusCode: 404, onRequest: requests.record)]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			tokenSource.setHook(atCall: 2) {
				try await provider.deleteFile(at: CloudPath("/file.txt"))
			}

			if isDownload {
				_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil)
			} else {
				_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))
			}
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/file.txt")) }

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/file.txt:"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func metadataReadOfColdPathWarmsCache() async throws {
			URLProtocolMock.requestHandler = downloadPreparation() + [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem)]

			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))
			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Graph accepted the move, so the item's rows go although the response can't be decoded, and a listing that began before the move can't cache the item that the target held.
		@Test
		func moveWithUndecodableResponseEvictsItemAndRefusesOlderListing() async throws {
			let tokenSource = HookedTokenSource()
			let provider = try MicrosoftGraphCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: #"{"value":[{"id":"A","name":"a","file":{}},{"id":"A","name":"alias","file":{}}]}"#),
				URLProtocolMock.handler(statusCode: 404),
				URLProtocolMock.handler(body: "{"),
				URLProtocolMock.handler(body: #"{"value":[{"id":"D","name":"b","file":{}}]}"#),
				URLProtocolMock.handler(statusCode: 404, onRequest: requests.record),
				URLProtocolMock.handler(body: #"{"id":"A","name":"b","file":{}}"#),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			tokenSource.setHook(atCall: 2) {
				await #expect(throws: DecodingError.self) { try await provider.moveFile(from: CloudPath("/a"), to: CloudPath("/b")) }
			}

			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/alias")) }
			try await provider.deleteFile(at: CloudPath("/b"))

			#expect(requests.requests.map(\.url?.path) == ["/v1.0/me/drive/items/root:/alias:", "/v1.0/me/drive/items/A"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Helpers

		private func makeDownloadURL() -> URL {
			return tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
		}

		private func read(_ path: String, from provider: MicrosoftGraphCloudProvider, isDownload: Bool, to localURL: URL) async throws -> CloudItemMetadata {
			if isDownload {
				return try await provider.downloadFile(from: CloudPath(path), to: localURL, progress: nil, onTaskCreation: nil)
			} else {
				return try await provider.fetchItemMetadata(at: CloudPath(path))
			}
		}

		/// The part of each request's path that follows `/items/`, whatever drive it names.
		private static func addressedItems(of requests: RequestRecorder) -> [String?] {
			return requests.requests.map { $0.url?.path.components(separatedBy: "/items/").last }
		}

		private func lateMutationCase(_ kind: LateMutationKind) throws -> LateMutationCase {
			let entry: (String) -> String = { name in
				kind == .createFolder ? #"{"id":"L","name":"\#(name)","folder":{}}"# : #"{"id":"L","name":"\#(name)","file":{}}"#
			}
			let notFound = URLProtocolMock.handler(statusCode: 404)
			let mutationResponses: [LateMutationCase.Response] = switch kind {
			case .upload, .createFolder: [URLProtocolMock.handler(statusCode: 201, body: entry("new"))]
			case .move: [URLProtocolMock.handler(body: entry("new"))]
			}
			return try LateMutationCase(kind: kind, localURL: makeLocalFile(in: tmpDirURL), preparation: kind == .move ? [URLProtocolMock.handler(body: entry("src")), notFound] : [notFound], renameResponses: [URLProtocolMock.handler(body: entry("new")), notFound, URLProtocolMock.handler(body: entry("moved"))], mutationResponses: mutationResponses)
		}

		/// The responses of the path lookup and the metadata request of `/file.txt`, before its download.
		private func downloadPreparation() -> [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)] {
			return [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem), URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem)]
		}

		/// The responses of the path lookup and the metadata request of `/file.txt` before its download, the latter carrying a download URL.
		private func directDownloadPreparation() -> [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)] {
			return [URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem), URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItemWithDownloadURL)]
		}

		/// The responses of the lookup of `/file.txt` and of the upload session request, before the upload's first chunk.
		private func uploadPreparation(replacingFile: Bool = false) -> [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)] {
			return [replacingFile ? URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem) : URLProtocolMock.handler(statusCode: 404), URLProtocolMock.handler(body: #"{"uploadUrl":"https://upload.example.com/up/TOKEN"}"#)]
		}

		/// The responses to the chunks of an upload of two chunks up to its interruption.
		private func chunkResponses(of interruption: UploadInterruption, localURL: URL, canceller: TaskCanceller<CloudItemMetadata>) -> [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)] {
			switch interruption {
			case .refusedChunk:
				return [URLProtocolMock.handler(statusCode: 202, body: "{}"), URLProtocolMock.handler(statusCode: 403)]
			case .lostConnection:
				return [URLProtocolMock.handler(statusCode: 202, body: "{}"), { _ in throw URLError(.networkConnectionLost) }]
			case .sizeChange:
				return [URLProtocolMock.handler(statusCode: 202, body: "{}", onRequest: { _ in
					try? appendToLocalFile(at: localURL, content: "A")
				})]
			case .cancellation:
				return [URLProtocolMock.handler(statusCode: 202, body: "{}", onRequest: { _ in
					canceller.cancel()
				})]
			case .unreadableFinalResponse:
				return [URLProtocolMock.handler(statusCode: 202, body: "{}"), URLProtocolMock.handler(statusCode: 201, body: "{")]
			}
		}

		/// The responses of the lookups before a move of `/file.txt` to `/Folder/renamed.txt` with an empty cache: of the folder, of the source, and of the target, which isn't found.
		private func movePreparation(folderItem: String, onRequest: @escaping @Sendable (URLRequest) -> Void) -> [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)] {
			return [
				URLProtocolMock.handler(body: folderItem, onRequest: onRequest),
				URLProtocolMock.handler(body: MicrosoftGraphCloudProviderTests.fileItem, onRequest: onRequest),
				URLProtocolMock.handler(statusCode: 404, onRequest: onRequest)
			]
		}

		/// The item of `/file.txt` with the `cTag` of `version(id:revision:)`.
		private static func versionedFileItem(id: String = "F", revision: Int = 1) -> String {
			return #"{"id":"\#(id)","name":"file.txt","size":7,"cTag":"\"c:{\#(id)},\#(revision)\"","file":{}}"#
		}

		private static func version(id: String = "F", revision: Int = 1) -> CloudItemVersion {
			return CloudItemVersion(#""c:{\#(id)},\#(revision)""#)
		}

		private static func jsonBody(of request: URLRequest) throws -> NSDictionary? {
			return try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? NSDictionary
		}
	}
}

/// How an upload of two chunks through a session breaks off.
enum UploadInterruption: CaseIterable, Sendable {
	case refusedChunk
	case lostConnection
	case sizeChange
	case cancellation
	case unreadableFinalResponse

	func matches(_ error: Error) -> Bool {
		switch (self, error) {
		case (.refusedChunk, MicrosoftGraphError.unexpectedHTTPStatusCode(code: 403)), (.lostConnection, CloudProviderError.noInternetConnection), (.sizeChange, CloudProviderError.uploadSourceSizeMismatch), (.cancellation, is CancellationError), (.unreadableFinalResponse, is DecodingError):
			return true
		default:
			return false
		}
	}
}

/// The place of an item that a test reads.
private struct ReadLocation {
	let path: String
	/// The responses to the lookups of the folders on the path.
	let folders: [String]
	/// The items that the lookups of the folders and of the item address.
	let lookups: [String]
}

/// A read of an item whose folders and row aren't cached yet.
private struct ReadCase {
	let name: String
	let location: ReadLocation
	/// The response to the lookup of the item.
	var item = #"{"id":"F","name":"file.txt","file":{}}"#
	/// The identifier that the lookup of the item returns.
	var identifier = "F"
	/// The response to the request for the item's metadata.
	let answer: String
}

private struct RefusalCase {
	let name: String
	let content: String
	/// The responses to the requests after the lookup, of which the last one before a session's `DELETE` refuses the upload.
	let responses: [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)]
}

private struct UploadErrorCase {
	let name: String
	let content: String
	let mode: CloudUploadMode
	let responses: [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)]
	let expectedError: Error
}

private struct MissingParentCase {
	let name: String
	/// The responses to the second call's requests, whose target folders are cached.
	let responses: [(statusCode: Int, body: String)]
	/// The items that these requests address.
	let addressedItems: [String]
	let operation: @Sendable (MicrosoftGraphCloudProvider) async throws -> Void
}

private struct MissingFolderCase {
	let name: String
	/// The responses to the write's requests, with the folders on the target's path cached.
	let responses: [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)]
	let expectedError: Error
	let looksUpFolders: Bool
	let operation: @Sendable (MicrosoftGraphCloudProvider) async throws -> Void
}

private struct MicrosoftGraphLookupCase {
	let name: String
	/// The path of the lookup that precedes the mutation's request.
	let lookupPath: String
	let response: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)
	let operation: @Sendable (MicrosoftGraphCloudProvider) async throws -> Void
}

private struct MicrosoftGraphMutationCase {
	let name: String
	/// The responses to the requests before the mutation's request.
	let preparation: [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)]
	/// The response to the retry of the mutation's request.
	let success: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)
	let operation: @Sendable (MicrosoftGraphCloudProvider) async throws -> Void
}
