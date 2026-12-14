//
//  MicrosoftGraphCredential.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 16.04.21.
//  Copyright © 2021 Skymatic GmbH. All rights reserved.
//

import Foundation
@preconcurrency import MSAL

public enum MicrosoftGraphCredentialError: Error {
	case noUsername
}

/// The login of a Microsoft account, which the MSAL application of its `MicrosoftGraphSetup` keeps. Persist the identifier and the type to re-create the credential later.
///
/// `@unchecked Sendable`: all stored properties are immutable. `clientApplication` is only called by `getUsername()` and `deauthenticate()`, which are isolated to the main actor because MSAL doesn't document that it may be called from any thread.
public final class MicrosoftGraphCredential: @unchecked Sendable {
	public let identifier: String
	public let scopes: [String]
	let tokenSource: any BearerTokenSource
	private let clientApplication: MSALPublicClientApplication

	public convenience init(identifier: String, type: MicrosoftGraphType, setup: MicrosoftGraphSetup) {
		let tokenSource = MicrosoftGraphAuthenticationProvider(identifier: identifier, clientApplication: setup.clientApplication, scopes: type.scopes)
		self.init(identifier: identifier, scopes: type.scopes, tokenSource: tokenSource, clientApplication: setup.clientApplication)
	}

	init(identifier: String, scopes: [String], tokenSource: any BearerTokenSource, clientApplication: MSALPublicClientApplication) {
		self.identifier = identifier
		self.scopes = scopes
		self.tokenSource = tokenSource
		self.clientApplication = clientApplication
	}

	/**
	 Returns the account's username from the MSAL application's cache, without a request.

	 - Throws: `MicrosoftGraphCredentialError.noUsername` if the account has no username, and otherwise what MSAL's account lookup throws.
	 */
	@MainActor
	public func getUsername() throws -> String {
		let account = try clientApplication.account(forIdentifier: identifier)
		guard let username = account.username else {
			throw MicrosoftGraphCredentialError.noUsername
		}
		return username
	}

	/// Removes the account from the MSAL application's cache, without revoking its tokens.
	@MainActor
	public func deauthenticate() throws {
		let account = try clientApplication.account(forIdentifier: identifier)
		try clientApplication.remove(account)
	}
}
