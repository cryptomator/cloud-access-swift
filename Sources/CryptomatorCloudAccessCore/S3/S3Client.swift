//
//  S3Client.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 18.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptoKit
import Foundation
import os

/**
 Sends signed S3 requests for one bucket on a `SplitURLSession`.

 Metadata requests are signed in the `Authorization` header and retried after transient failures and once after a clock skew. Downloads, uploads and the parts of multipart uploads run on presigned URLs, so that they can run on a background session. Downloads and uploads of whole objects aren't retried, whereas a part is retried after a transient failure with a newly presigned URL.

 Thrown errors never contain a request URL, and log lines contain request URLs only with their query values redacted. Neither contains a signature or a response body, because S3 error bodies echo the string to sign and the canonical request.
 */
final class S3Client: Sendable {
	/// The size of the largest part of a multipart upload or copy, and of the largest object copied in one request. AWS allows 5 GiB and Cloudflare R2 5 MiB less, while Backblaze B2 allows less than 5 GB, so this is rclone's limit of 4768 MiB.
	static let maxPartSize = 4768 * 1024 * 1024
	/// The most parts of a multipart upload. AWS, Cloudflare R2 and Backblaze B2 allow 10,000, but Scaleway only 1,000.
	static let maxPartCount = 1000
	private static let logLabel = "S3Client"
	private static let maxRetryCount = 3
	/// How long a presigned URL is valid, in seconds. It is also the resource timeout of a background transfer, as with AWS SDK 2.41.0.
	private static let presignedURLLifetime = 50 * 60
	private static let clockSkewTolerance: TimeInterval = 5 * 60
	private static let clockSkewErrorCodes: Set<String> = ["RequestTimeTooSkewed", "RequestExpired", "SignatureDoesNotMatch"]
	private static let transientStatusCodes: Set<Int> = [429, 500, 502, 503, 504]

	let endpoint: S3Endpoint
	private let signer: S3Signer
	private let session: SplitURLSession
	private let sleep: @Sendable (Duration) async throws -> Void
	/// The offset of the server's clock from the device's clock, which every signature adds to the current date.
	private let clockOffset = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)

	/// - Throws: `URLError(.badURL)` if the credential's URL isn't an absolute HTTP or HTTPS URL with a host.
	init(credential: S3Credential, configuration: URLSessionConfiguration, metadataConfiguration: URLSessionConfiguration?, hooks: SplitURLSession.Hooks = SplitURLSession.Hooks(), registry: BackgroundURLSessionRegistry = .shared, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) throws {
		self.endpoint = try S3Endpoint(credential: credential)
		self.signer = S3Signer(credential: credential)
		self.session = SplitURLSession(configuration: configuration, metadataConfiguration: metadataConfiguration, hooks: hooks, registry: registry)
		self.sleep = sleep
	}

	static func foreground(credential: S3Credential) throws -> S3Client {
		return try S3Client(credential: credential, configuration: HTTPClientSupport.hardened(.default), metadataConfiguration: nil)
	}

	/// Creates a client whose downloads and uploads run on the background URL session of `sessionIdentifier`, and whose other requests run on a foreground URL session.
	static func background(credential: S3Credential, sessionIdentifier: String, sharedContainerIdentifier: String?) throws -> S3Client {
		return try S3Client(credential: credential, configuration: backgroundConfiguration(sessionIdentifier: sessionIdentifier, sharedContainerIdentifier: sharedContainerIdentifier), metadataConfiguration: HTTPClientSupport.hardened(.default))
	}

	static func backgroundConfiguration(sessionIdentifier: String, sharedContainerIdentifier: String?) -> URLSessionConfiguration {
		let configuration = HTTPClientSupport.hardenedBackground(identifier: sessionIdentifier, sharedContainerIdentifier: sharedContainerIdentifier)
		configuration.timeoutIntervalForResource = TimeInterval(presignedURLLifetime)
		return configuration
	}

	// MARK: - Operations

	func listObjectsV2(prefix: String, delimiter: String?, continuationToken: String?, maxKeys: Int) async throws -> S3ListObjectsResult {
		var query = [URLQueryItem(name: "list-type", value: "2"), URLQueryItem(name: "prefix", value: prefix), URLQueryItem(name: "max-keys", value: String(maxKeys))]
		if let delimiter {
			query.append(URLQueryItem(name: "delimiter", value: delimiter))
		}
		if let continuationToken {
			query.append(URLQueryItem(name: "continuation-token", value: continuationToken))
		}
		return try await send(request(method: "GET", key: "", query: query)) { body, _ in
			try S3ListObjectsResult(xml: body)
		}
	}

	/// - Returns: The metadata of the object, or `nil` for any 404. The response to a `HEAD` request has no body, so a missing bucket also returns `nil`.
	func headObject(key: String) async throws -> S3ObjectHead? {
		do {
			return try await send(request(method: "HEAD", key: key)) { _, response in
				S3ObjectHead(response)
			}
		} catch let error as S3Error where error.isObjectGone {
			return nil
		}
	}

	func putEmptyObject(key: String, contentType: String) async throws {
		try await send(request(method: "PUT", key: key, headers: ["Content-Type": contentType])) { _, _ in }
	}

	/**
	 An object that is gone (`NoSuchKey` or 404) counts as deleted, and any other error response refuses the deletion.

	 - Parameter isSentOnce: Whether a transient failure ends the deletion instead of being retried after a delay, during which another client could change what a check found.
	 - Throws: `CancellationError` only.
	 */
	func deleteObject(key: String, isSentOnce: Bool = false) async throws -> S3DeletionOutcome {
		let outcome = try await deletionOutcome(of: request(method: "DELETE", key: key), isSentOnce: isSentOnce) { _ in .deleted }
		if case let .refused(.request(error as S3Error)) = outcome, error.isObjectGone {
			return .deleted
		}
		return outcome
	}

	/**
	 Deletes the objects in quiet mode. An object that doesn't exist (`NoSuchKey`) counts as deleted, and an error response to the whole request refuses all of them. No keys send no request.

	 A response whose refusals all have transient codes is retried as a transient failure, which resends the whole batch. That is harmless, because a key that an earlier attempt deleted counts as deleted. A response with any other refusal returns all of its refusals at once, because a resend can't undo the permanent one. Transient refusals that persist through the retries are returned as well.

	 - Throws: `CancellationError` only.
	 */
	func deleteObjects(keys: [String]) async throws -> S3DeletionOutcome {
		if keys.isEmpty {
			return .deleted
		}
		let body = S3XML.deleteObjectsBody(keys: keys)
		let contentMD5 = Data(Insecure.MD5.hash(data: body)).base64EncodedString()
		let deleteRequest = request(method: "POST", key: "", query: [URLQueryItem(name: "delete", value: nil)], headers: ["Content-MD5": contentMD5, "Content-Type": "application/xml"], body: body)
		return try await deletionOutcome(of: deleteRequest) { body in
			let refusals = try S3XML.deletionFailures(in: body).filter { $0.code != S3Error.noSuchKeyCode }
			if refusals.isEmpty {
				return .deleted
			}
			if refusals.allSatisfy({ S3Error.isTransient(code: $0.code) }) {
				throw S3TransientDeletionRefusal(failures: refusals)
			}
			return .refused(.members(refusals))
		}
	}

	/// Sends a deletion request and classifies how it ended: an error response refuses the deletion, and any other failure but cancellation leaves its outcome unknown.
	private func deletionOutcome(of request: URLRequest, isSentOnce: Bool = false, result: (Data) throws -> S3DeletionOutcome) async throws -> S3DeletionOutcome {
		var answeredBefore = false
		do {
			return try await send(request, isSentOnce: isSentOnce, onRetry: { failure in
				if S3Client.isErrorResponse(failure) {
					answeredBefore = true
				}
			}, result: { body, _ in try result(body) })
		} catch let refusal as S3TransientDeletionRefusal {
			return .refused(.members(refusal.failures))
		} catch where S3Client.isErrorResponse(error) {
			return .refused(.request(error))
		} catch where !(error is CancellationError) {
			return .unknown(error, answeredBefore: answeredBefore)
		}
	}

	/// Whether S3 answered the request, with an error, with transient refusals or with a result that can't be read.
	private static func isErrorResponse(_ error: Error) -> Bool {
		return error is S3Error || error is S3ResponseError || error is S3TransientDeletionRefusal
	}

	func copyObject(sourceKey: String, targetKey: String) async throws {
		try await send(request(method: "PUT", key: targetKey, headers: ["x-amz-copy-source": endpoint.copySource(forKey: sourceKey)])) { body, _ in
			_ = try S3XML.copyETag(in: body)
		}
	}

	/// - Parameter contentType: The content type of the object, or `nil` for the default of the server.
	func createMultipartUpload(key: String, contentType: String?) async throws -> String {
		return try await send(request(method: "POST", key: key, query: [URLQueryItem(name: "uploads", value: nil)], headers: contentType.map { ["Content-Type": $0] } ?? [:])) { body, _ in
			try S3XML.uploadID(in: body)
		}
	}

	/// - Parameter range: The range of the source to copy, in the form `bytes=first-last`.
	/// - Returns: The ETag of the part.
	func uploadPartCopy(sourceKey: String, range: String, key: String, uploadID: String, partNumber: Int) async throws -> String {
		let query = [URLQueryItem(name: "partNumber", value: String(partNumber)), URLQueryItem(name: "uploadId", value: uploadID)]
		return try await send(request(method: "PUT", key: key, query: query, headers: ["x-amz-copy-source": endpoint.copySource(forKey: sourceKey), "x-amz-copy-source-range": range])) { body, _ in
			try S3XML.copyETag(in: body)
		}
	}

	/// - Returns: The ETag of the object, or `nil` if S3 names none.
	func completeMultipartUpload(key: String, uploadID: String, parts: [S3CompletedPart], ifMatch eTag: String?) async throws -> String? {
		let body = S3XML.completeMultipartUploadBody(parts: parts)
		let headers = uploadHeaders(contentType: "application/xml", ifMatch: eTag)
		return try await send(request(method: "POST", key: key, query: [URLQueryItem(name: "uploadId", value: uploadID)], headers: headers, body: body)) { body, _ in
			try S3XML.completeMultipartUploadETag(in: body)
		}
	}

	func abortMultipartUpload(key: String, uploadID: String) async throws {
		try await send(request(method: "DELETE", key: key, query: [URLQueryItem(name: "uploadId", value: uploadID)])) { _, _ in }
	}

	/**
	 Creates a multipart upload, has `uploadParts` upload its parts, and completes it with the parts that `uploadParts` returns, in that order.

	 The completion commits the upload, so it runs to its end, with its retries, even if the task is cancelled meanwhile. Once the upload is created, any failure or cancellation before the completion, and a failed completion, abort it after `uploadParts` returned or threw. The abort runs without cancellation, so that its retries after a transient failure still run when the upload was cancelled.

	 - Parameter eTag: The ETag that the object at the key must still have when S3 completes the upload, or `nil` to replace any object.
	 - Parameter uploadParts: Gets the upload ID and returns the uploaded parts. It must return or throw only after every part it started finished, because S3 may keep a part that completes after the abort.
	 - Returns: The ETag of the object, or `nil` if S3 names none.
	 */
	@discardableResult
	func multipartUpload(key: String, contentType: String?, ifMatch eTag: String?, uploadParts: (String) async throws -> [S3CompletedPart]) async throws -> String? {
		let uploadID = try await createMultipartUpload(key: key, contentType: contentType)
		do {
			let parts = try await uploadParts(uploadID)
			try Task.checkCancellation()
			return try await withoutCancellation {
				try await self.completeMultipartUpload(key: key, uploadID: uploadID, parts: parts, ifMatch: eTag)
			}
		} catch {
			try? await withoutCancellation {
				try await self.abortMultipartUpload(key: key, uploadID: uploadID)
			}
			throw error
		}
	}

	// MARK: - Transfers

	/**
	 Downloads the object to `stagingURL`, at which no item may exist.

	 - Parameter listedETag: The ETag that the lookup before the download reported. Without it, a download that the system resumed after an interruption fails.
	 - Throws: `URLError(.badServerResponse)` for a resumed download that may hold bytes of two versions of the object.
	 */
	func download(key: String, listedETag: String?, to stagingURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws {
		let url = signer.presignedURL(method: "GET", url: endpoint.url(forKey: key), headers: [:], expiresIn: S3Client.presignedURLLifetime, date: currentDate())
		let request = URLRequest(url: url)
		let outcome = try await session.download(request, route: .transfer, handler: HTTPClientSupport.downloadHandler(movingTo: stagingURL, maxErrorBodyLength: HTTPClientSupport.maxErrorBodyLength), bodyLogging: .omitted, urlLogging: .redacted, progress: progress, cancelsBeforeResume: true, onTaskCreation: onTaskCreation)
		do {
			_ = try S3Client.successfulBody(of: outcome)
			let response = try HTTPClientSupport.httpResponse(of: outcome)
			guard case .file = outcome.body, S3Client.holdsOneVersion(response, listedETag: listedETag) else {
				throw URLError(.badServerResponse)
			}
		} catch {
			HTTPClientSupport.logFailure(of: request, urlLogging: .redacted, with: error, label: S3Client.logLabel)
			throw error
		}
	}

	/// - Parameter eTag: The ETag that the object at the key must still have when S3 stores the upload, or `nil` to replace any object.
	/// - Returns: The ETag of the object, or `nil` if S3 names none.
	@discardableResult
	// swiftlint:disable:next function_parameter_count
	func upload(key: String, fromFile fileURL: URL, contentType: String, ifMatch eTag: String?, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> String? {
		let headers = uploadHeaders(contentType: contentType, ifMatch: eTag)
		let url = signer.presignedURL(method: "PUT", url: endpoint.url(forKey: key), headers: headers, expiresIn: S3Client.presignedURLLifetime, date: currentDate())
		var request = URLRequest(url: url)
		request.httpMethod = "PUT"
		for (name, value) in headers {
			request.setValue(value, forHTTPHeaderField: name)
		}
		let outcome = try await session.upload(request, fromFile: fileURL, bodyLimit: HTTPClientSupport.maxErrorBodyLength, bodyLogging: .omitted, urlLogging: .redacted, progress: progress, cancelsBeforeResume: true, onTaskCreation: onTaskCreation)
		do {
			_ = try S3Client.successfulBody(of: outcome)
			return (outcome.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
		} catch {
			HTTPClientSupport.logFailure(of: request, urlLogging: .redacted, with: error, label: S3Client.logLabel)
			throw error
		}
	}

	/**
	 Uploads the file as the part with the given number of a multipart upload. A part that S3 already has with that number is replaced, so the upload is retried after a transient failure, as in `send`, with a newly presigned URL. Each retry adds a unit to the progress for its task.

	 - Returns: The ETag of the part.
	 */
	func uploadPart(key: String, uploadID: String, partNumber: Int, fromFile fileURL: URL, progress: Progress?) async throws -> String {
		let query = [URLQueryItem(name: "partNumber", value: String(partNumber)), URLQueryItem(name: "uploadId", value: uploadID)]
		var retryCount = 0
		while true {
			let url = signer.presignedURL(method: "PUT", url: endpoint.url(forKey: key, query: query), headers: [:], expiresIn: S3Client.presignedURLLifetime, date: currentDate())
			var request = URLRequest(url: url)
			request.httpMethod = "PUT"
			let outcome = try await session.upload(request, fromFile: fileURL, bodyLimit: HTTPClientSupport.maxErrorBodyLength, bodyLogging: .omitted, urlLogging: .redacted, progress: progress, cancelsBeforeResume: true, onTaskCreation: nil)
			let failure: Error
			do {
				_ = try S3Client.successfulBody(of: outcome)
				guard let eTag = (outcome.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag") else {
					throw URLError(.badServerResponse)
				}
				return eTag
			} catch {
				failure = error
			}
			HTTPClientSupport.logFailure(of: request, urlLogging: .redacted, with: failure, label: S3Client.logLabel)
			try await waitBeforeRetry(after: failure, of: outcome, retryCount: &retryCount)
			progress?.totalUnitCount += 1
		}
	}

	// MARK: - Requests

	/**
	 Sends a metadata request, signing each attempt afresh, and returns the result that `result` reads from the body and the headers of a successful response.

	 A failed attempt is retried up to three times if its failure is transient. A transient failure is a connection that couldn't be made, dropped or timed out, including DNS and TLS failures. It is also a throttling, server or timeout status or error code; for a 2xx response, the code of its `<Error>` document counts. A 2xx response whose `<Error>` document or result can't be read is transient too (`S3ResponseError.unparseableResult`), and so is a `DeleteObjects` result whose refusals all have transient codes. A retry waits for the response's `Retry-After`, capped at 60 seconds, or else for a random exponential delay. A request that failed because of the device's clock is retried once with the server's clock, unless it is a `HEAD` request, whose error names no code.

	 A cancelled task stops the request instead of retrying it, also during the wait before a retry. The first attempt is sent and a running attempt finishes either way.

	 - Parameter isSentOnce: Whether no transient failure is retried. A request that failed because of the device's clock is still sent again.
	 - Parameter onRetry: Gets called with each failure before the request is sent again, also before the resend with the server's clock.
	 */
	func send<Output>(_ request: URLRequest, isSentOnce: Bool = false, onRetry: (Error) -> Void = { _ in /* Nothing observes the retries. */ }, result: (Data, HTTPURLResponse) throws -> Output) async throws -> Output {
		let payloadHash = request.httpBody.map(S3Signer.sha256Hex) ?? S3Signer.emptyPayloadHash
		var retryCount = isSentOnce ? S3Client.maxRetryCount : 0
		var hasCorrectedClockSkew = false
		while true {
			var signedRequest = request
			let signingOffset = clockOffset.withLock { $0 }
			signer.sign(&signedRequest, payloadHash: payloadHash, date: Date().addingTimeInterval(signingOffset))
			let outcome = try await session.data(signedRequest, bodyLimit: HTTPClientSupport.maxMetadataBodyLength, bodyLogging: .omitted)
			let failure: Error
			do {
				return try result(S3Client.successfulBody(of: outcome), HTTPClientSupport.httpResponse(of: outcome))
			} catch {
				failure = error
			}
			HTTPClientSupport.logFailure(of: request, urlLogging: .redacted, with: failure, label: S3Client.logLabel)
			if !hasCorrectedClockSkew, correctClockSkew(after: failure, response: outcome.response, signingOffset: signingOffset) {
				hasCorrectedClockSkew = true
				try Task.checkCancellation()
				onRetry(failure)
				continue
			}
			try await waitBeforeRetry(after: failure, of: outcome, retryCount: &retryCount)
			onRetry(failure)
		}
	}

	/// Throws the failure unless it is transient and retries are left, and otherwise counts the retry and waits for it. A cancelled task throws `CancellationError` instead of waiting.
	private func waitBeforeRetry(after failure: Error, of outcome: SplitURLSession.Outcome, retryCount: inout Int) async throws {
		guard retryCount < S3Client.maxRetryCount, S3Client.isTransient(failure) else {
			throw failure
		}
		retryCount += 1
		try Task.checkCancellation()
		try await sleep(HTTPClientSupport.retryDelay(of: outcome, retry: retryCount))
	}

	private func request(method: String, key: String, query: [URLQueryItem] = [], headers: [String: String] = [:], body: Data? = nil) -> URLRequest {
		var request = URLRequest(url: endpoint.url(forKey: key, query: query))
		request.httpMethod = method
		for (name, value) in headers {
			request.setValue(value, forHTTPHeaderField: name)
		}
		// An empty body makes URLSession send `Content-Length: 0`, which S3 requires for a PUT or POST.
		request.httpBody = body ?? (["PUT", "POST"].contains(method) ? Data() : nil)
		return request
	}

	private func uploadHeaders(contentType: String, ifMatch eTag: String?) -> [String: String] {
		var headers = ["Content-Type": contentType]
		headers["If-Match"] = eTag.map(endpoint.ifMatchValue(for:))
		return headers
	}

	// MARK: - Clock Skew

	private func currentDate() -> Date {
		return Date().addingTimeInterval(clockOffset.withLock { $0 })
	}

	/// Adopts the clock of the server if the request failed because the offset it was signed with is off, and returns whether it did. The offset of the attempt counts rather than the current one, because concurrent requests may have been signed before another one corrected it.
	private func correctClockSkew(after failure: Error, response: URLResponse?, signingOffset: TimeInterval) -> Bool {
		guard let s3Error = failure as? S3Error, let code = s3Error.code, S3Client.clockSkewErrorCodes.contains(code), let serverDate = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Date").flatMap({ Date.date(fromRFC822: $0) }) else {
			return false
		}
		let offset = serverDate.timeIntervalSinceNow
		guard abs(offset - signingOffset) > S3Client.clockSkewTolerance else {
			return false
		}
		clockOffset.withLock { $0 = offset }
		return true
	}

	// MARK: - Outcomes

	/// Returns the body of a 2xx response that isn't an `<Error>` document, and throws its error otherwise.
	static func successfulBody(of outcome: SplitURLSession.Outcome) throws -> Data {
		let httpResponse = try HTTPClientSupport.httpResponse(of: outcome)
		let body = outcome.data ?? Data()
		let bucketRegionHeader = httpResponse.value(forHTTPHeaderField: "x-amz-bucket-region")
		guard (200 ... 299).contains(httpResponse.statusCode) else {
			throw S3Error(statusCode: httpResponse.statusCode, body: body, bucketRegionHeader: bucketRegionHeader)
		}
		if let error = S3Error(errorDocument: body, statusCode: httpResponse.statusCode, bucketRegionHeader: bucketRegionHeader) {
			throw error
		}
		if S3XMLElement.rootName(of: body) == "Error" {
			throw S3ResponseError.unparseableResult
		}
		return body
	}

	/// Whether all bytes of a download with the response are known to belong to one version of the object. A download that the system resumed after an interruption ends with a 206. If the object was replaced meanwhile and the server ignores `If-Range`, as Scaleway does, the file holds bytes of both versions. The ETag of the 206 then differs from the one listed before the download. A missing ETag on either side counts as a difference.
	private static func holdsOneVersion(_ response: HTTPURLResponse, listedETag: String?) -> Bool {
		guard response.statusCode == 206 else {
			return true
		}
		return listedETag != nil && response.value(forHTTPHeaderField: "ETag") == listedETag
	}

	private static func isTransient(_ error: Error) -> Bool {
		switch error {
		case let urlError as URLError:
			return HTTPClientSupport.isTransient(urlError)
		case let s3Error as S3Error:
			return transientStatusCodes.contains(s3Error.statusCode) || S3Error.isTransient(code: s3Error.code)
		case S3ResponseError.unparseableResult, is S3TransientDeletionRefusal:
			return true
		default:
			return false
		}
	}
}

/// The metadata of an object from the headers of the response to a `HEAD` request.
struct S3ObjectHead {
	/// In whole seconds, whereas a listing can name fractions of a second.
	let lastModified: Date?
	let size: Int?
	let eTag: String?

	init(_ response: HTTPURLResponse) {
		self.lastModified = response.value(forHTTPHeaderField: "Last-Modified").flatMap(Date.date(fromRFC822:))
		self.size = response.value(forHTTPHeaderField: "Content-Length").flatMap { Int($0) }
		self.eTag = response.value(forHTTPHeaderField: "ETag")
	}
}

enum S3DeletionOutcome {
	/// Every object is gone.
	case deleted
	/// S3 answered and refused to delete some or all of the objects.
	case refused(S3DeletionRefusal)
	/// The request failed without an answer, so it is unknown which objects were deleted. `answeredBefore` tells whether S3 answered an earlier attempt of it with an error.
	case unknown(Error, answeredBefore: Bool)
}

enum S3DeletionRefusal {
	/// The objects that a `DeleteObjects` request refused to delete.
	case members([S3DeletionFailure])
	/// S3 answered the whole request with an error or with a result that can't be read, which counts as refusing every object of it.
	case request(Error)
}

/// A `DeleteObjects` response whose refusals all have transient codes, which `send` retries. Its description, which `send` logs for each attempt, holds only the count and codes rather than every refused key.
private struct S3TransientDeletionRefusal: Error, CustomStringConvertible {
	let failures: [S3DeletionFailure]

	var description: String {
		return "S3TransientDeletionRefusal(count: \(failures.count), codes: \(Set(failures.compactMap(\.code)).sorted()))"
	}
}
