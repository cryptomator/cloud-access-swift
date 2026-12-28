//
//  GoogleDriveClient.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 21.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 Sends Google Drive API requests for one account on a `SplitURLSession`.

 Requests are sent by a `BearerRequestSender`. The requests of an upload follow the sender's rules in a loop of their own. A 408, 429, 500, 502, 503, 504 and a 403 for exceeded rate limits are retried. Transport errors are retried only for a `GET` and for the requests of an upload that create nothing, because a repeated `POST` could create an item twice.

 An upload logs its session URL, which is a credential, only as origin or with its query redacted. Thrown errors never contain a request URL.
 */
final class GoogleDriveClient: SplitSessionClient, Sendable {
	typealias TokenSource = any BearerTokenSource

	private static let logLabel = "GoogleDriveClient"
	private static let uploadFields = "id,name,modifiedTime,size,headRevisionId,mimeType"
	private static let versionUploadFields = "id,title,modifiedDate,fileSize,mimeType,labels(trashed)"

	private let tokenSource: any BearerTokenSource
	private let transport: BearerHTTPTransport
	private let sleep: @Sendable (Duration) async throws -> Void

	init(tokenSource: any BearerTokenSource, configuration: URLSessionConfiguration, metadataConfiguration: URLSessionConfiguration?, hooks: SplitURLSession.Hooks = SplitURLSession.Hooks(), registry: BackgroundURLSessionRegistry = .shared, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
		self.tokenSource = tokenSource
		self.transport = BearerHTTPTransport(tokenSource: tokenSource, logLabel: GoogleDriveClient.logLabel, configuration: configuration, metadataConfiguration: metadataConfiguration, hooks: hooks, registry: registry, sleep: sleep)
		self.sleep = sleep
	}

	// MARK: - Operations

	func file(id: String, fields: String) async throws -> GoogleDriveFile {
		let url = try GoogleDriveClient.apiURL(GoogleDriveClient.filePath(id: id), parameters: [("supportsAllDrives", "true"), ("fields", fields)])
		return try await GoogleDriveJSON.decode(GoogleDriveFile.self, from: data(HTTPClientSupport.request("GET", url)))
	}

	/// Requests a file from version 2 of the API, whose `etag` is the condition of `uploadFileVersion(from:fileID:ifMatch:progress:onTaskCreation:)`.
	func v2File(id: String, fields: String) async throws -> GoogleDriveV2File {
		let url = try GoogleDriveClient.url(path: "/drive/v2" + GoogleDriveClient.filePath(id: id), parameters: [("supportsAllDrives", "true"), ("fields", fields)])
		return try await GoogleDriveJSON.decode(GoogleDriveV2File.self, from: data(HTTPClientSupport.request("GET", url)))
	}

	/// - Parameter query: A search query, see `query(inFolder:named:)`.
	func files(query: String, pageSize: Int?, pageToken: String?, fields: String) async throws -> GoogleDriveFileList {
		var parameters = [("q", query), ("supportsAllDrives", "true"), ("includeItemsFromAllDrives", "true")]
		if let pageSize {
			parameters.append(("pageSize", String(pageSize)))
		}
		if let pageToken {
			parameters.append(("pageToken", pageToken))
		}
		parameters.append(("fields", fields))
		return try await GoogleDriveJSON.decode(GoogleDriveFileList.self, from: data(HTTPClientSupport.request("GET", GoogleDriveClient.apiURL("/files", parameters: parameters))))
	}

	func createFolder(name: String, parentID: String) async throws -> GoogleDriveFile {
		let request = try HTTPClientSupport.request("POST", GoogleDriveClient.apiURL("/files", parameters: [("supportsAllDrives", "true")]), json: GoogleDriveFileMetadata(name: name, parents: [parentID], mimeType: GoogleDriveJSON.folderMimeType), charset: "UTF-8")
		return try await GoogleDriveJSON.decode(GoogleDriveFile.self, from: data(request))
	}

	/// - Parameter isSentOnce: Whether an error response is thrown at once instead of being retried after a delay, during which another client could change what a check found.
	func delete(id: String, isSentOnce: Bool = false) async throws {
		_ = try await data(HTTPClientSupport.request("DELETE", GoogleDriveClient.apiURL(GoogleDriveClient.filePath(id: id), parameters: [("supportsAllDrives", "true")])), isSentOnce: isSentOnce)
	}

	/// Renames the item, and moves it if `addParents` and `removeParents` are given.
	func update(id: String, name: String, addParents: String?, removeParents: String?, fields: String) async throws -> GoogleDriveFile {
		var parameters = [("supportsAllDrives", "true")]
		if let addParents, let removeParents {
			parameters += [("addParents", addParents), ("removeParents", removeParents)]
		}
		parameters.append(("fields", fields))
		let request = try HTTPClientSupport.request("PATCH", GoogleDriveClient.apiURL(GoogleDriveClient.filePath(id: id), parameters: parameters), json: GoogleDriveFileMetadata(name: name, parents: nil, mimeType: nil), charset: "UTF-8")
		return try await GoogleDriveJSON.decode(GoogleDriveFile.self, from: data(request))
	}

	/// Its response, which carries the account's email, is never logged.
	func about() async throws -> GoogleDriveAbout {
		let request = try HTTPClientSupport.request("GET", GoogleDriveClient.apiURL("/about", parameters: [("fields", "user(emailAddress)")]))
		return try await GoogleDriveJSON.decode(GoogleDriveAbout.self, from: data(request, bodyLogging: .omitted))
	}

	/// The query of all items in a folder, those in the trash included.
	static func query(inFolderIncludingTrash folderID: String) -> String {
		return "'\(escapedQueryValue(folderID))' in parents"
	}

	/// The query of the items in a folder that aren't trashed and, if a name is given, whose names contain it. Google matches `name contains` by prefix of words, so the caller compares the names.
	static func query(inFolder folderID: String, named name: String? = nil) -> String {
		var query = query(inFolderIncludingTrash: folderID)
		if let name {
			query += " and name contains '\(escapedQueryValue(name))'"
		}
		return query + " and trashed = false"
	}

	private static func escapedQueryValue(_ value: String) -> String {
		return value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
	}

	// MARK: - Transfers

	/// Downloads the content of the file to `stagingURL`, at which no item may exist.
	func download(fileID: String, to stagingURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws {
		let request = try HTTPClientSupport.request("GET", GoogleDriveClient.url(path: "/download/drive/v3" + GoogleDriveClient.filePath(id: fileID), parameters: [("alt", "media"), ("supportsAllDrives", "true")]))
		let handler = HTTPClientSupport.downloadHandler(movingTo: stagingURL, maxErrorBodyLength: HTTPClientSupport.maxErrorBodyLength)
		let (response, outcome) = try await transport.download(request, bodyLogging: .omitted, handler: handler, policy: GoogleDriveClient.policy(for: request), progress: progress, onTaskCreation: onTaskCreation)
		_ = try GoogleDriveClient.successfulBody(of: response, outcome, for: request)
		guard case .file = outcome.body else {
			throw GoogleDriveError.unexpectedContent
		}
	}

	/**
	 Uploads the file as a new file into the folder, or as new content of an existing file, with one resumable upload session that receives the whole file in each `PUT` rather than in chunks.

	 The requests of the upload share one budget of 5 attempts and one refresh. Its session request and status query create nothing, so they are also sent again after a transport error. Once a `PUT` was sent, its failure doesn't prove that Drive didn't create the file, so the upload asks the session for its status instead of starting a new session. It sends the file again only if no byte arrived, and otherwise fails, leaving the partial session to expire.

	 - Parameter name: The name of a new file. An existing file keeps its name, which differs from the path's name if the file is a shortcut's target.
	 - Parameter onTaskCreation: Gets the task of the first `PUT`.
	 */
	// swiftlint:disable:next function_parameter_count
	func upload(from localFile: LocalUploadFile, name: String, parentID: String, existingFileID: String?, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> GoogleDriveFile {
		let sessionRequest = try GoogleDriveClient.uploadSessionRequest(name: name, parentID: parentID, existingFileID: existingFileID, fileSize: localFile.size)
		return try await performResumableUpload(from: localFile, sessionRequest: sessionRequest, progress: progress, onTaskCreation: onTaskCreation)
	}

	/**
	 Uploads the file as new content of an existing file if that file still has the `etag`, with a resumable upload session like `upload(from:name:parentID:existingFileID:progress:onTaskCreation:)`.

	 It uses version 2 of the API, because version 3 has no `etag` and ignores `If-Match`. Google recommends version 3 but has announced no shutdown of version 2.

	 Drive checks the `etag` when it receives the file and answers the `PUT` with a 412 if the file has another one. It answers 404 if the file is gone. If the file was moved to the trash after its `etag` was read, Drive stores the content and leaves the file in the trash, which the returned file reports.

	 - Parameter eTag: The `etag` of the file in version 2 of the API.
	 - Parameter onTaskCreation: Gets the task of the first `PUT`.
	 */
	func uploadFileVersion(from localFile: LocalUploadFile, fileID: String, ifMatch eTag: String, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> GoogleDriveV2File {
		let sessionRequest = try GoogleDriveClient.versionUploadSessionRequest(fileID: fileID, ifMatch: eTag, fileSize: localFile.size)
		return try await performResumableUpload(from: localFile, sessionRequest: sessionRequest, progress: progress, onTaskCreation: onTaskCreation)
	}

	/// - Returns: The uploaded file, decoded from the response of the API version that the session request went to.
	private func performResumableUpload<File: Decodable>(from localFile: LocalUploadFile, sessionRequest: URLRequest, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> File {
		var upload = ResumableUpload(sessionRequest: sessionRequest)
		try Task.checkCancellation()
		upload.accessToken = try await tokenSource.accessToken()
		while true {
			try Task.checkCancellation()
			switch upload.step {
			case .createSession:
				try await createSession(&upload)
			case let .put(sessionURL):
				if let file: File = try await put(localFile.url, to: sessionURL, progress: progress, onTaskCreation: onTaskCreation, &upload) {
					return file
				}
			case let .queryStatus(sessionURL):
				if let file: File = try await queryStatus(of: sessionURL, fileSize: localFile.size, &upload) {
					return file
				}
			}
		}
	}

	private func createSession(_ upload: inout ResumableUpload) async throws {
		// The session is of no use without an attempt left for its `PUT`.
		try upload.startAttempt(reserving: 1)
		let request = upload.sessionRequest
		let outcome = try await transport.session.data(upload.authorized(request), bodyLimit: HTTPClientSupport.maxErrorBodyLength, bodyLogging: .logged)
		if let response = try await handleOutcome(outcome, of: request, reserving: 1, in: &upload) {
			upload.step = try .put(HTTPClientSupport.uploadSessionURL(response.value(forHTTPHeaderField: "Location"), onDomain: "googleapis.com", orThrow: GoogleDriveError.unexpectedContent))
		}
	}

	/// - Returns: The uploaded file, or `nil` if the upload continues.
	private func put<File: Decodable>(_ fileURL: URL, to sessionURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?, _ upload: inout ResumableUpload) async throws -> File? {
		try upload.startAttempt()
		// Each further `PUT` adds a unit, so that its task's progress doesn't push the total past complete.
		let taskHook = upload.hasSentFile ? nil : onTaskCreation
		if upload.hasSentFile {
			progress?.totalUnitCount += 1
		}
		upload.hasSentFile = true
		var request = HTTPClientSupport.request("PUT", sessionURL)
		request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
		let outcome = try await transport.session.upload(upload.authorized(request), fromFile: fileURL, bodyLimit: HTTPClientSupport.maxErrorBodyLength, bodyLogging: .logged, urlLogging: .originOnly, progress: progress, cancelsBeforeResume: true, onTaskCreation: taskHook)
		guard let response = try await handleOutcome(outcome, of: request, reserving: 0, in: &upload) else {
			upload.step = .queryStatus(sessionURL)
			return nil
		}
		switch response.statusCode {
		case 200, 201:
			return try GoogleDriveJSON.decode(File.self, from: outcome.data ?? Data())
		default:
			throw GoogleDriveClient.uploadError(of: response, outcome, for: request)
		}
	}

	/// - Returns: The uploaded file, or `nil` if the upload continues.
	private func queryStatus<File: Decodable>(of sessionURL: URL, fileSize: Int64, _ upload: inout ResumableUpload) async throws -> File? {
		try upload.startAttempt()
		var request = HTTPClientSupport.request("PUT", sessionURL)
		request.setValue("bytes */\(fileSize)", forHTTPHeaderField: "Content-Range")
		request.httpBody = Data()
		let outcome = try await transport.session.data(upload.authorized(request), bodyLimit: HTTPClientSupport.maxErrorBodyLength, bodyLogging: .logged)
		guard let response = try await handleOutcome(outcome, of: request, reserving: 0, in: &upload) else {
			return nil
		}
		switch response.statusCode {
		case 200, 201:
			return try GoogleDriveJSON.decode(File.self, from: outcome.data ?? Data())
		case 308 where response.value(forHTTPHeaderField: "Range") == nil:
			// No byte arrived, so the file is sent again to the same session.
			upload.step = .put(sessionURL)
			return nil
		case 308:
			// Part of the file arrived, which this upload can't continue, because it sends the whole file in one `PUT`.
			GoogleDriveClient.logFailure(of: request, with: "a partial upload")
			throw convertingNetworkConnectionError(upload.lastFailure ?? GoogleDriveError.unexpectedContent)
		default:
			throw GoogleDriveClient.uploadError(of: response, outcome, for: request)
		}
	}

	/**
	 Handles the outcome of an upload's request. After a retryable failure, the upload continues after a wait, and after the first 401, it continues after a refresh: the session request and the status query are sent again, and a failed `PUT` is followed by the status query.

	 - Parameter reservedAttemptCount: The attempts that must remain after the next one.
	 - Returns: The response to evaluate, or `nil` if the upload continues.
	 */
	private func handleOutcome(_ outcome: SplitURLSession.Outcome, of request: URLRequest, reserving reservedAttemptCount: Int, in upload: inout ResumableUpload) async throws -> HTTPURLResponse? {
		let response: HTTPURLResponse
		do {
			response = try HTTPClientSupport.httpResponse(of: outcome)
		} catch {
			GoogleDriveClient.logFailure(of: request, with: error)
			guard GoogleDriveClient.isTransient(error) else {
				throw convertingNetworkConnectionError(error)
			}
			upload.lastFailure = error
			try upload.checkAttemptLeft(reserving: reservedAttemptCount)
			try await sleep(.seconds(HTTPClientSupport.retryDelay(forRetry: upload.attemptCount)))
			return nil
		}
		if response.statusCode == 401, !upload.hasRefreshed {
			upload.lastFailure = GoogleDriveClient.uploadError(of: response, outcome, for: request)
			try upload.checkAttemptLeft(reserving: reservedAttemptCount)
			try await refresh(&upload)
			return nil
		}
		if GoogleDriveClient.isRetryable(response, outcome) {
			upload.lastFailure = GoogleDriveClient.uploadError(of: response, outcome, for: request)
			try upload.checkAttemptLeft(reserving: reservedAttemptCount)
			try await sleep(HTTPClientSupport.retryDelay(for: response, attempt: upload.attemptCount, now: Date()))
			return nil
		}
		if (200 ... 299).contains(response.statusCode) || response.statusCode == 308 {
			return response
		}
		throw GoogleDriveClient.uploadError(of: response, outcome, for: request)
	}

	private func refresh(_ upload: inout ResumableUpload) async throws {
		upload.hasRefreshed = true
		try Task.checkCancellation()
		upload.accessToken = try await tokenSource.refresh(rejecting: upload.accessToken)
	}

	// MARK: - Requests

	/// Sends a request on the metadata session and returns the body of its successful response.
	private func data(_ request: URLRequest, isSentOnce: Bool = false, bodyLogging: HTTPDebugLogger.BodyLogging = .logged) async throws -> Data {
		let (response, outcome) = try await transport.data(request, bodyLogging: bodyLogging, policy: GoogleDriveClient.policy(for: request, isSentOnce: isSentOnce))
		return try GoogleDriveClient.successfulBody(of: response, outcome, for: request)
	}

	/// - Parameter isSentOnce: Whether no error response is retried. A rejected token is still refreshed.
	private static func policy(for request: URLRequest, isSentOnce: Bool = false) -> RetryPolicy {
		return RetryPolicy(retriesTransportErrors: request.httpMethod == "GET", isRetryable: { !isSentOnce && GoogleDriveClient.isRetryable($0, $1) }, failure: { response, outcome in GoogleDriveClient.apiError(of: response, outcome, for: request) })
	}

	private static func isRetryable(_ response: HTTPURLResponse, _ outcome: SplitURLSession.Outcome) -> Bool {
		let reason = response.statusCode == 403 ? errorResponse(of: outcome)?.error?.errors?.first?.reason : nil
		return GoogleDriveError.isRetryable(statusCode: response.statusCode, reason: reason)
	}

	private static func isTransient(_ error: Error) -> Bool {
		return (error as? URLError).map(HTTPClientSupport.isTransient) ?? false
	}

	private static func uploadSessionRequest(name: String, parentID: String, existingFileID: String?, fileSize: Int64) throws -> URLRequest {
		let parameters = [("uploadType", "resumable"), ("supportsAllDrives", "true"), ("fields", uploadFields)]
		var request = if let existingFileID {
			try HTTPClientSupport.request("PATCH", url(path: "/upload/drive/v3" + filePath(id: existingFileID), parameters: parameters), json: GoogleDriveFileMetadata(name: nil, parents: nil, mimeType: nil), charset: "UTF-8")
		} else {
			try HTTPClientSupport.request("POST", url(path: "/upload/drive/v3/files", parameters: parameters), json: GoogleDriveFileMetadata(name: name, parents: [parentID], mimeType: nil), charset: "UTF-8")
		}
		setUploadHeaders(of: &request, fileSize: fileSize)
		return request
	}

	private static func versionUploadSessionRequest(fileID: String, ifMatch eTag: String, fileSize: Int64) throws -> URLRequest {
		let parameters = [("uploadType", "resumable"), ("supportsAllDrives", "true"), ("fields", versionUploadFields)]
		var request = try HTTPClientSupport.request("PUT", url(path: "/upload/drive/v2" + filePath(id: fileID), parameters: parameters), json: GoogleDriveFileMetadata(name: nil, parents: nil, mimeType: nil), charset: "UTF-8")
		request.setValue(eTag, forHTTPHeaderField: "If-Match")
		setUploadHeaders(of: &request, fileSize: fileSize)
		return request
	}

	private static func setUploadHeaders(of sessionRequest: inout URLRequest, fileSize: Int64) {
		sessionRequest.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
		sessionRequest.setValue(String(fileSize), forHTTPHeaderField: "X-Upload-Content-Length")
	}

	private static func filePath(id: String) -> String {
		return "/files/\(HTTPClientSupport.pathComponent(id))"
	}

	private static func apiURL(_ path: String, parameters: [(String, String)]) throws -> URL {
		return try url(path: "/drive/v3\(path)", parameters: parameters)
	}

	private static func url(path percentEncodedPath: String, parameters: [(String, String)]) throws -> URL {
		return try HTTPClientSupport.url(host: "www.googleapis.com", percentEncodedPath: percentEncodedPath, parameters: parameters)
	}

	// MARK: - Outcomes

	private static func successfulBody(of response: HTTPURLResponse, _ outcome: SplitURLSession.Outcome, for request: URLRequest) throws -> Data {
		return try HTTPClientSupport.successfulBody(of: response, outcome, for: request, urlLogging: .redacted, label: logLabel) { response, outcome in
			(200 ... 299).contains(response.statusCode) ? nil : apiError(of: response, outcome, for: request)
		}
	}

	private static func apiError(of response: HTTPURLResponse, _ outcome: SplitURLSession.Outcome, for request: URLRequest) -> GoogleDriveError {
		let body = errorResponse(of: outcome)?.error
		let message = HTTPClientSupport.hasRequestOrigin(response, of: request) ? body?.message : nil
		return .apiError(statusCode: response.statusCode, reason: body?.errors?.first?.reason, message: message)
	}

	/// Returns the error of an upload's unsuccessful response and logs it.
	private static func uploadError(of response: HTTPURLResponse, _ outcome: SplitURLSession.Outcome, for request: URLRequest) -> GoogleDriveError {
		let error = apiError(of: response, outcome, for: request)
		logFailure(of: request, with: error)
		return error
	}

	private static func errorResponse(of outcome: SplitURLSession.Outcome) -> GoogleDriveErrorResponse? {
		return outcome.data.flatMap { try? JSONDecoder().decode(GoogleDriveErrorResponse.self, from: $0) }
	}

	/// An upload's requests go to its session URL, which is a credential, so their URLs are logged only as origins.
	private static func logFailure(of request: URLRequest, with failure: Any) {
		HTTPClientSupport.logFailure(of: request, urlLogging: .originOnly, with: failure, label: logLabel)
	}
}

/// The state of one resumable upload, whose requests share one budget of attempts and one refresh.
private struct ResumableUpload {
	enum Step {
		case createSession
		case put(URL)
		case queryStatus(URL)
	}

	let sessionRequest: URLRequest
	var step = Step.createSession
	var accessToken = ""
	var attemptCount = 0
	var hasSentFile = false
	var hasRefreshed = false
	/// The latest failure of the upload's requests, which the upload throws once no attempt is left or part of the file arrived.
	var lastFailure: Error?

	/**
	 Counts an attempt.

	 - Parameter reservedAttemptCount: The attempts that must remain after this one.
	 - Throws: The last failure if not enough attempts are left.
	 */
	mutating func startAttempt(reserving reservedAttemptCount: Int = 0) throws {
		try checkAttemptLeft(reserving: reservedAttemptCount)
		attemptCount += 1
	}

	/**
	 Checks that another attempt is left, before the upload waits or refreshes for it.

	 - Parameter reservedAttemptCount: The attempts that must remain after the next one.
	 - Throws: The last failure if not enough attempts are left.
	 */
	func checkAttemptLeft(reserving reservedAttemptCount: Int = 0) throws {
		guard attemptCount + 1 + reservedAttemptCount <= BearerRequestSender.maxAttemptCount else {
			throw lastFailure.map(convertingNetworkConnectionError) ?? GoogleDriveError.unexpectedContent
		}
	}

	func authorized(_ request: URLRequest) -> URLRequest {
		var request = request
		request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
		return request
	}
}
