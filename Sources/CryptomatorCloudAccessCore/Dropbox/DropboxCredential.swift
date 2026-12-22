//
//  DropboxCredential.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 23.09.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

public enum DropboxCredentialError: Error {
	case noUsername
	case missingUserID
}

/// What an app can show to tell a user's Dropbox accounts apart.
public struct DropboxAccountInfo: Sendable, Equatable {
	/// The account's email, which several accounts can share.
	public let email: String
	/// The name of the account's team, or `nil` if the account isn't a member of a team. From `cachedAccountInfo()`, `nil` can also mean that no team name was stored yet.
	public let teamName: String?

	init(_ accountInfo: OAuthAccountInfo) {
		self.email = accountInfo.username
		self.teamName = accountInfo.teamName
	}
}

/// The login of a Dropbox account, which the `oauth` of its `DropboxSetup` keeps under the user ID, the account's `uid`. Persist the user ID to re-create the credential later.
public final class DropboxCredential: Sendable {
	public let userID: String
	let tokenSource: any OAuthTokenSource

	init(userID: String, tokenSource: any OAuthTokenSource) {
		self.userID = userID
		self.tokenSource = tokenSource
	}

	/**
	 Creates the credential of a login that `DropboxAuthenticator` or a Dropbox SDK stored. It reads nothing until the first request.

	 - Throws: `DropboxCredentialError.missingUserID` for an empty user ID.
	 */
	public convenience init(userID: String, setup: DropboxSetup) throws {
		guard !userID.isEmpty else {
			throw DropboxCredentialError.missingUserID
		}
		self.init(userID: userID, tokenSource: DropboxCredential.makeTokenSource(userID: userID, oauth: setup.oauth, endpoint: DropboxOAuthEndpoint(setup: setup)))
	}

	static func makeTokenSource(userID: String, oauth: OAuthPersistence, endpoint: DropboxOAuthEndpoint, assertion: ProcessExecutionAssertion = ProcessExecutionAssertion()) -> StoredOAuthTokenSource {
		return StoredOAuthTokenSource(provider: .dropbox, account: userID, persistence: oauth, legacyDecoder: DropboxLegacyToken.decode, refresher: { token in
			try await endpoint.refresh(token)
		}, revoke: { token in
			try await endpoint.revoke(token)
		}, assertion: assertion)
	}

	/**
	 Exchanges the authorization code of a login for a token, and stores the token with the account's email and team name under its `uid`.

	 Nothing is stored if the exchange or the account request fails, or the task was cancelled meanwhile.

	 - Parameter codeVerifier: The PKCE code verifier of the login's authorize request.
	 - Throws: `DropboxCredentialError.missingUserID` if Dropbox returned no `uid`, `CloudProviderError.unauthorized` if the account request is answered with a 401 that isn't for a suspended account, and otherwise what the code exchange, the account request or saving the token throws.
	 */
	@concurrent
	package static func completeAuthentication(authorizationCode: String, codeVerifier: String, setup: DropboxSetup) async throws -> DropboxCredential {
		let endpoint = DropboxOAuthEndpoint(setup: setup)
		return try await completeAuthentication(authorizationCode: authorizationCode, codeVerifier: codeVerifier, endpoint: endpoint, makeClient: { DropboxClient.foreground(tokenSource: $0) }, makeTokenSource: { userID in
			makeTokenSource(userID: userID, oauth: setup.oauth, endpoint: endpoint)
		})
	}

	static func completeAuthentication(authorizationCode: String, codeVerifier: String, endpoint: DropboxOAuthEndpoint, makeClient: (any BearerTokenSource) -> DropboxClient, makeTokenSource: (_ userID: String) -> StoredOAuthTokenSource) async throws -> DropboxCredential {
		let (token, userID) = try await endpoint.exchange(code: authorizationCode, codeVerifier: codeVerifier)
		let account = try await currentAccount(of: makeClient(StaticOAuthTokenSource(token: token.accessToken)))
		let tokenSource = try await OAuthLogin.store(token.replacingAccountInfo(with: account.accountInfo), userID: userID, makeTokenSource: makeTokenSource)
		return DropboxCredential(userID: userID, tokenSource: tokenSource)
	}

	/// Returns whether a login is stored for the account, without a request. A stored login can still be rejected by Dropbox.
	public func hasStoredLogin() throws -> Bool {
		return try tokenSource.hasStoredToken()
	}

	/**
	 Returns the account's email and team name that were stored with the login, without a request.

	 - Returns: `nil` if no login is stored, or if no email was stored with it yet, e.g., because a Dropbox SDK stored the login. If library version 5.1 or earlier stored the email, only the team name is `nil`. `getAccountInfo()` and `getUsername()` store what is missing from a stored login.
	 */
	public func cachedAccountInfo() throws -> DropboxAccountInfo? {
		return try tokenSource.storedAccountInfo().map(DropboxAccountInfo.init)
	}

	/// Returns the email of `cachedAccountInfo()`.
	public func cachedUsername() throws -> String? {
		return try tokenSource.storedUsername()
	}

	/**
	 Asks Dropbox for the account's email and team name, and stores them with the login if one of them changed. A failure to store them is only logged, so `cachedAccountInfo()` can still return the old ones afterwards.

	 - Throws: `DropboxCredentialError.noUsername` if Dropbox returned no email, `CloudProviderError.unauthorized` if the request is answered with a 401 that isn't for a suspended account, and otherwise what the request throws.
	 */
	@concurrent
	public func getAccountInfo() async throws -> DropboxAccountInfo {
		return try await getAccountInfo(client: .foreground(tokenSource: tokenSource))
	}

	func getAccountInfo(client: DropboxClient) async throws -> DropboxAccountInfo {
		guard let accountInfo = try await DropboxCredential.currentAccount(of: client).accountInfo else {
			throw DropboxCredentialError.noUsername
		}
		await tokenSource.storeAccountInfoIfChanged(accountInfo)
		return DropboxAccountInfo(accountInfo)
	}

	/// Calls `getAccountInfo()`, which also stores the team name, and returns only the email.
	@concurrent
	public func getUsername() async throws -> String {
		return try await getAccountInfo().email
	}

	/// Maps only a 401, through `DropboxCloudProvider.convertUnauthorizedError`, because the account request has no route errors for the provider's 409 mapping to read.
	private static func currentAccount(of client: DropboxClient) async throws -> DropboxAccount {
		do {
			return try await client.currentAccount()
		} catch {
			throw DropboxCloudProvider.convertUnauthorizedError(error)
		}
	}

	/// Deletes the stored token and then revokes the tokens of this login only, so that the account stays signed in on the user's other devices. The token is deleted also if the revocation, or the refresh before it, fails.
	@concurrent
	public func deauthenticate() async throws {
		try await tokenSource.deauthenticate()
	}
}
