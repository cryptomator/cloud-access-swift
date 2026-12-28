//
//  S3Tests.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Philipp Schmid on 13.06.22.
//  Copyright © 2022 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension IntegrationTests.ProviderSpecific {
	@Suite(.enabled(if: IntegrationBackend.isSelected(.s3)))
	struct S3Tests {
		/// S3's minimum part size, used as the maximum so that the test copies a small file in several parts.
		private static let multiPartCopyMaxPartSize = 5 * 1024 * 1024
		private static let mebibyte = 1024 * 1024
		private static let backend = IntegrationBackend(.s3, .plain)

		@Test
		func multiPartCopy() async throws {
			try await withIntegrationFixture(S3Tests.backend) { context in
				try await S3Tests.multiPartCopy(in: context)
			}
		}

		@Test
		func multiPartCopyInCancelledTask() async throws {
			try await withIntegrationFixture(S3Tests.backend) { context in
				try await S3Tests.multiPartCopyInCancelledTask(in: context)
			}
		}

		/// Lowers the threshold of a multipart upload to 8 MiB and its parts to S3's minimum of 5 MiB, so that a 12 MiB file is uploaded in three parts, as a new file and then replacing it.
		@Test
		func multipartUpload() async throws {
			try await withIntegrationFixture(S3Tests.backend) { context in
				let provider = try S3CloudProvider(client: .foreground(credential: IntegrationTestSecrets.s3Credential), maxPageSize: .max, multipartUploadThreshold: 8 * S3Tests.mebibyte, minPartSize: 5 * S3Tests.mebibyte)
				let cloudPath = try await context.makeSandbox().appendingPathComponent("large.bin")
				try await expectUploadRoundTrips(ofLength: 12 * S3Tests.mebibyte, to: cloudPath, through: provider, in: context)
			}
		}

		@Test
		func versionSavedDuringUploadIsKept() async throws {
			try await withIntegrationFixture(S3Tests.backend) { context in
				try await expectSingleRequestUploadToLoseRace(in: context)
			}
		}

		/// The file is just longer than a part, because S3 needs parts of 5 MiB before the last one.
		@Test
		func versionSavedDuringMultipartUploadIsKept() async throws {
			try await withIntegrationFixture(S3Tests.backend) { context in
				try await expectChunkedUploadToLoseRace(ofLength: 5 * S3Tests.mebibyte + 1024, in: context) { hooks in
					try S3Tests.makeMultipartProvider(hooks: hooks)
				}
			}
		}

		@Test(arguments: [false, true])
		func folderDeletedDuringUploadIsNoticed(replacesFile: Bool) async throws {
			try await withIntegrationFixture(S3Tests.backend) { context in
				try await expectSingleRequestUploadToNoticeDeletedFolder(replacesFile: replacesFile, in: context)
			}
		}

		@Test
		func folderDeletedDuringMultipartUploadIsNoticed() async throws {
			try await withIntegrationFixture(S3Tests.backend) { context in
				try await expectChunkedUploadToNoticeDeletedFolder(in: context) { hooks in
					try S3Tests.makeMultipartProvider(multipartUploadThreshold: 0, hooks: hooks)
				}
			}
		}

		@Test
		func forcedPathStyleRoundTrip() async throws {
			try await withIntegrationFixture(S3Tests.backend) { context in
				let credential = try IntegrationTestSecrets.s3Credential
				let provider = try S3CloudProvider(credential: S3Credential(accessKey: credential.accessKey, secretKey: credential.secretKey, url: credential.url, bucket: credential.bucket, region: credential.region, forcePathStyle: true))
				let sandbox = try await context.makeSandbox()
				let cloudPath = sandbox.appendingPathComponent("file.txt")
				let data = Data("path style".utf8)
				let localURL = try makeLocalFile(in: context.tmpDirURL, data: data)

				_ = try await provider.uploadFile(from: localURL, to: cloudPath, mode: .createOnly)
				try await waitUntilVisible(cloudPath, through: provider, on: .s3)
				let items = try await provider.fetchItemListExhaustively(forFolderAt: sandbox).items
				let downloadURL = context.tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
				_ = try await provider.downloadFile(from: cloudPath, to: downloadURL)
				try await provider.deleteFile(at: cloudPath)
				let isDeleted = try await eventually(on: .s3) {
					try await !provider.checkForItemExistence(at: cloudPath)
				}

				#expect(items.map(\.cloudPath) == [cloudPath])
				#expect(try Data(contentsOf: downloadURL) == data)
				#expect(isDeleted)
			}
		}

		/// A hooked vault move hands out one receipt. Its cleanup resolves the clean move, and then deletes a leftover reference recreated at the source through the raw provider, without touching the moved folder's content.
		@Test(arguments: [IntegrationVaultFormat.vf6, .vf8])
		func cleanupMoveSourceDeletesLeftoverReference(format: IntegrationVaultFormat) async throws {
			try await withIntegrationFixture(IntegrationBackend(.s3, format)) { context in
				try await S3Tests.cleanupMoveSourceDeletesLeftoverReference(in: context, format: format)
			}
		}

		private static func cleanupMoveSourceDeletesLeftoverReference(in context: IntegrationTestContext, format: IntegrationVaultFormat) async throws {
			let vault = try #require(context.provider as? any VaultProvider)
			let (rawProvider, vaultPath) = context.rawProviderAndVaultPath
			let sandbox = try await context.makeSandbox()
			let source = sandbox.appendingPathComponent("source")
			let target = sandbox.appendingPathComponent("target")
			try await context.createPrerequisiteFolder(at: source)
			try await context.uploadPrerequisite("content", to: source.appendingPathComponent("file.txt"))
			let receipts = OSAllocatedUnfairLock(initialState: [VaultMoveReceipt]())
			try await vault.moveFolder(from: source, to: target) { receipt in
				receipts.withLock { $0.append(receipt) }
			}
			let receipt = try #require(receipts.withLock { $0 }.first)
			#expect(receipts.withLock { $0 }.count == 1)
			#expect(try await vault.cleanupMoveSource(receipt) == .resolved)

			let reference: ([String]) throws -> CloudPath = { components in
				try components.reduce(#require(vaultPath)) { $0.appendingPathComponent($1) }
			}
			let dirFile: (CloudPath) -> CloudPath = { format == .vf6 ? $0 : $0.appendingPathComponent("dir.c9r") }
			let sourceDirFile = try dirFile(reference(receipt.sourceReference))
			let dirId = try await rawProvider.downloadDirFile(at: dirFile(reference(receipt.targetReference)), refusingAlias: true)
			let isSourceGone = try await eventually(on: .s3) {
				try await !rawProvider.checkForItemExistence(at: reference(receipt.sourceReference))
			}
			#expect(isSourceGone)
			if format != .vf6 {
				try await rawProvider.createFolder(at: reference(receipt.sourceReference))
			}
			_ = try await rawProvider.uploadFile(from: makeLocalFile(in: context.tmpDirURL, data: dirId), to: sourceDirFile, mode: .createOnly)
			let isLeftoverVisible = try await eventually(on: .s3) {
				do {
					return try await rawProvider.downloadDirFile(at: sourceDirFile, refusingAlias: true) == dirId
				} catch CloudProviderError.itemNotFound {
					return false
				}
			}
			#expect(isLeftoverVisible)

			#expect(try await vault.cleanupMoveSource(receipt) == .resolved)
			let isLeftoverGone = try await eventually(on: .s3) {
				try await !rawProvider.checkForItemExistence(at: sourceDirFile)
			}
			#expect(isLeftoverGone)
			let downloadURL = context.tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			_ = try await context.makeProvider().downloadFile(from: target.appendingPathComponent("file.txt"), to: downloadURL)
			#expect(try String(contentsOf: downloadURL, encoding: .utf8) == "content")
			#expect(try await vault.cleanupMoveSource(receipt) == .resolved)
		}

		/// Returns a provider that uploads a file of more than the threshold, by default 5 MiB, in parts of 5 MiB.
		private static func makeMultipartProvider(multipartUploadThreshold: Int = 5 * mebibyte, hooks: SplitURLSession.Hooks) throws -> S3CloudProvider {
			let client = try S3Client(credential: IntegrationTestSecrets.s3Credential, configuration: HTTPClientSupport.hardened(.default), metadataConfiguration: nil, hooks: hooks)
			return S3CloudProvider(client: client, maxPageSize: .max, multipartUploadThreshold: multipartUploadThreshold, minPartSize: 5 * mebibyte)
		}

		/// Compares the credentials outside `#expect`, which would print both, secret key included, on a failure.
		@Test
		func verifyCredentialKeepsWorkingCredential() async throws {
			try await withIntegrationRetries(on: .s3) {
				let credential = try IntegrationTestSecrets.s3Credential
				let verifiedCredential = try await S3Authenticator.verifyCredential(credential)
				let isUnchanged = verifiedCredential == credential
				#expect(isUnchanged, "The login check changed a working credential")
			}
		}

		/// Downloads the copy and compares it with the source, because a manifest that drops or reorders a part completes with a truncated or scrambled object.
		private static func multiPartCopy(in context: IntegrationTestContext) async throws {
			let (copyTaskUtility, _) = try createCopyTaskUtility()
			let upload = try await uploadFileForMultiPartCopy(in: context)
			try await copyTaskUtility.copy(upload.request)
			let downloadURL = context.tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
			_ = try await context.provider.downloadFile(from: upload.targetCloudPath, to: downloadURL)
			let copiedData = try Data(contentsOf: downloadURL)
			#expect(copiedData.count == upload.data.count)
			#expect(copiedData == upload.data, "The copy differs from its source")
		}

		private static func multiPartCopyInCancelledTask(in context: IntegrationTestContext) async throws {
			let (copyTaskUtility, client) = try createCopyTaskUtility()
			let upload = try await uploadFileForMultiPartCopy(in: context)
			let copyResult: Result<Void, Error>
			do {
				try await value(of: cancelledTask { try await copyTaskUtility.copy(upload.request) }, timeout: testWaitTimeout)
				copyResult = .success(())
			} catch {
				copyResult = .failure(error)
			}
			let listRequest = URLRequest(url: client.endpoint.url(forKey: "", query: [URLQueryItem(name: "uploads", value: nil), URLQueryItem(name: "prefix", value: upload.request.targetKey)]))
			let multipartUploads = try await client.send(listRequest) { body, _ in
				String(bytes: body, encoding: .utf8) ?? ""
			}
			let sourceExists = try await context.provider.checkForItemExistence(at: upload.sourceCloudPath)
			switch copyResult {
			case .success:
				Issue.record("copy fulfilled in cancelled task")
			case let .failure(error):
				#expect(error is CancellationError, "copy threw \(error)")
			}
			#expect(!multipartUploads.contains("<Upload>"), "multipart upload left behind")
			#expect(sourceExists)
		}

		private static func createCopyTaskUtility() throws -> (S3CopyTaskUtility, S3Client) {
			let client = try S3Client.foreground(credential: IntegrationTestSecrets.s3Credential)
			return (S3CopyTaskUtility(client: client, maxPartSize: multiPartCopyMaxPartSize), client)
		}

		/// Uploads a 12 MB file to test 3 parts with the last part smaller than 5 MB. Each 4-byte word holds its own offset, so that the parts differ. The run root's deletion removes it and its copy.
		private static func uploadFileForMultiPartCopy(in context: IntegrationTestContext) async throws -> MultiPartCopyUpload {
			let length = multiPartCopyMaxPartSize + (7 * 1024 * 1024)
			let data = patternedData(length: length, seed: 0)
			let tmpFileURL = try makeLocalFile(in: context.tmpDirURL, data: data)
			let sandbox = try await context.makeSandbox()
			let sourceCloudPath = sandbox.appendingPathComponent(tmpFileURL.lastPathComponent)
			let targetCloudPath = sandbox.appendingPathComponent(tmpFileURL.lastPathComponent + "1")
			let s3Provider = try #require(context.provider as? S3CloudProvider)
			let metadata = try await context.provider.uploadFile(from: tmpFileURL, to: sourceCloudPath, mode: .createOnly)
			let sourceKey = s3Provider.getKey(for: sourceCloudPath)
			let targetKey = s3Provider.getKey(for: targetCloudPath)
			let itemSize = try #require(metadata.size)
			return MultiPartCopyUpload(request: S3CopyRequest(sourceKey: sourceKey, targetKey: targetKey, itemSize: itemSize), sourceCloudPath: sourceCloudPath, targetCloudPath: targetCloudPath, data: data)
		}
	}
}

private struct MultiPartCopyUpload {
	let request: S3CopyRequest
	let sourceCloudPath: CloudPath
	let targetCloudPath: CloudPath
	let data: Data
}
