//
//  VaultItemVersionTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 26.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

/// The vault formats whose decorators, stacked onto the shortening decorator of their format, reach the items of a vault mock.
private enum VersionedVault: CaseIterable, CustomTestStringConvertible {
	case vf6
	case vf7
	case vf8

	var testDescription: String {
		return "\(self)"
	}

	func makeProvider() -> CloudProviderMock {
		switch self {
		case .vf6:
			return .vaultFormat6()
		case .vf7, .vf8:
			return .vaultFormat7()
		}
	}

	func makeDecorator(over provider: CloudProvider) throws -> any CloudProvider {
		let vaultPath = VaultTestFormat.vaultPath
		switch self {
		case .vf6:
			return try VaultFormat6ProviderDecorator(shortening: VaultFormat6ShorteningProviderDecorator(delegate: provider, vaultPath: vaultPath), vaultPath: vaultPath, cryptor: CryptorMock.vaultFormat6())
		case .vf7:
			return try VaultFormat7ProviderDecorator(shortening: VaultFormat7ShorteningProviderDecorator(delegate: provider, vaultPath: vaultPath), vaultPath: vaultPath, cryptor: CryptorMock.vaultFormat7())
		case .vf8:
			return try VaultFormat8ProviderDecorator(shortening: VaultFormat7ShorteningProviderDecorator(delegate: provider, vaultPath: vaultPath), vaultPath: vaultPath, cryptor: CryptorMock.vaultFormat7())
		}
	}
}

/// `File 1` or `File 4 (Long)` of a vault mock.
private struct VersionedVaultFile: CaseIterable, CustomTestStringConvertible {
	static let allCases = VersionedVault.allCases.flatMap { [VersionedVaultFile(vault: $0, isShortened: false), VersionedVaultFile(vault: $0, isShortened: true)] }
	static let shortenedCases = allCases.filter(\.isShortened)

	let vault: VersionedVault
	let isShortened: Bool

	var testDescription: String {
		return "\(vault), \(isShortened ? "shortened" : "plain")"
	}

	var cleartextPath: CloudPath {
		return CloudPath(isShortened ? "/File 4 (Long)" : "/File 1")
	}

	/// The path of the file that holds the encrypted content.
	var contentPath: String {
		let root = VaultTestFormat.rootDirectory
		switch (vault, isShortened) {
		case (.vf6, false):
			return "\(root)/file1"
		case (.vf6, true):
			return "\(root)/2QODSHBUSLEFQ6UELQ45EKJ27HTAMZPH.lng"
		case (_, false):
			return "\(root)/file1.c9r"
		case (_, true):
			return "\(root)/\(VaultTestFormat.file4C9SName)/contents.c9r"
		}
	}

	/// The path of the file that holds the encrypted name, or `nil` for a plain name.
	var nameFilePath: String? {
		guard isShortened else {
			return nil
		}
		switch vault {
		case .vf6:
			return "pathToVault/m/2Q/OD/2QODSHBUSLEFQ6UELQ45EKJ27HTAMZPH.lng"
		case .vf7, .vf8:
			return "\(VaultTestFormat.rootDirectory)/\(VaultTestFormat.file4C9SName)/name.c9s"
		}
	}
}

/// A call whose metadata carries the version of a file.
private enum VersionSource: CaseIterable, CustomTestStringConvertible {
	case lookup
	case listing
	case download

	var testDescription: String {
		return "\(self)"
	}

	func version(of cloudPath: CloudPath, in provider: CloudProvider, localDirectoryURL: URL) async throws -> CloudItemVersion? {
		switch self {
		case .lookup:
			return try await provider.fetchItemMetadata(at: cloudPath).version
		case .listing:
			let itemList = try await provider.fetchItemList(forFolderAt: cloudPath.deletingLastPathComponent(), withPageToken: nil)
			return itemList.items.first { $0.cloudPath == cloudPath }?.version
		case .download:
			return try await provider.downloadFile(from: cloudPath, to: localDirectoryURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)).version
		}
	}
}

extension UnitTests {
	/// Versions and `.replaceVersion` uploads through the decorators of each vault format.
	final class VaultItemVersionTests {
		private let tmpDirURL: URL

		init() throws {
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		/// The version is that of the file that holds the content, also for a `.c9s`.
		@Test(arguments: VersionedVaultFile.allCases, VersionSource.allCases)
		private func uploadFileReplacesReportedVersion(file: VersionedVaultFile, source: VersionSource) async throws {
			let provider = file.vault.makeProvider()
			let decorator = try file.vault.makeDecorator(over: provider)
			let version = try #require(await source.version(of: file.cleartextPath, in: decorator, localDirectoryURL: tmpDirURL))
			#expect(try await provider.fetchItemMetadata(at: CloudPath(file.contentPath)).version == version)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "cleartext5")
			let metadata = try await decorator.uploadFile(from: localURL, to: file.cleartextPath, mode: .replaceVersion(version))
			#expect(metadata.cloudPath == file.cleartextPath)
			#expect(metadata.version == nil)
			#expect(provider.files[file.contentPath] == Data("ciphertext5".utf8))
			#expect(provider.uploads.last == CloudProviderMock.Upload(path: file.contentPath, mode: .replaceVersion(version)))
			#expect(provider.createdFolders == [])
		}

		/// A folder of vault format 6 takes its metadata from its dir file, which has a version of its own.
		@Test(arguments: VersionedVault.allCases)
		private func onlyFilesHaveVersions(vault: VersionedVault) async throws {
			let decorator = try vault.makeDecorator(over: vault.makeProvider())
			let items = try await decorator.fetchItemList(forFolderAt: .root, withPageToken: nil).items
			#expect(items.filter { $0.version != nil }.map(\.name).sorted() == ["File 1", "File 2", "File 4 (Long)", "File 5 (Long)"])
			#expect(items.filter { $0.version == nil }.map(\.name).sorted() == ["Directory 1", "Directory 3 (Long)"])
		}

		/// Another writer saves a version of the same size, before the upload or during its transfer.
		@Test(arguments: VersionedVaultFile.allCases, [false, true])
		private func uploadFileReplacingOutdatedVersionKeepsOtherVersion(file: VersionedVaultFile, isSavedDuringTransfer: Bool) async throws {
			let provider = file.vault.makeProvider()
			let decorator = try file.vault.makeDecorator(over: provider)
			let version = try #require(await decorator.fetchItemMetadata(at: file.cleartextPath).version)
			let localURL = try makeLocalFile(in: tmpDirURL, content: "cleartext5")
			let otherLocalURL = try makeLocalFile(in: tmpDirURL, content: "ciphertext9")
			let contentPath = CloudPath(file.contentPath)
			let saveOtherVersion: @Sendable () async throws -> Void = {
				_ = try await provider.uploadFile(from: otherLocalURL, to: contentPath, mode: .replace)
			}
			if isSavedDuringTransfer {
				provider.transferHook = { cloudPath, _ in
					guard cloudPath == contentPath else {
						return
					}
					provider.transferHook = nil
					try await saveOtherVersion()
				}
			} else {
				try await saveOtherVersion()
			}
			var expectedFiles = provider.files
			expectedFiles[file.contentPath] = Data("ciphertext9".utf8)
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await decorator.uploadFile(from: localURL, to: file.cleartextPath, mode: .replaceVersion(version)) }
			#expect(provider.files == expectedFiles)
			#expect(provider.uploads.contains(CloudProviderMock.Upload(path: file.contentPath, mode: .replaceVersion(version))))
			#expect(Set(provider.createdFiles.keys).subtracting([file.contentPath, file.nameFilePath].compactMap(\.self)) == [])
			#expect(provider.createdFolders == [])
		}

		/// Only vault format 6 uploads the name file before the file, so a deleted `.c9s` isn't created again.
		@Test(arguments: VersionedVaultFile.allCases)
		private func uploadFileReplacingVersionOfDeletedFileCreatesNoFile(file: VersionedVaultFile) async throws {
			let provider = file.vault.makeProvider()
			let decorator = try file.vault.makeDecorator(over: provider)
			let version = try #require(await decorator.fetchItemMetadata(at: file.cleartextPath).version)
			try await decorator.deleteFile(at: file.cleartextPath)
			let remainingFiles = provider.files
			let remainingFolders = provider.folders
			let localURL = try makeLocalFile(in: tmpDirURL, content: "cleartext5")
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await decorator.uploadFile(from: localURL, to: file.cleartextPath, mode: .replaceVersion(version)) }
			#expect(provider.files == remainingFiles)
			#expect(provider.folders == remainingFolders)
			if file.vault != .vf6 {
				#expect(!provider.calls.contains("createFolder"))
			}
		}

		@Test(arguments: VersionedVaultFile.shortenedCases)
		private func uploadFileReplacingVersionRestoresMissingNameFile(file: VersionedVaultFile) async throws {
			let provider = file.vault.makeProvider()
			let decorator = try file.vault.makeDecorator(over: provider)
			let version = try #require(await decorator.fetchItemMetadata(at: file.cleartextPath).version)
			let nameFilePath = try #require(file.nameFilePath)
			let nameFile = try #require(provider.files[nameFilePath])
			try await provider.deleteFile(at: CloudPath(nameFilePath))
			let localURL = try makeLocalFile(in: tmpDirURL, content: "cleartext5")
			_ = try await decorator.uploadFile(from: localURL, to: file.cleartextPath, mode: .replaceVersion(version))
			#expect(provider.files[nameFilePath] == nameFile)
			#expect(provider.uploads == [CloudProviderMock.Upload(path: nameFilePath, mode: .replace), CloudProviderMock.Upload(path: file.contentPath, mode: .replaceVersion(version))])
		}

		/// The dir files must not replace those of a folder that another client created, whereas a name file always holds the same name.
		@Test(arguments: VersionedVault.allCases)
		private func createFolderUploadsWithoutVersion(vault: VersionedVault) async throws {
			let provider = vault.makeProvider()
			let decorator = try vault.makeDecorator(over: provider)
			try await decorator.createFolder(at: CloudPath("/Directory 4 (Long)"))
			let uploads = provider.uploads
			let nameFileUploads = uploads.filter { $0.mode == .replace }
			#expect(nameFileUploads.count == 1)
			#expect(nameFileUploads.allSatisfy { $0.path.hasUTF8Suffix("name.c9s") || $0.path.hasUTF8Prefix("pathToVault/m/") })
			#expect(uploads.filter { $0.mode == .createOnly }.count == (vault == .vf8 ? 2 : 1))
			#expect(uploads.count == (vault == .vf8 ? 3 : 2))
		}
	}
}
