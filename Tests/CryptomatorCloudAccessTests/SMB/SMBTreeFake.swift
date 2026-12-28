//
//  SMBTreeFake.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
@testable import CryptomatorCloudAccessCore

/// A file, a folder or a link of `SMBServerFake`.
final class SMBNodeFake {
	enum Kind: Equatable {
		case file
		case folder
		/// A link to another item, which only the profile of Apple's server shows as one.
		case link
	}

	let kind: Kind
	var name: String
	var number: UInt64
	var content = Data()
	var lastWriteTime: UInt64
	var changeTime: UInt64
	var children = [SMBNodeFake]()
	var linkTarget: SMBNodeFake?
	weak var parent: SMBNodeFake?
	var handles = [SMBHandleFake]()
	var isMarkedForDeletion = false

	init(kind: Kind, name: String, number: UInt64, time: UInt64) {
		self.kind = kind
		self.name = name
		self.number = number
		self.lastWriteTime = time
		self.changeTime = time
	}

	var path: String {
		guard let parent else {
			return ""
		}
		return parent.parent == nil ? name : parent.path + "\\" + name
	}

	var isOpenBelow: Bool {
		return children.contains { !$0.handles.isEmpty || $0.isOpenBelow }
	}
}

/// An item that a client has open.
final class SMBHandleFake {
	let id: UInt64
	let node: SMBNodeFake
	let options: SMBOpenOptions
	/// The number of entries that the client has listed, the folder itself and its parent included.
	var listedCount = 0

	init(id: UInt64, node: SMBNodeFake, options: SMBOpenOptions) {
		self.id = id
		self.node = node
		self.options = options
	}
}

/// The files of `SMBServerFake`, with the answers of the two servers that the profiles name. `SMBServerFake.lock` guards it.
final class SMBTreeFake {
	private(set) var root: SMBNodeFake
	/// The number that new items get instead of one of their own, as on a file system without numbers (0) or one that reuses them.
	var fixedNumber: UInt64?
	/// What the server answers to a client that wants to delete or rename the item at the path. A share that hides what the user may not access answers `objectNameNotFound`.
	var deletionRefusals = [String: SMBStatus]()

	private let profile: SMBServerProfile
	private var lastNumber: UInt64 = 100
	private var lastHandleID: UInt64 = 0
	private var time: UInt64 = 133_000_000_000_000_000

	init(profile: SMBServerProfile) {
		self.profile = profile
		self.root = SMBNodeFake(kind: .folder, name: "", number: 1, time: 133_000_000_000_000_000)
	}

	// MARK: - Direct Access

	/// The paths of all items, folders with a backslash at their end.
	var paths: [String] {
		return paths(below: root).sorted()
	}

	/// The paths of the items that a client has open, once per handle.
	var openPaths: [String] {
		return openPaths(at: root)
	}

	@discardableResult
	func addFile(_ path: String, _ content: String = "content") -> SMBNodeFake {
		return addFile(path, data: Data(content.utf8))
	}

	@discardableResult
	func addFile(_ path: String, data: Data) -> SMBNodeFake {
		let node = add(.file, path)
		node.content = data
		return node
	}

	@discardableResult
	func addFolder(_ path: String) -> SMBNodeFake {
		return add(.folder, path)
	}

	@discardableResult
	func addLink(_ path: String, to targetPath: String) -> SMBNodeFake {
		let node = add(.link, path)
		node.linkTarget = self.node(at: targetPath)
		return node
	}

	func node(at path: String) -> SMBNodeFake? {
		return components(of: path).reduce(root) { node, name in node?.children.first { $0.name == name } }
	}

	func content(at path: String) -> String? {
		return node(at: path).flatMap { String(bytes: $0.content, encoding: .utf8) }
	}

	func remove(_ path: String) {
		node(at: path).map(detach)
	}

	/// Changes the file as another client does that writes it in place.
	func modify(_ path: String, _ content: String) {
		guard let node = node(at: path) else {
			return
		}
		node.content = Data(content.utf8)
		touch(node)
	}

	/// Opens an item on behalf of another client, which keeps it open.
	@discardableResult
	func openForOtherClient(_ path: String, sharing: SMBOpenOptions.Sharing = .all) -> SMBHandleFake? {
		return try? open(path, SMBOpenOptions(access: .readData, sharing: sharing)).get()
	}

	func touch(_ node: SMBNodeFake) {
		node.lastWriteTime = nextTime()
		node.changeTime = node.lastWriteTime
	}

	func nextTime() -> UInt64 {
		time += 10_000_000
		return time
	}

	// MARK: - Requests

	func open(_ path: String, _ options: SMBOpenOptions) -> Result<SMBHandleFake, SMBFailure> {
		let isFolderCreation = options.createOptions.contains(.directory)
		return parentAndName(of: path).flatMap { parent, name in
			guard let node = name.isEmpty ? root : child(of: parent, named: name) else {
				guard options.disposition == .create else {
					return .failure(.init(.objectNameNotFound))
				}
				let node = makeNode(isFolderCreation ? .folder : .file, name: name)
				insert(node, into: parent)
				return .success(addHandle(to: node, options))
			}
			if node.kind == .link, options.disposition == .open {
				if let result = openLink(node, options) {
					return result
				}
			}
			if node.isMarkedForDeletion {
				let isCollision = options.disposition == .create && !(profile == .apple && isFolderCreation)
				return .failure(.init(isCollision ? .objectNameCollision : .deletePending))
			}
			if options.disposition == .create {
				return .failure(.init(node.kind == .folder && !isFolderCreation ? .fileIsADirectory : .objectNameCollision))
			}
			if options.access.contains(.delete), let refusal = deletionRefusals[node.path] {
				return .failure(.init(refusal))
			}
			if options.createOptions.contains(.directory), node.kind == .file {
				return .failure(.init(.notADirectory))
			}
			if options.createOptions.contains(.nonDirectory), node.kind == .folder {
				return .failure(.init(.fileIsADirectory))
			}
			guard node.handles.allSatisfy({ isCompatible($0.options, with: options) && isCompatible(options, with: $0.options) }) else {
				return .failure(.init(.sharingViolation))
			}
			return .success(addHandle(to: node, options))
		}
	}

	/// Returns `nil` if the link itself is opened. Apple's server never follows a link. Samba follows it unless the client asks for the link itself, and then doesn't let the client read it. If the target is missing, Samba answers both cases as if the link were missing.
	private func openLink(_ link: SMBNodeFake, _ options: SMBOpenOptions) -> Result<SMBHandleFake, SMBFailure>? {
		let isOpenedItself = options.createOptions.contains(.openReparsePoint)
		guard profile == .samba else {
			return isOpenedItself ? nil : .failure(.init(.stoppedOnSymlink))
		}
		if isOpenedItself, !options.access.contains(.readData) {
			return nil
		}
		guard let target = link.linkTarget else {
			return .failure(.init(.objectNameNotFound))
		}
		if isOpenedItself {
			return .failure(.init(.accessDenied))
		}
		return .success(addHandle(to: target, options))
	}

	func close(_ handle: SMBHandleFake) {
		let node = handle.node
		node.handles.removeAll { $0 === handle }
		if node.isMarkedForDeletion, node.handles.isEmpty {
			detach(node)
		}
	}

	func setDeletionMark(_ isMarked: Bool, _ handle: SMBHandleFake) -> SMBStatus {
		guard handle.options.access.contains(.delete) else {
			return .accessDenied
		}
		if profile == .samba, handle.node.kind == .link {
			// The link stays, although the server confirms its deletion.
			return handle.node.linkTarget == nil ? .objectNameNotFound : .success
		}
		if isMarked, !handle.node.children.isEmpty {
			return .directoryNotEmpty
		}
		handle.node.isMarkedForDeletion = isMarked
		return .success
	}

	func rename(_ handle: SMBHandleFake, to path: String, replaceExisting: Bool) -> SMBStatus {
		let node = handle.node
		guard handle.options.access.contains(.delete) else {
			return .accessDenied
		}
		let parent: SMBNodeFake
		let name: String
		switch parentAndName(of: path) {
		case let .success(result):
			(parent, name) = result
		case let .failure(failure):
			return profile == .apple && failure.status == .objectNameNotFound ? SMBServerFake.invalidParameter : failure.status
		}
		if sequence(first: parent, next: \.parent).contains(where: { $0 === node }) {
			return profile == .apple ? SMBServerFake.invalidParameter : .accessDenied
		}
		if node.isOpenBelow {
			return .accessDenied
		}
		if let target = child(of: parent, named: name), target !== node {
			let status = replace(target, by: node, isAllowed: replaceExisting)
			guard status == .success else {
				return status
			}
		}
		// The item's handles stay valid, because they refer to the item itself.
		node.parent?.children.removeAll { $0 === node }
		node.name = name
		node.changeTime = nextTime()
		insert(node, into: parent)
		return .success
	}

	func write(_ data: Data, at offset: Int, to handle: SMBHandleFake) {
		let node = handle.node
		if node.content.count < offset + data.count {
			node.content.append(Data(count: offset + data.count - node.content.count))
		}
		node.content.replaceSubrange(offset ..< offset + data.count, with: data)
		touch(node)
	}

	// MARK: - Helpers

	private func replace(_ target: SMBNodeFake, by node: SMBNodeFake, isAllowed: Bool) -> SMBStatus {
		guard isAllowed else {
			return .objectNameCollision
		}
		if target.kind == .folder {
			guard node.kind == .folder, target.children.isEmpty else {
				return profile == .apple && node.kind != .folder ? .fileIsADirectory : .objectNameCollision
			}
		}
		if profile == .samba, !target.handles.isEmpty {
			return .accessDenied
		}
		detach(target)
		return .success
	}

	private func isCompatible(_ options: SMBOpenOptions, with other: SMBOpenOptions) -> Bool {
		let needed: [(SMBOpenOptions.Access, SMBOpenOptions.Sharing)] = [(.readData, .read), (.writeData, .write), (.delete, .delete)]
		let sharedAccess: SMBOpenOptions.Access = [.readData, .writeData, .delete]
		guard !options.access.isDisjoint(with: sharedAccess), !other.access.isDisjoint(with: sharedAccess) else {
			return true
		}
		return needed.allSatisfy { !options.access.contains($0.0) || other.sharing.contains($0.1) }
	}

	private func parentAndName(of path: String) -> Result<(SMBNodeFake, String), SMBFailure> {
		var names = components(of: path)
		let name = names.popLast() ?? ""
		var parent = root
		for name in names {
			guard let node = child(of: parent, named: name) else {
				return .failure(.init(profile == .apple ? .objectNameNotFound : .objectPathNotFound))
			}
			if node.kind == .link, profile == .apple {
				return .failure(.init(.stoppedOnSymlink))
			}
			parent = node.linkTarget ?? node
			guard parent.kind == .folder else {
				return .failure(.init(profile == .apple ? .notADirectory : .objectPathNotFound))
			}
		}
		if parent.isMarkedForDeletion {
			return .failure(.init(.deletePending))
		}
		return .success((parent, name))
	}

	private func child(of parent: SMBNodeFake, named name: String) -> SMBNodeFake? {
		return parent.children.first { $0.name.lowercased() == name.lowercased() }
	}

	private func components(of path: String) -> [String] {
		return path.segments(separatedBy: "\\").filter { !$0.isEmpty }
	}

	private func add(_ kind: SMBNodeFake.Kind, _ path: String) -> SMBNodeFake {
		var parent = root
		var names = components(of: path)
		let name = names.removeLast()
		for name in names {
			parent = child(of: parent, named: name) ?? {
				let folder = makeNode(.folder, name: name)
				insert(folder, into: parent)
				return folder
			}()
		}
		child(of: parent, named: name).map(detach)
		let node = makeNode(kind, name: name)
		insert(node, into: parent)
		return node
	}

	private func makeNode(_ kind: SMBNodeFake.Kind, name: String) -> SMBNodeFake {
		lastNumber += 1
		return SMBNodeFake(kind: kind, name: name, number: fixedNumber ?? lastNumber, time: nextTime())
	}

	/// Like a file system, it changes the date of a folder whose items change.
	private func insert(_ node: SMBNodeFake, into parent: SMBNodeFake) {
		touch(parent)
		node.parent = parent
		parent.children.append(node)
	}

	private func detach(_ node: SMBNodeFake) {
		node.parent.map(touch)
		node.parent?.children.removeAll { $0 === node }
		node.parent = nil
	}

	private func addHandle(to node: SMBNodeFake, _ options: SMBOpenOptions) -> SMBHandleFake {
		lastHandleID += 1
		let handle = SMBHandleFake(id: lastHandleID, node: node, options: options)
		node.handles.append(handle)
		return handle
	}

	private func paths(below node: SMBNodeFake) -> [String] {
		return node.children.flatMap { [$0.path + ($0.kind == .folder ? "\\" : "")] + paths(below: $0) }
	}

	private func openPaths(at node: SMBNodeFake) -> [String] {
		return node.handles.map { _ in node.path } + node.children.flatMap(openPaths)
	}
}

/// The error status with which a request fails.
struct SMBFailure: Error {
	let status: SMBStatus

	init(_ status: SMBStatus) {
		self.status = status
	}
}

extension SMBServerFake {
	static let invalidParameter = SMBStatus(rawValue: 0xC000_000D)

	/// Reads or changes the files while no request runs.
	func withTree<Value>(_ body: (SMBTreeFake) throws -> Value) rethrows -> Value {
		return try lock.withLock { try body(tree) }
	}

	var paths: [String] {
		return withTree(\.paths)
	}

	var openPaths: [String] {
		return withTree(\.openPaths)
	}

	func content(at path: String) -> String? {
		return withTree { $0.content(at: path) }
	}
}
