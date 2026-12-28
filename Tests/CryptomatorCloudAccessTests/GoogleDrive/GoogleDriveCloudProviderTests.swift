//
//  GoogleDriveCloudProviderTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Philipp Schmid on 11.05.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class GoogleDriveCloudProviderTests {
		private static let rootWithFile = GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "F", name: "file.txt")])
		private static let rootWithFolder = GoogleDriveMockResponse.files([GoogleDriveMockResponse.folder(id: "D", name: "folder")])
		private static let emptyFolder = GoogleDriveMockResponse.files([])
		private static let fileShortcut = GoogleDriveMockResponse.shortcut(id: "S", name: "link.txt", targetID: "T", targetMimeType: "text/plain")
		private static let rootWithFolderShortcut = GoogleDriveMockResponse.files([GoogleDriveMockResponse.shortcut(id: "S", name: "link", targetID: "T", targetMimeType: GoogleDriveJSON.folderMimeType)])
		private static let inRoot = ReadLocation(path: "/file.txt", folders: [], lookups: [GoogleDriveClient.query(inFolder: "root", named: "file.txt")])
		private static let inFolder = ReadLocation(path: "/folder/file.txt", folders: [rootWithFolder], lookups: [GoogleDriveClient.query(inFolder: "root", named: "folder"), GoogleDriveClient.query(inFolder: "D", named: "file.txt")])
		private static let inFolderShortcut = ReadLocation(path: "/link/file.txt", folders: [rootWithFolderShortcut], lookups: [GoogleDriveClient.query(inFolder: "root", named: "link"), GoogleDriveClient.query(inFolder: "T", named: "file.txt")])
		private static let gone = URLProtocolMock.handler(statusCode: 404, body: GoogleDriveMockResponse.error(status: 404, reason: "notFound"))
		private static let outdated = URLProtocolMock.handler(statusCode: 412, body: GoogleDriveMockResponse.error(status: 412, reason: "conditionNotMet"))

		private let provider: GoogleDriveCloudProvider
		private let tmpDirURL: URL

		init() throws {
			URLProtocolMock.requestHandler = []
			self.provider = try GoogleDriveCloudProvider(client: .mocked())
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		@Test
		func throwsCancellationErrorInCancelledTask() async {
			await assertThrowsCancellationErrorInCancelledTask(provider)
		}

		// MARK: - Errors

		@Test
		func testConvertStandardError() {
			let wrappedCancellationError = NSError(domain: "Test", code: 0, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)])
			#expect(GoogleDriveCloudProvider.convertStandardError(wrappedCancellationError) is CancellationError)
			let cases: [(GoogleDriveError, CloudProviderError)] = [
				(.apiError(statusCode: 401, reason: nil, message: nil), .unauthorized),
				(.apiError(statusCode: 403, reason: "insufficientPermissions", message: nil), .unauthorized),
				(.apiError(statusCode: 403, reason: "storageQuotaExceeded", message: nil), .quotaInsufficient),
				(.apiError(statusCode: 404, reason: "notFound", message: nil), .itemNotFound),
				(.apiError(statusCode: 507, reason: nil, message: nil), .quotaInsufficient)
			]
			for (error, expectedError) in cases {
				#expect(expectedError == (GoogleDriveCloudProvider.convertStandardError(error) as? CloudProviderError), "\(error)")
			}
		}

		/// The client retried a rate limit until no attempt was left, which is no login failure.
		@Test
		func exceededRateLimitIsNotUnauthorized() {
			for reason in ["userRateLimitExceeded", "rateLimitExceeded"] {
				let error = GoogleDriveError.apiError(statusCode: 403, reason: reason, message: nil)

				#expect(error == (GoogleDriveCloudProvider.convertStandardError(error) as? GoogleDriveError), "\(reason)")
			}
		}

		/// A 403 about an item, an action, a policy or a limit, or one without a reason, isn't fixed by signing in again.
		@Test
		func forbiddenWithoutMissingScopeIsNotUnauthorized() {
			for reason in ["insufficientFilePermissions", "appNotAuthorizedToFile", "teamDriveMembershipRequired", "domainPolicy", "dailyLimitExceeded", nil] {
				let error = GoogleDriveError.apiError(statusCode: 403, reason: reason, message: nil)

				#expect(error == (GoogleDriveCloudProvider.convertStandardError(error) as? GoogleDriveError), "\(reason ?? "nil")")
			}
		}

		@Test
		func fullDriveThrowsQuotaInsufficient() async {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(statusCode: 403, body: GoogleDriveMockResponse.error(status: 403, reason: "storageQuotaExceeded"))
			]

			await #expect(throws: CloudProviderError.quotaInsufficient) { try await provider.createFolder(at: CloudPath("/folder")) }
		}

		/// A folder shared view-only refuses the upload, which signing in again wouldn't fix.
		@Test
		func uploadWithoutFilePermissionThrowsRawError() async {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(statusCode: 403, body: GoogleDriveMockResponse.error(status: 403, reason: "insufficientFilePermissions"))
			]

			await #expect(throws: GoogleDriveError.apiError(statusCode: 403, reason: "insufficientFilePermissions", message: "Error")) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "file content"), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Listings

		@Test
		func listingSkipsShortcutWhoseTargetIsGoneOrPrivate() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([
					GoogleDriveMockResponse.file(id: "F", name: "file.txt"),
					GoogleDriveMockResponse.shortcut(id: "S1", name: "broken", targetID: "T1", targetMimeType: "text/plain"),
					GoogleDriveMockResponse.shortcut(id: "S2", name: "private", targetID: "T2", targetMimeType: "text/plain"),
					GoogleDriveMockResponse.shortcut(id: "S3", name: "forbidden", targetID: "T3", targetMimeType: "text/plain"),
					GoogleDriveMockResponse.shortcut(id: "S4", name: "link", targetID: "T4", targetMimeType: "application/vnd.google-apps.folder"),
					GoogleDriveMockResponse.shortcut(id: "S5", name: "link.txt", targetID: "T5", targetMimeType: "text/plain")
				])),
				URLProtocolMock.handler(statusCode: 404, body: GoogleDriveMockResponse.error(status: 404, reason: "notFound")),
				URLProtocolMock.handler(statusCode: 403, body: GoogleDriveMockResponse.error(status: 403, reason: "insufficientFilePermissions")),
				URLProtocolMock.handler(statusCode: 403),
				URLProtocolMock.handler(body: #"{"mimeType":"application/vnd.google-apps.folder","modifiedTime":"\#(GoogleDriveMockResponse.modifiedTime)"}"#),
				URLProtocolMock.handler(body: #"{"mimeType":"text/plain","modifiedTime":"\#(GoogleDriveMockResponse.modifiedTime)","size":"9"}"#)
			]

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)

			#expect([
				CloudItemMetadata(name: "file.txt", cloudPath: CloudPath("/file.txt"), itemType: .file, lastModifiedDate: GoogleDriveDate.date(fromRFC3339: GoogleDriveMockResponse.modifiedTime), size: 7),
				CloudItemMetadata(name: "link", cloudPath: CloudPath("/link"), itemType: .folder, lastModifiedDate: GoogleDriveDate.date(fromRFC3339: GoogleDriveMockResponse.modifiedTime), size: nil),
				CloudItemMetadata(name: "link.txt", cloudPath: CloudPath("/link.txt"), itemType: .file, lastModifiedDate: GoogleDriveDate.date(fromRFC3339: GoogleDriveMockResponse.modifiedTime), size: 9)
			] == itemList.items)
			#expect(itemList.items.map(\.isAlias) == [false, true, true])
		}

		/// A shortcut without its target's type can't be resolved, so it lists as itself.
		@Test
		func listingMarksShortcutWithoutTargetTypeAsAlias() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.shortcut(id: "S", name: "link", targetID: "T", targetMimeType: nil)]))
			]

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)

			#expect(itemList.items.map(\.itemType) == [.symlink])
			#expect(itemList.items.map(\.isAlias) == [true])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func downloadThroughShortcutIsMarkedAsAlias() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([
					GoogleDriveMockResponse.file(id: "F", name: "file.txt"),
					GoogleDriveMockResponse.shortcut(id: "S", name: "link.txt", targetID: "T", targetMimeType: "text/plain")
				])),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "T", name: "target.txt")),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "T", name: "target.txt")),
				URLProtocolMock.handler(body: "content"),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt")),
				URLProtocolMock.handler(body: "content")
			]

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			let shortcutMetadata = try await provider.downloadFile(from: CloudPath("/link.txt"), to: tmpDirURL.appending(component: "link.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)
			let fileMetadata = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(shortcutMetadata.isAlias)
			#expect(!fileMetadata.isAlias)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Only the folder that holds the item counts, so that a vault reached through a shortcut stays usable.
		@Test
		func downloadBelowFolderShortcutIsMarkedAsAlias() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.shortcut(id: "S", name: "link", targetID: "T", targetMimeType: GoogleDriveJSON.folderMimeType)])),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "T", name: "target")),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "F", name: "file.txt"), GoogleDriveMockResponse.folder(id: "G", name: "sub")])),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "H", name: "file.txt")])),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt")),
				URLProtocolMock.handler(body: "content"),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "H", name: "file.txt")),
				URLProtocolMock.handler(body: "content")
			]

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/link"), withPageToken: nil)
			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/link/sub"), withPageToken: nil)
			let childMetadata = try await provider.downloadFile(from: CloudPath("/link/file.txt"), to: tmpDirURL.appending(component: "child.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)
			let grandchildMetadata = try await provider.downloadFile(from: CloudPath("/link/sub/file.txt"), to: tmpDirURL.appending(component: "grandchild.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(childMetadata.isAlias)
			#expect(!grandchildMetadata.isAlias)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func rootDownloadThrowsItemTypeMismatchWithoutRequest() async {
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.downloadFile(from: .root, to: tmpDirURL.appending(component: "root", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil) }
		}

		/// The listing fails if a shortcut's target request fails on the connection, through every retry, or as a login or quota failure, because the listing would otherwise look complete without the shortcut.
		@Test
		func listingFailsIfShortcutTargetRequestFails() async throws {
			let cases = [
				ShortcutTargetFailureCase(name: "connection", response: { _ in throw URLError(.networkConnectionLost) }, attemptCount: 5, expectedError: CloudProviderError.noInternetConnection),
				ShortcutTargetFailureCase(name: "rate limit", response: URLProtocolMock.handler(statusCode: 403, body: GoogleDriveMockResponse.error(status: 403, reason: "rateLimitExceeded")), attemptCount: 5, expectedError: GoogleDriveError.apiError(statusCode: 403, reason: "rateLimitExceeded", message: "Error")),
				ShortcutTargetFailureCase(name: "missing scope", response: URLProtocolMock.handler(statusCode: 403, body: GoogleDriveMockResponse.error(status: 403, reason: "insufficientPermissions")), attemptCount: 1, expectedError: CloudProviderError.unauthorized),
				ShortcutTargetFailureCase(name: "full drive", response: URLProtocolMock.handler(statusCode: 403, body: GoogleDriveMockResponse.error(status: 403, reason: "storageQuotaExceeded")), attemptCount: 1, expectedError: CloudProviderError.quotaInsufficient)
			]
			for testCase in cases {
				URLProtocolMock.requestHandler = [
					URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.shortcut(id: "S1", name: "link", targetID: "T1", targetMimeType: "text/plain")]))
				] + Array(repeating: testCase.response, count: testCase.attemptCount)

				let error = try await #require(throws: (any Error).self, "\(testCase.name)") { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }
				#expect(String(describing: testCase.expectedError) == String(describing: error), "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.name)")
			}
		}

		/// Drive accepts names that a cloud path can't hold. Such an item is neither listed nor cached, so that it shadows no path and doesn't replace the cached root.
		@Test
		func listingSkipsNamesThatAreNoSinglePathComponent() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([
					GoogleDriveMockResponse.file(id: "X1", name: "a/b"),
					GoogleDriveMockResponse.folder(id: "X2", name: ".."),
					GoogleDriveMockResponse.folder(id: "X3", name: "."),
					GoogleDriveMockResponse.folder(id: "X4", name: ""),
					GoogleDriveMockResponse.file(id: "F", name: "ok")
				])),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: requests.record)
			]

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/a/b")) }

			#expect([CloudPath("/ok")] == itemList.items.map(\.cloudPath))
			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("q", of: $0) } == ["'root' in parents and name contains 'a' and trashed = false"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func listingOfItemWithoutNameThrowsMissingItemName() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: GoogleDriveMockResponse.files([#"{"id":"F","mimeType":"text/plain"}"#]))]

			await #expect(throws: GoogleDriveError.missingItemName) { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }
		}

		/// A 400 on the first page is a bad request, which a restart of the listing wouldn't heal.
		@Test
		func badRequestIsPageTokenInvalidOnlyWithPageToken() async {
			let badRequest = URLProtocolMock.handler(statusCode: 400, body: GoogleDriveMockResponse.error(status: 400, reason: "invalid"))
			URLProtocolMock.requestHandler = [badRequest, badRequest]

			await #expect(throws: GoogleDriveError.apiError(statusCode: 400, reason: "invalid", message: "Error")) { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }
			await #expect(throws: CloudProviderError.pageTokenInvalid) { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: "TOKEN") }
		}

		// MARK: - Lookups

		/// Drive can return a page without the item before the list ends.
		@Test
		func lookupFollowsPageTokens() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "B", name: "file.txt.bak")], nextPageToken: "P2"), onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "F", name: "file.txt")]), onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt"))
			]

			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(CloudPath("/file.txt") == metadata.cloudPath)
			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("pageToken", of: $0) } == [nil, "P2"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Shortcuts

		/// Requests for a shortcut's content and children go to its target, whereas a move or delete changes the shortcut itself.
		@Test
		func shortcutRequestsUseTargetOnlyForContent() async throws {
			let requests = RequestRecorder()
			let record = requests.record
			let folderShortcut = GoogleDriveMockResponse.shortcut(id: "S1", name: "folder", targetID: "T1", targetMimeType: GoogleDriveJSON.folderMimeType)
			let fileShortcut = GoogleDriveMockResponse.shortcut(id: "S2", name: "link.txt", targetID: "T2", targetMimeType: "text/plain")
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([folderShortcut]), onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "T1", name: "target"), onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: record),
				GoogleDriveMockResponse.session(onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt", size: 12), onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folderCheck(isTrashed: false), onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([fileShortcut]), onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "T2", name: "target.txt"), onRequest: record),
				URLProtocolMock.handler(body: "content", onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folderCheck(isTrashed: false), onRequest: record),
				URLProtocolMock.handler(body: fileShortcut, onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "N", name: "new"), onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folderCheck(isTrashed: false), onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "moved.txt", size: 12), onRequest: record),
				URLProtocolMock.handler(statusCode: 204, onRequest: record)
			]

			let shortcutMetadata = try await provider.fetchItemMetadata(at: CloudPath("/folder"))
			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil)
			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "file content"), to: CloudPath("/folder/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)
			_ = try await provider.downloadFile(from: CloudPath("/link.txt"), to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)
			try await provider.moveFile(from: CloudPath("/link.txt"), to: CloudPath("/folder/link.txt"))
			try await provider.createFolder(at: CloudPath("/folder/new"))
			try await provider.moveFile(from: CloudPath("/folder/file.txt"), to: CloudPath("/moved.txt"))
			try await provider.deleteFolder(at: CloudPath("/folder"))

			#expect(!shortcutMetadata.isAlias)
			let sent = requests.requests
			try #require(sent.count == 19)
			#expect(sent[1].url?.path == "/drive/v3/files/T1")
			#expect(try URLProtocolMock.queryParameter("q", of: sent[2]) == "'T1' in parents and trashed = false")
			#expect(try URLProtocolMock.queryParameter("q", of: sent[3]) == "'T1' in parents and name contains 'file.txt' and trashed = false")
			#expect(try (["name": "file.txt", "parents": ["T1"]] as NSDictionary) == (JSONSerialization.jsonObject(with: URLProtocolMock.body(of: sent[4])) as? NSDictionary))
			#expect(sent[6].url?.path == "/drive/v3/files/T1")
			#expect(sent[8].url?.path == "/drive/v3/files/T2")
			#expect(sent[9].url?.path == "/download/drive/v3/files/T2")
			#expect(try [sent[11].httpMethod, sent[11].url?.path, URLProtocolMock.queryParameter("fields", of: sent[11])] == ["GET", "/drive/v3/files/T1", "trashed"])
			#expect(try [sent[12].httpMethod, sent[12].url?.path, URLProtocolMock.queryParameter("addParents", of: sent[12]), URLProtocolMock.queryParameter("removeParents", of: sent[12])] == ["PATCH", "/drive/v3/files/S2", "T1", "root"])
			#expect(try (["name": "new", "parents": ["T1"], "mimeType": GoogleDriveJSON.folderMimeType] as NSDictionary) == (JSONSerialization.jsonObject(with: URLProtocolMock.body(of: sent[14])) as? NSDictionary))
			#expect(sent[15].url?.path == "/drive/v3/files/T1")
			#expect(try [sent[17].url?.path, URLProtocolMock.queryParameter("addParents", of: sent[17]), URLProtocolMock.queryParameter("removeParents", of: sent[17])] == ["/drive/v3/files/F", "root", "T1"])
			#expect([sent[18].httpMethod, sent[18].url?.path] == ["DELETE", "/drive/v3/files/S1"])
		}

		/// Replacing a shortcut writes the content to its target, and the path stays the shortcut, so that deleting it afterwards deletes only the shortcut.
		@Test
		func replacingShortcutWritesToTargetAndKeepsShortcut() async throws {
			let requests = RequestRecorder()
			let record = requests.record
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.shortcut(id: "S", name: "link.txt", targetID: "T", targetMimeType: "text/plain")]), onRequest: record),
				GoogleDriveMockResponse.session(onRequest: record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "T", name: "target.txt", size: 12), onRequest: record),
				URLProtocolMock.handler(statusCode: 204, onRequest: record)
			]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "file content"), to: CloudPath("/link.txt"), mode: .replace, progress: nil, onTaskCreation: nil)
			try await provider.deleteFile(at: CloudPath("/link.txt"))

			let sent = requests.requests
			#expect(sent.count == 4)
			#expect([sent[1].httpMethod, sent[1].url?.path] == ["PATCH", "/upload/drive/v3/files/T"])
			#expect(try ([:] as NSDictionary) == (JSONSerialization.jsonObject(with: URLProtocolMock.body(of: sent[1])) as? NSDictionary))
			#expect([sent[3].httpMethod, sent[3].url?.path] == ["DELETE", "/drive/v3/files/S"])
		}

		@Test
		func replacingShortcutToFolderThrowsItemAlreadyExists() async {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.shortcut(id: "S", name: "folder", targetID: "T", targetMimeType: GoogleDriveJSON.folderMimeType)]))
			]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "file content"), to: CloudPath("/folder"), mode: .replace, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Versions

		/// A folder and a Google Docs file have no revision. A shortcut's target is requested on its own.
		@Test
		func listingReportsRevisionsOfFilesAndShortcutTargets() async throws {
			let requests = RequestRecorder()
			let document = #"{"id":"G","name":"document","mimeType":"application/vnd.google-apps.document","modifiedTime":"\#(GoogleDriveMockResponse.modifiedTime)"}"#
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([
					GoogleDriveMockResponse.file(id: "F", name: "file.txt", revision: "R1"),
					GoogleDriveCloudProviderTests.fileShortcut,
					GoogleDriveMockResponse.folder(id: "D", name: "folder"),
					document
				]), onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "T", name: "target.txt", revision: "R2"), onRequest: requests.record)
			]

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)

			#expect(itemList.items.map(\.version) == [CloudItemVersion("R1"), CloudItemVersion("R2"), nil, nil])
			#expect(requests.requests.map(\.url?.path) == ["/drive/v3/files", "/drive/v3/files/T"])
			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("fields", of: $0) } == ["nextPageToken,files(id,name,modifiedTime,size,headRevisionId,mimeType,shortcutDetails)", "modifiedTime,size,headRevisionId,mimeType"])
		}

		/// The version of a download comes from the metadata request before it, so it is never newer than the content.
		@Test(arguments: [false, true])
		func lookupAndDownloadReportRevisionOfResolvedFile(isShortcut: Bool) async throws {
			let requests = RequestRecorder()
			let fileID = isShortcut ? "T" : "F"
			let fileName = isShortcut ? "target.txt" : "link.txt"
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: isShortcut ? GoogleDriveMockResponse.files([GoogleDriveCloudProviderTests.fileShortcut]) : GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "F", name: "link.txt")])),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: fileID, name: fileName, revision: "R1"), onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: fileID, name: fileName, revision: "R2"), onRequest: requests.record),
				URLProtocolMock.handler(body: "content")
			]

			let metadata = try await provider.fetchItemMetadata(at: CloudPath("/link.txt"))
			let downloadMetadata = try await provider.downloadFile(from: CloudPath("/link.txt"), to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect([metadata.version, downloadMetadata.version] == [CloudItemVersion("R1"), CloudItemVersion("R2")])
			#expect(requests.requests.map(\.url?.path) == Array(repeating: "/drive/v3/files/\(fileID)", count: 2))
			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("fields", of: $0) } == Array(repeating: "name,modifiedTime,size,headRevisionId,mimeType,parents,trashed", count: 2))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Uploads of a Version

		/// Version 3 of the API ignores `If-Match`, so the upload goes to version 2. The condition is the `etag` that Drive returned together with the caller's version.
		@Test(arguments: [false, true])
		func uploadOfVersionReplacesResolvedFileUnderCondition(isShortcut: Bool) async throws {
			let requests = RequestRecorder()
			let fileID = isShortcut ? "T" : "F"
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: isShortcut ? GoogleDriveMockResponse.files([GoogleDriveCloudProviderTests.fileShortcut]) : GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "F", name: "link.txt")])),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.v2Version(eTag: "E1", revision: "R1"), onRequest: requests.record),
				GoogleDriveMockResponse.session(onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.v2UploadedFile(id: fileID, title: "target.txt", size: 12), onRequest: requests.record)
			]

			let metadata = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "file content"), to: CloudPath("/link.txt"), mode: .replaceVersion(CloudItemVersion("R1")), progress: nil, onTaskCreation: nil)

			#expect(CloudItemMetadata(name: "link.txt", cloudPath: CloudPath("/link.txt"), itemType: .file, lastModifiedDate: GoogleDriveDate.date(fromRFC3339: GoogleDriveMockResponse.modifiedTime), size: 12) == metadata)
			let sent = requests.requests
			try #require(sent.count == 3)
			#expect(sent.map(\.httpMethod) == ["GET", "PUT", "PUT"])
			#expect(sent.prefix(2).map(\.url?.path) == ["/drive/v2/files/\(fileID)", "/upload/drive/v2/files/\(fileID)"])
			#expect(try sent.prefix(2).map(URLProtocolMock.queryParameters(of:)) == [
				["supportsAllDrives": "true", "fields": "etag,headRevisionId,labels(trashed)"],
				["uploadType": "resumable", "supportsAllDrives": "true", "fields": "id,title,modifiedDate,fileSize,mimeType,labels(trashed)"]
			])
			#expect(sent[1].value(forHTTPHeaderField: "If-Match") == #""E1""#)
			#expect(sent[1].value(forHTTPHeaderField: "X-Upload-Content-Type") == "application/octet-stream")
			#expect(sent[1].value(forHTTPHeaderField: "X-Upload-Content-Length") == "12")
			#expect(try ([:] as NSDictionary) == (JSONSerialization.jsonObject(with: URLProtocolMock.body(of: sent[1])) as? NSDictionary))
			#expect(sent[2].url?.absoluteString == GoogleDriveMockResponse.sessionURL)
			#expect(Data("file content".utf8) == URLProtocolMock.body(of: sent[2]))
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test(arguments: [CloudUploadMode.createOnly, .replace])
		func uploadWithoutVersionIsUnconditional(mode: CloudUploadMode) async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: mode == .createOnly ? GoogleDriveCloudProviderTests.emptyFolder : GoogleDriveCloudProviderTests.rootWithFile, onRequest: requests.record),
				GoogleDriveMockResponse.session(onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt", size: 12), onRequest: requests.record)
			]

			let metadata = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "file content"), to: CloudPath("/file.txt"), mode: mode, progress: nil, onTaskCreation: nil)

			#expect(metadata.version == nil)
			#expect(requests.requests.map(\.url?.path) == ["/drive/v3/files", mode == .createOnly ? "/upload/drive/v3/files" : "/upload/drive/v3/files/F", "/upload/drive/v3/files"])
			#expect(requests.requests.allSatisfy { $0.value(forHTTPHeaderField: "If-Match") == nil })
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The queue's last response would answer a session request.
		@Test
		func outdatedVersionIsRefusedWithoutTransfer() async {
			let cases = [
				RefusalCase(name: "other revision", responses: [URLProtocolMock.handler(body: GoogleDriveMockResponse.v2Version(eTag: "E2", revision: "R2"))]),
				RefusalCase(name: "no revision", responses: [URLProtocolMock.handler(body: GoogleDriveMockResponse.v2Version(eTag: "E2", revision: nil))]),
				RefusalCase(name: "in the trash", responses: [URLProtocolMock.handler(body: GoogleDriveMockResponse.v2Version(eTag: "E2", revision: "R1", isTrashed: true))]),
				RefusalCase(name: "gone", responses: [GoogleDriveCloudProviderTests.gone])
			]
			for testCase in cases {
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile)] + testCase.responses + [GoogleDriveMockResponse.session()]

				await #expect(throws: CloudProviderError.itemAlreadyExists, "\(testCase.name)") { try await uploadVersion() }
				#expect(URLProtocolMock.requestHandler.count == 1, "\(testCase.name)")
			}
		}

		/// After a retryable failure of the `PUT`, the upload asks the session for its status, so a refusal can answer that request or the `PUT` that is sent again.
		@Test
		func refusedUploadOfVersionThrowsItemAlreadyExists() async {
			let session = GoogleDriveMockResponse.session()
			let serverError = URLProtocolMock.handler(statusCode: 503)
			let nothingArrived = URLProtocolMock.handler(statusCode: 308)
			let gone = GoogleDriveCloudProviderTests.gone
			let outdated = GoogleDriveCloudProviderTests.outdated
			let trashed = URLProtocolMock.handler(body: GoogleDriveMockResponse.v2UploadedFile(id: "F", title: "file.txt", isTrashed: true))
			let cases = [
				RefusalCase(name: "outdated at session creation", responses: [outdated]),
				RefusalCase(name: "gone at session creation", responses: [gone]),
				RefusalCase(name: "outdated at upload", responses: [session, outdated]),
				RefusalCase(name: "gone at upload", responses: [session, gone]),
				RefusalCase(name: "trashed at upload", responses: [session, trashed]),
				RefusalCase(name: "outdated at status query", responses: [session, serverError, outdated]),
				RefusalCase(name: "gone at status query", responses: [session, serverError, gone]),
				RefusalCase(name: "trashed at status query", responses: [session, serverError, trashed]),
				RefusalCase(name: "outdated at repeated upload", responses: [session, serverError, nothingArrived, outdated])
			]
			for testCase in cases {
				URLProtocolMock.requestHandler = versionUploadPreparation() + testCase.responses

				await #expect(throws: CloudProviderError.itemAlreadyExists, "\(testCase.name)") { try await uploadVersion() }
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.name)")
			}
		}

		/// Without a version, a 404 and a 412 are no refusals.
		@Test
		func failedReplacingUploadKeepsItsError() async throws {
			let session = GoogleDriveMockResponse.session()
			let cases = [
				UploadErrorCase(name: "gone at session creation", responses: [GoogleDriveCloudProviderTests.gone], expectedError: CloudProviderError.itemNotFound),
				UploadErrorCase(name: "gone at upload", responses: [session, GoogleDriveCloudProviderTests.gone], expectedError: CloudProviderError.itemNotFound),
				UploadErrorCase(name: "outdated at upload", responses: [session, GoogleDriveCloudProviderTests.outdated], expectedError: GoogleDriveError.apiError(statusCode: 412, reason: "conditionNotMet", message: "Error"))
			]
			for testCase in cases {
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile)] + testCase.responses

				let error = try await #require(throws: (any Error).self, "\(testCase.name)") { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil) }
				#expect(String(describing: testCase.expectedError) == String(describing: error), "\(testCase.name)")
			}
		}

		/// Without an `etag`, the upload would replace the file unconditionally.
		@Test
		func failedVersionCheckKeepsItsErrorAndEndsUpload() async throws {
			let cases = [
				UploadErrorCase(name: "forbidden", responses: [URLProtocolMock.handler(statusCode: 403, body: GoogleDriveMockResponse.error(status: 403, reason: "insufficientFilePermissions"))], expectedError: GoogleDriveError.apiError(statusCode: 403, reason: "insufficientFilePermissions", message: "Error")),
				UploadErrorCase(name: "missing scope", responses: [URLProtocolMock.handler(statusCode: 403, body: GoogleDriveMockResponse.error(status: 403, reason: "insufficientPermissions"))], expectedError: CloudProviderError.unauthorized),
				UploadErrorCase(name: "no etag", responses: [URLProtocolMock.handler(body: GoogleDriveMockResponse.v2Version(eTag: nil, revision: "R1"))], expectedError: GoogleDriveError.unexpectedContent)
			]
			for testCase in cases {
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile)] + testCase.responses + [GoogleDriveMockResponse.session()]

				let error = try await #require(throws: (any Error).self, "\(testCase.name)") { try await uploadVersion() }
				#expect(String(describing: testCase.expectedError) == String(describing: error), "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.count == 1, "\(testCase.name)")
			}
		}

		@Test
		func failedVersionCheckIsRetried() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile),
				URLProtocolMock.handler(statusCode: 503),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.v2Version(eTag: "E1", revision: "R1")),
				GoogleDriveMockResponse.session(),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.v2UploadedFile(id: "F", title: "file.txt"))
			]

			_ = try await uploadVersion()

			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func uploadOfVersionFromMissingLocalFileThrowsItemNotFound() async {
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.uploadFile(from: tmpDirURL.appending(component: "missing.txt", directoryHint: .notDirectory), to: CloudPath("/file.txt"), mode: .replaceVersion(CloudItemVersion("R1")), progress: nil, onTaskCreation: nil) }
		}

		/// Another file takes the path before the upload, whose lookup then finds it, or during the transfer, after the file was changed, deleted or moved to the trash.
		@Test
		func lookupAfterRefusalReportsFileThatTookPath() async throws {
			let otherFile = GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "G", name: "file.txt")])
			let session = GoogleDriveMockResponse.session()
			let cases = [
				RefusalCase(name: "before the upload", responses: [URLProtocolMock.handler(body: otherFile), URLProtocolMock.handler(body: GoogleDriveMockResponse.v2Version(eTag: "E2", revision: "R2"))]),
				RefusalCase(name: "missing before the upload", responses: [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder)]),
				RefusalCase(name: "changed", responses: versionUploadPreparation() + [session, GoogleDriveCloudProviderTests.outdated]),
				RefusalCase(name: "deleted", responses: versionUploadPreparation() + [session, GoogleDriveCloudProviderTests.gone]),
				RefusalCase(name: "trashed", responses: versionUploadPreparation() + [session, URLProtocolMock.handler(body: GoogleDriveMockResponse.v2UploadedFile(id: "F", title: "file.txt", isTrashed: true))])
			]
			for testCase in cases {
				let provider = try GoogleDriveCloudProvider(client: .mocked())
				let requests = RequestRecorder()
				URLProtocolMock.requestHandler = [
					URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile),
					URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt", revision: "R1"))
				] + testCase.responses + [
					URLProtocolMock.handler(body: otherFile, onRequest: requests.record),
					URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "G", name: "file.txt", revision: "R2"), onRequest: requests.record)
				]
				let version = try #require(await provider.fetchItemMetadata(at: CloudPath("/file.txt")).version, "\(testCase.name)")

				await #expect(throws: CloudProviderError.itemAlreadyExists, "\(testCase.name)") { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .replaceVersion(version), progress: nil, onTaskCreation: nil) }
				let metadata = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

				#expect(metadata.version == CloudItemVersion("R2"), "\(testCase.name)")
				#expect(requests.requests.map(\.url?.path) == ["/drive/v3/files", "/drive/v3/files/G"], "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.name)")
			}
		}

		// MARK: - Moves

		/// A move stores the type of the moved item, so that the provider can download it afterwards.
		@Test
		func movedFileCanBeDownloaded() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				{ request in
					// Answers with the requested fields only, as Drive does.
					let fields = try URLProtocolMock.queryParameter("fields", of: request) ?? ""
					let file: [String: String] = ["id": "F", "name": "renamed.txt", "mimeType": "text/plain", "modifiedTime": GoogleDriveMockResponse.modifiedTime].filter { fields.split(separator: ",").contains(Substring($0.key)) }
					return try URLProtocolMock.handler(body: String(bytes: JSONSerialization.data(withJSONObject: file), encoding: .utf8) ?? "")(request)
				},
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "renamed.txt")),
				URLProtocolMock.handler(body: "content")
			]

			try await provider.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt"))
			let metadata = try await provider.downloadFile(from: CloudPath("/renamed.txt"), to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			#expect(metadata.size == 7)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The folder's cached row is replaced while the source is looked up, so the source is found in the new folder while the target's folder is the old one. The move fails before its request, rather than moving the file into the folder that left the path, and its retry renames the file in place.
		@Test
		func moveAfterFolderRowChangedFailsBeforeRequest() async throws {
			let tokenSource = HookedTokenSource()
			let provider = try GoogleDriveCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.folder(id: "P1", name: "p")])),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "P1", name: "p")),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.folder(id: "P2", name: "p")])),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "A1", name: "a")]), onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "A2", name: "a")]), onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "A2", name: "b"), onRequest: requests.record)
			]
			_ = try await provider.fetchItemMetadata(at: CloudPath("/p"))
			tokenSource.setHook(atCall: 3) {
				_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			}

			await #expect(throws: GoogleDriveError.inconsistentCache) { try await provider.moveFile(from: CloudPath("/p/a"), to: CloudPath("/p/b")) }
			#expect(requests.requests.count == 2)
			try await provider.moveFile(from: CloudPath("/p/a"), to: CloudPath("/p/b"))

			let sent = requests.requests
			try #require(sent.count == 4)
			#expect(try sent.prefix(3).map { try URLProtocolMock.queryParameter("q", of: $0) } == ["'P1' in parents and name contains 'a' and trashed = false", "'P2' in parents and name contains 'a' and trashed = false", "'P2' in parents and name contains 'b' and trashed = false"])
			#expect(try [sent[3].httpMethod, sent[3].url?.path, URLProtocolMock.queryParameter("addParents", of: sent[3]), URLProtocolMock.queryParameter("removeParents", of: sent[3])] == ["PATCH", "/drive/v3/files/A2", nil, nil])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The folder that a folder creation or a move writes into is replaced at its path before the request is sent, so the new item isn't cached below the replacement, and the next request on its path looks it up there.
		@Test(arguments: ["createFolder", "moveFile"])
		func mutationIntoReplacedFolderCachesNothing(operation: String) async throws {
			let tokenSource = HookedTokenSource()
			let provider = try GoogleDriveCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			let resolution = operation == "createFolder" ? [GoogleDriveCloudProviderTests.emptyFolder] : [GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "A", name: "a")]), GoogleDriveCloudProviderTests.emptyFolder]
			let response = operation == "createFolder" ? GoogleDriveMockResponse.folder(id: "N", name: "new") : GoogleDriveMockResponse.file(id: "A", name: "new")
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.folder(id: "P1", name: "p")])),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "P1", name: "p"))
			] + resolution.map { URLProtocolMock.handler(body: $0) } + [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.folder(id: "P2", name: "p")])),
				URLProtocolMock.handler(body: response)
			] + (operation == "createFolder" ? [URLProtocolMock.handler(body: GoogleDriveMockResponse.folderCheck(isTrashed: false))] : []) + [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.folder(id: "M", name: "new")]), onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]
			_ = try await provider.fetchItemMetadata(at: CloudPath("/p"))
			tokenSource.setHook(atCall: 3 + resolution.count) {
				_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			}

			if operation == "createFolder" {
				try await provider.createFolder(at: CloudPath("/p/new"))
			} else {
				try await provider.moveFile(from: CloudPath("/p/a"), to: CloudPath("/p/new"))
			}
			try await provider.deleteFolder(at: CloudPath("/p/new"))

			let sent = requests.requests
			try #require(sent.count == 2)
			#expect(try URLProtocolMock.queryParameter("q", of: sent[0]) == "'P2' in parents and name contains 'new' and trashed = false")
			#expect([sent[1].httpMethod, sent[1].url?.path] == ["DELETE", "/drive/v3/files/M"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// A shortcut to the folder that holds the item leads to the same folder, so the move only renames the item.
		@Test
		func moveThroughShortcutToSameFolderIsRename() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.shortcut(id: "S", name: "alias", targetID: "R", targetMimeType: GoogleDriveJSON.folderMimeType), GoogleDriveMockResponse.folder(id: "R", name: "real")])),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "R", name: "real")),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "A", name: "a")])),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "A", name: "b"), onRequest: requests.record)
			]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)

			try await provider.moveFile(from: CloudPath("/alias/a"), to: CloudPath("/real/b"))

			let request = try #require(requests.requests.first)
			#expect([request.httpMethod, request.url?.path] == ["PATCH", "/drive/v3/files/A"])
			#expect(try URLProtocolMock.queryParameter("addParents", of: request) == nil)
			#expect(try URLProtocolMock.queryParameter("removeParents", of: request) == nil)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Mutation Guards

		@Test
		func mutationGuardsSendNoRequestBeyondResolution() async throws {
			let cases = try MutationGuardCases.make(localURL: makeLocalFile(in: tmpDirURL), file: URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile), folder: URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFolder), missing: URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder))

			try await MutationGuardCases.expectErrorsConsumingAllResponses(cases) { try GoogleDriveCloudProvider(client: .mocked()) }
		}

		@Test
		func unresolvablePathsThrowWithoutRequest() async throws {
			let cases = try MutationGuardCases.makeInvalidPathCases(localURL: makeLocalFile(in: tmpDirURL), downloadURL: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), paths: MutationGuardCases.unresolvablePaths())
			try await MutationGuardCases.expectErrorsConsumingAllResponses(cases) { try GoogleDriveCloudProvider(client: .mocked()) }
		}

		/// A shortcut without its target's type is a symbolic link, which is deleted as a file and never replaced.
		@Test
		func shortcutWithoutTargetTypeIsDeletedAsFile() async throws {
			let requests = RequestRecorder()
			let link = GoogleDriveMockResponse.files([GoogleDriveMockResponse.shortcut(id: "S", name: "link", targetID: "T", targetMimeType: nil)])
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: link),
				URLProtocolMock.handler(body: link),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]

			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.deleteFolder(at: CloudPath("/link")) }
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/link"), mode: .replace, progress: nil, onTaskCreation: nil) }
			try await provider.deleteFile(at: CloudPath("/link"))

			#expect(requests.requests.map { [$0.httpMethod, $0.url?.path] } == [["DELETE", "/drive/v3/files/S"]])
		}

		/// An item without a MIME type is neither a file nor a folder, even with shortcut details.
		@Test
		func itemWithoutMIMETypeIsDeletedAsNeither() async {
			let items = [#"{"id":"X","name":"x"}"#, #"{"id":"Y","name":"y","shortcutDetails":{"targetId":"T","targetMimeType":"application/vnd.google-apps.folder"}}"#, #"{"id":"Z","name":"z","shortcutDetails":{"targetId":"U","targetMimeType":"text/plain"}}"#]
			URLProtocolMock.requestHandler = items.map { URLProtocolMock.handler(body: GoogleDriveMockResponse.files([$0])) }

			for name in ["x", "y"] {
				await #expect(throws: CloudProviderError.itemTypeMismatch, "\(name)") { try await provider.deleteFile(at: CloudPath("/\(name)")) }
				await #expect(throws: CloudProviderError.itemTypeMismatch, "\(name)") { try await provider.deleteFolder(at: CloudPath("/\(name)")) }
				await #expect(throws: CloudProviderError.itemTypeMismatch, "\(name)") { try await provider.fetchItemList(forFolderAt: CloudPath("/\(name)"), withPageToken: nil) }
			}
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.downloadFile(from: CloudPath("/z"), to: tmpDirURL.appending(component: "z", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func shortcutToFolderIsDeletedAsFolder() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.shortcut(id: "S", name: "link", targetID: "T", targetMimeType: GoogleDriveJSON.folderMimeType)])),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]

			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.deleteFile(at: CloudPath("/link")) }
			try await provider.deleteFolder(at: CloudPath("/link"))

			#expect(requests.requests.map { [$0.httpMethod, $0.url?.path] } == [["DELETE", "/drive/v3/files/S"]])
		}

		// MARK: - Replacing Uploads

		/// The cached file was moved away or trashed, so the folder's lookup finds no file, and the upload creates a new one.
		@Test
		func replacingUploadOfMovedFileCreatesNewFile() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = downloadPreparation() + [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				GoogleDriveMockResponse.session(onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "N", name: "file.txt", size: 12))
			]
			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "file content"), to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil)

			#expect(requests.requests.map { [$0.httpMethod, $0.url?.path] } == [["POST", "/upload/drive/v3/files"]])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func uploadWithoutReplacingOntoOtherFileThrowsItemAlreadyExists() async throws {
			URLProtocolMock.requestHandler = downloadPreparation() + [URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "G", name: "file.txt")]))]
			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "file content"), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Folders in the Trash

		@Test
		func uploadAndFolderCreationCheckTheirFolder() async throws {
			let requests = RequestRecorder()
			let untrashed = URLProtocolMock.handler(body: GoogleDriveMockResponse.folderCheck(isTrashed: false), onRequest: requests.record)
			URLProtocolMock.requestHandler = nestedFolderLookups() + [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				GoogleDriveMockResponse.session(),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "N", name: "file.txt")),
				untrashed,
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "M", name: "new")),
				untrashed,
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/a/b/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)
			try await provider.createFolder(at: CloudPath("/a/b/new"))
			try await provider.deleteFile(at: CloudPath("/a/b/file.txt"))
			try await provider.deleteFolder(at: CloudPath("/a/b/new"))

			#expect(requests.requests.map(\.url?.path) == ["/drive/v3/files/B", "/drive/v3/files/B", "/drive/v3/files/N", "/drive/v3/files/M"])
			#expect(try requests.requests.prefix(2).map { try URLProtocolMock.queryParameter("fields", of: $0) } == ["trashed", "trashed"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Drive accepts a file into a trashed folder. Whatever goes wrong once the transfer began, the next upload looks every level of the path up, because the old identifiers would still lead it to the stray file.
		@Test(arguments: [CloudUploadMode.createOnly, .replace])
		func uploadIntoFolderThatIsGoneThrowsAndUncachesPath(mode: CloudUploadMode) async throws {
			let isNew = mode == .createOnly
			let stored = [GoogleDriveMockResponse.session(), URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt", revision: "R1"))]
			let lostConnection: MockResponse = { _ in throw URLError(.networkConnectionLost) }
			let fileWithoutRevision = FolderCheckCase(name: "trashed, neither answer names a revision", responses: [
				GoogleDriveMockResponse.session(),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt")),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folderCheck(isTrashed: true)),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.storedItemCheck(parentID: "B", revision: nil))
			], expectedError: CloudProviderError.parentFolderDoesNotExist)
			let cases = GoogleDriveCloudProviderTests.folderCheckCases(after: stored, cleanupCases: isNew ? GoogleDriveCloudProviderTests.fileCleanupCases : []) + (isNew ? [fileWithoutRevision] : []) + [
				FolderCheckCase(name: "lost response", responses: [GoogleDriveMockResponse.session()] + Array(repeating: lostConnection, count: 4), expectedError: CloudProviderError.noInternetConnection),
				FolderCheckCase(name: "undecodable response", responses: [GoogleDriveMockResponse.session(), URLProtocolMock.handler(body: "{")], expectedError: GoogleDriveError.unexpectedContent)
			]
			let localURL = try makeLocalFile(in: tmpDirURL)
			for testCase in cases {
				let provider = try GoogleDriveCloudProvider(client: .mocked())
				let lookup = URLProtocolMock.handler(body: isNew ? GoogleDriveCloudProviderTests.emptyFolder : GoogleDriveCloudProviderTests.rootWithFile)

				try await expectFailureAndUncachedPath(of: testCase, after: [lookup]) {
					_ = try await provider.uploadFile(from: localURL, to: CloudPath("/a/b/file.txt"), mode: mode, progress: nil, onTaskCreation: nil)
				}
			}
		}

		@Test
		func folderCreationInFolderThatIsGoneThrowsAndUncachesPath() async throws {
			let created = [URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "N", name: "new"))]
			let cases = GoogleDriveCloudProviderTests.folderCheckCases(after: created, cleanupCases: GoogleDriveCloudProviderTests.folderCleanupCases) + [
				FolderCheckCase(name: "exceeded quota", responses: [URLProtocolMock.handler(statusCode: 403, body: GoogleDriveMockResponse.error(status: 403, reason: "storageQuotaExceeded"))], expectedError: CloudProviderError.quotaInsufficient),
				FolderCheckCase(name: "undecodable response", responses: [URLProtocolMock.handler(body: "{")], expectedError: GoogleDriveError.unexpectedContent)
			]
			for testCase in cases {
				let provider = try GoogleDriveCloudProvider(client: .mocked())

				try await expectFailureAndUncachedPath(of: testCase, after: [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder)]) {
					try await provider.createFolder(at: CloudPath("/a/b/new"))
				}
			}
		}

		/// Drive would accept the move into a trashed folder, so the check comes before it and nothing is moved.
		@Test
		func moveIntoFolderThatIsGoneMovesNothingAndUncachesPath() async throws {
			let cases = GoogleDriveCloudProviderTests.folderCheckCases(after: [], cleanupCases: []).filter { $0.expectedError as? CloudProviderError == .parentFolderDoesNotExist }
			try #require(cases.map(\.name) == ["trashed, no new item", "gone"])
			for testCase in cases {
				let provider = try GoogleDriveCloudProvider(client: .mocked())

				try await expectFailureAndUncachedPath(of: testCase, after: moveLookups()) {
					try await provider.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/a/b/moved.txt"))
				}
			}
		}

		/// The failure says nothing about the folder, so its identifiers stay.
		@Test
		func moveWithFailedFolderCheckMovesNothingAndKeepsPathCached() async throws {
			let cases = GoogleDriveCloudProviderTests.folderCheckCases(after: [], cleanupCases: []).filter { !($0.expectedError is CloudProviderError) }
			try #require(cases.map(\.name) == ["forbidden", "no answer"])
			for testCase in cases {
				let provider = try GoogleDriveCloudProvider(client: .mocked())
				let requests = RequestRecorder()
				URLProtocolMock.requestHandler = nestedFolderLookups() + moveLookups() + testCase.responses + [
					URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "B", name: "b"), onRequest: requests.record)
				]

				let error = try await #require(throws: (any Error).self, "\(testCase.name)") { try await provider.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/a/b/moved.txt")) }
				_ = try await provider.fetchItemMetadata(at: CloudPath("/a/b"))

				#expect(String(describing: testCase.expectedError) == String(describing: error), "\(testCase.name)")
				#expect(requests.requests.map { [$0.httpMethod, $0.url?.path] } == [["GET", "/drive/v3/files/B"]], "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.name)")
			}
		}

		@Test
		func moveCancelledDuringFolderCheckMovesNothing() async {
			let provider: GoogleDriveCloudProvider = provider
			let canceller = TaskCanceller<Void>()
			URLProtocolMock.requestHandler = nestedFolderLookups() + moveLookups() + [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folderCheck(isTrashed: false), onRequest: { _ in
					canceller.cancel()
				}),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "moved.txt"))
			]

			let task = canceller.start {
				try await provider.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/a/b/moved.txt"))
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		/// The upload goes to the shortcut's target, so the new file lies in the target. An upload with `.replace` that found no file creates one, too.
		@Test(arguments: [CloudUploadMode.createOnly, .replace])
		func uploadIntoTrashedFolderBehindShortcutDeletesNewFile(mode: CloudUploadMode) async {
			let deletions = RequestRecorder()
			let folderShortcut = GoogleDriveMockResponse.shortcut(id: "S1", name: "folder", targetID: "T1", targetMimeType: GoogleDriveJSON.folderMimeType)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([folderShortcut])),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				GoogleDriveMockResponse.session(),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt", revision: "R1")),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folderCheck(isTrashed: true)),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.storedItemCheck(parentID: "T1", revision: "R1")),
				URLProtocolMock.handler(statusCode: 204, onRequest: deletions.record)
			]

			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/folder/file.txt"), mode: mode, progress: nil, onTaskCreation: nil) }

			#expect(deletions.requests.map { [$0.httpMethod, $0.url?.path] } == [["DELETE", "/drive/v3/files/F"]])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Drive stored nothing, so the identifiers of the folders stay. Otherwise, a queue of uploads into a full Drive would make every other operation look its path up again.
		@Test
		func uploadRefusedForQuotaKeepsPathCached() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = nestedFolderLookups() + [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(statusCode: 403, body: GoogleDriveMockResponse.error(status: 403, reason: "storageQuotaExceeded")),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "B", name: "b"), onRequest: requests.record)
			]

			await #expect(throws: CloudProviderError.quotaInsufficient) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/a/b/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
			_ = try await provider.fetchItemMetadata(at: CloudPath("/a/b"))

			#expect(requests.requests.map(\.url?.path) == ["/drive/v3/files/B"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// A listing began before a folder in it was trashed. Its response arrives after an upload into or below that folder failed, and must not cache the folder again. The listed folder itself is cached by then: the root always is, and `/a` was looked up again.
		@Test(arguments: ["/", "/a"])
		func listingBeforeFailedUploadDoesNotCacheTrashedFolderAgain(listedPath: String) async throws {
			let listsRoot = listedPath == "/"
			let tokenSource = HookedTokenSource()
			let provider = try GoogleDriveCloudProvider(client: .mocked(tokenSource: tokenSource))
			let localURL = try makeLocalFile(in: tmpDirURL)
			let folder = GoogleDriveMockResponse.folder(id: "A", name: "a")
			let requests = RequestRecorder()
			let listing = listsRoot ? [URLProtocolMock.handler(body: GoogleDriveMockResponse.files([folder]))] : [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([folder])),
				URLProtocolMock.handler(body: folder),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.folder(id: "B", name: "b")]))
			]
			URLProtocolMock.requestHandler = nestedFolderLookups() + [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "B", name: "b")),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				GoogleDriveMockResponse.session(),
				URLProtocolMock.handler(body: "{")
			] + listing + [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: requests.record)]
			_ = try await provider.fetchItemMetadata(at: CloudPath("/a/b"))
			tokenSource.setHook(atCall: 4) {
				await #expect(throws: GoogleDriveError.unexpectedContent) { try await provider.uploadFile(from: localURL, to: CloudPath("/a/b/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
				if !listsRoot {
					_ = try await provider.fetchItemMetadata(at: CloudPath("/a"))
				}
			}

			_ = try await provider.fetchItemList(forFolderAt: CloudPath(listedPath), withPageToken: nil)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath(listsRoot ? "/a" : "/a/b")) }

			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("q", of: $0) } == [listsRoot ? "'root' in parents and name contains 'a' and trashed = false" : "'A' in parents and name contains 'b' and trashed = false"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The new folder exists in the trashed one, and a lookup through the old identifiers would find it there.
		@Test
		func folderCreatedInTrashedFolderDoesNotSatisfyCreateFolderUnlessPresent() async {
			URLProtocolMock.requestHandler = nestedFolderLookups() + [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(body: "{"),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.folder(id: "A", name: "a")])),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder)
			]

			await #expect(throws: GoogleDriveError.unexpectedContent) { try await provider.createFolderUnlessPresent(at: CloudPath("/a/b/new")) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func uploadOfVersionDoesNotCheckFolder() async throws {
			URLProtocolMock.requestHandler = nestedFolderLookups() + versionUploadPreparation() + [
				GoogleDriveMockResponse.session(),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.v2UploadedFile(id: "F", title: "file.txt"))
			]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/a/b/file.txt"), mode: .replaceVersion(CloudItemVersion("R1")), progress: nil, onTaskCreation: nil)

			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The file is stored by then, so the check runs to its end with its retries, and the deletion follows.
		@Test
		func uploadCancelledDuringFolderCheckStillDeletesItsFile() async throws {
			let provider: GoogleDriveCloudProvider = provider
			let localURL = try makeLocalFile(in: tmpDirURL)
			let canceller = TaskCanceller<CloudItemMetadata>()
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = nestedFolderLookups() + [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				GoogleDriveMockResponse.session(),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "N", name: "file.txt", revision: "R1")),
				URLProtocolMock.handler(statusCode: 503, onRequest: { _ in
					canceller.cancel()
				}),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folderCheck(isTrashed: true)),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.storedItemCheck(parentID: "B", revision: "R1")),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]

			let task = canceller.start {
				try await provider.uploadFile(from: localURL, to: CloudPath("/a/b/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)
			}

			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await cancellingValue(of: task) }
			#expect(requests.requests.map { [$0.httpMethod, $0.url?.path] } == [["DELETE", "/drive/v3/files/N"]])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Items That Left Their Path

		/// An answer whose name, folder or trash state doesn't show that the item left the path causes no second lookup.
		@Test(arguments: [false, true])
		func readOfItemAtItsPathSendsNoLookup(isDownload: Bool) async throws {
			let cases = [
				ReadCase(name: "same folder", location: GoogleDriveCloudProviderTests.inFolder, answer: GoogleDriveMockResponse.file(id: "F", name: "file.txt", parentID: "D")),
				ReadCase(name: "no folder", location: GoogleDriveCloudProviderTests.inFolder, answer: GoogleDriveMockResponse.file(id: "F", name: "file.txt")),
				ReadCase(name: "item in the root", location: GoogleDriveCloudProviderTests.inRoot, answer: GoogleDriveMockResponse.file(id: "F", name: "file.txt", parentID: "R")),
				ReadCase(name: "item in a shortcut's target", location: GoogleDriveCloudProviderTests.inFolderShortcut, answer: GoogleDriveMockResponse.file(id: "F", name: "file.txt", parentID: "T")),
				ReadCase(name: "shortcut", location: ReadLocation(path: "/link.txt", folders: [], lookups: [GoogleDriveClient.query(inFolder: "root", named: "link.txt")]), item: GoogleDriveCloudProviderTests.fileShortcut, identifier: "T", answer: GoogleDriveMockResponse.file(id: "T", name: "target.txt", parentID: "X", isTrashed: true))
			]
			for testCase in cases {
				let provider = try GoogleDriveCloudProvider(client: .mocked())
				let requests = RequestRecorder()
				let responses = testCase.location.folders + [GoogleDriveMockResponse.files([testCase.item ?? GoogleDriveMockResponse.file(id: "F", name: "file.txt")]), testCase.answer] + (isDownload ? ["content"] : [])
				URLProtocolMock.requestHandler = responses.map { URLProtocolMock.handler(body: $0, onRequest: requests.record) } + [GoogleDriveCloudProviderTests.gone]

				let metadata = try await provider.read(testCase.location.path, isDownload: isDownload, to: makeDownloadURL())

				#expect(metadata.cloudPath == CloudPath(testCase.location.path), "\(testCase.name)")
				#expect(try GoogleDriveCloudProviderTests.queriesAndPaths(of: requests) == testCase.location.lookups + GoogleDriveCloudProviderTests.readPaths(of: testCase.identifier, isDownload: isDownload), "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.count == 1, "\(testCase.name)")
			}
		}

		/// The cached identifier leads to an item that another client renamed, moved or put in the trash, so the read returns the item that a new lookup finds at the path.
		@Test(arguments: [false, true])
		func readOfItemThatLeftItsPathReturnsItemFoundThere(isDownload: Bool) async throws {
			let cases = [
				ReadCase(name: "renamed", location: GoogleDriveCloudProviderTests.inFolder, answer: GoogleDriveMockResponse.file(id: "F", name: "renamed.txt", parentID: "D")),
				ReadCase(name: "moved", location: GoogleDriveCloudProviderTests.inFolder, answer: GoogleDriveMockResponse.file(id: "F", name: "file.txt", parentID: "E")),
				ReadCase(name: "in the trash", location: GoogleDriveCloudProviderTests.inFolder, answer: GoogleDriveMockResponse.file(id: "F", name: "file.txt", parentID: "D", isTrashed: true)),
				ReadCase(name: "renamed in the root", location: GoogleDriveCloudProviderTests.inRoot, answer: GoogleDriveMockResponse.file(id: "F", name: "renamed.txt", parentID: "R")),
				ReadCase(name: "moved out of a shortcut's target", location: GoogleDriveCloudProviderTests.inFolderShortcut, answer: GoogleDriveMockResponse.file(id: "F", name: "file.txt", parentID: "E"))
			]
			let newItem = GoogleDriveMockResponse.file(id: "N", name: "file.txt", size: 3)
			for testCase in cases {
				let provider = try GoogleDriveCloudProvider(client: .mocked())
				let requests = RequestRecorder()
				let localURL = makeDownloadURL()
				let responses = testCase.location.folders + [GoogleDriveMockResponse.files([testCase.item ?? GoogleDriveMockResponse.file(id: "F", name: "file.txt")]), testCase.answer] + testCase.location.folders + [GoogleDriveMockResponse.files([newItem]), newItem] + (isDownload ? ["new"] : [])
				URLProtocolMock.requestHandler = responses.map { URLProtocolMock.handler(body: $0, onRequest: requests.record) } + [GoogleDriveCloudProviderTests.gone]

				let metadata = try await provider.read(testCase.location.path, isDownload: isDownload, to: localURL)

				#expect(metadata.size == 3, "\(testCase.name)")
				#expect(try GoogleDriveCloudProviderTests.queriesAndPaths(of: requests) == testCase.location.lookups + GoogleDriveCloudProviderTests.readPaths(of: "F", isDownload: false) + testCase.location.lookups + GoogleDriveCloudProviderTests.readPaths(of: "N", isDownload: isDownload), "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.count == 1, "\(testCase.name)")
				if isDownload {
					#expect(try Data("new".utf8) == Data(contentsOf: localURL), "\(testCase.name)")
				}
			}
		}

		@Test(arguments: [false, true])
		func readOfItemThatLeftItsPathThrowsItemNotFoundIfNothingIsThere(isDownload: Bool) async {
			let localURL = makeDownloadURL()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt", isTrashed: true)),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(body: "content")
			]

			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.read("/file.txt", isDownload: isDownload, to: localURL) }

			#expect(URLProtocolMock.requestHandler.count == 1)
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		/// Another client replaced the folder of the cached item by a shortcut, or the other way round. The download is marked by the new folder, because a vault folder delete must not follow a directory ID that it reached through a shortcut.
		@Test(arguments: [true, false])
		func downloadAfterFolderChangedItsKindUsesNewFolder(becomesShortcut: Bool) async throws {
			let rootWithOwnFolder = GoogleDriveCloudProviderTests.rootWithFolder
			let rootWithShortcut = GoogleDriveMockResponse.files([GoogleDriveMockResponse.shortcut(id: "S", name: "folder", targetID: "T", targetMimeType: GoogleDriveJSON.folderMimeType)])
			let newFile = GoogleDriveMockResponse.file(id: "N", name: "file.txt")
			URLProtocolMock.requestHandler = [
				becomesShortcut ? rootWithOwnFolder : rootWithShortcut,
				GoogleDriveCloudProviderTests.rootWithFile,
				GoogleDriveMockResponse.file(id: "F", name: "renamed.txt"),
				becomesShortcut ? rootWithShortcut : rootWithOwnFolder,
				GoogleDriveMockResponse.files([newFile]),
				newFile,
				"new"
			].map { URLProtocolMock.handler(body: $0) }

			let metadata = try await provider.read("/folder/file.txt", isDownload: true, to: makeDownloadURL())

			#expect(metadata.isAlias == becomesShortcut)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Transfers

		@Test
		func downloadAwaitsOnTaskCreationBeforeResumingTask() async throws {
			let provider: GoogleDriveCloudProvider = provider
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
			let provider: GoogleDriveCloudProvider = provider
			let localURL = try makeLocalFile(in: tmpDirURL, content: "file content")
			let probe = OnTaskCreationProbe()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				GoogleDriveMockResponse.session(),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt", size: 12), onRequest: { _ in probe.expectOnTaskCreationReturned() })
			]

			let metadata = try await cancellingValue(of: Task {
				try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: probe.onTaskCreation())
			})

			probe.expectAwaited()
			#expect(CloudItemMetadata(name: "file.txt", cloudPath: CloudPath("/file.txt"), itemType: .file, lastModifiedDate: GoogleDriveDate.date(fromRFC3339: GoogleDriveMockResponse.modifiedTime), size: 12) == metadata)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func downloadWithCancellationDuringOnTaskCreation() async {
			let provider: GoogleDriveCloudProvider = provider
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			URLProtocolMock.requestHandler = downloadPreparation() + [URLProtocolMock.handler(body: "content")]

			await expectCancelledBeforeResume {
				try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: cancellingOnTaskCreation())
			}

			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		@Test
		func uploadWithCancellationDuringOnTaskCreation() async throws {
			let provider: GoogleDriveCloudProvider = provider
			let localURL = try makeLocalFile(in: tmpDirURL, content: "file content")
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				GoogleDriveMockResponse.session(),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt", size: 12))
			]

			await expectCancelledBeforeResume {
				try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: cancellingOnTaskCreation())
			}
		}

		@Test
		func failedDownloadThrowsItsErrorAndLeavesNoFile() async {
			let localURL = tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory)
			URLProtocolMock.requestHandler = downloadPreparation() + [URLProtocolMock.handler(statusCode: 404, body: GoogleDriveMockResponse.error(status: 404, reason: "notFound"))]

			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: nil) }
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		@Test
		func downloadReportsBytesOfTask() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let provider = try GoogleDriveCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)))
			URLProtocolMock.requestHandler = downloadPreparation() + [URLProtocolMock.handler(body: "content", headerFields: ["Content-Length": "7"])]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: progress, onTaskCreation: nil)

			assertTransferProgress(fractions.withLock { $0 })
		}

		@Test
		func uploadReportsBytesOfTask() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let provider = try GoogleDriveCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)))
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				GoogleDriveMockResponse.session(),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt", size: 12))
			]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "file content"), to: CloudPath("/file.txt"), mode: .createOnly, progress: progress, onTaskCreation: nil)

			assertTransferProgress(fractions.withLock { $0 })
		}

		/// Each attempt adds the progress of its task, so a retry takes half of the transfer's share instead of pushing it past complete.
		@Test
		func retriedDownloadSharesProgressWithFirstAttempt() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let fractionAtRetry = OSAllocatedUnfairLock<Double?>(initialState: nil)
			let provider = try GoogleDriveCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)))
			URLProtocolMock.requestHandler = downloadPreparation() + [
				URLProtocolMock.handler(statusCode: 503, body: "BACKEND", headerFields: ["Content-Length": "7"]),
				URLProtocolMock.handler(body: "content", headerFields: ["Content-Length": "7"], onRequest: { _ in
					fractionAtRetry.withLock { $0 = progress.fractionCompleted }
				})
			]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: progress, onTaskCreation: nil)

			try assertRetryHalvesProgress(fractions.withLock { $0 }, fractionAtRetry: fractionAtRetry.withLock { $0 })
		}

		@Test
		func putSentAgainSharesProgressWithFirstOne() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let fractionAtRetry = OSAllocatedUnfairLock<Double?>(initialState: nil)
			let provider = try GoogleDriveCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)))
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				GoogleDriveMockResponse.session(),
				URLProtocolMock.handler(statusCode: 503),
				URLProtocolMock.handler(statusCode: 308),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt", size: 12), onRequest: { _ in
					fractionAtRetry.withLock { $0 = progress.fractionCompleted }
				})
			]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "file content"), to: CloudPath("/file.txt"), mode: .createOnly, progress: progress, onTaskCreation: nil)

			try assertRetryHalvesProgress(fractions.withLock { $0 }, fractionAtRetry: fractionAtRetry.withLock { $0 })
		}

		// MARK: - Cancellation

		/// A mutation's request is its commit point, so it runs with its retries also if the task is cancelled during the first attempt.
		@Test
		func cancelledMutationsStillFinishTheirRequests() async throws {
			let cases = [
				GoogleDriveMutationCase(name: "create folder", preparation: [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder)], success: URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "D", name: "folder"))) { provider in
					try await provider.createFolder(at: CloudPath("/folder"))
				},
				GoogleDriveMutationCase(name: "delete file", preparation: [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile)], success: URLProtocolMock.handler(statusCode: 204)) { provider in
					try await provider.deleteFile(at: CloudPath("/file.txt"))
				},
				GoogleDriveMutationCase(name: "delete folder", preparation: [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFolder)], success: URLProtocolMock.handler(statusCode: 204)) { provider in
					try await provider.deleteFolder(at: CloudPath("/folder"))
				},
				GoogleDriveMutationCase(name: "move file", preparation: [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile), URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder)], success: URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "renamed.txt"))) { provider in
					try await provider.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt"))
				},
				GoogleDriveMutationCase(name: "move folder", preparation: [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFolder), URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder)], success: URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "D", name: "renamed"))) { provider in
					try await provider.moveFolder(from: CloudPath("/folder"), to: CloudPath("/renamed"))
				}
			]
			for mutationCase in cases {
				let provider = try GoogleDriveCloudProvider(client: .mocked())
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

		/// A cancellation while a shortcut's target request is retried ends the listing.
		@Test
		func cancellationDuringShortcutResolutionEndsListing() async {
			let provider: GoogleDriveCloudProvider = provider
			let canceller = TaskCanceller<CloudItemList>()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([
					GoogleDriveMockResponse.shortcut(id: "S1", name: "link", targetID: "T1", targetMimeType: "text/plain"),
					GoogleDriveMockResponse.file(id: "F", name: "file.txt")
				])),
				URLProtocolMock.handler(statusCode: 503, onRequest: { _ in
					canceller.cancel()
				}),
				URLProtocolMock.handler(body: #"{"mimeType":"text/plain","modifiedTime":"\#(GoogleDriveMockResponse.modifiedTime)"}"#)
			]

			let task = canceller.start {
				return try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
		}

		// MARK: - Late Responses

		/// The listing's response names the file at the path that a rename freed and a new folder took, so it must not cache the file there, or deleting the folder would delete the renamed file.
		@Test
		func lateListingKeepsChildOutOfPathThatChanged() async throws {
			let tokenSource = HookedTokenSource()
			let provider = try GoogleDriveCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "renamed.txt")),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "N", name: "file.txt")),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			tokenSource.setHook(atCall: 2) {
				try await provider.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt"))
				try await provider.createFolder(at: CloudPath("/file.txt"))
			}

			let itemList = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			try await provider.deleteFolder(at: CloudPath("/file.txt"))

			#expect(itemList.items.map(\.name) == ["file.txt"])
			#expect(requests.requests.map(\.url?.path) == ["/drive/v3/files/N"])
		}

		/// The listed folder moved and a new folder took its path. No record names the child's path, so only the parent check keeps the moved folder's child out of the new folder.
		@Test
		func lateListingOfMovedFolderKeepsChildOut() async throws {
			let tokenSource = HookedTokenSource()
			let provider = try GoogleDriveCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFolder),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "D", name: "moved")),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "N", name: "folder")),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "C", name: "x")])),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: requests.record)
			]
			tokenSource.setHook(atCall: 2) {
				try await provider.moveFolder(from: CloudPath("/folder"), to: CloudPath("/moved"))
				try await provider.createFolder(at: CloudPath("/folder"))
			}

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.deleteFile(at: CloudPath("/folder/x")) }

			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("q", of: $0) } == ["'N' in parents and name contains 'x' and trashed = false"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The listing's mark precedes the lookup of its folder, so a change during that lookup refuses the listing's rows.
		@Test
		func listingWhoseFolderLookupSeesChangeKeepsChildOut() async throws {
			let tokenSource = HookedTokenSource()
			let provider = try GoogleDriveCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFolder),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folder(id: "N", name: "new")),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.folderCheck(isTrashed: false)),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFolder),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.folder(id: "X", name: "new")])),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]
			tokenSource.setHook(atCall: 1) {
				try await provider.createFolder(at: CloudPath("/folder/new"))
			}

			_ = try await provider.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil)
			try await provider.deleteFolder(at: CloudPath("/folder/new"))

			#expect(requests.requests.map(\.url?.path) == ["/drive/v3/files/N"])
		}

		@Test(arguments: LateMutationKind.allCases)
		func lateMutationResponseLeavesMovedAwayTargetUncached(kind: LateMutationKind) async throws {
			let tokenSource = HookedTokenSource()
			let provider = try GoogleDriveCloudProvider(client: .mocked(tokenSource: tokenSource))
			let testCase = try lateMutationCase(kind)
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = testCase.responses + [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: requests.record)]
			tokenSource.setHook(atCall: testCase.preparation.count + 1) {
				try await testCase.rename(on: provider)
			}

			try await testCase.perform(on: provider)

			await testCase.expectTargetIsLookedUp(on: provider, requests: requests, lookupPath: "/drive/v3/files")
		}

		/// The item was deleted while its metadata was on the way, so the late response must not bring its row back.
		@Test(arguments: [false, true])
		func lateMetadataLeavesInvalidatedRowAlone(isDownload: Bool) async throws {
			let tokenSource = HookedTokenSource()
			let provider = try GoogleDriveCloudProvider(client: .mocked(tokenSource: tokenSource))
			let localURL = tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory)
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile),
				URLProtocolMock.handler(statusCode: 204),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt"))
			] + (isDownload ? [URLProtocolMock.handler(body: "content")] : []) + [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: requests.record)]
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

			#expect(requests.requests.map(\.url?.path) == ["/drive/v3/files"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func metadataReadOfColdPathWarmsCache() async throws {
			URLProtocolMock.requestHandler = downloadPreparation() + [URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt"))]

			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))
			_ = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))

			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Drive may have applied the move, so the item's rows go although the response is unusable, and a listing that began before the move can't cache the item that the target held.
		@Test(arguments: [("{", GoogleDriveError.unexpectedContent), (#"{"name":"b"}"#, GoogleDriveError.identifierNotFound)])
		func moveWithUnusableResponseEvictsItemAndRefusesOlderListing(body: String, expectedError: GoogleDriveError) async throws {
			let tokenSource = HookedTokenSource()
			let provider = try GoogleDriveCloudProvider(client: .mocked(tokenSource: tokenSource))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "A", name: "a"), GoogleDriveMockResponse.file(id: "A", name: "alias")])),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder),
				URLProtocolMock.handler(body: body),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "D", name: "b")])),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.file(id: "A", name: "b")])),
				URLProtocolMock.handler(statusCode: 204, onRequest: requests.record)
			]
			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			tokenSource.setHook(atCall: 2) {
				await #expect(throws: expectedError) { try await provider.moveFile(from: CloudPath("/a"), to: CloudPath("/b")) }
			}

			_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/alias")) }
			try await provider.deleteFile(at: CloudPath("/b"))

			#expect(requests.requests.map(\.url?.path) == ["/drive/v3/files", "/drive/v3/files/A"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Drive may have applied a delete whose response was lost, so the next read looks the path up instead of reaching the item by its old identifier.
		@Test
		func deleteWithLostResponseLeavesPathUncached() async {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile),
				{ _ in throw URLError(.networkConnectionLost) },
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: requests.record)
			]

			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.deleteFile(at: CloudPath("/file.txt")) }
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/file.txt")) }

			#expect(requests.requests.map(\.url?.path) == ["/drive/v3/files"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Helpers

		/// The lookups of `/a` and `/a/b`.
		private func nestedFolderLookups() -> [MockResponse] {
			return [GoogleDriveMockResponse.folder(id: "A", name: "a"), GoogleDriveMockResponse.folder(id: "B", name: "b")].map { URLProtocolMock.handler(body: GoogleDriveMockResponse.files([$0])) }
		}

		/// The lookups of a move of `/file.txt` that follow those of the target's folder: the source and the free name.
		private func moveLookups() -> [MockResponse] {
			return [GoogleDriveCloudProviderTests.rootWithFile, GoogleDriveCloudProviderTests.emptyFolder].map { URLProtocolMock.handler(body: $0) }
		}

		/// The answers to the check of a folder after which a mutation throws. The cleanup cases follow the answer that the folder is in the trash. Without them, nothing does, because the mutation stored no new item.
		private static func folderCheckCases(after responses: [MockResponse], cleanupCases: [CleanupCase]) -> [FolderCheckCase] {
			let trashed = responses + [URLProtocolMock.handler(body: GoogleDriveMockResponse.folderCheck(isTrashed: true))]
			let trashedCases = cleanupCases.isEmpty ? [CleanupCase(name: "no new item", responses: [])] : cleanupCases
			return trashedCases.map { FolderCheckCase(name: "trashed, \($0.name)", responses: trashed + $0.responses, deletion: $0.deletion, expectedError: CloudProviderError.parentFolderDoesNotExist) } + [
				FolderCheckCase(name: "gone", responses: responses + [gone], expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "forbidden", responses: responses + [forbidden], expectedError: GoogleDriveError.apiError(statusCode: 403, reason: "insufficientFilePermissions", message: "Error")),
				FolderCheckCase(name: "no answer", responses: responses + [URLProtocolMock.handler(body: "{}")], expectedError: GoogleDriveError.unexpectedContent)
			]
		}

		/// The cleanup of the new file `F`, which was stored in `B` with the revision `R1`. It deletes the file only if it is still there with that revision.
		private static var fileCleanupCases: [CleanupCase] {
			let unchanged = itemCheck("F", body: GoogleDriveMockResponse.storedItemCheck(parentID: "B", revision: "R1"))
			return [
				CleanupCase(name: "unchanged", responses: [unchanged], deletion: ("F", URLProtocolMock.handler(statusCode: 204))),
				CleanupCase(name: "refused deletion", responses: [unchanged], deletion: ("F", forbidden)),
				CleanupCase(name: "Drive is too busy for the deletion", responses: [unchanged], deletion: ("F", URLProtocolMock.handler(statusCode: 503))),
				CleanupCase(name: "moved out", responses: [itemCheck("F", body: GoogleDriveMockResponse.storedItemCheck(parentID: "Q", revision: "R1"))]),
				CleanupCase(name: "changed", responses: [itemCheck("F", body: GoogleDriveMockResponse.storedItemCheck(parentID: "B", revision: "R2"))]),
				CleanupCase(name: "no revision", responses: [itemCheck("F", body: GoogleDriveMockResponse.storedItemCheck(parentID: "B", revision: nil))]),
				CleanupCase(name: "no answer about the file", responses: [itemCheck("F", body: "{}")])
			]
		}

		/// The cleanup of the new folder `N`, which was created in `B`. A folder has no revision, so a listing has to show that it is empty, because the deletion would take its items with it.
		private static var folderCleanupCases: [CleanupCase] {
			let unmoved = itemCheck("N", body: GoogleDriveMockResponse.storedItemCheck(parentID: "B", revision: nil, isFolder: true))
			let listing: (String) -> MockResponse = { body in
				{ request in
					guard request.url?.path == "/drive/v3/files", try URLProtocolMock.queryParameter("q", of: request) == "'N' in parents", try URLProtocolMock.queryParameter("fields", of: request) == "nextPageToken,files(id)" else {
						throw URLProtocolMockError.unexpectedRequest
					}
					return try URLProtocolMock.handler(body: body)(request)
				}
			}
			let deleted = URLProtocolMock.handler(statusCode: 204)
			return [
				CleanupCase(name: "empty", responses: [unmoved, listing(emptyFolder)], deletion: ("N", deleted)),
				CleanupCase(name: "Drive is too busy for the deletion", responses: [unmoved, listing(emptyFolder)], deletion: ("N", URLProtocolMock.handler(statusCode: 503))),
				CleanupCase(name: "filled", responses: [unmoved, listing(#"{"files":[{"id":"C"}]}"#)]),
				CleanupCase(name: "empty page before another one", responses: [unmoved, listing(#"{"files":[],"nextPageToken":"next"}"#)]),
				CleanupCase(name: "no answer about its items", responses: [unmoved, listing("{}")]),
				CleanupCase(name: "failed listing", responses: [unmoved, forbidden]),
				CleanupCase(name: "moved out", responses: [itemCheck("N", body: GoogleDriveMockResponse.storedItemCheck(parentID: "Q", revision: nil, isFolder: true))]),
				CleanupCase(name: "no type", responses: [itemCheck("N", body: #"{"parents":["B"]}"#)]),
				CleanupCase(name: "no answer about the folder", responses: [itemCheck("N", body: "{}")])
			]
		}

		private static var forbidden: MockResponse {
			return URLProtocolMock.handler(statusCode: 403, body: GoogleDriveMockResponse.error(status: 403, reason: "insufficientFilePermissions"))
		}

		private static func itemCheck(_ itemID: String, body: String) -> MockResponse {
			return { request in
				guard request.httpMethod == "GET", request.url?.path == "/drive/v3/files/\(itemID)", try URLProtocolMock.queryParameter("fields", of: request) == "headRevisionId,mimeType,parents" else {
					throw URLProtocolMockError.unexpectedRequest
				}
				return try URLProtocolMock.handler(body: body)(request)
			}
		}

		/// Expects the error of the case from a mutation in `/a/b`, without a further request, which could be a deletion whose failure isn't thrown, and then that the same mutation looks up `/a` and `/a/b` again, finds `b` gone and changes nothing.
		private func expectFailureAndUncachedPath(of testCase: FolderCheckCase, after preparation: [MockResponse], mutation: () async throws -> Void) async throws {
			let deletions = RequestRecorder()
			let deletion: [MockResponse] = testCase.deletion.map { _, response in
				[{ request in
					deletions.record(request)
					return try response(request)
				}]
			} ?? []
			URLProtocolMock.requestHandler = nestedFolderLookups() + preparation + testCase.responses + deletion + [URLProtocolMock.handler(statusCode: 204)]
			let error = try await #require(throws: (any Error).self, "\(testCase.name)") { try await mutation() }
			#expect(String(describing: testCase.expectedError) == String(describing: error), "\(testCase.name)")
			#expect(deletions.requests.map { [$0.httpMethod, $0.url?.path] } == (testCase.deletion.map { [["DELETE", "/drive/v3/files/\($0.itemID)"]] } ?? []), "\(testCase.name)")
			#expect(URLProtocolMock.requestHandler.count == 1, "\(testCase.name)")

			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: GoogleDriveMockResponse.files([GoogleDriveMockResponse.folder(id: "A", name: "a")]), onRequest: requests.record),
				URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder, onRequest: requests.record)
			]
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist, "\(testCase.name)") { try await mutation() }
			#expect(try requests.requests.map { try URLProtocolMock.queryParameter("q", of: $0) } == ["'root' in parents and name contains 'a' and trashed = false", "'A' in parents and name contains 'b' and trashed = false"], "\(testCase.name)")
		}

		private func lateMutationCase(_ kind: LateMutationKind) throws -> LateMutationCase {
			let entry: (String) -> String = { name in
				kind == .createFolder ? GoogleDriveMockResponse.folder(id: "L", name: name) : GoogleDriveMockResponse.file(id: "L", name: name)
			}
			let emptyFolder = URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.emptyFolder)
			let source = URLProtocolMock.handler(body: GoogleDriveMockResponse.files([entry("src")]))
			let mutationResponses: [LateMutationCase.Response] = switch kind {
			case .upload: [GoogleDriveMockResponse.session(), URLProtocolMock.handler(body: entry("new"))]
			case .createFolder, .move: [URLProtocolMock.handler(body: entry("new"))]
			}
			return try LateMutationCase(kind: kind, localURL: makeLocalFile(in: tmpDirURL), preparation: kind == .move ? [source, emptyFolder] : [emptyFolder], renameResponses: [URLProtocolMock.handler(body: GoogleDriveMockResponse.files([entry("new")])), emptyFolder, URLProtocolMock.handler(body: entry("moved"))], mutationResponses: mutationResponses)
		}

		/// Uploads a file to `/file.txt` that replaces only the revision `R1`.
		private func uploadVersion() async throws -> CloudItemMetadata {
			return try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/file.txt"), mode: .replaceVersion(CloudItemVersion("R1")), progress: nil, onTaskCreation: nil)
		}

		/// The responses of the name lookup and the version check of `/file.txt`, before its upload with the revision `R1`.
		private func versionUploadPreparation() -> [MockResponse] {
			return [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile), URLProtocolMock.handler(body: GoogleDriveMockResponse.v2Version(eTag: "E1", revision: "R1"))]
		}

		/// The responses of the name lookup and the metadata request of `/file.txt`, before its download.
		private func downloadPreparation() -> [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)] {
			return [URLProtocolMock.handler(body: GoogleDriveCloudProviderTests.rootWithFile), URLProtocolMock.handler(body: GoogleDriveMockResponse.file(id: "F", name: "file.txt"))]
		}

		private func makeDownloadURL() -> URL {
			return tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
		}

		/// The query of each lookup and the path of every other request.
		private static func queriesAndPaths(of requests: RequestRecorder) throws -> [String?] {
			return try requests.requests.map { try URLProtocolMock.queryParameter("q", of: $0) ?? $0.url?.path }
		}

		/// The paths of the requests that read an item by its identifier.
		private static func readPaths(of identifier: String, isDownload: Bool) -> [String] {
			return ["/drive/v3/files/\(identifier)"] + (isDownload ? ["/download/drive/v3/files/\(identifier)"] : [])
		}
	}
}

private typealias MockResponse = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)

private struct RefusalCase {
	let name: String
	/// The responses to the requests of the upload, of which the last one refuses it.
	let responses: [MockResponse]
}

/// The requests after the answer that the folder of a new item is in the trash.
private struct CleanupCase {
	let name: String
	let responses: [MockResponse]
	/// The item that the mutation deletes and the response, or `nil` if the item must stay.
	var deletion: (itemID: String, response: MockResponse)?
}

private struct FolderCheckCase {
	let name: String
	/// The responses to the requests between the lookups and the deletion.
	let responses: [MockResponse]
	/// The stored item that the mutation deletes and the response, or `nil` if the item must stay.
	var deletion: (itemID: String, response: MockResponse)?
	let expectedError: any Error
}

private struct UploadErrorCase {
	let name: String
	/// The responses to the requests after the upload's name lookup.
	let responses: [MockResponse]
	let expectedError: any Error
}

private struct GoogleDriveMutationCase {
	let name: String
	/// The responses to the requests before the mutation's request.
	let preparation: [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)]
	/// The response to the retry of the mutation's request.
	let success: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)
	let operation: @Sendable (GoogleDriveCloudProvider) async throws -> Void
}

private struct ShortcutTargetFailureCase {
	let name: String
	let response: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)
	/// How many attempts the client makes before it gives up.
	let attemptCount: Int
	let expectedError: Error
}
