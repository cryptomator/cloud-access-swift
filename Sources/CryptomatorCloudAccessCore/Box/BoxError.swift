//
//  BoxError.swift
//  CryptomatorCloudAccessCore
//
//  Created by Majid Achhoud on 15.04.24.
//  Copyright © 2024 Skymatic GmbH. All rights reserved.
//

import Foundation

enum BoxError: Error, Equatable {
	/// The API answered with a status that the method doesn't map to a `CloudProviderError`. The `code` and `message` come from the error body, and the `code` falls back to the `error` of the `WWW-Authenticate` challenge if the body has none. The `message` is `nil` unless the response came from the request's origin. Both are `nil` in an error that is thrown in place of the one for a taken name (`isNameTaken`).
	case apiError(statusCode: Int, code: String?, message: String?)
	/// The file still wasn't ready to download, or the upload still wasn't processed, after the last attempt.
	case fileNotReady
	/// A response or a stored token had content that the library can't use, e.g., a malformed body or an upload URL outside Box.
	case unexpectedContent
	case inconsistentCache

	/// Whether Box refused a request because an item holds the name, or because another request that isn't finished yet is taking it. Box also answers 409 for other conflicts, e.g., a locked folder, so only the code tells.
	var isNameTaken: Bool {
		guard case let .apiError(statusCode: 409, code?, _) = self else {
			return false
		}
		return ["item_name_in_use", "name_temporarily_reserved"].contains(code)
	}
}
