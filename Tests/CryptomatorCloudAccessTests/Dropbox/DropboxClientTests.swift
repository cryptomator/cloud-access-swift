//
//  DropboxClientTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Philipp Schmid on 10.06.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class DropboxClientTests {
		private let tokenSource: OAuthTokenSourceStub
		private let sleeps: SleepRecorder
		private let client: DropboxClient
		private let tmpDirURL: URL

		init() throws {
			URLProtocolMock.requestHandler = []
			self.tokenSource = OAuthTokenSourceStub()
			self.sleeps = SleepRecorder()
			self.client = DropboxClient.mocked(tokenSource: tokenSource, sleeps: sleeps)
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		// MARK: - Requests

		@Test
		func rpcRoutesSendJSONArguments() async throws {
			let client: DropboxClient = client
			let cases = [
				RouteCase(name: "metadata", response: DropboxMockResponse.file(name: "a.txt"), expectedRoute: "files/get_metadata", expectedArgument: ["path": "/a.txt", "include_media_info": false, "include_deleted": false, "include_has_explicit_shared_members": false]) {
					_ = try await client.metadata(path: "/a.txt")
				},
				RouteCase(name: "listing", response: DropboxMockResponse.listing([]), expectedRoute: "files/list_folder", expectedArgument: ["path": "", "limit": 100, "recursive": false, "include_mounted_folders": true, "include_non_downloadable_files": true]) {
					_ = try await client.listFolder(path: "", limit: 100)
				},
				RouteCase(name: "next page", response: DropboxMockResponse.listing([]), expectedRoute: "files/list_folder/continue", expectedArgument: ["cursor": "CURSOR"]) {
					_ = try await client.listFolderContinue(cursor: "CURSOR")
				},
				RouteCase(name: "create folder", response: "{}", expectedRoute: "files/create_folder_v2", expectedArgument: ["path": "/folder", "autorename": false]) {
					try await client.createFolder(path: "/folder")
				},
				RouteCase(name: "delete", response: "{}", expectedRoute: "files/delete_v2", expectedArgument: ["path": "/a.txt"]) {
					try await client.delete(path: "/a.txt")
				},
				RouteCase(name: "move", response: "{}", expectedRoute: "files/move_v2", expectedArgument: ["from_path": "/a.txt", "to_path": "/b.txt", "allow_shared_folder": false, "autorename": false, "allow_ownership_transfer": false]) {
					try await client.move(from: "/a.txt", to: "/b.txt")
				},
				RouteCase(name: "account", response: #"{"email":"user@example.com"}"#, expectedRoute: "users/get_current_account", expectedArgument: nil) {
					_ = try await client.currentAccount()
				}
			]
			for routeCase in cases {
				let log = RequestRecorder()
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: routeCase.response, onRequest: log.record)]

				try await routeCase.operation()

				let request = try #require(log.requests.first, "\(routeCase.name)")
				#expect(request.httpMethod == "POST", "\(routeCase.name)")
				#expect(request.url?.absoluteString == "https://api.dropboxapi.com/2/\(routeCase.expectedRoute)", "\(routeCase.name)")
				#expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json", "\(routeCase.name)")
				#expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer TOKEN", "\(routeCase.name)")
				#expect(request.value(forHTTPHeaderField: "Dropbox-API-Arg") == nil, "\(routeCase.name)")
				let body = try #require(request.httpBody, "\(routeCase.name)")
				if let expectedArgument = routeCase.expectedArgument {
					#expect(try (expectedArgument as NSDictionary) == (JSONSerialization.jsonObject(with: body) as? NSDictionary), "\(routeCase.name)")
				} else {
					#expect(String(data: body, encoding: .utf8) == "null", "\(routeCase.name)")
				}
			}
		}

		@Test
		func contentRoutesSendArgumentHeaders() async throws {
			let client: DropboxClient = client
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "file")
			let stagingURL = tmpDirURL.appending(component: "download", directoryHint: .notDirectory)
			let cases = [
				RouteCase(name: "download", response: "content", headerFields: ["Dropbox-API-Result": DropboxMockResponse.file(name: "a.txt", tagged: false)], expectedMethod: "GET", expectedRoute: "files/download", expectedArgument: ["path": "/a.txt"], expectedContentType: nil, expectedBody: nil) {
					_ = try await client.download(path: "/a.txt", to: stagingURL, progress: nil, onTaskCreation: nil)
				},
				RouteCase(name: "upload", response: DropboxMockResponse.file(name: "a.txt", tagged: false), expectedRoute: "files/upload", expectedArgument: ["path": "/a.txt", "mode": "overwrite", "autorename": false, "mute": false, "strict_conflict": true], expectedContentType: "application/octet-stream", expectedBody: "content") {
					_ = try await client.upload(from: fileURL, path: "/a.txt", mode: .overwrite, progress: nil, onTaskCreation: nil)
				},
				RouteCase(name: "upload of revision", response: DropboxMockResponse.file(name: "a.txt", tagged: false), expectedRoute: "files/upload", expectedArgument: ["path": "/a.txt", "mode": [".tag": "update", "update": "0123456789abcdef"], "autorename": false, "mute": false, "strict_conflict": true], expectedContentType: "application/octet-stream", expectedBody: "content") {
					_ = try await client.upload(from: fileURL, path: "/a.txt", mode: .update(rev: "0123456789abcdef"), progress: nil, onTaskCreation: nil)
				},
				RouteCase(name: "start", response: #"{"session_id":"SESSION"}"#, expectedRoute: "files/upload_session/start", expectedArgument: ["close": false], expectedContentType: "application/octet-stream", expectedBody: "") {
					let sessionID = try await client.startUploadSession()
					#expect(sessionID == "SESSION")
				},
				RouteCase(name: "append", response: "null", expectedRoute: "files/upload_session/append_v2", expectedArgument: ["cursor": ["session_id": "SESSION", "offset": 4], "close": false], expectedContentType: "application/octet-stream", expectedBody: "content") {
					let correctOffset = try await client.appendToUploadSession(sessionID: "SESSION", offset: 4, from: fileURL, progress: nil)
					#expect(correctOffset == nil)
				},
				RouteCase(name: "finish", response: DropboxMockResponse.file(name: "a.txt", tagged: false), expectedRoute: "files/upload_session/finish", expectedArgument: ["cursor": ["session_id": "SESSION", "offset": 11], "commit": ["path": "/a.txt", "mode": "add", "autorename": false, "mute": false, "strict_conflict": true]], expectedContentType: "application/octet-stream", expectedBody: "") {
					_ = try await client.finishUploadSession(sessionID: "SESSION", offset: 11, path: "/a.txt", mode: .add)
				}
			]
			for routeCase in cases {
				let log = RequestRecorder()
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: routeCase.response, headerFields: routeCase.headerFields, onRequest: log.record)]

				try await routeCase.operation()

				let request = try #require(log.requests.first, "\(routeCase.name)")
				#expect(routeCase.expectedMethod == request.httpMethod, "\(routeCase.name)")
				#expect(request.url?.absoluteString == "https://content.dropboxapi.com/2/\(routeCase.expectedRoute)", "\(routeCase.name)")
				#expect(routeCase.expectedContentType == request.value(forHTTPHeaderField: "Content-Type"), "\(routeCase.name)")
				let argument = try #require(request.value(forHTTPHeaderField: "Dropbox-API-Arg"), "\(routeCase.name)")
				#expect(try (routeCase.expectedArgument as NSDictionary?) == (JSONSerialization.jsonObject(with: Data(argument.utf8)) as? NSDictionary), "\(routeCase.name)")
				#expect((routeCase.expectedBody ?? "") == String(bytes: request.httpBody ?? Data(), encoding: .utf8), "\(routeCase.name)")
			}
		}

		@Test
		func downloadReturnsMetadataOfResultHeader() async throws {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: "content", headerFields: ["Dropbox-API-Result": #"{"name":"fö.txt","size":7,"server_modified":"2026-10-21T08:15:38Z"}"#])]
			let stagingURL = tmpDirURL.appending(component: "download", directoryHint: .notDirectory)

			let metadata = try await client.download(path: "/fö.txt", to: stagingURL, progress: nil, onTaskCreation: nil)

			#expect(metadata.name == "fö.txt")
			#expect(metadata.size == 7)
			#expect(try metadata.cloudItemType(untaggedAs: .file) == .file)
			#expect(try Data("content".utf8) == Data(contentsOf: stagingURL))
		}

		@Test
		func resumedDownloadIsCheckedAgainstContentHash() async throws {
			let stagingURL = tmpDirURL.appending(component: "download", directoryHint: .notDirectory)
			let result = #"{"name":"a.txt","size":7,"server_modified":"2026-10-21T08:15:38Z","content_hash":"c4eec85eb66b79b8f59ff76a97d5d97aac1b5eca8c6675b4e988a5deea786e53"}"#
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 206, body: "content", headerFields: ["Dropbox-API-Result": result])]

			let metadata = try await client.download(path: "/a.txt", to: stagingURL, progress: nil, onTaskCreation: nil)

			#expect(metadata.name == "a.txt")

			let mixedStagingURL = tmpDirURL.appending(component: "mixed", directoryHint: .notDirectory)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 206, body: "conTENT", headerFields: ["Dropbox-API-Result": result])]

			await #expect(throws: DropboxError.unexpectedContent) { try await client.download(path: "/a.txt", to: mixedStagingURL, progress: nil, onTaskCreation: nil) }
		}

		@Test
		func unparseableBodyOfSuccessfulMutationIsIgnored() async throws {
			URLProtocolMock.requestHandler = Array(repeating: URLProtocolMock.handler(body: "not json"), count: 3)

			try await client.createFolder(path: "/folder")
			try await client.delete(path: "/folder")
			try await client.move(from: "/a", to: "/b")

			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func incorrectOffsetReturnsCorrectOffset() async throws {
			let chunkURL = try makeLocalFile(in: tmpDirURL, named: "chunk", content: "0123")
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 409, body: #"{"error_summary":"incorrect_offset/..","error":{".tag":"incorrect_offset","correct_offset":8}}"#)]

			let correctOffset = try await client.appendToUploadSession(sessionID: "SESSION", offset: 4, from: chunkURL, progress: nil)

			#expect(correctOffset == 8)
		}

		// MARK: - Retries

		@Test
		func unauthorizedRequestIsRetriedOnceWithRefreshedToken() async throws {
			let log = RequestRecorder()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(statusCode: 401, body: #"{"error_summary":"expired_access_token/.."}"#, onRequest: log.record),
				URLProtocolMock.handler(body: DropboxMockResponse.file(name: "a.txt"), onRequest: log.record)
			]

			_ = try await client.metadata(path: "/a.txt")

			#expect(log.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer TOKEN", "Bearer REFRESHED"])
			#expect(tokenSource.rejectedTokens == ["TOKEN"])

			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 401), URLProtocolMock.handler(statusCode: 401), URLProtocolMock.handler(body: DropboxMockResponse.file(name: "a.txt"))]

			await #expect(throws: DropboxError.apiError(statusCode: 401, summary: nil)) { try await client.metadata(path: "/a.txt") }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func suspendedAccountIsNotRefreshed() async {
			for body in [#"{"error_summary":"user_suspended/..","error":{".tag":"user_suspended"}}"#, #"{"error_summary":"user_suspended/..","error":"user_suspended"}"#] {
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 401, body: body)]

				await #expect(throws: DropboxError.apiError(statusCode: 401, summary: "user_suspended/.."), "\(body)") { try await client.metadata(path: "/a.txt") }
				#expect(tokenSource.rejectedTokens.isEmpty, "\(body)")
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(body)")
			}
		}

		@Test
		func throttledRequestWaitsForRetryAfter() async throws {
			let cases: [(response: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?), expectedWait: Duration)] = [
				(URLProtocolMock.handler(statusCode: 429, body: #"{"error_summary":"too_many_requests/..","error":{"reason":{".tag":"too_many_requests"},"retry_after":3}}"#), .seconds(3)),
				(URLProtocolMock.handler(statusCode: 429, body: #"{"error_summary":"too_many_requests/..","error":{"reason":{".tag":"too_many_requests"},"retry_after":300}}"#), .seconds(60)),
				(URLProtocolMock.handler(statusCode: 429, headerFields: ["Retry-After": "2"]), .seconds(2))
			]
			for (response, expectedWait) in cases {
				let sleeps = SleepRecorder()
				let client = DropboxClient.mocked(sleeps: sleeps)
				URLProtocolMock.requestHandler = [response, URLProtocolMock.handler(body: DropboxMockResponse.file(name: "a.txt"))]

				_ = try await client.metadata(path: "/a.txt")

				#expect([expectedWait] == sleeps.durations)
			}
		}

		@Test
		func tooManyWriteOperationsAreRetried() async throws {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(statusCode: 409, body: #"{"error_summary":"path_write/too_many_write_operations/..","error":{}}"#),
				URLProtocolMock.handler(statusCode: 409, body: #"{"error_summary":"too_many_write_operations/..","error":{}}"#),
				URLProtocolMock.handler(body: "{}")
			]

			try await client.delete(path: "/a.txt")

			#expect(sleeps.durations.count == 2)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func transportErrorsAreRetriedOnlyForRepeatableRequests() async throws {
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "file")
			URLProtocolMock.requestHandler = [{ _ in throw URLError(.networkConnectionLost) }, URLProtocolMock.handler(body: DropboxMockResponse.file(name: "a.txt"))]

			_ = try await client.metadata(path: "/a.txt")

			URLProtocolMock.requestHandler = [{ _ in throw URLError(.networkConnectionLost) }, URLProtocolMock.handler(body: #"{"session_id":"SESSION"}"#)]

			_ = try await client.startUploadSession()

			#expect(sleeps.durations.count == 2)

			let writes: [(name: String, operation: @Sendable (DropboxClient) async throws -> Void)] = [
				("create folder", { try await $0.createFolder(path: "/folder") }),
				("delete", { try await $0.delete(path: "/a.txt") }),
				("move", { try await $0.move(from: "/a.txt", to: "/b.txt") }),
				("upload", { _ = try await $0.upload(from: fileURL, path: "/a.txt", mode: .add, progress: nil, onTaskCreation: nil) }),
				("finish", { _ = try await $0.finishUploadSession(sessionID: "SESSION", offset: 7, path: "/a.txt", mode: .add) })
			]
			for (name, operation) in writes {
				URLProtocolMock.requestHandler = [{ _ in throw URLError(.networkConnectionLost) }, URLProtocolMock.handler(body: DropboxMockResponse.file(name: "a.txt"))]

				await #expect(throws: CloudProviderError.noInternetConnection, "\(name)") { try await operation(client) }
				#expect(URLProtocolMock.requestHandler.count == 1, "\(name)")
			}
		}

		/// An attempt that Dropbox answered with a 5xx may have taken the name itself. An empty queue shows that the 409 was received, because the 5xx alone would throw the same status.
		@Test(arguments: DropboxWriteRequest.allCases, [[500], [503, 429]])
		func nameTakenAfterServerErrorThrowsThatError(writeRequest: DropboxWriteRequest, earlierStatusCodes: [Int]) async {
			URLProtocolMock.requestHandler = earlierStatusCodes.map { URLProtocolMock.handler(statusCode: $0) } + [writeRequest.nameTaken]

			await #expect(throws: DropboxError.apiError(statusCode: earlierStatusCodes[0], summary: nil)) { try await send(writeRequest) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// Dropbox didn't apply a throttled or an unauthorized attempt.
		@Test(arguments: DropboxWriteRequest.allCases, [429, 401])
		func nameTakenAfterUnappliedAttemptIsReported(writeRequest: DropboxWriteRequest, earlierStatusCode: Int) async throws {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: earlierStatusCode), writeRequest.nameTaken]

			let error = try await #require(throws: DropboxError.self) { try await send(writeRequest) }

			#expect(error.isNameTaken)
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		/// A repeated move or `overwrite` upload never meets its own result, so another item holds the name.
		@Test
		func nameTakenByAnotherItemIsReportedAfterServerError() async throws {
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "file")
			let writes: [(summary: String, operation: @Sendable (DropboxClient) async throws -> Void)] = [
				("to/conflict/file/..", { try await $0.move(from: "/b", to: "/a") }),
				("path/conflict/folder/..", { _ = try await $0.upload(from: fileURL, path: "/a", mode: .overwrite, progress: nil, onTaskCreation: nil) }),
				("path/conflict/folder/..", { _ = try await $0.finishUploadSession(sessionID: "SESSION", offset: 7, path: "/a", mode: .overwrite) })
			]
			for (summary, operation) in writes {
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 500), URLProtocolMock.handler(statusCode: 409, body: DropboxMockResponse.error(summary))]

				await #expect(throws: DropboxError.apiError(statusCode: 409, summary: summary)) { try await operation(client) }
				#expect(URLProtocolMock.requestHandler.isEmpty)
			}
		}

		/// Only a refusal for a taken name is replaced by the earlier 5xx.
		@Test
		func otherRefusalAfterServerErrorIsReported() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 500), URLProtocolMock.handler(statusCode: 409, body: DropboxMockResponse.error("path/insufficient_space/.."))]

			await #expect(throws: DropboxError.apiError(statusCode: 409, summary: "path/insufficient_space/..")) { try await send(.upload) }
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func metadataBodyOverLimitFails() async throws {
			URLProtocolMock.requestHandler = [{ request in
				(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(count: HTTPClientSupport.maxMetadataBodyLength + 1))
			}]

			let error = try await #require(throws: (any Error).self) { try await client.currentAccount() }
			guard case SplitURLSessionError.responseBodyTooLarge = error else {
				Issue.record("Unexpected error: \(error)")
				return
			}
		}

		@Test
		func uploadResponseOverErrorBodyLimitFails() async throws {
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "file")
			URLProtocolMock.requestHandler = [{ request in
				(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(count: HTTPClientSupport.maxErrorBodyLength + 1))
			}]

			let error = try await #require(throws: (any Error).self) { try await client.upload(from: fileURL, path: "/a.txt", mode: .add, progress: nil, onTaskCreation: nil) }
			guard case let SplitURLSessionError.responseBodyTooLarge(limit) = error else {
				Issue.record("Unexpected error: \(error)")
				return
			}
			#expect(limit == HTTPClientSupport.maxErrorBodyLength)
		}

		@Test
		func retriedDownloadHandsOverOneTask() async throws {
			let taskCount = OSAllocatedUnfairLock(initialState: 0)
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(statusCode: 503),
				URLProtocolMock.handler(body: "content", headerFields: ["Dropbox-API-Result": DropboxMockResponse.file(name: "a.txt", tagged: false)])
			]

			_ = try await client.download(path: "/a.txt", to: tmpDirURL.appending(component: "download", directoryHint: .notDirectory), progress: nil, onTaskCreation: { _ in
				taskCount.withLock { $0 += 1 }
			})

			#expect(taskCount.withLock { $0 } == 1)
		}

		// MARK: - Logging

		@Test
		func currentAccountIsRequestedWithoutLoggingIt() async throws {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: #"{"email":"secret@example.com","name":{"display_name":"Secret Name"},"team":{"name":"Secret Team"}}"#)]

			let account = try await client.currentAccount()

			#expect(account.email == "secret@example.com")
			let log = logCapture.joinedMessages
			#expect(log.contains("https://api.dropboxapi.com"), "\(log)")
			#expect(!log.contains("secret@example.com"), "\(log)")
			#expect(!log.contains("Secret Name"), "\(log)")
			#expect(!log.contains("Secret Team"), "\(log)")
		}

		// MARK: - Helpers

		private func send(_ writeRequest: DropboxWriteRequest) async throws {
			switch writeRequest {
			case .createFolder:
				try await client.createFolder(path: "/a")
			case .upload:
				_ = try await client.upload(from: makeLocalFile(in: tmpDirURL, named: "upload"), path: "/a", mode: .add, progress: nil, onTaskCreation: nil)
			case .finish:
				_ = try await client.finishUploadSession(sessionID: "SESSION", offset: 7, path: "/a", mode: .add)
			}
		}
	}
}

/// A request that finds its name taken if Dropbox applied an earlier attempt.
enum DropboxWriteRequest: CaseIterable, Sendable {
	case createFolder
	case upload
	case finish

	/// The 409 with which Dropbox refuses the request if an item holds the name.
	var nameTaken: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?) {
		let summary = switch self {
		case .createFolder:
			"path/conflict/folder/.."
		case .upload, .finish:
			"path/conflict/file/.."
		}
		return URLProtocolMock.handler(statusCode: 409, body: DropboxMockResponse.error(summary))
	}
}

extension DropboxClient {
	static func mocked(tokenSource: any BearerTokenSource = OAuthTokenSourceStub(), sleeps: SleepRecorder = SleepRecorder(), hooks: SplitURLSession.Hooks = SplitURLSession.Hooks()) -> DropboxClient {
		return DropboxClient(tokenSource: tokenSource, configuration: URLProtocolMock.configuration(), metadataConfiguration: nil, hooks: hooks, sleep: { sleeps.sleep(for: $0) })
	}
}

enum DropboxMockResponse {
	static let serverModified = "2026-10-21T08:15:38Z"
	static let rev = "0123456789abcdef"

	static func file(name: String, size: Int = 7, rev: String = rev, tagged: Bool = true) -> String {
		return #"{\#(tagged ? #"".tag":"file","# : "")"name":"\#(name)","id":"id:\#(name)","size":\#(size),"server_modified":"\#(serverModified)","client_modified":"\#(serverModified)","rev":"\#(rev)"}"#
	}

	/// - Parameter id: The folder's ID, which defaults to one made from its name.
	static func folder(name: String, id: String? = nil) -> String {
		return #"{".tag":"folder","name":"\#(name)","id":"\#(id ?? "id:\(name)")"}"#
	}

	static func listing(_ entries: [String], cursor: String = "CURSOR", hasMore: Bool = false) -> String {
		return #"{"entries":[\#(entries.joined(separator: ","))],"cursor":"\#(cursor)","has_more":\#(hasMore)}"#
	}

	static func error(_ summary: String) -> String {
		return #"{"error_summary":"\#(summary)","error":{}}"#
	}
}

private struct RouteCase {
	let name: String
	let response: String
	var headerFields: [String: String]?
	let expectedMethod: String
	let expectedRoute: String
	let expectedArgument: [String: Any]?
	var expectedContentType: String?
	var expectedBody: String?
	let operation: () async throws -> Void

	init(name: String, response: String, headerFields: [String: String]? = nil, expectedMethod: String = "POST", expectedRoute: String, expectedArgument: [String: Any]?, expectedContentType: String? = "application/json", expectedBody: String? = nil, operation: @escaping () async throws -> Void) {
		self.name = name
		self.response = response
		self.headerFields = headerFields
		self.expectedMethod = expectedMethod
		self.expectedRoute = expectedRoute
		self.expectedArgument = expectedArgument
		self.expectedContentType = expectedContentType
		self.expectedBody = expectedBody
		self.operation = operation
	}
}
