//
//  URL+SharePointValidation.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 13.03.25.
//  Copyright © 2025 Skymatic GmbH. All rights reserved.
//

import Foundation

public extension URL {
	/**
	 Checks that the URL names a SharePoint site, in the form `https://<tenant>.sharepoint.com/(sites|teams)/<name>` or `https://<tenant>.sharepoint.de/(sites|teams)/<name>`, where `<name>`, with any query or fragment after it, contains no slash.

	 Tenants that came from Microsoft Cloud Deutschland keep their `.sharepoint.de` domain in the global cloud. The domains of the other national clouds, such as `.sharepoint.us` and `.sharepoint.cn`, are rejected, because their Graph and sign-in endpoints differ from the global ones that this library uses.

	 - Returns: The URL itself.
	 - Throws: `SharePointURLValidationError.emptyURL` for an empty URL and `SharePointURLValidationError.invalidURL` for any other URL outside that form.
	 */
	@discardableResult
	func validateForSharePoint() throws -> URL {
		let urlString = absoluteString
		guard !urlString.isEmpty else {
			throw SharePointURLValidationError.emptyURL
		}
		// Regex pattern breakdown:
		// ^https:\/\/                         => URL must start with "https://"
		// [a-zA-Z0-9-]+\.sharepoint\.(com|de) => Host must be a single tenant label followed by ".sharepoint.com" or ".sharepoint.de"
		// \/(sites|teams)\/                   => Path must contain either "/sites/" or "/teams/"
		// [^\/]+                              => Site name must contain one or more characters that are not a slash
		// $                                   => End of string
		let pattern = #"^https:\/\/[a-zA-Z0-9-]+\.sharepoint\.(com|de)\/(sites|teams)\/[^\/]+$"#
		let regex = try NSRegularExpression(pattern: pattern)
		let range = NSRange(urlString.startIndex..., in: urlString)
		guard regex.firstMatch(in: urlString, range: range) != nil else {
			throw SharePointURLValidationError.invalidURL
		}
		return self
	}
}

public enum SharePointURLValidationError: Error {
	case emptyURL
	case invalidURL
}
