import Foundation

/// A run of a GitHub Actions workflow.
nonisolated public struct WorkflowRun: Equatable, Sendable {
	/// Of a run, a job and a step.
	public enum State: Equatable, Sendable {
		case waiting, running, passed, failed, cancelled, skipped

		public var isFinished: Bool { self != .waiting && self != .running }

		init(status: String, conclusion: String) {
			self = switch (status, conclusion) {
			case ("completed", "success"): .passed
			case ("completed", "cancelled"), ("completed", "stale"): .cancelled
			case ("completed", "skipped"), ("completed", "neutral"): .skipped
			case ("completed", _): .failed
			case ("in_progress", _): .running
			default: .waiting
			}
		}

		/// What several of them come to. A failure counts at once, the rest may go on.
		public static func whole(_ states: [State]) -> State? {
			for state in [State.failed, .running, .waiting, .cancelled, .passed, .skipped] where states.contains(state) { return state }
			return nil
		}
	}

	public let id: Int
	public let workflow: String
	public let title: String
	public let branch: String
	public let commit: String
	/// What started it, as `push`.
	public let event: String
	public let state: State
	public let started: Date?
	public let updated: Date?
	/// 2 and more for one run again.
	public let attempt: Int
	public let url: URL?

	/// Nil until it finished.
	public var duration: TimeInterval? {
		guard state.isFinished, let started, let updated else { return nil }
		return max(0, updated.timeIntervalSince(started))
	}
}

nonisolated public struct WorkflowJob: Equatable, Sendable {
	public struct Step: Equatable, Sendable {
		public let name: String
		public let state: WorkflowRun.State
		public let duration: TimeInterval?
	}

	public let id: Int
	public let name: String
	public let state: WorkflowRun.State
	public let duration: TimeInterval?
	public let steps: [Step]
}

/// A failure that a tool reported to GitHub, mostly with its place.
nonisolated public struct WorkflowAnnotation: Equatable, Sendable {
	public let message: String
	/// Of the repository, nil when it names none.
	public let path: String?
	public let line: Int?
}

nonisolated extension GitHubTool {
	/// The latest runs, of one branch or commit when given.
	public func workflowRuns(branch: String? = nil, commit: String? = nil, limit: Int = 50, in root: URL) -> Result<[WorkflowRun], Failure> {
		let filter = (branch.map { ["--branch=" + $0] } ?? []) + (commit.map { ["--commit=" + $0] } ?? [])
		return run(["run", "list", "--limit", String(limit)] + filter + ["--json",
		            "databaseId,workflowName,displayTitle,headBranch,headSha,event,status,conclusion,startedAt,updatedAt,attempt,url"], in: root)
			.flatMap { Self.workflowRuns($0).map(Result.success) ?? .failure(.message("")) }
	}

	/// Nil for something else than a list.
	static func workflowRuns(_ data: Data) -> [WorkflowRun]? {
		guard let list = try? JSONDecoder().decode(JSONValue.self, from: data).arrayValue else { return nil }
		return list.compactMap { item in
			guard let id = number(item["databaseId"]) else { return nil }
			func text(_ key: String) -> String { item[key]?.stringValue ?? "" }
			let url = URL(string: text("url")).flatMap { $0.scheme == "https" ? $0 : nil }
			return WorkflowRun(id: id, workflow: text("workflowName"), title: text("displayTitle"), branch: text("headBranch"), commit: text("headSha"),
			                   event: text("event"), state: state(item), started: date(item["startedAt"]), updated: date(item["updatedAt"]),
			                   attempt: number(item["attempt"]) ?? 1, url: url)
		}
	}

	public func jobs(of run: WorkflowRun, in root: URL) -> Result<[WorkflowJob], Failure> {
		self.run(["run", "view", String(run.id), "--json", "jobs"], in: root).flatMap { Self.jobs($0).map(Result.success) ?? .failure(.message("")) }
	}

	static func jobs(_ data: Data) -> [WorkflowJob]? {
		guard let list = (try? JSONDecoder().decode(JSONValue.self, from: data))?["jobs"]?.arrayValue else { return nil }
		return list.compactMap { job in
			guard let id = number(job["databaseId"]) else { return nil }
			let steps = (job["steps"]?.arrayValue ?? []).map { WorkflowJob.Step(name: $0["name"]?.stringValue ?? "", state: state($0), duration: duration($0)) }
			return WorkflowJob(id: id, name: job["name"]?.stringValue ?? "", state: state(job), duration: duration(job), steps: steps)
		}
	}

	/// The output of the failed steps of a finished job, for `RunLog`.
	public func failedLog(of job: WorkflowJob, in root: URL) -> Result<Data, Failure> {
		run(["run", "view", "--job", String(job.id), "--log-failed"], in: root, timeout: 120)
	}

	public func annotations(of job: WorkflowJob, in root: URL) -> [WorkflowAnnotation] {
		// `gh` puts in the repository of the folder.
		(try? run(["api", "repos/{owner}/{repo}/check-runs/\(job.id)/annotations?per_page=50"], in: root).get()).map(Self.annotations) ?? []
	}

	/// Only the failures. What the runner itself says has `.github` for a path and is in the log too.
	static func annotations(_ data: Data) -> [WorkflowAnnotation] {
		((try? JSONDecoder().decode(JSONValue.self, from: data))?.arrayValue ?? []).compactMap { item in
			guard item["annotation_level"]?.stringValue == "failure", let message = item["message"]?.stringValue, let path = item["path"]?.stringValue,
			      path != ".github" else { return nil }
			return WorkflowAnnotation(message: message, path: path.isEmpty ? nil : path, line: number(item["start_line"]))
		}
	}

	/// Runs it again, all of it or the failed jobs with those that wait for them.
	public func runAgain(_ run: WorkflowRun, onlyFailed: Bool, in root: URL) -> Result<Data, Failure> {
		self.run(["run", "rerun", String(run.id)] + (onlyFailed ? ["--failed"] : []), in: root)
	}

	public func cancel(_ run: WorkflowRun, in root: URL) -> Result<Data, Failure> { self.run(["run", "cancel", String(run.id)], in: root) }

	private static func number(_ value: JSONValue?) -> Int? { value?.doubleValue.flatMap { Int(exactly: $0) }.flatMap { $0 > 0 ? $0 : nil } }

	/// GitHub writes the year 1 for what has not happened yet.
	private static func date(_ value: JSONValue?) -> Date? {
		value?.stringValue.flatMap { try? Date($0, strategy: .iso8601) }.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
	}

	private static func state(_ item: JSONValue) -> WorkflowRun.State {
		WorkflowRun.State(status: item["status"]?.stringValue ?? "", conclusion: item["conclusion"]?.stringValue ?? "")
	}

	private static func duration(_ item: JSONValue) -> TimeInterval? {
		guard let start = date(item["startedAt"]), let end = date(item["completedAt"]), end >= start else { return nil }
		return end.timeIntervalSince(start)
	}
}
