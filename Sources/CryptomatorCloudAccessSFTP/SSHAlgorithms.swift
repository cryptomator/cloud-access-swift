//
//  SSHAlgorithms.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The algorithms that a connection offers. libssh2 is built without those that rely on SHA-1.
enum SSHAlgorithms {
	/// AES-CTR comes before AES-GCM, because the lookup tables of OpenSSL's portable GHASH can leak the key through timing. AES-CBC is left out, because the way SSH uses it has known weaknesses.
	static let ciphers = "chacha20-poly1305@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr,aes256-gcm@openssh.com,aes128-gcm@openssh.com"

	private static let hostKeyMethods = ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "rsa-sha2-512", "rsa-sha2-256"]

	/// The methods for the known key's type come first, so that a server that has got a key of another type isn't taken for one with a changed key.
	static func hostKeyMethods(preferring hostKey: SFTPHostKey?) -> String {
		let algorithm = hostKey?.algorithm
		let isPreferred: (String) -> Bool = { $0 == algorithm || algorithm == "ssh-rsa" && $0.hasPrefix("rsa-") }
		return (hostKeyMethods.filter(isPreferred) + hostKeyMethods.filter { !isPreferred($0) }).joined(separator: ",")
	}
}
