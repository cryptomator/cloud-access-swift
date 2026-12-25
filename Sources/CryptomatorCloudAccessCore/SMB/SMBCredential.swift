//
//  SMBCredential.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The access to one share of an SMB server. It holds the password, so persist it in the keychain.
public struct SMBCredential: Codable, Equatable, Sendable {
	/// The server's name or IP address.
	public let host: String
	public let port: UInt16
	/// The name of the share, whose top level is the provider's root path.
	public let share: String
	public let username: String
	public let password: String
	/// The user's domain, or `nil` for an account of the server itself, as on a NAS.
	public let domain: String?
	public let identifier: String

	public init(host: String, port: UInt16 = 445, share: String, username: String, password: String, domain: String? = nil, identifier: String = UUID().uuidString) {
		self.host = host
		self.port = port
		self.share = share
		self.username = username
		self.password = password
		self.domain = domain
		self.identifier = identifier
	}
}

extension SMBCredential {
	var shareAddress: SMBShareAddress {
		return SMBShareAddress(account: SMBAccount(host: host, port: port, username: username, password: password, domain: domain), name: share)
	}
}
