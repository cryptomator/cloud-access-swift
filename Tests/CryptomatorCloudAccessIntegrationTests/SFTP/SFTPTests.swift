//
//  SFTPTests.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore
@testable import CryptomatorCloudAccessSFTP

extension IntegrationTests.ProviderSpecific {
	@Suite(.enabled(if: IntegrationBackend.isSelected(.sftp)))
	struct SFTPTests {
		private static let backend = IntegrationBackend(.sftp, .plain)
		private static let variants = [SFTPTestServer.restricted, .withoutReplace, .singleSession]

		// MARK: - Login

		@Test(arguments: SFTPTestKey.allCases)
		func signInWithKey(key: SFTPTestKey) async throws {
			try await withIntegrationRetries(on: .sftp) {
				try await SFTPAuthenticator.verifyCredential(IntegrationTestSecrets.sftpCredential(authentication: IntegrationTestSecrets.sftpAuthentication(with: key)))
			}
		}

		@Test(arguments: [SFTPTestServer.password, .prompt])
		func signInWithPassword(server: SFTPTestServer) async throws {
			try await withIntegrationRetries(on: .sftp) {
				try await SFTPAuthenticator.verifyCredential(.integrationTest(forPasswordServer: server))
			}
		}

		@Test(arguments: [SFTPTestServer.password, .prompt])
		func wrongPassword(server: SFTPTestServer) async throws {
			try await withIntegrationRetries(on: .sftp) {
				let credential = try await SFTPCredential.integrationTest(forPasswordServer: server, password: "wrong")
				try await expectCloudProviderError(.unauthorized) { try await SFTPAuthenticator.verifyCredential(credential) }
			}
		}

		@Test
		func oneTimeCodeIsRefused() async throws {
			try await withIntegrationRetries(on: .sftp) {
				let credential = try await SFTPCredential.integrationTest(forPasswordServer: .oneTimeCode)
				try await expectSFTPError(.additionalAuthenticationRequired) { try await SFTPAuthenticator.verifyCredential(credential) }
			}
		}

		/// The server accepts the key and then asks for a password.
		@Test
		func secondFactorIsNoRejection() async throws {
			try await withIntegrationRetries(on: .sftp) {
				let credential = try await SFTPCredential.integrationTest(for: .secondFactor)
				let unknownCredential = SFTPCredential(host: credential.host, port: credential.port, username: credential.username, authentication: .privateKey(SFTPTestKey.unknownToServer, passphrase: nil), hostKey: credential.hostKey)
				try await expectSFTPError(.additionalAuthenticationRequired) { try await SFTPAuthenticator.verifyCredential(credential) }
				try await expectCloudProviderError(.unauthorized) { try await SFTPAuthenticator.verifyCredential(unknownCredential) }
			}
		}

		@Test
		func unknownKey() async throws {
			try await withIntegrationRetries(on: .sftp) {
				let credential = try IntegrationTestSecrets.sftpCredential(authentication: .privateKey(SFTPTestKey.unknownToServer, passphrase: nil))
				try await expectCloudProviderError(.unauthorized) { try await SFTPAuthenticator.verifyCredential(credential) }
			}
		}

		@Test(arguments: SFTPTestKey.allCases, ["wrong", nil])
		func wrongPassphrase(key: SFTPTestKey, passphrase: String?) async throws {
			try await withIntegrationRetries(on: .sftp) {
				guard case let .privateKey(privateKey, _) = try IntegrationTestSecrets.sftpAuthentication(with: key) else {
					return
				}
				let credential = try IntegrationTestSecrets.sftpCredential(authentication: .privateKey(privateKey, passphrase: passphrase))
				try await expectSFTPError(.privateKeyUnreadable) { try await SFTPAuthenticator.verifyCredential(credential) }
			}
		}

		@Test
		func changedHostKey() async throws {
			try await withIntegrationRetries(on: .sftp) {
				let credential = try IntegrationTestSecrets.sftpCredential()
				var data = credential.hostKey.data
				data[data.endIndex - 1] ^= 1
				let changedCredential = credential.with(hostKey: SFTPHostKey(data: data))
				let provider = try SFTPCloudProvider(credential: changedCredential)
				try await expectSFTPError(.hostKeyMismatch) { try await SFTPAuthenticator.verifyCredential(changedCredential) }
				try await expectSFTPError(.hostKeyMismatch) { try await provider.fetchItemMetadata(at: .root) }
			}
		}

		/// The server also has an Ed25519 and an ECDSA key, which it would present first.
		@Test
		func hostKeyOfAnotherTypeIsStillAccepted() async throws {
			try await withIntegrationRetries(on: .sftp) {
				let credential = try IntegrationTestSecrets.sftpCredential()
				let port = try IntegrationTestSecrets.port(of: .restricted)
				let rsaKey = try await SFTPAuthenticator.fetchHostKey(host: credential.host, port: port)
				try await SFTPAuthenticator.verifyCredential(credential.with(hostKey: rsaKey))
				#expect(rsaKey.algorithm == "ssh-rsa")
				#expect(credential.hostKey.algorithm == "ssh-ed25519")
			}
		}

		@Test
		func outdatedServerIsRefused() async throws {
			try await withIntegrationRetries(on: .sftp) {
				let credential = try IntegrationTestSecrets.sftpCredential().with(port: IntegrationTestSecrets.port(of: .outdated))
				try await expectSFTPError(.noCommonAlgorithm) { try await SFTPAuthenticator.fetchHostKey(host: credential.host, port: credential.port) }
				try await expectSFTPError(.noCommonAlgorithm) { try await SFTPAuthenticator.verifyCredential(credential) }
			}
		}

		@Test
		func unusableBasePath() async throws {
			try await withIntegrationFixture(SFTPTests.backend) { context in
				let credential = try IntegrationTestSecrets.sftpCredential()
				let sandbox = try await context.makeSandbox()
				try await context.uploadPrerequisite("content", to: sandbox.appendingPathComponent("file"))
				let basePath = try #require(credential.basePath?.path)
				for name in ["file", "missing", "file/below"] {
					let unusableCredential = credential.with(basePath: CloudPath("\(basePath)\(sandbox.path)/\(name)"))
					try await expectSFTPError(.basePathNotFound) { try await SFTPAuthenticator.verifyCredential(unusableCredential) }
				}
			}
		}

		@Test
		func unreachableServer() async throws {
			let credential = try IntegrationTestSecrets.sftpCredential().with(port: 1)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await SFTPAuthenticator.verifyCredential(credential) }
		}

		// MARK: - Transfers

		@Test(arguments: variants)
		func roundTripOnVariant(server: SFTPTestServer) async throws {
			try await withIntegrationFixture(SFTPTests.backend) { context in
				let provider = try await SFTPCloudProvider(credential: .integrationTest(for: server))
				let sandbox = try await context.makeSandbox()
				try await expectUploadRoundTrips(ofLength: 3 * 1024 * 1024 + 1, initialLength: 10, to: sandbox.appendingPathComponent("file.bin"), through: provider, in: context)
				try await expectUploadRoundTrips(ofLength: 0, to: sandbox.appendingPathComponent("empty.bin"), through: provider, in: context)
				let names = try await SFTPRawClient(credential: IntegrationTestSecrets.sftpCredential()).names(inFolderAt: sandbox)
				#expect(names == ["empty.bin", "file.bin"])
			}
		}

		@Test(arguments: variants)
		func parallelTransfersOnVariant(server: SFTPTestServer) async throws {
			try await withIntegrationFixture(SFTPTests.backend) { context in
				let provider = try await SFTPCloudProvider(credential: .integrationTest(for: server))
				let sandbox = try await context.makeSandbox()
				try await withThrowingTaskGroup(of: Void.self) { group in
					for index in 0 ..< 6 {
						group.addTask {
							try await expectUploadRoundTrips(ofLength: 1024 * 1024 + index, to: sandbox.appendingPathComponent("\(index).bin"), through: provider, in: context)
						}
						group.addTask {
							_ = try await provider.fetchItemListExhaustively(forFolderAt: sandbox)
						}
					}
					try await group.waitForAll()
				}
			}
		}

		/// With the one-step rename, a reader never misses the file and never gets a part of one.
		@Test
		func replacementIsAtomicForAnotherClient() async throws {
			try await withIntegrationFixture(SFTPTests.backend) { context in
				let cloudPath = try await context.makeSandbox().appendingPathComponent("file.bin")
				let versions = (0 ..< 20).map { patternedData(length: 100_000 + $0, seed: UInt32($0)) }
				let reader = try SFTPCloudProvider(credential: IntegrationTestSecrets.sftpCredential())
				_ = try await context.provider.uploadFile(from: makeLocalFile(in: context.tmpDirURL, data: versions[0]), to: cloudPath, mode: .createOnly)
				// Signs in before the first replacement.
				_ = try await reader.fetchItemMetadata(at: cloudPath)
				let reading = Task {
					var contents = [Data]()
					while !Task.isCancelled {
						let downloadURL = context.tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
						_ = try await withoutCancellation { try await reader.downloadFile(from: cloudPath, to: downloadURL) }
						try contents.append(Data(contentsOf: downloadURL))
					}
					return contents
				}
				do {
					for version in versions.dropFirst() {
						_ = try await context.provider.uploadFile(from: makeLocalFile(in: context.tmpDirURL, data: version), to: cloudPath, mode: .replace)
					}
				} catch {
					reading.cancel()
					_ = try? await reading.value
					throw error
				}
				reading.cancel()
				let contents = try await reading.value
				#expect(contents.allSatisfy { versions.contains($0) })
				#expect(Set(contents).count > 1, "The reader must have met several versions")
			}
		}

		@Test
		func cutConnectionDuringUpload() async throws {
			try await withIntegrationFixture(SFTPTests.backend) { context in
				let sandbox = try await context.makeSandbox()
				let cloudPath = sandbox.appendingPathComponent("file.bin")
				try await context.uploadPrerequisite("old content", to: cloudPath)
				let credential = try IntegrationTestSecrets.sftpCredential()
				let hasCut = AtomicFlag()
				let client = SFTPClient(credential: credential) {
					// Only the first connection is cut.
					try SSHConnection(transport: hasCut.set() ? TCPConnection() : SFTPCuttingTransport(cutAfter: 1024 * 1024))
				}
				let provider = try SFTPCloudProvider(client: client)
				let localURL = try makeLocalFile(in: context.tmpDirURL, data: patternedData(length: 3 * 1024 * 1024, seed: 1))
				let downloadURL = context.tmpDirURL.appending(component: "download", directoryHint: .notDirectory)

				await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.uploadFile(from: localURL, to: cloudPath, mode: .replace) }
				_ = try await provider.downloadFile(from: cloudPath, to: downloadURL)
				let names = try await SFTPRawClient(credential: credential).names(inFolderAt: sandbox)

				#expect(try Data(contentsOf: downloadURL) == Data("old content".utf8))
				#expect(names == ["file.bin"])
			}
		}

		/// The provider moves the old version aside and compares it again before the new one takes its place.
		@Test
		func versionIsReplacedOnServerWithoutReplace() async throws {
			try await withIntegrationFixture(SFTPTests.backend) { context in
				let provider = try await SFTPCloudProvider(credential: .integrationTest(for: .withoutReplace))
				let sandbox = try await context.makeSandbox()
				let cloudPath = sandbox.appendingPathComponent("file.bin")
				let version = try await context.uploadVersion("old", to: cloudPath)
				let localURL = try makeLocalFile(in: context.tmpDirURL, content: "new content")
				let downloadURL = context.tmpDirURL.appending(component: "download", directoryHint: .notDirectory)
				_ = try await provider.uploadFile(from: localURL, to: cloudPath, mode: .replaceVersion(version))
				_ = try await provider.downloadFile(from: cloudPath, to: downloadURL)
				let names = try await SFTPRawClient(credential: IntegrationTestSecrets.sftpCredential()).names(inFolderAt: sandbox)

				#expect(try Data(contentsOf: downloadURL) == Data("new content".utf8))
				#expect(names == ["file.bin"])
			}
		}

		@Test(arguments: [SFTPTestServer.standard, .withoutReplace])
		func versionSavedDuringUploadIsKept(server: SFTPTestServer) async throws {
			try await withIntegrationFixture(SFTPTests.backend) { context in
				let provider = try await SFTPCloudProvider(credential: .integrationTest(for: server))
				let client = try SFTPRawClient(credential: IntegrationTestSecrets.sftpCredential())
				try await expectUploadThroughTemporaryFileToLoseRace(through: provider, in: context) { try await client.names(inFolderAt: $0) }
			}
		}

		// MARK: - Links

		@Test
		func linksAreFollowedWhenBrowsing() async throws {
			try await withIntegrationFixture(SFTPTests.backend) { context in
				let sandbox = try await SFTPTests.makeLinks(in: context)
				let items = try await context.provider.fetchItemListExhaustively(forFolderAt: sandbox).items
				let types = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.itemType) })
				let aliases = Set(items.filter(\.isAlias).map(\.name))
				let folderMetadata = try await context.provider.fetchItemMetadata(at: sandbox.appendingPathComponent("folder-link"))
				let deadMetadata = try await context.provider.fetchItemMetadata(at: sandbox.appendingPathComponent("dead-link"))
				let folderItems = try await context.provider.fetchItemListExhaustively(forFolderAt: sandbox.appendingPathComponent("folder-link")).items
				let downloadURL = context.tmpDirURL.appending(component: "download", directoryHint: .notDirectory)
				_ = try await context.provider.downloadFile(from: sandbox.appendingPathComponent("file-link"), to: downloadURL)
				for name in ["folder-link", "dead-link"] {
					let otherURL = context.tmpDirURL.appending(component: name, directoryHint: .notDirectory)
					try await expectCloudProviderError(.itemTypeMismatch) { try await context.provider.downloadFile(from: sandbox.appendingPathComponent(name), to: otherURL) }
				}
				for name in ["file-link", "dead-link"] {
					try await expectCloudProviderError(.itemTypeMismatch) { try await context.provider.fetchItemList(forFolderAt: sandbox.appendingPathComponent(name), withPageToken: nil) }
				}

				#expect(types == ["file": .file, "folder": .folder, "file-link": .file, "folder-link": .folder, "dead-link": .symlink])
				#expect(aliases == ["file-link", "folder-link", "dead-link"])
				#expect(folderMetadata.itemType == .folder)
				#expect(deadMetadata.itemType == .symlink)
				#expect(folderItems.map(\.name) == ["inside"])
				#expect(try Data(contentsOf: downloadURL) == Data("target".utf8))
			}
		}

		@Test
		func uploadThroughLinkKeepsLink() async throws {
			try await withIntegrationFixture(SFTPTests.backend) { context in
				let sandbox = try await SFTPTests.makeLinks(in: context)
				let localURL = try makeLocalFile(in: context.tmpDirURL, content: "new content")
				let downloadURL = context.tmpDirURL.appending(component: "download", directoryHint: .notDirectory)
				_ = try await context.provider.uploadFile(from: localURL, to: sandbox.appendingPathComponent("file-link"), mode: .replace)
				_ = try await context.provider.downloadFile(from: sandbox.appendingPathComponent("file"), to: downloadURL)
				let items = try await context.provider.fetchItemListExhaustively(forFolderAt: sandbox).items
				try await expectCloudProviderError(.itemAlreadyExists) { try await context.provider.uploadFile(from: localURL, to: sandbox.appendingPathComponent("dead-link"), mode: .replace) }
				try await expectCloudProviderError(.itemAlreadyExists) { try await context.provider.uploadFile(from: localURL, to: sandbox.appendingPathComponent("folder-link"), mode: .replace) }

				#expect(try Data(contentsOf: downloadURL) == Data("new content".utf8))
				#expect(items.first { $0.name == "file-link" }?.isAlias == true)
			}
		}

		@Test
		func deletingAndMovingLinksKeepsTargets() async throws {
			try await withIntegrationFixture(SFTPTests.backend) { context in
				let sandbox = try await SFTPTests.makeLinks(in: context)
				let provider = context.provider
				try await expectCloudProviderError(.itemTypeMismatch) { try await provider.deleteFile(at: sandbox.appendingPathComponent("folder-link")) }
				try await expectCloudProviderError(.itemTypeMismatch) { try await provider.deleteFolder(at: sandbox.appendingPathComponent("file-link")) }
				try await provider.moveFolder(from: sandbox.appendingPathComponent("folder-link"), to: sandbox.appendingPathComponent("moved-link"))
				let movedItems = try await provider.fetchItemListExhaustively(forFolderAt: sandbox.appendingPathComponent("moved-link")).items
				for name in ["file-link", "dead-link", "moved-link"] {
					try await expectCloudProviderError(.itemAlreadyExists) { try await provider.createFolder(at: sandbox.appendingPathComponent(name)) }
					try await expectCloudProviderError(.itemAlreadyExists) { try await provider.moveFile(from: sandbox.appendingPathComponent("file"), to: sandbox.appendingPathComponent(name)) }
				}
				// Through the link into its target, and back.
				try await provider.moveFile(from: sandbox.appendingPathComponent("file"), to: sandbox.appendingPathComponent("moved-link/file"))
				try await provider.moveFile(from: sandbox.appendingPathComponent("folder/file"), to: sandbox.appendingPathComponent("file"))
				for name in ["file-link", "dead-link"] {
					try await provider.moveFile(from: sandbox.appendingPathComponent(name), to: sandbox.appendingPathComponent("moved-\(name)"))
				}
				try await provider.deleteFolder(at: sandbox.appendingPathComponent("moved-link"))
				try await provider.deleteFile(at: sandbox.appendingPathComponent("moved-file-link"))
				try await provider.deleteFile(at: sandbox.appendingPathComponent("moved-dead-link"))
				let items = try await provider.fetchItemListExhaustively(forFolderAt: sandbox).items
				let folderItems = try await provider.fetchItemListExhaustively(forFolderAt: sandbox.appendingPathComponent("folder")).items

				#expect(movedItems.map(\.name) == ["inside"])
				#expect(items.map(\.name).sorted() == ["file", "folder"])
				#expect(folderItems.map(\.name) == ["inside"])
			}
		}

		@Test
		func deleteFolderDoesNotEnterLinks() async throws {
			try await withIntegrationFixture(SFTPTests.backend) { context in
				let sandbox = try await context.makeSandbox()
				let kept = sandbox.appendingPathComponent("kept")
				let deleted = sandbox.appendingPathComponent("deleted")
				try await context.createPrerequisiteFolder(at: kept)
				try await context.uploadPrerequisite("content", to: kept.appendingPathComponent("inside"))
				try await context.createPrerequisiteFolder(at: deleted)
				try await context.createPrerequisiteFolder(at: deleted.appendingPathComponent("subfolder"))
				try await context.uploadPrerequisite("content", to: deleted.appendingPathComponent("subfolder").appendingPathComponent("file"))
				try await SFTPRawClient(credential: IntegrationTestSecrets.sftpCredential()).createLink(at: deleted.appendingPathComponent("link"), to: "../kept")
				try await context.provider.deleteFolder(at: deleted)
				let items = try await context.provider.fetchItemListExhaustively(forFolderAt: sandbox).items
				let keptItems = try await context.provider.fetchItemListExhaustively(forFolderAt: kept).items

				#expect(items.map(\.name) == ["kept"])
				#expect(keptItems.map(\.name) == ["inside"])
			}
		}

		/// Creates a file, a folder with an item, and links to both and to a missing item.
		private static func makeLinks(in context: IntegrationTestContext) async throws -> CloudPath {
			let sandbox = try await context.makeSandbox()
			try await context.uploadPrerequisite("target", to: sandbox.appendingPathComponent("file"))
			try await context.createPrerequisiteFolder(at: sandbox.appendingPathComponent("folder"))
			try await context.uploadPrerequisite("inside", to: sandbox.appendingPathComponent("folder").appendingPathComponent("inside"))
			let client = try SFTPRawClient(credential: IntegrationTestSecrets.sftpCredential())
			try await client.createLink(at: sandbox.appendingPathComponent("file-link"), to: "file")
			try await client.createLink(at: sandbox.appendingPathComponent("folder-link"), to: "folder")
			try await client.createLink(at: sandbox.appendingPathComponent("dead-link"), to: "missing")
			return sandbox
		}
	}
}
