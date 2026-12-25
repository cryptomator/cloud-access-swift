//
//  SFTPCredential.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import Foundation

public enum SFTPAuthentication: Codable, Equatable, Sendable {
	/// The password, which also answers a server that asks for it through a prompt. The library answers no other question, so a login that needs a one-time code fails.
	case password(String)
	/// The content of the private key's file in OpenSSH's or a PEM format, and its passphrase, or `nil` if the key isn't encrypted. An RSA key works only with a server that tells which signatures it accepts, so recommend an Ed25519 key or a password for any other.
	case privateKey(String, passphrase: String?)
}

/// The access to an SFTP server. It holds the password or the private key, so persist it in the keychain.
public struct SFTPCredential: Codable, Equatable, Sendable {
	public let host: String
	public let port: UInt16
	public let username: String
	public let authentication: SFTPAuthentication
	/// The folder on the server that the provider's root path names, or `nil` for the home folder of the login. Every cloud path is relative to it, so don't change it for an account that is in use.
	public let basePath: CloudPath?
	/// The key that the server must present, as `SFTPAuthenticator.fetchHostKey(host:port:)` returns it and the user confirmed it.
	public let hostKey: SFTPHostKey
	public let identifier: String

	public init(host: String, port: UInt16 = 22, username: String, authentication: SFTPAuthentication, basePath: CloudPath? = nil, hostKey: SFTPHostKey, identifier: String = UUID().uuidString) {
		self.host = host
		self.port = port
		self.username = username
		self.authentication = authentication
		self.basePath = basePath
		self.hostKey = hostKey
		self.identifier = identifier
	}
}
