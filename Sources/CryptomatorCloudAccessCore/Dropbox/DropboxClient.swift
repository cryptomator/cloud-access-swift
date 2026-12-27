//
//  DropboxClient.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 21.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 Sends Dropbox API v2 requests for one account on a `SplitURLSession`.

 Requests are sent by a `BearerRequestSender`. A 429, a 5xx and a 409 for too many write operations are retried. A retry of a 429 waits for its `retry_after`, capped at 60 seconds. Transient transport errors are retried only for requests that are safe to repeat, because a repeated write could be applied twice.

 A folder creation or an `add` upload that is repeated after a 5xx can conflict with its own earlier attempt, so a taken name (`DropboxError.isNameTaken`) then throws the error of that 5xx. A repeated move or `overwrite` upload never conflicts with its own result, so its conflict is reported. So is that of an `update` upload, although it can conflict with its own result, because its caller compares the file again after any refusal.

 The `Dropbox-API-Arg` and `Dropbox-API-Result` headers are logged, because they hold paths and metadata but no credentials. Thrown errors never contain a request URL.
 */
final class DropboxClient: SplitSessionClient, Sendable {
	typealias TokenSource = any BearerTokenSource

	enum WriteMode: Equatable, Encodable, Sendable {
		case add
		case overwrite
		/// Replaces the file only if it still has the given `rev`. Otherwise, also if no file exists at the path, Dropbox answers with a conflict (`DropboxError.isNameTaken`).
		case update(rev: String)

		func encode(to encoder: any Encoder) throws {
			switch self {
			case .add:
				try "add".encode(to: encoder)
			case .overwrite:
				try "overwrite".encode(to: encoder)
			case let .update(rev):
				try [".tag": "update", "update": rev].encode(to: encoder)
			}
		}
	}

	private static let logLabel = "DropboxClient"

	private let transport: BearerHTTPTransport

	init(tokenSource: any BearerTokenSource, configuration: URLSessionConfiguration, metadataConfiguration: URLSessionConfiguration?, hooks: SplitURLSession.Hooks = SplitURLSession.Hooks(), registry: BackgroundURLSessionRegistry = .shared, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
		self.transport = BearerHTTPTransport(tokenSource: tokenSource, logLabel: DropboxClient.logLabel, configuration: configuration, metadataConfiguration: metadataConfiguration, hooks: hooks, registry: registry, sleep: sleep)
	}

	// MARK: - Operations

	func metadata(path: String) async throws -> DropboxMetadata {
		let request = try DropboxClient.rpcRequest("files/get_metadata", body: DropboxArgument.json(GetMetadataArgument(path: path)))
		return try await DropboxJSON.decode(DropboxMetadata.self, from: data(request, repeatable: true))
	}

	/// - Parameter path: The folder's path, or `""` for the root.
	func listFolder(path: String, limit: Int) async throws -> DropboxListFolderResult {
		let request = try DropboxClient.rpcRequest("files/list_folder", body: DropboxArgument.json(ListFolderArgument(path: path, limit: limit)))
		return try await DropboxJSON.decode(DropboxListFolderResult.self, from: data(request, repeatable: true))
	}

	func listFolderContinue(cursor: String) async throws -> DropboxListFolderResult {
		let request = try DropboxClient.rpcRequest("files/list_folder/continue", body: DropboxArgument.json(CursorArgument(cursor: cursor)))
		return try await DropboxJSON.decode(DropboxListFolderResult.self, from: data(request, repeatable: true))
	}

	/// Its response isn't decoded, so that a body that fails to parse can't fail a folder that was created.
	func createFolder(path: String) async throws {
		_ = try await data(DropboxClient.rpcRequest("files/create_folder_v2", body: DropboxArgument.json(CreateFolderArgument(path: path))), repeatable: false, canMeetOwnResult: true)
	}

	/**
	 Its response isn't decoded, so that a body that fails to parse can't fail an item that was deleted.

	 - Parameter isSentOnce: Whether an error response is thrown at once instead of being retried after a delay, during which another client could change what a check found.
	 */
	func delete(path: String, isSentOnce: Bool = false) async throws {
		_ = try await data(DropboxClient.rpcRequest("files/delete_v2", body: DropboxArgument.json(PathArgument(path: path))), repeatable: false, isSentOnce: isSentOnce)
	}

	/// Its response isn't decoded, so that a body that fails to parse can't fail an item that was moved.
	func move(from fromPath: String, to toPath: String) async throws {
		_ = try await data(DropboxClient.rpcRequest("files/move_v2", body: DropboxArgument.json(MoveArgument(fromPath: fromPath, toPath: toPath))), repeatable: false)
	}

	/// Its response, which carries the account's email, is never logged.
	func currentAccount() async throws -> DropboxAccount {
		let request = try DropboxClient.rpcRequest("users/get_current_account", body: Data("null".utf8))
		return try await DropboxJSON.decode(DropboxAccount.self, from: data(request, repeatable: true, bodyLogging: .omitted))
	}

	// MARK: - Transfers

	/**
	 Downloads the file to `stagingURL`, at which no item may exist.

	 The request is a `GET`, because the Files app shows no progress for a `POST` download task that a File Provider registers.

	 A background session resumes an interrupted `GET` with a range request. Dropbox ignores its `If-Range` header, so if the file has changed since, the system joins the start of the old content with the rest of the new. A resumed download, whose status is 206, is therefore checked against the file's `content_hash`.

	 - Returns: The file's metadata from the `Dropbox-API-Result` header.
	 - Throws: `DropboxError.unexpectedContent` if a resumed download doesn't match the `content_hash`.
	 */
	func download(path: String, to stagingURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> DropboxMetadata {
		let request = try DropboxClient.contentRequest("files/download", argument: PathArgument(path: path), hasBody: false)
		let handler = HTTPClientSupport.downloadHandler(movingTo: stagingURL, maxErrorBodyLength: HTTPClientSupport.maxErrorBodyLength)
		let (response, outcome) = try await transport.download(request, bodyLogging: .logged, handler: handler, policy: DropboxClient.policy(repeatable: true), progress: progress, onTaskCreation: onTaskCreation)
		_ = try DropboxClient.successfulBody(of: response, outcome, for: request)
		guard case .file = outcome.body, let result = response.value(forHTTPHeaderField: "Dropbox-API-Result") else {
			throw DropboxError.unexpectedContent
		}
		let metadata = try DropboxJSON.decode(DropboxMetadata.self, from: Data(result.utf8))
		if response.statusCode == 206, try DropboxContentHash.hash(ofFileAt: stagingURL) != metadata.contentHash {
			throw DropboxError.unexpectedContent
		}
		return metadata
	}

	/// Uploads the file in a single request, which Dropbox accepts for files below 150 MiB.
	func upload(from fileURL: URL, path: String, mode: WriteMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> DropboxMetadata {
		let request = try DropboxClient.contentRequest("files/upload", argument: CommitArgument(path: path, mode: mode), hasBody: true)
		var ambiguousStatusCode: Int?
		let policy = DropboxClient.policy(repeatable: false, onAmbiguousRetry: { ambiguousStatusCode = $0 })
		let (response, outcome) = try await transport.upload(request, fromFile: fileURL, bodyLogging: .logged, policy: policy, progress: progress, onTaskCreation: onTaskCreation)
		return try DropboxJSON.decode(DropboxMetadata.self, from: DropboxClient.successfulBody(of: response, outcome, for: request, ambiguousStatusCode: mode == .add ? ambiguousStatusCode : nil))
	}

	/// Starts an upload session without data. It is sent again after a transport error, because an unused session expires.
	func startUploadSession() async throws -> String {
		var request = try DropboxClient.contentRequest("files/upload_session/start", argument: StartArgument(close: false), hasBody: true)
		request.httpBody = Data()
		return try await DropboxJSON.decode(DropboxUploadSessionStart.self, from: data(request, repeatable: true)).sessionID
	}

	/**
	 Appends a chunk to the upload session from a file that holds just that chunk.

	 It is sent again after a transport error. If the lost attempt arrived, Dropbox answers the repeat with the offset to continue from.

	 - Returns: `nil` if Dropbox appended the chunk, or the offset that Dropbox expects if it rejected the offset.
	 */
	func appendToUploadSession(sessionID: String, offset: Int64, from chunkFileURL: URL, progress: Progress?) async throws -> Int64? {
		let request = try DropboxClient.contentRequest("files/upload_session/append_v2", argument: AppendArgument(cursor: CursorPosition(sessionId: sessionID, offset: offset), close: false), hasBody: true)
		let (response, outcome) = try await transport.upload(request, fromFile: chunkFileURL, bodyLogging: .logged, policy: DropboxClient.policy(repeatable: true), progress: progress, onTaskCreation: nil)
		if response.statusCode == 409, let errorResponse = DropboxErrorResponse.decode(from: outcome.data), DropboxErrorResponse.tags(of: errorResponse.errorSummary).first == "incorrect_offset", let correctOffset = errorResponse.error?.correctOffset {
			return correctOffset
		}
		_ = try DropboxClient.successfulBody(of: response, outcome, for: request)
		return nil
	}

	/// Commits the upload session without data. It isn't sent again after a transport error, because the lost attempt may have committed the file.
	func finishUploadSession(sessionID: String, offset: Int64, path: String, mode: WriteMode) async throws -> DropboxMetadata {
		var request = try DropboxClient.contentRequest("files/upload_session/finish", argument: FinishArgument(cursor: CursorPosition(sessionId: sessionID, offset: offset), commit: CommitArgument(path: path, mode: mode)), hasBody: true)
		request.httpBody = Data()
		return try await DropboxJSON.decode(DropboxMetadata.self, from: data(request, repeatable: false, canMeetOwnResult: mode == .add))
	}

	// MARK: - Requests

	/**
	 Sends a request on the metadata session and returns the body of its successful response.

	 - Parameter canMeetOwnResult: Whether a repeated request finds its name taken if an earlier attempt was applied.
	 */
	private func data(_ request: URLRequest, repeatable: Bool, isSentOnce: Bool = false, canMeetOwnResult: Bool = false, bodyLogging: HTTPDebugLogger.BodyLogging = .logged) async throws -> Data {
		var ambiguousStatusCode: Int?
		let policy = DropboxClient.policy(repeatable: repeatable, isSentOnce: isSentOnce, onAmbiguousRetry: { ambiguousStatusCode = $0 })
		let (response, outcome) = try await transport.data(request, bodyLogging: bodyLogging, policy: policy)
		return try DropboxClient.successfulBody(of: response, outcome, for: request, ambiguousStatusCode: canMeetOwnResult ? ambiguousStatusCode : nil)
	}

	/**
	 - Parameter repeatable: Whether the request is sent again after a transient transport error.
	 - Parameter isSentOnce: Whether no error response is retried. A rejected token is still refreshed.
	 - Parameter onAmbiguousRetry: Gets the status of each 5xx after which the request is repeated, because Dropbox may have applied that attempt.
	 */
	private static func policy(repeatable: Bool, isSentOnce: Bool = false, onAmbiguousRetry: @escaping (Int) -> Void = { _ in /* Nothing observes the retries. */ }) -> RetryPolicy {
		return RetryPolicy(retriesTransportErrors: repeatable, isRetryable: { response, outcome in
			!isSentOnce && DropboxError.isRetryable(statusCode: response.statusCode, summary: DropboxErrorResponse.decode(from: outcome.data)?.errorSummary)
		}, failure: DropboxClient.apiError(of:_:), retryDelay: DropboxClient.retryDelay(for:_:attempt:), refreshesUnauthorized: { response, outcome in
			!DropboxErrorResponse.isUserSuspended(summary: DropboxErrorResponse.summary(of: outcome.data, statusCode: response.statusCode))
		}, onAmbiguousRetry: onAmbiguousRetry)
	}

	/// Returns the `retry_after` of a 429's body, or else the delay of `Retry-After` or of the attempt, capped at 60 seconds.
	private static func retryDelay(for response: HTTPURLResponse, _ outcome: SplitURLSession.Outcome, attempt: Int) -> Duration {
		if response.statusCode == 429, let retryAfter = DropboxErrorResponse.decode(from: outcome.data)?.error?.retryAfter {
			// `Duration.seconds(_:)` traps on a huge value.
			return .seconds(min(max(retryAfter, 0), HTTPClientSupport.maxRetryDelay))
		}
		return HTTPClientSupport.retryDelay(for: response, attempt: attempt, now: Date())
	}

	/// An RPC request, whose argument is the JSON body. A route without an argument takes `null`.
	static func rpcRequest(_ route: String, body: Data) throws -> URLRequest {
		var request = try request("POST", host: "api.dropboxapi.com", route: route)
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		request.httpBody = body
		return request
	}

	/// A content request, whose argument is the `Dropbox-API-Arg` header. Without a `Content-Type`, URLSession would send a body as form data, which Dropbox rejects.
	private static func contentRequest(_ route: String, argument: some Encodable, hasBody: Bool) throws -> URLRequest {
		var request = try request(hasBody ? "POST" : "GET", host: "content.dropboxapi.com", route: route)
		try request.setValue(DropboxArgument.header(argument), forHTTPHeaderField: "Dropbox-API-Arg")
		if hasBody {
			request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
		}
		return request
	}

	private static func request(_ method: String, host: String, route: String) throws -> URLRequest {
		guard let url = URL(string: "https://\(host)/2/\(route)") else {
			throw URLError(.badURL)
		}
		return HTTPClientSupport.request(method, url)
	}

	// MARK: - Outcomes

	/**
	 Returns the body of a successful response.

	 - Parameter ambiguousStatusCode: The status of a 5xx with which Dropbox answered an earlier attempt, if that attempt's own result may hold the name. If the name is taken, the error of that status is thrown.
	 */
	private static func successfulBody(of response: HTTPURLResponse, _ outcome: SplitURLSession.Outcome, for request: URLRequest, ambiguousStatusCode: Int? = nil) throws -> Data {
		do {
			return try HTTPClientSupport.successfulBody(of: response, outcome, for: request, urlLogging: .redacted, label: logLabel) { response, outcome in
				(200 ... 299).contains(response.statusCode) ? nil : apiError(of: response, outcome)
			}
		} catch let error as DropboxError where error.isNameTaken {
			// Replaced only here, so that the failure log keeps the 409.
			throw ambiguousStatusCode.map { DropboxError.apiError(statusCode: $0, summary: nil) } ?? error
		}
	}

	static func apiError(of response: HTTPURLResponse, _ outcome: SplitURLSession.Outcome) -> DropboxError {
		return .apiError(statusCode: response.statusCode, summary: DropboxErrorResponse.summary(of: outcome.data, statusCode: response.statusCode))
	}
}

// MARK: - Arguments

private struct PathArgument: Encodable {
	let path: String
}

private struct GetMetadataArgument: Encodable {
	let path: String
	let includeMediaInfo = false
	let includeDeleted = false
	let includeHasExplicitSharedMembers = false
}

private struct ListFolderArgument: Encodable {
	let path: String
	let limit: Int
	let recursive = false
	let includeMountedFolders = true
	let includeNonDownloadableFiles = true
}

private struct CursorArgument: Encodable {
	let cursor: String
}

private struct CreateFolderArgument: Encodable {
	let path: String
	let autorename = false
}

private struct MoveArgument: Encodable {
	let fromPath: String
	let toPath: String
	let allowSharedFolder = false
	let autorename = false
	let allowOwnershipTransfer = false
}

private struct CommitArgument: Encodable {
	let path: String
	let mode: DropboxClient.WriteMode
	let autorename = false
	let mute = false
	let strictConflict = true
}

private struct StartArgument: Encodable {
	let close: Bool
}

private struct CursorPosition: Encodable {
	let sessionId: String
	let offset: Int64
}

private struct AppendArgument: Encodable {
	let cursor: CursorPosition
	let close: Bool
}

private struct FinishArgument: Encodable {
	let cursor: CursorPosition
	let commit: CommitArgument
}
