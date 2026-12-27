//
//  PCloudClient.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 19.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 Sends pCloud API requests for one account on a `SplitURLSession`.

 Every call except a transfer is a form-encoded `POST` to the API host of the login, with the login's access token in its body. Uploads send the token in the `Authorization` header, and downloads send only the download tag of their file link as a cookie. Reads are retried after transient failures; mutations, uploads and downloads aren't.

 Log lines omit request and response bodies, which carry the access token, the file-link path and the download tag. They show a file-link URL only as its origin. Thrown errors never contain a request URL.
 */
final class PCloudClient: SplitSessionClient, Sendable {
	typealias TokenSource = any PCloudTokenSource

	private static let maxRetryCount = 3
	private static let formatParameters = [("iconformat", "id"), ("timeformat", "timestamp")]

	private let tokenSource: any PCloudTokenSource
	private let session: SplitURLSession
	private let sleep: @Sendable (Duration) async throws -> Void

	init(tokenSource: any PCloudTokenSource, configuration: URLSessionConfiguration, metadataConfiguration: URLSessionConfiguration?, hooks: SplitURLSession.Hooks = SplitURLSession.Hooks(), registry: BackgroundURLSessionRegistry = .shared, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
		self.tokenSource = tokenSource
		self.session = SplitURLSession(configuration: configuration, metadataConfiguration: metadataConfiguration, hooks: hooks, registry: registry)
		self.sleep = sleep
	}

	// MARK: - Operations

	func userInfoEmail() async throws -> String {
		return try await PCloudJSON.email(in: call("userinfo", parameters: [], isIdempotent: true))
	}

	/**
	 Downloads the listing of the folder to `fileURL`, where it stays after it was read once in full.

	 The listing has no paging, so its body holds the whole folder, however large. It is therefore streamed to the file and read in chunks, and its children are read from the file later.

	 - Throws: `PCloudError.unexpectedContent` if the listing has no folder metadata that `JSONDecoder` can decode, or has `contents` that is neither `null` nor an array of objects.
	 */
	func listFolder(_ folderID: UInt64, to fileURL: URL) async throws -> PCloudFolderListing {
		let summary = try await perform("listfolder", parameters: [("folderid", String(folderID)), ("recursive", "0")] + PCloudClient.formatParameters, isIdempotent: true, send: { request in
			// A retried attempt's download is moved to the same file, at which no item may exist.
			try? FileManager.default.removeItem(at: fileURL)
			return try await self.session.download(request, route: .metadata, handler: HTTPClientSupport.downloadHandler(movingTo: fileURL, maxErrorBodyLength: HTTPClientSupport.maxErrorBodyLength), bodyLogging: .omitted, urlLogging: .redacted, progress: nil, cancelsBeforeResume: false, onTaskCreation: nil)
		}, read: PCloudClient.successfulListing(of:))
		guard summary.metadata == .object, summary.contents != .other else {
			throw PCloudError.unexpectedContent
		}
		return try PCloudFolderListing(folder: PCloudJSON.folder(fromFields: summary.folderFields), hasContents: summary.contents == .objects, fileURL: fileURL)
	}

	/// - Parameter isRepeatable: Whether a transient failure is retried as in `call(_:parameters:isIdempotent:)`.
	func stat(fileID: UInt64, isRepeatable: Bool = true) async throws -> PCloudMetadata {
		return try await PCloudJSON.metadata(in: call("stat", parameters: [("fileid", String(fileID))] + PCloudClient.formatParameters, isIdempotent: isRepeatable))
	}

	/// - Throws: `PCloudError.fileLinkNotFound` if the link has no host.
	func getFileLink(fileID: UInt64) async throws -> PCloudFileLink {
		let fileLink = try await PCloudJSON.fileLink(in: call("getfilelink", parameters: [("fileid", String(fileID)), ("timeformat", "timestamp")], isIdempotent: true))
		guard !fileLink.hosts.isEmpty else {
			throw PCloudError.fileLinkNotFound
		}
		return fileLink
	}

	func createFolder(name: String, parentID: UInt64) async throws -> PCloudMetadata {
		return try await PCloudJSON.metadata(in: call("createfolder", parameters: [("name", name), ("folderid", String(parentID))] + PCloudClient.formatParameters, isIdempotent: false))
	}

	func renameFolder(_ folderID: UInt64, toParent parentID: UInt64, name: String) async throws -> PCloudMetadata {
		return try await PCloudJSON.metadata(in: call("renamefolder", parameters: [("folderid", String(folderID)), ("tofolderid", String(parentID)), ("toname", name)] + PCloudClient.formatParameters, isIdempotent: false))
	}

	func deleteFolderRecursive(_ folderID: UInt64) async throws {
		_ = try await call("deletefolderrecursive", parameters: [("folderid", String(folderID))], isIdempotent: false)
	}

	func renameFile(_ fileID: UInt64, toParent parentID: UInt64, name: String) async throws -> PCloudMetadata {
		return try await PCloudJSON.metadata(in: call("renamefile", parameters: [("fileid", String(fileID)), ("tofolderid", String(parentID)), ("toname", name)] + PCloudClient.formatParameters, isIdempotent: false))
	}

	func deleteFile(_ fileID: UInt64) async throws {
		_ = try await call("deletefile", parameters: [("fileid", String(fileID))] + PCloudClient.formatParameters, isIdempotent: false)
	}

	// MARK: - Transfers

	/**
	 Uploads the file as `name` into the folder, replacing a file of that name.

	 pCloud doesn't document `ifhash`. Its own sync client `pclsync` sends it. If the file of that name has another hash, pCloud keeps it, stores the upload as a conflicted copy beside it and reports success (see `PCloudUploadedFile.conflictedCopyID(insteadOf:)`). If there is no file of that name, pCloud creates it. A server that ignored the parameter would replace the file whatever its hash.

	 - Parameter hash: The `PCloudMetadata.hash` that the replaced file must still have, or `nil` to replace it whatever its hash.
	 */
	// swiftlint:disable:next function_parameter_count
	func upload(fromFile fileURL: URL, parentID: UInt64, name: String, ifHash hash: UInt64?, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> PCloudUploadedFile {
		let login = try tokenSource.login()
		let condition = hash.map { [("ifhash", String($0))] } ?? []
		let parameters = [("folderid", String(parentID)), ("filename", name), ("nopartial", "1")] + condition + PCloudClient.formatParameters
		var request = try PCloudClient.request(for: "uploadfile", host: login.apiHost, queryParameters: parameters, contentType: "application/octet-stream")
		// The token stays out of the query, because the system logs the URL of a failed request.
		request.setValue("Bearer \(login.accessToken)", forHTTPHeaderField: "Authorization")
		let outcome = try await session.upload(request, fromFile: fileURL, bodyLimit: HTTPClientSupport.maxErrorBodyLength, bodyLogging: .omitted, urlLogging: .redacted, progress: progress, cancelsBeforeResume: true, onTaskCreation: onTaskCreation)
		do {
			return try PCloudJSON.uploadedFile(in: PCloudClient.successfulBody(of: outcome))
		} catch {
			PCloudClient.logFailure(of: "uploadfile", with: error)
			throw PCloudClient.converted(error)
		}
	}

	/// Downloads the file of the link to `stagingURL`, at which no item may exist.
	func download(_ fileLink: PCloudFileLink, to stagingURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws {
		var components = URLComponents()
		components.scheme = "https"
		components.host = fileLink.hosts.first
		components.path = fileLink.path
		guard let url = components.url else {
			throw PCloudError.unexpectedContent
		}
		var request = URLRequest(url: url)
		request.setValue("dwltag=\(fileLink.dwltag)", forHTTPHeaderField: "Cookie")
		let outcome = try await session.download(request, route: .transfer, handler: HTTPClientSupport.downloadHandler(movingTo: stagingURL, maxErrorBodyLength: HTTPClientSupport.maxErrorBodyLength), bodyLogging: .omitted, urlLogging: .originOnly, progress: progress, cancelsBeforeResume: true, onTaskCreation: onTaskCreation)
		do {
			_ = try PCloudClient.successfulFile(of: outcome)
		} catch {
			PCloudClient.logFailure(of: "file link download", with: error, describe: PCloudError.descriptionWithoutMessage(of:))
			throw PCloudClient.converted(error)
		}
	}

	// MARK: - Requests

	/**
	 Calls the API method and returns the body of its successful result.

	 An idempotent call is retried up to three times if its failure is transient. A transient failure is a connection that couldn't be made, dropped or timed out (including DNS and TLS failures), a throttling or server status, a 2xx response that isn't a pCloud result, or an API code for too many actions or an internal error. A retry waits for the response's `Retry-After`, capped at 60 seconds, or else for a random exponential delay.

	 Every attempt reads the login again.

	 A cancelled task stops the call instead of retrying it, also during the wait before a retry. The first attempt is sent and a running attempt finishes either way.
	 */
	func call(_ command: String, parameters: [(String, String)], isIdempotent: Bool) async throws -> Data {
		return try await perform(command, parameters: parameters, isIdempotent: isIdempotent, send: { request in
			try await self.session.data(request, bodyLimit: HTTPClientSupport.maxMetadataBodyLength, bodyLogging: .omitted)
		}, read: PCloudClient.successfulBody(of:))
	}

	/// Sends the API method's form `POST` with `send` and reads its outcome with `read`, retrying as `call(_:parameters:isIdempotent:)` does.
	private func perform<T>(_ command: String, parameters: [(String, String)], isIdempotent: Bool, send: (URLRequest) async throws -> SplitURLSession.Outcome, read: (SplitURLSession.Outcome) throws -> T) async throws -> T {
		var retryCount = 0
		while true {
			let login = try tokenSource.login()
			var request = try PCloudClient.request(for: command, host: login.apiHost, queryParameters: [], contentType: "application/x-www-form-urlencoded")
			request.httpBody = Data(HTTPClientSupport.formEncoded([("access_token", login.accessToken)] + parameters).utf8)
			let outcome = try await send(request)
			let failure: Error
			do {
				return try read(outcome)
			} catch {
				failure = error
			}
			PCloudClient.logFailure(of: command, with: failure)
			// The retry decision reads the raw failure, because most transient connection errors are also network connection errors.
			guard isIdempotent, retryCount < PCloudClient.maxRetryCount, PCloudClient.isTransient(failure) else {
				throw PCloudClient.converted(failure)
			}
			retryCount += 1
			try Task.checkCancellation()
			try await sleep(HTTPClientSupport.retryDelay(of: outcome, retry: retryCount))
		}
	}

	/**
	 Returns a `POST` of the API method, whose body the caller adds.

	 pCloud closes the connection after it has answered a request with a body, although it promises to keep it open if the request asks for keep-alive, as `URLSession` does by default. The close can come some milliseconds after the answer. A request that `URLSession` sends on the connection in between fails with `URLError.networkConnectionLost`, so `Connection: close` keeps `URLSession` from using the connection again.
	 */
	private static func request(for command: String, host: String, queryParameters: [(String, String)], contentType: String) throws -> URLRequest {
		var request = try HTTPClientSupport.request("POST", HTTPClientSupport.url(host: host, percentEncodedPath: "/\(command)", parameters: queryParameters))
		request.setValue(contentType, forHTTPHeaderField: "Content-Type")
		request.setValue("close", forHTTPHeaderField: "Connection")
		return request
	}

	// MARK: - Outcomes

	/// Returns the body of a successful pCloud result, and otherwise throws the result's error, whatever the HTTP status. A body that isn't a pCloud result throws `PCloudError.unexpectedHTTPStatusCode` for a non-2xx status and `PCloudError.unexpectedContent` for a 2xx status.
	private static func successfulBody(of outcome: SplitURLSession.Outcome) throws -> Data {
		let httpResponse = try HTTPClientSupport.httpResponse(of: outcome)
		do {
			return try PCloudJSON.result(of: outcome.data ?? Data())
		} catch PCloudError.unexpectedContent where !(200 ... 299).contains(httpResponse.statusCode) {
			throw PCloudError.unexpectedHTTPStatusCode(code: httpResponse.statusCode)
		}
	}

	/// Returns the file of a successful download. An unsuccessful status throws the result's error if the body is a pCloud result with a nonzero `result`, and otherwise `PCloudError.unexpectedHTTPStatusCode`.
	private static func successfulFile(of outcome: SplitURLSession.Outcome) throws -> URL {
		let httpResponse = try HTTPClientSupport.httpResponse(of: outcome)
		guard (200 ... 299).contains(httpResponse.statusCode), case let .file(fileURL) = outcome.body else {
			_ = try successfulBody(of: outcome)
			throw PCloudError.unexpectedHTTPStatusCode(code: httpResponse.statusCode)
		}
		return fileURL
	}

	/**
	 Reads a downloaded listing in full and judges its `result` and `error` as `successfulBody(of:)` judges a body, without holding the listing in memory.

	 An `error` string over 4 KiB is read as no message, whatever its content. A non-2xx status throws even with a successful result, because its body isn't the listing.
	 */
	private static func successfulListing(of outcome: SplitURLSession.Outcome) throws -> PCloudListingReader.Summary {
		let summary = try PCloudListingReader.validate(fileAt: successfulFile(of: outcome))
		guard case let .number(result) = summary.result else {
			throw PCloudError.unexpectedContent
		}
		var resultBody = Data(#"{"result":"#.utf8) + result
		switch summary.error {
		case let .string(error):
			resultBody += Data(#","error":"#.utf8) + error
		case .absent, .null, .oversizedString:
			break
		case .other:
			throw PCloudError.unexpectedContent
		}
		// `JSONDecoder` reads the number and the message, so that they are read as in the body of any other method.
		_ = try PCloudJSON.result(of: resultBody + Data("}".utf8))
		return summary
	}

	private static func isTransient(_ error: Error) -> Bool {
		switch error {
		case let urlError as URLError:
			return HTTPClientSupport.isTransient(urlError)
		case let PCloudError.unexpectedHTTPStatusCode(statusCode):
			return statusCode == 429 || (500 ... 599).contains(statusCode)
		case PCloudError.unexpectedContent:
			return true
		case let PCloudError.apiError(code, _):
			// Too many actions, or an internal error.
			return code == 4010 || (5000 ... 5999).contains(code)
		default:
			return false
		}
	}

	/// The codes of a missing, failed or invalid login.
	private static let authenticationCodes: Set<Int> = [1000, 2000, 2094]

	/// Maps authentication codes and connectivity errors here rather than in the provider, because `PCloudCredential` calls the client directly. Callers log the raw failure before converting it, so the log keeps the API code that `unauthorized` drops.
	private static func converted(_ error: Error) -> Error {
		if case let PCloudError.apiError(code, _) = error, PCloudClient.authenticationCodes.contains(code) {
			return CloudProviderError.unauthorized
		}
		return convertingNetworkConnectionError(error)
	}

	private static func logFailure(of command: String, with error: Error, describe: (Error) -> String = { "\($0)" }) {
		CloudAccessDDLogDebug("PCloudClient: \(command) failed with \(describe(error))")
	}
}
