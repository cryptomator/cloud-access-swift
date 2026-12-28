//
//  PCloudJSON.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 19.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The metadata of a file or folder, requested with `timeformat=timestamp`.
struct PCloudMetadata: Decodable, Equatable, Sendable {
	let isFolder: Bool
	let name: String
	let fileID: UInt64?
	let folderID: UInt64?
	let parentFolderID: UInt64?
	let modified: UInt32
	let size: UInt64?
	/// A hash of a file's content, which a folder doesn't have.
	let hash: UInt64?

	static let fieldNames = Set(CodingKeys.allCases.map(\.stringValue))

	var identifier: UInt64? {
		return isFolder ? folderID : fileID
	}

	private enum CodingKeys: String, CodingKey, CaseIterable {
		case isFolder = "isfolder"
		case name
		case fileID = "fileid"
		case folderID = "folderid"
		case parentFolderID = "parentfolderid"
		case modified
		case size
		case hash
	}
}

/// The file that an upload stored.
struct PCloudUploadedFile: Decodable, Sendable {
	let metadata: PCloudMetadata
	/// Whether the metadata has the key `conflicted`, whatever its value.
	let isConflicted: Bool

	init(from decoder: Decoder) throws {
		self.metadata = try PCloudMetadata(from: decoder)
		self.isConflicted = try decoder.container(keyedBy: CodingKeys.self).contains(.conflicted)
	}

	/**
	 Returns the identifier of the uploaded file if pCloud stored it as a conflicted copy beside the file that it should have replaced, and otherwise `nil`.

	 A copy is a file of its own that is marked as conflicted. Its name isn't judged, because pCloud could report a replaced file under another spelling of the requested name.
	 */
	func conflictedCopyID(insteadOf existingFileID: UInt64) -> UInt64? {
		guard isConflicted, let fileID = metadata.fileID, fileID != existingFileID else {
			return nil
		}
		return fileID
	}

	private enum CodingKeys: String, CodingKey {
		case conflicted
	}
}

/// A folder listing whose children stay in the file that the listing was downloaded to.
struct PCloudFolderListing: Sendable {
	let folder: PCloudMetadata
	/// Whether the listing's `contents` is an array, which it is for a folder without children too.
	let hasContents: Bool
	let fileURL: URL
}

/// A temporary download link of a file. Its path and download tag grant access to the file's content, so neither may be logged.
struct PCloudFileLink: Decodable, Sendable {
	let hosts: [String]
	let path: String
	let dwltag: String
	/// The hash of the version that the link serves. pCloud doesn't document it, so a missing or unreadable one is `nil` instead of an error.
	let hash: UInt64?
}

extension PCloudFileLink {
	init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		self.hosts = try container.decode([String].self, forKey: .hosts)
		self.path = try container.decode(String.self, forKey: .path)
		self.dwltag = try container.decode(String.self, forKey: .dwltag)
		self.hash = try? container.decodeIfPresent(UInt64.self, forKey: .hash)
	}

	private enum CodingKeys: String, CodingKey {
		case hosts
		case path
		case dwltag
		case hash
	}
}

enum PCloudJSON {
	/**
	 Returns the body of a successful pCloud result, whose `result` is 0.

	 - Throws: `PCloudError.apiError` for a non-zero `result`, and `PCloudError.unexpectedContent` if the body isn't a JSON object with an integer `result`.
	 */
	static func result(of body: Data) throws -> Data {
		let result = try decode(ResultResponse.self, from: body)
		guard result.result != 0 else {
			return body
		}
		throw PCloudError.apiError(code: result.result, message: result.error)
	}

	static func metadata(in body: Data) throws -> PCloudMetadata {
		return try decode(MetadataResponse.self, from: body).metadata
	}

	/// Decodes an element of a listing's `contents`.
	static func child(in element: Data) throws -> PCloudMetadata {
		return try decode(PCloudMetadata.self, from: element)
	}

	/// Decodes the metadata of a listed folder from its fields that `PCloudListingReader` collected.
	static func folder(fromFields fields: Data) throws -> PCloudMetadata {
		return try decode(PCloudMetadata.self, from: Data("{".utf8) + fields + Data("}".utf8))
	}

	/// Reads the response of `uploadfile`, which lists the metadata of the uploaded file in an array.
	static func uploadedFile(in body: Data) throws -> PCloudUploadedFile {
		guard let uploadedFile = try decode(UploadResponse.self, from: body).metadata.first else {
			throw PCloudError.unexpectedContent
		}
		return uploadedFile
	}

	static func fileLink(in body: Data) throws -> PCloudFileLink {
		return try decode(PCloudFileLink.self, from: body)
	}

	static func email(in body: Data) throws -> String {
		return try decode(UserInfoResponse.self, from: body).email
	}

	private static func decode<T: Decodable>(_ type: T.Type, from body: Data) throws -> T {
		do {
			return try JSONDecoder().decode(type, from: body)
		} catch {
			throw PCloudError.unexpectedContent
		}
	}

	private struct ResultResponse: Decodable {
		let result: Int
		let error: String?
	}

	private struct MetadataResponse: Decodable {
		let metadata: PCloudMetadata
	}

	private struct UploadResponse: Decodable {
		let metadata: [PCloudUploadedFile]
	}

	private struct UserInfoResponse: Decodable {
		let email: String
	}
}

/// The login that the pCloud SDK stored: its `OAuth.User` as JSON, with `id`, `token`, `serverRegionId` and `httpAPIHostName`.
enum PCloudLegacyToken {
	private struct StoredUser: Decodable {
		let token: String
		let httpAPIHostName: String
	}

	/**
	 Decodes a token without a refresh token or an expiry, because pCloud tokens never expire.

	 - Throws: `PCloudError.unexpectedContent` if the data isn't such a user or its host isn't a host name of pCloud.
	 */
	static func decode(_ data: Data) throws -> OAuthToken {
		let user: StoredUser
		do {
			user = try JSONDecoder().decode(StoredUser.self, from: data)
		} catch {
			throw PCloudError.unexpectedContent
		}
		guard let apiHost = PCloudCredential.apiHost(user.httpAPIHostName) else {
			throw PCloudError.unexpectedContent
		}
		return OAuthToken(accessToken: user.token, refreshToken: nil, expiresAt: nil, apiHost: apiHost)
	}
}
