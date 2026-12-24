import Foundation

/// Where a program spent its time, by function: read from the profile of Go or Xdebug.
nonisolated public struct Profile: Equatable, Sendable {
	public struct Function: Equatable, Sendable {
		public let name: String
		/// Seconds in the function alone, and with all it calls.
		public var own: Double
		public var total: Double
		/// Nil when the profile only takes samples, as Go's does.
		public var calls: Int?
		/// Nil for a function built into PHP.
		public let file: String?
		/// 1-based.
		public let line: Int
	}

	public var functions: [Function]
	/// Of the whole run, in seconds.
	public var duration: Double

	static let maxSize = 512 << 20

	// MARK: Go

	/// The text of `go tool pprof -raw`: samples as stacks of locations, the innermost first, then the
	/// locations, each with the functions inlined into one another there.
	public static func go(_ text: String) -> Profile? {
		var samples: [(nanoseconds: Double, stack: [Int])] = []
		var locations: [Int: [(name: String, file: String, line: Int)]] = [:]
		var current: Int?
		enum Part { case head, samples, locations, rest }
		var part = Part.head, valueColumn = 1
		for line in text.split(separator: "\n") {
			switch line {
			case "Samples:": part = .samples; continue
			case "Locations": part = .locations; continue
			case "Mappings": part = .rest; continue
			default: break
			}
			switch part {
			case .samples:
				let halves = line.split(separator: ":", maxSplits: 1)
				let values = halves[0].split(separator: " ")
				if halves.count < 2 || values.contains(where: { Double($0) == nil }) {
					if let at = line.split(separator: " ").firstIndex(where: { $0.hasPrefix("cpu/") }) { valueColumn = at }
					continue
				}
				guard valueColumn < values.count, let value = Double(values[valueColumn]) else { continue }
				samples.append((value, halves[1].split(separator: " ").compactMap { Int($0) }))
			case .locations:
				var rest = line
				if let head = line.prefixMatch(of: #/\s*(\d+): 0x[0-9a-f]+ (?:M=\d+ )?/#) {
					current = Int(head.1)
					rest = line[head.range.upperBound...]
				}
				guard let current, let found = rest.wholeMatch(of: #/\s*(.+?) (\/?\S.*?):(\d+)(?::\d+)?(?: s=(\d+))?\s*/#) else { continue }
				locations[current, default: []].append((String(found.1), String(found.2), found.4.flatMap { Int($0) } ?? Int(found.3) ?? 1))
			default: break
			}
		}
		guard !samples.isEmpty else { return nil }
		var functions: [String: Function] = [:]
		for sample in samples {
			var seen: Set<String> = []
			for (at, frame) in sample.stack.flatMap({ locations[$0] ?? [] }).enumerated() {
				var function = functions[frame.name] ?? Function(name: frame.name, own: 0, total: 0, calls: nil, file: frame.file, line: frame.line)
				if at == 0 { function.own += sample.nanoseconds / 1e9 }
				// Once per sample, a recursive function is there several times.
				if seen.insert(frame.name).inserted { function.total += sample.nanoseconds / 1e9 }
				functions[frame.name] = function
			}
		}
		return Profile(functions: Array(functions.values), duration: samples.reduce(0) { $0 + $1.nanoseconds } / 1e9)
	}

	// MARK: Xdebug

	/// The cachegrind format of Xdebug: a record of every call with its own cost, and the cost of what it called.
	public static func cachegrind(_ data: Data) -> Profile? {
		guard data.starts(with: Array("version: ".utf8)) else { return nil }
		struct Cost { var own = 0.0, below = 0.0, calls = 0, file = 0, line = 0 }
		var names: [Int: String] = [:], files: [Int: String] = [:], costs: [Int: Cost] = [:]
		// Seconds in one unit of the first event.
		var unit = 1e-8, summary = 0.0, file = 0, function = 0, called = 0, afterCalls = false
		/// `(3) name`, the name only for the first time.
		func reference(_ text: Substring, _ known: inout [Int: String]) -> Int {
			guard text.hasPrefix("("), let close = text.firstIndex(of: ")"), let id = Int(text.dropFirst()[..<close]) else { return 0 }
			let name = text[text.index(after: close)...].drop { $0 == " " }
			if !name.isEmpty { known[id] = String(name) }
			return id
		}
		let isReadable = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
			var start = 0
			while start < raw.count {
				let end = raw[start...].firstIndex(of: 0x0A) ?? raw.count
				defer { start = end + 1 }
				guard end > start else { continue }
				let first = raw[start]
				if (0x30...0x39).contains(first) {
					// `line time memory`, without a String: there is one for every call.
					var numbers = (0.0, 0.0), field = 0
					for at in start..<end {
						let byte = raw[at]
						if byte == 0x20 { field += 1; if field > 1 { break }; continue }
						guard (0x30...0x39).contains(byte) else { return false }
						if field == 0 { numbers.0 = numbers.0 * 10 + Double(byte - 0x30) } else { numbers.1 = numbers.1 * 10 + Double(byte - 0x30) }
					}
					if afterCalls {
						costs[function, default: Cost()].below += called == function ? 0 : numbers.1
						afterCalls = false
					} else {
						costs[function, default: Cost()].own += numbers.1
						if costs[function]?.line == 0 { costs[function]?.line = Int(min(numbers.0, 1e9)) }
						costs[function]?.file = file
						costs[function]?.calls += 1
					}
					continue
				}
				let line = Substring(decoding: raw[start..<end], as: UTF8.self)
				if line.hasPrefix("fl=") { file = reference(line.dropFirst(3), &files) }
				else if line.hasPrefix("fn=") { function = reference(line.dropFirst(3), &names) }
				else if line.hasPrefix("cfn=") { called = reference(line.dropFirst(4), &names) }
				else if line.hasPrefix("cfl=") { _ = reference(line.dropFirst(4), &files) }
				else if line.hasPrefix("calls=") { afterCalls = true }
				else if line.hasPrefix("summary: ") { summary = Double(line.dropFirst(9).prefix { $0 != " " }) ?? 0 }
				else if line.hasPrefix("events: "), let scale = line.firstMatch(of: #/Time_\((\d*)(ns|µs|us|ms)\)/#) {
					unit = (Double(scale.1) ?? 1) * (scale.2 == "ns" ? 1e-9 : scale.2 == "ms" ? 1e-3 : 1e-6)
				}
			}
			return true
		}
		guard isReadable, !costs.isEmpty else { return nil }
		let whole = max(summary, costs.values.map(\.own).reduce(0, +))
		return Profile(functions: costs.map { id, cost in
			let path = files[cost.file] ?? ""
			let name = names[id] ?? "?", isBuiltIn = path == "php:internal"
			return Function(name: isBuiltIn && name.hasPrefix("php::") ? String(name.dropFirst(5)) : name, own: cost.own * unit,
			                // Functions that call each other in a circle count some time twice.
			                total: min(cost.own + cost.below, whole) * unit, calls: cost.calls, file: isBuiltIn ? nil : path, line: max(cost.line, 1))
		}, duration: whole * unit)
	}
}

nonisolated extension ProjectRun {
	/// What can be profiled: a PHP script, or the tests and benchmarks of a Go package.
	public static func canProfile(_ file: URL) -> Bool { ["go", "php"].contains(file.pathExtension.lowercased()) }

	/// The run of a file that writes its profile to `output`. Go leaves its test program beside it.
	public static func profile(_ file: URL, root: URL, output: URL, which: (String) -> String?) -> Result<Command, Failure> {
		let isGo = file.pathExtension.lowercased() == "go", tool = isGo ? "go" : "php"
		guard canProfile(file) else { return .failure(.notRunnable) }
		guard let path = which(tool) else { return .failure(.notFound(tool)) }
		if isGo {
			let folder = file.deletingLastPathComponent()
			return .success(Command(title: "go test " + folder.lastPathComponent + " (pprof)", executable: path,
			                        arguments: ["test", "-count=1", "-bench=.", "-cpuprofile=" + output.path, "-o", output.path + ".test", "."], directory: folder))
		}
		let settings = ["mode=profile", "start_with_request=yes", "output_dir=" + output.deletingLastPathComponent().path,
		                "profiler_output_name=" + output.lastPathComponent, "use_compression=0"]
		return .success(Command(title: "php " + file.lastPathComponent + " (Xdebug)", executable: path,
		                        arguments: settings.map { "-dxdebug." + $0 } + [file.path], directory: root))
	}
}
