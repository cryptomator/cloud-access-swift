//
//  InvalidOAuthTokenSource.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 21.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
@testable import CryptomatorCloudAccessCore

/// Always hands out an invalid token, so that every request ends in `CloudProviderError.unauthorized`.
struct InvalidOAuthTokenSource: OAuthTokenSource {
	func accessToken() async throws -> String {
		return "invalid"
	}

	func refresh(rejecting accessToken: String) async throws -> String {
		return "invalid"
	}

	func storedAccountInfo() throws -> OAuthAccountInfo? {
		return nil
	}

	func hasStoredToken() throws -> Bool {
		return false
	}

	func updateAccountInfo(_ accountInfo: OAuthAccountInfo) async throws {}

	func deauthenticate() async throws {}
}
