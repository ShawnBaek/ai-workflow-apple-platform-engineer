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
    // The host's own builds and memory pressure stay out unless a test brings its own.
    environment["APE_QUEUE_WATCH"] = ""
    environment["APE_QUEUE_HOLD_BACK"] = "0"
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

@Test func anUrgentRequestAsksTheLowestHolderToMakeWayThenTakesItsSlot() throws {
  let queue = try Queue(["APE_QUEUE_PREEMPT_SECONDS": "2"])
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let normal = try queue.acquire(["-r", "heavy", "--session", "a"])
  let low = try queue.acquire(["-r", "heavy", "--session", "b", "-p", "low"])
  #expect(normal.running && !low.running)
  #expect(try queue.call(["capacity", "heavy", "2"]).exitCode == 0)
  try queue.eventually { try queue.ids("running").count == 2 }
  let urgent = try queue.acquire(["-r", "heavy", "--session", "u", "-p", "urgent"])
  #expect(!urgent.running)

  // Only one slot is short, so only the lowest holder is asked; the other keeps running.
  let asked = try queue.call(["heartbeat", low.id])
  #expect(asked.exitCode == 76)
  #expect(asked.stdout.contains("must make way for urgent \(urgent.id)"))
  #expect(try queue.call(["heartbeat", normal.id]).exitCode == 0)
  let running = try #require(try queue.status()["running"] as? [[String: Any]])
  #expect(running.first { $0["id"] as? String == low.id }?["yield_to"] as? String == urgent.id)
  #expect(running.first { $0["id"] as? String == normal.id }?["yield_to"] == nil)

  // It does not release, so the queue takes it back once the grace period ends.
  try queue.eventually { try queue.ids("running").contains(urgent.id) }
  #expect(Set(try queue.ids("running")) == [normal.id, urgent.id])
  let gone = try queue.call(["heartbeat", low.id])
  #expect(gone.exitCode == 69)
  #expect(gone.stderr.contains("preempted"))
  let recent = try #require(try queue.status()["recent"] as? [[String: Any]])
  #expect(
    recent.contains { $0["event"] as? String == "preempted" && $0["id"] as? String == low.id })
}

@Test func protectedHoldersAreNeverAskedAndAnAskLapsesWithItsUrgentRequest() throws {
  let queue = try Queue(["APE_QUEUE_PREEMPT_SECONDS": "600"])
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let kept = try queue.acquire(["-r", "sketch", "--session", "a", "--no-preempt"])
  let high = try queue.acquire(["-r", "archive", "--session", "b", "-p", "high"])
  let mine = try queue.acquire(["-r", "heavy", "--session", "u"])
  let other = try queue.acquire(["-r", "simulator:aaaa", "--session", "c"])
  #expect(kept.running && high.running && mine.running && other.running)
  _ = try queue.acquire(["-r", "sketch", "--session", "u", "-p", "urgent"])
  _ = try queue.acquire(["-r", "archive", "--session", "u", "-p", "urgent"])
  // A session never preempts itself.
  _ = try queue.acquire(["-r", "heavy", "--session", "u", "-p", "urgent"])
  for holder in [kept, high, mine] {
    #expect(try queue.call(["heartbeat", holder.id]).exitCode == 0)
  }

  // An urgent request that needs two keys asks only when it can have both.
  let both = try queue.acquire([
    "-r", "simulator:aaaa", "-r", "sketch", "--session", "v", "-p", "urgent",
  ])
  #expect(try queue.call(["heartbeat", other.id]).exitCode == 0)
  #expect(try queue.call(["release", both.id, "--session", "v"]).exitCode == 0)

  let alone = try queue.acquire(["-r", "simulator:aaaa", "--session", "w", "-p", "urgent"])
  #expect(try queue.call(["heartbeat", other.id]).exitCode == 76)
  #expect(try queue.call(["release", alone.id, "--session", "w"]).exitCode == 0)
  #expect(try queue.call(["heartbeat", other.id]).exitCode == 0)
  let running = try #require(try queue.status()["running"] as? [[String: Any]])
  #expect(running.allSatisfy { $0["yield_to"] == nil })
}

@Test func anUrgentRequestAsksNoHolderItDoesNotNeed() throws {
  let queue = try Queue(["APE_QUEUE_PREEMPT_SECONDS": "600"])
  defer { try? FileManager.default.removeItem(at: queue.home) }
  #expect(try queue.call(["capacity", "heavy", "2"]).exitCode == 0)
  let both = try queue.acquire(["-r", "heavy", "-r", "simulator:cccc", "--session", "a"])
  let shorter = try queue.acquire(["-r", "heavy", "--session", "b"])
  #expect(both.running && shorter.running)

  // Key by key it would pick the shorter run for `heavy`, but the holder of both keys frees both.
  let urgent = try queue.acquire([
    "-r", "heavy", "-r", "simulator:cccc", "--session", "u", "-p", "urgent",
  ])
  #expect(!urgent.running)
  #expect(try queue.call(["heartbeat", both.id]).exitCode == 76)
  #expect(try queue.call(["heartbeat", shorter.id]).exitCode == 0)
  #expect(try queue.call(["release", urgent.id, "--session", "u"]).exitCode == 0)

  // An earlier urgent request that cannot get a key keeps its place on the others, so a later
  // one asking for them would free a slot the earlier one takes and leaves idle.
  let kept = try queue.acquire(["-r", "sketch", "--session", "k", "--no-preempt"])
  #expect(kept.running)
  let first = try queue.acquire([
    "-r", "simulator:cccc", "-r", "sketch", "--session", "u1", "-p", "urgent",
  ])
  let second = try queue.acquire(["-r", "simulator:cccc", "--session", "u2", "-p", "urgent"])
  #expect(!first.running && !second.running)
  #expect(try queue.call(["heartbeat", both.id]).exitCode == 0)
}

@Test func aPreemptedRunAlsoStopsWhatItsCommandStarted() throws {
  let queue = try Queue(["APE_QUEUE_PREEMPT_SECONDS": "1"])
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let pidFile = queue.home.appendingPathComponent("grandchild.pid")
  let script = try queue.start([
    "-r", "heavy", "--session", "a", "--", "/bin/sh", "-c",
    "/bin/sleep 600 & echo $! > '\(pidFile.path)'; wait",
  ])
  defer { script.terminate() }
  try queue.eventually { FileManager.default.fileExists(atPath: pidFile.path) }
  try queue.eventually {
    (try? String(contentsOf: pidFile, encoding: .utf8))?.contains("\n") == true
  }
  let text = try String(contentsOf: pidFile, encoding: .utf8)
  let grandchild = try #require(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
  _ = try queue.acquire(["-r", "heavy", "--session", "u", "-p", "urgent"])
  script.waitUntilExit()
  #expect(script.terminationStatus == 75)
  try queue.eventually { kill(grandchild, 0) != 0 }
}

@Test func aPreemptedRunStopsItsCommandAndItsNestedStepsGoWithIt() throws {
  let queue = try Queue(["APE_QUEUE_PREEMPT_SECONDS": "1"])
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let sleeper = try queue.start(["-r", "heavy", "--session", "a", "--", "/bin/sleep", "600"])
  defer { sleeper.terminate() }
  try queue.eventually {
    ((try queue.status()["running"] as? [[String: Any]])?.first?["pids"] as? [Int])?.count == 2
  }
  let urgent = try queue.acquire(["-r", "heavy", "--session", "u", "-p", "urgent"])
  sleeper.waitUntilExit()
  #expect(sleeper.terminationStatus == 75)
  try queue.eventually { try queue.ids("running") == [urgent.id] }

  let parent = try queue.acquire(["-r", "simulator:bbbb", "--session", "b"])
  let step = try queue.acquire([
    "-r", "simulator:bbbb", "-r", "sketch", "--session", "b", "--in", parent.id,
  ])
  #expect(parent.running && step.running)
  _ = try queue.acquire(["-r", "simulator:bbbb", "--session", "v", "-p", "urgent"])
  try queue.eventually { !(try queue.ids("running").contains(parent.id)) }
  #expect(!(try queue.ids("running").contains(step.id)))
  #expect(try queue.call(["heartbeat", step.id]).exitCode == 69)
}

@Test func thePoolListsDevicesByPlatformWithTheirHoldersAndMarksWhatThePoolRulesDiscourage()
  throws
{
  var queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let listing = queue.home.appendingPathComponent("simctl.json")
  let runtime = "com.apple.CoreSimulator.SimRuntime."
  let type = "com.apple.CoreSimulator.SimDeviceType."
  let devices: [String: Any] = [
    "devices": [
      runtime + "iOS-26-0": [
        [
          "udid": "AAAA-1", "name": "iPhone 17 Pro", "state": "Booted", "isAvailable": true,
          "deviceTypeIdentifier": type + "iPhone-17-Pro",
        ],
        [
          "udid": "AAAA-2", "name": "agent-checkout iPhone 17 Pro", "state": "Booted",
          "isAvailable": true, "deviceTypeIdentifier": type + "iPhone-17-Pro",
        ],
        [
          "udid": "AAAA-3", "name": "iPad Pro 11-inch (M5)", "state": "Shutdown",
          "isAvailable": true, "deviceTypeIdentifier": type + "iPad-Pro-11-inch-M5-12GB",
        ],
        [
          "udid": "AAAA-4", "name": "Gone", "state": "Shutdown", "isAvailable": false,
          "deviceTypeIdentifier": type + "iPhone-17-Pro",
        ],
      ],
      runtime + "watchOS-26-0": [
        [
          "udid": "BBBB-1", "name": "Apple Watch Series 11 (46mm)", "state": "Shutdown",
          "isAvailable": true, "deviceTypeIdentifier": type + "Apple-Watch-Series-11-46mm",
        ]
      ],
    ]
  ]
  try JSONSerialization.data(withJSONObject: devices).write(to: listing)
  queue.environment["APE_QUEUE_SIMCTL_JSON"] = listing.path
  let holder = try queue.acquire([
    "-r", "simulators", "-r", "simulator:AAAA-1", "--session", "a", "--label", "checkout UI",
  ])
  let waiter = try queue.acquire(["-r", "simulators", "-r", "simulator:AAAA-1", "--session", "b"])
  #expect(holder.running && !waiter.running)

  let result = try queue.call(["pool", "--json"])
  try #require(result.exitCode == 0, "\(result.stderr)")
  let object = try #require(
    JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any])
  #expect(object["booted"] as? Int == 2)
  let listed = try #require(object["devices"] as? [[String: Any]])
  func device(_ udid: String) -> [String: Any]? { listed.first { $0["udid"] as? String == udid } }
  #expect(listed.count == 4)
  #expect(device("AAAA-4") == nil)
  #expect((device("AAAA-1")?["holder"] as? [String: Any])?["id"] as? String == holder.id)
  #expect(device("AAAA-1")?["waiting"] as? [String] == [waiter.id])
  #expect(device("AAAA-1")?["platform"] as? String == "iOS")
  #expect(device("AAAA-1")?["runtime"] as? String == "26.0")
  #expect((device("AAAA-1")?["notes"] as? [String])?.contains("named for a task") == false)
  let second = try #require(device("AAAA-2")?["notes"] as? [String])
  #expect(second.contains("named for a task"))
  #expect(second.contains("booted, no request holds it"))
  #expect(second.contains { $0.hasPrefix("second iPhone 17 Pro") })
  #expect(device("AAAA-3")?["notes"] as? [String] == [])
  #expect(device("BBBB-1")?["notes"] as? [String] == [])

  let watch = try queue.call(["pool", "--platform", "watchOS"])
  #expect(watch.exitCode == 0)
  #expect(watch.stdout.contains("watchOS 26.0") && !watch.stdout.contains("iOS 26.0"))
  let text = try queue.call(["pool"])
  #expect(text.stdout.contains("held by \(holder.id)"))
  #expect(text.stdout.contains("1 waiting"))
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

/// A program named `name` that sleeps until it is stopped, so the queue sees a process of that
/// name, such as a stand-in for xcodebuild. Compiled rather than copied: macOS stops a copy of a
/// system binary run from another folder.
private func standInProgram(_ name: String, in queue: Queue) throws -> URL {
  let program = queue.home.appendingPathComponent(name)
  let source = queue.home.appendingPathComponent("\(name).c")
  try "#include <unistd.h>\nint main(void) { sleep(600); return 0; }\n".write(
    to: source, atomically: true, encoding: .utf8)
  let built = try HarnessRuntime.run(
    executable: "/usr/bin/xcrun", arguments: ["clang", source.path, "-o", program.path],
    timeout: 300)
  try #require(built.exitCode == 0, "\(built.stderr)")
  return program
}

/// Starts the stand-in from a shell that exits at once, so launchd adopts it, as it adopts a
/// WebDriverAgent runner whose driver died. Stop it with the returned pid.
private func orphanedStandIn(_ program: URL, destination: String) throws -> pid_t {
  let started = try HarnessRuntime.run(
    executable: "/bin/sh",
    arguments: [
      "-c", "\"$0\" test -destination \"$1\" >/dev/null 2>&1 & echo $!", program.path,
      destination,
    ], timeout: 30)
  return try #require(pid_t(started.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
}

private func standIn(_ program: URL, destination: String) throws -> Process {
  let process = Process()
  process.executableURL = program
  process.arguments = ["test", "-destination", destination]
  process.standardOutput = FileHandle.nullDevice
  process.standardError = FileHandle.nullDevice
  try process.run()
  return process
}

@Test func aBuildNoRequestStartedTakesAHeavySlotAndItsSimulator() throws {
  var queue = try Queue(["APE_QUEUE_WATCH": "apefakebuild"])
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let device = "AAAAAAAA-0000-4000-8000-000000000001"
  let program = try standInProgram("apefakebuild", in: queue)
  let build = try standIn(program, destination: "platform=iOS Simulator,id=\(device)")
  defer { build.terminate() }
  try queue.eventually {
    (try queue.status()["outside"] as? [[String: Any]] ?? []).contains {
      $0["pid"] as? Int == Int(build.processIdentifier)
    }
  }
  let outside = try #require((try queue.status()["outside"] as? [[String: Any]])?.first)
  #expect(outside["counted"] as? Bool == true)
  #expect(outside["simulators"] as? [String] == ["simulator:" + device.lowercased()])

  // The build holds the one `heavy` slot and its device; other devices stay free.
  let heavy = try queue.acquire(["-r", "heavy", "--session", "a"])
  let sameDevice = try queue.acquire(["-r", "simulator:\(device)", "--session", "b"])
  let otherDevice = try queue.acquire(["-r", "simulator:BBBB", "--session", "c"])
  #expect(!heavy.running && !sameDevice.running && otherDevice.running)
  let waiting = try #require(try queue.status()["waiting"] as? [[String: Any]])
  #expect(waiting.first?["outside"] as? [Int] == [Int(build.processIdentifier)])
  let said = try queue.call(["wait", heavy.id, "--session", "a", "--timeout", "1s"])
  #expect(said.exitCode == 75)
  #expect(said.stdout.contains("outside the queue (apefakebuild pid \(build.processIdentifier))"))

  // One that ran past the limit is shown but no longer counted.
  queue.environment["APE_QUEUE_OUTSIDE_MAX_SECONDS"] = "1"
  sleep(2)
  #expect(try queue.ids("running").contains(heavy.id))
  #expect(try queue.ids("running").contains(sameDevice.id))
  queue.environment["APE_QUEUE_OUTSIDE_MAX_SECONDS"] = nil

  // A running `heavy` request without a process may be the one running it: with two slots, a
  // second request still gets the other.
  #expect(try queue.call(["capacity", "heavy", "2"]).exitCode == 0)
  let second = try queue.acquire(["-r", "heavy", "--session", "d"])
  #expect(second.running)

  // What a request's own command starts is inside the queue, not outside it.
  #expect(try queue.call(["release", second.id, "--session", "d"]).exitCode == 0)
  let wrapped = try queue.start(["-r", "heavy", "--session", "e", "--", program.path])
  defer { wrapped.terminate() }
  try queue.eventually {
    try queue.ids("running").count == 4
  }
  sleep(1)
  #expect((try queue.status()["outside"] as? [[String: Any]])?.count == 1)
}

@Test func aStrainedMacHoldsBackNormalWorkButNeverLeavesItIdle() throws {
  var queue = try Queue(["APE_QUEUE_HOLD_BACK": "1", "APE_QUEUE_MEMORY_PRESSURE": "critical"])
  defer { try? FileManager.default.removeItem(at: queue.home) }
  // Nothing runs yet, so the first job starts however strained the Mac is.
  let first = try queue.acquire(["-r", "simulator:A", "--session", "a"])
  #expect(first.running)
  let normal = try queue.acquire(["-r", "simulator:B", "--session", "b"])
  let high = try queue.acquire(["-r", "simulator:C", "--session", "c", "-p", "high"])
  let sketch = try queue.acquire(["-r", "sketch", "--session", "d"])
  let nested = try queue.acquire(["-r", "simulator:E", "--session", "a", "--in", first.id])
  let urgent = try queue.acquire(["-r", "simulator:F", "--session", "f", "-p", "urgent"])
  #expect(!normal.running)
  #expect(high.running && sketch.running && nested.running && urgent.running)
  let waiting = try #require(try queue.status()["waiting"] as? [[String: Any]])
  #expect(waiting.first?["held_back"] as? String == "memory pressure critical")
  #expect(try queue.status()["held_back"] as? String == "memory pressure critical")

  // Warning pressure holds back only when asked for; critical thermal state always does.
  queue.environment["APE_QUEUE_MEMORY_PRESSURE"] = "warning"
  queue.environment["APE_QUEUE_THERMAL"] = "serious"
  #expect(!(try queue.ids("running").contains(normal.id)))
  queue.environment["APE_QUEUE_THERMAL"] = "nominal"
  queue.environment["APE_QUEUE_HOLD_BACK"] = "warning"
  #expect(!(try queue.ids("running").contains(normal.id)))
  queue.environment["APE_QUEUE_HOLD_BACK"] = "1"
  #expect(try queue.ids("running").contains(normal.id))
}

@Test func runTakesTheSimulatorItsXcodebuildDestinationNames() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let device = "CCCCCCCC-0000-4000-8000-000000000002"
  let holder = try queue.acquire(["-r", "simulator:\(device)", "--session", "a"])
  #expect(holder.running)
  let command = [
    "--", "/bin/sh", "-c", "exit 0", "xcodebuild", "test", "-destination",
    "platform=iOS Simulator,id=\(device)",
  ]
  // The device is taken, so the test run waits for it although it named only `heavy`.
  let waited = try queue.call(["run", "-r", "heavy", "--session", "b", "--wait", "1s"] + command)
  #expect(waited.exitCode == 75)
  #expect(waited.stderr.contains("also takes simulator:\(device.lowercased()) and simulators"))
  let unchecked = try queue.call(
    ["run", "-r", "heavy", "--session", "b", "--no-auto-sim"] + command)
  #expect(unchecked.exitCode == 0)
  let byName = try queue.call([
    "run", "-r", "heavy", "--session", "b", "--", "/bin/sh", "-c", "exit 0", "xcodebuild",
    "test", "-destination", "platform=iOS Simulator,name=iPhone 17",
  ])
  #expect(byName.exitCode == 0)
  #expect(byName.stderr.contains("names its device by name"))
}

@Test func aBuildTakesNoSimulatorAndASessionKeepsTheDeviceItHolds() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let device = "DDDDDDDD-0000-4000-8000-000000000003"
  let holder = try queue.acquire([
    "-r", "simulators", "-r", "simulator:\(device)", "--session", "a",
  ])
  #expect(holder.running)
  // A build names the device without using it: it waits for `heavy` only.
  let build = try queue.call([
    "run", "-r", "heavy", "--session", "b", "--wait", "5s", "--", "/bin/sh", "-c", "exit 0",
    "xcodebuild", "build", "-destination", "platform=iOS Simulator,id=\(device)",
  ])
  #expect(build.exitCode == 0)
  #expect(!build.stderr.contains("also takes"))
  // The session holding the device runs its tests without `--in` instead of waiting for itself.
  let ownTests = try queue.call([
    "run", "-r", "heavy", "--session", "a", "--wait", "5s", "--", "/bin/sh", "-c", "exit 0",
    "xcodebuild", "test", "-destination", "platform=iOS Simulator,id=\(device)",
  ])
  #expect(ownTests.exitCode == 0)
  #expect(!ownTests.stderr.contains("also takes"))
}

@Test func aNestedNoPreemptStepShieldsTheTicketItRunsIn() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let parent = try queue.acquire(["-r", "heavy", "--session", "s"])
  let upload = try queue.acquire([
    "-r", "archive:app", "--session", "s", "--in", parent.id, "--no-preempt",
  ])
  #expect(parent.running && upload.running)
  let urgent = try queue.acquire(["-r", "heavy", "--session", "u", "-p", "urgent"])
  #expect(!urgent.running)
  // Taking the parent back would take the upload with it, so nobody is asked.
  #expect(try queue.call(["heartbeat", parent.id, "--session", "s"]).exitCode == 0)
  let running = try #require(try queue.status()["running"] as? [[String: Any]])
  #expect(running.allSatisfy { $0["yield_to"] == nil })
  // Once the step ends, the parent is asked as usual.
  #expect(try queue.call(["release", upload.id, "--session", "s"]).exitCode == 0)
  #expect(try queue.call(["heartbeat", parent.id, "--session", "s"]).exitCode == 76)
}

@Test func anUrgentRequestAsksNoHolderWhoseSlotAnOutsideBuildWouldTake() throws {
  let queue = try Queue(["APE_QUEUE_WATCH": "apefakeoffset"])
  defer { try? FileManager.default.removeItem(at: queue.home) }
  // An `acquire` holder without a process cancels one outside build, which may be its own.
  let holder = try queue.acquire(["-r", "heavy", "--session", "a"])
  #expect(holder.running)
  let program = try standInProgram("apefakeoffset", in: queue)
  let build = try standIn(program, destination: "generic/platform=iOS")
  defer { build.terminate() }
  try queue.eventually {
    (try queue.status()["outside"] as? [[String: Any]] ?? []).count == 1
  }
  let urgent = try queue.acquire(["-r", "heavy", "--session", "u", "-p", "urgent"])
  #expect(!urgent.running)
  // Taking the holder back would hand its slot to the outside build, not to the urgent request.
  #expect(try queue.call(["heartbeat", holder.id, "--session", "a"]).exitCode == 0)
}

@Test func anIdleBuildOutsideTheQueueKeepsItsSimulatorButGivesUpHeavy() throws {
  let queue = try Queue(["APE_QUEUE_WATCH": "apefakeidle", "APE_QUEUE_OUTSIDE_IDLE_SECONDS": "0"])
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let device = "EEEEEEEE-0000-4000-8000-000000000004"
  let program = try standInProgram("apefakeidle", in: queue)
  // A working test run whose own tree sits still is never idle: only an orphan is.
  let working = try standIn(program, destination: "platform=iOS Simulator,id=\(device)")
  try queue.eventually {
    (try queue.status()["outside"] as? [[String: Any]] ?? []).first?["counted"] as? Bool == true
  }
  #expect((try queue.status()["outside"] as? [[String: Any]])?.first?["idle"] as? Bool == false)
  working.terminate()
  working.waitUntilExit()
  // The stand-in sleeps, as a WebDriverAgent runner left behind by a dead driver does.
  let runner = try orphanedStandIn(program, destination: "platform=iOS Simulator,id=\(device)")
  defer { kill(runner, SIGTERM) }
  try queue.eventually {
    (try queue.status()["outside"] as? [[String: Any]] ?? []).first?["idle"] as? Bool == true
  }
  let outside = try #require((try queue.status()["outside"] as? [[String: Any]])?.first)
  #expect(outside["keys"] as? [String] == ["simulator:" + device.lowercased()])
  let heavy = try queue.acquire(["-r", "heavy", "--session", "a"])
  let sameDevice = try queue.acquire(["-r", "simulator:\(device)", "--session", "b"])
  #expect(heavy.running && !sameDevice.running)
}

@Test func aRunInsideARunIsNestedByItsProcess() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  // The script a `run` starts asks for the slot its own request holds, without `--in`.
  let result = try queue.call([
    "run", "-r", "heavy", "--session", "s", "--wait", "20s", "--", "/bin/sh", queueScript.path,
    "run", "-r", "heavy", "--session", "s", "--wait", "20s", "--", "/bin/sh", "-c", "exit 0",
  ])
  #expect(result.exitCode == 0, "\(result.stderr)")
  #expect(result.stderr.contains("nested in q-"))
}

@Test func aRunInsideAnotherSessionsRunEndsAtOnceAsADeadlock() throws {
  let queue = try Queue()
  defer { try? FileManager.default.removeItem(at: queue.home) }
  // Another session cannot nest in the outer request, so the inner one would wait for the slot
  // of the request that waits for it; the queue ends it at once instead of after its `--wait`.
  let started = Date()
  let result = try queue.call([
    "run", "-r", "heavy", "--session", "outer", "--wait", "20s", "--", "/bin/sh",
    queueScript.path, "run", "-r", "heavy", "--session", "inner", "--wait", "60s", "--",
    "/bin/sh", "-c", "exit 0",
  ])
  #expect(result.exitCode == 75)
  #expect(result.stderr.contains("closed a wait cycle"), "\(result.stderr)")
  #expect(Date().timeIntervalSince(started) < 50)
  #expect(
    (try queue.status()["recent"] as? [[String: Any]] ?? []).contains {
      $0["event"] as? String == "deadlock"
    })
}

@Test func workThatMadeWayKeepsItsPlaceAndIsAskedOnlyUpToTheLimit() throws {
  let queue = try Queue(["APE_QUEUE_PREEMPT_LIMIT": "1"])
  defer { try? FileManager.default.removeItem(at: queue.home) }
  let work = try queue.acquire(["-r", "heavy", "--session", "a", "--label", "work"])
  let later = try queue.acquire(["-r", "heavy", "--session", "b", "--label", "later"])
  let urgent = try queue.acquire(["-r", "heavy", "--session", "u", "-p", "urgent"])
  #expect(work.running && !later.running && !urgent.running)
  #expect(try queue.call(["heartbeat", work.id, "--session", "a"]).exitCode == 76)
  #expect(try queue.call(["release", work.id, "--session", "a"]).exitCode == 0)
  #expect(try queue.ids("running") == [urgent.id])
  // Queued again, the same work goes ahead of the request that came after it.
  let again = try queue.acquire(["-r", "heavy", "--session", "a", "--label", "work"])
  #expect(try queue.ids("waiting") == [again.id, later.id])
  #expect(try queue.call(["release", urgent.id, "--session", "u"]).exitCode == 0)
  #expect(try queue.ids("running") == [again.id])
  // It made way once, the limit here, so a new urgent request waits instead of asking again.
  let next = try queue.acquire(["-r", "heavy", "--session", "v", "-p", "urgent"])
  #expect(!next.running)
  #expect(try queue.call(["heartbeat", again.id, "--session", "a"]).exitCode == 0)
}
