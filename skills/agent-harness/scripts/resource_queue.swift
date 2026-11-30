import Darwin
import Foundation

// Host-wide priority queue for the resources agent sessions share on one Mac: heavy build and
// test slots, Simulator devices, a DerivedData folder, the Sketch app, an archive lane.
//
//   resource-queue.sh run --resource <key> [--resource <key>...] [--priority <level>]
//                         [--label <text>] [--wait <duration>] [--in <ticket>]
//                         -- <command> [arguments...]
//   resource-queue.sh acquire --resource <key>... [--priority <level>] [--label <text>]
//                             [--ttl <duration>] [--in <ticket>]
//   resource-queue.sh wait <ticket> [--timeout <duration>]
//   resource-queue.sh heartbeat <ticket> [--ttl <duration>]
//   resource-queue.sh release <ticket> [--force]
//   resource-queue.sh status [--json | --brief] [--resource <key>]
//   resource-queue.sh capacity [<key> <slots>]
//   resource-queue.sh host [--apply] [--json]
//   resource-queue.sh prune
//
// One JSON state file under `APE_QUEUE_HOME` (else
// `~/Library/Application Support/apple-platform-engineer/resource-queue`) holds every request,
// changed only while holding an exclusive `flock` on the file beside it. A request names one or
// more resource keys and is granted when each key has a free slot (one per key unless `capacity`
// says otherwise) and no request ahead of it wants any of the same keys. Every request takes its
// turn, two requests of one session included. The one exception is a request nested in a running
// one with `--in <ticket>`: the keys that ticket holds are free for it and take no second slot,
// and it does not wait behind earlier waiting requests, which may be waiting for that ticket.
// Requests are ordered by
// priority (`urgent`, `high`, `normal`, `low`), then by arrival; a `normal` or `low` request
// rises one level for every `APE_QUEUE_AGING_SECONDS` (900) it waits, up to `high`, so it cannot
// starve.
//
// Every command first drops the requests whose owner is gone, then grants what became free:
//   - a `run` request lives while its wrapper or its command is alive (pid and start time);
//   - an `acquire` request lives until `--ttl` (15m) after its last `acquire`, `wait` or
//     `heartbeat`, whether it is waiting or running.
// Dropped requests stay in `status` under `recent` with the reason.
//
// `host` reads this Mac's cores and memory and prints how many `heavy` jobs and how many
// Simulators in use (`simulators`) it should carry at once; `--apply` stores them as capacities.
//
// Exit status: 0 done; 64 usage; 69 no such ticket; 73 the state cannot be read or written;
// 75 still waiting at the timeout, the state lock stayed busy, or the queue is full; 77 another
// session's ticket. `run` returns its command's own status once the command has started, or 127
// when it cannot start; the wrapper script exits 125 when it cannot compile this file.
//
// Limits: the queue is cooperative. It orders the sessions that use it and cannot see work
// started without it. A `run` wrapper killed with SIGKILL keeps its ticket until its command
// ends too.

// MARK: - Model

struct ProcessIdentity: Codable, Equatable {
  var pid: Int32
  /// When the process started, seconds since 1970, so a reused pid is not taken for it.
  var started: Int
}

struct Ticket: Codable {
  var id: String
  var sequence: Int
  var resources: [String]
  var priority: Int
  var label: String
  var session: String
  var client: String
  var cwd: String
  var enqueuedAt: Double
  var grantedAt: Double?
  var heartbeatAt: Double
  var ttl: Double
  var processes: [ProcessIdentity]
  /// The running request this one is nested in (`--in`), or nil.
  var parent: String?

  var isRunning: Bool { grantedAt != nil }

  enum CodingKeys: String, CodingKey {
    case id, sequence, resources, priority, label, session, client, cwd, ttl, processes, parent
    case enqueuedAt = "enqueued_at"
    case grantedAt = "granted_at"
    case heartbeatAt = "heartbeat_at"
  }
}

struct Event: Codable {
  var at: Double
  var kind: String
  var id: String
  var session: String
  var client: String
  var label: String
  var resources: [String]
}

struct QueueState: Codable {
  var version = 1
  var sequence = 0
  var capacities = [String: Int]()
  var tickets = [Ticket]()
  var recent = [Event]()
}

struct Failure: Error {
  var code: Int32
  var message: String
}

let priorityNames = ["urgent", "high", "normal", "low"]
let defaultPriority = 2
let maximumTickets = 200
let maximumRecent = 30
let maximumDuration: Double = 24 * 3600

let environment = ProcessInfo.processInfo.environment

func number(_ name: String, default value: Double) -> Double {
  environment[name].flatMap(Double.init).flatMap { $0 >= 0 ? $0 : nil } ?? value
}

/// Seconds a `normal` or `low` request waits before it rises one priority level; 0 turns it off.
let agingInterval = number("APE_QUEUE_AGING_SECONDS", default: 900)
/// How often a waiting `run` or `wait` looks again.
let pollInterval = max(0.05, number("APE_QUEUE_POLL_MS", default: 1000) / 1000)
/// How long a command waits for the state lock before it gives up with status 75.
let lockPatience = number("APE_QUEUE_LOCK_SECONDS", default: 15)

let home = environment["HOME"] ?? NSHomeDirectory()
let queueHome = URL(
  fileURLWithPath: environment["APE_QUEUE_HOME"]
    ?? home + "/Library/Application Support/apple-platform-engineer/resource-queue")
let stateFile = queueHome.appendingPathComponent("state.json")
let lockFile = queueHome.appendingPathComponent("state.lock")

// MARK: - Text

func say(_ text: String) {
  FileHandle.standardError.write(Data("resource-queue: \(text)\n".utf8))
}

func emit(_ text: String) {
  FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

/// One line without control characters, so a label never forges a status line.
func oneLine(_ text: String, limit: Int) -> String {
  let scalars = text.unicodeScalars.map {
    CharacterSet.controlCharacters.union(.newlines).contains($0) ? " " : Character($0)
  }
  return String(String(scalars).trimmingCharacters(in: .whitespaces).prefix(limit))
}

/// Seconds in a duration such as `90s`, `30m` or `2h`, at most 24 hours; nil when it is not one.
func seconds(_ text: String) -> Double? {
  guard let unit = text.last, let value = Double(text.dropLast()), value.isFinite, value > 0
  else { return nil }
  let factor: Double
  switch unit {
  case "s": factor = 1
  case "m": factor = 60
  case "h": factor = 3600
  default: return nil
  }
  return value * factor <= maximumDuration ? value * factor : nil
}

func span(_ interval: Double) -> String {
  let total = max(0, Int(interval))
  switch total {
  case ..<60: return "\(total)s"
  case ..<3600: return "\(total / 60)m"
  default: return "\(total / 3600)h \(total % 3600 / 60)m"
  }
}

/// A resource key in its one spelling: lowercased, and an absolute or `~` path after the first
/// `:` resolved through symlinks, so two spellings of one folder are one resource.
func resourceKey(_ raw: String) throws -> String {
  let text = oneLine(raw, limit: 400)
  var kind = text
  var value: String?
  if let colon = text.firstIndex(of: ":") {
    kind = String(text[..<colon])
    value = String(text[text.index(after: colon)...])
  }
  guard !kind.isEmpty, kind.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }),
    value != ""
  else {
    throw Failure(
      code: 64, message: "'\(raw)' is not a resource key such as heavy or simulator:<UDID>")
  }
  if var path = value, path.hasPrefix("/") || path.hasPrefix("~") {
    if path.hasPrefix("~") { path = home + path.dropFirst() }
    value = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
  }
  return (kind + (value.map { ":" + $0 } ?? "")).lowercased()
}

func who(_ ticket: Ticket) -> String {
  "\(ticket.client):\(ticket.session)"
}

func whoShort(_ ticket: Ticket) -> String {
  let id = ticket.session.hasPrefix("local_") ? ticket.session.dropFirst(6) : ticket.session[...]
  return "\(ticket.client):\(id.prefix(8))"
}

func quoted(_ label: String) -> String {
  label.isEmpty ? "" : " \"\(label)\""
}

// MARK: - Liveness and order

/// When a live process started; nil when there is no such process or it is a zombie.
func startTime(of pid: Int32) -> Int? {
  var info = proc_bsdinfo()
  let size = Int32(MemoryLayout<proc_bsdinfo>.size)
  guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != SZOMB
  else { return nil }
  return Int(info.pbi_start_tvsec)
}

func isAlive(_ process: ProcessIdentity) -> Bool {
  startTime(of: process.pid) == process.started
}

func identity(of pid: Int32) -> ProcessIdentity? {
  startTime(of: pid).map { ProcessIdentity(pid: pid, started: $0) }
}

func record(_ kind: String, _ ticket: Ticket, in state: inout QueueState, now: Double) {
  state.recent.append(
    Event(
      at: now, kind: kind, id: ticket.id, session: ticket.session, client: ticket.client,
      label: ticket.label, resources: ticket.resources))
  if state.recent.count > maximumRecent {
    state.recent.removeFirst(state.recent.count - maximumRecent)
  }
}

/// Drops the requests whose owner is gone: no live process for a `run` request, an expired lease
/// for an `acquire` request.
func prune(_ state: inout QueueState, now: Double) {
  var kept = [Ticket]()
  for ticket in state.tickets {
    var reason: String?
    if !ticket.processes.isEmpty {
      if !ticket.processes.contains(where: isAlive) {
        reason = ticket.isRunning ? "owner_exited" : "waiter_exited"
      }
    } else if now >= ticket.heartbeatAt + ticket.ttl {
      reason = ticket.isRunning ? "lease_expired" : "waiter_expired"
    }
    if let reason { record(reason, ticket, in: &state, now: now) } else { kept.append(ticket) }
  }
  state.tickets = kept
}

func effectivePriority(_ ticket: Ticket, now: Double) -> Int {
  guard ticket.priority > 1, agingInterval > 0 else { return ticket.priority }
  return max(1, ticket.priority - Int((now - ticket.enqueuedAt) / agingInterval))
}

/// The waiting requests in the order they will be granted.
func waiting(_ state: QueueState, now: Double) -> [Ticket] {
  state.tickets.filter { !$0.isRunning }.sorted {
    let left = (effectivePriority($0, now: now), $0.sequence)
    let right = (effectivePriority($1, now: now), $1.sequence)
    return left < right
  }
}

func capacity(of resource: String, in state: QueueState) -> Int {
  max(1, state.capacities[resource] ?? 1)
}

/// Grants every waiting request whose resources all have a free slot, in order. A request that
/// must keep waiting holds its place on each resource it still needs, so a later one cannot pass
/// it. A nested request passes them: it waits only for running holders, never for a waiter that
/// may itself be waiting for the request it is nested in, so no two requests wait for each other.
func grant(_ state: inout QueueState, now: Double) {
  var inUse = slotsInUse(state)
  var held = Set<String>()
  for ticket in waiting(state, now: now) {
    let needed = stillNeeded(by: ticket, in: state)
    let nested = !enclosing(ticket, in: state).isEmpty
    let free = needed.allSatisfy {
      (nested || !held.contains($0)) && inUse[$0, default: 0] < capacity(of: $0, in: state)
    }
    guard free, let index = state.tickets.firstIndex(where: { $0.id == ticket.id }) else {
      held.formUnion(needed)
      continue
    }
    state.tickets[index].grantedAt = now
    for resource in needed { inUse[resource, default: 0] += 1 }
  }
}

/// The running requests a request is nested in, innermost first; empty when it is not nested or
/// its parent no longer runs.
func enclosing(_ ticket: Ticket, in state: QueueState) -> [Ticket] {
  var chain = [Ticket]()
  var next = ticket.parent
  while let id = next, !chain.contains(where: { $0.id == id }),
    let parent = state.tickets.first(where: { $0.id == id && $0.isRunning })
  {
    chain.append(parent)
    next = parent.parent
  }
  return chain
}

/// The resources a request needs slots for: those it names, less the ones the requests it is
/// nested in already hold.
func stillNeeded(by ticket: Ticket, in state: QueueState) -> [String] {
  let covered = Set(enclosing(ticket, in: state).flatMap(\.resources))
  return ticket.resources.filter { !covered.contains($0) }
}

/// The slots each key has in use: every running request counts the keys it needs, so a nested
/// request takes no second slot for a key its parent holds.
func slotsInUse(_ state: QueueState) -> [String: Int] {
  var inUse = [String: Int]()
  for ticket in state.tickets where ticket.isRunning {
    for resource in stillNeeded(by: ticket, in: state) { inUse[resource, default: 0] += 1 }
  }
  return inUse
}

/// The requests a waiting one is behind: those running on a resource it needs, then, unless it
/// is nested, the waiting ones ahead of it that need one too.
func ahead(of ticket: Ticket, in state: QueueState, now: Double) -> [Ticket] {
  let wanted = Set(stillNeeded(by: ticket, in: state))
  let running = state.tickets.filter { $0.isRunning && !wanted.isDisjoint(with: $0.resources) }
  guard enclosing(ticket, in: state).isEmpty else { return running }
  let earlier = waiting(state, now: now).prefix { $0.id != ticket.id }.filter {
    !wanted.isDisjoint(with: stillNeeded(by: $0, in: state))
  }
  return running + earlier
}

func position(of ticket: Ticket, in state: QueueState, now: Double) -> Int {
  (waiting(state, now: now).firstIndex { $0.id == ticket.id } ?? 0) + 1
}

// MARK: - State file

func encoder() -> JSONEncoder {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
  return encoder
}

/// Runs `body` on the state while holding the queue's lock: drops requests whose owner is gone,
/// applies the change, grants what became free and saves when anything changed.
func withState<Result>(_ body: (inout QueueState, Double) throws -> Result) throws -> Result {
  do {
    try FileManager.default.createDirectory(
      at: queueHome, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
  } catch {
    throw Failure(
      code: 73, message: "cannot create \(queueHome.path): \(error.localizedDescription)")
  }
  let descriptor = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
  guard descriptor >= 0 else {
    throw Failure(
      code: 73, message: "cannot open \(lockFile.path): \(String(cString: strerror(errno)))")
  }
  defer { close(descriptor) }
  let patience = Date().addingTimeInterval(lockPatience)
  while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
    guard Date() < patience else {
      throw Failure(
        code: 75, message: "the queue state stayed locked for \(span(lockPatience)); try again")
    }
    usleep(20_000)
  }
  defer { flock(descriptor, LOCK_UN) }

  var state = QueueState()
  var before: Data?
  if FileManager.default.fileExists(atPath: stateFile.path) {
    // Only a missing file is an empty queue. An unreadable one may hold live requests, and
    // starting from nothing would hand their slots out a second time.
    do {
      before = try Data(contentsOf: stateFile)
    } catch {
      throw Failure(
        code: 73, message: "cannot read \(stateFile.path): \(error.localizedDescription)")
    }
  }
  if let before {
    do {
      state = try JSONDecoder().decode(QueueState.self, from: before)
    } catch {
      throw Failure(
        code: 73,
        message: "\(stateFile.path) is not a queue state (\(error.localizedDescription)); "
          + "inspect it before moving it aside")
    }
  }
  let now = Date().timeIntervalSince1970
  prune(&state, now: now)
  // Granted before `body` too, so it sees who runs now that the dropped requests are gone.
  grant(&state, now: now)
  let result = try body(&state, now)
  grant(&state, now: now)
  let after = try encoder().encode(state)
  if after != before {
    do {
      try after.write(to: stateFile, options: .atomic)
    } catch {
      throw Failure(
        code: 73, message: "cannot write \(stateFile.path): \(error.localizedDescription)")
    }
  }
  return result
}

// MARK: - Arguments

struct Options {
  var resources = [String]()
  var priority = defaultPriority
  var label = ""
  var ttl: Double = 900
  var wait: Double?
  var session: String
  var client: String
  var json = false
  var brief = false
  var force = false
  var apply = false
  var parent: String?
  var positional = [String]()
  var command = [String]()
}

func parse(_ arguments: [String]) throws -> Options {
  var options = Options(
    session: environment["APE_QUEUE_SESSION"] ?? environment["CLAUDE_CODE_SESSION_ID"]
      ?? "pid-\(getppid())",
    client: environment["APE_QUEUE_CLIENT"]
      ?? (environment["CLAUDECODE"] == "1" ? "claude" : "agent"))
  var rest = arguments[...]
  func value(_ name: String) throws -> String {
    guard let next = rest.popFirst() else {
      throw Failure(code: 64, message: "\(name) needs a value")
    }
    return next
  }
  func duration(_ name: String) throws -> Double {
    let text = try value(name)
    guard let parsed = seconds(text) else {
      throw Failure(
        code: 64, message: "\(name) \(text) is not a duration such as 90s, 30m or 2h (at most 24h)")
    }
    return parsed
  }
  while let argument = rest.popFirst() {
    switch argument {
    case "--":
      options.command = Array(rest)
      rest = []
    case "--resource", "-r":
      options.resources.append(try resourceKey(try value(argument)))
    case "--priority", "-p":
      let name = try value(argument).lowercased()
      guard let level = priorityNames.firstIndex(of: name) else {
        throw Failure(
          code: 64, message: "--priority is one of \(priorityNames.joined(separator: ", "))")
      }
      options.priority = level
    case "--label", "-l": options.label = oneLine(try value(argument), limit: 80)
    case "--ttl": options.ttl = try duration(argument)
    case "--in": options.parent = oneLine(try value(argument), limit: 20)
    case "--wait", "--timeout": options.wait = try duration(argument)
    case "--session": options.session = oneLine(try value(argument), limit: 80)
    case "--client": options.client = oneLine(try value(argument), limit: 20)
    case "--json": options.json = true
    case "--brief": options.brief = true
    case "--force": options.force = true
    case "--apply": options.apply = true
    case _ where argument.hasPrefix("-"):
      throw Failure(code: 64, message: "unknown option \(argument)")
    default: options.positional.append(argument)
    }
  }
  options.resources = Array(Set(options.resources)).sorted()
  return options
}

func newTicket(
  _ options: Options, processes: [ProcessIdentity], in state: inout QueueState, now: Double
)
  throws -> Ticket
{
  guard !options.resources.isEmpty else {
    throw Failure(
      code: 64, message: "name at least one --resource, such as heavy or simulator:<UDID>")
  }
  guard state.tickets.count < maximumTickets else {
    throw Failure(code: 75, message: "the queue already holds \(maximumTickets) requests")
  }
  if let parent = options.parent {
    guard let holder = state.tickets.first(where: { $0.id == parent }), holder.isRunning else {
      throw Failure(
        code: 69,
        message: "--in \(parent) names no running request; acquire it first, or run without --in")
    }
    guard holder.session == options.session else {
      throw Failure(
        code: 77,
        message:
          "--in \(parent) belongs to \(who(holder)), not \(options.client):\(options.session)")
    }
  }
  state.sequence += 1
  var generator = SystemRandomNumberGenerator()
  let ticket = Ticket(
    id: "q-" + String(format: "%08x", UInt32.random(in: .min ... .max, using: &generator)),
    sequence: state.sequence, resources: options.resources, priority: options.priority,
    label: options.label, session: options.session, client: options.client,
    cwd: FileManager.default.currentDirectoryPath, enqueuedAt: now, grantedAt: nil,
    heartbeatAt: now, ttl: options.ttl, processes: processes, parent: options.parent)
  state.tickets.append(ticket)
  return ticket
}

func ticketID(_ options: Options) throws -> String {
  guard let id = options.positional.first else {
    throw Failure(code: 64, message: "name the ticket, such as q-1a2b3c4d")
  }
  return id
}

func missing(_ id: String) -> Failure {
  Failure(
    code: 69,
    message: "no ticket \(id): it was released, or dropped when its owner stopped or its lease "
      + "ran out. Run `status` for the reason and acquire again.")
}

// MARK: - Reports

/// What one request looks like to `status --json`.
func object(_ ticket: Ticket, in state: QueueState, now: Double) -> [String: Any] {
  var object: [String: Any] = [
    "id": ticket.id, "state": ticket.isRunning ? "running" : "waiting",
    "resources": ticket.resources, "priority": priorityNames[min(3, max(0, ticket.priority))],
    "label": ticket.label, "session": ticket.session, "client": ticket.client, "cwd": ticket.cwd,
    "age_seconds": Int(now - ticket.enqueuedAt), "pids": ticket.processes.map { Int($0.pid) },
    "parent": ticket.parent ?? NSNull(),
  ]
  if let granted = ticket.grantedAt {
    object["running_seconds"] = Int(now - granted)
  } else {
    object["position"] = position(of: ticket, in: state, now: now)
    object["effective_priority"] =
      priorityNames[min(3, max(0, effectivePriority(ticket, now: now)))]
    object["ahead"] = ahead(of: ticket, in: state, now: now).map(\.id)
  }
  if ticket.processes.isEmpty {
    object["lease_seconds_left"] = Int(ticket.heartbeatAt + ticket.ttl - now)
  }
  return object
}

func line(_ ticket: Ticket, in state: QueueState, now: Double) -> String {
  var parts = [
    ticket.id, ticket.resources.joined(separator: ", "),
    priorityNames[min(3, max(0, ticket.priority))], who(ticket) + quoted(ticket.label),
  ]
  if let granted = ticket.grantedAt {
    parts.append("running \(span(now - granted)), queued \(span(now - ticket.enqueuedAt)) ago")
  } else {
    let blockers = ahead(of: ticket, in: state, now: now).map(\.id)
    parts.append(
      "waiting \(span(now - ticket.enqueuedAt))"
        + (blockers.isEmpty ? "" : ", behind \(blockers.joined(separator: " "))"))
  }
  parts.append(
    ticket.processes.isEmpty
      ? "lease \(span(ticket.heartbeatAt + ticket.ttl - now)) left"
      : "pid \(ticket.processes.map { String($0.pid) }.joined(separator: ","))")
  parts.append(ticket.cwd.hasPrefix(home) ? "~" + ticket.cwd.dropFirst(home.count) : ticket.cwd)
  return parts.joined(separator: "  ")
}

/// Where a request stands, for the session that just asked.
func standing(_ ticket: Ticket, in state: QueueState, now: Double) -> String {
  let resources = ticket.resources.joined(separator: ", ")
  guard !ticket.isRunning else { return "\(ticket.id) running \(resources)" }
  let blockers = ahead(of: ticket, in: state, now: now).map {
    "\($0.id) \(whoShort($0))\(quoted($0.label)) "
      + ($0.grantedAt.map { "running \(span(now - $0))" } ?? "waiting")
  }
  return "\(ticket.id) waiting position \(position(of: ticket, in: state, now: now)) \(resources)"
    + (blockers.isEmpty ? "" : " (ahead: \(blockers.joined(separator: "; ")))")
}

func report(_ ticket: Ticket, in state: QueueState, now: Double, json: Bool) throws {
  if json {
    let data = try JSONSerialization.data(
      withJSONObject: object(ticket, in: state, now: now),
      options: [.sortedKeys, .withoutEscapingSlashes])
    emit(String(decoding: data, as: UTF8.self))
  } else {
    emit(standing(ticket, in: state, now: now))
  }
}

func status(_ options: Options) throws {
  let (state, now) = try withState { state, now in (state, now) }
  let filter = Set(options.resources)
  let shown = state.tickets.filter { filter.isEmpty || !filter.isDisjoint(with: $0.resources) }
  let running = shown.filter(\.isRunning).sorted { $0.sequence < $1.sequence }
  let order = waiting(state, now: now).filter { ticket in shown.contains { $0.id == ticket.id } }
  if options.json {
    // Not named `object`: that would shadow `object(_:in:now:)` inside its own initializer,
    // which older compilers, such as the one CI type-checks with, reject.
    let listing: [String: Any] = [
      "now": Int(now), "default_capacity": 1, "capacities": state.capacities,
      "running": running.map { object($0, in: state, now: now) },
      "waiting": order.map { object($0, in: state, now: now) },
      "recent": state.recent.map {
        [
          "at": Int($0.at), "event": $0.kind, "id": $0.id, "session": $0.session,
          "client": $0.client, "label": $0.label, "resources": $0.resources,
        ] as [String: Any]
      },
    ]
    let data = try JSONSerialization.data(
      withJSONObject: listing, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    emit(String(decoding: data, as: UTF8.self))
    return
  }
  if options.brief {
    guard !shown.isEmpty else { return }
    func short(_ ticket: Ticket) -> String {
      "\(ticket.id) \(ticket.resources.joined(separator: "+")) \(whoShort(ticket))"
        + quoted(ticket.label) + " "
        + span(now - (ticket.grantedAt ?? ticket.enqueuedAt))
    }
    var parts = ["\(running.count) running"]
    if !running.isEmpty { parts[0] += " (\(running.map(short).joined(separator: "; ")))" }
    parts.append("\(order.count) waiting")
    if let next = order.first {
      parts[1] += " (next: \(short(next)) \(priorityNames[min(3, max(0, next.priority))]))"
    }
    emit(parts.joined(separator: ", "))
    return
  }
  emit("Resource queue: \(running.count) running, \(order.count) waiting")
  if !running.isEmpty {
    emit("RUNNING")
    for ticket in running { emit("  " + line(ticket, in: state, now: now)) }
  }
  if !order.isEmpty {
    emit("WAITING (in grant order)")
    for (index, ticket) in order.enumerated() {
      emit("  \(index + 1). " + line(ticket, in: state, now: now))
    }
  }
  let limits = state.capacities.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
  emit("CAPACITY  " + (limits + ["every other resource 1"]).joined(separator: ", "))
  let dropped = state.recent.filter { $0.kind != "released" }
  if !dropped.isEmpty {
    emit("RECENTLY DROPPED")
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    for event in dropped.suffix(8) {
      emit(
        "  \(formatter.string(from: Date(timeIntervalSince1970: event.at))) \(event.id) "
          + "\(event.kind) \(event.client):\(event.session)\(quoted(event.label)) "
          + event.resources.joined(separator: ", "))
    }
  }
}

// MARK: - Host sizing

struct HostSize {
  var cores: Int
  var performanceCores: Int
  var memoryGB: Int

  /// Builds, test runs and archives that fit at once: one below 8 performance cores, two from
  /// 8, three from 12, and never more than one per 16 GB of memory.
  var heavy: Int {
    let byCores = performanceCores >= 12 ? 3 : performanceCores >= 8 ? 2 : 1
    return max(1, min(byCores, memoryGB / 16))
  }

  /// Simulators sessions may use at once: one below 8 cores or 24 GB, two from there, three
  /// from 12 cores and 48 GB.
  var simulators: Int {
    if cores >= 12 && memoryGB >= 48 { return 3 }
    return cores >= 8 && memoryGB >= 24 ? 2 : 1
  }
}

func sysctlNumber(_ name: String) -> UInt64? {
  var value: UInt64 = 0
  var size = MemoryLayout<UInt64>.size
  guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
  return value
}

func hostSize() -> HostSize {
  func override(_ name: String) -> Int? {
    environment[name].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
  }
  let cores = override("APE_QUEUE_HOST_CORES") ?? ProcessInfo.processInfo.activeProcessorCount
  return HostSize(
    cores: cores,
    performanceCores: override("APE_QUEUE_HOST_PERFORMANCE_CORES")
      ?? sysctlNumber("hw.perflevel0.physicalcpu").map(Int.init) ?? cores,
    memoryGB: override("APE_QUEUE_HOST_MEMORY_GB")
      ?? Int((sysctlNumber("hw.memsize") ?? 0) / 1_073_741_824))
}

func host(_ options: Options) throws {
  let size = hostSize()
  let recommended = ["heavy": size.heavy, "simulators": size.simulators]
  let state = try withState { state, _ -> QueueState in
    if options.apply {
      for (key, slots) in recommended { state.capacities[key] = slots == 1 ? nil : slots }
    }
    return state
  }
  let configured = recommended.keys.reduce(into: [String: Int]()) {
    $0[$1] = capacity(of: $1, in: state)
  }
  var averages = [Double](repeating: 0, count: 3)
  let load = getloadavg(&averages, 3) > 0 ? averages[0] : 0
  if options.json {
    let object: [String: Any] = [
      "cores": size.cores, "performance_cores": size.performanceCores,
      "memory_gb": size.memoryGB, "load": load, "recommended": recommended,
      "configured": configured,
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    emit(String(decoding: data, as: UTF8.self))
    return
  }
  func listed(_ values: [String: Int]) -> String {
    values.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
  }
  emit(
    "Host: \(size.cores) cores (\(size.performanceCores) performance), \(size.memoryGB) GB memory, "
      + String(format: "load %.0f", load))
  emit("Recommended at once: \(listed(recommended))")
  emit(
    "Configured:          \(listed(configured))"
      + (configured == recommended ? "" : "  (host --apply stores the recommended values)"))
}

// MARK: - Commands

/// The signal that asked this process to stop, 0 until one arrives.
var stopSignal: Int32 = 0

func drop(_ id: String, as kind: String) {
  _ = try? withState { state, now in
    guard let index = state.tickets.firstIndex(where: { $0.id == id }) else { return }
    record(kind, state.tickets.remove(at: index), in: &state, now: now)
  }
}

/// Queues the command, waits for its turn, runs it and releases the request when it ends.
func run(_ options: Options) throws -> Int32 {
  guard !options.command.isEmpty else {
    throw Failure(code: 64, message: "run needs `-- <command>`")
  }
  guard let own = identity(of: getpid()) else {
    throw Failure(code: 73, message: "cannot read this process's start time")
  }
  for signal in [SIGTERM, SIGINT, SIGHUP] {
    Darwin.signal(signal) { received in stopSignal = received }
  }
  let limit = options.wait ?? 1800
  let first = try withState { state, now -> (Ticket, String, [String]) in
    let created = try newTicket(options, processes: [own], in: &state, now: now)
    grant(&state, now: now)
    let current = state.tickets.first { $0.id == created.id } ?? created
    return (
      current, standing(current, in: state, now: now),
      ahead(of: current, in: state, now: now).map(\.id)
    )
  }
  var ticket = first.0
  let said = first.1
  var blockers = first.2
  let id = ticket.id
  if !ticket.isRunning { say(said + "; waiting at most \(span(limit))") }
  let giveUp = Date().addingTimeInterval(limit)
  while !ticket.isRunning {
    if stopSignal != 0 {
      drop(id, as: "cancelled")
      return 128 + stopSignal
    }
    guard Date() < giveUp else {
      drop(id, as: "wait_timeout")
      say("\(id) was still waiting after \(span(limit)) and left the queue; nothing ran")
      return 75
    }
    usleep(useconds_t(pollInterval * 1_000_000))
    let (current, standingNow, blockersNow) = try withState {
      state, now -> (Ticket?, String, [String]) in
      guard let current = state.tickets.first(where: { $0.id == id }) else { return (nil, "", []) }
      return (
        current, standing(current, in: state, now: now),
        ahead(of: current, in: state, now: now).map(\.id)
      )
    }
    guard let current else { throw missing(id) }
    // Said again only when who is ahead changed, not as the times in the text tick.
    if blockersNow != blockers, !current.isRunning { say(standingNow) }
    blockers = blockersNow
    ticket = current
  }
  let waited = Date().timeIntervalSince1970 - ticket.enqueuedAt
  if waited >= 1 { say("\(id) running after \(span(waited)) in the queue") }

  var child: pid_t = 0
  let argv = options.command.map { strdup($0) } + [nil]
  let spawned = posix_spawnp(&child, options.command[0], nil, nil, argv, environ)
  guard spawned == 0 else {
    drop(id, as: "released")
    say("cannot start \(options.command[0]): \(String(cString: strerror(spawned)))")
    return 127
  }
  if let started = identity(of: child) {
    _ = try? withState { state, _ in
      if let index = state.tickets.firstIndex(where: { $0.id == id }) {
        state.tickets[index].processes.append(started)
      }
    }
  }
  var forwarded: Int32 = 0
  var status: Int32 = 0
  while true {
    let result = waitpid(child, &status, WNOHANG)
    if result == child { break }
    if result < 0 && errno != EINTR { break }
    if stopSignal != 0 && forwarded != stopSignal {
      forwarded = stopSignal
      kill(child, stopSignal)
    }
    usleep(100_000)
  }
  drop(id, as: "released")
  let signal = status & 0x7f
  return signal == 0 ? (status >> 8) & 0xff : 128 + signal
}

func main(_ arguments: [String]) throws -> Int32 {
  guard let command = arguments.first else {
    throw Failure(
      code: 64,
      message:
        "usage: resource-queue.sh run|acquire|wait|heartbeat|release|status|capacity|host|prune ..."
    )
  }
  let options = try parse(Array(arguments.dropFirst()))
  switch command {
  case "run":
    return try run(options)
  case "acquire":
    try withState { state, now in
      let created = try newTicket(options, processes: [], in: &state, now: now)
      grant(&state, now: now)
      let current = state.tickets.first { $0.id == created.id } ?? created
      try report(current, in: state, now: now, json: options.json)
    }
  case "wait":
    let id = try ticketID(options)
    let limit = options.wait ?? 600
    let giveUp = Date().addingTimeInterval(limit)
    while true {
      let done = try withState { state, now -> Bool in
        guard let index = state.tickets.firstIndex(where: { $0.id == id }) else {
          throw missing(id)
        }
        state.tickets[index].heartbeatAt = now
        grant(&state, now: now)
        let current = state.tickets[index]
        if current.isRunning || Date() >= giveUp {
          try report(current, in: state, now: now, json: options.json)
        }
        return current.isRunning
      }
      if done { return 0 }
      guard Date() < giveUp else { return 75 }
      usleep(useconds_t(pollInterval * 1_000_000))
    }
  case "heartbeat":
    let id = try ticketID(options)
    let renew = arguments.contains("--ttl")
    try withState { state, now in
      guard let index = state.tickets.firstIndex(where: { $0.id == id }) else { throw missing(id) }
      state.tickets[index].heartbeatAt = now
      if renew { state.tickets[index].ttl = options.ttl }
      try report(state.tickets[index], in: state, now: now, json: options.json)
    }
  case "release":
    let id = try ticketID(options)
    try withState { state, now in
      guard let index = state.tickets.firstIndex(where: { $0.id == id }) else { throw missing(id) }
      let ticket = state.tickets[index]
      guard options.force || ticket.session == options.session else {
        throw Failure(
          code: 77,
          message: "\(id) belongs to \(who(ticket)), not \(options.client):\(options.session). "
            + (options.session.hasPrefix("pid-")
              ? "This call named no session: pass the --session the ticket was acquired with, "
                + "or set APE_QUEUE_SESSION. "
              : "Ask that session to release it. ")
            + "--force needs the user's approval.")
      }
      state.tickets.remove(at: index)
      record(
        options.force && ticket.session != options.session ? "force_released" : "released",
        ticket, in: &state, now: now)
      grant(&state, now: now)
      let next = state.tickets.filter { $0.grantedAt == now }.map {
        "\($0.id) \(whoShort($0))\(quoted($0.label))"
      }
      emit(
        "\(id) released" + (next.isEmpty ? "" : "; now running: \(next.joined(separator: "; "))"))
    }
  case "status":
    try status(options)
  case "capacity":
    if options.positional.isEmpty {
      try status(options)
    } else {
      guard options.positional.count == 2, let slots = Int(options.positional[1]),
        (1...64).contains(slots)
      else { throw Failure(code: 64, message: "usage: capacity <resource> <slots 1-64>") }
      let key = try resourceKey(options.positional[0])
      try withState { state, _ in state.capacities[key] = slots == 1 ? nil : slots }
      emit("\(key) capacity \(slots)")
    }
  case "host":
    try host(options)
  case "prune":
    let dropped = try withState { state, now in
      state.recent.filter { $0.at == now }
    }
    emit(
      dropped.isEmpty
        ? "nothing to drop"
        : dropped.map { "\($0.id) \($0.kind) \($0.client):\($0.session)\(quoted($0.label))" }
          .joined(separator: "\n"))
  default:
    throw Failure(code: 64, message: "unknown command \(command)")
  }
  return 0
}

do {
  exit(try main(Array(CommandLine.arguments.dropFirst())))
} catch let failure as Failure {
  say(failure.message)
  exit(failure.code)
} catch {
  say(error.localizedDescription)
  exit(73)
}
