//
//  OAuthTokenSource.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 21.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// Supplies the access token of the requests of an OAuth provider's client, and keeps the login's account info.
protocol OAuthTokenSource: BearerTokenSource {
	func storedAccountInfo() throws -> OAuthAccountInfo?
	func hasStoredToken() throws -> Bool
	func updateAccountInfo(_ accountInfo: OAuthAccountInfo) async throws
	func deauthenticate() async throws
}

extension OAuthTokenSource {
	func storedUsername() throws -> String? {
		return try storedAccountInfo()?.username
	}

	/// Stores account info that differs from the stored one. A failure is only logged, because the account info is just shown.
	func storeAccountInfoIfChanged(_ accountInfo: OAuthAccountInfo) async {
		do {
			guard try storedAccountInfo() != accountInfo else {
				return
			}
			try await updateAccountInfo(accountInfo)
		} catch {
			CloudAccessDDLogDebug("OAuthTokenSource: storing the account info failed with \(error)")
		}
	}
}

/// The token of a login that the `OAuthPersistence` keeps and `OAuthTokenStore` refreshes.
final class StoredOAuthTokenSource: OAuthTokenSource {
	private let store: OAuthTokenStore
	private let revoke: @Sendable (OAuthToken) async throws -> Void

	/**
	 - Parameter refresher: Sends the refresh grant of the given token once and returns the new token.
	 - Parameter revoke: Revokes the token of the login when it is deauthenticated, after it was deleted.
	 */
	init(provider: OAuthProvider, account: String, persistence: OAuthPersistence, legacyDecoder: @escaping @Sendable (Data) throws -> OAuthToken, refresher: @escaping @Sendable (OAuthToken) async throws -> OAuthToken, revoke: @escaping @Sendable (OAuthToken) async throws -> Void, assertion: ProcessExecutionAssertion = ProcessExecutionAssertion(), coordinator: OAuthTokenCoordinator = .shared) {
		self.store = OAuthTokenStore(provider: provider, account: account, persistence: persistence, legacyDecoder: legacyDecoder, refresher: refresher, assertion: assertion, coordinator: coordinator)
		self.revoke = revoke
	}

	func accessToken() async throws -> String {
		return try await store.accessToken()
	}

	func refresh(rejecting accessToken: String) async throws -> String {
		return try await store.refresh(rejecting: accessToken)
	}

	func storedAccountInfo() throws -> OAuthAccountInfo? {
		return try store.storedAccountInfo()
	}

	func hasStoredToken() throws -> Bool {
		return try store.hasStoredToken()
	}

	func updateAccountInfo(_ accountInfo: OAuthAccountInfo) async throws {
		try await store.updateAccountInfo(accountInfo)
	}

	func replace(with token: OAuthToken) async throws {
		try await store.replace(with: token)
	}

	func storedToken() throws -> OAuthToken {
		return try store.storedToken()
	}

	func deauthenticate() async throws {
		try await store.delete(revoking: revoke)
	}
}

/// The token of a login that isn't stored yet, for the request that reads the account.
struct StaticOAuthTokenSource: OAuthTokenSource {
	let token: String
	/// The host of the API that the token is valid for, if the provider binds tokens to one.
	var apiHost: String?

	func accessToken() async throws -> String {
		return token
	}

	func refresh(rejecting accessToken: String) async throws -> String {
		throw CloudProviderError.unauthorized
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
