//
//  SFTPFileSystemFake.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import Foundation
@testable import CryptomatorCloudAccessSFTP

/// The refusal of a request with a status of the SFTP protocol.
struct SFTPRefusal: Error {
	let status: UInt32

	static let noSuchFile = SFTPRefusal(status: 2)
	static let permissionDenied = SFTPRefusal(status: 3)
	static let failure = SFTPRefusal(status: 4)
	static let badMessage = SFTPRefusal(status: 5)
}

/// An item, which an open handle keeps even if another item takes its name.
final class SFTPNodeFake {
	enum Content {
		case file(Data)
		case folder
		case link(String)
	}

	var content: Content
	var modificationTime: UInt32
	var permissions: UInt32
	/// The size that the server reports instead of the real one.
	var reportedSize: UInt64?

	init(_ content: Content, modificationTime: UInt32, permissions: UInt32) {
		self.content = content
		self.modificationTime = modificationTime
		self.permissions = permissions
	}

	var data: Data? {
		guard case let .file(data) = content else {
			return nil
		}
		return data
	}

	var isFolder: Bool {
		if case .folder = content {
			return true
		}
		return false
	}

	var attributes: SFTPAttributes {
		switch content {
		case let .file(data):
			return SFTPAttributes(size: reportedSize ?? UInt64(data.count), permissions: UInt32(S_IFREG) | permissions, modificationTime: modificationTime)
		case .folder:
			return SFTPAttributes(size: 64, permissions: UInt32(S_IFDIR) | permissions, modificationTime: modificationTime)
		case let .link(target):
			return SFTPAttributes(size: UInt64(target.utf8.count), permissions: UInt32(S_IFLNK) | permissions, modificationTime: modificationTime)
		}
	}
}

/// The files of a server, which answers like OpenSSH 10.5 was measured to answer.
struct SFTPFileSystemFake {
	/// The items by the bytes of their absolute paths, because a name can be no valid UTF-8.
	var nodes: [[UInt8]: SFTPNodeFake] = [Array("/".utf8): SFTPNodeFake(.folder, modificationTime: 1, permissions: 0o755)]
	/// The seconds since 1970 that new and changed items get as their date.
	var time: UInt32 = 1000
	var isFull = false
	/// The items that can't be deleted, created or renamed, by the bytes of their paths.
	var protectedPaths = Set<[UInt8]>()

	// MARK: - Setup

	mutating func addFile(_ path: String, _ content: String = "content", time: UInt32? = nil) {
		addNode(Array(path.utf8), .file(Data(content.utf8)), time: time)
	}

	mutating func addFolder(_ path: String) {
		addNode(Array(path.utf8), .folder)
	}

	mutating func addLink(_ path: String, to target: String) {
		addNode(Array(path.utf8), .link(target))
	}

	mutating func addNode(_ path: [UInt8], _ content: SFTPNodeFake.Content, time: UInt32? = nil) {
		nodes[path] = SFTPNodeFake(content, modificationTime: time ?? self.time, permissions: 0o644)
	}

	/// Removes the temporary files of uploads from all folders.
	mutating func removeTemporaryFiles() {
		nodes = nodes.filter { node in
			!TemporaryUploadName.matches(SFTPFileSystemFake.text(node.key.split(separator: slash).last ?? []))
		}
	}

	/// Removes the item and everything below it.
	mutating func remove(_ path: String) {
		let path = Array(path.utf8)
		nodes = nodes.filter { $0.key != path && !$0.key.starts(with: path + [slash]) }
	}

	/// The bytes as text, or a description of them if they are no valid UTF-8.
	static func text(_ bytes: some Sequence<UInt8>) -> String {
		return String(bytes: bytes, encoding: .utf8) ?? "\(Array(bytes))"
	}

	/// The contents of all files.
	var contents: Set<String> {
		return Set(nodes.values.compactMap(\.data).map { SFTPFileSystemFake.text($0) })
	}

	func content(_ path: String) -> String? {
		return nodes[Array(path.utf8)]?.data.map { SFTPFileSystemFake.text($0) }
	}

	/// All paths below the folder in order, with the names of temporary files replaced by `TEMP`.
	func paths(below folder: String = "/home") -> [String] {
		return nodes.keys.filter { $0.starts(with: Array(folder.utf8) + [slash]) }.map { path in
			SFTPFileSystemFake.text(path).split(separator: "/", omittingEmptySubsequences: false).map { TemporaryUploadName.matches(String($0)) ? "TEMP" : String($0) }.joined(separator: "/")
		}.sorted()
	}

	// MARK: - Requests

	func node(at path: [UInt8], followsLink: Bool) throws -> SFTPNodeFake {
		guard let node = try nodes[resolve(path, followsLast: followsLink)] else {
			throw SFTPRefusal.noSuchFile
		}
		return node
	}

	/// Returns the path without links. The last component is only followed on request, and it can be missing.
	func resolve(_ path: [UInt8], followsLast: Bool) throws -> [UInt8] {
		return try resolve(path, followsLast: followsLast, depth: 0)
	}

	private func resolve(_ path: [UInt8], followsLast: Bool, depth: Int) throws -> [UInt8] {
		guard depth < 20 else {
			throw SFTPRefusal.noSuchFile
		}
		var resolved = [UInt8]()
		let components = path.split(separator: slash)
		for (index, component) in components.enumerated() {
			guard index == 0 || nodes[resolved]?.isFolder == true else {
				throw SFTPRefusal.noSuchFile
			}
			if component.elementsEqual("..".utf8) {
				resolved = Array(resolved[..<(resolved.lastIndex(of: slash) ?? 0)])
				continue
			}
			resolved += [slash] + component
			if case let .link(target)? = nodes[resolved]?.content, followsLast || index < components.count - 1 {
				let parent = resolved.dropLast(component.count)
				let targetPath = target.hasPrefix("/") ? Array(target.utf8) : parent + Array(target.utf8)
				resolved = try resolve(targetPath, followsLast: true, depth: depth + 1)
			}
		}
		return resolved.isEmpty ? [slash] : resolved
	}

	mutating func create(_ content: SFTPNodeFake.Content, at path: [UInt8], permissions: UInt32) throws -> SFTPNodeFake {
		let path = try freePath(path)
		guard !isFull else {
			throw SFTPRefusal.failure
		}
		let node = SFTPNodeFake(content, modificationTime: time, permissions: permissions)
		nodes[path] = node
		return node
	}

	mutating func write(_ data: Data, at offset: Int, to node: SFTPNodeFake) throws {
		guard !isFull, var content = node.data else {
			throw SFTPRefusal.failure
		}
		if content.count < offset + data.count {
			content.append(Data(count: offset + data.count - content.count))
		}
		content.replaceSubrange(offset ..< offset + data.count, with: data)
		node.content = .file(content)
		node.modificationTime = time
	}

	func entries(ofFolderAt path: [UInt8]) -> [SFTPFolderEntry] {
		let prefix = path == [slash] ? path : path + [slash]
		let children = nodes.keys.filter { $0 != path && $0.starts(with: prefix) && !$0.dropFirst(prefix.count).contains(slash) }
		let names = children.map { Array($0.dropFirst(prefix.count)) }.sorted { $0.lexicographicallyPrecedes($1) }
		let references = [".", ".."].map { SFTPFolderEntry(name: Array($0.utf8), attributes: SFTPNodeFake(.folder, modificationTime: 1, permissions: 0o755).attributes) }
		return references + names.compactMap { name in
			nodes[prefix + name].map { SFTPFolderEntry(name: name, attributes: $0.attributes) }
		}
	}

	mutating func removeFile(at path: [UInt8]) throws {
		let path = try resolve(path, followsLast: false)
		guard let node = nodes[path] else {
			throw SFTPRefusal.noSuchFile
		}
		guard !node.isFolder, !protectedPaths.contains(path) else {
			throw SFTPRefusal.permissionDenied
		}
		nodes[path] = nil
	}

	mutating func removeFolder(at path: [UInt8]) throws {
		let path = try resolve(path, followsLast: false)
		// The server answers a file and a link like a missing item.
		guard nodes[path]?.isFolder == true else {
			throw SFTPRefusal.noSuchFile
		}
		guard !protectedPaths.contains(path) else {
			throw SFTPRefusal.permissionDenied
		}
		guard !hasItems(below: path) else {
			throw SFTPRefusal.failure
		}
		nodes[path] = nil
	}

	mutating func rename(_ source: [UInt8], to target: [UInt8]) throws {
		let source = try existingPath(source)
		guard !target.starts(with: source + [slash]) else {
			throw SFTPRefusal.badMessage
		}
		try move(source, to: freePath(target))
	}

	/// The first half of a plain rename of a file, after which it has both names.
	mutating func link(_ source: [UInt8], to target: [UInt8]) throws {
		try nodes[freePath(target)] = try nodes[existingPath(source)]
	}

	/// The second half of a plain rename of a file. If the old name is gone, the server removes the new one, whatever it is by now.
	mutating func finishRename(_ source: [UInt8], to target: [UInt8]) {
		if nodes.removeValue(forKey: source) == nil {
			nodes[target] = nil
		}
	}

	/// A one-step rename, which replaces a file, a link or an empty folder.
	mutating func replace(_ target: [UInt8], with source: [UInt8]) throws {
		let source = try existingPath(source)
		let target = try resolve(target, followsLast: false)
		try checkParent(of: target)
		if let node = nodes[target], node.isFolder {
			guard nodes[source]?.isFolder == true, !hasItems(below: target) else {
				throw SFTPRefusal.failure
			}
		}
		guard !protectedPaths.contains(target) else {
			throw SFTPRefusal.permissionDenied
		}
		nodes[target] = nil
		move(source, to: target)
	}

	private mutating func move(_ source: [UInt8], to target: [UInt8]) {
		for (path, node) in nodes where path == source || path.starts(with: source + [slash]) {
			nodes[path] = nil
			nodes[target + path.dropFirst(source.count)] = node
		}
	}

	private func existingPath(_ path: [UInt8]) throws -> [UInt8] {
		let path = try resolve(path, followsLast: false)
		guard nodes[path] != nil else {
			throw SFTPRefusal.noSuchFile
		}
		guard !protectedPaths.contains(path) else {
			throw SFTPRefusal.permissionDenied
		}
		return path
	}

	private func freePath(_ path: [UInt8]) throws -> [UInt8] {
		let path = try resolve(path, followsLast: false)
		try checkParent(of: path)
		guard !protectedPaths.contains(path) else {
			throw SFTPRefusal.permissionDenied
		}
		guard nodes[path] == nil else {
			throw SFTPRefusal.failure
		}
		return path
	}

	private func checkParent(of path: [UInt8]) throws {
		let parent = path.lastIndex(of: slash).map { Array(path[..<$0]) } ?? []
		guard nodes[parent.isEmpty ? [slash] : parent]?.isFolder == true else {
			throw SFTPRefusal.noSuchFile
		}
	}

	private func hasItems(below path: [UInt8]) -> Bool {
		return nodes.keys.contains { $0.starts(with: path + [slash]) }
	}
}

private let slash = UInt8(ascii: "/")
