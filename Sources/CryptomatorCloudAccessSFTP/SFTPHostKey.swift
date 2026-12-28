//
//  SFTPHostKey.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptoKit
import Foundation

/// The key by which an SFTP server proves its identity. Let the user compare its `fingerprint` with the one that the server shows before you store it in an `SFTPCredential`.
public struct SFTPHostKey: Codable, Equatable, Sendable {
	/// The public key as the server sent it.
	public let data: Data

	public init(data: Data) {
		self.data = data
	}

	/// The name of the key's type, e.g., `ssh-ed25519`, or an empty string if the data holds none.
	public var algorithm: String {
		// The data starts with the name, after its length in four bytes.
		let length = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
		return String(bytes: data.dropFirst(4).prefix(length), encoding: .utf8) ?? ""
	}

	/// The fingerprint as OpenSSH shows it, e.g., for `ssh-keygen -l`: `SHA256:` and the hash of the key in Base64 without padding.
	public var fingerprint: String {
		let hash = Data(SHA256.hash(data: data)).base64EncodedString()
		return "SHA256:" + hash.prefix { $0 != "=" }
	}
}
