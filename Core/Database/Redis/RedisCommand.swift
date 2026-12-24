import Foundation

/// Commands as they are typed for Redis: one on a line, arguments with the quoting of `redis-cli`.
nonisolated public enum RedisCommand {
	/// Lines with a command. Blank ones and those starting with `#` are left out.
	public static func ranges(in text: String) -> [Range<Int>] {
		let bytes = Array(text.utf8)
		var ranges: [Range<Int>] = [], start = 0
		while start < bytes.count {
			var end = bytes[start...].firstIndex(of: 0x0A) ?? bytes.count
			let next = end + 1
			while end > start, isSpace(bytes[end - 1]) { end -= 1 }
			var first = start
			while first < end, isSpace(bytes[first]) { first += 1 }
			if first < end, bytes[first] != UInt8(ascii: "#") { ranges.append(first..<end) }
			start = next
		}
		return ranges
	}

	/// The arguments of a line, nil when a quote is left open or something follows a closing one.
	public static func arguments(_ line: some Collection<UInt8>) -> [[UInt8]]? {
		let bytes = Array(line)
		var result: [[UInt8]] = [], i = 0
		while true {
			while i < bytes.count, isSpace(bytes[i]) { i += 1 }
			guard i < bytes.count else { return result }
			var word: [UInt8] = []
			while i < bytes.count, !isSpace(bytes[i]) {
				let quote = bytes[i]
				i += 1
				guard quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else {
					word.append(quote)
					continue
				}
				var isClosed = false
				while i < bytes.count {
					let byte = bytes[i]
					i += 1
					if byte == quote {
						isClosed = true
						break
					}
					guard byte == UInt8(ascii: "\\"), i < bytes.count else {
						word.append(byte)
						continue
					}
					let escaped = bytes[i]
					i += 1
					if quote == UInt8(ascii: "'") {
						// Only the quote itself is escaped here.
						word += escaped == quote ? [escaped] : [byte, escaped]
					} else if escaped == UInt8(ascii: "x"), i + 1 < bytes.count, let value = UInt8(String(decoding: bytes[i...i + 1], as: UTF8.self), radix: 16) {
						word.append(value)
						i += 2
					} else {
						word.append(escapes[escaped] ?? escaped)
					}
				}
				guard isClosed, i == bytes.count || isSpace(bytes[i]) else { return nil }
			}
			result.append(word)
		}
	}

	private static let escapes: [UInt8: UInt8] = [
		UInt8(ascii: "n"): 0x0A, UInt8(ascii: "r"): 0x0D, UInt8(ascii: "t"): 0x09, UInt8(ascii: "b"): 0x08, UInt8(ascii: "a"): 0x07,
	]

	/// One argument that `arguments` reads back as `bytes`, in quotes only when it needs them.
	public static func quoted(_ bytes: [UInt8]) -> String {
		if !bytes.isEmpty, bytes.allSatisfy({ $0 > 0x20 && $0 < 0x7F && !"\"'\\#".utf8.contains($0) }) { return String(decoding: bytes, as: UTF8.self) }
		let isText = String(validating: bytes, as: UTF8.self) != nil
		var result: [UInt8] = [UInt8(ascii: "\"")]
		for byte in bytes {
			if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") {
				result += [UInt8(ascii: "\\"), byte]
			} else if byte < 0x20 || byte == 0x7F || byte > 0x7F && !isText {
				result += Array(String(format: "\\x%02x", byte).utf8)
			} else {
				result.append(byte)
			}
		}
		return String(decoding: result + [UInt8(ascii: "\"")], as: UTF8.self)
	}

	private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }

	// MARK: Kinds of commands

	static func name(_ arguments: [[UInt8]]) -> String { arguments.first.map { String(decoding: $0, as: UTF8.self).uppercased() } ?? "" }

	/// The command with its subcommand, `CONFIG GET`.
	private static func full(_ arguments: [[UInt8]]) -> String { arguments.prefix(2).map { name([$0]) }.joined(separator: " ") }

	/// Whether it surely changes nothing: neither data nor the server. What is not known is refused,
	/// so are commands that write only with some option (`SORT … STORE`, `GETEX`).
	public static func isReadOnly(_ arguments: [[UInt8]]) -> Bool {
		reading.contains(name(arguments)) || readingWithSubcommand.contains(full(arguments))
	}

	/// Would turn the connection into a stream of messages or another protocol, which has no place in a table.
	static func isUnsupported(_ arguments: [[UInt8]]) -> Bool {
		["SUBSCRIBE", "PSUBSCRIBE", "SSUBSCRIBE", "MONITOR", "SYNC", "PSYNC", "HELLO", "RESET", "QUIT"].contains(name(arguments)) || full(arguments) == "CLIENT REPLY"
	}

	/// Whether it may hold a password, so the history must not keep it.
	public static func mayHoldSecret(_ text: String) -> Bool {
		text.contains(#/\b(auth|auth2|acl|hello|migrate|requirepass|masterauth|masteruser|tls-key-file-pass)\b/#.ignoresCase())
	}

	static let reading: Set<String> = [
		"BITCOUNT", "BITFIELD_RO", "BITPOS", "DBSIZE", "DUMP", "ECHO", "EXISTS", "EXPIRETIME", "GEODIST", "GEOHASH", "GEOPOS",
		"GEORADIUS_RO", "GEORADIUSBYMEMBER_RO", "GEOSEARCH", "GET", "GETBIT", "GETRANGE", "HEXISTS", "HEXPIRETIME", "HGET", "HGETALL", "HKEYS",
		"HLEN", "HMGET", "HPEXPIRETIME", "HPTTL", "HRANDFIELD", "HSCAN", "HSTRLEN", "HTTL", "HVALS", "INFO", "JSON.ARRINDEX", "JSON.ARRLEN",
		"JSON.GET", "JSON.MGET", "JSON.OBJKEYS", "JSON.OBJLEN", "JSON.STRLEN", "JSON.TYPE", "KEYS", "LASTSAVE", "LCS", "LINDEX", "LLEN", "LOLWUT",
		"LPOS", "LRANGE", "MGET", "PEXPIRETIME", "PFCOUNT", "PING", "PTTL", "RANDOMKEY", "ROLE", "SCAN", "SCARD", "SDIFF", "SELECT", "SINTER",
		"SINTERCARD", "SISMEMBER", "SMEMBERS", "SMISMEMBER", "SORT_RO", "SRANDMEMBER", "SSCAN", "STRLEN", "SUBSTR", "SUNION", "TIME", "TTL", "TYPE",
		"VCARD", "VDIM", "VEMB", "VGETATTR", "VINFO", "VRANDMEMBER", "VSIM", "XLEN", "XPENDING", "XRANGE", "XREAD", "XREVRANGE", "ZCARD", "ZCOUNT",
		"ZDIFF", "ZINTER", "ZINTERCARD", "ZLEXCOUNT", "ZMSCORE", "ZRANDMEMBER", "ZRANGE", "ZRANGEBYLEX", "ZRANGEBYSCORE", "ZRANK", "ZREVRANGE",
		"ZREVRANGEBYLEX", "ZREVRANGEBYSCORE", "ZREVRANK", "ZSCAN", "ZSCORE", "ZUNION",
	]

	private static let readingWithSubcommand: Set<String> = [
		"ACL CAT", "ACL GETUSER", "ACL LIST", "ACL USERS", "ACL WHOAMI", "CLIENT GETNAME", "CLIENT ID", "CLIENT INFO", "CLIENT LIST",
		"CLUSTER INFO", "CLUSTER KEYSLOT", "CLUSTER NODES", "CLUSTER SHARDS", "CLUSTER SLOTS", "COMMAND", "COMMAND COUNT", "COMMAND DOCS",
		"COMMAND GETKEYS", "COMMAND INFO", "COMMAND LIST", "CONFIG GET", "FUNCTION LIST", "FUNCTION STATS", "LATENCY DOCTOR", "LATENCY HISTORY",
		"LATENCY LATEST", "MEMORY DOCTOR", "MEMORY STATS", "MEMORY USAGE", "MODULE LIST", "OBJECT ENCODING", "OBJECT FREQ", "OBJECT IDLETIME",
		"OBJECT REFCOUNT", "PUBSUB CHANNELS", "PUBSUB NUMPAT", "PUBSUB NUMSUB", "SCRIPT EXISTS", "SLOWLOG GET", "SLOWLOG LEN", "XINFO CONSUMERS",
		"XINFO GROUPS", "XINFO STREAM",
	]

	/// Offered while writing beside those that only read.
	static let writing: Set<String> = [
		"APPEND", "COPY", "DECR", "DECRBY", "DEL", "DISCARD", "EVAL", "EXEC", "EXPIRE", "EXPIREAT", "FLUSHDB", "GETDEL", "GETEX", "HDEL", "HEXPIRE", "HINCRBY",
		"HSET", "HSETNX", "INCR", "INCRBY", "INCRBYFLOAT", "JSON.DEL", "JSON.SET", "LINSERT", "LMOVE", "LPOP", "LPUSH", "LREM", "LSET", "LTRIM",
		"MSET", "MULTI", "PERSIST", "PEXPIRE", "PUBLISH", "RENAME", "RENAMENX", "RPOP", "RPUSH", "SADD", "SET", "SETEX", "SETNX", "SMOVE", "SORT", "SPOP",
		"SREM", "UNLINK", "UNWATCH", "WATCH", "XADD", "XDEL", "XTRIM", "ZADD", "ZINCRBY", "ZPOPMAX", "ZPOPMIN", "ZREM", "ZREMRANGEBYRANK", "ZREMRANGEBYSCORE",
	]

	/// Commands at the start of the line with the caret, names of keys after it. `start` is where the word begins.
	static func proposals(in text: String, caret: Int, keys: [SchemaTable]) -> (start: Int, words: [(label: String, insert: String, detail: String?, isKey: Bool)])? {
		let bytes = Array(text.utf8)
		guard caret <= bytes.count else { return nil }
		let line = (bytes[..<caret].lastIndex(of: 0x0A).map { $0 + 1 }) ?? 0
		let typed = bytes[line..<caret]
		guard typed.first(where: { !isSpace($0) }) != UInt8(ascii: "#") else { return nil }
		let start = typed.lastIndex(where: isSpace).map { $0 + 1 } ?? line
		if bytes[line..<start].allSatisfy(isSpace) {
			let groups = Set(readingWithSubcommand.compactMap { $0.split(separator: " ").first.map(String.init) })
			return (start, reading.union(writing).union(groups).sorted().map { ($0, $0, nil, false) })
		}
		return (start, keys.map { ($0.name, $0.reference ?? $0.name, $0.detail.isEmpty ? nil : $0.detail, true) })
	}
}
