//
//  PCloudClientTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 19.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class PCloudClientTests {
		private let sleeps: SleepRecorder
		private let client: PCloudClient
		private let tmpDirURL: URL

		init() throws {
			URLProtocolMock.requestHandler = []
			self.sleeps = SleepRecorder()
			self.client = PCloudClient.mocked(sleeps: sleeps)
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		// MARK: - Requests

		@Test
		func mutationSendsFormBodyWithAccessToken() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 4), onRequest: requests.record)]

			_ = try await client.createFolder(name: "folder", parentID: 3)

			let request = try #require(requests.requests.first)
			#expect(request.httpMethod == "POST")
			#expect(request.url?.absoluteString == "https://eapi.pcloud.com/createfolder")
			#expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
			#expect(try URLProtocolMock.formParameters(of: request)["access_token"] == PCloudCredential.stubAccessToken)
		}

		/// pCloud keeps the connection only after a request without a body, and the system logs the URL of a failed request.
		@Test
		func readSendsParametersInURLAndAccessTokenInHeader() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudMockResponse.file(id: 5), onRequest: requests.record)]

			_ = try await client.stat(fileID: 5, isRepeatable: false)

			let request = try #require(requests.requests.first)
			#expect(request.httpMethod == "GET")
			#expect(request.url?.absoluteString == "https://eapi.pcloud.com/stat?fileid=5&iconformat=id&timeformat=timestamp")
			#expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(PCloudCredential.stubAccessToken)")
			#expect(request.value(forHTTPHeaderField: "Connection") == nil)
			#expect(URLProtocolMock.body(of: request).isEmpty)
		}

		@Test
		func callGoesToHostOfStoredLogin() async throws {
			let lockDirectoryURL = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
			defer {
				if FileManager.default.fileExists(atPath: lockDirectoryURL.path) {
					removeItemRecordingFailure(at: lockDirectoryURL)
				}
			}
			let buffer = TokenBuffer()
			buffer.store(OAuthToken(accessToken: "STORED", refreshToken: nil, expiresAt: nil, apiHost: "api.pcloud.com"))
			let client = try PCloudClient.mocked(tokenSource: PCloudCredential.makeTokenSource(userID: "1", oauth: .custom(storage: MemoryTokenStorage(buffer: buffer), tokenLockDirectory: lockDirectoryURL)))
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 3), onRequest: requests.record)]

			_ = try await client.listFolder(3, to: listingURL())

			#expect(requests.requests.first?.url?.host == "api.pcloud.com")
			#expect(requests.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer STORED")
		}

		@Test
		func callPercentEncodesParameters() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 4), onRequest: requests.record)]

			_ = try await client.createFolder(name: "a+b&c=d/é ~", parentID: 0)

			let body = try #require(requests.requests.first?.httpBody.flatMap { String(data: $0, encoding: .utf8) })
			#expect(body.contains("name=a%2Bb%26c%3Dd%2F%C3%A9%20~&"), "\(body)")
		}

		@Test
		func commandsSendTheirParameters() async throws {
			for command in PCloudClientTests.commands {
				let requests = RequestRecorder()
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: command.successBody, onRequest: requests.record)]

				try await command.call(client)

				let request = try #require(requests.requests.first, "\(command.name)")
				#expect(request.url?.path == "/\(command.name)", "\(command.name)")
				if command.isIdempotent {
					#expect(request.httpMethod == "GET", "\(command.name)")
					#expect(try command.parameters == URLProtocolMock.queryParameters(of: request), "\(command.name)")
				} else {
					#expect(request.httpMethod == "POST", "\(command.name)")
					#expect(request.value(forHTTPHeaderField: "Connection") == "close", "\(command.name)")
					#expect(try command.parameters.merging(["access_token": PCloudCredential.stubAccessToken]) { first, _ in first } == URLProtocolMock.formParameters(of: request), "\(command.name)")
				}
			}
		}

		@Test
		func uploadSendsParametersInQueryAndFileAsBody() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 42), onRequest: requests.record)]
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")

			let uploadedFile = try await client.upload(fromFile: fileURL, parentID: 3, name: "a+b.txt", ifHash: nil, progress: nil, onTaskCreation: nil)

			let request = try #require(requests.requests.first)
			#expect(uploadedFile.metadata.identifier == 42)
			#expect(request.httpMethod == "POST")
			#expect(request.url?.path == "/uploadfile")
			#expect(request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
			#expect(request.value(forHTTPHeaderField: "Connection") == "close")
			#expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(PCloudCredential.stubAccessToken)")
			let query = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedQuery })
			#expect(query.contains("filename=a%2Bb.txt"), "\(query)")
			#expect(try URLProtocolMock.queryParameters(of: request) == ["folderid": "3", "filename": "a+b.txt", "nopartial": "1", "iconformat": "id", "timeformat": "timestamp"])
			#expect(Data("content".utf8) == request.httpBody)
		}

		@Test
		func downloadSendsOnlyDownloadTagToHostOfLink() async throws {
			let requests = RequestRecorder()
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: "content", onRequest: requests.record)]
			let fileLink = PCloudFileLink(hosts: ["c1.pcloud.com", "c2.pcloud.com"], path: "/dir/a#b?c%d.txt", dwltag: "TAG", hash: nil)
			let stagingURL = tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory)

			try await client.download(fileLink, to: stagingURL, progress: nil, onTaskCreation: nil)

			let request = try #require(requests.requests.first)
			let url = try #require(request.url)
			#expect(request.httpMethod == "GET")
			#expect(url.host == "c1.pcloud.com")
			#expect(fileLink.path == url.path(percentEncoded: false))
			#expect(url.query == nil)
			#expect(url.fragment == nil)
			#expect(request.value(forHTTPHeaderField: "Cookie") == "dwltag=TAG")
			#expect(!url.absoluteString.contains(PCloudCredential.stubAccessToken))
			#expect(try Data("content".utf8) == Data(contentsOf: stagingURL))
		}

		// MARK: - Errors

		@Test(arguments: [1000, 2000, 2094])
		func authenticationCodeIsUnauthorized(code: Int) async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudMockResponse.result(code))]

			await #expect(throws: CloudProviderError.unauthorized) { try await client.listFolder(0, to: listingURL()) }
		}

		@Test
		func unexpectedStatusWithoutResult() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 502, body: "<html>Bad Gateway</html>")]

			await #expect(throws: PCloudError.unexpectedHTTPStatusCode(code: 502)) { try await client.createFolder(name: "folder", parentID: 0) }
		}

		@Test
		func successfulStatusWithoutResultIsUnexpectedContent() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: "<html>Login</html>")]

			await #expect(throws: PCloudError.unexpectedContent) { try await client.createFolder(name: "folder", parentID: 0) }
		}

		@Test
		func doesNotRetryWithoutInternetConnection() async {
			URLProtocolMock.requestHandler = [
				{ _ in throw URLError(.notConnectedToInternet) },
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0))
			]

			await #expect(throws: CloudProviderError.noInternetConnection) { try await client.listFolder(0, to: listingURL()) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func transfersWithoutInternetConnectionThrowNoInternetConnection() async throws {
			URLProtocolMock.requestHandler = [
				{ _ in throw URLError(.notConnectedToInternet) },
				{ _ in throw URLError(.notConnectedToInternet) }
			]
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")

			await #expect(throws: CloudProviderError.noInternetConnection) { try await client.upload(fromFile: fileURL, parentID: 0, name: "a.txt", ifHash: nil, progress: nil, onTaskCreation: nil) }
			await #expect(throws: CloudProviderError.noInternetConnection) { try await client.download(PCloudMockResponse.link, to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil) }
		}

		@Test
		func cancelledTasksThrowCancellationError() async throws {
			let client = client
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			let downloadURL = tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory)
			let listingURL = listingURL()
			URLProtocolMock.requestHandler = Array(repeating: { _ in throw URLError(.cancelled) }, count: 3)
			let operations: [@Sendable () async throws -> Void] = [
				{ _ = try await client.listFolder(0, to: listingURL) },
				{ _ = try await client.upload(fromFile: fileURL, parentID: 0, name: "a.txt", ifHash: nil, progress: nil, onTaskCreation: nil) },
				{ try await client.download(PCloudMockResponse.link, to: downloadURL, progress: nil, onTaskCreation: nil) }
			]

			for operation in operations {
				await #expect(throws: CancellationError.self) { try await operation() }
			}
			#expect(URLProtocolMock.requestHandler.isEmpty)
		}

		@Test
		func fileLinkWithoutHostThrowsFileLinkNotFound() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: #"{"result":0,"hosts":[],"path":"/SECRETPATH/file.txt","dwltag":"SECRETTAG"}"#)]

			await #expect(throws: PCloudError.fileLinkNotFound) { try await client.getFileLink(fileID: 5) }
		}

		@Test
		func failedDownloadThrowsErrorOfResultAndLeavesNoFile() async {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 410, body: PCloudMockResponse.result(2009))]
			let stagingURL = tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory)

			await #expect(throws: PCloudError.apiError(code: 2009, message: "Error 2009.")) { try await client.download(PCloudMockResponse.link, to: stagingURL, progress: nil, onTaskCreation: nil) }
			#expect(!FileManager.default.fileExists(atPath: stagingURL.path))
		}

		@Test
		func listingErrorsAreJudgedAsInOtherBodies() async throws {
			let cases = [
				TestCase(name: "null message of authentication code", handler: URLProtocolMock.handler(body: #"{"result":2000,"error":null}"#), expectedError: CloudProviderError.unauthorized),
				TestCase(name: "null message", handler: URLProtocolMock.handler(body: #"{"result":2005,"error":null}"#), expectedError: PCloudError.apiError(code: 2005, message: nil)),
				TestCase(name: "message over 4 KiB", handler: URLProtocolMock.handler(body: #"{"result":2005,"error":"\#(String(repeating: "x", count: 4 * 1024))"}"#), expectedError: PCloudError.apiError(code: 2005, message: nil)),
				TestCase(name: "unsuccessful status", handler: URLProtocolMock.handler(statusCode: 410, body: PCloudMockResponse.result(2005)), expectedError: PCloudError.apiError(code: 2005, message: "Error 2005.")),
				// `JSONDecoder` checks the content of a string only where it decodes it.
				TestCase(name: "invalid string in ignored member", handler: URLProtocolMock.handler(body: #"{"result":2000,"other":"\udc00"}"#), expectedError: CloudProviderError.unauthorized)
			]
			for testCase in cases {
				URLProtocolMock.requestHandler = [testCase.handler]

				let error = try await #require(throws: (any Error).self, "\(testCase.name)") { try await client.listFolder(0, to: listingURL()) }
				#expect(String(describing: testCase.expectedError) == String(describing: error), "\(testCase.name)")
				#expect(URLProtocolMock.requestHandler.isEmpty, "\(testCase.name)")
			}
		}

		@Test
		func listingLeavesValuesItDoesNotDecodeToJSONDecoder() async throws {
			let body = PCloudMockResponse.folder(id: 3, contents: [#"{"isfolder":true,"name":"sub","folderid":4,"modified":1,"icon":"\ud800\u0001","x":{"\udc00":01}}"#])
				.replacingOccurrences(of: #"{"result":0,"#, with: #"{"result":0.0000000000000000000000000000000000000,"other":[1-2,--,"\a"],"#)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: body)]

			let listing = try await client.listFolder(3, to: listingURL())

			#expect(listing.folder.identifier == 3)
			#expect(listing.hasContents)
		}

		@Test
		func listingWithNullContentsHasNoContents() async throws {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: #"{"result":0,"metadata":{"isfolder":true,"name":"folder","folderid":3,"modified":1792056600,"contents":null}}"#)]

			let listing = try await client.listFolder(3, to: listingURL())

			#expect(listing.folder.identifier == 3)
			#expect(!listing.hasContents)
		}

		// MARK: - Retries

		@Test
		func retriesTransientFailuresOfReads() async throws {
			// A 2xx response is downloaded to the listing file, so its retry also fails if the file isn't removed in between.
			let transientResponses: [@Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)] = [
				URLProtocolMock.handler(body: PCloudMockResponse.result(5000)),
				URLProtocolMock.handler(body: PCloudMockResponse.result(4010)),
				{ _ in throw URLError(.networkConnectionLost) },
				URLProtocolMock.handler(body: "<html>Login</html>"),
				URLProtocolMock.handler(statusCode: 503, body: ""),
				URLProtocolMock.handler(statusCode: 429, body: ""),
				URLProtocolMock.handler(body: String(PCloudMockResponse.folder(id: 0).dropLast())),
				URLProtocolMock.handler(body: #"{"result":0,"error":[\#(Array(repeating: "1", count: 4 * 1024).joined(separator: ","))]}"#),
				URLProtocolMock.handler(body: #"{"result":1-2}"#),
				URLProtocolMock.handler(body: #"{"result":0,"\ud800":0}"#)
			]
			for transientResponse in transientResponses {
				URLProtocolMock.requestHandler = [transientResponse, URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0))]

				let listing = try await client.listFolder(0, to: listingURL())

				#expect(listing.folder.identifier == 0)
				#expect(URLProtocolMock.requestHandler.isEmpty)
			}
		}

		@Test
		func retryReadsLoginAgain() async throws {
			let lockDirectoryURL = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
			defer {
				if FileManager.default.fileExists(atPath: lockDirectoryURL.path) {
					removeItemRecordingFailure(at: lockDirectoryURL)
				}
			}
			let buffer = TokenBuffer()
			buffer.store(OAuthToken(accessToken: "STORED", refreshToken: nil, expiresAt: nil, apiHost: "api.pcloud.com"))
			let client = try PCloudClient.mocked(tokenSource: PCloudCredential.makeTokenSource(userID: "1", oauth: .custom(storage: MemoryTokenStorage(buffer: buffer), tokenLockDirectory: lockDirectoryURL)), sleeps: sleeps)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 503, onRequest: { _ in buffer.data = nil }), URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0))]

			await #expect(throws: CloudProviderError.unauthorized) { try await client.listFolder(0, to: listingURL()) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func retryWaitsForRetryAfter() async throws {
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(statusCode: 503, headerFields: ["Retry-After": "2"]), URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0))]

			_ = try await client.listFolder(0, to: listingURL())

			#expect([.seconds(2)] == sleeps.durations)
		}

		@Test
		func metadataBodyOverLimitFails() async throws {
			URLProtocolMock.requestHandler = [{ request in
				(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(count: HTTPClientSupport.maxMetadataBodyLength + 1))
			}]

			let error = try await #require(throws: (any Error).self) { try await client.stat(fileID: 1) }
			guard case SplitURLSessionError.responseBodyTooLarge = error else {
				Issue.record("Unexpected error: \(error)")
				return
			}
		}

		@Test
		func listingOverMetadataLimitSucceeds() async throws {
			let body = PCloudMockResponse.folder(id: 0) + String(repeating: " ", count: HTTPClientSupport.maxMetadataBodyLength)
			URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: body)]

			let listing = try await client.listFolder(0, to: listingURL())

			#expect(listing.folder.identifier == 0)
		}

		@Test
		func doesNotRetryTooManyLoginAttempts() async {
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.result(4000)),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0))
			]

			await #expect(throws: PCloudError.apiError(code: 4000, message: "Error 4000.")) { try await client.listFolder(0, to: listingURL()) }
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		@Test
		func doesNotRetryListingsOfUnexpectedShapeOrSize() async {
			let cases: [(body: String, expected: PCloudError)] = [
				(#"{"result":0}"#, .unexpectedContent),
				(PCloudMockResponse.folder(id: 0).replacingOccurrences(of: #""contents":[]"#, with: #""contents":{}"#), .unexpectedContent),
				(PCloudMockResponse.folder(id: 0).replacingOccurrences(of: #""contents""#, with: #""\ud800":0,"contents""#), .unexpectedContent),
				(PCloudMockResponse.folder(id: 0, contents: [#"{"x":\#(String(repeating: "[", count: 64) + String(repeating: "]", count: 64))}"#]), .listingTooLarge),
				(#"{"result":0.\#(String(repeating: "0", count: 4 * 1024))}"#, .listingTooLarge)
			]
			for (body, expected) in cases {
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: body), URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0))]

				await #expect(throws: expected) { try await client.listFolder(0, to: listingURL()) }
				#expect(URLProtocolMock.requestHandler.count == 1, "\(body)")
			}
		}

		@Test
		func retriesOnlyReads() async throws {
			for command in PCloudClientTests.commands {
				URLProtocolMock.requestHandler = [URLProtocolMock.handler(body: PCloudMockResponse.result(5000)), URLProtocolMock.handler(body: command.successBody)]

				do {
					try await command.call(client)
					#expect(command.isIdempotent, "\(command.name) was retried")
				} catch {
					#expect(!command.isIdempotent, "\(command.name) wasn't retried")
					#expect(.apiError(code: 5000, message: "Error 5000.") == (error as? PCloudError), "\(command.name)")
				}
				#expect((command.isIdempotent ? 0 : 1) == URLProtocolMock.requestHandler.count, "\(command.name)")
			}
		}

		@Test
		func doesNotRetryInCancelledTask() async {
			let client = client
			let listingURL = listingURL()
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.result(5000)),
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0))
			]

			await #expect(throws: CancellationError.self) {
				try await cancellingValue(of: cancelledTask {
					try await client.listFolder(0, to: listingURL)
				})
			}
			#expect(URLProtocolMock.requestHandler.count == 1)
		}

		// MARK: - Sessions

		@Test
		func backgroundClientRunsOnlyTransfersOnBackgroundSession() async throws {
			let backgroundClient = PCloudClientTests.makeBackgroundClient()
			let markers = OSAllocatedUnfairLock(initialState: [String?]())
			let recordMarker: @Sendable (URLRequest) -> Void = { request in
				markers.withLock { $0.append(request.value(forHTTPHeaderField: "X-Session")) }
			}
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.folder(id: 0), onRequest: recordMarker),
				URLProtocolMock.handler(body: "content", onRequest: recordMarker),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 42), onRequest: recordMarker)
			]
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")

			_ = try await backgroundClient.listFolder(0, to: listingURL())
			try await backgroundClient.download(PCloudMockResponse.link, to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)
			_ = try await backgroundClient.upload(fromFile: fileURL, parentID: 0, name: "a.txt", ifHash: nil, progress: nil, onTaskCreation: nil)

			#expect(markers.withLock { $0 } == ["metadata", "transfer", "transfer"])
		}

		/// A read leaves its connection open, and that connection can be dead once the system has suspended the process. The system can repeat a lost `GET`, but nobody repeats a mutation or an upload.
		@Test(arguments: [false, true])
		func mutationsAndUploadsStayOffSessionOfReads(isBackground: Bool) async throws {
			let client = isBackground ? PCloudClientTests.makeBackgroundClient() : client
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			URLProtocolMock.requestHandler = PCloudClientTests.commands.map { URLProtocolMock.handler(body: $0.successBody) } + [URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 42))]

			for command in PCloudClientTests.commands {
				try await command.call(client)
			}
			_ = try await client.upload(fromFile: fileURL, parentID: 0, name: "a.txt", ifHash: nil, progress: nil, onTaskCreation: nil)

			let sessions = logCapture.messages.filter { $0.hasPrefix("Session: ") }
			#expect(sessions == PCloudClientTests.commands.map { $0.isIdempotent ? "Session: foreground reads" : "Session: foreground" } + [isBackground ? "Session: background PCloudClientTests" : "Session: foreground"])
		}

		// MARK: - Logging

		@Test
		func requestsLeaveNoCredentialsInLog() async throws {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			URLProtocolMock.requestHandler = [
				URLProtocolMock.handler(body: PCloudMockResponse.fileLink()),
				URLProtocolMock.handler(body: PCloudMockResponse.uploadedFile(id: 42)),
				URLProtocolMock.handler(body: "content")
			]
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")

			_ = try await client.getFileLink(fileID: 5)
			_ = try await client.upload(fromFile: fileURL, parentID: 0, name: "a.txt", ifHash: nil, progress: nil, onTaskCreation: nil)
			try await client.download(PCloudMockResponse.link, to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)

			let log = logCapture.joinedMessages
			#expect(log.contains("--> GET https://c1.pcloud.com/<redacted>"), "\(log)")
			for secret in [PCloudCredential.stubAccessToken, PCloudMockResponse.link.path, PCloudMockResponse.link.dwltag] {
				#expect(!log.contains(secret), "\(secret) in \(log)")
			}
		}

		@Test
		func failedTransfersLeaveNoCredentialsInLogOrError() async throws {
			let logCapture = LogCapture.start()
			defer {
				logCapture.stop()
			}
			let failWithURL: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?) = { request in
				let url = try #require(request.url)
				throw URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: url, NSURLErrorFailingURLStringErrorKey: url.absoluteString])
			}
			URLProtocolMock.requestHandler = [failWithURL, failWithURL]
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "local.txt")
			var errors = [Error]()

			do {
				_ = try await client.upload(fromFile: fileURL, parentID: 0, name: "a.txt", ifHash: nil, progress: nil, onTaskCreation: nil)
			} catch {
				errors.append(error)
			}
			do {
				try await client.download(PCloudMockResponse.link, to: tmpDirURL.appending(component: "download.txt", directoryHint: .notDirectory), progress: nil, onTaskCreation: nil)
			} catch {
				errors.append(error)
			}

			#expect(errors.map { ($0 as? URLError)?.code } == [.timedOut, .timedOut])
			for text in [logCapture.joinedMessages] + errors.map({ String(describing: $0) }) {
				for secret in [PCloudCredential.stubAccessToken, PCloudMockResponse.link.path, PCloudMockResponse.link.dwltag] {
					#expect(!text.contains(secret), "\(secret) in \(text)")
				}
			}
		}

		// MARK: - Helpers

		private static let formatParameters = ["iconformat": "id", "timeformat": "timestamp"]

		/// Every API call of the client besides the upload, with the parameters besides `access_token` that pcloud-sdk-swift 3.2 sent for it.
		private static let commands = [
			Command(name: "listfolder", parameters: ["folderid": "3", "recursive": "0"].merging(formatParameters) { $1 }, isIdempotent: true, successBody: PCloudMockResponse.folder(id: 3), call: { client in
				let listingURL = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .notDirectory)
				defer {
					if FileManager.default.fileExists(atPath: listingURL.path) {
						removeItemRecordingFailure(at: listingURL)
					}
				}
				_ = try await client.listFolder(3, to: listingURL)
			}),
			Command(name: "stat", parameters: ["fileid": "5"].merging(formatParameters) { $1 }, isIdempotent: true, successBody: PCloudMockResponse.file(id: 5), call: { _ = try await $0.stat(fileID: 5) }),
			Command(name: "getfilelink", parameters: ["fileid": "5", "timeformat": "timestamp"], isIdempotent: true, successBody: PCloudMockResponse.fileLink(), call: { _ = try await $0.getFileLink(fileID: 5) }),
			Command(name: "userinfo", parameters: [:], isIdempotent: true, successBody: #"{"result":0,"email":"user@example.com"}"#, call: { _ = try await $0.userInfoEmail() }),
			Command(name: "createfolder", parameters: ["name": "folder", "folderid": "3"].merging(formatParameters) { $1 }, isIdempotent: false, successBody: PCloudMockResponse.folder(id: 4), call: { _ = try await $0.createFolder(name: "folder", parentID: 3) }),
			Command(name: "renamefolder", parameters: ["folderid": "4", "tofolderid": "3", "toname": "renamed"].merging(formatParameters) { $1 }, isIdempotent: false, successBody: PCloudMockResponse.folder(id: 4), call: { _ = try await $0.renameFolder(4, toParent: 3, name: "renamed") }),
			Command(name: "deletefolderrecursive", parameters: ["folderid": "4"], isIdempotent: false, successBody: #"{"result":0,"deletedfiles":1,"deletedfolders":1}"#, call: { try await $0.deleteFolderRecursive(4) }),
			Command(name: "renamefile", parameters: ["fileid": "5", "tofolderid": "3", "toname": "renamed.txt"].merging(formatParameters) { $1 }, isIdempotent: false, successBody: PCloudMockResponse.file(id: 5), call: { _ = try await $0.renameFile(5, toParent: 3, name: "renamed.txt") }),
			Command(name: "deletefile", parameters: ["fileid": "5"].merging(formatParameters) { $1 }, isIdempotent: false, successBody: PCloudMockResponse.file(id: 5), call: { try await $0.deleteFile(5) })
		]

		/// Returns a client whose requests carry the marker of the background session, `transfer`, or of a foreground session, `metadata`.
		private static func makeBackgroundClient() -> PCloudClient {
			let registry = BackgroundURLSessionRegistry { _ in URLProtocolMock.configuration(marker: "transfer") }
			return PCloudClient(tokenSource: PCloudCredential.stubTokenSource, configuration: .background(withIdentifier: "PCloudClientTests"), metadataConfiguration: URLProtocolMock.configuration(marker: "metadata"), registry: registry)
		}

		private func listingURL() -> URL {
			return tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
		}
	}
}

private struct TestCase {
	let name: String
	let handler: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data?)
	let expectedError: Error
}

private struct Command: Sendable {
	let name: String
	let parameters: [String: String]
	let isIdempotent: Bool
	let successBody: String
	let call: @Sendable (PCloudClient) async throws -> Void
}

extension PCloudCredential {
	static let stubAccessToken = "TOKEN123"
	static let stubTokenSource = StaticOAuthTokenSource(token: stubAccessToken, apiHost: "eapi.pcloud.com")
}

extension PCloudClient {
	static func mocked(tokenSource: any PCloudTokenSource = PCloudCredential.stubTokenSource, hooks: SplitURLSession.Hooks = SplitURLSession.Hooks(), sleeps: SleepRecorder = SleepRecorder()) -> PCloudClient {
		return PCloudClient(tokenSource: tokenSource, configuration: URLProtocolMock.configuration(), metadataConfiguration: nil, hooks: hooks, sleep: { sleeps.sleep(for: $0) })
	}
}

enum PCloudMockResponse {
	static let link = PCloudFileLink(hosts: ["c1.pcloud.com"], path: "/SECRETPATH/file.txt", dwltag: "SECRETTAG", hash: nil)

	/// A hash above `Int64.max`.
	static let hash: UInt64 = 9_876_543_210_987_654_321

	static func result(_ code: Int) -> String {
		return #"{"result":\#(code),"error":"Error \#(code)."}"#
	}

	static func folder(id: UInt64, name: String = "folder", parentFolderID: UInt64? = nil, contents: [String] = []) -> String {
		let parentMember = parentFolderID.map { #","parentfolderid":\#($0)"# } ?? ""
		return #"{"result":0,"metadata":{"isfolder":true,"name":"\#(name)","folderid":\#(id)\#(parentMember),"modified":1792056600,"contents":[\#(contents.joined(separator: ","))]}}"#
	}

	static func fileEntry(id: UInt64, name: String, size: Int = 7, hash: UInt64 = hash) -> String {
		return #"{"isfolder":false,"name":"\#(name)","fileid":\#(id),"modified":1792056600,"size":\#(size),"hash":\#(hash)}"#
	}

	static func folderEntry(id: UInt64, name: String) -> String {
		return #"{"isfolder":true,"name":"\#(name)","folderid":\#(id),"modified":1792056600}"#
	}

	static func file(id: UInt64, name: String = "file.txt", parentFolderID: UInt64 = 0, modified: Int = 1_792_056_600, size: Int = 7, hash: UInt64 = hash) -> String {
		return #"{"result":0,"metadata":{"isfolder":false,"name":"\#(name)","fileid":\#(id),"parentfolderid":\#(parentFolderID),"modified":\#(modified),"size":\#(size),"hash":\#(hash)}}"#
	}

	static func uploadedFile(id: UInt64, name: String = "file.txt", size: Int = 7) -> String {
		return #"{"result":0,"fileids":[\#(id)],"metadata":[\#(fileEntry(id: id, name: name, size: size))]}"#
	}

	/// The response of an upload whose metadata has the key `conflicted`, as pCloud marks a copy that it stored beside the file of the name.
	static func conflictedFile(id: UInt64, name: String = "file [conflicted].txt", hash: UInt64? = hash, conflicted: String = "true") -> String {
		let hashMember = hash.map { #","hash":\#($0)"# } ?? ""
		return #"{"result":0,"fileids":[\#(id)],"metadata":[{"isfolder":false,"name":"\#(name)","fileid":\#(id),"parentfolderid":0,"modified":1792056600,"size":7\#(hashMember),"conflicted":\#(conflicted)}]}"#
	}

	/// The metadata of the copy that `conflictedFile(id:)` reports.
	static func conflictedCopy(id: UInt64, name: String = "file [conflicted].txt", parentFolderID: UInt64 = 0, hash: UInt64 = hash) -> String {
		return file(id: id, name: name, parentFolderID: parentFolderID, hash: hash)
	}

	static func fileLink(path: String = link.path, hash: UInt64? = nil) -> String {
		let hashField = hash.map { #","hash":\#($0)"# } ?? ""
		return #"{"result":0,"hosts":["\#(link.hosts[0])"],"path":"\#(path)","dwltag":"\#(link.dwltag)","expires":"Mon, 19 Oct 2026 22:00:00 +0000"\#(hashField)}"#
	}
}
