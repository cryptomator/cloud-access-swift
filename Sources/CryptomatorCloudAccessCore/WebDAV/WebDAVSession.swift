//
//  WebDAVSession.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 07.10.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The failure of a WebDAV request. The provider maps it to a `CloudProviderError` where one applies, e.g., a 401 to `unauthorized`.
public enum WebDAVError: Error, Equatable {
	/// The server answered with a status other than 2xx.
	case httpError(statusCode: Int)
	/// The server's response can't be read, e.g., because its body is too long.
	case unexpectedResponse
}

/// Answers the per-task challenges of a WebDAV server, e.g., Basic or Digest, with the credential, and trusts the server certificate that the credential allows. It refuses a password challenge from an `http` server to a task that started on `https`. The other session-level challenges, e.g., NTLM or a client certificate, get default handling.
struct WebDAVChallengeHandler: SplitURLSession.ChallengeHandler {
	private static let sessionWideAuthenticationMethods = [NSURLAuthenticationMethodServerTrust, NSURLAuthenticationMethodClientCertificate, NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodNegotiate]

	let credential: WebDAVCredential

	func decision(for challenge: URLAuthenticationChallenge, task: URLSessionTask) -> SplitURLSession.ChallengeDecision {
		let protectionSpace = challenge.protectionSpace
		let decision = WebDAVChallengeHandler.decision(authenticationMethod: protectionSpace.authenticationMethod, previousFailureCount: challenge.previousFailureCount, serverTrust: protectionSpace.serverTrust, isDowngrade: WebDAVChallengeHandler.isDowngrade(of: protectionSpace, originalURL: task.originalRequest?.url), credential: credential)
		if (decision.failure as? URLError)?.code == .appTransportSecurityRequiresSecureConnection {
			CloudAccessDDLogDebug("WebDAVChallengeHandler: refused the password challenge of \(HTTPDebugLogger.redactedURLString(task.currentRequest?.url, urlLogging: .originOnly)) for a task that started on HTTPS")
		}
		return decision
	}

	/// Whether a server reached over `http` asks for the credential of a task that started on `https`. A background session follows a redirect from `https` to `http` without asking `SplitURLSessionDelegate`, which refuses it for a foreground session. A proxy doesn't count, because an HTTP proxy's protection space reads `http` for an `https` task too.
	static func isDowngrade(of protectionSpace: URLProtectionSpace, originalURL: URL?) -> Bool {
		return !protectionSpace.isProxy() && protectionSpace.protocol == NSURLProtectionSpaceHTTP && originalURL?.scheme?.lowercased() == "https"
	}

	/// - Parameter isDowngrade: Whether the challenge comes from a downgrade (`isDowngrade(of:originalURL:)`). A credential challenge from one is cancelled with `URLError(.appTransportSecurityRequiresSecureConnection)`, so that the password doesn't go out unencrypted.
	static func decision(authenticationMethod: String, previousFailureCount: Int, serverTrust: SecTrust?, isDowngrade: Bool, credential: WebDAVCredential) -> SplitURLSession.ChallengeDecision {
		if sessionWideAuthenticationMethods.contains(authenticationMethod) {
			guard previousFailureCount < 1 else {
				return SplitURLSession.ChallengeDecision(disposition: .cancelAuthenticationChallenge, credential: nil, failure: nil)
			}
			if authenticationMethod == NSURLAuthenticationMethodServerTrust, let serverTrust, let allowedCertificate = credential.allowedCertificate, TLSCertificateValidator.matchesLeafCertificate(of: serverTrust, allowedCertificate: allowedCertificate) {
				return SplitURLSession.ChallengeDecision(disposition: .useCredential, credential: URLCredential(trust: serverTrust), failure: nil)
			}
			return SplitURLSession.ChallengeDecision(disposition: .performDefaultHandling, credential: nil, failure: nil)
		} else {
			guard !isDowngrade else {
				return SplitURLSession.ChallengeDecision(disposition: .cancelAuthenticationChallenge, credential: nil, failure: URLError(.appTransportSecurityRequiresSecureConnection))
			}
			guard previousFailureCount < 1 else {
				return SplitURLSession.ChallengeDecision(disposition: .cancelAuthenticationChallenge, credential: nil, failure: WebDAVError.httpError(statusCode: 401))
			}
			return SplitURLSession.ChallengeDecision(disposition: .useCredential, credential: URLCredential(user: credential.username, password: credential.password, persistence: .forSession), failure: nil)
		}
	}
}

/// Runs WebDAV requests on a `SplitURLSession` and maps their outcomes strictly: anything but a 2xx response throws.
final class WebDAVSession: Sendable {
	/// The maximum length of a response body that is kept in memory. A longer body fails the request with `WebDAVError.unexpectedResponse`. Only the debug log tells this cause apart from other unexpected responses.
	private static let maxResponseBodyLength = 1024 * 1024

	private let session: SplitURLSession

	init(credential: WebDAVCredential, configuration: URLSessionConfiguration, metadataConfiguration: URLSessionConfiguration?, hooks: SplitURLSession.Hooks = SplitURLSession.Hooks(), registry: BackgroundURLSessionRegistry = .shared) {
		self.session = SplitURLSession(configuration: configuration, metadataConfiguration: metadataConfiguration, challengeHandler: WebDAVChallengeHandler(credential: credential), hooks: hooks, registry: registry)
	}

	/**
	 Creates a WebDAV session whose file downloads and uploads run on a background URL session, and whose other requests, including streamed folder listings, run on a foreground URL session.
	 */
	static func createBackgroundSession(credential: WebDAVCredential, sessionIdentifier: String, sharedContainerIdentifier: String?) -> WebDAVSession {
		return WebDAVSession(credential: credential, configuration: HTTPClientSupport.hardenedBackground(identifier: sessionIdentifier, sharedContainerIdentifier: sharedContainerIdentifier), metadataConfiguration: HTTPClientSupport.hardened(.default))
	}

	convenience init(credential: WebDAVCredential) {
		self.init(credential: credential, configuration: HTTPClientSupport.hardened(.default), metadataConfiguration: nil)
	}

	// MARK: - Requests

	func performDataTask(with request: URLRequest) async throws -> (HTTPURLResponse, Data?) {
		let outcome = try await session.data(request, bodyLimit: WebDAVSession.maxResponseBodyLength, bodyLogging: .logged)
		return try (WebDAVSession.successfulResponse(of: outcome), outcome.data)
	}

	func performDownloadTask(with request: URLRequest, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> HTTPURLResponse {
		let outcome = try await session.download(request, route: .transfer, handler: WebDAVSession.downloadHandler(movingTo: localURL), bodyLogging: .logged, urlLogging: .redacted, progress: progress, cancelsBeforeResume: true, onTaskCreation: onTaskCreation)
		return try WebDAVSession.successfulDownloadResponse(of: outcome)
	}

	/// Streams the response of a metadata request, e.g., a folder listing, to `localURL` on the foreground session.
	func performMetadataDownloadTask(with request: URLRequest, to localURL: URL) async throws -> HTTPURLResponse {
		let outcome = try await session.download(request, route: .metadata, handler: WebDAVSession.downloadHandler(movingTo: localURL), bodyLogging: .logged, urlLogging: .redacted, progress: nil, cancelsBeforeResume: true, onTaskCreation: nil)
		return try WebDAVSession.successfulDownloadResponse(of: outcome)
	}

	func performUploadTask(with request: URLRequest, fromFile fileURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> (HTTPURLResponse, Data?) {
		let outcome = try await session.upload(request, fromFile: fileURL, bodyLimit: WebDAVSession.maxResponseBodyLength, bodyLogging: .logged, urlLogging: .redacted, progress: progress, cancelsBeforeResume: true, onTaskCreation: onTaskCreation)
		return try (WebDAVSession.successfulResponse(of: outcome), outcome.data)
	}

	// MARK: - Outcomes

	/// Moves the body of a 2xx download to `localURL`, failing if an item exists there. The body of any other response is left to the system, which deletes it.
	static func downloadHandler(movingTo localURL: URL) -> SplitURLSession.DownloadHandler {
		return { location, response in
			guard let httpResponse = response as? HTTPURLResponse, (200 ... 299).contains(httpResponse.statusCode) else {
				return .none
			}
			try FileManager.default.moveItem(at: location, to: localURL)
			return .file(localURL)
		}
	}

	/**
	 Returns the 2xx response of an attempt.

	 - Throws: In this order: `WebDAVError.unexpectedResponse` for a body over the limit, the attempt's other recorded failure (e.g., of a challenge or a download handler), `CancellationError` if the attempt was cancelled, `WebDAVError.httpError` for a non-2xx status even with a transport error, the transport error, and `WebDAVError.unexpectedResponse` if there is no HTTP response.
	 */
	static func successfulResponse(of outcome: SplitURLSession.Outcome) throws -> HTTPURLResponse {
		if case let SplitURLSessionError.responseBodyTooLarge(limit)? = outcome.recordedFailure {
			CloudAccessDDLogDebug("WebDAVSession: discarded a response body over \(limit) bytes")
			throw WebDAVError.unexpectedResponse
		} else if let recordedFailure = outcome.recordedFailure {
			throw recordedFailure
		}
		if let error = outcome.error, isCancellationError(error) {
			throw CancellationError()
		}
		switch (outcome.response, outcome.error) {
		case let (httpResponse as HTTPURLResponse, _) where !(200 ... 299).contains(httpResponse.statusCode):
			throw WebDAVError.httpError(statusCode: httpResponse.statusCode)
		case let (_, .some(error)):
			throw error
		case let (httpResponse as HTTPURLResponse, nil):
			return httpResponse
		default:
			throw WebDAVError.unexpectedResponse
		}
	}

	static func successfulDownloadResponse(of outcome: SplitURLSession.Outcome) throws -> HTTPURLResponse {
		let httpResponse = try successfulResponse(of: outcome)
		guard case .file = outcome.body else {
			throw WebDAVError.unexpectedResponse
		}
		return httpResponse
	}
}
