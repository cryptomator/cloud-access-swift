//
//  VaultMoveCleanupTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 01.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

/// A vault decorator whose provider below the shortening decorator is `CommitPointMoving`, as S3 is.
struct CommittingVaultFixture {
	let provider: CloudProviderMock
	let decorator: any VaultProvider
	let dirIdCache: DirectoryIdCache
}

extension VaultTestFormat {
	func makeCommittingFixture(provider: CloudProviderMock? = nil, cryptor: CryptorMock? = nil, stacking: Stacking = .shortening) throws -> CommittingVaultFixture {
		let cryptor = cryptor ?? makeCryptor()
		switch self {
		case .vf6:
			let provider = provider ?? CloudProviderMock.vaultFormat6()
			let physicalProvider = CommitPointMovingMock(provider)
			let decorator = try stacking == .shortening ? VaultFormat6ProviderDecorator(shortening: VaultFormat6ShorteningProviderDecorator(delegate: physicalProvider, vaultPath: Self.vaultPath), vaultPath: Self.vaultPath, cryptor: cryptor) : VaultFormat6ProviderDecorator(provider: physicalProvider, vaultPath: Self.vaultPath, cryptor: cryptor)
			return CommittingVaultFixture(provider: provider, decorator: decorator, dirIdCache: decorator.dirIdCache)
		case .vf7:
			let provider = provider ?? CloudProviderMock.vaultFormat7()
			let physicalProvider = CommitPointMovingMock(provider)
			let shortening = try VaultFormat7ShorteningProviderDecorator(delegate: physicalProvider, vaultPath: Self.vaultPath)
			let decorator = try stacking == .shortening ? VaultFormat7ProviderDecorator(shortening: shortening, vaultPath: Self.vaultPath, cryptor: cryptor) : VaultFormat7ProviderDecorator(provider: physicalProvider, vaultPath: Self.vaultPath, cryptor: cryptor)
			return CommittingVaultFixture(provider: provider, decorator: decorator, dirIdCache: decorator.dirIdCache)
		}
	}

	/// The path of a receipt's reference in the vault mock.
	func physicalPath(_ reference: [String]) -> String {
		return ([Self.vaultPath.path] + reference).joined(separator: "/")
	}

	/// The path of the dir file of a receipt's reference in the vault mock.
	func dirFilePath(ofReference reference: [String]) -> String {
		switch self {
		case .vf6:
			return physicalPath(reference)
		case .vf7:
			return "\(physicalPath(reference))/dir.c9r"
		}
	}
}

/// What a shortened target's name file is.
enum TargetNameFile: Sendable {
	case content(Data)
	case missing
	case folder
}

/// The dir IDs that the source's and the target's references name, `nil` for none, and the cleanup's expected answer.
struct NamedReferences: Sendable {
	let source: String?
	let target: String?
	let expected: VaultMoveCleanupResult
}

/// Records the receipts that `onCommit` gets.
final class ReceiptRecorder: Sendable {
	private let receipts = OSAllocatedUnfairLock(initialState: [VaultMoveReceipt]())

	var recorded: [VaultMoveReceipt] {
		receipts.withLock { $0 }
	}

	var onCommit: @concurrent @Sendable (VaultMoveReceipt) async throws -> Void {
		return { [receipts] receipt in
			receipts.withLock { $0.append(receipt) }
		}
	}
}

extension UnitTests {
	final class VaultMoveCleanupTests {
		private let tmpDirURL: URL
		private let root = VaultTestFormat.rootDirectory
		private let rootDigest = ["d", "AA", String(repeating: "A", count: 30)]

		init() throws {
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		// MARK: - Hooked Moves

		@Test(arguments: VaultTestFormat.allCases, Stacking.allCases)
		func hookedMoveCallsOnCommitOnceBeforeTheMove(format: VaultTestFormat, stacking: Stacking) async throws {
			let fixture = try format.makeCommittingFixture(stacking: stacking)
			let provider = fixture.provider
			let targetDirFile = format.dirFilePath("dir2", in: root)
			let recorder = ReceiptRecorder()
			let movedBeforeCommit = OSAllocatedUnfairLock(initialState: [Bool]())
			try await fixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 2")) { receipt in
				movedBeforeCommit.withLock { $0.append(provider.files[targetDirFile] != nil) }
				try await recorder.onCommit(receipt)
			}
			let receipt = try #require(recorder.recorded.first)
			#expect(recorder.recorded.count == 1)
			#expect(movedBeforeCommit.withLock { $0 } == [false])
			#expect(receipt.layout == (format == .vf6 ? .vaultFormat6 : .c9r))
			#expect(receipt.vaultBinding == String(repeating: "Z", count: 32))
			#expect(receipt.sourceReference == rootDigest + [CloudPath(format.referencePath("dir1", in: root)).lastPathComponent])
			#expect(receipt.targetReference == rootDigest + [CloudPath(format.referencePath("dir2", in: root)).lastPathComponent])
			#expect(receipt.dirId == Data("dir1-id".utf8))
			#expect(receipt.targetAncestors.isEmpty)
			#expect(provider.files[targetDirFile] == Data("dir1-id".utf8))
		}

		/// `Directory 3 (Long)` has a shortened name, and so has the target, whose parent `Directory 1` lies in the root.
		@Test(arguments: VaultTestFormat.allCases)
		func hookedMoveOfLongNameIntoSubfolderRecordsAncestors(format: VaultTestFormat) async throws {
			let fixture = try format.makeCommittingFixture()
			let recorder = ReceiptRecorder()
			try await fixture.decorator.moveFolder(from: CloudPath("/Directory 3 (Long)"), to: CloudPath("/Directory 1/Directory 4 (Long)"), onCommit: recorder.onCommit)
			let receipt = try #require(recorder.recorded.first)
			let shortenedSuffix = format == .vf6 ? ".lng" : ".c9s"
			#expect(receipt.sourceReference.last?.hasUTF8Suffix(shortenedSuffix) == true)
			#expect(Array(receipt.targetReference.prefix(3)) == ["d", "BB", String(repeating: "B", count: 30)])
			#expect(receipt.targetReference.last?.hasUTF8Suffix(shortenedSuffix) == true)
			#expect(receipt.dirId == Data("dir3-id".utf8))
			#expect(receipt.targetAncestors == [VaultMoveReceipt.AncestorLink(reference: rootDigest + [CloudPath(format.referencePath("dir1", in: root)).lastPathComponent], dirId: Data("dir1-id".utf8))])
			#expect(fixture.provider.files[format.dirFilePath(ofReference: receipt.targetReference)] == Data("dir3-id".utf8))
		}

		/// The hook's error crosses the layers unchanged, also one that a provider would convert or that marks leftovers, and nothing is moved, finalized or uncached.
		@Test(arguments: VaultTestFormat.allCases, [URLError(.notConnectedToInternet) as Error, CloudProviderError.moveCompletedWithSourceRemaining])
		func throwingOnCommitThrowsItsErrorWithoutChange(format: VaultTestFormat, error: Error) async throws {
			let fixture = try format.makeCommittingFixture()
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 3 (Long)"), dirId: Data("dir3-id".utf8))
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 4 (Long)"), dirId: Data("stale-id".utf8))
			let filesBefore = fixture.provider.files
			let thrownError = await #expect(throws: (any Error).self) {
				try await fixture.decorator.moveFolder(from: CloudPath("/Directory 3 (Long)"), to: CloudPath("/Directory 4 (Long)")) { _ in throw error }
			}
			#expect((thrownError as? URLError) == (error as? URLError))
			#expect((thrownError as? CloudProviderError) == (error as? CloudProviderError))
			#expect(fixture.provider.moved.isEmpty)
			#expect(fixture.provider.files.filter { !$0.key.hasUTF8Prefix("pathToVault/m/") } == filesBefore.filter { !$0.key.hasUTF8Prefix("pathToVault/m/") })
			#expect(try fixture.dirIdCache.get(CloudPath("/Directory 3 (Long)")) == Data("dir3-id".utf8))
			#expect(try fixture.dirIdCache.get(CloudPath("/Directory 4 (Long)")) == Data("stale-id".utf8))
		}

		@Test(arguments: VaultTestFormat.allCases)
		func preChangeFailureThrowsWithoutOnCommit(format: VaultTestFormat) async throws {
			let fixture = try format.makeCommittingFixture()
			fixture.provider.mutationFailure = CloudProviderMock.failing(format.referenceMoveCall, with: PreChangeFailure())
			let recorder = ReceiptRecorder()
			await #expect(throws: PreChangeFailure()) { try await fixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 2"), onCommit: recorder.onCommit) }
			#expect(recorder.recorded.isEmpty)
			#expect(fixture.provider.moved.isEmpty)
		}

		/// A provider that can't leave a source behind gets the plain move's requests.
		@Test(arguments: VaultTestFormat.allCases, Stacking.allCases)
		func hookedMoveOverOtherStorageIsPlainMove(format: VaultTestFormat, stacking: Stacking) async throws {
			let plainFixture = try format.makeFixture(stacking: stacking)
			try await plainFixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 2"))
			let fixture = try format.makeFixture(stacking: stacking)
			let recorder = ReceiptRecorder()
			try await #require(fixture.decorator as? any VaultProvider).moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 2"), onCommit: recorder.onCommit)
			#expect(recorder.recorded.isEmpty)
			#expect(fixture.provider.calls == plainFixture.provider.calls)
			#expect(fixture.provider.moved == plainFixture.provider.moved)
		}

		/// Without a readable, non-empty dir file, the hooked move is the plain move, which reports what is at the source.
		@Test(arguments: VaultTestFormat.allCases, ["", String(repeating: "a", count: vaultDirFileMaxLength + 1), nil])
		func hookedMoveWithoutUsableDirFileFallsBackToPlainMove(format: VaultTestFormat, dirFileContent: String?) async throws {
			let base = format.makeNestedProvider(references: [:])
			let dirFile = format.dirFilePath("dir1", in: root)
			var files = base.files
			files[dirFile] = dirFileContent.map { Data($0.utf8) }
			let provider = CloudProviderMock(folders: base.folders.union(format == .vf7 ? [format.referencePath("dir1", in: root)] : []), files: files)
			let fixture = try format.makeCommittingFixture(provider: provider, stacking: .plain)
			let recorder = ReceiptRecorder()
			do {
				try await fixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 2"), onCommit: recorder.onCommit)
			} catch {
				#expect(format == .vf6 && dirFileContent == nil, "\(error)")
			}
			#expect(recorder.recorded.isEmpty)
			#expect(!provider.calls.contains("beforeFirstChange"))
		}

		/// The cached parent `Directory 3 (Long)` names the directory of the moved folder, e.g., after another device renamed folders.
		@Test(arguments: VaultTestFormat.allCases)
		func hookedMoveIntoStaleParentThrowsInvalidPath(format: VaultTestFormat) async throws {
			let fixture = try format.makeCommittingFixture()
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 3 (Long)"), dirId: Data("dir1-id".utf8))
			let recorder = ReceiptRecorder()
			await #expect(throws: CloudProviderError.invalidPath) { try await fixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 3 (Long)/Directory 2"), onCommit: recorder.onCommit) }
			#expect(recorder.recorded.isEmpty)
			#expect(fixture.provider.moved.isEmpty)
			#expect(try fixture.dirIdCache.get(CloudPath("/Directory 3 (Long)")) == nil)
		}

		/// `Directory 3 (Long)` refers to the directory of `Directory 1`, so the target's parent lies in the moved folder.
		@Test(arguments: VaultTestFormat.allCases)
		func hookedMoveIntoTargetBelowMovedDirectoryThrowsInvalidPath(format: VaultTestFormat) async throws {
			let fixture = try format.makeCommittingFixture(provider: providerWhereDirectory3NamesDirectory1(format: format))
			let recorder = ReceiptRecorder()
			await #expect(throws: CloudProviderError.invalidPath) { try await fixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 3 (Long)/Directory 2/Directory 2"), onCommit: recorder.onCommit) }
			#expect(recorder.recorded.isEmpty)
			#expect(fixture.provider.moved.isEmpty)
		}

		/// Both spellings encrypt to the same name, so the move would name one reference as source and target.
		@Test(arguments: VaultTestFormat.allCases)
		func hookedMoveBetweenCanonicallyEquivalentSpellingsThrowsItemAlreadyExists(format: VaultTestFormat) async throws {
			let provider = format.makeNestedProvider(references: ["\(root)/cafe": "cafe-id"])
			let cryptor = CryptorMock(dirIds: ["": VaultTestFormat.encryptedRootDirId], fileNames: ["cafe": "Caf\u{E9}"], contents: [:])
			let fixture = try format.makeCommittingFixture(provider: provider, cryptor: cryptor, stacking: .plain)
			let recorder = ReceiptRecorder()
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await fixture.decorator.moveFolder(from: CloudPath("/Cafe\u{301}"), to: CloudPath("/Caf\u{E9}"), onCommit: recorder.onCommit) }
			#expect(recorder.recorded.isEmpty)
		}

		/// The plain move refuses too. A target that only starts with the source's name passes the guard and fails on its unknown name.
		@Test(arguments: VaultTestFormat.allCases)
		func moveFolderIntoItselfThrowsInvalidPathWithoutRequest(format: VaultTestFormat) async throws {
			let fixture = try format.makeCommittingFixture()
			let recorder = ReceiptRecorder()
			await #expect(throws: CloudProviderError.invalidPath) { try await fixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 1/Directory 2")) }
			await #expect(throws: CloudProviderError.invalidPath) { try await fixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 1/Directory 2"), onCommit: recorder.onCommit) }
			#expect(fixture.provider.calls == [])
			await #expect(throws: CryptorMockError.notMocked) { try await fixture.decorator.moveFolder(from: CloudPath("/Directory"), to: CloudPath("/Directory 1")) }
		}

		/// Both spellings of the folder encrypt to the same name, although they aren't equal as a `String`.
		@Test(arguments: VaultTestFormat.allCases)
		func moveFolderIntoItselfUnderReorderedCombiningMarksThrowsInvalidPath(format: VaultTestFormat) async throws {
			let fixture = try format.makeCommittingFixture()
			await #expect(throws: CloudProviderError.invalidPath) { try await fixture.decorator.moveFolder(from: CloudPath("/a\u{305}\u{F73}"), to: CloudPath("/a\u{F73}\u{305}/b")) }
		}

		/// The dir IDs cached for both paths can be stale, so the next use of the target reads its dir file.
		@Test(arguments: VaultTestFormat.allCases)
		func hookedMoveDropsCachedDirIds(format: VaultTestFormat) async throws {
			let fixture = try format.makeCommittingFixture()
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 1"), dirId: Data("stale-id".utf8))
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 2"), dirId: Data("stale-id".utf8))
			try await fixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 2"), onCommit: ReceiptRecorder().onCommit)
			#expect(try fixture.dirIdCache.get(CloudPath("/Directory 2")) == nil)
			#expect(try fixture.dirIdCache.get(CloudPath("/Directory 1")) == nil)
		}

		/// Another device replaced `Directory 1` with a folder that also holds a `Directory 2`, which the person hasn't seen yet.
		@Test(arguments: VaultTestFormat.allCases)
		func hookedMoveOutOfReplacedFolderChangesNothing(format: VaultTestFormat) async throws {
			let provider = format.makeNestedProvider(references: ["\(VaultTestFormat.directory1)/dir2": "dir2-id", "\(VaultTestFormat.directory3)/dir2": "dir4-id"])
			let fixture = try format.makeCommittingFixture(provider: provider)
			_ = try await fixture.decorator.fetchItemMetadata(at: CloudPath("/Directory 1/Directory 2"))
			let dirFilePath = CloudPath(format.dirFilePath("dir1", in: root))
			try await provider.deleteFile(at: dirFilePath)
			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "dir3-id"), to: dirFilePath, mode: .createOnly)
			_ = try await fixture.decorator.fetchItemList(forFolderAt: .root, withPageToken: nil)
			let recorder = ReceiptRecorder()

			await #expect(throws: CloudProviderError.itemNotFound) { try await fixture.decorator.moveFolder(from: CloudPath("/Directory 1/Directory 2"), to: CloudPath("/Directory 2"), onCommit: recorder.onCommit) }

			#expect(recorder.recorded.isEmpty)
			#expect(provider.moved.isEmpty)
		}

		/// `Directory 3 (Long)` is a folder whose `.c9s` holds `dir.c9r`, and a file move of it would copy that reference.
		@Test
		func plainFileMoveOfShortenedFolderOverCommittingStorageThrowsItemTypeMismatch() async throws {
			let fixture = try VaultTestFormat.vf7.makeCommittingFixture()
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await fixture.decorator.moveFile(from: CloudPath("/Directory 3 (Long)"), to: CloudPath("/File 6 (Long)")) }
			#expect(fixture.provider.moved.isEmpty)
			try await fixture.decorator.moveFile(from: CloudPath("/File 4 (Long)"), to: CloudPath("/File 6 (Long)"))
			#expect(fixture.provider.moved.count == 1)
			let plainFixture = try VaultTestFormat.vf7.makeFixture(stacking: .shortening)
			try await plainFixture.decorator.moveFile(from: CloudPath("/Directory 3 (Long)"), to: CloudPath("/File 6 (Long)"))
			#expect(!plainFixture.provider.calls.contains("downloadFile"))
		}

		/// A `dir.c9r` that is too large to name a directory is still copied by a file move of its `.c9s`.
		@Test
		func plainFileMoveOfShortenedFolderWithInvalidDirFileThrowsItemTypeMismatch() async throws {
			let fixture = try VaultTestFormat.vf7.makeCommittingFixture()
			let dirFile = CloudPath(directory3DirFile(format: .vf7))
			try await fixture.provider.deleteFile(at: dirFile)
			_ = try await fixture.provider.uploadFile(from: makeLocalFile(in: tmpDirURL, data: Data(count: vaultDirFileMaxLength + 1)), to: dirFile, mode: .createOnly)
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await fixture.decorator.moveFile(from: CloudPath("/Directory 3 (Long)"), to: CloudPath("/File 6 (Long)")) }
			#expect(fixture.provider.moved.isEmpty)
		}

		// MARK: - Cleanup

		@Test(arguments: VaultTestFormat.allCases, Stacking.allCases)
		func cleanupAfterCleanMoveResolvesWithoutDelete(format: VaultTestFormat, stacking: Stacking) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format, stacking: stacking, leavingSource: false)
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 1"), dirId: Data("dir1-id".utf8))
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .resolved)
			#expect(fixture.provider.deleted.isEmpty)
			#expect(try fixture.dirIdCache.get(CloudPath("/Directory 1")) == nil)
		}

		/// The target is read before the source, and a second cleanup finds nothing left to delete. The moved content stays listable at the target.
		@Test(arguments: VaultTestFormat.allCases, Stacking.allCases)
		func cleanupDeletesLeftoverReference(format: VaultTestFormat, stacking: Stacking) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format, stacking: stacking)
			let downloads = OSAllocatedUnfairLock(initialState: [String]())
			fixture.provider.downloadHook = { cloudPath in
				downloads.withLock { $0.append(cloudPath.path) }
			}
			let sourceDirFile = format.dirFilePath(ofReference: receipt.sourceReference)
			let targetDirFile = format.dirFilePath(ofReference: receipt.targetReference)

			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .resolved)

			#expect(downloads.withLock { $0 } == [targetDirFile, sourceDirFile])
			#expect(fixture.provider.files[sourceDirFile] == nil)
			#expect(fixture.provider.files[targetDirFile] == Data("dir1-id".utf8))
			if format == .vf7 {
				#expect(!fixture.provider.folders.contains(format.physicalPath(receipt.sourceReference)))
			}
			#expect(try await fixture.decorator.fetchItemList(forFolderAt: CloudPath("/Directory 2"), withPageToken: nil).items.map(\.name).sorted() == ["Directory 2", "File 3"])
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .resolved)
		}

		/// The source `.c9s` holds `dir.c9r` and `name.c9s`, and it goes whole.
		@Test(arguments: VaultTestFormat.allCases)
		func cleanupDeletesLeftoverOfShortenedName(format: VaultTestFormat) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format, from: "/Directory 3 (Long)", to: "/Directory 2")
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .resolved)
			#expect(fixture.provider.files[format.dirFilePath(ofReference: receipt.sourceReference)] == nil)
			#expect(!fixture.provider.folders.contains(format.physicalPath(receipt.sourceReference)))
		}

		/// The cases that leave the source as it is: what the source's and the target's dir files name after the move, and the expected answer.
		@Test(arguments: VaultTestFormat.allCases, [
			NamedReferences(source: "other-id", target: "dir1-id", expected: .resolved),
			NamedReferences(source: "other-id", target: "other-id", expected: .unresolved),
			NamedReferences(source: "dir1-id", target: nil, expected: .unresolved),
			NamedReferences(source: "dir1-id", target: "other-id", expected: .unresolved)
		])
		func cleanupKeepsSource(format: VaultTestFormat, names: NamedReferences) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format)
			try await rewriteDirFile(of: receipt.sourceReference, to: names.source, in: fixture, format: format)
			try await rewriteDirFile(of: receipt.targetReference, to: names.target, in: fixture, format: format)
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 1"), dirId: Data("dir1-id".utf8))
			let deletedBefore = fixture.provider.deleted
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == names.expected)
			#expect(fixture.provider.deleted == deletedBefore)
			#expect(try fixture.dirIdCache.get(CloudPath("/Directory 1")) == (names.expected == .resolved ? nil : Data("dir1-id".utf8)))
		}

		/// A shortened target whose name file doesn't restore its name isn't usable, even if the name cache knows the right name. It still names the moved directory, so the cleanup stays unresolved whatever the source names.
		@Test(arguments: VaultTestFormat.allCases, ["dir1-id", nil, "other-id"] as [String?])
		func cleanupWithUnusableShortenedTargetStaysUnresolved(format: VaultTestFormat, sourceDirId: String?) async throws {
			for nameFile in [TargetNameFile.content(Data("dir1".utf8)), .missing, .content(Data(count: vaultNameFileMaxLength + 1)), .folder] {
				let (fixture, receipt) = try await moveWithReceipt(format: format, from: "/Directory 1", to: "/Directory 4 (Long)")
				let nameFilePath = nameFilePath(of: receipt.targetReference, format: format)
				try await fixture.provider.deleteFile(at: nameFilePath)
				switch nameFile {
				case let .content(data):
					_ = try await fixture.provider.uploadFile(from: makeLocalFile(in: tmpDirURL, data: data), to: nameFilePath, mode: .createOnly)
				case .missing:
					break
				case .folder:
					try await fixture.provider.createFolder(at: nameFilePath)
				}
				try await rewriteDirFile(of: receipt.sourceReference, to: sourceDirId, in: fixture, format: format)
				let deletedBefore = fixture.provider.deleted
				#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .unresolved)
				#expect(fixture.provider.deleted == deletedBefore)
			}
		}

		/// The name in `name.c9s` hashes to the `.c9s` name, but a name no longer than the threshold is never shortened, so a listing leaves the `.c9s` out.
		@Test
		func cleanupWithTargetNameNotLongerThanThresholdStaysUnresolved() async throws {
			let format = VaultTestFormat.vf7
			let shortName = "short.c9r"
			let fixture = try format.makeCommittingFixture()
			let c9sName = shortenedNameHash(of: shortName, encoding: .base64url) + ".c9s"
			let target = rootDigest + [c9sName]
			try await fixture.provider.createFolder(at: CloudPath(format.physicalPath(target)))
			_ = try await fixture.provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "dir1-id"), to: CloudPath(format.dirFilePath(ofReference: target)), mode: .createOnly)
			_ = try await fixture.provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: shortName), to: CloudPath("\(format.physicalPath(target))/name.c9s"), mode: .createOnly)
			let receipt = try VaultMoveReceipt(layout: .c9r, vaultBinding: String(repeating: "Z", count: 32), sourceReference: rootDigest + ["dir1.c9r"], targetReference: target, dirId: Data("dir1-id".utf8), targetAncestors: [])
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .unresolved)
			#expect(fixture.provider.deleted.isEmpty)
		}

		@Test(arguments: VaultTestFormat.allCases)
		func cleanupWithRefusedDeleteStaysUnresolved(format: VaultTestFormat) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format)
			fixture.provider.mutationFailure = CloudProviderMock.failing("deleteFile", with: CloudProviderError.deletionIncomplete)
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .unresolved)
			#expect(fixture.provider.files[format.dirFilePath(ofReference: receipt.sourceReference)] == Data("dir1-id".utf8))
		}

		@Test(arguments: VaultTestFormat.allCases)
		func cleanupWithFailedReadThrows(format: VaultTestFormat) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format)
			let targetDirFile = format.dirFilePath(ofReference: receipt.targetReference)
			fixture.provider.downloadHook = { cloudPath in
				if cloudPath.path == targetDirFile {
					throw URLError(.timedOut)
				}
			}
			await #expect(throws: URLError(.timedOut)) { try await fixture.decorator.cleanupMoveSource(receipt) }
			#expect(fixture.provider.files[format.dirFilePath(ofReference: receipt.sourceReference)] != nil)
		}

		/// A receipt of another layout or vault, or a vault on storage that leaves no source behind, sends no request.
		@Test(arguments: VaultTestFormat.allCases)
		func cleanupOfForeignReceiptIsUnresolvedWithoutRequest(format: VaultTestFormat) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format)
			let otherLayout = try format == .vf6 ? VaultMoveReceipt(layout: .c9r, vaultBinding: receipt.vaultBinding, sourceReference: rootDigest + ["dir1.c9r"], targetReference: rootDigest + ["dir2.c9r"], dirId: receipt.dirId, targetAncestors: []) : VaultMoveReceipt(layout: .vaultFormat6, vaultBinding: receipt.vaultBinding, sourceReference: rootDigest + ["0dir1"], targetReference: rootDigest + ["0dir2"], dirId: receipt.dirId, targetAncestors: [])
			let cryptor = format.makeCryptor()
			let otherVaultCryptor = CryptorMock(dirIds: cryptor.dirIds.merging(["org.cryptomator.cloudaccess.move-receipt": String(repeating: "Y", count: 32)]) { $1 }, fileNames: cryptor.fileNames, contents: cryptor.contents)
			let otherVault = try format.makeCommittingFixture(provider: fixture.provider, cryptor: otherVaultCryptor)
			let otherStorage = try format.makeDecorator(provider: fixture.provider, cryptor: cryptor)
			let callCount = fixture.provider.calls.count
			#expect(try await fixture.decorator.cleanupMoveSource(otherLayout) == .unresolved)
			#expect(try await otherVault.decorator.cleanupMoveSource(receipt) == .unresolved)
			#expect(try await #require(otherStorage as? any VaultProvider).cleanupMoveSource(receipt) == .unresolved)
			#expect(fixture.provider.calls.count == callCount)
		}

		/// The `.c9r` keeps an item that isn't its `name.c9s`, and a `.c9s` keeps the `contents.c9r` of a file that uses the name now, with its `name.c9s`.
		@Test(arguments: [("/Directory 1", "other"), ("/Directory 3 (Long)", "contents.c9r")])
		func cleanupKeepsContainerThatHoldsAnotherItem(source: String, item: String) async throws {
			let format = VaultTestFormat.vf7
			let (fixture, receipt) = try await moveWithReceipt(format: format, from: source, to: "/Directory 2")
			let container = format.physicalPath(receipt.sourceReference)
			_ = try await fixture.provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "ciphertext1"), to: CloudPath("\(container)/\(item)"), mode: .createOnly)
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .resolved)
			#expect(fixture.provider.files["\(container)/dir.c9r"] == nil)
			#expect(fixture.provider.files["\(container)/\(item)"] != nil)
			#expect(fixture.provider.files["\(container)/name.c9s"] != nil || source == "/Directory 1")
		}

		/// The listing of the source's `.c9s` spans every page, so an item on a later page than its `name.c9s` keeps it.
		@Test
		func cleanupKeepsContainerWhoseLaterPageHoldsAnotherItem() async throws {
			let format = VaultTestFormat.vf7
			let (fixture, receipt) = try await moveWithReceipt(format: format, from: "/Directory 3 (Long)", to: "/Directory 2", maxPageSize: 1)
			let container = format.physicalPath(receipt.sourceReference)
			_ = try await fixture.provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "ciphertext1"), to: CloudPath("\(container)/symlink.c9r"), mode: .createOnly)
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .resolved)
			#expect(fixture.provider.files["\(container)/dir.c9r"] == nil)
			#expect(fixture.provider.files["\(container)/name.c9s"] != nil)
			#expect(fixture.provider.files["\(container)/symlink.c9r"] != nil)
		}

		/// The task is cancelled while the target's or the source's dir file is read.
		@Test(arguments: VaultTestFormat.allCases, [false, true])
		func cleanupCancelledDuringReadThrowsWithoutDelete(format: VaultTestFormat, duringSourceRead: Bool) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format)
			let cancelledPath = format.dirFilePath(ofReference: duringSourceRead ? receipt.sourceReference : receipt.targetReference)
			fixture.provider.downloadHook = { cloudPath in
				if cloudPath.path == cancelledPath {
					withUnsafeCurrentTask { $0?.cancel() }
				}
			}
			let decorator = fixture.decorator
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: Task { try await decorator.cleanupMoveSource(receipt) }) }
			#expect(fixture.provider.files[format.dirFilePath(ofReference: receipt.sourceReference)] == Data("dir1-id".utf8))
		}

		/// A cleanup cancelled right after it deleted the source's dir file still removes the source's `.c9r`, which a later cleanup, finding no dir file, would leave.
		@Test(arguments: Stacking.allCases)
		func cleanupCancelledAfterDeleteRemovesSourceFolder(stacking: Stacking) async throws {
			let format = VaultTestFormat.vf7
			let (fixture, receipt) = try await moveWithReceipt(format: format, stacking: stacking)
			let provider = fixture.provider
			let sourceDirFile = format.dirFilePath(ofReference: receipt.sourceReference)
			provider.mutationHook = {
				if provider.files[sourceDirFile] == nil {
					withUnsafeCurrentTask { $0?.cancel() }
				}
			}
			let decorator = fixture.decorator
			#expect(try await cancellingValue(of: Task { try await decorator.cleanupMoveSource(receipt) }) == .resolved)
			#expect(provider.files[sourceDirFile] == nil)
			#expect(!provider.folders.contains(format.physicalPath(receipt.sourceReference)))
		}

		/// The source's `.c9r` is removed best effort once its dir file is gone: a failed listing keeps it, a refused removal leaves it, and the cleanup resolves either way.
		@Test(arguments: Stacking.allCases, [true, false])
		func cleanupResolvesDespiteFailedFolderRemoval(stacking: Stacking, failingListing: Bool) async throws {
			let format = VaultTestFormat.vf7
			let (fixture, receipt) = try await moveWithReceipt(format: format, stacking: stacking)
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 1"), dirId: Data("dir1-id".utf8))
			let sourcePath = CloudPath(format.physicalPath(receipt.sourceReference))
			if failingListing {
				fixture.provider.listingHook = { cloudPath, _ in
					if cloudPath == sourcePath {
						throw URLError(.timedOut)
					}
				}
			} else {
				fixture.provider.mutationFailure = CloudProviderMock.failing("deleteFolder", with: CloudProviderError.deletionIncomplete)
			}
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .resolved)
			#expect(fixture.provider.files[format.dirFilePath(ofReference: receipt.sourceReference)] == nil)
			#expect(fixture.provider.folders.contains(sourcePath.path))
			#expect(try fixture.dirIdCache.get(CloudPath("/Directory 1")) == nil)
		}

		/// A delete that the provider applied and then threw leaves no path that reaches the moved directory through the old source, and a second cleanup resolves.
		@Test(arguments: VaultTestFormat.allCases)
		func cleanupWithFailedDeleteDropsCachedSource(format: VaultTestFormat) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format)
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 1"), dirId: Data("dir1-id".utf8))
			fixture.provider.mutationFailure = CloudProviderMock.failing("deleteFile", with: URLError(.timedOut))
			await #expect(throws: URLError(.timedOut)) { try await fixture.decorator.cleanupMoveSource(receipt) }
			fixture.provider.mutationFailure = nil
			await #expect(throws: format == .vf6 ? CloudProviderError.itemNotFound : .itemTypeMismatch) { try await fixture.decorator.deleteFile(at: CloudPath("/Directory 1/File 3")) }
			#expect(fixture.provider.files[format.filePath("file3", in: VaultTestFormat.directory1)] != nil)
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .resolved)
		}

		/// A lookup of the old source that read its dir file before the cleanup caches nothing once the cleanup resolved.
		@Test(arguments: VaultTestFormat.allCases)
		func lookupRacingCleanupCachesNothing(format: VaultTestFormat) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format)
			let sourceDirFile = format.dirFilePath(ofReference: receipt.sourceReference)
			let held = TestSignal("lookup holds the source's dir file")
			let released = TestSignal("cleanup is done")
			fixture.provider.transferHook = CloudProviderMock.holdingFirstTransfer(of: sourceDirFile, held: held, released: released)
			let decorator = fixture.decorator
			let lookup = Task { try await decorator.fetchItemList(forFolderAt: CloudPath("/Directory 1"), withPageToken: nil) }
			await held.wait()
			let result = try await releasingOnError(lookup, by: released) {
				try await fixture.decorator.cleanupMoveSource(receipt)
			}
			#expect(result == .resolved)
			released.fulfill()
			await #expect(throws: CloudProviderError.itemNotFound) { try await cancellingValue(of: lookup) }
			#expect(try fixture.dirIdCache.get(CloudPath("/Directory 1")) == nil)
		}

		/// After the move, the reference of the target's parent `Directory 1` names the moved directory, so the recorded ancestor link no longer holds and the target isn't reachable from the root.
		@Test(arguments: VaultTestFormat.allCases)
		func cleanupWithMovedTargetAncestorStaysUnresolved(format: VaultTestFormat) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format, from: "/Directory 3 (Long)", to: "/Directory 1/Directory 4 (Long)")
			#expect(receipt.targetAncestors.count == 1)
			try await rewriteDirFile(of: receipt.targetAncestors[0].reference, to: "dir3-id", in: fixture, format: format)
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .unresolved)
			#expect(fixture.provider.files[format.dirFilePath(ofReference: receipt.sourceReference)] == Data("dir3-id".utf8))
		}

		/// The target's parent `Directory 3 (Long)` is cached, but its dir file is gone, which only the move's fresh read of the ancestors sees.
		@Test(arguments: VaultTestFormat.allCases)
		func hookedMoveIntoParentWithoutDirFileThrowsParentFolderDoesNotExist(format: VaultTestFormat) async throws {
			let fixture = try format.makeCommittingFixture()
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 3 (Long)"), dirId: Data("dir3-id".utf8))
			try await fixture.provider.deleteFile(at: CloudPath(directory3DirFile(format: format)))
			let recorder = ReceiptRecorder()
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await fixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 3 (Long)/Directory 2"), onCommit: recorder.onCommit) }
			#expect(recorder.recorded.isEmpty)
			#expect(fixture.provider.moved.isEmpty)
		}

		/// The plain move reads no dir file of its own, also on a storage that takes part in move receipts.
		@Test(arguments: VaultTestFormat.allCases, Stacking.allCases)
		func plainMoveOverCommittingStorageSendsPlainMoveRequests(format: VaultTestFormat, stacking: Stacking) async throws {
			let plainFixture = try format.makeFixture(stacking: stacking)
			try await plainFixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 2"))
			let fixture = try format.makeCommittingFixture(stacking: stacking)
			try await fixture.decorator.moveFolder(from: CloudPath("/Directory 1"), to: CloudPath("/Directory 2"))
			#expect(fixture.provider.calls == plainFixture.provider.calls)
		}

		/// A shortened target, or one below a shortened ancestor, is reached through a name file, which a listing reads to restore the name.
		@Test(arguments: VaultTestFormat.allCases, ["/Directory 4 (Long)", "/Directory 3 (Long)/Directory 2"])
		func cleanupThroughShortenedNameDeletesLeftover(format: VaultTestFormat, target: String) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format, to: target)
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .resolved)
			#expect(fixture.provider.files[format.dirFilePath(ofReference: receipt.sourceReference)] == nil)
		}

		/// The name file of the shortened target, or of its shortened ancestor, no longer restores the name, so a listing can't reach the target.
		@Test(arguments: VaultTestFormat.allCases, ["/Directory 4 (Long)", "/Directory 3 (Long)/Directory 2"])
		func cleanupThroughBrokenShortenedNameStaysUnresolved(format: VaultTestFormat, target: String) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format, to: target)
			let nameFilePath = nameFilePath(of: receipt.targetAncestors.last?.reference ?? receipt.targetReference, format: format)
			try await fixture.provider.deleteFile(at: nameFilePath)
			_ = try await fixture.provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "other"), to: nameFilePath, mode: .createOnly)
			let deletedBefore = fixture.provider.deleted
			#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .unresolved)
			#expect(fixture.provider.deleted == deletedBefore)
		}

		/// A shortened target, or a shortened ancestor, that also holds a `contents.c9r` or `symlink.c9r` may list as a file or a symlink, so the cleanup stays unresolved. Such a target still names the moved directory, so it does so whatever the source names. One item per page puts `symlink.c9r` on a later page than `dir.c9r`, so every page is read.
		@Test(arguments: ["/Directory 4 (Long)", "/Directory 3 (Long)/Directory 2"], ["contents.c9r", "symlink.c9r"])
		func cleanupThroughShortenedNameWithOtherItemFileStaysUnresolved(target: String, itemFile: String) async throws {
			let format = VaultTestFormat.vf7
			for sourceDirId in ["dir1-id", nil, "other-id"] as [String?] where sourceDirId == "dir1-id" || target == "/Directory 4 (Long)" {
				let (fixture, receipt) = try await moveWithReceipt(format: format, to: target, maxPageSize: 1)
				let c9sPath = format.physicalPath(receipt.targetAncestors.last?.reference ?? receipt.targetReference)
				_ = try await fixture.provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "item"), to: CloudPath("\(c9sPath)/\(itemFile)"), mode: .createOnly)
				try await rewriteDirFile(of: receipt.sourceReference, to: sourceDirId, in: fixture, format: format)
				let deletedBefore = fixture.provider.deleted
				#expect(try await fixture.decorator.cleanupMoveSource(receipt) == .unresolved)
				#expect(fixture.provider.deleted == deletedBefore)
			}
		}

		/// A folder creation in the leftover, held while a cleanup removes the leftover, caches no path below it, which would reach the moved folder's directory.
		@Test(arguments: VaultTestFormat.allCases)
		func folderCreationRacingCleanupCachesNothing(format: VaultTestFormat) async throws {
			let (fixture, receipt) = try await moveWithReceipt(format: format)
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 1"), dirId: Data("dir1-id".utf8))
			let held = TestSignal("folder creation holds its reference's upload")
			let released = TestSignal("cleanup is done")
			fixture.provider.transferHook = CloudProviderMock.holdingFirstTransfer(held: held, released: released)
			let decorator = fixture.decorator
			let creation = Task { try await decorator.createFolder(at: CloudPath("/Directory 1/Directory 4 (Long)")) }
			await held.wait()
			let result = try await releasingOnError(creation, by: released) {
				try await fixture.decorator.cleanupMoveSource(receipt)
			}
			#expect(result == .resolved)
			released.fulfill()
			try await cancellingValue(of: creation)
			#expect(try fixture.dirIdCache.get(CloudPath("/Directory 1/Directory 4 (Long)")) == nil)
		}

		/// A folder creation in the leftover is held while a hooked move into it is refused for a parent that names the moved directory, which drops the leftover's path. The creation caches no path below the leftover, which the cleanup could no longer find.
		@Test(arguments: VaultTestFormat.allCases)
		func folderCreationRacingRefusedMoveCachesNothing(format: VaultTestFormat) async throws {
			let (fixture, _) = try await moveWithReceipt(format: format)
			try fixture.dirIdCache.addOrUpdate(CloudPath("/Directory 1"), dirId: Data("dir1-id".utf8))
			let held = TestSignal("folder creation holds its reference's upload")
			let released = TestSignal("move is refused")
			fixture.provider.transferHook = CloudProviderMock.holdingFirstTransfer(held: held, released: released)
			let decorator = fixture.decorator
			let creation = Task { try await decorator.createFolder(at: CloudPath("/Directory 1/Directory 4 (Long)")) }
			await held.wait()
			try await releasingOnError(creation, by: released) {
				let recorder = ReceiptRecorder()
				await #expect(throws: CloudProviderError.invalidPath) { try await decorator.moveFolder(from: CloudPath("/Directory 2"), to: CloudPath("/Directory 1/Directory 3 (Long)"), onCommit: recorder.onCommit) }
				#expect(recorder.recorded.isEmpty)
			}
			released.fulfill()
			try await cancellingValue(of: creation)
			#expect(try fixture.dirIdCache.get(CloudPath("/Directory 1/Directory 4 (Long)")) == nil)
		}

		// MARK: - Helpers

		/// Moves a folder through the hooked move of a fresh fixture and returns the receipt. By default, the move leaves its source behind, as S3 does after it was refused the delete.
		private func moveWithReceipt(format: VaultTestFormat, stacking: Stacking = .shortening, from source: String = "/Directory 1", to target: String = "/Directory 2", leavingSource: Bool = true, maxPageSize: Int = .max) async throws -> (CommittingVaultFixture, VaultMoveReceipt) {
			let base = format == .vf6 ? CloudProviderMock.vaultFormat6() : CloudProviderMock.vaultFormat7()
			let fixture = try format.makeCommittingFixture(provider: CloudProviderMock(folders: base.folders, files: base.files, maxPageSize: maxPageSize), stacking: stacking)
			if leavingSource {
				fixture.provider.mutationFailure = CloudProviderMock.failing(format.referenceMoveCall, with: CloudProviderError.moveCompletedWithSourceRemaining)
			}
			let recorder = ReceiptRecorder()
			do {
				try await fixture.decorator.moveFolder(from: CloudPath(source), to: CloudPath(target), onCommit: recorder.onCommit)
			} catch CloudProviderError.moveCompletedWithSourceRemaining where leavingSource {}
			fixture.provider.mutationFailure = nil
			return try (fixture, #require(recorder.recorded.first))
		}

		/// Replaces the dir file of a receipt's reference, or deletes it for `nil`.
		private func rewriteDirFile(of reference: [String], to dirId: String?, in fixture: CommittingVaultFixture, format: VaultTestFormat) async throws {
			let dirFile = CloudPath(format.dirFilePath(ofReference: reference))
			try await fixture.provider.deleteFile(at: dirFile)
			if let dirId {
				_ = try await fixture.provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: dirId), to: dirFile, mode: .createOnly)
			}
		}

		/// The vault mock of the format in which the dir file of `Directory 3 (Long)` names the directory of `Directory 1`.
		private func providerWhereDirectory3NamesDirectory1(format: VaultTestFormat) -> CloudProviderMock {
			let base = format == .vf6 ? CloudProviderMock.vaultFormat6() : CloudProviderMock.vaultFormat7()
			return CloudProviderMock(folders: base.folders, files: base.files.merging([directory3DirFile(format: format): Data("dir1-id".utf8)]) { $1 })
		}

		/// The path of the dir file of `Directory 3 (Long)` in the vault mock.
		private func directory3DirFile(format: VaultTestFormat) -> String {
			return format == .vf6 ? "\(root)/DL2XHF4PL5BKUCEJFIOEWB5JPAURMP3Y.lng" : "\(root)/\(VaultTestFormat.dir3C9SName)/dir.c9r"
		}

		/// The path of the name file of a receipt's shortened reference in the vault mock: VF6's under `m/`, VF7's `name.c9s`.
		private func nameFilePath(of reference: [String], format: VaultTestFormat) -> CloudPath {
			let name = reference[3]
			switch format {
			case .vf6:
				return VaultTestFormat.vaultPath.appendingPathComponent("m").appendingPathComponent(String(name.prefix(2))).appendingPathComponent(String(name.dropFirst(2).prefix(2))).appendingPathComponent(name)
			case .vf7:
				return CloudPath("\(format.physicalPath(reference))/name.c9s")
			}
		}
	}
}
