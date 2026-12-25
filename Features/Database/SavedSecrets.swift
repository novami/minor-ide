import CryptoKit
import Foundation
import MinorKeychain

/// Passwords of saved items in the Keychain. A project's items have accounts of their own,
/// so a project's `local.json` repeating the ID of another item never reaches its password.
/// Keychain calls can block (a system prompt), so they run off the main thread.
enum SavedSecrets {
	nonisolated private static let keychain = Keychain(service: "cz.novami.minor.ide")

	static func account(_ passwordID: String, in scope: SavedScope) -> String {
		guard case .project(let url) = scope else { return passwordID }
		let digest = SHA256.hash(data: Data(ProjectTrust.key(url).utf8))
		return "project." + digest.map { String(format: "%02x", $0) }.joined() + "." + passwordID
	}

	static func password(_ passwordID: String, in scope: SavedScope) async -> String? {
		try? await saved(passwordID, in: scope)
	}

	/// Nil when there is none, an error when the Keychain does not tell.
	static func saved(_ passwordID: String, in scope: SavedScope) async throws -> String? {
		let account = account(passwordID, in: scope)
		return try await Task.detached { try keychain.string(for: account) }.value
	}

	/// Stores `password` for `scope`, nil keeps the stored one, moving it along from `old`.
	static func store(_ password: String?, _ passwordID: String, in scope: SavedScope, from old: SavedScope?) async throws {
		let target = account(passwordID, in: scope)
		let source = old.map { account(passwordID, in: $0) }
		try await Task.detached {
			if let value = try password ?? source.flatMap({ $0 == target ? nil : try keychain.string(for: $0) }) {
				try keychain.set(value, for: target)
			}
		}.value
	}

	static func remove(_ passwordID: String, in scope: SavedScope) async throws {
		let account = account(passwordID, in: scope)
		try await Task.detached { try keychain.remove(account) }.value
	}
}
