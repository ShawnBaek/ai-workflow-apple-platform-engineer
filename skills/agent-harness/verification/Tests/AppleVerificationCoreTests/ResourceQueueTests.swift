import Darwin
import Foundation
import Testing

@testable import AppleVerificationCore

private let queueScript = GateRunSupport.repositoryRoot.appendingPathComponent(
  "skills/agent-harness/scripts/resource-queue.sh")
private let statusHook = GateRunSupport.repositoryRoot.appendingPathComponent(
  "plugin/hooks/session-status.sh")

/// One cache for every test here: the wrapper compiles the queue into it once, under a bound a
/// loaded host can meet, and each later call only runs the program.
private let queueCache = Result {
  let cache = FileManager.default.temporaryDirectory.appendingPathComponent(
    "resource-queue-cache-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
  var environment = ProcessInfo.processInfo.environment
  environment["APE_DEADLINE_CACHE"] = cache.path
  environment["APE_QUEUE_HOME"] = cache.appendingPathComponent("warm-up").path
  let built = try HarnessRuntime.run(
    executable: "/bin/sh", arguments: [queueScript.path, "status", "--brief"],
    environment: environment, timeout: 600)
  guard built.exitCode == 0 else {
    throw VerificationError.invalid("resource-queue did not compile: \(built.stderr)")
  }
  return cache
}

/// A queue of its own in a new folder, so tests never see each other or the host's real queue.
private struct Queue {
  let home: URL
  var environment: [String: String]

  init(_ extra: [String: String] = [:]) throws {
    home = FileManager.default.temporaryDirectory.appendingPathComponent(
      "resource-queue-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    environment = ProcessInfo.processInfo.environment
    environment["APE_DEADLINE_CACHE"] = try queueCache.get().path
    environment["APE_QUEUE_HOME"] = home.appendingPathComponent("queue").path
    environment["APE_QUEUE_POLL_MS"] = "100"
    environment["APE_QUEUE_AGING_SECONDS"] = "0"
    environment["APE_QUEUE_SESSION"] = nil
    environment["APE_QUEUE_ENFORCE"] = nil
    environment["CLAUDE_CODE_SESSION_ID"] = nil
    environment.merge(extra) { _, new in new }
  }

  func call(_ arguments: [String], timeout: TimeInterval = 120) throws -> ProcessResult {
    try HarnessRuntime.run(
      executable: "/bin/sh", arguments: [queueScript.path] + arguments, directory: home,
      environment: environment, timeout: timeout)
  }

  /// Queues a request without a command and returns its ticket and whether it runs.
  func acquire(_ arguments: [String]) throws -> (id: String, running: Bool) {
    let result = try call(["acquire"] + arguments)
    try #require(result.exitCode == 0, "\(result.stderr)")
    let words = result.stdout.split(separator: " ")
    return (String(try #require(words.first)), words.dropFirst().first == "running")
  }

  func status() throws -> [String: Any] {
    let result = try call(["status", "--json"])
    try #require(result.exitCode == 0, "\(result.stderr)")
    return try #require(
      JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any])
  }

  func ids(_ key: String) throws -> [String] {
    (try status()[key] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
  }

  /// Starts `run` without waiting for it.
  func start(_ arguments: [String]) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [queueScript.path, "run"] + arguments
    process.currentDirectoryURL = home
    process.environment = environment
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    return process
  }

  /// Waits until `condition` holds, for at most two minutes on a loaded host.
  func eventually(_ condition: () throws -> Bool) throws {
    let end = Date().addingTimeInterval(120)
    while Date() < end {
      if try condition() { return }
      usleep(100_000)
    }
    Issue.record("the queue never reached the expected state")
  }
}

@Test func competingRequestsRunByPriorityThenArrival() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let holder = try queue.acquire(["-r", "simulator:AAAA", "--session", "a", "--label", "holder"])
  let low = try queue.acquire(["-r", "simulator:AAAA", "--session", "b", "-p", "low"])
  let first = try queue.acquire(["-r", "simulator:AAAA", "--session", "c"])
  let second = try queue.acquire(["-r", "simulator:AAAA", "--session", "d"])
  let high = try queue.acquire(["-r", "simulator:AAAA", "--session", "e", "-p", "high"])
  #expect(holder.running)
  #expect(!low.running && !first.running && !second.running && !high.running)
  #expect(try queue.ids("running") == [holder.id])
  // Priority first, then the order of arrival; the resource key is one spelling.
  #expect(try queue.ids("waiting") == [high.id, first.id, second.id, low.id])
  let waiting = try #require(try queue.status()["waiting"] as? [[String: Any]])
  #expect(waiting.first?["position"] as? Int == 1)
  #expect(waiting.first?["ahead"] as? [String] == [holder.id])
  #expect(waiting.first?["resources"] as? [String] == ["simulator:aaaa"])

  // Only the owner releases a ticket; anyone else needs --force.
  let refused = try queue.call(["release", holder.id, "--session", "b"])
  #expect(refused.exitCode == 77)
  #expect(try queue.ids("running") == [holder.id])
  let released = try queue.call(["release", holder.id, "--session", "a"])
  #expect(released.exitCode == 0)
  #expect(released.stdout.contains(high.id))
  #expect(try queue.ids("running") == [high.id])
  #expect(try queue.call(["release", high.id, "--session", "b", "--force"]).exitCode == 0)
  #expect(try queue.ids("running") == [first.id])
  #expect(try queue.call(["release", "q-00000000", "--session", "a"]).exitCode == 69)
}

@Test func aWaitingRequestKeepsItsPlaceOnEveryResourceItNames() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let build = try queue.acquire(["-r", "heavy", "--session", "a"])
  let buildAndDevice = try queue.acquire(["-r", "heavy", "-r", "simulator:X", "--session", "b"])
  // The device is free, but an earlier request already waits for it.
  let deviceOnly = try queue.acquire(["-r", "simulator:X", "--session", "c"])
  let otherDevice = try queue.acquire(["-r", "simulator:Y", "--session", "d"])
  #expect(build.running && otherDevice.running)
  #expect(!buildAndDevice.running && !deviceOnly.running)
  #expect(try queue.call(["release", build.id, "--session", "a"]).exitCode == 0)
  #expect(try queue.ids("running").sorted() == [buildAndDevice.id, otherDevice.id].sorted())
  #expect(try queue.ids("waiting") == [deviceOnly.id])
}

@Test func capacityAndHostSizeDecideHowManyRunAtOnce() throws {
  let queue = try Queue([
    "APE_QUEUE_HOST_CORES": "14", "APE_QUEUE_HOST_PERFORMANCE_CORES": "10",
    "APE_QUEUE_HOST_MEMORY_GB": "64",
  ])
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let host = try queue.call(["host", "--apply", "--json"])
  let sizes = try #require(
    JSONSerialization.jsonObject(with: Data(host.stdout.utf8)) as? [String: Any])
  #expect(sizes["recommended"] as? [String: Int] == ["heavy": 2, "simulators": 3])
  #expect(sizes["configured"] as? [String: Int] == ["heavy": 2, "simulators": 3])
  #expect(try queue.acquire(["-r", "heavy", "--session", "a"]).running)
  #expect(try queue.acquire(["-r", "heavy", "--session", "b"]).running)
  #expect(try !queue.acquire(["-r", "heavy", "--session", "c"]).running)

  // A small Mac carries one build and one Simulator at a time; the middle size two Simulators.
  for (cores, performance, memory, expected) in [
    ("8", "4", "16", ["heavy": 1, "simulators": 1]),
    ("8", "6", "32", ["heavy": 1, "simulators": 2]),
    ("12", "8", "24", ["heavy": 1, "simulators": 2]),
    ("16", "12", "64", ["heavy": 3, "simulators": 3]),
  ] {
    let small = try Queue([
      "APE_QUEUE_HOST_CORES": cores, "APE_QUEUE_HOST_PERFORMANCE_CORES": performance,
      "APE_QUEUE_HOST_MEMORY_GB": memory,
    ])
    defer { try? FileManager.default.removeItem(at: small.home) }
    let answer = try small.call(["host", "--json"])
    let object = try #require(
      JSONSerialization.jsonObject(with: Data(answer.stdout.utf8)) as? [String: Any])
    #expect(object["recommended"] as? [String: Int] == expected, "\(cores) cores, \(memory) GB")
    #expect(object["configured"] as? [String: Int] == ["heavy": 1, "simulators": 1])
  }
}

@Test func aLeaseThatIsNotRenewedIsDroppedAndTheNextRequestRuns() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let forgotten = try queue.acquire(["-r", "sketch", "--session", "a"])
  let next = try queue.acquire(["-r", "sketch", "--session", "b"])
  #expect(forgotten.running && !next.running)
  // The lease is shortened only once the next request is queued, so the order above never
  // depends on how fast this host starts a process.
  #expect(try queue.call(["heartbeat", forgotten.id, "--ttl", "1s"]).exitCode == 0)
  let waited = try queue.call(["wait", next.id, "--timeout", "60s"])
  #expect(waited.exitCode == 0)
  #expect(waited.stdout.contains("\(next.id) running"))
  #expect(try queue.call(["heartbeat", forgotten.id]).exitCode == 69)
  let recent = try #require(try queue.status()["recent"] as? [[String: Any]])
  #expect(
    recent.contains {
      $0["id"] as? String == forgotten.id && $0["event"] as? String == "lease_expired"
    })

  // A request that keeps waiting is still there at the timeout, with status 75.
  let blocked = try queue.acquire(["-r", "sketch", "--session", "c"])
  #expect(try queue.call(["wait", blocked.id, "--timeout", "1s"]).exitCode == 75)
  #expect(try queue.ids("waiting") == [blocked.id])
}

@Test func aKilledOwnerIsDroppedAndTheNextRequestRuns() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let doomed = try queue.start(["-r", "heavy", "--session", "a", "--", "/bin/sleep", "600"])
  defer { doomed.terminate() }
  // Both the wrapper and its command are recorded once the command has started.
  try queue.eventually {
    ((try queue.status()["running"] as? [[String: Any]])?.first?["pids"] as? [Int])?.count == 2
  }
  let next = try queue.acquire(["-r", "heavy", "--session", "b"])
  #expect(!next.running)
  let running = try #require(try queue.status()["running"] as? [[String: Any]])
  let pids = try #require(running.first?["pids"] as? [Int])
  for pid in pids { kill(pid_t(pid), SIGKILL) }
  doomed.waitUntilExit()
  try queue.eventually { try queue.ids("running") == [next.id] }
  let recent = try #require(try queue.status()["recent"] as? [[String: Any]])
  #expect(recent.contains { $0["event"] as? String == "owner_exited" })
}

@Test func runTakesTurnsReturnsTheCommandStatusAndLeavesAtItsWaitLimit() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let log = queue.home.appendingPathComponent("log")
  let gate = queue.home.appendingPathComponent("go")
  // The first command holds the slot until the test opens the gate, so the second is queued
  // behind it however slowly either process starts.
  func script(_ name: String, exit code: Int) -> String {
    "echo \(name)-start >> '\(log.path)'; while [ ! -f '\(gate.path)' ]; do sleep 0.1; done; "
      + "echo \(name)-end >> '\(log.path)'; exit \(code)"
  }
  let first = try queue.start([
    "-r", "heavy", "--session", "a", "--", "/bin/sh", "-c", script("first", exit: 0),
  ])
  defer { first.terminate() }
  try queue.eventually { try queue.ids("running").count == 1 }
  let second = try queue.start([
    "-r", "heavy", "--session", "b", "--", "/bin/sh", "-c", script("second", exit: 3),
  ])
  defer { second.terminate() }
  try queue.eventually { try queue.ids("waiting").count == 1 }
  #expect(!FileManager.default.fileExists(atPath: gate.path))
  try Data().write(to: gate)
  first.waitUntilExit()
  second.waitUntilExit()
  #expect(first.terminationStatus == 0)
  #expect(second.terminationStatus == 3)
  let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
  #expect(lines == ["first-start", "first-end", "second-start", "second-end"])
  #expect(try queue.ids("running").isEmpty && queue.ids("waiting").isEmpty)

  let holder = try queue.acquire(["-r", "heavy", "--session", "c"])
  let timedOut = try queue.call(
    ["run", "-r", "heavy", "--session", "d", "--wait", "1s", "--", "/usr/bin/touch", "ran"])
  #expect(timedOut.exitCode == 75)
  #expect(!FileManager.default.fileExists(atPath: queue.home.appendingPathComponent("ran").path))
  #expect(try queue.ids("running") == [holder.id])
  #expect(try queue.ids("waiting").isEmpty)
}

@Test func aNestedStepNeverWaitsBehindItsOwnTicket() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let device = try queue.acquire(["-r", "simulators", "-r", "simulator:X", "--session", "me"])
  // Another session's test run waits for the device, keeping its place on `heavy`, and a build
  // from a third session waits behind it for `heavy`.
  let other = try queue.acquire([
    "-r", "heavy", "-r", "simulators", "-r", "simulator:X", "--session", "other",
  ])
  let build = try queue.acquire(["-r", "heavy", "--session", "third"])
  #expect(device.running && !other.running && !build.running)
  // The owner's test step inside its device ticket waits for neither: both wait, directly or
  // through the other, for the ticket the step runs in.
  let nested = try queue.call([
    "run", "--in", device.id, "-r", "heavy", "-r", "simulators", "-r", "simulator:X",
    "--session", "me", "--wait", "30s", "--", "/usr/bin/touch", "ran",
  ])
  #expect(nested.exitCode == 0)
  #expect(FileManager.default.fileExists(atPath: queue.home.appendingPathComponent("ran").path))
  #expect(try queue.ids("running") == [device.id])
  #expect(try queue.ids("waiting") == [other.id, build.id])
  // Once the owner lets the device go, the others run in their order.
  #expect(try queue.call(["release", device.id, "--session", "me"]).exitCode == 0)
  #expect(try queue.ids("running") == [other.id])

  // `--in` takes only a running ticket of the same session.
  #expect(
    try queue.call(["acquire", "-r", "heavy", "--in", "q-00000000", "--session", "me"]).exitCode
      == 69)
  #expect(
    try queue.call(["acquire", "-r", "heavy", "--in", other.id, "--session", "me"]).exitCode
      == 77)
}

@Test func aNestedStepTakesNoSecondSlot() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  #expect(try queue.call(["capacity", "simulators", "2"]).exitCode == 0)
  let device = try queue.acquire(["-r", "simulators", "-r", "simulator:X", "--session", "me"])
  let nested = try queue.acquire([
    "-r", "simulators", "-r", "simulator:X", "--in", device.id, "--session", "me",
  ])
  #expect(device.running && nested.running)
  // `me` uses one of the two Simulator slots, however many nested steps name its device.
  #expect(try queue.acquire(["-r", "simulators", "-r", "simulator:Y", "--session", "b"]).running)
  #expect(try !queue.acquire(["-r", "simulators", "-r", "simulator:Z", "--session", "c"]).running)
}

@Test func requestsOfOneSessionTakeTurnsWithoutNesting() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  // A lead's parallel workers share a session; without `--in` each waits its turn.
  for keys in [["-r", "heavy"], ["-r", "sketch"], ["-r", "simulators", "-r", "simulator:X"]] {
    #expect(try queue.acquire(keys + ["--session", "lead"]).running, "\(keys)")
  }
  #expect(try !queue.acquire(["-r", "heavy", "--session", "lead"]).running)
  #expect(try !queue.acquire(["-r", "sketch", "--session", "lead"]).running)
  #expect(
    try !queue.acquire(["-r", "simulators", "-r", "simulator:Y", "--session", "lead"]).running)
}

@Test func commandsOfOneSessionStillTakeTurns() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let log = queue.home.appendingPathComponent("log")
  let gate = queue.home.appendingPathComponent("go")
  func script(_ name: String) -> String {
    "echo \(name)-start >> '\(log.path)'; while [ ! -f '\(gate.path)' ]; do sleep 0.1; done; "
      + "echo \(name)-end >> '\(log.path)'"
  }
  // Both commands come from one session, as a lead's parallel workers do.
  let first = try queue.start([
    "-r", "heavy", "-r", "simulators", "-r", "simulator:X", "--session", "same", "--",
    "/bin/sh", "-c", script("first"),
  ])
  defer { first.terminate() }
  try queue.eventually { try queue.ids("running").count == 1 }
  let second = try queue.start([
    "-r", "heavy", "-r", "simulators", "-r", "simulator:X", "--session", "same", "--",
    "/bin/sh", "-c", script("second"),
  ])
  defer { second.terminate() }
  try queue.eventually { try queue.ids("waiting").count == 1 }
  #expect(try queue.ids("running").count == 1)
  try Data().write(to: gate)
  first.waitUntilExit()
  second.waitUntilExit()
  let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
  #expect(lines == ["first-start", "first-end", "second-start", "second-end"])
}

@Test func anUnreadableOrCorruptStateIsAnErrorNotAnEmptyQueue() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let holder = try queue.acquire(["-r", "heavy", "--session", "a"])
  let state = queue.home.appendingPathComponent("queue/state.json")
  try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: state.path)
  let refused = try queue.call(["acquire", "-r", "heavy", "--session", "b"])
  #expect(refused.exitCode == 73)
  #expect(!refused.stdout.contains("running"))
  try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: state.path)
  #expect(try queue.ids("running") == [holder.id])

  try Data("not a queue".utf8).write(to: state)
  #expect(try queue.call(["acquire", "-r", "heavy", "--session", "b"]).exitCode == 73)
}

/// The status hook's decision before a Bash command, with this queue as the host's.
private func decision(_ command: String, session: String, queue: Queue) throws -> (
  decision: String?, reason: String
) {
  var environment = queue.environment
  environment["CLAUDE_PLUGIN_DATA"] = try queueCache.get().path
  environment["APE_STATUS_TIMEOUT"] = "60"
  environment["APE_STATUS_BUDGET"] = "300"
  let event: [String: Any] = [
    "hook_event_name": "PreToolUse", "cwd": queue.home.path, "session_id": session,
    "tool_name": "Bash", "tool_input": ["command": command],
  ]
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/bin/sh")
  process.arguments = [statusHook.path]
  process.environment = environment
  let stdin = Pipe()
  let stdout = Pipe()
  process.standardInput = stdin
  process.standardOutput = stdout
  try process.run()
  stdin.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: event))
  try stdin.fileHandleForWriting.close()
  let output = stdout.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  guard !output.isEmpty,
    let object = try JSONSerialization.jsonObject(with: output) as? [String: Any],
    let specific = object["hookSpecificOutput"] as? [String: Any]
  else { return (nil, "") }
  return (
    specific["permissionDecision"] as? String,
    specific["permissionDecisionReason"] as? String ?? ""
  )
}

@Test func heavyWorkBesideAnotherSessionsRequestGoesBackToTheQueue() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let wrapper = "sh '\(queueScript.path)'"
  // An empty queue denies nothing; an overloaded host may still ask, which is another rule.
  #expect(
    try decision("xcodebuild -scheme App build", session: "me", queue: queue).decision != "deny")

  let other = try queue.acquire(["-r", "heavy", "--session", "other", "--label", "their tests"])
  for command in ["xcodebuild -scheme App build", "swift test", "sh scripts/gate.sh"] {
    let answer = try decision(command, session: "me", queue: queue)
    #expect(answer.decision == "deny", "\(command)")
    #expect(answer.reason.contains("run --resource heavy"), "\(command)")
    #expect(answer.reason.contains("their tests"), "\(command)")
  }
  // A command queued for another resource only still starts beside the heavy slot's holder.
  #expect(
    try decision("\(wrapper) run -r simulator:X -- xcodebuild test", session: "me", queue: queue)
      .decision == "deny")
  // Named through a variable, the wrapper still shows the command behind it.
  #expect(
    try decision(
      "Q='\(queueScript.path)'; \"$Q\" run -r simulator:X -- xcodebuild test", session: "me",
      queue: queue
    ).decision == "deny")
  #expect(
    try decision(
      "Q='\(queueScript.path)'; sh \"$Q\" run -r simulator:X -- swift test", session: "me",
      queue: queue
    ).decision == "deny")
  for command in [
    "\(wrapper) run --resource heavy --label mine -- xcodebuild -scheme App build",
    "\(wrapper) run -r heavy -r simulator:X -- xcodebuild test",
    "Q='\(queueScript.path)'; \"$Q\" run -r heavy -- xcodebuild -scheme App build",
    "Q='\(queueScript.path)'; sh \"$Q\" run -r heavy -- xcodebuild -scheme App build",
    "xcodebuild -version", "\(wrapper) status", "git commit -m 'xcodebuild flags'",
  ] {
    #expect(try decision(command, session: "me", queue: queue).decision != "deny", "\(command)")
  }
  // The session that holds the slot runs its own work under it.
  #expect(try decision("swift build", session: "other", queue: queue).decision != "deny")
  var off = queue
  off.environment["APE_QUEUE_ENFORCE"] = "0"
  #expect(try decision("swift build", session: "me", queue: off).decision != "deny")

  #expect(try queue.call(["release", other.id, "--session", "other"]).exitCode == 0)
  #expect(try decision("swift build", session: "me", queue: queue).decision != "deny")
}
