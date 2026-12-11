import Darwin
import Foundation

// Host-wide priority queue for the resources agent sessions share on one Mac: heavy build and
// test slots, Simulator devices, a DerivedData folder, the Sketch app, an archive lane.
//
//   resource-queue.sh run --resource <key> [--resource <key>...] [--priority <level>]
//                         [--label <text>] [--wait <duration>] [--in <ticket>]
//                         [--no-preempt] [--no-auto-sim] -- <command> [arguments...]
//   resource-queue.sh acquire --resource <key>... [--priority <level>] [--label <text>]
//                             [--ttl <duration>] [--in <ticket>] [--no-preempt]
//   resource-queue.sh wait <ticket> [--timeout <duration>]
//   resource-queue.sh heartbeat <ticket> [--ttl <duration>]
//   resource-queue.sh release <ticket> [--force]
//   resource-queue.sh status [--json | --brief] [--resource <key>]
//   resource-queue.sh capacity [<key> <slots>]
//   resource-queue.sh host [--apply] [--json]
//   resource-queue.sh pool [--platform <name>] [--json]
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
// Preemption: a waiting `urgent` request that finds every slot of a key it needs taken asks
// running `normal` or `low` requests of other sessions to make way, the ones with the least
// priority and the shortest run first, only as many as it needs, and only when that frees every
// key it waits for. An asked request sees it in `heartbeat` and `wait` (status 76) and in
// `status`, and has `APE_QUEUE_PREEMPT_SECONDS` (120) to release at a safe point. After that
// the queue takes the request back as `preempted`, with every request nested in it; a `run`
// wrapper then stops its command with SIGTERM and exits 75. A request queued with `--no-preempt`,
// one a nested `--no-preempt` step runs in, and any `urgent` or `high` one, is never asked. The
// ask lapses when the `urgent` request no longer needs the slot.
//
// Outside the queue: every pass also reads the Mac. A watched process (`APE_QUEUE_WATCH`, default
// `xcodebuild`) that no request's process started takes a `heavy` slot, less one for each running
// `heavy` request without a process (an `acquire` holder may run it), and, when it runs tests,
// the Simulator its `-destination id=` names if no request holds that device. One whose process
// tree used under 5% of a core for `APE_QUEUE_OUTSIDE_IDLE_SECONDS` (5m), such as a WebDriverAgent runner
// left behind, keeps only its Simulator; one running longer than `APE_QUEUE_OUTSIDE_MAX_SECONDS`
// (2h) is shown but not counted, as likely stuck. While
// memory pressure is critical (`APE_QUEUE_HOLD_BACK=warning`: warning too) or the thermal state
// is serious, a waiting `normal` or `low` request for `heavy` or a Simulator is held back as long
// as something already runs on those keys; aging lifts it one level per step until it passes at
// `high`. `APE_QUEUE_HOLD_BACK=0` turns the hold off.
//
// `run` reads an xcodebuild test run's `-destination id=<UDID>` (a `test` or
// `test-without-building` action) and also takes `simulator:<UDID>` and `simulators`, except a
// device this session already holds, unless `--no-auto-sim`.
//
// Deadlocks and starvation: a request gets all its keys or none. A request made by a process a
// running request of the same session started is nested in it; another session's ends at once as
// `deadlock`, the youngest waiting request of the cycle. Work that made way keeps its place for an
// hour when queued again with the same resources and label, and is asked at most
// `APE_QUEUE_PREEMPT_LIMIT` (2) times.
//
// Every command first drops the requests whose owner is gone, then grants what became free:
//   - a `run` request lives while its wrapper or its command is alive (pid and start time);
//   - an `acquire` request lives until `--ttl` (15m) after its last `acquire`, `wait` or
//     `heartbeat`, whether it is waiting or running.
// Dropped requests stay in `status` under `recent` with the reason.
//
// `pool` lists the available Simulator devices by platform and runtime with each device's state,
// the request that holds it and how many wait for it, and marks what the pool rules discourage:
// a second device of one type on one runtime, a device named for a task, and a booted device no
// request holds. It only reads: one bounded `xcrun simctl list --json devices available`
// (`APE_QUEUE_SIMCTL_SECONDS`, 20) outside the state lock, then the queue.
//
// `host` reads this Mac's cores and memory and prints how many `heavy` jobs and how many
// Simulators in use (`simulators`) it should carry at once; `--apply` stores them as capacities.
//
// Exit status: 0 done; 64 usage; 69 no such ticket; 73 the state cannot be read or written;
// 75 still waiting at the timeout, the state lock stayed busy, the queue is full, or a `run`
// command was preempted; 76 the ticket runs but must make way for an `urgent` request; 77
// another session's ticket. `run` returns its command's own status once the command has started, or 127
// when it cannot start; the wrapper script exits 125 when it cannot compile this file.
//
// Limits: the queue is cooperative. It orders the sessions that use it and sees work started
// without it only as watched processes: builds inside Xcode.app, other tools and other Macs stay
// unseen. A `run` wrapper killed with SIGKILL keeps its ticket until its command ends too.

// MARK: - Model

struct ProcessIdentity: Codable, Hashable {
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
  /// `--no-preempt`: no `urgent` request asks this one to make way. Nil means it may be asked.
  var keep: Bool?
  /// The waiting `urgent` request this running one was asked to make way for, or nil.
  var yieldTo: String?
  /// When it must have released; after that the queue takes it back as `preempted`.
  var yieldBy: Double?
  /// How many times the work this request carries made way for an `urgent` request; nil for none.
  var yields: Int?

  var isRunning: Bool { grantedAt != nil }
  /// Asked to make way only while it is `normal` or `low`, was not queued with `--no-preempt`,
  /// and made way fewer than `APE_QUEUE_PREEMPT_LIMIT` times, so no stream of `urgent` requests
  /// keeps one piece of work from ever finishing.
  var isPreemptible: Bool {
    keep != true && priority >= defaultPriority && (yields ?? 0) < preemptLimit
  }

  enum CodingKeys: String, CodingKey {
    case id, sequence, resources, priority, label, session, client, cwd, ttl, processes, parent
    case enqueuedAt = "enqueued_at"
    case grantedAt = "granted_at"
    case heartbeatAt = "heartbeat_at"
    case keep = "no_preempt"
    case yieldTo = "yield_to"
    case yieldBy = "yield_by"
    case yields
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
  /// The place in line and queue time of a request that made way, so the same work queued
  /// again keeps them; nil for other events and in states written before 2.6.
  var sequence: Int?
  var enqueuedAt: Double?
  var yields: Int?
  /// Why it was dropped, for `deadlock`; or the request that took its place back, once one did.
  var detail: String?
}

struct QueueState: Codable {
  var version = 1
  var sequence = 0
  var capacities = [String: Int]()
  var tickets = [Ticket]()
  var recent = [Event]()
  /// The last CPU reading of each process outside the queue, keyed by `pid:start`, so a pass can
  /// tell a build that works from one that sits idle. Nil in states written before 2.6.
  var outsideActivity: [String: OutsideActivity]?
}

/// What the queue saw of a process outside it at the start of the current measuring window: the
/// CPU time its process tree had used, how many processes that tree held, when the window began,
/// and when the tree last worked.
struct OutsideActivity: Codable {
  var cpu: Double
  var members: Int
  var activeAt: Double
  /// When the window began; nil in records written before windows were measured.
  var since: Double?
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
/// How long a running request asked to make way for an `urgent` one has to release.
let preemptGrace = number("APE_QUEUE_PREEMPT_SECONDS", default: 120)
/// How many times one piece of work makes way before no `urgent` request asks it again.
let preemptLimit = Int(number("APE_QUEUE_PREEMPT_LIMIT", default: 2))
/// How long a request that made way keeps its place for the same work queued again.
let placeKept: Double = 3600
/// The exit status that tells a holder to release at a safe point and acquire again.
let yieldStatus: Int32 = 76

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

// MARK: - Outside the queue

/// Names of the processes that take a `heavy` slot when no request started them
/// (`APE_QUEUE_WATCH`, comma separated, default `xcodebuild`; empty turns the look off).
let watchedNames = Set(
  (environment["APE_QUEUE_WATCH"] ?? "xcodebuild").split(separator: ",").map {
    $0.trimmingCharacters(in: .whitespaces).lowercased()
  }.filter { !$0.isEmpty })
/// A watched process running longer than this is shown but no longer counted: it is more
/// likely stuck than building.
let outsideLimit = number("APE_QUEUE_OUTSIDE_MAX_SECONDS", default: 7200)
/// A watched process whose process tree used under 5% of a core for this long keeps its Simulator but gives
/// up its `heavy` slot: an Appium WebDriverAgent runner, for one, waits between commands and is
/// left behind when its driver dies.
let outsideIdle = number("APE_QUEUE_OUTSIDE_IDLE_SECONDS", default: 300)
/// The window over which a process tree's CPU use is measured, and the share of one core it must
/// use over that window to count as working. Passes come many times a second when several
/// sessions wait, so one pass to the next says nothing.
let outsideWindow: Double = 60
let outsideBusyShare = 0.05

struct ProcessEntry {
  var pid: Int32
  var parent: Int32
  var started: Int
  var name: String
}

/// A watched process no request started.
struct OutsideProcess {
  var pid: Int32
  var started: Int
  var name: String
  var arguments: [String]
  /// The Simulator keys its `-destination id=` names when it runs tests.
  var simulators: [String]
  /// Whether it takes slots: false once it runs longer than `APE_QUEUE_OUTSIDE_MAX_SECONDS`.
  var counted: Bool
  /// Whether its process tree used under 5% of a core for `APE_QUEUE_OUTSIDE_IDLE_SECONDS`.
  var idle = false
  /// Whether the process that started it is gone (its parent is launchd).
  var orphaned = false

  /// The keys it takes: `heavy` while it works, and the Simulator it runs tests on.
  var keys: [String] {
    guard counted else { return [] }
    return idle ? simulators : ["heavy"] + simulators
  }
}

func cString<T>(_ tuple: T) -> String {
  withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

/// Every live process with its parent, start time and name.
func processTable() -> [ProcessEntry] {
  let count = proc_listallpids(nil, 0)
  guard count > 0 else { return [] }
  var pids = [pid_t](repeating: 0, count: Int(count) + 64)
  let filled = pids.withUnsafeMutableBytes {
    proc_listallpids($0.baseAddress, Int32($0.count))
  }
  guard filled > 0 else { return [] }
  var entries = [ProcessEntry]()
  for pid in pids.prefix(Int(filled)) where pid > 0 {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != SZOMB
    else { continue }
    let name = cString(info.pbi_name)
    entries.append(
      ProcessEntry(
        pid: pid, parent: Int32(bitPattern: info.pbi_ppid), started: Int(info.pbi_start_tvsec),
        name: name.isEmpty ? cString(info.pbi_comm) : name))
  }
  return entries
}

/// CPU seconds a process has used, user and system; nil when it cannot be read.
func cpuSeconds(of pid: Int32) -> Double? {
  var info = proc_taskinfo()
  let size = Int32(MemoryLayout<proc_taskinfo>.size)
  guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
  var base = mach_timebase_info_data_t()
  mach_timebase_info(&base)
  let ticks = Double(info.pti_total_user) + Double(info.pti_total_system)
  return ticks * Double(base.numer) / Double(max(1, base.denom)) / 1e9
}

/// A process's arguments, its name first; empty when they cannot be read.
func arguments(of pid: Int32) -> [String] {
  var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
  var size = 0
  guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
  var buffer = [UInt8](repeating: 0, count: size)
  guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
  let count = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
  var index = 4
  // The executable's path, then the padding before the arguments.
  while index < size && buffer[index] != 0 { index += 1 }
  while index < size && buffer[index] == 0 { index += 1 }
  var result = [String]()
  while result.count < count && index < size {
    let start = index
    while index < size && buffer[index] != 0 { index += 1 }
    result.append(String(decoding: buffer[start..<index], as: UTF8.self))
    index += 1
  }
  return result
}

/// The Simulator UDIDs, lowercased, that a command line's `-destination` names with `id=`, and
/// whether a destination names its device only by `name=`.
func destinations(in arguments: [String]) -> (ids: [String], byName: Bool) {
  let text = arguments.joined(separator: " ")
  guard
    let pattern = try? NSRegularExpression(pattern: #"-destination[= ]+['"]?((?:(?! -)[^'"])*)"#)
  else { return ([], false) }
  var ids = Set<String>()
  var byName = false
  for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
    guard let range = Range(match.range(at: 1), in: text) else { continue }
    let value = text[range]
    if let id = value.range(
      of: #"id=[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#,
      options: .regularExpression)
    {
      ids.insert(value[id].dropFirst(3).lowercased())
    } else if value.contains("name=") {
      byName = true
    }
  }
  return (ids.sorted(), byName)
}

/// Whether a command line runs tests on the device its destination names: an xcodebuild `test`
/// or `test-without-building` action. `build`, `build-for-testing` and `archive` name a
/// destination without using the device, so a build names only `heavy`.
func runsTests(_ arguments: [String]) -> Bool {
  let words = arguments.joined(separator: " ").split { " \t\n'\";&|()".contains($0) }
  return words.contains("test") || words.contains("test-without-building")
}

/// The watched processes that no request's process started, oldest first. Each pass records
/// their process trees' CPU time in `state.outsideActivity`, so one idle long enough is marked.
func outsideProcesses(_ state: inout QueueState, now: Double) -> [OutsideProcess] {
  guard !watchedNames.isEmpty else {
    state.outsideActivity = nil
    return []
  }
  let table = processTable()
  var parents = [Int32: Int32]()
  var children = [Int32: [Int32]]()
  for entry in table {
    parents[entry.pid] = entry.parent
    children[entry.parent, default: []].append(entry.pid)
  }
  let owners = Set(state.tickets.flatMap { $0.processes.map(\.pid) })
  func startedByRequest(_ pid: Int32) -> Bool {
    var next = pid
    for _ in 0..<64 {
      if owners.contains(next) { return true }
      guard next > 1, let parent = parents[next] else { return false }
      next = parent
    }
    return false
  }
  func tree(_ pid: Int32) -> [Int32] {
    var found = [pid]
    var index = 0
    while index < found.count, found.count < 4096 {
      found += children[found[index], default: []]
      index += 1
    }
    return found
  }
  var activity = [String: OutsideActivity]()
  let known = state.outsideActivity ?? [:]
  let outside = table.filter {
    watchedNames.contains($0.name.lowercased()) && !startedByRequest($0.pid)
  }
  .sorted { ($0.started, $0.pid) < ($1.started, $1.pid) }
  .map { entry -> OutsideProcess in
    let given = arguments(of: entry.pid)
    let members = tree(entry.pid)
    let cpu = members.compactMap(cpuSeconds(of:)).reduce(0, +)
    let key = "\(entry.pid):\(entry.started)"
    // A process first seen counts as working until it has sat idle long enough. A tree that
    // started or ended a process is working; otherwise each window that ends compares the CPU it
    // used with the window's length.
    var seen = OutsideActivity(cpu: cpu, members: members.count, activeAt: now, since: now)
    if let last = known[key], let since = last.since {
      if last.members != members.count {
        seen.activeAt = now
      } else if now - since < outsideWindow {
        seen = last
      } else if (cpu - last.cpu) / (now - since) < outsideBusyShare {
        seen.activeAt = last.activeAt
      }
    } else if let last = known[key] {
      seen.activeAt = last.activeAt
    }
    activity[key] = seen
    return OutsideProcess(
      pid: entry.pid, started: entry.started, name: entry.name, arguments: given,
      simulators: runsTests(given) ? destinations(in: given).ids.map { "simulator:" + $0 } : [],
      counted: now - Double(entry.started) < outsideLimit,
      // Only an orphan can be idle: a live test run's app and runner work under the Simulator's
      // launchd, not under xcodebuild, so its own tree can sit still while the suite runs.
      idle: entry.parent == 1 && now - seen.activeAt > outsideIdle, orphaned: entry.parent == 1)
  }
  state.outsideActivity = activity.isEmpty ? nil : activity
  return outside
}

/// Why the Mac should start no more `normal` work: critical memory pressure (warning too with
/// `APE_QUEUE_HOLD_BACK=warning`; many Macs under Simulator load sit at warning with memory to
/// spare), or a serious or critical thermal state. Nil when it has room or `APE_QUEUE_HOLD_BACK=0`.
/// `APE_QUEUE_MEMORY_PRESSURE` and `APE_QUEUE_THERMAL` stand in for the readings (for tests).
func hostStrain() -> String? {
  guard environment["APE_QUEUE_HOLD_BACK"] != "0" else { return nil }
  var pressure = environment["APE_QUEUE_MEMORY_PRESSURE"]
  if pressure == nil {
    var level: Int32 = 0
    var size = MemoryLayout<Int32>.size
    if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 {
      pressure = level >= 4 ? "critical" : level >= 2 ? "warning" : "normal"
    }
  }
  let strict = environment["APE_QUEUE_HOLD_BACK"] == "warning"
  if let pressure, pressure == "critical" || (strict && pressure == "warning") {
    return "memory pressure \(pressure)"
  }
  var thermal = environment["APE_QUEUE_THERMAL"] ?? "nominal"
  if environment["APE_QUEUE_THERMAL"] == nil {
    switch ProcessInfo.processInfo.thermalState {
    case .serious: thermal = "serious"
    case .critical: thermal = "critical"
    default: break
    }
  }
  return thermal == "serious" || thermal == "critical" ? "thermal state \(thermal)" : nil
}

/// What the Mac shows outside the queue, read once per pass over the state under its lock.
struct HostLook {
  var outside = [OutsideProcess]()
  var strain: String?
}

var look = HostLook()

/// Keys whose work loads the Mac, the ones a strained Mac holds back.
func loadsHost(_ key: String) -> Bool {
  key == "heavy" || key == "simulators" || key.hasPrefix("simulator:")
}

/// Why a waiting request is held back, or nil. Only a `normal` or `low` request that is not nested
/// and needs a key that loads the Mac, and only while something already runs on such a key, so a
/// strained Mac still runs one job rather than none.
func heldBack(
  _ ticket: Ticket, needed: [String], inUse: [String: Int], in state: QueueState, now: Double
) -> String? {
  guard let strain = look.strain, effectivePriority(ticket, now: now) >= defaultPriority,
    enclosing(ticket, in: state).isEmpty, needed.contains(where: loadsHost),
    inUse.contains(where: { loadsHost($0.key) && $0.value > 0 })
  else { return nil }
  return strain
}

/// The counted outside processes on keys a request needs, as a phrase; nil when there are none.
func outsideNote(for needed: [String]) -> String? {
  let wanted = Set(needed)
  let relevant = look.outside.filter { process in
    !wanted.isDisjoint(with: process.keys)
  }
  guard !relevant.isEmpty else { return nil }
  return "\(relevant.count) outside the queue ("
    + relevant.map { "\($0.name) pid \($0.pid)" }.joined(separator: ", ") + ")"
}

func record(
  _ given: String, _ ticket: Ticket, in state: inout QueueState, now: Double,
  detail: String? = nil
) {
  let kind = given
  let madeWay = kind == "preempted" || kind == "yielded"
  state.recent.append(
    Event(
      at: now, kind: kind, id: ticket.id, session: ticket.session, client: ticket.client,
      label: ticket.label, resources: ticket.resources,
      sequence: madeWay ? ticket.sequence : nil, enqueuedAt: madeWay ? ticket.enqueuedAt : nil,
      yields: madeWay ? (ticket.yields ?? 0) + 1 : nil, detail: detail))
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
  guard state.tickets.contains(where: { $0.yieldBy.map { now >= $0 } == true }) else { return }
  // Before taking anything back, count the slots this pass freed: grant what is now free and
  // ask again, so a holder is taken back only while its `urgent` request still waits and still
  // needs it.
  settle(&state, now: now)
  let urgentWaiting = Set(
    state.tickets.filter { !$0.isRunning && $0.priority == 0 }.map(\.id))
  var removed = Set<String>()
  state.tickets = state.tickets.filter { ticket in
    guard ticket.isRunning, let deadline = ticket.yieldBy, now >= deadline,
      let urgent = ticket.yieldTo, urgentWaiting.contains(urgent)
    else { return true }
    record("preempted", ticket, in: &state, now: now)
    removed.insert(ticket.id)
    return false
  }
  // A request nested in a preempted one goes with it: once its parent is gone it would hold the
  // parent's keys itself, and the `urgent` request would still wait.
  while true {
    let orphans = state.tickets.filter { ticket in
      ticket.parent.map(removed.contains) == true
    }
    guard !orphans.isEmpty else { break }
    for orphan in orphans {
      record("preempted", orphan, in: &state, now: now)
      removed.insert(orphan.id)
    }
    state.tickets.removeAll { removed.contains($0.id) }
  }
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
    let free =
      needed.allSatisfy {
        (nested || !held.contains($0)) && inUse[$0, default: 0] < capacity(of: $0, in: state)
      } && heldBack(ticket, needed: needed, inUse: inUse, in: state, now: now) == nil
    guard free, let index = state.tickets.firstIndex(where: { $0.id == ticket.id }) else {
      held.formUnion(needed)
      continue
    }
    state.tickets[index].grantedAt = now
    for resource in needed { inUse[resource, default: 0] += 1 }
  }
}

/// Asks running requests to make way for waiting `urgent` ones that every slot of a key keeps
/// out. Each `urgent` request, in grant order, picks from the preemptible running holders of
/// each key it still needs, of another session: ones already asked first, then the lowest
/// priority, then the shortest run. It asks only when that frees every key it needs, and counts
/// the slots it will take, so a later `urgent` request asks for its own. An ask that no `urgent`
/// request needs any more lapses; one that stays keeps its deadline.
func preempt(_ state: inout QueueState, now: Double) {
  let snapshot = state
  var chosen = [String: String]()
  // The slots taken once the requests already asked have gone and the `urgent` requests already
  // served have come in, recounted from the state rather than adjusted by hand, so outside builds
  // a removed holder was offsetting count again.
  var claimed = [String: Int]()
  func usage(alsoWithout picks: [String]) -> [String: Int] {
    var counted = slotsInUse(snapshot, without: Set(chosen.keys).union(picks))
    for (key, slots) in claimed { counted[key, default: 0] += slots }
    return counted
  }
  // A running request a nested `--no-preempt` step runs in: taking it back would take the step.
  let shielded = Set(
    snapshot.tickets.filter { $0.isRunning && $0.keep == true }.flatMap {
      enclosing($0, in: snapshot).map(\.id)
    })
  // Keys an earlier `urgent` request waits for and cannot get by asking: it keeps its place on
  // them, as in `grant`, so a later `urgent` request asking for one would free a slot for nobody.
  var blocked = Set<String>()
  for urgent in waiting(state, now: now) where urgent.priority == 0 {
    let needed = stillNeeded(by: urgent, in: state)
    guard blocked.isDisjoint(with: needed) else {
      blocked.formUnion(needed)
      continue
    }
    var trial = usage(alsoWithout: [])
    var picks = [String]()
    var possible = true
    for resource in needed {
      while trial[resource, default: 0] >= capacity(of: resource, in: state) {
        let candidates = state.tickets.filter {
          $0.isRunning && $0.isPreemptible && !shielded.contains($0.id)
            && $0.session != urgent.session && chosen[$0.id] == nil && !picks.contains($0.id)
            && stillNeeded(by: $0, in: state).contains(resource)
        }.sorted {
          ($0.yieldTo == nil ? 1 : 0, -$0.priority, -($0.grantedAt ?? 0))
            < ($1.yieldTo == nil ? 1 : 0, -$1.priority, -($1.grantedAt ?? 0))
        }
        guard let victim = candidates.first else {
          possible = false
          break
        }
        picks.append(victim.id)
        trial = usage(alsoWithout: picks)
      }
      if !possible { break }
    }
    guard possible else {
      blocked.formUnion(needed)
      continue
    }
    // Picked key by key, an early pick can turn out unneeded once a later one frees the same
    // key; give back each pick, latest first, whose slots the request can do without.
    for pick in picks.reversed() {
      let without = usage(alsoWithout: picks.filter { $0 != pick })
      if needed.allSatisfy({ without[$0, default: 0] < capacity(of: $0, in: state) }) {
        trial = without
        picks.removeAll { $0 == pick }
      }
    }
    for pick in picks { chosen[pick] = urgent.id }
    for resource in needed { claimed[resource, default: 0] += 1 }
  }
  for index in state.tickets.indices where state.tickets[index].isRunning {
    if let urgent = chosen[state.tickets[index].id] {
      // A new ask, or one moved to another `urgent` request, gets the full grace.
      if state.tickets[index].yieldBy == nil || state.tickets[index].yieldTo != urgent {
        state.tickets[index].yieldBy = now + preemptGrace
      }
      state.tickets[index].yieldTo = urgent
    } else {
      state.tickets[index].yieldTo = nil
      state.tickets[index].yieldBy = nil
    }
  }
}

/// Grants what is free, ends a request that closes a wait cycle, then asks for what an `urgent`
/// request still waits for.
func settle(_ state: inout QueueState, now: Double) {
  grant(&state, now: now)
  if breakDeadlocks(&state, now: now) { grant(&state, now: now) }
  preempt(&state, now: now)
}

/// Who waits for whom, counting only what the queue can see for certain. A waiting request waits
/// for each running one that holds a full key it needs. A running `run` request waits for a
/// waiting request its own command started (the same session's is nested in it instead, so this
/// is one from another session). An `acquire` holder is left out: the parallel workers of a lead
/// share its session, so the queue cannot tell whether its owner is the one blocked; its lease
/// and the waiter's `--wait` end such a cycle.
func waitsFor(in state: QueueState) -> [String: [String]] {
  let inUse = slotsInUse(state)
  var edges = [String: [String]]()
  let running = state.tickets.filter(\.isRunning)
  for ticket in state.tickets where !ticket.isRunning {
    let full = stillNeeded(by: ticket, in: state).filter {
      inUse[$0, default: 0] >= capacity(of: $0, in: state)
    }
    edges[ticket.id] = running.filter {
      !Set(stillNeeded(by: $0, in: state)).isDisjoint(with: full)
    }.map(\.id)
    guard let first = ticket.processes.first else { continue }
    let above = Set(ancestors(of: first.pid))
    for holder in running where holder.processes.contains(where: above.contains) {
      edges[holder.id, default: []].append(ticket.id)
    }
  }
  return edges
}

/// The live ancestors of a process, nearest first, stopping below launchd.
func ancestors(of pid: Int32) -> [ProcessIdentity] {
  var found = [ProcessIdentity]()
  var next = pid
  for _ in 0..<64 {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(next, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
    next = Int32(bitPattern: info.pbi_ppid)
    guard next > 1, let ancestor = identity(of: next) else { break }
    found.append(ancestor)
  }
  return found
}

/// Ends the youngest waiting request of each wait cycle, as wait-die does, so it fails at once
/// with the cycle named instead of every request in it waiting out its timeout. True when it
/// ended one.
func breakDeadlocks(_ state: inout QueueState, now: Double) -> Bool {
  var ended = false
  for _ in 0..<8 {
    let edges = waitsFor(in: state)
    var cycle: [String]?
    var done = Set<String>()
    func visit(_ node: String, _ path: [String]) {
      guard cycle == nil, !done.contains(node) else { return }
      if let start = path.firstIndex(of: node) {
        cycle = Array(path[start...])
        return
      }
      for next in edges[node, default: []] { visit(next, path + [node]) }
      done.insert(node)
    }
    for node in edges.keys.sorted() where cycle == nil { visit(node, []) }
    guard let cycle else { return ended }
    let members = cycle.compactMap { id in state.tickets.first { $0.id == id } }
    guard let victim = members.filter({ !$0.isRunning }).max(by: { $0.sequence < $1.sequence }),
      let index = state.tickets.firstIndex(where: { $0.id == victim.id })
    else { return ended }
    let path = members.map {
      "\($0.id) (\(whoShort($0)), \($0.isRunning ? "holds" : "waits for") "
        + "\(stillNeeded(by: $0, in: state).joined(separator: "+")))"
    }
    let detail =
      "ended because it closed a wait cycle: " + path.joined(separator: " -> ")
      + ". Ask for every key in one request, nest the step with --in <ticket>, or release what "
      + "this session holds before it waits"
    record("deadlock", state.tickets.remove(at: index), in: &state, now: now, detail: detail)
    ended = true
  }
  return ended
}

/// The running request that holds a key, named by the request a nested step runs in rather than
/// by the step.
func outermostHolder(of key: String, in state: QueueState) -> Ticket? {
  let holders = state.tickets.filter { $0.isRunning && $0.resources.contains(key) }
  return holders.first { enclosing($0, in: state).isEmpty } ?? holders.first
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
/// request takes no second slot for a key its parent holds. Counted outside processes take a
/// `heavy` slot each, less one for each running `heavy` request without a process, which may be
/// running one of them, and the Simulator they name when no request holds it. `removed` leaves
/// out the requests preemption would take back, so taking an `acquire` holder back also gives up
/// the outside build its offset was cancelling.
func slotsInUse(_ state: QueueState, without removed: Set<String> = []) -> [String: Int] {
  var inUse = [String: Int]()
  var untracked = 0
  for ticket in state.tickets where ticket.isRunning && !removed.contains(ticket.id) {
    let needed = stillNeeded(by: ticket, in: state)
    for resource in needed { inUse[resource, default: 0] += 1 }
    if ticket.processes.isEmpty && needed.contains("heavy") { untracked += 1 }
  }
  let held = Set(inUse.keys)
  let working = look.outside.filter { $0.keys.contains("heavy") }.count
  if working > untracked { inUse["heavy", default: 0] += working - untracked }
  for process in look.outside where process.counted {
    for key in process.simulators where !held.contains(key) {
      inUse[key, default: 0] += 1
      inUse["simulators", default: 0] += 1
    }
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
  look = HostLook(outside: outsideProcesses(&state, now: now), strain: hostStrain())
  prune(&state, now: now)
  // Settled before `body` too, so it sees who runs now that the dropped requests are gone.
  settle(&state, now: now)
  let result = try body(&state, now)
  settle(&state, now: now)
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
  var keep = false
  var autoSimulator = true
  var platform: String?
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
    case "--no-preempt": options.keep = true
    case "--no-auto-sim": options.autoSimulator = false
    case "--platform": options.platform = oneLine(try value(argument), limit: 20).lowercased()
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
  var options = options
  // A request made by a process a running request of this session started, such as a `run`
  // inside a `run` command's script, is nested in it: on its own it would wait for the slot of
  // the request that waits for it to end.
  if options.parent == nil, let holder = enclosingByProcess(options.session, in: state) {
    options.parent = holder.id
    say("nested in \(holder.id): its process started this one")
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
  var ticket = Ticket(
    id: "q-" + String(format: "%08x", UInt32.random(in: .min ... .max, using: &generator)),
    sequence: state.sequence, resources: options.resources, priority: options.priority,
    label: options.label, session: options.session, client: options.client,
    cwd: FileManager.default.currentDirectoryPath, enqueuedAt: now, grantedAt: nil,
    heartbeatAt: now, ttl: options.ttl, processes: processes, parent: options.parent,
    keep: options.keep ? true : nil)
  // The same labelled work queued again after it made way keeps its place, instead of starting
  // at the back each time an `urgent` request asks. It keeps its order, not its queue time, so
  // the place does not also age it.
  let wanted = Set(options.resources)
  if !options.label.isEmpty,
    let index = state.recent.lastIndex(where: {
      ($0.kind == "preempted" || $0.kind == "yielded") && $0.detail == nil
        && $0.session == options.session && $0.label == options.label
        && Set($0.resources) == wanted && now - $0.at < placeKept
    }), let sequence = state.recent[index].sequence
  {
    ticket.sequence = sequence
    ticket.yields = state.recent[index].yields
    state.recent[index].detail = "queued again as \(ticket.id)"
    say("keeps the place of \(state.recent[index].id), which made way for an urgent request")
  }
  state.tickets.append(ticket)
  return ticket
}

/// The innermost running request of this session whose process is an ancestor of this one.
func enclosingByProcess(_ session: String, in state: QueueState) -> Ticket? {
  for ancestor in ancestors(of: getpid()) {
    if let holder = state.tickets.first(where: {
      $0.isRunning && $0.session == session && $0.processes.contains(ancestor)
    }) {
      return holder
    }
  }
  return nil
}

func ticketID(_ options: Options) throws -> String {
  guard let id = options.positional.first else {
    throw Failure(code: 64, message: "name the ticket, such as q-1a2b3c4d")
  }
  return id
}

func missing(_ id: String, in state: QueueState? = nil) -> Failure {
  if let event = state?.recent.last(where: { $0.id == id }), event.kind == "deadlock" {
    return Failure(
      code: 75, message: "no ticket \(id): " + (event.detail ?? "it closed a wait cycle"))
  }
  if let event = state?.recent.last(where: { $0.id == id }), event.kind == "preempted" {
    return Failure(
      code: 69,
      message: "no ticket \(id): it was preempted for an urgent request after it did not release "
        + "in time. Acquire again; it runs after the urgent request.")
  }
  return Failure(
    code: 69,
    message: "no ticket \(id): it was released, or dropped when its owner stopped or its lease "
      + "ran out. Run `status` for the reason and acquire again.")
}

/// What a running request asked to make way must do, for its owner; nil when it was not asked.
func yieldNotice(_ ticket: Ticket, in state: QueueState, now: Double) -> String? {
  guard ticket.isRunning, let urgent = ticket.yieldTo, let deadline = ticket.yieldBy else {
    return nil
  }
  let asker = state.tickets.first { $0.id == urgent }
  return "\(ticket.id) must make way for urgent \(urgent)"
    + (asker.map { " \(whoShort($0))\(quoted($0.label))" } ?? "")
    + ": release it at a safe point within \(span(deadline - now)) and acquire again, or the "
    + "queue takes it back" + (ticket.processes.isEmpty ? "" : " and stops its command")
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
    let needed = stillNeeded(by: ticket, in: state)
    object["held_back"] =
      heldBack(ticket, needed: needed, inUse: slotsInUse(state), in: state, now: now)
      ?? NSNull()
    object["outside"] = look.outside.filter { !Set(needed).isDisjoint(with: $0.keys) }.map {
      Int($0.pid)
    }
  }
  if ticket.processes.isEmpty {
    object["lease_seconds_left"] = Int(ticket.heartbeatAt + ticket.ttl - now)
  }
  object["preemptible"] = ticket.isPreemptible
  if let urgent = ticket.yieldTo, let deadline = ticket.yieldBy {
    object["yield_to"] = urgent
    object["yield_seconds_left"] = max(0, Int(deadline - now))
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
    if let urgent = ticket.yieldTo, let deadline = ticket.yieldBy {
      parts.append("MAKE WAY for \(urgent) within \(span(deadline - now))")
    }
  } else {
    let blockers = ahead(of: ticket, in: state, now: now).map(\.id)
    let needed = stillNeeded(by: ticket, in: state)
    parts.append(
      "waiting \(span(now - ticket.enqueuedAt))"
        + (blockers.isEmpty ? "" : ", behind \(blockers.joined(separator: " "))")
        + (outsideNote(for: needed).map { ", " + $0 } ?? "")
        + (heldBack(ticket, needed: needed, inUse: slotsInUse(state), in: state, now: now).map {
          ", held back: " + $0
        } ?? ""))
  }
  parts.append(
    ticket.processes.isEmpty
      ? "lease \(span(ticket.heartbeatAt + ticket.ttl - now)) left"
      : "pid \(ticket.processes.map { String($0.pid) }.joined(separator: ","))")
  if ticket.keep == true { parts.append("no-preempt") }
  parts.append(ticket.cwd.hasPrefix(home) ? "~" + ticket.cwd.dropFirst(home.count) : ticket.cwd)
  return parts.joined(separator: "  ")
}

/// Where a request stands, for the session that just asked.
func standing(_ ticket: Ticket, in state: QueueState, now: Double) -> String {
  let resources = ticket.resources.joined(separator: ", ")
  guard !ticket.isRunning else {
    return "\(ticket.id) running \(resources)"
      + (yieldNotice(ticket, in: state, now: now).map { "; " + $0 } ?? "")
  }
  let blockers = ahead(of: ticket, in: state, now: now).map {
    "\($0.id) \(whoShort($0))\(quoted($0.label)) "
      + ($0.grantedAt.map { "running \(span(now - $0))" } ?? "waiting")
      + ($0.yieldTo == ticket.id
        ? ", asked to make way within \(span(($0.yieldBy ?? now) - now))" : "")
  }
  let needed = stillNeeded(by: ticket, in: state)
  let reasons =
    blockers + (outsideNote(for: needed).map { [$0] } ?? [])
    + (heldBack(ticket, needed: needed, inUse: slotsInUse(state), in: state, now: now).map {
      ["held back: \($0)"]
    } ?? [])
  return "\(ticket.id) waiting position \(position(of: ticket, in: state, now: now)) \(resources)"
    + (reasons.isEmpty ? "" : " (ahead: \(reasons.joined(separator: "; ")))")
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
      "held_back": look.strain ?? NSNull(),
      "outside": look.outside.map {
        [
          "pid": Int($0.pid), "name": $0.name, "running_seconds": Int(now) - $0.started,
          "counted": $0.counted, "idle": $0.idle, "orphaned": $0.orphaned, "keys": $0.keys,
          "simulators": $0.simulators,
          "command": oneLine($0.arguments.joined(separator: " "), limit: 400),
        ] as [String: Any]
      },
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
    let counted = look.outside.filter { !$0.keys.isEmpty }
    guard !shown.isEmpty || !counted.isEmpty else { return }
    func short(_ ticket: Ticket) -> String {
      "\(ticket.id) \(ticket.resources.joined(separator: "+")) \(whoShort(ticket))"
        + quoted(ticket.label) + " "
        + span(now - (ticket.grantedAt ?? ticket.enqueuedAt))
        + (ticket.yieldTo.map { " making way for \($0)" } ?? "")
    }
    var parts = ["\(running.count) running"]
    if !running.isEmpty { parts[0] += " (\(running.map(short).joined(separator: "; ")))" }
    parts.append("\(order.count) waiting")
    if let next = order.first {
      parts[1] += " (next: \(short(next)) \(priorityNames[min(3, max(0, next.priority))]))"
    }
    if !counted.isEmpty {
      parts.append(
        "\(counted.count) outside the queue ("
          + counted.map {
            "\($0.name) pid \($0.pid) \(span(now - Double($0.started)))"
              + ($0.idle ? " idle" : "")
          }
          .joined(separator: "; ") + ")")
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
  if !look.outside.isEmpty {
    emit("OUTSIDE THE QUEUE (no request started these)")
    for process in look.outside {
      var verdict: String
      if !process.counted {
        verdict = "not counted: running over \(span(outsideLimit)), may be stuck"
      } else if process.keys.isEmpty {
        verdict = "idle over \(span(outsideIdle)), not counted"
      } else {
        verdict = "counted on \(process.keys.joined(separator: ", "))"
        if process.idle { verdict += " (idle over \(span(outsideIdle)): no heavy slot)" }
      }
      if process.orphaned { verdict += ", orphaned: what started it is gone" }
      emit(
        "  \(process.name) pid \(process.pid)  running \(span(now - Double(process.started)))  "
          + verdict + "  " + oneLine(process.arguments.joined(separator: " "), limit: 120))
    }
  }
  if let strain = look.strain {
    emit("HOLDING BACK  normal and low work for heavy and Simulators: \(strain)")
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

// MARK: - Simulator pool

struct PoolDevice {
  var udid: String
  var name: String
  var state: String
  var platform: String
  var version: String
  var type: String
  var holder: Ticket?
  var waiters: [Ticket]
  var notes: [String]
}

/// `xcrun simctl list --json devices available`, bounded, or the file `APE_QUEUE_SIMCTL_JSON`
/// names (for tests).
func simulatorListing() throws -> Data {
  if let fixture = environment["APE_QUEUE_SIMCTL_JSON"] {
    do { return try Data(contentsOf: URL(fileURLWithPath: fixture)) } catch {
      throw Failure(code: 73, message: "cannot read \(fixture): \(error.localizedDescription)")
    }
  }
  let limit = number("APE_QUEUE_SIMCTL_SECONDS", default: 20)
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
  process.arguments = ["simctl", "list", "--json", "devices", "available"]
  let output = Pipe()
  process.standardOutput = output
  process.standardError = FileHandle.nullDevice
  do { try process.run() } catch {
    throw Failure(code: 73, message: "cannot run xcrun simctl: \(error.localizedDescription)")
  }
  // Read while it runs: the listing is larger than a pipe holds.
  var data = Data()
  let finished = DispatchSemaphore(value: 0)
  DispatchQueue.global().async {
    data = output.fileHandleForReading.readDataToEndOfFile()
    finished.signal()
  }
  guard finished.wait(timeout: .now() + limit) == .success else {
    process.terminate()
    throw Failure(
      code: 75,
      message: "xcrun simctl list did not answer within \(span(limit)); CoreSimulator may be "
        + "stalled (see core-simulator-health)")
  }
  process.waitUntilExit()
  guard process.terminationStatus == 0 else {
    throw Failure(code: 73, message: "xcrun simctl list exited \(process.terminationStatus)")
  }
  return data
}

/// `iOS 26.0` from `com.apple.CoreSimulator.SimRuntime.iOS-26-0`; `xrOS` reads as visionOS.
func runtimeName(_ identifier: String) -> (platform: String, version: String) {
  let tail = identifier.components(separatedBy: "SimRuntime.").last ?? identifier
  var parts = tail.split(separator: "-").map(String.init)
  guard !parts.isEmpty else { return (tail, "") }
  var platform = parts.removeFirst()
  if platform == "xrOS" { platform = "visionOS" }
  // A device-specific runtime such as `iOS-27-2-iPhone19-4` keeps its suffix after the version.
  let numbers = parts.prefix { Int($0) != nil }
  let rest = parts.dropFirst(numbers.count)
  return (
    platform,
    numbers.joined(separator: ".") + (rest.isEmpty ? "" : " " + rest.joined(separator: "-"))
  )
}

/// `iPhone 17 Pro` from `com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro`.
func deviceTypeName(_ identifier: String?, fallback: String) -> String {
  guard let identifier, let tail = identifier.components(separatedBy: "SimDeviceType.").last,
    !tail.isEmpty
  else { return fallback }
  return tail.replacingOccurrences(of: "-", with: " ")
}

func poolDevices(_ listing: Data, in state: QueueState) throws -> [PoolDevice] {
  guard let object = try? JSONSerialization.jsonObject(with: listing) as? [String: Any],
    let runtimes = object["devices"] as? [String: [[String: Any]]]
  else { throw Failure(code: 73, message: "xcrun simctl list gave no device listing") }
  var devices = [PoolDevice]()
  for (runtime, entries) in runtimes {
    let (platform, version) = runtimeName(runtime)
    for entry in entries where entry["isAvailable"] as? Bool != false {
      guard let udid = entry["udid"] as? String else { continue }
      let name = entry["name"] as? String ?? udid
      let key = "simulator:" + udid.lowercased()
      devices.append(
        PoolDevice(
          udid: udid, name: name, state: entry["state"] as? String ?? "Unknown",
          platform: platform, version: version,
          type: deviceTypeName(entry["deviceTypeIdentifier"] as? String, fallback: name),
          holder: outermostHolder(of: key, in: state),
          waiters: state.tickets.filter { !$0.isRunning && $0.resources.contains(key) },
          notes: []))
    }
  }
  var counts = [String: Int]()
  for device in devices {
    counts["\(device.platform) \(device.version) \(device.type)", default: 0] += 1
  }
  for index in devices.indices {
    let device = devices[index]
    if counts["\(device.platform) \(device.version) \(device.type)", default: 0] > 1 {
      devices[index].notes.append("second \(device.type) on \(device.platform) \(device.version)")
    }
    // Xcode names a new device after its type (`iPad Pro 11-inch (M5)` for the type
    // `iPad-Pro-11-inch-M5-12GB`); any other name was given for a task or a person.
    func letters(_ text: String) -> String {
      String(
        text.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(
          Character.init))
    }
    if !letters(device.type).hasPrefix(letters(device.name)) {
      devices[index].notes.append("named for a task")
    }
    let users = look.outside.filter {
      $0.simulators.contains("simulator:" + device.udid.lowercased())
    }
    if !users.isEmpty {
      devices[index].notes.append(
        "used outside the queue by "
          + users.map { "\($0.name) pid \($0.pid)" }.joined(separator: ", "))
    } else if device.state == "Booted", device.holder == nil, device.waiters.isEmpty {
      devices[index].notes.append("booted, no request holds it")
    }
  }
  return devices.sorted {
    ($0.platform, $0.version, $0.type, $0.name, $0.udid)
      < ($1.platform, $1.version, $1.type, $1.name, $1.udid)
  }
}

func pool(_ options: Options) throws {
  let listing = try simulatorListing()
  let (state, now) = try withState { state, now in (state, now) }
  var devices = try poolDevices(listing, in: state)
  if let platform = options.platform {
    devices = devices.filter { $0.platform.lowercased() == platform }
  }
  let booted = devices.filter { $0.state == "Booted" }.count
  let slots = capacity(of: "simulators", in: state)
  if options.json {
    func holderObject(_ ticket: Ticket) -> [String: Any] {
      [
        "id": ticket.id, "session": ticket.session, "client": ticket.client, "label": ticket.label,
        "running_seconds": Int(now - (ticket.grantedAt ?? now)),
      ]
    }
    let listing: [String: Any] = [
      "booted": booted, "simulators_capacity": slots,
      "devices": devices.map { device -> [String: Any] in
        [
          "udid": device.udid, "name": device.name, "state": device.state,
          "platform": device.platform, "runtime": device.version, "type": device.type,
          "holder": device.holder.map(holderObject) ?? NSNull(),
          "waiting": device.waiters.map(\.id), "notes": device.notes,
        ]
      },
    ]
    let data = try JSONSerialization.data(
      withJSONObject: listing, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    emit(String(decoding: data, as: UTF8.self))
    return
  }
  emit(
    "Simulator pool: \(devices.count) devices, \(booted) booted; `simulators` capacity \(slots)"
      + (booted > slots ? " (more booted than the pool carries)" : ""))
  var group = ""
  for device in devices {
    let heading = "\(device.platform) \(device.version)"
    if heading != group {
      group = heading
      emit(heading)
    }
    var parts = ["  \(device.name)", device.udid, device.state]
    if let holder = device.holder {
      parts.append(
        "held by \(holder.id) \(whoShort(holder))\(quoted(holder.label)) "
          + span(now - (holder.grantedAt ?? now)))
    } else {
      parts.append("free")
    }
    if !device.waiters.isEmpty { parts.append("\(device.waiters.count) waiting") }
    if !device.notes.isEmpty { parts.append("! " + device.notes.joined(separator: "; ")) }
    emit(parts.joined(separator: "  "))
  }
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
func run(_ given: Options) throws -> Int32 {
  let options = given
  guard !options.command.isEmpty else {
    throw Failure(code: 64, message: "run needs `-- <command>`")
  }
  // An xcodebuild test run names its Simulator in `-destination`; take that device too, so a
  // session that forgot its key still cannot share the device with another.
  var deviceKeys = [String]()
  if options.autoSimulator, options.command.joined(separator: " ").contains("xcodebuild"),
    runsTests(options.command)
  {
    let named = destinations(in: options.command)
    deviceKeys = named.ids.map { "simulator:" + $0 }.filter { !options.resources.contains($0) }
    if named.ids.isEmpty, named.byName,
      !options.resources.contains(where: { $0.hasPrefix("simulator:") })
    {
      say(
        "-destination names its device by name: add --resource simulator:<UDID> (see `pool`) "
          + "so no other session uses that device")
    }
  }
  guard let own = identity(of: getpid()) else {
    throw Failure(code: 73, message: "cannot read this process's start time")
  }
  for signal in [SIGTERM, SIGINT, SIGHUP] {
    Darwin.signal(signal) { received in stopSignal = received }
  }
  let limit = options.wait ?? 1800
  let first = try withState { state, now -> (Ticket, String, [String]) in
    var request = options
    // A device this session already holds stays with it: claiming it again would wait for the
    // session's own ticket. `--in` covers what the ticket it names holds.
    let held = Set(
      state.tickets.filter { $0.isRunning && $0.session == request.session }.flatMap(\.resources))
    let taken = deviceKeys.filter { !held.contains($0) }
    if !taken.isEmpty {
      request.resources = Array(Set(request.resources + taken + ["simulators"])).sorted()
      say("also takes \(taken.joined(separator: ", ")) and simulators, read from -destination")
    }
    let created = try newTicket(request, processes: [own], in: &state, now: now)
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
      guard let current = state.tickets.first(where: { $0.id == id }) else {
        return (nil, state.recent.last(where: { $0.id == id })?.kind ?? "", [])
      }
      return (
        current, standing(current, in: state, now: now),
        ahead(of: current, in: state, now: now).map(\.id)
      )
    }
    guard let current else {
      // A waiting step nested in a preempted request goes with it.
      if standingNow == "preempted" {
        say("\(id) was dropped with the request it is nested in, preempted for an urgent request")
        return 75
      }
      if standingNow == "deadlock" {
        throw try withState { state, _ in missing(id, in: state) }
      }
      throw missing(id)
    }
    // Said again only when who is ahead changed, not as the times in the text tick.
    if blockersNow != blockers, !current.isRunning { say(standingNow) }
    blockers = blockersNow
    ticket = current
  }
  let waited = Date().timeIntervalSince1970 - ticket.enqueuedAt
  if waited >= 1 { say("\(id) running after \(span(waited)) in the queue") }

  var child: pid_t = 0
  let argv = options.command.map { strdup($0) } + [nil]
  // Its own process group, so stopping it also stops what it started, such as the xcodebuild
  // under a shell script, instead of leaving them running on a slot already given away.
  var attributes: posix_spawnattr_t?
  posix_spawnattr_init(&attributes)
  posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
  posix_spawnattr_setpgroup(&attributes, 0)
  let spawned = posix_spawnp(&child, options.command[0], nil, &attributes, argv, environ)
  posix_spawnattr_destroy(&attributes)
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
  var preempted = false
  var warned = false
  var killAt: Date?
  var nextLook = Date().addingTimeInterval(pollInterval)
  while true {
    let result = waitpid(child, &status, WNOHANG)
    if result == child { break }
    if result < 0 && errno != EINTR { break }
    if stopSignal != 0 && forwarded != stopSignal {
      forwarded = stopSignal
      kill(-child, stopSignal)
    }
    if !preempted, Date() >= nextLook {
      nextLook = Date().addingTimeInterval(pollInterval)
      // Unreadable state is no reason to stop the command; the next look tries again.
      let look = try? withState { state, now -> (Bool, String?) in
        guard let current = state.tickets.first(where: { $0.id == id }) else {
          return (state.recent.last(where: { $0.id == id })?.kind == "preempted", nil)
        }
        return (false, yieldNotice(current, in: state, now: now))
      }
      if let (gone, notice) = look {
        if let notice, !warned {
          warned = true
          say(notice)
        }
        if gone {
          preempted = true
          say("\(id) was preempted for an urgent request; stopping \(options.command[0])")
          kill(-child, SIGTERM)
          killAt = Date().addingTimeInterval(30)
        }
      }
    }
    if let deadline = killAt, Date() >= deadline {
      // A command that ignores SIGTERM still gives the slot back.
      kill(-child, SIGKILL)
      killAt = nil
    }
    usleep(100_000)
  }
  if preempted {
    // What the command started may still be shutting down; give it the rest of the 30 seconds.
    let groupDeadline = killAt ?? Date()
    while kill(-child, 0) == 0, Date() < groupDeadline { usleep(100_000) }
    kill(-child, SIGKILL)
    say("\(id) stopped; run it again to take its turn after the urgent request")
    return 75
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
        "usage: resource-queue.sh "
        + "run|acquire|wait|heartbeat|release|status|capacity|host|pool|prune ..."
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
      let done = try withState { state, now -> Int32? in
        guard let index = state.tickets.firstIndex(where: { $0.id == id }) else {
          throw missing(id, in: state)
        }
        state.tickets[index].heartbeatAt = now
        settle(&state, now: now)
        let current = state.tickets[index]
        if current.isRunning || Date() >= giveUp {
          try report(current, in: state, now: now, json: options.json)
        }
        guard current.isRunning else { return nil }
        return current.yieldTo == nil ? 0 : yieldStatus
      }
      if let done { return done }
      guard Date() < giveUp else { return 75 }
      usleep(useconds_t(pollInterval * 1_000_000))
    }
  case "heartbeat":
    let id = try ticketID(options)
    let renew = arguments.contains("--ttl")
    return try withState { state, now in
      guard let index = state.tickets.firstIndex(where: { $0.id == id }) else {
        throw missing(id, in: state)
      }
      state.tickets[index].heartbeatAt = now
      if renew { state.tickets[index].ttl = options.ttl }
      settle(&state, now: now)
      try report(state.tickets[index], in: state, now: now, json: options.json)
      return state.tickets[index].yieldTo == nil ? 0 : yieldStatus
    }
  case "release":
    let id = try ticketID(options)
    try withState { state, now in
      guard let index = state.tickets.firstIndex(where: { $0.id == id }) else {
        throw missing(id, in: state)
      }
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
        options.force && ticket.session != options.session
          ? "force_released"
          // Released by its owner while asked to make way: it made way. A `run` whose command
          // ended while asked finished its work instead, and is recorded as released.
          : ticket.yieldTo != nil ? "yielded" : "released",
        ticket, in: &state, now: now)
      settle(&state, now: now)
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
  case "pool":
    try pool(options)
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
