//
//  SFTPUploadRandomTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore
@testable import CryptomatorCloudAccessSFTP

extension UnitTests {
	final class SFTPUploadRandomTests {
		private static let runCount = 2000
		private let temporaryDirectoryURL: URL

		init() throws {
			self.temporaryDirectoryURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: temporaryDirectoryURL)
		}

		/// Uploads a file again and again while the commit's requests get lost, run late, are cut in half or refused, and while another client changes the folder. The runs are the same each time, so a failure can be repeated.
		@Test
		func commitKeepsItsPromises() async throws {
			let localURL = try makeLocalFile(in: temporaryDirectoryURL, content: UploadRun.newContent)
			let server = SFTPServerFake()
			let provider = try server.makeProvider()
			var random = SplitMix64(state: 11)
			var outcomes = [UploadOutcome: Int]()
			var falseSuccessCount = 0
			var movedAsideCount = 0
			for index in 0 ..< SFTPUploadRandomTests.runCount {
				let run = UploadRun(random: SplitMix64(state: random.next()))
				server.withState { run.prepare(&$0) }
				let outcome: UploadOutcome
				do {
					_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: run.mode, progress: nil, onTaskCreation: nil)
					outcome = .success
				} catch CloudProviderError.itemAlreadyExists {
					outcome = .itemAlreadyExists
				} catch CloudProviderError.noInternetConnection {
					outcome = .noInternetConnection
				} catch {
					outcome = .refused
				}
				server.withState { run.stopFaults(&$0) }
				server.finishLateActions()
				outcomes[outcome, default: 0] += 1
				if outcome == .success, !run.wasPlaced {
					falseSuccessCount += 1
				}
				if run.wasOtherVersionMovedAside {
					movedAsideCount += 1
				}
				let violations = run.violations(outcome, server.files)
				#expect(violations.isEmpty, "Run \(index), \(outcome): \(violations)")
				// After a loss, the upload only looks. It may delete the temporary file only if the loss hit the last look, before any rename was sent.
				let logAfterLoss = server.operationLog(afterConnectionWith: "close")
				let isLossOfLastLook = run.mode.expectedVersion != nil && server.log(startingWith: "rename").isEmpty && server.log(startingWith: "replace").isEmpty
				#expect(logAfterLoss.allSatisfy { $0.hasPrefix("lstat") || isLossOfLastLook && $0 == "removeFile /home/TEMP" }, "Run \(index): \(logAfterLoss)")
				server.clearLog()
			}
			// Every outcome must have been met often enough to say something.
			#expect(outcomes.count == 4 && outcomes.values.allSatisfy { $0 > 30 }, "\(outcomes)")
			#expect(falseSuccessCount < 10)
			#expect(movedAsideCount > 10, "\(movedAsideCount)")
			#expect(server.leaks.isEmpty)
		}
	}
}

private enum UploadOutcome {
	case success
	case itemAlreadyExists
	case noInternetConnection
	case refused
}

/// One upload with its random faults, and what happened meanwhile. Only the server uses it while the upload runs.
private final class UploadRun: @unchecked Sendable {
	static let target = "/home/file"
	static let newContent = "new content"
	/// As long as the new content.
	static let similarOldContent = "old content"

	let mode: CloudUploadMode
	private let supportsReplace: Bool
	private let oldContent: String?
	private let oldTime: UInt32
	private let lossRate: Double
	private let refusalRate: Double
	private let otherClientRate: Double
	private var random: SplitMix64
	private var isCommitting = false
	private(set) var wasPlaced = false
	private var didOtherClientAct = false
	private var wasTemporaryFileDeleted = false
	private var lackedACompleteVersion = false
	private var lastTargetContent: String?
	private var replacedAnotherFile = false
	/// The contents of the files that weren't the expected version after the last request. The upload can notice them, so it must not destroy them.
	private var otherVersions = Set<Data>()
	private var isAfterOtherClient = false
	private var destroyedAnotherVersion = false
	/// Whether the swap moved a file aside that another client had saved right before.
	private(set) var wasOtherVersionMovedAside = false

	init(random: SplitMix64) {
		var random = random
		let replacesExisting = Double.random(in: 0 ..< 1, using: &random) < 0.7
		self.supportsReplace = Bool.random(using: &random)
		let looksLikeNew = Bool.random(using: &random)
		self.oldTime = looksLikeNew ? SFTPFileSystemFake().time : 500
		let hasOldFile = replacesExisting && Double.random(in: 0 ..< 1, using: &random) < 0.85
		self.oldContent = hasOldFile ? (looksLikeNew ? UploadRun.similarOldContent : "old") : nil
		self.lossRate = [0, 0.1, 0.3, 0.5].randomElement(using: &random) ?? 0
		self.refusalRate = [0, 0, 0, 0.2].randomElement(using: &random) ?? 0
		self.otherClientRate = [0, 0, 0.2, 0.4].randomElement(using: &random) ?? 0
		let namesVersion = Bool.random(using: &random)
		self.random = random
		if let oldContent, namesVersion, let version = SFTPNodeFake(.file(Data(oldContent.utf8)), modificationTime: oldTime, permissions: 0).attributes.version {
			self.mode = .replaceVersion(version)
		} else {
			self.mode = replacesExisting ? .replace : .createOnly
		}
	}

	func prepare(_ state: inout SFTPServerFake.State) {
		state.files = SFTPFileSystemFake()
		state.files.addFolder("/home")
		if let oldContent {
			state.files.addFile(UploadRun.target, oldContent, time: oldTime)
		}
		state.supportsReplace = supportsReplace
		state.chooseFault = { self.chooseFault(for: $0) }
		state.didRun = { self.observe($0) }
	}

	func stopFaults(_ state: inout SFTPServerFake.State) {
		state.chooseFault = nil
	}

	private func chooseFault(for request: String) -> SFTPFault? {
		// The temporary file is complete once it is closed.
		if request.hasPrefix("close /home/.cryptomator") {
			isCommitting = true
			return chooseOtherClientFault(rate: otherClientRate)
		}
		if request.hasPrefix("rename \(UploadRun.target) "), let fault = chooseOtherClientFault(rate: 0.5) {
			return fault
		}
		guard isCommitting, ["rename", "replace", "lstat", "removeFile"].contains(where: request.hasPrefix) else {
			return nil
		}
		let value = Double.random(in: 0 ..< 1, using: &random)
		if value < lossRate {
			return [SFTPFault.cutBefore, .cutAfter, .runAfterReconnect, .cutInMiddleOfRename].randomElement(using: &random)
		}
		if value < lossRate + refusalRate {
			return .refuse(Bool.random(using: &random) ? 3 : 4)
		}
		if value < lossRate + refusalRate + otherClientRate {
			return .otherClient(makeOtherClientAction())
		}
		return nil
	}

	/// Lets another client act before a request after which an upload that replaces a version still looks at the file.
	private func chooseOtherClientFault(rate: Double) -> SFTPFault? {
		guard mode.expectedVersion != nil, Double.random(in: 0 ..< 1, using: &random) < rate else {
			return nil
		}
		return .otherClient(makeOtherClientAction())
	}

	private func makeOtherClientAction() -> @Sendable (inout SFTPFileSystemFake) -> Void {
		let choice = Int.random(in: 0 ..< 6, using: &random)
		return { files in
			self.didOtherClientAct = true
			self.isAfterOtherClient = true
			switch choice {
			case 0:
				files.remove(UploadRun.target)
				files.addFile(UploadRun.target, "other content")
			case 1:
				files.remove(UploadRun.target)
				files.addFile(UploadRun.target, "by a second")
			case 2:
				files.remove(UploadRun.target)
			case 3 where files.nodes[Array(UploadRun.target.utf8)] == nil:
				files.addFolder(UploadRun.target)
			case 4:
				self.wasTemporaryFileDeleted = true
				files.removeTemporaryFiles()
			default:
				self.wasTemporaryFileDeleted = true
				files.remove("/home")
			}
		}
	}

	private func observe(_ files: SFTPFileSystemFake) {
		let targetContent = files.content(UploadRun.target)
		observeOtherVersions(files)
		wasPlaced = wasPlaced || targetContent == UploadRun.newContent
		if mode == .createOnly, let lastTargetContent, lastTargetContent != UploadRun.newContent, targetContent == UploadRun.newContent {
			replacedAnotherFile = true
		}
		lastTargetContent = targetContent
		if isCommitting, !didOtherClientAct, oldContent != nil, !hasCompleteVersion(files) {
			lackedACompleteVersion = true
		}
	}

	private func observeOtherVersions(_ files: SFTPFileSystemFake) {
		guard let expectedVersion = mode.expectedVersion, isCommitting else {
			return
		}
		let versions = Set(files.nodes.values.filter { $0.attributes.version != expectedVersion }.compactMap(\.data))
		if isAfterOtherClient {
			// What it just saved can be replaced by the request that follows at once, which no look can prevent.
			otherVersions.formIntersection(versions)
			isAfterOtherClient = false
			return
		}
		destroyedAnotherVersion = destroyedAnotherVersion || !otherVersions.subtracting([Data(UploadRun.newContent.utf8)]).isSubset(of: versions)
		otherVersions = versions
		wasOtherVersionMovedAside = wasOtherVersionMovedAside || files.nodes.contains { path, node in
			path != Array(UploadRun.target.utf8) && node.attributes.version != expectedVersion && node.data != nil && node.data != Data(UploadRun.newContent.utf8)
		}
	}

	private func hasCompleteVersion(_ files: SFTPFileSystemFake) -> Bool {
		let contents = files.contents
		return contents.contains(UploadRun.newContent) || oldContent.map(contents.contains) == true
	}

	func violations(_ outcome: UploadOutcome, _ files: SFTPFileSystemFake) -> [String] {
		var violations = [String]()
		let content = files.content(UploadRun.target)
		if outcome == .success, !wasPlaced, !wasTemporaryFileDeleted {
			violations.append("success without the file in place")
		}
		if outcome == .itemAlreadyExists, wasPlaced {
			violations.append("its own file was reported as existing")
		}
		if lackedACompleteVersion {
			violations.append("a moment without a complete version")
		}
		if replacedAnotherFile {
			violations.append("another client's file was replaced without being asked to")
		}
		if destroyedAnotherVersion {
			violations.append("another version was destroyed, although the upload could notice it")
		}
		guard !didOtherClientAct else {
			return violations
		}
		if outcome == .success, content != UploadRun.newContent {
			violations.append("success, but the target holds \(content ?? "nothing")")
		}
		if outcome == .refused || outcome == .itemAlreadyExists, let oldContent, !files.nodes.values.contains(where: { $0.data == Data(oldContent.utf8) }) {
			violations.append("a refusal, but the old file is gone")
		}
		return violations
	}
}
