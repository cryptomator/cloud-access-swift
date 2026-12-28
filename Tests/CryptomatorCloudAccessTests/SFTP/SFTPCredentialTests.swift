//
//  SFTPCredentialTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import CryptomatorCloudAccessSFTP
import Foundation
import Testing

extension UnitTests {
	struct SFTPCredentialTests {
		/// Public keys that `ssh-keygen` made, with the fingerprints that `ssh-keygen -l` shows.
		private static let keys = [
			(algorithm: "ssh-ed25519", key: "AAAAC3NzaC1lZDI1NTE5AAAAIK7tE+a8LnpggqQlZ/ZNtcgDxP8hK5rTEdB/lKocxmVD", fingerprint: "SHA256:8gMlEbnWfHULns0rv5X+H/hgoR30iFjuRY69kslD+Xg"),
			(algorithm: "ssh-rsa", key: "AAAAB3NzaC1yc2EAAAADAQABAAABgQDUBm9ENlU2Hz7PPtuEIXkBa26q7iXyepocILjbddPNrCx8OPyr3+yeuRRyto0D2J7CKc8n+DFVvDHpaTDEr4DuARYYvhPmtWqRuUuvsOk7JXxnsLp2CP1vkTB2H4fXdU83uaHO/HS6NNpwRXU/xn/c1fT2J+cECzVmFTnndIDx67/app6R4DkkB5DX1vOYm6TymsjJ0XFiypQG6CFdoQSYLqG/sMArYB56HYTnnNj/JGZ8+MRxTX10Zxry7zReNRTCB7Pk9hng3UFDmOHRtgHO1MLN5Xnj9WgsqGWJJHEvWW8dXsd2q3X7sZ8qZdQRUc904DrmtTevTlVqyxCYfUWLc9EHgG9HM6/tlS1RzY5ZIjgG8mcYMpIiJb87H8FKS/AZWYB3KIhFoDcoXSP/8j9Fsy7erhoNAflQn05aPqVVRmzIj22WAnaC55pa1zvS/9GjNus75x+NWB4kK0ndygETowtCpx2IA1hbBinEXyno66BPNt4fHzaeKZiSJykg0/U=", fingerprint: "SHA256:+kj2uyz3731vI8HwbRMCmB8MtcQBdqjP2PcepE6S8Bc"),
			(algorithm: "ecdsa-sha2-nistp256", key: "AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBCN1sx3CCDDgG3xmSIfCnwl3tx3ddZuwSjlINMgi6vfKm3mKQyuTFq/pQ1QSNi8A5t7hu5MH4peWVgrOhu15xzY=", fingerprint: "SHA256:MMMRxvnWdFD9Y9W71JMs6KkVfxHk1FcVWPbSGXq8u9I")
		]

		@Test(arguments: keys)
		func fingerprintIsTheOneOfOpenSSH(algorithm: String, key: String, fingerprint: String) throws {
			let hostKey = try SFTPHostKey(data: #require(Data(base64Encoded: key)))
			#expect(hostKey.algorithm == algorithm)
			#expect(hostKey.fingerprint == fingerprint)
		}

		@Test(arguments: [Data(), Data([0, 0]), Data([255, 255, 255, 255, 65]), Data([0, 0, 0, 1, 255])])
		func malformedHostKeyHasNoAlgorithm(data: Data) {
			#expect(["", "A"].contains(SFTPHostKey(data: data).algorithm))
		}

		@Test(arguments: [SFTPAuthentication.password("pass word"), .privateKey("KEY", passphrase: "phrase"), .privateKey("KEY", passphrase: nil)])
		func credentialSurvivesCoding(authentication: SFTPAuthentication) throws {
			let credential = SFTPCredential(host: "example.com", port: 2222, username: "user", authentication: authentication, basePath: CloudPath("/srv/files"), hostKey: SFTPHostKey(data: Data([1, 2, 3])))
			let isEqual = try JSONDecoder().decode(SFTPCredential.self, from: JSONEncoder().encode(credential)) == credential
			#expect(isEqual)
		}

		/// The app keeps the credential in the keychain, so a later version has to read what an earlier one wrote.
		@Test(arguments: [
			(#"{"password":{"_0":"pass word"}}"#, SFTPAuthentication.password("pass word")),
			(#"{"privateKey":{"_0":"KEY","passphrase":"phrase"}}"#, .privateKey("KEY", passphrase: "phrase")),
			(#"{"privateKey":{"_0":"KEY"}}"#, .privateKey("KEY", passphrase: nil))
		])
		func storedCredentialStaysReadable(json: String, authentication: SFTPAuthentication) throws {
			let data = Data(#"{"host":"example.com","port":2222,"username":"user","authentication":\#(json),"basePath":{"path":"/srv/files"},"hostKey":{"data":"AQID"},"identifier":"ID"}"#.utf8)
			let expected = SFTPCredential(host: "example.com", port: 2222, username: "user", authentication: authentication, basePath: CloudPath("/srv/files"), hostKey: SFTPHostKey(data: Data([1, 2, 3])), identifier: "ID")
			let isEqual = try JSONDecoder().decode(SFTPCredential.self, from: data) == expected
			#expect(isEqual)
		}
	}
}
