//
//  DropboxCloudProviderTests.swift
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
	final class DropboxCloudProviderTests {
		private static let uploadSessionStart = #"{"session_id":"SESSION"}"#

		private let provider: DropboxCloudProvider
		private let tmpDirURL: URL

		init() throws {
			URLProtocolMock.requestHandler = []
			self.provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max)
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		@Test
		func throwsCancellationErrorInCancelledTask() async {
			await assertThrowsCancellationErrorInCancelledTask(provider)
		}

		// MARK: - Metadata and Listings

		@Test
		func fetchItemMetadataOfFileAndFolder() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt")),
				URLProtocolMock.handler(body: DropboxMockResponse.folder(name: "folder"))
			]

			let file = try await provider.fetchItemMetadata(at: CloudPath("/file.txt"))
			let folder = try await provider.fetchItemMetadata(at: CloudPath("/folder"))

			#expect(CloudItemMetadata(name: "file.txt", cloudPath: CloudPath("/file.txt"), itemType: .file, lastModifiedDate: DropboxDate.date(from: DropboxMockResponse.serverModified), size: 7, version: CloudItemVersion(DropboxMockResponse.rev)) == file)
			#expect(CloudItemMetadata(name: "folder", cloudPath: CloudPath("/folder"), itemType: .folder, lastModifiedDate: nil, size: nil) == folder)
		}

		@Test
		func fetchItemListConvertsEntriesAndReturnsCursorOnlyIfMore() async throws {
			let log = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: DropboxMockResponse.listing([DropboxMockResponse.file(name: "file.txt"), DropboxMockResponse.folder(name: "folder")], cursor: "NEXT", hasMore: true), onRequest: log.record),
				URLProtocolMock.handler(body: DropboxMockResponse.listing([], cursor: "LAST"), onRequest: log.record)
			]

			let firstPage = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)
			let lastPage = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: "NEXT")

			#expect([CloudPath("/file.txt"), CloudPath("/folder")] == firstPage.items.map(\.cloudPath))
			#expect(firstPage.items.map(\.itemType) == [.file, .folder])
			#expect(firstPage.items.map(\.version) == [CloudItemVersion(DropboxMockResponse.rev), nil])
			#expect(firstPage.nextPageToken == "NEXT")
			#expect(lastPage.items.isEmpty)
			#expect(lastPage.nextPageToken == nil)
			let firstArgument = try #require(log.requests.first?.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
			#expect((firstArgument["path"] as? String) == "")
			#expect((firstArgument["limit"] as? Int) == 2000)
		}

		@Test
		func listingSkipsNamesThatAreNoSinglePathComponent() async throws {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: DropboxMockResponse.listing([DropboxMockResponse.file(name: "a/b"), DropboxMockResponse.folder(name: ".."), DropboxMockResponse.file(name: "file.txt")]))]

			let itemList = try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil)

			#expect([CloudPath("/file.txt")] == itemList.items.map(\.cloudPath))
		}

		@Test
		func untaggedListingEntryThrows() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: DropboxMockResponse.listing([DropboxMockResponse.file(name: "file.txt", tagged: false)]))]

			await #expect(throws: DropboxError.unexpectedContent) { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: nil) }
		}

		@Test
		func malformedCursorIsPageTokenInvalid() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 400, body: "Error in call to API function \"files/list_folder/continue\": Invalid \"cursor\" parameter")]

			await #expect(throws: CloudProviderError.pageTokenInvalid) { try await provider.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: "invalidPageToken") }
		}

		// MARK: - Errors

		@Test
		func routeErrorsAreConverted() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			let localTargetURL = tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory)
			let cases: [ErrorCase] = [
				ErrorCase(summary: "path/not_found/..", expectedError: CloudProviderError.itemNotFound) { _ = try await $0.fetchItemMetadata(at: CloudPath("/missing")) },
				ErrorCase(summary: "path/not_folder/..", expectedError: CloudProviderError.itemTypeMismatch) { _ = try await $0.fetchItemList(forFolderAt: CloudPath("/file.txt"), withPageToken: nil) },
				ErrorCase(summary: "reset/..", expectedError: CloudProviderError.pageTokenInvalid) { _ = try await $0.fetchItemList(forFolderAt: CloudPath("/"), withPageToken: "OLD") },
				ErrorCase(summary: "path/not_file/..", expectedError: CloudProviderError.itemTypeMismatch) { _ = try await $0.downloadFile(from: CloudPath("/folder"), to: localTargetURL, progress: nil, onTaskCreation: nil) },
				ErrorCase(summary: "path/conflict/file/..", expectedError: CloudProviderError.itemAlreadyExists) { _ = try await $0.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) },
				ErrorCase(summary: "path/insufficient_space/..", expectedError: CloudProviderError.quotaInsufficient) { _ = try await $0.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil) },
				ErrorCase(summary: "path/conflict/folder/..", expectedError: CloudProviderError.itemAlreadyExists) { try await $0.createFolder(at: CloudPath("/folder")) },
				ErrorCase(summary: "path/insufficient_space/..", expectedError: CloudProviderError.quotaInsufficient) { try await $0.createFolder(at: CloudPath("/folder")) },
				ErrorCase(summary: "path_lookup/not_found/..", expectedError: CloudProviderError.itemNotFound) { try await $0.deleteFile(at: CloudPath("/file.txt")) },
				ErrorCase(summary: "path_write/conflict/..", expectedError: CloudProviderError.itemAlreadyExists) { try await $0.deleteFolder(at: CloudPath("/folder")) },
				ErrorCase(summary: "path_write/insufficient_space/..", expectedError: CloudProviderError.quotaInsufficient) { try await $0.deleteFile(at: CloudPath("/file.txt")) },
				ErrorCase(summary: "from_lookup/not_found/..", expectedError: CloudProviderError.itemNotFound) { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt")) },
				ErrorCase(summary: "from_lookup/not_folder/..", expectedError: CloudProviderError.itemTypeMismatch) { try await $0.moveFolder(from: CloudPath("/file.txt"), to: CloudPath("/renamed")) },
				ErrorCase(summary: "from_write/conflict/..", expectedError: CloudProviderError.itemAlreadyExists) { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt")) },
				ErrorCase(summary: "to/conflict/file/..", expectedError: CloudProviderError.itemAlreadyExists) { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt")) },
				ErrorCase(summary: "to/insufficient_space/..", expectedError: CloudProviderError.quotaInsufficient) { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt")) },
				ErrorCase(summary: "insufficient_quota/..", expectedError: CloudProviderError.quotaInsufficient) { try await $0.moveFolder(from: CloudPath("/folder"), to: CloudPath("/renamed")) },
				ErrorCase(summary: "path/malformed_path/..", expectedError: DropboxError.apiError(statusCode: 409, summary: "path/malformed_path/..")) { _ = try await $0.fetchItemMetadata(at: CloudPath("/file.txt")) }
			]
			for errorCase in cases {
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 409, body: DropboxMockResponse.error(errorCase.summary))]

				let error = try await #require(throws: (any Error).self, "\(errorCase.summary)") { try await errorCase.operation(provider) }
				#expect(String(describing: errorCase.expectedError) == String(describing: error), "\(errorCase.summary)")
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(errorCase.summary)")
			}
		}

		/// `itemAlreadyExists` would tell the caller that Dropbox stored nothing.
		@Test
		func uploadMeetingItsOwnFileAfterServerErrorIsNotItemAlreadyExists() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 503), URLProtocolMock.handler(statusCode: 409, body: DropboxMockResponse.error("path/conflict/file/.."))]

			await #expect(throws: DropboxError.apiError(statusCode: 503, summary: nil)) { try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// A vault creates a directory's parent this way after it wrote the folder's reference, so a failure would leave the reference without a directory.
		@Test
		func folderCreatedDespiteServerErrorSatisfiesCreateFolderIfMissing() async throws {
			let log = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(statusCode: 503, onRequest: log.record),
				URLProtocolMock.handler(statusCode: 409, body: DropboxMockResponse.error("path/conflict/folder/.."), onRequest: log.record),
				URLProtocolMock.handler(body: DropboxMockResponse.folder(name: "folder"), onRequest: log.record)
			]

			try await provider.createFolderIfMissing(at: CloudPath("/folder"))

			#expect(log.requests.map { $0.url?.path } == ["/2/files/create_folder_v2", "/2/files/create_folder_v2", "/2/files/get_metadata"])
		}

		@Test
		func rejectedTokenIsUnauthorized() async {
			URLProtocolMock.requestHandler = Array(repeating: URLProtocolMock.handler(statusCode: 401, body: DropboxMockResponse.error("invalid_access_token/..")), count: 2)

			await #expect(throws: CloudProviderError.unauthorized) { try await provider.fetchItemMetadata(at: CloudPath("/file.txt")) }
		}

		@Test
		func suspendedAccountIsNotUnauthorized() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 401, body: DropboxMockResponse.error("user_suspended/.."))]

			await #expect(throws: DropboxError.apiError(statusCode: 401, summary: "user_suspended/..")) { try await provider.fetchItemMetadata(at: CloudPath("/file.txt")) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func missingParentFolderThrowsWithoutWriting() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			let operations: [(name: String, operation: @Sendable (DropboxCloudProvider) async throws -> Void)] = [
				("upload", { _ = try await $0.uploadFile(from: localURL, to: CloudPath("/missing/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }),
				("create folder", { try await $0.createFolder(at: CloudPath("/missing/folder")) }),
				("move", { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/missing/file.txt")) })
			]
			for (name, operation) in operations {
				let log = RequestRecorder()
				URLProtocolMock.requestHandler = [
					URLProtocolMock.handler(statusCode: 409, body: DropboxMockResponse.error("path/not_found/.."), onRequest: log.record),
					URLProtocolMock.handler(body: "{}", onRequest: log.record)
				]

				await #expect(throws: CloudProviderError.parentFolderDoesNotExist, "\(name)") { try await operation(provider) }
				#expect(log.requests.map { $0.url?.path } == ["/2/files/get_metadata"], "\(name)")
			}
		}

		/// Dropbox deletes and moves either type, so the wrong-type cases don't apply. Whether Dropbox answers a lookup below a file with `not_found` or `not_folder` is unknown, so the case below a file mid-path runs with both.
		@Test
		func mutationChecksFollowTheSharedContract() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			let fileParent = DropboxCloudProviderTests.response(to: "/2/files/get_metadata", path: "/file.txt", body: DropboxMockResponse.file(name: "file.txt"))
			let cases = MutationGuardCases.make(localURL: localURL) { kind in
				switch kind {
				case .deleteFileOfFolder, .deleteFolderOfFile, .moveFileOfFolder, .moveFolderOfFile:
					return nil
				case .createFolderInFile, .uploadFileIntoFile, .moveFileIntoFile, .moveFolderIntoFile:
					return [fileParent]
				case .createFolderBelowFileMidPath:
					return [DropboxCloudProviderTests.response(to: "/2/files/get_metadata", path: "/file.txt/x", statusCode: 409, body: DropboxMockResponse.error("path/not_found/.."))]
				case .missingSourceOntoExistingTarget:
					return [DropboxCloudProviderTests.response(to: "/2/files/move_v2", statusCode: 409, body: DropboxMockResponse.error("from_lookup/not_found/.."))]
				case .missingSourceIntoMissingParent:
					return [DropboxCloudProviderTests.response(to: "/2/files/get_metadata", path: "/missing", statusCode: 409, body: DropboxMockResponse.error("path/not_found/.."))]
				case .createFolderAtRoot, .uploadFileToRoot, .moveFileToRoot, .moveFolderToRoot, .deleteFileOfRoot, .deleteFolderOfRoot, .moveFileOfRoot, .moveFolderOfRoot:
					return []
				}
			}
			let notFolderCases = MutationGuardCases.make(localURL: localURL) { kind in
				kind == .createFolderBelowFileMidPath ? [DropboxCloudProviderTests.response(to: "/2/files/get_metadata", path: "/file.txt/x", statusCode: 409, body: DropboxMockResponse.error("path/not_folder/.."))] : nil
			}
			try await MutationGuardCases.expectErrorsConsumingAllResponses(cases + notFolderCases) { DropboxCloudProvider(client: .mocked(), maxPageSize: .max) }
		}

		@Test
		func unresolvablePathsThrowWithoutRequest() async throws {
			let cases = try MutationGuardCases.makeInvalidPathCases(localURL: makeLocalFile(in: tmpDirURL), downloadURL: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), paths: MutationGuardCases.unresolvablePaths())
			try await MutationGuardCases.expectErrorsConsumingAllResponses(cases) { DropboxCloudProvider(client: .mocked(), maxPageSize: .max) }
		}

		@Test
		func cancelledMutationsStillFinishTheirRequests() async throws {
			let operations: [(name: String, operation: @Sendable (DropboxCloudProvider) async throws -> Void)] = [
				("create folder", { try await $0.createFolder(at: CloudPath("/folder")) }),
				("delete file", { try await $0.deleteFile(at: CloudPath("/file.txt")) }),
				("delete folder", { try await $0.deleteFolder(at: CloudPath("/folder")) }),
				("move file", { try await $0.moveFile(from: CloudPath("/file.txt"), to: CloudPath("/renamed.txt")) }),
				("move folder", { try await $0.moveFolder(from: CloudPath("/folder"), to: CloudPath("/renamed")) })
			]
			for (name, operation) in operations {
				let provider: DropboxCloudProvider = provider
				let canceller = TaskCanceller<Void>()
				URLProtocolMock.requestHandler = [
					URLProtocolMock.handler(statusCode: 503, onRequest: { _ in
						canceller.cancel()
					}),
					URLProtocolMock.handler(body: "{}")
				]

				let task = canceller.start {
					try await operation(provider)
				}

				try await cancellingValue(of: task)
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(name)")
			}
		}

		// MARK: - Transfers

		@Test
		func downloadAwaitsOnTaskCreationBeforeResumingTask() async throws {
			let provider: DropboxCloudProvider = provider
			let localURL = tmpDirURL.appending(component: "file.txt", directoryHint: .notDirectory)
			let probe = OnTaskCreationProbe()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: "content", headerFields: ["Dropbox-API-Result": DropboxMockResponse.file(name: "file.txt", tagged: false)], onRequest: { _ in probe.expectOnTaskCreationReturned() })]

			let metadata = try await cancellingValue(of: Task {
				try await provider.downloadFile(from: CloudPath("/file.txt"), to: localURL, progress: nil, onTaskCreation: probe.onTaskCreation())
			})

			probe.expectAwaited()
			#expect(try Data("content".utf8) == Data(contentsOf: localURL))
			#expect(CloudItemMetadata(name: "file.txt", cloudPath: CloudPath("/file.txt"), itemType: .file, lastModifiedDate: DropboxDate.date(from: DropboxMockResponse.serverModified), size: 7, version: CloudItemVersion(DropboxMockResponse.rev)) == metadata)
		}

		@Test
		func uploadAwaitsOnTaskCreationBeforeResumingTask() async throws {
			let provider: DropboxCloudProvider = provider
			let localURL = try makeLocalFile(in: tmpDirURL)
			let probe = OnTaskCreationProbe()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", tagged: false), onRequest: { _ in probe.expectOnTaskCreationReturned() })]

			let metadata = try await cancellingValue(of: Task {
				try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: probe.onTaskCreation())
			})

			probe.expectAwaited()
			#expect(CloudItemMetadata(name: "file.txt", cloudPath: CloudPath("/file.txt"), itemType: .file, lastModifiedDate: DropboxDate.date(from: DropboxMockResponse.serverModified), size: 7) == metadata)
		}

		@Test
		func cancellationDuringOnTaskCreationSendsNoTransfer() async throws {
			let provider: DropboxCloudProvider = provider
			let localURL = try makeLocalFile(in: tmpDirURL)
			let downloadURL = tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: "content")]

			await expectCancelledBeforeResume {
				try await provider.downloadFile(from: CloudPath("/file.txt"), to: downloadURL, progress: nil, onTaskCreation: cancellingOnTaskCreation())
			}
			await expectCancelledBeforeResume {
				try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: cancellingOnTaskCreation())
			}
			#expect(!FileManager.default.fileExists(atPath: downloadURL.path))
		}

		@Test
		func transfersReportBytesOfTask() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			let downloadURL = tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory)
			let transfers = [
				TransferCase(name: "download", response: URLProtocolMock.handler(body: "content", headerFields: ["Content-Length": "7", "Dropbox-API-Result": DropboxMockResponse.file(name: "file.txt", tagged: false)])) { provider, progress in
					_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: downloadURL, progress: progress, onTaskCreation: nil)
				},
				TransferCase(name: "upload", response: URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", tagged: false))) { provider, progress in
					_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: progress, onTaskCreation: nil)
				}
			]
			for transfer in transfers {
				let name = transfer.name
				let progress = Progress(totalUnitCount: 1)
				let fractions = OSAllocatedUnfairLock(initialState: [Double]())
				let provider = DropboxCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)), maxPageSize: .max)
				URLProtocolMock.requestHandler = [transfer.response]

				try await transfer.operation(provider, progress)

				assertTransferProgress(fractions.withLock { $0 }, "\(name)")
			}
		}

		/// Each attempt adds the progress of its task, so a retry takes half of the transfer's share instead of pushing it past complete.
		@Test
		func retriedDownloadSharesProgressWithFirstAttempt() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let fractionAtRetry = OSAllocatedUnfairLock<Double?>(initialState: nil)
			let provider = DropboxCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)), maxPageSize: .max)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(statusCode: 503, body: "content", headerFields: ["Content-Length": "7"]),
				URLProtocolMock.handler(body: "content", headerFields: ["Content-Length": "7", "Dropbox-API-Result": DropboxMockResponse.file(name: "file.txt", tagged: false)], onRequest: { _ in
					fractionAtRetry.withLock { $0 = progress.fractionCompleted }
				})
			]

			_ = try await provider.downloadFile(from: CloudPath("/file.txt"), to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: progress, onTaskCreation: nil)

			try assertRetryHalvesProgress(fractions.withLock { $0 }, fractionAtRetry: fractionAtRetry.withLock { $0 })
		}

		@Test
		func writeModeFollowsUploadMode() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			let largeLocalURL = try makeLocalFile(in: tmpDirURL, content: "0123456789")
			let provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 16)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt"))]
			let version = try #require(await provider.fetchItemMetadata(at: CloudPath("/file.txt")).version)
			let cases: [(mode: CloudUploadMode, expectedMode: NSObject)] = [
				(.createOnly, "add" as NSString),
				(.replace, "overwrite" as NSString),
				(.replaceVersion(version), [".tag": "update", "update": DropboxMockResponse.rev] as NSDictionary)
			]
			for (mode, expectedMode) in cases {
				let recorder = RequestRecorder()
				URLProtocolMock.requestHandler = [
					URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", tagged: false), onRequest: recorder.record),
					URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart),
					URLProtocolMock.handler(body: "null"),
					URLProtocolMock.handler(body: DropboxMockResponse.file(name: "large.txt", size: 10, tagged: false), onRequest: recorder.record)
				]

				let metadata = try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: mode, progress: nil, onTaskCreation: nil)
				let largeMetadata = try await provider.uploadFile(from: largeLocalURL, to: CloudPath("/large.txt"), mode: mode, progress: nil, onTaskCreation: nil)

				let requests = recorder.requests
				#expect(requests.map { $0.url?.path } == ["/2/files/upload", "/2/files/upload_session/finish"])
				#expect(try expectedMode == (#require(requests.first.flatMap(DropboxCloudProviderTests.argument))["mode"] as? NSObject))
				#expect(try expectedMode == ((#require(requests.last.flatMap(DropboxCloudProviderTests.argument))["commit"] as? [String: Any])?["mode"] as? NSObject))
				#expect(metadata.version == nil)
				#expect(largeMetadata.version == nil)
			}
		}

		/// Dropbox gives the same answer for another version, for a deleted file, and after a 5xx for a request whose earlier attempt it applied.
		@Test(arguments: [false, true], [false, true])
		func refusedUploadOfVersionThrowsItemAlreadyExists(isLarge: Bool, isAfterServerError: Bool) async throws {
			let provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max, uploadSessionThreshold: isLarge ? 10 : 11, uploadSessionChunkLength: 16)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789")
			URLProtocolMock.requestHandler = (isLarge ? [URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart), URLProtocolMock.handler(body: "null")] : [])
				+ (isAfterServerError ? [URLProtocolMock.handler(statusCode: 503)] : [])
				+ [URLProtocolMock.handler(statusCode: 409, body: DropboxMockResponse.error("path/conflict/file/.."))]

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .replaceVersion(CloudItemVersion(DropboxMockResponse.rev)), progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func uploadThroughSymbolicLinkSendsTarget() async throws {
			let linkURL = tmpDirURL.appending(component: "link.txt", directoryHint: .notDirectory)
			try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: makeLocalFile(in: tmpDirURL))
			let recorder = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", tagged: false), onRequest: recorder.record)]

			_ = try await provider.uploadFile(from: linkURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)

			#expect(recorder.requests.map(\.httpBody) == [Data("content".utf8)])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Upload Sessions

		@Test
		func largeUploadAppendsChunksFromFilesAndFinishes() async throws {
			let appendTasks = OSAllocatedUnfairLock(initialState: [(isUploadTask: Bool, hasBody: Bool)]())
			let hooks = SplitURLSession.Hooks(willProcessCompletion: { task in
				if task.originalRequest?.url?.path == "/2/files/upload_session/append_v2" {
					appendTasks.withLock { $0.append((task is URLSessionUploadTask, task.originalRequest?.httpBody != nil)) }
				}
			})
			let provider = DropboxCloudProvider(client: .mocked(hooks: hooks), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 4)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789")
			let temporaryFiles = try uuidNamedTemporaryFiles()
			let log = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart, onRequest: log.record)]
				+ Array(repeating: URLProtocolMock.handler(body: "null", onRequest: log.record), count: 3)
				+ [URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", size: 10, tagged: false), onRequest: log.record)]

			let metadata = try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)

			#expect(metadata.size == 10)
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
			let requests = log.requests
			#expect(requests.map { $0.url?.lastPathComponent } == ["start", "append_v2", "append_v2", "append_v2", "finish"])
			#expect(try requests[1 ... 3].map(DropboxCloudProviderTests.appendOffset) == [0, 4, 8])
			#expect(requests[1 ... 3].map { String(bytes: $0.httpBody ?? Data(), encoding: .utf8) } == ["0123", "4567", "89"])
			let finishArgument = try #require(DropboxCloudProviderTests.argument(of: requests[4]))
			#expect(((finishArgument["cursor"] as? [String: Any])?["offset"] as? Int) == 10)
			#expect(((finishArgument["commit"] as? [String: Any])?["path"] as? String) == "/file.txt")
			let tasks = appendTasks.withLock { $0 }
			#expect(tasks.count == 3)
			#expect(tasks.allSatisfy { $0.isUploadTask && !$0.hasBody })
		}

		@Test
		func incorrectOffsetContinuesFromCorrectOffset() async throws {
			let provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 4)
			let log = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart),
				URLProtocolMock.handler(statusCode: 409, body: DropboxCloudProviderTests.incorrectOffset(8), onRequest: log.record),
				URLProtocolMock.handler(body: "null", onRequest: log.record),
				URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", size: 10, tagged: false))
			]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "0123456789"), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)

			#expect(try log.requests.map(DropboxCloudProviderTests.appendOffset) == [0, 8])
			#expect(log.requests.map { String(bytes: $0.httpBody ?? Data(), encoding: .utf8) } == ["0123", "89"])
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Each append's response is lost, so its repeat is answered with the offset after the chunk.
		@Test
		func lostAppendResponsesComplete() async throws {
			let sleeps = SleepRecorder()
			let provider = DropboxCloudProvider(client: .mocked(sleeps: sleeps), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 4)
			let lostResponse: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?) = { _ in
				throw URLError(.networkConnectionLost)
			}
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart)]
				+ [4, 8, 12, 16].flatMap { correctOffset in
					[lostResponse, URLProtocolMock.handler(statusCode: 409, body: DropboxCloudProviderTests.incorrectOffset(correctOffset))]
				}
				+ [URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", size: 16, tagged: false))]

			let metadata = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "0123456789ABCDEF"), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)

			#expect(metadata.size == 16)
			#expect(sleeps.durations.count == 4)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func uploadGivesUpWhenDropboxStopsConfirmingProgress() async throws {
			let accepted = URLProtocolMock.handler(body: "null")
			let rewound = URLProtocolMock.handler(statusCode: 409, body: DropboxCloudProviderTests.incorrectOffset(0))
			let cases: [(name: String, appends: [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)])] = [
				("stuck", Array(repeating: rewound, count: 4)),
				("rewinding every third request", Array(repeating: [accepted, accepted, rewound], count: 4).flatMap(\.self))
			]
			for (name, appends) in cases {
				let provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 4)
				let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789ABCDEF")
				let temporaryFiles = try uuidNamedTemporaryFiles()
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart)] + appends + [URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", size: 16, tagged: false))]

				await #expect(throws: DropboxError.unexpectedContent, "\(name)") { try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
				#expect(URLProtocolMock.requestHandler.count == 1, "\(name)")
				#expect(try temporaryFiles == uuidNamedTemporaryFiles(), "\(name)")
			}
		}

		@Test
		func correctOffsetOutsideFileThrows() async {
			for correctOffset in [-1, 17] {
				let provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 4)
				URLProtocolMock.requestHandler = [
					URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart),
					URLProtocolMock.handler(statusCode: 409, body: DropboxCloudProviderTests.incorrectOffset(correctOffset)),
					URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", size: 16, tagged: false))
				]

				await #expect(throws: DropboxError.unexpectedContent, "\(correctOffset)") { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "0123456789ABCDEF"), to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
				#expect(URLProtocolMock.requestHandler.count == 1, "\(correctOffset)")
			}
		}

		/// The file is truncated within its second chunk, which is therefore never appended short.
		@Test
		func fileThatGetsShorterDuringUploadThrows() async throws {
			let provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 4)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789ABCDEF")
			let temporaryFiles = try uuidNamedTemporaryFiles()
			let log = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart),
				URLProtocolMock.handler(body: "null", onRequest: { request in
					log.record(request)
					try? truncateLocalFile(at: localURL, toLength: 6)
				}),
				URLProtocolMock.handler(body: "null", onRequest: log.record),
				URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", size: 16, tagged: false), onRequest: log.record)
			]

			await #expect(throws: CloudProviderError.uploadSourceSizeMismatch) {
				try await cancellingValue(of: Task {
					try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)
				})
			}
			#expect(log.requests.map { $0.url?.lastPathComponent } == ["append_v2"])
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
		}

		/// The file grows during the upload, so its last chunk isn't appended and the upload isn't finished with its first bytes.
		@Test
		func fileThatGrowsDuringUploadThrows() async throws {
			let provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 4)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789ABCDEF")
			let temporaryFiles = try uuidNamedTemporaryFiles()
			let log = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart),
				URLProtocolMock.handler(body: "null", onRequest: log.record),
				URLProtocolMock.handler(body: "null", onRequest: log.record),
				URLProtocolMock.handler(body: "null", onRequest: { request in
					log.record(request)
					try? appendToLocalFile(at: localURL, content: "G")
				}),
				URLProtocolMock.handler(body: "null", onRequest: log.record),
				URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", size: 16, tagged: false), onRequest: log.record)
			]

			await #expect(throws: CloudProviderError.uploadSourceSizeMismatch) {
				try await cancellingValue(of: Task {
					try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)
				})
			}
			let requests = log.requests
			#expect(requests.map { $0.url?.lastPathComponent } == ["append_v2", "append_v2", "append_v2"])
			#expect(try requests.map(DropboxCloudProviderTests.appendOffset) == [0, 4, 8])
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
		}

		@Test
		func uploadSessionReportsBytesOfAppends() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let provider = DropboxCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 4)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart)]
				+ Array(repeating: URLProtocolMock.handler(body: "null"), count: 3)
				+ [URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", size: 10, tagged: false))]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "0123456789"), to: CloudPath("/file.txt"), mode: .createOnly, progress: progress, onTaskCreation: nil)

			assertTransferProgress(fractions.withLock { $0 }, parts: [(4, 10), (4, 10), (2, 10)])
		}

		/// Bytes sent again after a corrected offset count on top of those sent so far, so the progress never completes before the last append.
		@Test
		func uploadSessionProgressCountsBytesSentAgain() async throws {
			let progress = Progress(totalUnitCount: 1)
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			let provider = DropboxCloudProvider(client: .mocked(hooks: SplitURLSession.Hooks.recordingTransferProgress(of: progress, into: fractions)), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 4)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart),
				URLProtocolMock.handler(body: "null"),
				URLProtocolMock.handler(statusCode: 409, body: DropboxCloudProviderTests.incorrectOffset(2)),
				URLProtocolMock.handler(body: "null"),
				URLProtocolMock.handler(body: "null"),
				URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", size: 10, tagged: false))
			]

			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "0123456789"), to: CloudPath("/file.txt"), mode: .createOnly, progress: progress, onTaskCreation: nil)

			// 16 bytes are sent in all: 0..<8, and 2..<10 again.
			assertTransferProgress(fractions.withLock { $0 }, parts: [(4, 10), (4, 10), (4, 16), (4, 16)])
		}

		@Test
		func cancellationBeforeFinishStopsUploadSession() async throws {
			let provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 8)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789")
			let canceller = TaskCanceller<CloudItemMetadata>()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart),
				URLProtocolMock.handler(body: "null"),
				URLProtocolMock.handler(body: "null", onRequest: { _ in
					canceller.cancel()
				}),
				URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", size: 10, tagged: false))
			]

			let task = canceller.start {
				return try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		/// The finish is the commit point, so it runs with its retries also if the task is cancelled during its first attempt.
		@Test
		func cancelledUploadSessionStillFinishes() async throws {
			let provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max, uploadSessionThreshold: 10, uploadSessionChunkLength: 16)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789")
			let canceller = TaskCanceller<CloudItemMetadata>()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: DropboxCloudProviderTests.uploadSessionStart),
				URLProtocolMock.handler(body: "null"),
				URLProtocolMock.handler(statusCode: 503, onRequest: { _ in
					canceller.cancel()
				}),
				URLProtocolMock.handler(body: DropboxMockResponse.file(name: "file.txt", size: 10, tagged: false))
			]

			let task = canceller.start {
				return try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)
			}

			let metadata = try await cancellingValue(of: task)
			#expect(metadata.size == 10)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Folders Deleted During Uploads

		/// Dropbox creates a folder again that is deleted during an upload. The new folder has another ID. Only the unchanged upload may be deleted, with the new folder if that holds nothing else, once and without a retry. With `.replace`, the upload stays next to other items, because it can have replaced another client's file. A failed deletion isn't thrown, so the last response shows whether the upload sent one more request.
		@Test(arguments: [false, true])
		func uploadChecksItsFolderAfterTransfer(isLarge: Bool) async throws {
			let file = DropboxMockResponse.file(name: "file.txt")
			let otherFile = DropboxMockResponse.file(name: "other.txt")
			let newFolder = DropboxCloudProviderTests.folderLookup(id: "id:NEW")
			let listing: ([String], Bool) -> MockResponse = { DropboxCloudProviderTests.response(to: "/2/files/list_folder", path: "id:NEW", body: DropboxMockResponse.listing($0, hasMore: $1)) }
			let gone = DropboxMockResponse.error("path/not_found/..")
			let lostConnection: MockResponse = { _ in throw URLError(.networkConnectionLost) }
			let cases = [
				FolderCheckCase(name: "same folder", responses: [DropboxCloudProviderTests.folderLookup(id: "id:OLD")], expectedError: nil),
				FolderCheckCase(name: "folder that holds only the upload", responses: [newFolder, listing([file], false)], deletedPath: "id:NEW", expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "folder that holds another file", responses: [newFolder, listing([otherFile, file], false)], deletedPath: "id:file.txt", keepsReplacedFile: true, expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "folder with a further page", responses: [newFolder, listing([file], true)], deletedPath: "id:file.txt", keepsReplacedFile: true, expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "folder that doesn't list the upload", responses: [newFolder, listing([otherFile], false)], expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "folder whose file was changed", responses: [newFolder, listing([DropboxMockResponse.file(name: "file.txt", rev: "fedcba9876543210")], false)], expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "listing without IDs", responses: [newFolder, listing([#"{".tag":"file","name":"file.txt","rev":"\#(DropboxMockResponse.rev)"}"#], false)], expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "failed listing", responses: [newFolder, DropboxCloudProviderTests.response(to: "/2/files/list_folder", path: "id:NEW", statusCode: 409, body: gone)], expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "failed deletion", responses: [newFolder, listing([file], false)], deletedPath: "id:NEW", deletionResponse: URLProtocolMock.handler(statusCode: 409, body: DropboxMockResponse.error("path_lookup/not_found/..")), expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "deletion that Dropbox is too busy for", responses: [newFolder, listing([file], false)], deletedPath: "id:NEW", deletionResponse: URLProtocolMock.handler(statusCode: 429), expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "missing folder", responses: [DropboxCloudProviderTests.response(to: "/2/files/get_metadata", path: "/folder", statusCode: 409, body: gone)], expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "file in place of the folder", responses: [DropboxCloudProviderTests.response(to: "/2/files/get_metadata", path: "/folder", body: DropboxMockResponse.file(name: "folder"))], expectedError: CloudProviderError.parentFolderDoesNotExist),
				FolderCheckCase(name: "folder without an ID", responses: [DropboxCloudProviderTests.response(to: "/2/files/get_metadata", path: "/folder", body: #"{".tag":"folder","name":"folder"}"#)], expectedError: DropboxError.unexpectedContent),
				FolderCheckCase(name: "lost connection", responses: Array(repeating: lostConnection, count: 5), expectedError: CloudProviderError.noInternetConnection)
			]
			let provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max, uploadSessionThreshold: isLarge ? 7 : 8, uploadSessionChunkLength: 16)
			let localURL = try makeLocalFile(in: tmpDirURL)
			for testCase in cases {
				for mode in [CloudUploadMode.createOnly, .replace] {
					let deletedPath = mode == .replace && testCase.keepsReplacedFile ? nil : testCase.deletedPath
					let deletions = RequestRecorder()
					let deletionResponse: MockResponse = { request in
						deletions.record(request)
						return try testCase.deletionResponse(request)
					}
					URLProtocolMock.requestHandler = [DropboxCloudProviderTests.folderLookup(id: "id:OLD")] + DropboxCloudProviderTests.transferResponses(isLarge: isLarge) + testCase.responses + (deletedPath == nil ? [] : [deletionResponse]) + [URLProtocolMock.handler(body: "{}")]

					var thrownError: Error?
					do {
						_ = try await provider.uploadFile(from: localURL, to: CloudPath("/folder/file.txt"), mode: mode, progress: nil, onTaskCreation: nil)
					} catch {
						thrownError = error
					}

					#expect(String(describing: thrownError) == String(describing: testCase.expectedError), "\(testCase.name), \(mode)")
					#expect(deletions.requests.map(\.url?.path) == (deletedPath == nil ? [] : ["/2/files/delete_v2"]), "\(testCase.name), \(mode)")
					#expect(deletions.requests.map(DropboxCloudProviderTests.path(inBodyOf:)) == (deletedPath.map { [$0] } ?? []), "\(testCase.name), \(mode)")
					#expect(URLProtocolMock.requestHandler.count == 1, "\(testCase.name), \(mode)")
				}
			}
		}

		/// Without the ID, a folder that is created again couldn't be told from the checked one.
		@Test
		func uploadIntoFolderWithoutIDSendsNoTransfer() async {
			URLProtocolMock.requestHandler = [DropboxCloudProviderTests.response(to: "/2/files/get_metadata", path: "/folder", body: #"{".tag":"folder","name":"folder"}"#)] + DropboxCloudProviderTests.transferResponses(isLarge: false)

			await #expect(throws: DropboxError.unexpectedContent) { try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL), to: CloudPath("/folder/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test(arguments: [false, true])
		func uploadOfVersionOrToRootDoesNotCheckFolderAfterTransfer(isLarge: Bool) async throws {
			let provider = DropboxCloudProvider(client: .mocked(), maxPageSize: .max, uploadSessionThreshold: isLarge ? 7 : 8, uploadSessionChunkLength: 16)
			let localURL = try makeLocalFile(in: tmpDirURL)

			URLProtocolMock.requestHandler = [DropboxCloudProviderTests.folderLookup(id: "id:OLD")] + DropboxCloudProviderTests.transferResponses(isLarge: isLarge)
			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/folder/file.txt"), mode: .replaceVersion(CloudItemVersion(DropboxMockResponse.rev)), progress: nil, onTaskCreation: nil)
			#expect(URLProtocolMock.requestHandler.isEmpty)
			URLProtocolMock.requestHandler = DropboxCloudProviderTests.transferResponses(isLarge: isLarge)
			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file.txt"), mode: .replace, progress: nil, onTaskCreation: nil)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// The file is stored by then, so the check runs to its end with its retries, and the deletion follows.
		@Test
		func uploadCancelledDuringFolderCheckStillDeletesItsFile() async throws {
			let provider: DropboxCloudProvider = provider
			let localURL = try makeLocalFile(in: tmpDirURL)
			let canceller = TaskCanceller<CloudItemMetadata>()
			URLProtocolMock.requestHandler = [DropboxCloudProviderTests.folderLookup(id: "id:OLD")] + DropboxCloudProviderTests.transferResponses(isLarge: false) + [
				URLProtocolMock.handler(statusCode: 503, onRequest: { _ in
					canceller.cancel()
				}),
				DropboxCloudProviderTests.folderLookup(id: "id:NEW"),
				DropboxCloudProviderTests.response(to: "/2/files/list_folder", path: "id:NEW", body: DropboxMockResponse.listing([DropboxMockResponse.file(name: "file.txt")])),
				DropboxCloudProviderTests.response(to: "/2/files/delete_v2", path: "id:NEW", body: "{}")
			]

			let task = canceller.start {
				try await provider.uploadFile(from: localURL, to: CloudPath("/folder/file.txt"), mode: .createOnly, progress: nil, onTaskCreation: nil)
			}

			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await cancellingValue(of: task) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		// MARK: - Helpers

		/// Answers the metadata request of `/folder`.
		private static func folderLookup(id: String) -> MockResponse {
			return response(to: "/2/files/get_metadata", path: "/folder", body: DropboxMockResponse.folder(name: "folder", id: id))
		}

		/// The responses to the transfer of `file.txt`, for an upload session with one chunk if `isLarge`.
		private static func transferResponses(isLarge: Bool) -> [MockResponse] {
			let file = DropboxMockResponse.file(name: "file.txt", tagged: false)
			guard isLarge else {
				return [response(to: "/2/files/upload", body: file)]
			}
			return [response(to: "/2/files/upload_session/start", body: uploadSessionStart), response(to: "/2/files/upload_session/append_v2", body: "null"), response(to: "/2/files/upload_session/finish", body: file)]
		}

		private static func incorrectOffset(_ correctOffset: Int) -> String {
			return #"{"error_summary":"incorrect_offset/..","error":{".tag":"incorrect_offset","correct_offset":\#(correctOffset)}}"#
		}

		/// Answers a request to the route, with the path as its JSON argument's `path` if one is given, and fails any other request, so that a lookup of another path fails the test.
		private static func response(to route: String, path: String? = nil, statusCode: Int = 200, body: String) -> @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?) {
			let response = URLProtocolMock.handler(statusCode: statusCode, body: body)
			return { request in
				guard request.url?.path == route, path == nil || self.path(inBodyOf: request) == path else {
					throw URLProtocolMockError.unexpectedRequest
				}
				return try response(request)
			}
		}

		/// Returns the `path` of the request's JSON argument.
		private static func path(inBodyOf request: URLRequest) -> String? {
			let argument = try? JSONSerialization.jsonObject(with: URLProtocolMock.body(of: request)) as? [String: Any]
			return argument?["path"] as? String
		}

		private static func argument(of request: URLRequest) -> [String: Any]? {
			return request.value(forHTTPHeaderField: "Dropbox-API-Arg").flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
		}

		private static func appendOffset(of request: URLRequest) throws -> Int {
			return try #require((argument(of: request)?["cursor"] as? [String: Any])?["offset"] as? Int)
		}
	}
}

private typealias MockResponse = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)

private struct FolderCheckCase {
	let name: String
	/// The responses to the requests between the transfer and the deletion.
	let responses: [MockResponse]
	/// The ID that the upload deletes, or `nil` if everything must stay.
	var deletedPath: String?
	var deletionResponse: MockResponse = URLProtocolMock.handler(body: "{}")
	/// Whether an upload with `.replace` deletes nothing.
	var keepsReplacedFile = false
	/// `nil` if the upload succeeds.
	let expectedError: Error?
}

private struct TransferCase {
	let name: String
	let response: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)
	let operation: @Sendable (DropboxCloudProvider, Progress) async throws -> Void
}

private struct ErrorCase {
	let summary: String
	let expectedError: Error
	let operation: @Sendable (DropboxCloudProvider) async throws -> Void
}
