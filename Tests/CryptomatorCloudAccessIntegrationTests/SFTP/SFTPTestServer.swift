//
//  SFTPTestServer.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptoKit
import Foundation

/// The servers that `Scripts/start-sftp-test-server.sh` starts, named by the secret that holds their port.
enum SFTPTestServer: String, CaseIterable, Sendable {
	case standard = "SFTP_PORT"
	/// Offers only an RSA key, AES-CTR and HMAC-SHA2-256, like QNAP documents it, and renews the keys after each MiB.
	case restricted = "SFTP_PORT_RESTRICTED"
	/// Can't replace a file in one step.
	case withoutReplace = "SFTP_PORT_WITHOUT_REPLACE"
	/// Offers only a key exchange with SHA-1.
	case outdated = "SFTP_PORT_OUTDATED"
	/// Wants a password after the key.
	case secondFactor = "SFTP_PORT_SECOND_FACTOR"
	/// Allows one channel per connection.
	case singleSession = "SFTP_PORT_SINGLE_SESSION"
	case password = "SFTP_PASSWORD_PORT"
	/// Asks for the password through a prompt.
	case prompt = "SFTP_PROMPT_PORT"
	/// Asks for a one-time code after the password.
	case oneTimeCode = "SFTP_ONE_TIME_CODE_PORT"
}

/// The encrypted client keys that the servers accept, named by their secret.
enum SFTPTestKey: String, CaseIterable, Sendable {
	case ed25519 = "SFTP_KEY_ED25519"
	case rsa = "SFTP_KEY_RSA"
	case ecdsa = "SFTP_KEY_ECDSA"

	/// A valid key that no server accepts, in PKCS #8.
	static let unknownToServer: String = {
		let header = Data([0x30, 0x2E, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20])
		let key = header + Curve25519.Signing.PrivateKey().rawRepresentation
		return "-----BEGIN PRIVATE KEY-----\n\(key.base64EncodedString())\n-----END PRIVATE KEY-----\n"
	}()
}
