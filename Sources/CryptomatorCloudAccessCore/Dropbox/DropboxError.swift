//
//  DropboxError.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 03.06.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

enum DropboxError: Error, Equatable {
	/// The API answered with a status that the method doesn't map to a `CloudProviderError`. The summary is the body's `error_summary`, e.g., `path/malformed_path/..`, or the first line of a plain-text 400 body. It is `nil` if the body has neither, and in an error that is thrown in place of the one for a taken name (`isNameTaken`).
	case apiError(statusCode: Int, summary: String?)
	/// A response had content that the library can't use, e.g., a malformed body or an offset that the upload can't continue from.
	case unexpectedContent

	/// Whether Dropbox refused a write because of a conflict at a path, e.g., `path/conflict/file/..` for an upload or `to/conflict/folder/..` for a move onto an existing item.
	var isNameTaken: Bool {
		guard case let .apiError(statusCode: 409, summary) = self else {
			return false
		}
		let tags = DropboxErrorResponse.tags(of: summary)
		return ["path", "path_write", "from_write", "to"].contains(tags.first) && tags.dropFirst().first == "conflict"
	}

	/// A 429, a 5xx, or a 409 whose `error_summary` has the tag `too_many_write_operations` at any level. The summary is read only for a 409, so that a successful body isn't decoded for it.
	static func isRetryable(statusCode: Int, summary: @autoclosure () -> String?) -> Bool {
		switch statusCode {
		case 409:
			return DropboxErrorResponse.tags(of: summary()).contains("too_many_write_operations")
		case 429, 500...:
			return true
		default:
			return false
		}
	}
}
