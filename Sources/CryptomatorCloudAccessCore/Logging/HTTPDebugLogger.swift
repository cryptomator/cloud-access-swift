//
//  HTTPDebugLogger.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 15.11.22.
//  Copyright © 2022 Skymatic GmbH. All rights reserved.
//

import Foundation

enum HTTPDebugLogger {
	/// Whether the body of a request or response is logged. Callers pass `.omitted` for a body that contains credentials, e.g., a token or a pre-authenticated URL, so that only its length is logged.
	enum BodyLogging {
		case logged
		case omitted
	}

	/// How the URLs of a request or response are logged, including those in its URL-valued headers. Callers pass `.originOnly` for a URL that is a credential as a whole, e.g., a pre-authenticated upload URL with a token in its path, so that only its scheme, host and port are logged. The request and response logs show a URL on an origin other than the request's that way too, e.g., the pre-authenticated download URL that a request was redirected to.
	enum URLLogging {
		case redacted
		case originOnly
	}

	// MARK: - URLRequest

	/// - Parameter session: The session that the request runs on, e.g., `foreground` or `background <identifier>`, if it should be logged.
	static func logRequest(_ request: URLRequest, session: String? = nil, bodyLogging: BodyLogging = .logged, urlLogging: URLLogging = .redacted) {
		guard isCloudAccessLogEnabled(for: .debug) else {
			return
		}
		CloudAccessDDLogDebug("--> \(request.httpMethod ?? "nil") \(redactedURLString(request.url, urlLogging: urlLogging))")
		if let session {
			CloudAccessDDLogDebug("Session: \(session)")
		}
		logHeaders(request.allHTTPHeaderFields ?? [:], relativeTo: request.url, requestURL: request.url, urlLogging: urlLogging)
		let bodyType = logBody(request.httpBody, bodyLogging: bodyLogging, isEncoded: false)
		CloudAccessDDLogDebug("--> END \(request.httpMethod ?? "nil")\(endSuffix(of: bodyType, byteCount: request.httpBody?.count ?? -1))")
	}

	// MARK: - URLResponse

	/// - Parameter requestURL: The URL that the request was first sent to, before any redirect. Without one, every URL of the response is logged with `.originOnly`.
	static func logResponse(_ response: URLResponse, requestURL: URL?, with data: Data?, or localURL: URL?, bodyLogging: BodyLogging = .logged, urlLogging: URLLogging = .redacted) {
		guard isCloudAccessLogEnabled(for: .debug) else {
			return
		}
		let responseURLString = redactedURLString(response.url, requestURL: requestURL, urlLogging: urlLogging)
		guard let httpResponse = response as? HTTPURLResponse else {
			CloudAccessDDLogDebug("<-- \(responseURLString)")
			return
		}
		CloudAccessDDLogDebug("<-- \(httpResponse.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)) \(responseURLString)")
		let headerFields = httpResponse.allHeaderFields.reduce(into: [String: String]()) { result, header in
			if let key = header.key as? String {
				result[key] = "\(header.value)"
			}
		}
		logHeaders(headerFields, relativeTo: response.url, requestURL: requestURL, urlLogging: urlLogging)
		let bodyType: BodyType
		if localURL != nil {
			bodyType = .download
		} else {
			let isEncoded = httpResponse.value(forHTTPHeaderField: "Content-Encoding").map { $0.caseInsensitiveCompare("identity") != .orderedSame } ?? false
			bodyType = logBody(data, bodyLogging: bodyLogging, isEncoded: isEncoded)
		}
		CloudAccessDDLogDebug("<-- END HTTP\(endSuffix(of: bodyType, byteCount: data?.count ?? -1))")
	}

	// MARK: - Headers and Bodies

	private enum BodyType {
		case none
		case empty
		case encoded
		case download
		case plaintext
		case binary
		case omitted
	}

	private static func logHeaders(_ headerFields: [String: String], relativeTo baseURL: URL?, requestURL: URL?, urlLogging: URLLogging) {
		headerFields.sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
			.filter { !isExcludedHeader($0.key) }
			.forEach { CloudAccessDDLogDebug("\($0.key): \(redactedHeaderValue($0.value, forHeader: $0.key, relativeTo: baseURL, requestURL: requestURL, urlLogging: urlLogging))") }
	}

	/// Logs a nonempty body that is UTF-8 text and isn't omitted or encoded, and returns its type.
	private static func logBody(_ data: Data?, bodyLogging: BodyLogging, isEncoded: Bool) -> BodyType {
		guard let bodyData = data else {
			return .none
		}
		guard bodyLogging == .logged else {
			return .omitted
		}
		if isEncoded {
			return .encoded
		}
		if let body = String(data: bodyData, encoding: .utf8) {
			if body.isEmpty {
				return .empty
			} else {
				CloudAccessDDLogDebug("Body: \(body)")
				return .plaintext
			}
		} else {
			return .binary
		}
	}

	private static func endSuffix(of bodyType: BodyType, byteCount: Int) -> String {
		switch bodyType {
		case .none:
			return ""
		case .empty:
			return " (empty body)"
		case .encoded:
			return " (encoded body omitted)"
		case .download:
			return " (downloaded body omitted)"
		case .plaintext:
			return " (\(byteCount)-byte body)"
		case .binary:
			return " (binary \(byteCount)-byte body omitted)"
		case .omitted:
			return " (\(byteCount)-byte body omitted)"
		}
	}

	// MARK: - Helpers

	/// Returns the URL without its user info and fragment, and with every query value and every bare query component replaced, because these can contain credentials, e.g., the token of a pre-authenticated URL. With `.originOnly`, the path and query are replaced as a whole.
	static func redactedURLString(_ url: URL?, urlLogging: URLLogging = .redacted) -> String {
		guard let url else {
			return "nil"
		}
		guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
			return "<unparsable URL>"
		}
		let query = components.percentEncodedQuery
		components.user = nil
		components.password = nil
		components.query = nil
		components.fragment = nil
		if urlLogging == .originOnly {
			components.path = ""
			return components.string.map { $0 + "/<redacted>" } ?? "<unparsable URL>"
		}
		guard var urlString = components.string else {
			return "<unparsable URL>"
		}
		if let query {
			urlString += "?" + query.split(separator: "&", omittingEmptySubsequences: false).map { parameter in
				guard let separatorIndex = parameter.firstIndex(of: "=") else {
					return parameter.isEmpty ? "" : "<redacted>"
				}
				return "\(parameter[..<separatorIndex])=<redacted>"
			}.joined(separator: "&")
		}
		return urlString
	}

	private static func redactedHeaderValue(_ value: String, forHeader name: String, relativeTo baseURL: URL?, requestURL: URL?, urlLogging: URLLogging) -> String {
		let urlHeaderNames = ["Location", "Content-Location", "Destination"]
		guard urlHeaderNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
			return value
		}
		guard let url = URL(string: value, relativeTo: baseURL) else {
			return "<unparsable URL>"
		}
		return redactedURLString(url, requestURL: requestURL, urlLogging: urlLogging)
	}

	private static func redactedURLString(_ url: URL?, requestURL: URL?, urlLogging: URLLogging) -> String {
		guard let url, url.hasSameOrigin(as: requestURL) else {
			return redactedURLString(url, urlLogging: .originOnly)
		}
		return redactedURLString(url, urlLogging: urlLogging)
	}

	private static func isExcludedHeader(_ name: String) -> Bool {
		// Google's upload front end may send the `upload_id` of a resumable upload session, which is a credential, as `X-GUploader-UploadID`.
		let excludedNames = ["Authorization", "WWW-Authenticate", "Cookie", "Set-Cookie", "X-GUploader-UploadID"]
		return excludedNames
			.map { $0.caseInsensitiveCompare(name) == .orderedSame }
			.contains(true)
	}
}
