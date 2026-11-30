//
//  HTTPDebugLoggerTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 18.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class HTTPDebugLoggerTests {
		private let url = URL(string: "https://user:SECRET-PASSWORD@example.com:8443/path/file.txt?token=SECRET-TOKEN&SECRET-BARE-TOKEN#SECRET-FRAGMENT")!
		private let fileURL = URL(string: "https://example.com/file")!
		private let downloadURL = FileManager.default.temporaryDirectory.appending(component: "download", directoryHint: .notDirectory)
		private let logCapture = LogCapture.start()

		deinit {
			logCapture.stop()
		}

		@Test
		func requestLineIsRedacted() {
			var request = URLRequest(url: url)
			request.httpMethod = "GET"

			HTTPDebugLogger.logRequest(request)

			#expect(logCapture.messages.contains("--> GET https://example.com:8443/path/file.txt?token=<redacted>&<redacted>"))
			#expect(!logCapture.joinedMessages.contains("SECRET"))
		}

		@Test
		func responseLineIsRedacted() throws {
			let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))

			HTTPDebugLogger.logResponse(response, requestURL: url, with: nil, or: nil)

			#expect(logCapture.messages.contains("<-- 200 no error https://example.com:8443/path/file.txt?token=<redacted>&<redacted>"))
			#expect(!logCapture.joinedMessages.contains("SECRET"))
		}

		@Test
		func nonHTTPResponseLineIsRedacted() {
			let response = URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil)

			HTTPDebugLogger.logResponse(response, requestURL: url, with: nil, or: nil)

			#expect(logCapture.messages.contains("<-- https://example.com:8443/path/file.txt?token=<redacted>&<redacted>"))
			#expect(!logCapture.joinedMessages.contains("SECRET"))
		}

		@Test
		func urlHeadersAreRedacted() throws {
			var request = try URLRequest(url: #require(URL(string: "https://example.com/source")))
			request.httpMethod = "MOVE"
			request.setValue("https://example.com/target?sig=SECRET-SIGNATURE", forHTTPHeaderField: "destination")
			let response = try #require(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": "https://example.com:8443/file?sig=SECRET-SIGNATURE"]))

			HTTPDebugLogger.logRequest(request)
			HTTPDebugLogger.logResponse(response, requestURL: url, with: nil, or: nil)

			#expect(logCapture.messages.contains("destination: https://example.com/target?sig=<redacted>"))
			#expect(logCapture.messages.contains("Location: https://example.com:8443/file?sig=<redacted>"))
			#expect(!logCapture.joinedMessages.contains("SECRET"))
		}

		@Test
		func originOnlyURLsAreRedacted() throws {
			var request = URLRequest(url: url)
			request.httpMethod = "PUT"
			let response = try #require(HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: ["Location": "https://example.com:8443/up/SECRET-PATH-TOKEN"]))

			HTTPDebugLogger.logRequest(request, urlLogging: .originOnly)
			HTTPDebugLogger.logResponse(response, requestURL: url, with: nil, or: nil, urlLogging: .originOnly)

			#expect(logCapture.messages.contains("--> PUT https://example.com:8443/<redacted>"))
			#expect(logCapture.messages.contains("<-- 201 created https://example.com:8443/<redacted>"))
			#expect(logCapture.messages.contains("Location: https://example.com:8443/<redacted>"))
			#expect(!logCapture.joinedMessages.contains("SECRET"))
			#expect(!logCapture.joinedMessages.contains("file.txt"))
		}

		@Test
		func crossOriginURLsAreLoggedOriginOnly() throws {
			let requestURL = try #require(URL(string: "https://example.com/source"))
			var request = URLRequest(url: requestURL)
			request.httpMethod = "MOVE"
			request.setValue("http://example.com/SECRET-DESTINATION", forHTTPHeaderField: "Destination")
			let responseURL = try #require(URL(string: "https://example.com:8443/SECRET-RESPONSE-PATH"))
			let response = try #require(HTTPURLResponse(url: responseURL, statusCode: 201, httpVersion: nil, headerFields: ["Location": "https://download.example.com/SECRET-LOCATION", "Content-Location": "/SECRET-RELATIVE-PATH"]))

			HTTPDebugLogger.logRequest(request)
			HTTPDebugLogger.logResponse(response, requestURL: requestURL, with: nil, or: nil)

			#expect(logCapture.messages.contains("--> MOVE https://example.com/source"))
			#expect(logCapture.messages.contains("Destination: http://example.com/<redacted>"))
			#expect(logCapture.messages.contains("<-- 201 created https://example.com:8443/<redacted>"))
			#expect(logCapture.messages.contains("Location: https://download.example.com/<redacted>"))
			#expect(logCapture.messages.contains("Content-Location: https://example.com:8443/<redacted>"))
			#expect(!logCapture.joinedMessages.contains("SECRET"))
		}

		@Test
		func omittedBodiesAreNotLogged() throws {
			var request = try URLRequest(url: #require(URL(string: "https://example.com/oauth2/token")))
			request.httpMethod = "POST"
			request.httpBody = Data("refresh_token=SECRET-REFRESH-TOKEN".utf8)
			let requestURL = try #require(request.url)
			let response = try #require(HTTPURLResponse(url: requestURL, statusCode: 200, httpVersion: nil, headerFields: nil))

			HTTPDebugLogger.logRequest(request, bodyLogging: .omitted)
			HTTPDebugLogger.logResponse(response, requestURL: request.url, with: Data("{\"access_token\":\"SECRET-ACCESS-TOKEN\"}".utf8), or: nil, bodyLogging: .omitted)

			#expect(logCapture.messages.contains("--> END POST (34-byte body omitted)"))
			#expect(logCapture.messages.contains("<-- END HTTP (38-byte body omitted)"))
			#expect(!logCapture.joinedMessages.contains("SECRET"))
		}

		@Test
		func sessionIsLogged() throws {
			let request = try URLRequest(url: #require(URL(string: "https://example.com/file")))

			HTTPDebugLogger.logRequest(request, session: "background com.example.session")

			#expect(logCapture.messages.contains("Session: background com.example.session"))
		}

		// MARK: - Complete Output

		@Test
		func requestWithoutBodyEndsWithBareEndLine() {
			HTTPDebugLogger.logRequest(makeRequest("GET"))

			expectMessages(["--> GET https://example.com/file", "--> END GET"])
		}

		@Test
		func responseWithoutDataEndsWithBareEndLine() throws {
			try HTTPDebugLogger.logResponse(makeResponse(), requestURL: fileURL, with: nil, or: nil)

			expectMessages(["<-- 200 no error https://example.com/file", "<-- END HTTP"])
		}

		@Test
		func omittedRequestWithoutBodyEndsWithBareEndLine() {
			HTTPDebugLogger.logRequest(makeRequest("GET"), bodyLogging: .omitted)

			expectMessages(["--> GET https://example.com/file", "--> END GET"])
		}

		@Test
		func omittedResponseWithoutDataEndsWithBareEndLine() throws {
			try HTTPDebugLogger.logResponse(makeResponse(), requestURL: fileURL, with: nil, or: nil, bodyLogging: .omitted)

			expectMessages(["<-- 200 no error https://example.com/file", "<-- END HTTP"])
		}

		@Test
		func emptyRequestBodyIsMarkedEmpty() {
			HTTPDebugLogger.logRequest(makeRequest("POST", body: Data()))

			expectMessages(["--> POST https://example.com/file", "--> END POST (empty body)"])
		}

		@Test
		func emptyResponseBodyIsMarkedEmpty() throws {
			try HTTPDebugLogger.logResponse(makeResponse(), requestURL: fileURL, with: Data(), or: nil)

			expectMessages(["<-- 200 no error https://example.com/file", "<-- END HTTP (empty body)"])
		}

		@Test
		func utf8RequestBodyIsLoggedWithByteCount() {
			HTTPDebugLogger.logRequest(makeRequest("POST", body: Data("grüße".utf8)))

			expectMessages(["--> POST https://example.com/file", "Body: grüße", "--> END POST (7-byte body)"])
		}

		@Test
		func utf8ResponseBodyIsLoggedWithByteCount() throws {
			try HTTPDebugLogger.logResponse(makeResponse(), requestURL: fileURL, with: Data("grüße".utf8), or: nil)

			expectMessages(["<-- 200 no error https://example.com/file", "Body: grüße", "<-- END HTTP (7-byte body)"])
		}

		@Test
		func binaryRequestBodyIsOmitted() {
			HTTPDebugLogger.logRequest(makeRequest("POST", body: Data([0xFF, 0xFE])))

			expectMessages(["--> POST https://example.com/file", "--> END POST (binary 2-byte body omitted)"])
		}

		@Test
		func binaryResponseBodyIsOmitted() throws {
			try HTTPDebugLogger.logResponse(makeResponse(), requestURL: fileURL, with: Data([0xFF, 0xFE]), or: nil)

			expectMessages(["<-- 200 no error https://example.com/file", "<-- END HTTP (binary 2-byte body omitted)"])
		}

		@Test
		func omittedRequestBodyLogsOnlyByteCount() {
			HTTPDebugLogger.logRequest(makeRequest("POST", body: Data("content".utf8)), bodyLogging: .omitted)

			expectMessages(["--> POST https://example.com/file", "--> END POST (7-byte body omitted)"])
		}

		@Test
		func encodedResponseBodyIsOmitted() throws {
			try HTTPDebugLogger.logResponse(makeResponse(headerFields: ["Content-Encoding": "gzip"]), requestURL: fileURL, with: Data("content".utf8), or: nil)

			expectMessages(["<-- 200 no error https://example.com/file", "Content-Encoding: gzip", "<-- END HTTP (encoded body omitted)"])
		}

		/// The omitted body is checked before the encoding.
		@Test
		func omittedEncodedResponseBodyLogsByteCount() throws {
			try HTTPDebugLogger.logResponse(makeResponse(headerFields: ["Content-Encoding": "gzip"]), requestURL: fileURL, with: Data("content".utf8), or: nil, bodyLogging: .omitted)

			expectMessages(["<-- 200 no error https://example.com/file", "Content-Encoding: gzip", "<-- END HTTP (7-byte body omitted)"])
		}

		@Test
		func encodedResponseWithoutDataEndsWithBareEndLine() throws {
			try HTTPDebugLogger.logResponse(makeResponse(headerFields: ["Content-Encoding": "gzip"]), requestURL: fileURL, with: nil, or: nil)

			expectMessages(["<-- 200 no error https://example.com/file", "Content-Encoding: gzip", "<-- END HTTP"])
		}

		@Test
		func identityEncodedResponseBodyIsLogged() throws {
			try HTTPDebugLogger.logResponse(makeResponse(headerFields: ["Content-Encoding": "Identity"]), requestURL: fileURL, with: Data("content".utf8), or: nil)

			expectMessages(["<-- 200 no error https://example.com/file", "Content-Encoding: Identity", "Body: content", "<-- END HTTP (7-byte body)"])
		}

		@Test
		func downloadedResponseBodyIsOmitted() throws {
			try HTTPDebugLogger.logResponse(makeResponse(), requestURL: fileURL, with: nil, or: downloadURL)

			expectMessages(["<-- 200 no error https://example.com/file", "<-- END HTTP (downloaded body omitted)"])
		}

		/// The download is checked before the data and the omitted body.
		@Test
		func downloadTakesPrecedenceOverOmittedBody() throws {
			try HTTPDebugLogger.logResponse(makeResponse(), requestURL: fileURL, with: Data("content".utf8), or: downloadURL, bodyLogging: .omitted)

			expectMessages(["<-- 200 no error https://example.com/file", "<-- END HTTP (downloaded body omitted)"])
		}

		@Test
		func requestLogsSessionThenHeadersThenBody() {
			var request = makeRequest("POST", body: Data("content".utf8))
			request.setValue("value", forHTTPHeaderField: "a-Header")

			HTTPDebugLogger.logRequest(request, session: "foreground")

			expectMessages(["--> POST https://example.com/file", "Session: foreground", "a-Header: value", "Body: content", "--> END POST (7-byte body)"])
		}

		/// A case-sensitive sort, a reversed sort and the insertion order each give another order.
		@Test
		func requestHeadersAreSortedCaseInsensitivelyWithoutExcludedOnes() {
			var request = makeRequest("GET")
			for name in ["d-Header", "B-Header", "a-Header", "F-Header", "e-Header", "C-Header", "Authorization"] {
				request.setValue("value", forHTTPHeaderField: name)
			}

			HTTPDebugLogger.logRequest(request)

			expectMessages(["--> GET https://example.com/file"] + HTTPDebugLoggerTests.sortedHeaderLines + ["--> END GET"])
		}

		/// A case-sensitive sort, a reversed sort and the insertion order each give another order.
		@Test
		func responseHeadersAreSortedCaseInsensitivelyWithoutExcludedOnes() throws {
			let headerFields = ["d-Header", "B-Header", "a-Header", "F-Header", "e-Header", "C-Header", "Set-Cookie"].reduce(into: [String: String]()) { $0[$1] = "value" }

			try HTTPDebugLogger.logResponse(makeResponse(headerFields: headerFields), requestURL: fileURL, with: nil, or: nil)

			expectMessages(["<-- 200 no error https://example.com/file"] + HTTPDebugLoggerTests.sortedHeaderLines + ["<-- END HTTP"])
		}

		// MARK: - Internal

		private static let sortedHeaderLines = ["a-Header", "B-Header", "C-Header", "d-Header", "e-Header", "F-Header"].map { "\($0): value" }

		private func makeRequest(_ method: String, body: Data? = nil) -> URLRequest {
			var request = URLRequest(url: fileURL)
			request.httpMethod = method
			request.httpBody = body
			return request
		}

		private func makeResponse(headerFields: [String: String]? = nil) throws -> HTTPURLResponse {
			return try #require(HTTPURLResponse(url: fileURL, statusCode: 200, httpVersion: nil, headerFields: headerFields))
		}

		/// Compares the complete output by bytes, because `String` equality would accept a canonically equivalent line.
		private func expectMessages(_ expected: [String], sourceLocation: SourceLocation = #_sourceLocation) {
			let messages = logCapture.messages
			#expect(messages.map { Data($0.utf8) } == expected.map { Data($0.utf8) }, "\(messages)", sourceLocation: sourceLocation)
		}
	}
}
