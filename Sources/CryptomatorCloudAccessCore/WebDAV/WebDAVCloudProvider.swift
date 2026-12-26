//
//  WebDAVCloudProvider.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 29.06.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

enum WebDAVProviderError: Error {
	case resolvingURLFailed
	/// A PROPFIND response that the provider can't use, including one with a construct or an encoding that `WebDAVXMLGuard` doesn't support (`WebDAVXMLGuardError.unsupported`).
	case invalidResponse
	/// A PROPFIND response exceeds a cap of `WebDAVXMLLimits`: the text of an element or the nesting, which `PropfindResponseParser` enforces, or a cap of `WebDAVXMLGuard`.
	case responseTooLarge
}

private extension CloudItemVersion {
	/// The ETag of a `getetag` property if it is a single strong one, i.e., one quoted string of visible ASCII characters. A server compares `If-Match` only with a strong ETag (RFC 9110, section 13.1.1).
	init?(eTag: String) {
		let quote = UInt8(ascii: "\"")
		let bytes = eTag.utf8
		guard bytes.count >= 2, bytes.first == quote, bytes.last == quote, bytes.dropFirst().dropLast().allSatisfy({ (0x21 ... 0x7E).contains($0) && $0 != quote }) else {
			return nil
		}
		self.init(eTag)
	}
}

extension CloudItemMetadata {
	init(_ propfindResponseElement: PropfindResponseElement, cloudPath: CloudPath) {
		let version = propfindResponseElement.collection ? nil : propfindResponseElement.eTag.flatMap { CloudItemVersion(eTag: $0) }
		self.init(name: cloudPath.lastPathComponent, cloudPath: cloudPath, itemType: propfindResponseElement.collection ? .folder : .file, lastModifiedDate: propfindResponseElement.lastModified, size: propfindResponseElement.contentLength, version: version)
	}
}

/**
 Cloud provider for WebDAV.
 */
public final class WebDAVCloudProvider: CloudProvider {
	private static let defaultPropertyNames = ["getlastmodified", "getcontentlength", "getetag", "resourcetype"]

	private let client: WebDAVClient
	let directoryContentCache: DirectoryContentCache
	private let temporaryDirectory: TemporaryDirectory

	/**
	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing. WebDAV lists a folder in one response, whose items the provider saves on disk and returns page by page.
	 - Throws: An error of the file system or of SQLite if the provider can't create its cache in the temporary folder, e.g., when the disk is full.
	 */
	public convenience init(credential: WebDAVCredential, maxPageSize: Int = .max) throws {
		try self.init(client: WebDAVClient(credential: credential), maxPageSize: maxPageSize)
	}

	/**
	 Creates a WebDAV provider whose file downloads and uploads run on the background URL session of `sessionIdentifier`, and whose other requests, including streamed folder listings, run on a foreground URL session.

	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing. WebDAV lists a folder in one response, whose items the provider saves on disk and returns page by page.
	 - Parameter sessionIdentifier: The identifier of the background URL session. Providers created with the same identifier share one session, which the first of them configures, so use a separate identifier for each account.
	 - Parameter sharedContainerIdentifier: The container into which the background URL session downloads files, which an app extension must share with its app, or `nil` in the app.
	 - Throws: An error of the file system or of SQLite if the provider can't create its cache in the temporary folder, e.g., when the disk is full.
	 */
	public static func withBackgroundSession(credential: WebDAVCredential, maxPageSize: Int = .max, sessionIdentifier: String, sharedContainerIdentifier: String?) throws -> WebDAVCloudProvider {
		let session = WebDAVSession.createBackgroundSession(credential: credential, sessionIdentifier: sessionIdentifier, sharedContainerIdentifier: sharedContainerIdentifier)
		return try WebDAVCloudProvider(client: WebDAVClient(credential: credential, session: session), maxPageSize: maxPageSize)
	}

	init(client: WebDAVClient, maxPageSize: Int = .max) throws {
		self.client = client
		self.temporaryDirectory = try TemporaryDirectory()
		self.directoryContentCache = try DirectoryContentDBCache(in: temporaryDirectory, maxPageSize: maxPageSize)
	}

	// MARK: - CloudProvider API

	@concurrent
	public func fetchItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		try cloudPath.checkResolvable()
		return try await getItemMetadata(at: cloudPath)
	}

	/// Doesn't check for cancellation, so that an upload can still fetch the metadata to return after its remote change.
	private func getItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		let url = try resolvedURL(for: cloudPath)
		do {
			let (response, data) = try await client.PROPFIND(url: url, depth: .zero, propertyNames: WebDAVCloudProvider.defaultPropertyNames)
			guard let data else {
				throw WebDAVProviderError.invalidResponse
			}
			try checkMarkup { try WebDAVXMLGuard.validate(data) }
			let parser = PropfindResponseParser(XMLParser(data: data), responseURL: response.url ?? url)
			guard let element = try parser.getRequestedElement() else {
				throw WebDAVProviderError.invalidResponse
			}
			return CloudItemMetadata(element, cloudPath: cloudPath)
		} catch WebDAVError.httpError(statusCode: 405) {
			// Workaround for: https://github.com/nextcloud/server/issues/34574
			throw CloudProviderError.itemNotFound
		} catch {
			throw convertStandardError(error)
		}
	}

	@concurrent
	public func fetchItemList(forFolderAt cloudPath: CloudPath, withPageToken pageToken: String?) async throws -> CloudItemList {
		try Task.checkCancellation()
		try cloudPath.checkResolvable()
		do {
			if let pageToken {
				return try directoryContentCache.getPage(for: cloudPath, pageToken: pageToken)
			}
			return try await publishPropfindResponseSnapshot(forFolderAt: cloudPath)
		} catch WebDAVError.httpError(statusCode: 405) {
			// Workaround for: https://github.com/nextcloud/server/issues/34574
			throw CloudProviderError.itemNotFound
		} catch {
			throw convertStandardError(error)
		}
	}

	private func publishPropfindResponseSnapshot(forFolderAt cloudPath: CloudPath) async throws -> CloudItemList {
		let url = try resolvedURL(for: cloudPath)
		let tmpFileURL = ProcessTemporaryDirectory.makeFileURL(in: temporaryDirectory.url)
		defer {
			try? FileManager.default.removeItem(at: tmpFileURL)
		}
		let response = try await client.PROPFIND(url: url, depth: .one, to: tmpFileURL, propertyNames: WebDAVCloudProvider.defaultPropertyNames)
		try Task.checkCancellation()
		try checkMarkup { try WebDAVXMLGuard.validate(fileAt: tmpFileURL) }
		let responseURL = response.url ?? url
		guard let inputStream = InputStream(url: tmpFileURL) else {
			throw WebDAVProviderError.invalidResponse
		}
		return try await directoryContentCache.publishSnapshot(of: cloudPath) { snapshot in
			let parser = CachePropfindResponseParser(XMLParser(stream: inputStream), responseURL: responseURL, cache: directoryContentCache, snapshot: snapshot)
			try parser.fillCache()
			inputStream.close()
		}
	}

	@concurrent
	public func downloadFile(from cloudPath: CloudPath, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		try cloudPath.checkResolvable()
		let url = try resolvedURL(for: cloudPath)
		let phases = Progress.phases(of: progress, 999)
		do {
			// A GET request on a collection doesn't fail, so the metadata is fetched first to ensure that the item is a file.
			let remoteMetadata = try await getItemMetadata(at: cloudPath)
			guard remoteMetadata.itemType == .file else {
				throw CloudProviderError.itemTypeMismatch
			}
			try Task.checkCancellation()
			let metadata = try await DownloadOperation.download(to: localURL, transfer: { stagedFile in
				_ = try await client.GET(from: url, to: stagedFile, progress: phases[0], onTaskCreation: onTaskCreation)
				return remoteMetadata
			})
			phases.completeTransfer()
			return metadata
		} catch {
			throw convertStandardError(error)
		}
	}

	/// With `CloudUploadMode.replaceVersion(_:)`, the provider compares the file's ETag before the transfer, and the server compares it again when it stores the file (`If-Match`). A server that ignores the header replaces a version that was saved after the first comparison.
	@concurrent
	public func uploadFile(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		let localFile = try LocalUploadFile(localURL)
		try cloudPath.checkAsTarget()
		let url = try resolvedURL(for: cloudPath)
		let phases = Progress.phases(of: progress, 999)
		do {
			let expectedETag = mode.expectedVersion?.value
			try await checkUploadTarget(at: cloudPath, mode: mode)
			try Task.checkCancellation()
			do {
				_ = try await client.PUT(url: url, fileURL: localFile.url, ifMatch: expectedETag, progress: phases[0], onTaskCreation: onTaskCreation)
			} catch WebDAVError.httpError(statusCode: 412) where expectedETag != nil {
				throw CloudProviderError.itemAlreadyExists
			}
		} catch {
			switch error {
			case WebDAVError.httpError(statusCode: 409), WebDAVError.httpError(statusCode: 404):
				throw CloudProviderError.parentFolderDoesNotExist
			case WebDAVError.httpError(statusCode: 507):
				throw CloudProviderError.quotaInsufficient
			default:
				throw convertStandardError(error)
			}
		}
		let metadata = try await getItemMetadata(at: cloudPath)
		phases.completeTransfer()
		return metadata.replacingVersion(with: nil)
	}

	/// Checks that the mode allows an upload to the path. A PUT request without a condition replaces an existing file regardless of the mode, so the metadata is fetched first.
	private func checkUploadTarget(at cloudPath: CloudPath, mode: CloudUploadMode) async throws {
		do {
			try await mode.checkTarget(getItemMetadata(at: cloudPath))
		} catch CloudProviderError.itemNotFound {
			try mode.checkTarget(nil)
		}
	}

	@concurrent
	public func createFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try cloudPath.checkAsTarget()
		let url = try resolvedURL(for: cloudPath)
		do {
			_ = try await client.MKCOL(url: url)
		} catch {
			switch error {
			case WebDAVError.httpError(statusCode: 404):
				// RFC 4918 reports a missing parent of a MKCOL as 409 and lists no 404 for it, so a 404 stays raw instead of claiming that an item is missing.
				throw error
			case WebDAVError.httpError(statusCode: 405):
				throw CloudProviderError.itemAlreadyExists
			case WebDAVError.httpError(statusCode: 409):
				throw CloudProviderError.parentFolderDoesNotExist
			case WebDAVError.httpError(statusCode: 507):
				throw CloudProviderError.quotaInsufficient
			default:
				throw convertStandardError(error)
			}
		}
	}

	@concurrent
	public func deleteFile(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await deleteItem(at: cloudPath)
	}

	@concurrent
	public func deleteFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await deleteItem(at: cloudPath)
	}

	private func deleteItem(at cloudPath: CloudPath) async throws {
		try cloudPath.checkAsSource()
		let url = try resolvedURL(for: cloudPath)
		do {
			_ = try await client.DELETE(url: url)
		} catch is WebDAVMemberFailure {
			throw CloudProviderError.deletionIncomplete
		} catch {
			throw convertStandardError(error)
		}
	}

	@concurrent
	public func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await moveItem(from: sourceCloudPath, to: targetCloudPath)
	}

	@concurrent
	public func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await moveItem(from: sourceCloudPath, to: targetCloudPath)
	}

	private func moveItem(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try sourceCloudPath.checkAsSource()
		try targetCloudPath.checkAsTarget()
		let sourceURL = try resolvedURL(for: sourceCloudPath)
		let targetURL = try resolvedURL(for: targetCloudPath)
		do {
			_ = try await client.MOVE(sourceURL: sourceURL, destinationURL: targetURL)
		} catch {
			switch error {
			case let memberFailure as WebDAVMemberFailure:
				// The target isn't known to be complete, so this isn't `moveCompletedWithSourceRemaining`.
				throw WebDAVError.httpError(statusCode: memberFailure.statusCode)
			case WebDAVError.httpError(statusCode: 409), WebDAVError.httpError(statusCode: 415):
				// SabreDAV answers a destination whose parent is missing with 409, and one whose parent is no collection with 415.
				throw CloudProviderError.parentFolderDoesNotExist
			case WebDAVError.httpError(statusCode: 412):
				throw CloudProviderError.itemAlreadyExists
			case WebDAVError.httpError(statusCode: 507):
				throw CloudProviderError.quotaInsufficient
			default:
				throw convertStandardError(error)
			}
		}
	}

	private func resolvedURL(for cloudPath: CloudPath) throws -> URL {
		guard let url = URL(cloudPath: cloudPath, relativeTo: client.baseURL) else {
			throw WebDAVProviderError.resolvingURLFailed
		}
		return url
	}

	private func checkMarkup(_ check: () throws -> Void) throws {
		do {
			try check()
		} catch let error as WebDAVXMLGuardError {
			CloudAccessDDLogDebug("WebDAVCloudProvider: refused response markup: \(error)")
			switch error {
			case .limitExceeded:
				throw WebDAVProviderError.responseTooLarge
			case .unsupported:
				throw WebDAVProviderError.invalidResponse
			}
		}
	}

	func convertStandardError(_ error: Error) -> Error {
		switch error {
		case WebDAVError.httpError(statusCode: 401):
			// A rejected credential arrives as 401. A 403 concerns the item or the share (e.g., a read-only share), and editing the account can't fix it.
			return CloudProviderError.unauthorized
		case WebDAVError.httpError(statusCode: 404):
			return CloudProviderError.itemNotFound
		default:
			return convertingNetworkConnectionError(error)
		}
	}
}
