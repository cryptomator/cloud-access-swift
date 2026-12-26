//
//  SFTPError.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

public enum SFTPError: Error, Equatable {
	/// The server refused a request with this status of the SFTP protocol, e.g., 3 for a missing permission.
	case status(UInt32)
	/// The server presented another key than the credential holds. The login is sent only after the key matched. A server can also present another key later, when it renews the keys of a connection.
	case hostKeyMismatch
	/// The server offers only algorithms that are outdated, e.g., ones that rely on SHA-1, or accepts an RSA key only with SHA-1.
	case noCommonAlgorithm
	/// The server asks for more than the password or the private key, e.g., for a one-time code, or for the password after it accepted the key. If the server named the missing method from the start, the accepted first step can look like a rejected login, and `CloudProviderError.unauthorized` is thrown instead.
	case additionalAuthenticationRequired
	/// The private key can't be read, or its passphrase is wrong or missing.
	case privateKeyUnreadable
	/// The base path of the credential doesn't exist or is no folder.
	case basePathNotFound
	/// The user denied the app the access to devices in the local network, or hasn't answered iOS's question yet. Only `SFTPAuthenticator` throws it. `SFTPCloudProvider` throws `CloudProviderError.noInternetConnection` instead.
	case localNetworkAccessDenied
	/// The file kept changing while it was downloaded.
	case fileChangedDuringDownload
	/// The server offers no SFTP, or its answers can't be used. The code is an error code of libssh2.
	case protocolError(code: Int32)
}
