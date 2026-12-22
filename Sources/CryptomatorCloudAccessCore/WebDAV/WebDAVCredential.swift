//
//  WebDAVCredential.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 29.06.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The access to a WebDAV server. It holds the password, so persist it in the keychain.
public struct WebDAVCredential: Codable, Sendable {
	/// The URL of the WebDAV folder that the provider's root path names. Pass it without a query or fragment, because the provider's requests drop both. If only the query or fragment ends in a slash, e.g., `https://example.com/dav/user?x=/`, the root is the parent folder (`/dav/`).
	public let baseURL: URL
	public let username: String
	public let password: String
	/// The DER data of the server's own (leaf) certificate to trust even if the system doesn't, e.g., a self-signed one, as `TLSCertificateValidator` returns it in `TLSCertificate.data`.
	public let allowedCertificate: Data?
	public let identifier: String

	public init(baseURL: URL, username: String, password: String, allowedCertificate: Data?, identifier: String = UUID().uuidString) {
		self.baseURL = baseURL
		self.username = username
		self.password = password
		self.allowedCertificate = allowedCertificate
		self.identifier = identifier
	}
}
