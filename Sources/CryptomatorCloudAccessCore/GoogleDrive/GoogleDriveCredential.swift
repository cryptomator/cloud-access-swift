//
//  GoogleDriveCredential.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 22.09.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

@preconcurrency import AppAuthCore
import Foundation

public enum GoogleDriveCredentialError: Error {
	case noUsername
	case missingUserID
}

/// The login of a Google account, which the `oauth` of its `GoogleDriveSetup` keeps under the user ID, the `sub` of the login's ID token. Persist the user ID to re-create the credential later.
public final class GoogleDriveCredential: Sendable {
	public let userID: String
	let tokenSource: any OAuthTokenSource

	init(userID: String, tokenSource: any OAuthTokenSource) {
		self.userID = userID
		self.tokenSource = tokenSource
	}

	/**
	 Creates the credential of a login that `GoogleDriveAuthenticator` stored, or that GTMAppAuth stored for this user ID. It reads nothing until the first request.

	 - Throws: `GoogleDriveCredentialError.missingUserID` for an empty user ID.
	 */
	public convenience init(userID: String, setup: GoogleDriveSetup) throws {
		guard !userID.isEmpty else {
			throw GoogleDriveCredentialError.missingUserID
		}
		self.init(userID: userID, tokenSource: GoogleDriveCredential.makeTokenSource(userID: userID, oauth: setup.oauth, endpoint: GoogleDriveOAuthEndpoint(setup: setup)))
	}

	/// Deauthenticating the token source only deletes the stored token, because Google revokes a token for every device and client of the app's project.
	static func makeTokenSource(userID: String, oauth: OAuthPersistence, endpoint: GoogleDriveOAuthEndpoint, assertion: ProcessExecutionAssertion = ProcessExecutionAssertion()) -> StoredOAuthTokenSource {
		return StoredOAuthTokenSource(provider: .googleDrive, account: userID, persistence: oauth, legacyDecoder: GoogleDriveLegacyToken.decode, refresher: { token in
			try await endpoint.refresh(token)
		}, revoke: { _ in }, assertion: assertion)
	}

	/**
	 Stores the token of a login with the account's email, under the `sub` of its ID token.

	 - Parameter idToken: The ID token of the token response, which names the account.
	 - Throws: `GoogleDriveCredentialError.missingUserID` if the ID token can't be read or has no `sub`, and otherwise what saving the token throws.
	 */
	@concurrent
	package static func completeAuthentication(accessToken: String, refreshToken: String, expiresAt: Date?, idToken: String, setup: GoogleDriveSetup) async throws -> GoogleDriveCredential {
		let endpoint = GoogleDriveOAuthEndpoint(setup: setup)
		return try await completeAuthentication(accessToken: accessToken, refreshToken: refreshToken, expiresAt: expiresAt, idToken: idToken, makeTokenSource: { userID in
			makeTokenSource(userID: userID, oauth: setup.oauth, endpoint: endpoint)
		})
	}

	static func completeAuthentication(accessToken: String, refreshToken: String, expiresAt: Date?, idToken: String, makeTokenSource: (_ userID: String) -> StoredOAuthTokenSource) async throws -> GoogleDriveCredential {
		guard let token = OIDIDToken(idTokenString: idToken), !token.subject.isEmpty else {
			throw GoogleDriveCredentialError.missingUserID
		}
		let tokenSource = try await OAuthLogin.store(OAuthToken(accessToken: accessToken, refreshToken: refreshToken, expiresAt: expiresAt, username: token.claims["email"] as? String), userID: token.subject, makeTokenSource: makeTokenSource)
		return GoogleDriveCredential(userID: token.subject, tokenSource: tokenSource)
	}

	/// Returns whether a login is stored for the account, without a request. A stored login can still be rejected by Google.
	public func hasStoredLogin() throws -> Bool {
		return try tokenSource.hasStoredToken()
	}

	/**
	 Returns the account's email that was stored with the login, without a request.

	 - Returns: `nil` if no email was stored yet, e.g., for a login whose ID token held no email, until `getUsername()` stores one.
	 */
	public func cachedUsername() throws -> String? {
		return try tokenSource.storedUsername()
	}

	/**
	 Asks Google for the account's email, and stores it with the login if it changed.

	 - Throws: `GoogleDriveCredentialError.noUsername` if Google returned no email, the error that the provider's operations throw for the request's failure, e.g., `CloudProviderError.unauthorized` or `CancellationError`, and otherwise what the request throws.
	 */
	@concurrent
	public func getUsername() async throws -> String {
		return try await getUsername(client: .foreground(tokenSource: tokenSource))
	}

	func getUsername(client: GoogleDriveClient) async throws -> String {
		let about: GoogleDriveAbout
		do {
			about = try await client.about()
		} catch {
			throw GoogleDriveCloudProvider.convertStandardError(error)
		}
		guard let email = about.user?.emailAddress else {
			throw GoogleDriveCredentialError.noUsername
		}
		await tokenSource.storeAccountInfoIfChanged(OAuthAccountInfo(username: email))
		return email
	}

	/// Deletes the stored token without revoking it, so that the account stays signed in on the user's other devices and in other clients.
	@concurrent
	public func deauthenticate() async throws {
		try await tokenSource.deauthenticate()
	}
}
