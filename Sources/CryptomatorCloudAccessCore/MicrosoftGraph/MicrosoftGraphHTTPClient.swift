//
//  MicrosoftGraphHTTPClient.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 14.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 Sends Microsoft Graph requests for one account on a `SplitURLSession`.

 Requests are sent by a `BearerRequestSender`. A 429, 503 and 504 are retried. A 500 and 502 are retried only for requests that are safe to repeat, because Graph may have applied a mutation that it answered with a 5xx. These are a `GET`, the `PUT` of an upload session, which discards a chunk that failed, and a content upload to a free name, which Graph refuses once the name is taken. Because such a mutation may have taken the name itself, a write that needs a free name reports the 5xx of an earlier attempt instead of a taken name. The `DELETE` of an upload session is sent once. Transient transport errors are retried only for a `GET`, because a repeated mutation could be applied twice.

 The upload URL of an upload session is pre-authenticated, possibly by a token in its path, and often on another host. Its `PUT`s and its `DELETE` therefore carry no `Authorization` header, a 401 of theirs is final, and their URLs are logged only as origins. The same holds for downloads from an item's pre-authenticated download URL, on a content host whose path names the account. Downloads through Graph redirect to such a URL, which the log shows only as its origin, because it is on another host than the request.

 The bodies of downloads aren't logged, because a content host's error body may echo the URL. Neither are those of metadata responses and uploads, because their items carry pre-authenticated download URLs and the accounts' emails. Thrown errors never contain a request URL.
 */
final class MicrosoftGraphHTTPClient: SplitSessionClient, Sendable {
	typealias TokenSource = any BearerTokenSource

	/// What has to hold at the name of an upload for Graph to accept the upload.
	enum WriteCondition: Equatable {
		/// Nothing. The upload creates the file or replaces the one that holds the name.
		case none
		/// The name is free.
		case free
		/// The file that holds the name still has the `eTag` or `cTag`. Graph ignores the condition at a free name and creates the file.
		case unchanged(tag: String)
	}

	private static let logLabel = "MicrosoftGraphHTTPClient"
	private static let retriedStatusCodes: Set<Int> = [429, 503, 504]
	/// Statuses that are retried only for a request that is safe to repeat.
	private static let retriedServerErrorStatusCodes: Set<Int> = [500, 502]
	/// How long the cancellation of an upload session waits for data, so that a dead connection doesn't hold back the error of the failed upload for a minute.
	private static let cancellationTimeout: TimeInterval = 10

	private let transport: BearerHTTPTransport

	init(tokenSource: any BearerTokenSource, configuration: URLSessionConfiguration, metadataConfiguration: URLSessionConfiguration?, hooks: SplitURLSession.Hooks = SplitURLSession.Hooks(), registry: BackgroundURLSessionRegistry = .shared, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
		self.transport = BearerHTTPTransport(tokenSource: tokenSource, logLabel: MicrosoftGraphHTTPClient.logLabel, configuration: configuration, metadataConfiguration: metadataConfiguration, hooks: hooks, registry: registry, sleep: sleep)
	}

	// MARK: - Operations

	func item(at address: MicrosoftGraphAPI.ItemAddress) async throws -> MicrosoftGraphAPI.DriveItem {
		let url = try MicrosoftGraphHTTPClient.apiURL(address.percentEncodedPath, parameters: [("$select", MicrosoftGraphAPI.DriveItem.selectedFields)])
		return try await MicrosoftGraphAPI.decode(MicrosoftGraphAPI.DriveItem.self, from: dataExpectingOK(HTTPClientSupport.request("GET", url)))
	}

	/// Sends no `$select`, so that the response carries `@microsoft.graph.downloadUrl`.
	func itemWithDownloadURL(at address: MicrosoftGraphAPI.ItemAddress) async throws -> MicrosoftGraphAPI.DriveItem {
		let url = try MicrosoftGraphHTTPClient.apiURL(address.percentEncodedPath)
		return try await MicrosoftGraphAPI.decode(MicrosoftGraphAPI.DriveItem.self, from: dataExpectingOK(HTTPClientSupport.request("GET", url)))
	}

	func children(of address: MicrosoftGraphAPI.ItemAddress, pageSize: Int) async throws -> MicrosoftGraphAPI.Collection<MicrosoftGraphAPI.DriveItem> {
		let url = try MicrosoftGraphHTTPClient.apiURL("\(address.percentEncodedPath)/children", parameters: [("$top", String(pageSize)), ("$select", MicrosoftGraphAPI.DriveItem.selectedFields)])
		return try await children(at: url)
	}

	/// Sends the `@odata.nextLink` of a listing's page as it is.
	func children(nextLink: URL) async throws -> MicrosoftGraphAPI.Collection<MicrosoftGraphAPI.DriveItem> {
		return try await children(at: nextLink)
	}

	private func children(at url: URL) async throws -> MicrosoftGraphAPI.Collection<MicrosoftGraphAPI.DriveItem> {
		return try await MicrosoftGraphAPI.decode(MicrosoftGraphAPI.Collection<MicrosoftGraphAPI.DriveItem>.self, from: dataExpectingOK(HTTPClientSupport.request("GET", url)))
	}

	func child(named name: String, in address: MicrosoftGraphAPI.ItemAddress) async throws -> MicrosoftGraphAPI.DriveItem {
		let url = try MicrosoftGraphHTTPClient.apiURL("\(address.percentEncodedPath):/\(HTTPClientSupport.pathComponent(name)):", parameters: [("$select", MicrosoftGraphAPI.DriveItem.selectedFields)])
		return try await MicrosoftGraphAPI.decode(MicrosoftGraphAPI.DriveItem.self, from: dataExpectingOK(HTTPClientSupport.request("GET", url)))
	}

	func uploadOccupant(named name: String, in address: MicrosoftGraphAPI.ItemAddress) async throws -> MicrosoftGraphAPI.UploadOccupant {
		let url = try MicrosoftGraphHTTPClient.apiURL("\(address.percentEncodedPath):/\(HTTPClientSupport.pathComponent(name)):", parameters: [("$select", MicrosoftGraphAPI.UploadOccupant.selectedFields)])
		return try await MicrosoftGraphAPI.decode(MicrosoftGraphAPI.UploadOccupant.self, from: dataExpectingOK(HTTPClientSupport.request("GET", url)))
	}

	/// - Throws: `CloudProviderError.itemAlreadyExists` if an item holds the name. If Graph answered an earlier attempt with a 5xx, after which it may have created the folder, the error of that status is thrown instead.
	func createFolder(named name: String, in address: MicrosoftGraphAPI.ItemAddress) async throws -> MicrosoftGraphAPI.DriveItem {
		let request = try HTTPClientSupport.request("POST", MicrosoftGraphHTTPClient.apiURL("\(address.percentEncodedPath)/children"), json: MicrosoftGraphAPI.DriveItemRequestBody(name: name, folder: MicrosoftGraphAPI.Folder()))
		return try await MicrosoftGraphAPI.decode(MicrosoftGraphAPI.DriveItem.self, from: dataOfWrite(request, successStatusCodes: [200, 201]))
	}

	func delete(_ address: MicrosoftGraphAPI.ItemAddress) async throws {
		let (response, _) = try await data(HTTPClientSupport.request("DELETE", MicrosoftGraphHTTPClient.apiURL(address.percentEncodedPath)))
		guard response.statusCode == 204 else {
			throw MicrosoftGraphHTTPClient.error(forStatusCode: response.statusCode)
		}
	}

	/// - Throws: `CloudProviderError.itemAlreadyExists` if an item holds the name. If Graph answered an earlier attempt with a 5xx, after which it may have moved the item, the error of that status is thrown instead. A `DecodingError` means that Graph accepted the move.
	func move(_ address: MicrosoftGraphAPI.ItemAddress, named name: String, toParentID parentID: String, parentDriveID: String?) async throws -> MicrosoftGraphAPI.DriveItem {
		let body = MicrosoftGraphAPI.DriveItemRequestBody(name: name, parentReference: MicrosoftGraphAPI.ItemReference(id: parentID, driveId: parentDriveID))
		let request = try HTTPClientSupport.request("PATCH", MicrosoftGraphHTTPClient.apiURL(address.percentEncodedPath), json: body)
		return try await MicrosoftGraphAPI.decode(MicrosoftGraphAPI.DriveItem.self, from: dataOfWrite(request, successStatusCodes: [200]))
	}

	// MARK: - Transfers

	/// Downloads the content of the file through Graph to `stagingURL`, at which no item may exist.
	func downloadContent(of address: MicrosoftGraphAPI.ItemAddress, to stagingURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws {
		let request = try HTTPClientSupport.request("GET", MicrosoftGraphHTTPClient.apiURL("\(address.percentEncodedPath)/content"))
		let response = try await download(request, to: stagingURL, progress: progress, onTaskCreation: onTaskCreation)
		guard try MicrosoftGraphHTTPClient.isWholeFile(response, at: stagingURL) else {
			throw MicrosoftGraphHTTPClient.error(forStatusCode: response.statusCode)
		}
	}

	/// Downloads from an item's pre-authenticated download URL without the access token to `stagingURL`, and returns the response. It throws for a 2xx that didn't leave the whole file there, and returns any other status.
	func download(fromDownloadURL downloadURL: URL, to stagingURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> HTTPURLResponse {
		let response = try await download(HTTPClientSupport.request("GET", downloadURL), authorization: .none, to: stagingURL, progress: progress, onTaskCreation: onTaskCreation)
		if (200 ... 299).contains(response.statusCode), try !MicrosoftGraphHTTPClient.isWholeFile(response, at: stagingURL) {
			throw MicrosoftGraphHTTPClient.error(forStatusCode: response.statusCode)
		}
		return response
	}

	/// Whether a download with the response left the whole file at `stagingURL`. A download that the system resumed after an interruption ends with a 206. The file is then complete if it is as long as the total in the `Content-Range`. It holds one version, because the content hosts honor `If-Range`.
	private static func isWholeFile(_ response: HTTPURLResponse, at stagingURL: URL) throws -> Bool {
		guard response.statusCode == 206 else {
			return response.statusCode == 200
		}
		let totalSize = response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { UInt64($0) }
		let attributes = try FileManager.default.attributesOfItem(atPath: stagingURL.path(percentEncoded: false))
		return (attributes as NSDictionary).fileSize() == totalSize
	}

	/**
	 Creates an upload session for the file of the name in the folder, which the upload creates or replaces. Until the session finishes or is cancelled, Graph keeps an empty file at a name that was free.

	 - Returns: The upload URL of the session.
	 - Throws:
	   - `CloudProviderError.itemAlreadyExists` if an item holds the name and Graph refuses to replace it, or if the file that holds it no longer has the tag of `condition`. If the name had to be free and Graph answered an earlier attempt with a 5xx, after which that attempt's own placeholder may hold the name, the error of that status is thrown instead.
	   - `MicrosoftGraphError.unexpectedContent` if the response carries no HTTPS upload URL with a host, because that URL is a credential and receives the file's content.
	 */
	func createUploadSession(named name: String, in address: MicrosoftGraphAPI.ItemAddress, condition: WriteCondition) async throws -> URL {
		let url = try MicrosoftGraphHTTPClient.apiURL("\(address.percentEncodedPath):/\(HTTPClientSupport.pathComponent(name)):/createUploadSession")
		var request: URLRequest
		switch condition {
		case .none:
			request = HTTPClientSupport.request("POST", url)
		case .free:
			request = try HTTPClientSupport.request("POST", url, json: MicrosoftGraphAPI.UploadSessionRequestBody())
		case let .unchanged(tag):
			request = HTTPClientSupport.request("POST", url)
			request.setValue(tag, forHTTPHeaderField: "If-Match")
		}
		let data = try await dataOfWrite(request, needsFreeName: condition == .free, successStatusCodes: [200])
		let uploadSession = try MicrosoftGraphAPI.decode(MicrosoftGraphAPI.UploadSession.self, from: data)
		guard let uploadURL = MicrosoftGraphAPI.preAuthenticatedURL(uploadSession.uploadUrl) else {
			throw MicrosoftGraphError.unexpectedContent
		}
		return uploadURL
	}

	/**
	 Asks Graph once to cancel an upload session. A transport failure is only logged, and a refusal shows only as the response in the debug log. If it succeeds, Graph drops the empty file that it kept at a name that was free, and leaves a file that held the name before unchanged. A finished session isn't affected.

	 The request is also sent in a cancelled task, because `SplitURLSession.data` doesn't check for cancellation.
	 */
	func cancelUploadSession(_ uploadURL: URL) async {
		var request = HTTPClientSupport.request("DELETE", uploadURL)
		request.timeoutInterval = MicrosoftGraphHTTPClient.cancellationTimeout
		do {
			_ = try await HTTPClientSupport.httpResponse(of: transport.session.data(request, bodyLimit: HTTPClientSupport.maxErrorBodyLength, bodyLogging: .omitted, urlLogging: .originOnly))
		} catch {
			HTTPClientSupport.logFailure(of: request, urlLogging: .originOnly, with: error, label: MicrosoftGraphHTTPClient.logLabel)
		}
	}

	/**
	 Uploads the file of the name into the folder with one request, which leaves nothing behind if it breaks off. Graph accepts at most 250 MB this way, and it requires the `Content-Type` `text/plain` whatever the content.

	 - Parameter condition: With `.none`, the upload isn't repeated after a 500 or 502, because it could overwrite a version that another client saved after the first attempt. It is repeated after a 503 or 504, which accepts that risk. With `.unchanged`, it is repeated after the same statuses, and Graph refuses a repeat that would overwrite another version.
	 - Throws: `CloudProviderError.itemAlreadyExists` if an item holds the name and Graph refuses to replace it, or if the file that holds it no longer has the tag of `condition`, which an earlier attempt can have changed. If the name had to be free and Graph answered an earlier attempt with a 5xx, after which it may have created the file, the error of that status is thrown instead. If the system sent the file again on its own, e.g., in a background session after a timeout, the item at the name can also be this upload's own file.
	 */
	// swiftlint:disable:next function_parameter_count
	func uploadContent(named name: String, in address: MicrosoftGraphAPI.ItemAddress, fromFile fileURL: URL, condition: WriteCondition, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> MicrosoftGraphAPI.DriveItem {
		var request = try HTTPClientSupport.request("PUT", MicrosoftGraphHTTPClient.apiURL("\(address.percentEncodedPath):/\(HTTPClientSupport.pathComponent(name)):/content", parameters: condition == .free ? [(MicrosoftGraphAPI.conflictBehaviorKey, "fail")] : []))
		request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
		if case let .unchanged(tag) = condition {
			request.setValue(tag, forHTTPHeaderField: "If-Match")
		}
		var ambiguousStatusCode: Int?
		let policy = MicrosoftGraphHTTPClient.policy(for: request, authorization: .bearer, retriesServerErrors: condition == .free, onAmbiguousRetry: { ambiguousStatusCode = $0 })
		let (response, outcome) = try await transport.upload(request, fromFile: fileURL, bodyLogging: .omitted, policy: policy, progress: progress, onTaskCreation: onTaskCreation)
		guard response.statusCode == 201 || response.statusCode == 200 else {
			throw MicrosoftGraphHTTPClient.writeError(of: response, to: request, outcome, ambiguousStatusCode: condition == .free ? ambiguousStatusCode : nil)
		}
		return try MicrosoftGraphAPI.decode(MicrosoftGraphAPI.DriveItem.self, from: outcome.data ?? Data())
	}

	/**
	 Uploads one chunk of a file to the upload URL of an upload session, from a file that holds just that chunk.

	 - Parameter offset: The offset of the chunk's first byte in the file.
	 - Returns: The uploaded item once the last chunk arrived, or `nil` if the upload continues.
	 - Throws:
	   - `CloudProviderError.itemAlreadyExists` if another item took the name since the session was created and Graph refuses to replace it. It can't be the result of an earlier attempt, because a finished session accepts no further chunk.
	   - `MicrosoftGraphError.unexpectedHTTPStatusCode` for a 401 or a 404, rather than `unauthorized` or `itemNotFound`. The upload URL is pre-authenticated, so signing in again can't fix its 401. Its 404 concerns the upload session, e.g., an expired one or one whose file another client replaced, not the item.
	 */
	// swiftlint:disable:next function_parameter_count
	func uploadChunk(to uploadURL: URL, fromFile chunkFileURL: URL, offset: Int64, length: Int64, totalLength: Int64, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> MicrosoftGraphAPI.DriveItem? {
		var request = URLRequest(url: uploadURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60.0)
		request.httpMethod = "PUT"
		request.setValue("bytes \(offset)-\(offset + length - 1)/\(totalLength)", forHTTPHeaderField: "Content-Range")
		let (response, outcome) = try await transport.upload(request, fromFile: chunkFileURL, authorization: .none, bodyLogging: .omitted, policy: MicrosoftGraphHTTPClient.policy(for: request, authorization: .none), progress: progress, onTaskCreation: onTaskCreation)
		switch response.statusCode {
		case 202:
			return nil
		case 200, 201:
			return try MicrosoftGraphAPI.decode(MicrosoftGraphAPI.DriveItem.self, from: outcome.data ?? Data())
		case 401, 404:
			throw MicrosoftGraphError.unexpectedHTTPStatusCode(code: response.statusCode)
		default:
			throw MicrosoftGraphHTTPClient.writeError(of: response, to: request, outcome)
		}
	}

	// MARK: - Discovery

	/// - Parameter percentEncodedSitePath: The site URL's percent-encoded path, appended to the request's path without further escaping.
	func site(hostName: String, percentEncodedSitePath: String) async throws -> MicrosoftGraphAPI.Site {
		let url = try MicrosoftGraphHTTPClient.apiURL("/sites/\(HTTPClientSupport.pathComponent(hostName)):\(percentEncodedSitePath)")
		return try await MicrosoftGraphAPI.decode(MicrosoftGraphAPI.Site.self, from: dataExpectingOK(HTTPClientSupport.request("GET", url)))
	}

	func drives(ofSite siteID: String) async throws -> MicrosoftGraphAPI.Collection<MicrosoftGraphAPI.Drive> {
		let url = try MicrosoftGraphHTTPClient.apiURL("/sites/\(HTTPClientSupport.pathComponent(siteID))/drives")
		return try await MicrosoftGraphAPI.decode(MicrosoftGraphAPI.Collection<MicrosoftGraphAPI.Drive>.self, from: dataExpectingOK(HTTPClientSupport.request("GET", url)))
	}

	func drive(id: String) async throws -> MicrosoftGraphAPI.Drive {
		let url = try MicrosoftGraphHTTPClient.apiURL("/drives/\(HTTPClientSupport.pathComponent(id))")
		return try await MicrosoftGraphAPI.decode(MicrosoftGraphAPI.Drive.self, from: dataExpectingOK(HTTPClientSupport.request("GET", url)))
	}

	// MARK: - Requests

	/**
	 Sends a request on the metadata session and returns the body of its 200 response.

	 - Throws: The error of `error(forStatusCode:)` for any other status.
	 */
	private func dataExpectingOK(_ request: URLRequest) async throws -> Data {
		let (response, data) = try await data(request)
		guard response.statusCode == 200 else {
			throw MicrosoftGraphHTTPClient.error(forStatusCode: response.statusCode)
		}
		return data
	}

	/**
	 Sends a mutation that takes a name on the metadata session and returns the body of its successful response.

	 - Parameter needsFreeName: Whether Graph refuses the mutation if any item holds the name, also one that an earlier attempt created or moved there.
	 - Throws: `CloudProviderError.itemAlreadyExists` if Graph refuses the mutation because an item holds the name, or because the file that holds it no longer has the tag in the request's `If-Match`. If the name had to be free and Graph answered an earlier attempt with a 5xx, after which that attempt's own result may hold the name, the error of that status is thrown instead. Any other unsuccessful status throws the error of `error(forStatusCode:)`.
	 */
	private func dataOfWrite(_ request: URLRequest, needsFreeName: Bool = true, successStatusCodes: Set<Int>) async throws -> Data {
		var ambiguousStatusCode: Int?
		let policy = MicrosoftGraphHTTPClient.policy(for: request, authorization: .bearer, onAmbiguousRetry: { ambiguousStatusCode = $0 })
		let (response, outcome) = try await transport.data(request, bodyLogging: .omitted, policy: policy)
		guard successStatusCodes.contains(response.statusCode) else {
			throw MicrosoftGraphHTTPClient.writeError(of: response, to: request, outcome, ambiguousStatusCode: needsFreeName ? ambiguousStatusCode : nil)
		}
		return outcome.data ?? Data()
	}

	/// Sends a request on the metadata session and returns its response, whatever its status.
	private func data(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
		let (response, outcome) = try await transport.data(request, bodyLogging: .omitted, policy: MicrosoftGraphHTTPClient.policy(for: request, authorization: .bearer))
		return (response, outcome.data ?? Data())
	}

	/**
	 Moves the body of a 2xx response to `stagingURL`, at which no item may exist, and returns the response, whatever its status.

	 - Parameter authorization: `.none` for the pre-authenticated download URL of an item, which must not receive the token.
	 */
	private func download(_ request: URLRequest, authorization: BearerRequestSender.Authorization = .bearer, to stagingURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> HTTPURLResponse {
		let handler = HTTPClientSupport.downloadHandler(movingTo: stagingURL, maxErrorBodyLength: HTTPClientSupport.maxErrorBodyLength)
		let (response, _) = try await transport.download(request, authorization: authorization, bodyLogging: .omitted, handler: handler, policy: MicrosoftGraphHTTPClient.policy(for: request, authorization: authorization), progress: progress, onTaskCreation: onTaskCreation)
		return response
	}

	/**
	 - Parameter retriesServerErrors: Whether a 500 and 502 are retried also for a mutation that carries the token.
	 - Parameter onAmbiguousRetry: Gets the status of each 5xx after which the request is repeated, because Graph may have applied that attempt. It doesn't apply one that it throttles.
	 */
	private static func policy(for request: URLRequest, authorization: BearerRequestSender.Authorization, retriesServerErrors: Bool = false, onAmbiguousRetry: @escaping (Int) -> Void = { _ in /* Nothing observes the retries. */ }) -> RetryPolicy {
		let isGET = (request.httpMethod ?? "GET") == "GET"
		let retriesServerErrors = retriesServerErrors || isGET || authorization == .none
		return RetryPolicy(retriesTransportErrors: isGET, isRetryable: { response, _ in
			MicrosoftGraphHTTPClient.retriedStatusCodes.contains(response.statusCode) || retriesServerErrors && MicrosoftGraphHTTPClient.retriedServerErrorStatusCodes.contains(response.statusCode)
		}, failure: { response, _ in
			MicrosoftGraphError.unexpectedHTTPStatusCode(code: response.statusCode)
		}, onAmbiguousRetry: onAmbiguousRetry)
	}

	private static func apiURL(_ path: String, parameters: [(String, String)] = []) throws -> URL {
		return try HTTPClientSupport.url(host: MicrosoftGraphAPI.host, percentEncodedPath: "/v1.0\(path)", parameters: parameters)
	}

	// MARK: - Errors

	/**
	 Returns the error of the unsuccessful response to an upload, a folder creation or a move. Only a 409 with the code `nameAlreadyExists` is a taken name, because Microsoft also documents a 409 for an exceeded quota. A 412 to a request with `If-Match` means that the file at the name changed.

	 - Parameter ambiguousStatusCode: The status of an earlier attempt that may have taken the name itself, or `nil`.
	 */
	private static func writeError(of response: HTTPURLResponse, to request: URLRequest, _ outcome: SplitURLSession.Outcome, ambiguousStatusCode: Int? = nil) -> Error {
		if response.statusCode == 412, request.value(forHTTPHeaderField: "If-Match") != nil {
			return CloudProviderError.itemAlreadyExists
		}
		guard response.statusCode == 409, let data = outcome.data, let errorResponse = try? MicrosoftGraphAPI.decode(MicrosoftGraphAPI.ErrorResponse.self, from: data), errorResponse.error?.code == "nameAlreadyExists" else {
			return error(forStatusCode: response.statusCode)
		}
		return ambiguousStatusCode.map(error(forStatusCode:)) ?? CloudProviderError.itemAlreadyExists
	}

	static func error(forStatusCode statusCode: Int) -> Error {
		switch statusCode {
		case 401:
			// Graph answers a rejected token with 401. A 403 concerns the item, the site or a policy, and Graph's `accessDenied` doesn't tell these apart from a missing scope, so it passes through raw.
			return CloudProviderError.unauthorized
		case 404:
			return CloudProviderError.itemNotFound
		case 507:
			return CloudProviderError.quotaInsufficient
		default:
			return MicrosoftGraphError.unexpectedHTTPStatusCode(code: statusCode)
		}
	}
}
