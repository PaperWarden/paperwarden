import Darwin
import ExtensionFoundation
import Foundation
import SwiftUI
import XPC
import os

@available(iOS 26.0, *)
extension AppExtensionPoint {
  @Definition
  static var engines: AppExtensionPoint {
    Name("engines")
    EnhancedSecurity()
  }
}

@main
struct TrialApp: App {
  @State private var lines: [String] = []

  var body: some Scene {
    WindowGroup {
      ScrollView {
        Text(lines.joined(separator: "\n")).font(.caption2.monospaced())
          .frame(maxWidth: .infinity, alignment: .leading).padding()
      }
      .task {
        guard #available(iOS 26.0, *) else { return lines.append("No helper before iOS 26.") }
        await Trial { lines.append($0) }.run()
      }
    }
  }
}

struct Failure: Error, CustomStringConvertible { let description: String }

/// One running helper and its session.
@available(iOS 26.0, *)
final class Running: @unchecked Sendable {
  let process: AppExtensionProcess
  let session: XPCSession
  let started: Double
  private let ended = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

  var endedAt: ContinuousClock.Instant? { ended.withLock { $0 } }

  private init(_ identity: AppExtensionIdentity) async throws {
    let clock = ContinuousClock()
    let begin = clock.now
    let ended = self.ended
    process = try await AppExtensionProcess(
      configuration: .init(
        appExtensionIdentity: identity,
        onInterruption: { ended.withLock { $0 = $0 ?? ContinuousClock().now } }))
    session = try process.makeXPCSession()
    do { try session.activate() } catch {
      session.cancel(reason: "not activated")
      throw error
    }
    started = milliseconds(clock.now - begin)
  }

  // iOS ends an app that drops a session without cancelling it.
  deinit { session.cancel(reason: "dropped") }

  /// A running helper, or an error if none starts in time.
  static func start(_ identity: AppExtensionIdentity, within seconds: Double = 5) async throws -> Running {
    let once = OSAllocatedUnfairLock(initialState: false)
    return try await withCheckedThrowingContinuation { continuation in
      @Sendable func finish(_ result: Result<Running, Error>) {
        if once.withLock({ let was = $0; $0 = true; return was }) { return }
        continuation.resume(with: result)
      }
      DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
        finish(.failure(Failure(description: "did not start in \(seconds) s")))
      }
      Task.detached {
        do { finish(.success(try await Running(identity))) } catch { finish(.failure(error)) }
      }
    }
  }

  /// The answer, or an error when the helper goes away or takes too long.
  func ask(_ order: String, within seconds: Double = 5, _ fill: (inout XPCDictionary) -> Void = { _ in })
    async throws -> XPCDictionary
  {
    var message = XPCDictionary()
    message["do"] = order
    fill(&message)
    let once = OSAllocatedUnfairLock(initialState: false)
    let answer: Box = try await withCheckedThrowingContinuation { continuation in
      @Sendable func finish(_ result: Result<Box, Error>) {
        if once.withLock({ let was = $0; $0 = true; return was }) { return }
        continuation.resume(with: result)
      }
      DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
        finish(.failure(Failure(description: "no answer in \(seconds) s")))
      }
      session.send(message: message) { result in
        switch result {
        case .success(let reply): finish(.success(Box(reply)))
        case .failure(let error): finish(.failure(Failure(description: "helper gone: \(error)")))
        }
      }
    }
    return answer.value
  }

  func pid() async throws -> Int { try await ask("hello")["pid", as: Int.self] ?? -1 }

  /// Starts a job that never ends, and does not wait for it.
  func hang(_ engine: String, _ notes: FileHandle, watchdogMs: Int = 0, input: FileHandle? = nil, output: FileHandle? = nil) {
    var message = XPCDictionary()
    message["do"] = "hang"
    message["engine"] = engine
    message["watchdogMs"] = watchdogMs
    message.set("notes", notes)
    if let input, let output {
      message.set("in", input)
      message.set("out", output)
    }
    session.send(message: message) { _ in }
  }

  func end() {
    session.cancel(reason: "done")
    process.invalidate()
  }
}

/// Whether a process exists, as far as this app may know.
func state(of pid: Int) -> String {
  if kill(pid_t(pid), 0) == 0 { return "exists" }
  return errno == ESRCH ? "gone" : errno == EPERM ? "exists" : "errno \(errno)"
}

struct Box: @unchecked Sendable {
  let value: XPCDictionary
  init(_ value: XPCDictionary) { self.value = value }
}

func milliseconds(_ duration: Duration) -> Double {
  (Double(duration.components.seconds) * 1e3 + Double(duration.components.attoseconds) / 1e15).rounded()
}

func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

@available(iOS 26.0, *)
struct Trial {
  let show: @MainActor (String) -> Void
  private let folder = FileManager.default.temporaryDirectory
  private let results = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("results.jsonl")

  init(show: @escaping @MainActor (String) -> Void) { self.show = show }

  /// Each result goes to disk at once, so it survives if the app does not.
  private func record(_ step: String, _ values: [String: Any]) async {
    let line = values.merging(["step": step, "appPid": Int(getpid())]) { $1 }
    var data = try! JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes])
    data.append(10)
    let file = try! FileHandle(forWritingTo: results)
    file.seekToEndOfFile()
    file.write(data)
    try? file.close()
    await show(String(decoding: data, as: UTF8.self))
  }

  private func scratch(_ name: String) -> FileHandle {
    let url = folder.appendingPathComponent(name)
    FileManager.default.createFile(atPath: url.path, contents: nil)
    return try! FileHandle(forUpdating: url)
  }

  func run() async {
    FileManager.default.createFile(atPath: results.path, contents: nil)
    let system = ProcessInfo.processInfo
    await record("device", [
      "system": system.operatingSystemVersionString, "memoryMB": Int(system.physicalMemory >> 20),
      "appAvailableMB": os_proc_available_memory() >> 20,
    ])
    do {
      let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .engines)
      guard let identity = monitor.identities.first else {
        return await record("stopped", ["why": "no helper found", "state": "\(monitor.state)"])
      }
      try await basics(identity)
      try await corpus(identity)
      for how in ["abort", "bad access"] { try await crash(identity, how) }
      try await stopFromOutside(identity)
      try await stopFromInside(identity)
      try await memory(identity)
      let last = try await Running.start(identity)
      let pid = try await last.pid()
      last.end()
      await record("finished", ["helperStillStarts": pid > 0])
    } catch {
      await record("stopped", ["why": "\(error)"])
    }
  }

  private func basics(_ identity: AppExtensionIdentity) async throws {
    let helper = try await Running.start(identity)
    let hello = try await helper.ask("hello")
    await record("start", [
      "ms": helper.started, "helperPid": hello["pid", as: Int.self] ?? -1,
      "footprintMB": (hello["footprint", as: Int.self] ?? 0) >> 20,
      "availableMB": (hello["available", as: Int.self] ?? 0) >> 20,
    ])
    let secret = folder.appendingPathComponent("secret.txt")
    try "x".write(to: secret, atomically: true, encoding: .utf8)
    let probed = try await helper.ask("probe") { $0["path"] = secret.path }
    var found: [String: Any] = [:]
    for key in probed.keys { found[key] = probed[key, as: String.self] ?? "?" }
    await record("sandbox", found)
    helper.end()
  }

  /// Every corpus PDF through both engines, without the pre-check that the
  /// app always runs first. One helper per job, as on Android.
  private func corpus(_ identity: AppExtensionIdentity) async throws {
    let files = (Bundle.main.urls(forResourcesWithExtension: "pdf", subdirectory: "corpus") ?? [])
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
    for file in files {
      for engine in ["pdfium", "qpdf"] {
        let helper = try await Running.start(identity)
        let input = try FileHandle(forReadingFrom: file)
        let output = scratch("output")
        let clock = ContinuousClock()
        let begin = clock.now
        var values: [String: Any] = ["file": file.lastPathComponent, "engine": engine]
        do {
          let answer = try await helper.ask("job", within: 10) {
            $0["engine"] = engine
            $0["limitMs"] = UInt64(8000)
            $0.set("in", input)
            $0.set("out", output)
          }
          values["answer"] = answer["answer", as: String.self] ?? "?"
          values["footprintMB"] = (answer["footprint", as: Int.self] ?? 0) >> 20
        } catch {
          values["answer"] = "\(error)"
        }
        values["ms"] = milliseconds(clock.now - begin)
        values["outputBytes"] = Int(lseek(output.fileDescriptor, 0, SEEK_END))
        // Ends itself, so that the next job gets a new process.
        values["helperPid"] = (try? await helper.pid()) ?? -1
        _ = try? await helper.ask("quit")
        helper.end()
        await record("job", values)
      }
    }
  }

  private func crash(_ identity: AppExtensionIdentity, _ how: String) async throws {
    let helper = try await Running.start(identity)
    let begin = ContinuousClock().now
    var told = "nothing"
    do {
      _ = try await helper.ask("crash") { $0["how"] = how }
    } catch { told = "\(error)" }
    await pause(500)
    let next = try await Running.start(identity)
    let pid = try await next.pid()
    next.end()
    await record("crash", [
      "how": how, "appToldBy": told, "callbackAfterMs": helper.endedAt.map { milliseconds($0 - begin) } ?? -1,
      "nextHelperPid": pid, "nextStartMs": next.started,
    ])
    helper.end()
  }

  /// The app tries to end a helper that spins. Each has a watchdog of its
  /// own at 8 s, so that the trial goes on whatever happens.
  private func stopFromOutside(_ identity: AppExtensionIdentity) async throws {
    for with in ["session.cancel()", "process.invalidate()", "both", "kill()"] {
      let helper = try await Running.start(identity)
      let pid = try await helper.pid()
      let notes = scratch("notes")
      let clock = ContinuousClock()
      let hung = clock.now
      helper.hang("spin", notes, watchdogMs: 8000)
      await pause(1000)
      let begin = clock.now
      var values: [String: Any] = ["with": with, "helperPid": pid]
      switch with {
      case "session.cancel()": helper.session.cancel(reason: "stop")
      case "process.invalidate()": helper.process.invalidate()
      case "both": helper.end()
      default: values["killResult"] = kill(pid_t(pid), SIGKILL) == 0 ? "sent" : String(cString: strerror(errno))
      }
      let still = await waitUntilStill(notes, atMost: 2)
      values["countStillAfterMs"] = still.map { milliseconds($0 - begin) } ?? -1
      values["processAfterStop"] = state(of: pid)
      let count = noted(in: notes)
      // The next job.
      do {
        let next = try await Running.start(identity, within: 2)
        values["nextPid"] = try await next.ask("hello", within: 2)["pid", as: Int.self] ?? -1
        next.end()
      } catch { values["nextPid"] = "\(error)" }
      values["wokeUpAgain"] = noted(in: notes) != count
      // Until the watchdog has certainly run.
      while clock.now - hung < .milliseconds(8500) { await pause(50) }
      values["processAfterItsWatchdog"] = state(of: pid)
      values["callbackAfterMs"] = helper.endedAt.map { milliseconds($0 - begin) } ?? -1
      helper.end()
      await record("stop from the app", values)
    }
  }

  /// The helper ends itself, as Android's watchdog does, while an engine does
  /// the same job over and over on a real or a hostile file.
  private func stopFromInside(_ identity: AppExtensionIdentity) async throws {
    for engine in ["spin", "pdfium", "qpdf"] {
      for name in engine == "spin" ? ["large-image"] : ["large-image", "flate-bomb"] {
        let file = Bundle.main.url(forResource: name, withExtension: "pdf", subdirectory: "corpus")!
        let helper = try await Running.start(identity)
        let pid = try await helper.pid()
        let notes = scratch("notes")
        let clock = ContinuousClock()
        let begin = clock.now
        helper.hang(
          engine, notes, watchdogMs: 2000, input: try FileHandle(forReadingFrom: file), output: scratch("output"))
        while state(of: pid) == "exists", clock.now - begin < .seconds(6) { await pause(2) }
        let gone = milliseconds(clock.now - begin)
        let next = try await Running.start(identity)
        let nextPid = try await next.pid()
        await record("stop from the helper", [
          "busyWith": engine, "file": engine == "spin" ? "none" : name, "limitMs": 2000, "count": noted(in: notes),
          "processGoneAfterMs": state(of: pid) == "gone" ? gone : -1,
          "callbackAfterMs": helper.endedAt.map { milliseconds($0 - begin) } ?? -1,
          "helperPid": pid, "nextPid": nextPid, "nextAnswersAfterMs": milliseconds(clock.now - begin),
        ])
        next.end()
        helper.end()
      }
    }
  }

  /// When the count last changed, once it has been still for half a second.
  private func waitUntilStill(_ notes: FileHandle, atMost seconds: Double) async -> ContinuousClock.Instant? {
    let clock = ContinuousClock()
    let end = clock.now + .seconds(seconds)
    var value = noted(in: notes)
    var changed = clock.now
    while clock.now < end {
      await pause(5)
      let now = noted(in: notes)
      if now != value { (value, changed) = (now, clock.now) }
      if clock.now - changed > .milliseconds(500) { return changed }
    }
    return nil
  }

  /// With no ceiling of ours, twice, then with one of 512 MB, as on Android.
  private func memory(_ identity: AppExtensionIdentity) async throws {
    for ceiling in [0, 0, 512] {
      let helper = try await Running.start(identity)
      let available = try await helper.ask("hello")["available", as: Int.self] ?? 0
      let notes = scratch("notes")
      var answer: String
      do {
        answer = try await helper.ask("grow", within: 60) {
          $0["ceiling"] = ceiling << 20
          $0.set("notes", notes)
        }["answer", as: String.self] ?? "?"
      } catch { answer = "\(error)" }
      await record("memory", [
        "ourCeilingMB": ceiling, "availableAtStartMB": available >> 20,
        "lastFootprintMB": Int(noted(in: notes) >> 20), "end": answer,
        "appAvailableMB": os_proc_available_memory() >> 20,
      ])
      // Ends itself if it still runs, so that the memory goes back.
      _ = try? await helper.ask("quit", within: 2)
      helper.end()
      await pause(1000)
    }
  }
}
