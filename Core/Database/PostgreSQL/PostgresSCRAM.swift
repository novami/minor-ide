import CommonCrypto
import CryptoKit
import Foundation

/// The client side of `SCRAM-SHA-256` (RFC 5802 and 7677) without channel binding.
nonisolated struct PostgresSCRAM {
	static let mechanism = "SCRAM-SHA-256"
	/// More would keep the Mac busy for minutes.
	private static let maxIterations = 10_000_000

	private let password: String
	private let nonce: String
	private let firstBare: String
	/// What the server has to answer to prove it knows the password.
	private(set) var serverSignature: [UInt8]?

	/// The server ignores the user name here and takes that of the startup message.
	init(password: String, nonce: String = PostgresSCRAM.randomNonce(), user: String = "") {
		// The normalization of RFC 4013 as far as it matters for passwords in use.
		self.password = password.allSatisfy(\.isASCII) ? password : password.precomposedStringWithCompatibilityMapping
		self.nonce = nonce
		firstBare = "n=\(user),r=\(nonce)"
	}

	static func randomNonce() -> String {
		var generator = SystemRandomNumberGenerator()
		return Data((0..<18).map { _ in UInt8.random(in: .min ... .max, using: &generator) }).base64EncodedString()
	}

	var clientFirst: String { "n,," + firstBare }

	/// The proof of the password in answer to the first message of the server.
	mutating func clientFinal(serverFirst: String) throws -> String {
		let fields = Self.fields(serverFirst)
		guard let serverNonce = fields["r"], serverNonce.hasPrefix(nonce), serverNonce.count > nonce.count,
		      let salt = fields["s"].flatMap({ Data(base64Encoded: $0) }), !salt.isEmpty,
		      let iterations = fields["i"].flatMap({ Int($0) }), (1...Self.maxIterations).contains(iterations)
		else { throw ProtocolViolation() }
		let salted = SymmetricKey(data: try derive(salt: Array(salt), iterations: iterations))
		let clientKey = Self.sign("Client Key", salted)
		let withoutProof = "c=biws,r=" + serverNonce
		let message = [firstBare, serverFirst, withoutProof].joined(separator: ",")
		let signature = Self.sign(message, SymmetricKey(data: Array(SHA256.hash(data: clientKey))))
		serverSignature = Self.sign(message, SymmetricKey(data: Self.sign("Server Key", salted)))
		let proof = Data(zip(clientKey, signature).map { $0 ^ $1 }).base64EncodedString()
		return withoutProof + ",p=" + proof
	}

	/// Whether the last message of the server holds the right signature.
	func verifies(serverFinal: String) -> Bool {
		guard let serverSignature, let value = Self.fields(serverFinal)["v"] else { return false }
		return Data(base64Encoded: value) == Data(serverSignature)
	}

	private static func fields(_ message: String) -> [Character: String] {
		var fields: [Character: String] = [:]
		for part in message.split(separator: ",") where part.dropFirst().first == "=" {
			fields[part[part.startIndex]] = String(part.dropFirst(2))
		}
		return fields
	}

	private static func sign(_ text: String, _ key: SymmetricKey) -> [UInt8] {
		Array(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key))
	}

	/// PBKDF2 with HMAC-SHA-256.
	private func derive(salt: [UInt8], iterations: Int) throws -> [UInt8] {
		var key = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
		let status = CCKeyDerivationPBKDF(
			CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count, salt, salt.count,
			CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &key, key.count)
		guard status == kCCSuccess else { throw ProtocolViolation() }
		return key
	}
}
