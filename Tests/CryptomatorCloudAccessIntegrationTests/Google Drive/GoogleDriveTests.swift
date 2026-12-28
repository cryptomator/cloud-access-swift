//
//  GoogleDriveTests.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Philipp Schmid on 25.05.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension IntegrationTests.ProviderSpecific {
	@Suite(.enabled(if: IntegrationBackend.isSelected(.googleDrive)))
	struct GoogleDriveTests {
		private static let backend = IntegrationBackend(.googleDrive, .plain)

		/// The stored access token has expired, so the first access token comes from a refresh with the refresh token.
		@Test
		func firstAccessTokenIsRefreshed() async throws {
			try await withIntegrationRetries(on: .googleDrive) {
				let credential = try GoogleDriveAuthenticatorMock.generateAuthorizedCredential(withRefreshToken: IntegrationTestSecrets.googleDriveRefreshToken, tokenUID: "GDriveCredentialTest-\(UUID().uuidString)")
				let accessToken = try await credential.tokenSource.accessToken()
				#expect(!accessToken.isEmpty)
			}
		}

		@Test
		func versionSavedDuringUploadIsKept() async throws {
			try await withIntegrationFixture(GoogleDriveTests.backend) { context in
				try await expectSingleRequestUploadToLoseRace(in: context)
			}
		}

		/// Google Drive accepts the file, so only the check after the transfer notices the trash. A replaced file belongs to the trashed folder and stays there.
		@Test(arguments: [false, true])
		func folderTrashedDuringUploadIsNoticed(replacesFile: Bool) async throws {
			try await withIntegrationFixture(GoogleDriveTests.backend) { context in
				let folder = try await context.makeSandbox()
				let cloudPath = folder.appendingPathComponent("file.bin")
				if replacesFile {
					try await context.uploadPrerequisite("old", to: cloudPath)
				}
				let localURL = try makeLocalFile(in: context.tmpDirURL, content: "new content")
				let trashedFolder = try await TrashableItem(at: folder)
				let trashing = try await CompetingChange(in: context) { _ in try await trashedFolder.moveToTrash() }

				try await expectCloudProviderError(.parentFolderDoesNotExist) {
					try await trashing.result(ofInterrupted: {
						try await context.provider.uploadFile(from: localURL, to: cloudPath, mode: replacesFile ? .replace : .createOnly, progress: nil) { _ in
							await trashing.run()
						}
					})
				}
				let names = try await trashedFolder.names()
				try await trashedFolder.erase()

				#expect(names == (replacesFile ? ["file.bin"] : []))
			}
		}

		/// The provider of the other device holds the folder's ID, because it looked the folder up before. No other test uses it, so none can drop that ID while the folder is in the trash. A folder that is created in a trashed one never reports the trash itself.
		@Test
		func folderCreationInTrashedFolderIsNoticed() async throws {
			try await withIntegrationFixture(GoogleDriveTests.backend) { context in
				let folder = try await context.makeSandbox()
				let provider = try await context.makeProviderOfOtherDevice()
				_ = try await provider.fetchItemMetadata(at: folder)
				let trashedFolder = try await TrashableItem(at: folder)
				try await trashedFolder.moveToTrash()
				try await Task.sleep(for: GoogleDriveTests.timeInTrash)

				try await expectCloudProviderError(.parentFolderDoesNotExist) { try await provider.createFolder(at: folder.appendingPathComponent("new")) }
				let names = try await trashedFolder.names()
				try await trashedFolder.erase()

				#expect(names == [])
			}
		}

		/// The vault creates a `.c9s` folder for the long name, and the uploads into it couldn't notice that it lies in the trash. The provider is that of another device, so that no other test can drop the folder's ID from its cache while the folder is in the trash.
		@Test
		func uploadWithLongNameIntoTrashedFolderIsNoticed() async throws {
			try await withIntegrationFixture(IntegrationBackend(.googleDrive, .vf8)) { context in
				let (provider, recorder) = try await context.makeRecordingProviderOfOtherDevice()
				let folder = try await context.makeSandbox()
				let localURL = try makeLocalFile(in: context.tmpDirURL, content: "content")
				_ = try await provider.uploadFile(from: localURL, to: folder.appendingPathComponent("file.txt"), mode: .createOnly)
				let directory = try #require(recorder.paths(of: .uploadFile).last).deletingLastPathComponent()
				let trashedDirectory = try await TrashableItem(at: directory)
				try await trashedDirectory.moveToTrash()
				try await Task.sleep(for: GoogleDriveTests.timeInTrash)

				try await expectCloudProviderError(.parentFolderDoesNotExist) { try await provider.uploadFile(from: localURL, to: folder.appendingPathComponent(String(repeating: "f", count: 200)), mode: .createOnly) }
				let names = try await trashedDirectory.names()
				try await trashedDirectory.erase()

				#expect(!names.isEmpty)
				#expect(!names.contains { $0.hasSuffix(".c9s") })
			}
		}

		/// Google Drive accepts a move into a trashed folder, so only the check before the move keeps the file. The provider is that of another device, so that no other test can drop the folder's ID from its cache while the folder is in the trash.
		@Test
		func moveIntoTrashedFolderIsRefused() async throws {
			try await withIntegrationFixture(GoogleDriveTests.backend) { context in
				let sandbox = try await context.makeSandbox()
				let source = sandbox.appendingPathComponent("file.txt")
				let folder = sandbox.appendingPathComponent("folder")
				let provider = try await context.makeProviderOfOtherDevice()
				try await context.uploadPrerequisite("content", to: source)
				try await provider.createFolder(at: folder)
				let trashedFolder = try await TrashableItem(at: folder)
				try await trashedFolder.moveToTrash()
				try await Task.sleep(for: GoogleDriveTests.timeInTrash)

				try await expectCloudProviderError(.parentFolderDoesNotExist) { try await provider.moveFile(from: source, to: folder.appendingPathComponent("moved.txt")) }
				let names = try await trashedFolder.names()
				let sourceExists = try await provider.checkForItemExistence(at: source)
				try await trashedFolder.erase()

				#expect(names == [])
				#expect(sourceExists)
			}
		}

		/// The vault still remembers the directory of the target folder, which another device put in the trash.
		@Test
		func vaultMoveIntoTrashedDirectoryIsRefused() async throws {
			try await withIntegrationFixture(IntegrationBackend(.googleDrive, .vf8)) { context in
				let (provider, recorder) = try await context.makeRecordingProviderOfOtherDevice()
				let sandbox = try await context.makeSandbox()
				let source = sandbox.appendingPathComponent("file.txt")
				let folder = sandbox.appendingPathComponent("folder")
				let localURL = try makeLocalFile(in: context.tmpDirURL, content: "content")
				try await provider.createFolder(at: folder)
				_ = try await provider.uploadFile(from: localURL, to: folder.appendingPathComponent("other.txt"), mode: .createOnly)
				let directory = try #require(recorder.paths(of: .uploadFile).last).deletingLastPathComponent()
				_ = try await provider.uploadFile(from: localURL, to: source, mode: .createOnly)
				let trashedDirectory = try await TrashableItem(at: directory)
				let namesBefore = try await trashedDirectory.names()
				try await trashedDirectory.moveToTrash()
				try await Task.sleep(for: GoogleDriveTests.timeInTrash)

				try await expectCloudProviderError(.parentFolderDoesNotExist) { try await provider.moveFile(from: source, to: folder.appendingPathComponent("moved.txt")) }
				let names = try await trashedDirectory.names()
				let sourceExists = try await provider.checkForItemExistence(at: source)
				try await trashedDirectory.erase()

				#expect(!namesBefore.isEmpty)
				#expect(Set(names) == Set(namesBefore))
				#expect(sourceExists)
			}
		}

		/// Google Drive still returns a file in the trash by its ID, which this provider remembers. No other test uses the provider, so none can drop that ID.
		@Test
		func downloadNoticesFileReplacedThroughTrash() async throws {
			try await withIntegrationFixture(GoogleDriveTests.backend) { context in
				let file = try await context.makeSandbox().appendingPathComponent("file.txt")
				let provider = try await context.makeProviderOfOtherDevice()
				let downloadURL = context.tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
				try await context.uploadPrerequisite("old", to: file)
				_ = try await provider.fetchItemMetadata(at: file)
				let trashedFile = try await TrashableItem(at: file)
				try await trashedFile.moveToTrash()
				try await context.uploadPrerequisite("newer", to: file)

				_ = try await provider.downloadFile(from: file, to: downloadURL)
				try await trashedFile.erase()

				#expect(try String(contentsOf: downloadURL, encoding: .utf8) == "newer")
			}
		}

		/// How long a folder has been in the trash before a test uses it, so that Google Drive's own delay can't be what lets a new or moved item miss it.
		private static let timeInTrash: Duration = .seconds(5)
	}
}

/// An item that a test moves to the trash, like a person does in Google Drive. The library has no operation for it, and its lookups by path leave a trashed item out, so this addresses the item by its ID.
private struct TrashableItem: Sendable {
	private let id: String
	private let tokenSource: any BearerTokenSource
	private let client: GoogleDriveClient

	init(at cloudPath: CloudPath) async throws {
		self.tokenSource = try SharedCredentials.googleDrive.get().tokenSource
		self.client = GoogleDriveClient.foreground(tokenSource: tokenSource)
		var id = "root"
		for name in cloudPath.pathComponents.dropFirst() {
			let files = try await TrashableItem.files(matching: GoogleDriveClient.query(inFolder: id, named: name), client: client)
			id = try #require(files.first { $0.name == name }?.id, "Google Drive doesn't list \(name)")
		}
		self.id = id
	}

	func moveToTrash() async throws {
		let url = try HTTPClientSupport.url(host: "www.googleapis.com", percentEncodedPath: "/drive/v3/files/\(HTTPClientSupport.pathComponent(id))", parameters: [("supportsAllDrives", "true")])
		var request = HTTPClientSupport.request("PATCH", url)
		try await request.setValue("Bearer \(tokenSource.accessToken())", forHTTPHeaderField: "Authorization")
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		request.httpBody = Data(#"{"trashed":true}"#.utf8)
		let (_, response) = try await URLSession.shared.data(for: request)
		try #require((response as? HTTPURLResponse)?.statusCode == 200, "Google Drive didn't move the item to the trash")
	}

	/// The names of the items in this item, which must be a folder, those in the trash included.
	func names() async throws -> [String] {
		return try await TrashableItem.files(matching: GoogleDriveClient.query(inFolderIncludingTrash: id), client: client).compactMap(\.name)
	}

	/// The files of all pages, because Google Drive can return a page that isn't full before the last one.
	private static func files(matching query: String, client: GoogleDriveClient) async throws -> [GoogleDriveFile] {
		var files = [GoogleDriveFile]()
		var pageToken: String?
		repeat {
			let list = try await client.files(query: query, pageSize: nil, pageToken: pageToken, fields: "nextPageToken,files(id,name)")
			files += list.files ?? []
			pageToken = list.nextPageToken
		} while pageToken != nil
		return files
	}

	func erase() async throws {
		try await client.delete(id: id)
	}
}
