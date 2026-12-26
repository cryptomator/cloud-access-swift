//
//  IntegrationProvider+Factory.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 15.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessSFTP
import Foundation
@testable import CryptomatorCloudAccessCore

/// The credentials that all tests of a provider share, so that each is authorized once per run.
enum SharedCredentials {
	static let box = BoxCredential.integrationTest()
	static let dropbox = Result { try DropboxCredentialMock.generateAuthorizedCredential() }
	static let googleDrive = Result { try GoogleDriveAuthenticatorMock.generateAuthorizedCredential(withRefreshToken: IntegrationTestSecrets.googleDriveRefreshToken, tokenUID: "IntegrationTest") }
	// Microsoft Graph doesn't like to get an access token from the refresh token frequently
	static let microsoftGraph = Result { try MicrosoftGraphCredential.oneDriveIntegrationTest() }
	static let sharePoint = MicrosoftGraphCredential.sharePointIntegrationTest()
	static let pCloud = Result { try PCloudCredential.integrationTest() }
}

extension IntegrationProvider {
	/// The folder that the local file system provider works in, removed at the end of the run.
	static let localFileSystemRootURL = FileManager.default.temporaryDirectory.appending(component: "iOS-IntegrationTests-\(UUID().uuidString)", directoryHint: .isDirectory)

	// swiftlint:disable:next cyclomatic_complexity
	func makeProvider(maxPageSize: Int = .max) async throws -> CloudProvider {
		switch self {
		case .box:
			return try BoxCloudProvider(credential: SharedCredentials.box, maxPageSize: maxPageSize)
		case .dropbox:
			return try DropboxCloudProvider(credential: SharedCredentials.dropbox.get(), maxPageSize: maxPageSize)
		case .googleDrive:
			return try GoogleDriveCloudProvider(credential: SharedCredentials.googleDrive.get(), maxPageSize: maxPageSize)
		case .microsoftGraph:
			return try MicrosoftGraphCloudProvider(credential: SharedCredentials.microsoftGraph.get(), maxPageSize: maxPageSize)
		case .sharePoint:
			return try await MicrosoftGraphCloudProvider(credential: SharedCredentials.sharePoint, driveIdentifier: SharePointTestDrive.shared.identifier(), maxPageSize: maxPageSize)
		case .pCloud:
			return try PCloudCloudProvider(credential: SharedCredentials.pCloud.get(), maxPageSize: maxPageSize)
		case .s3:
			return try S3CloudProvider(credential: IntegrationTestSecrets.s3Credential, maxPageSize: maxPageSize)
		case .webDAV:
			return try WebDAVCloudProvider(credential: IntegrationTestSecrets.webDAVCredential, maxPageSize: maxPageSize)
		case .smb:
			return try SMBCloudProvider(credential: IntegrationTestSecrets.smbCredential, maxPageSize: maxPageSize)
		case .sftp:
			return try SFTPCloudProvider(credential: IntegrationTestSecrets.sftpCredential(), maxPageSize: maxPageSize)
		case .localFileSystem:
			try FileManager.default.createDirectory(at: IntegrationProvider.localFileSystemRootURL, withIntermediateDirectories: true)
			return try LocalFileSystemProvider(rootURL: IntegrationProvider.localFileSystemRootURL, maxPageSize: maxPageSize)
		}
	}

	/// Creates a provider with its own invalid credential, which leaves the shared credential untouched.
	// swiftlint:disable:next cyclomatic_complexity
	func makeUnauthorizedProvider() async throws -> CloudProvider {
		switch self {
		case .box:
			return try BoxCloudProvider(credential: .integrationTestInvalid())
		case .dropbox:
			return DropboxCloudProvider(credential: DropboxCredential(userID: "IntegrationTest-Unauthorized", tokenSource: InvalidOAuthTokenSource()))
		case .googleDrive:
			return try GoogleDriveCloudProvider(credential: GoogleDriveCredential(userID: "IntegrationTest-Unauthorized", tokenSource: InvalidOAuthTokenSource()))
		case .microsoftGraph:
			return try MicrosoftGraphCloudProvider(credential: .oneDriveIntegrationTestInvalid())
		case .sharePoint:
			return try await MicrosoftGraphCloudProvider(credential: .sharePointIntegrationTestInvalid(), driveIdentifier: SharePointTestDrive.shared.identifier())
		case .pCloud:
			return try PCloudCloudProvider(credential: .integrationTestInvalid())
		case .s3:
			let credential = try IntegrationTestSecrets.s3Credential
			let invalidCredential = S3Credential(accessKey: credential.accessKey, secretKey: credential.secretKey + "Foo", url: credential.url, bucket: credential.bucket, region: credential.region, forcePathStyle: credential.forcePathStyle)
			return try S3CloudProvider(credential: invalidCredential)
		case .webDAV:
			let credential = try IntegrationTestSecrets.webDAVCredential
			let invalidCredential = WebDAVCredential(baseURL: credential.baseURL, username: credential.username, password: credential.password + "Foo", allowedCertificate: credential.allowedCertificate)
			return try WebDAVCloudProvider(credential: invalidCredential)
		case .smb:
			return try SMBCloudProvider(credential: IntegrationTestSecrets.smbCredential.withWrongPassword())
		case .sftp:
			return try SFTPCloudProvider(credential: IntegrationTestSecrets.sftpCredential(authentication: .privateKey(SFTPTestKey.unknownToServer, passphrase: nil)))
		case .localFileSystem:
			preconditionFailure("The local file system has no credential")
		}
	}
}
