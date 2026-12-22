//
//  OAuthTokenSourceStub.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 21.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import os
@testable import CryptomatorCloudAccessCore

/// Hands out `TOKEN` until a refresh rejects it, and `REFRESHED` afterwards. Keeps the account info in memory.
final class OAuthTokenSourceStub: OAuthTokenSource {
	private struct State {
		var token = "TOKEN"
		var rejectedTokens = [String]()
		var accountInfo: OAuthAccountInfo?
		var failsAccountInfoUpdates = false
		var accessTokenError: (any Error)?
		var deauthenticationCount = 0
	}

	private let state = OSAllocatedUnfairLock(initialState: State())
	private let onAccessToken: @Sendable () async -> Void
	private let onRefresh: @Sendable () async -> Void

	init(accountInfo: OAuthAccountInfo? = nil, onAccessToken: @escaping @Sendable () async -> Void = {}, onRefresh: @escaping @Sendable () async -> Void = {}) {
		self.onAccessToken = onAccessToken
		self.onRefresh = onRefresh
		state.withLock { $0.accountInfo = accountInfo }
	}

	var rejectedTokens: [String] {
		return state.withLock { $0.rejectedTokens }
	}

	var deauthenticationCount: Int {
		return state.withLock { $0.deauthenticationCount }
	}

	var failsAccountInfoUpdates: Bool {
		get { state.withLock { $0.failsAccountInfoUpdates } }
		set { state.withLock { $0.failsAccountInfoUpdates = newValue } }
	}

	/// The error that `accessToken()` throws instead of handing out a token, e.g., a failed read of the token's storage.
	var accessTokenError: (any Error)? {
		get { state.withLock { $0.accessTokenError } }
		set { state.withLock { $0.accessTokenError = newValue } }
	}

	func accessToken() async throws -> String {
		await onAccessToken()
		return try state.withLock { state in
			if let error = state.accessTokenError {
				throw error
			}
			return state.token
		}
	}

	func refresh(rejecting accessToken: String) async throws -> String {
		state.withLock { $0.rejectedTokens.append(accessToken) }
		await onRefresh()
		return state.withLock { state in
			state.token = "REFRESHED"
			return state.token
		}
	}

	func storedAccountInfo() throws -> OAuthAccountInfo? {
		return state.withLock { $0.accountInfo }
	}

	func hasStoredToken() throws -> Bool {
		return true
	}

	func updateAccountInfo(_ accountInfo: OAuthAccountInfo) async throws {
		try state.withLock { state in
			guard !state.failsAccountInfoUpdates else {
				throw CocoaError(.fileWriteUnknown)
			}
			state.accountInfo = accountInfo
		}
	}

	func deauthenticate() async throws {
		state.withLock { $0.deauthenticationCount += 1 }
	}
}
