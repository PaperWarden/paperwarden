import Darwin
import ExtensionFoundation
import Foundation
import SwiftUI
import UIKit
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
      .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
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

  func end() {
    session.cancel(reason: "done")
    process.invalidate()
  }

  /// Ends the helper and waits until its process is gone: how long that took,
  /// or -1 if it was still there after 3 s.
  @discardableResult
  func endAndWait(_ pid: Int, invalidate: Bool = false, pauseAfter: Int = 100) async -> Double {
    let clock = ContinuousClock()
    let begin = clock.now
    _ = try? await ask("quit", within: 1)
    session.cancel(reason: "done")
    if invalidate { process.invalidate() }
    while state(of: pid) != "gone" {
      if clock.now - begin > .seconds(3) { return -1 }
      await pause(1)
    }
    let gone = milliseconds(clock.now - begin)
    // Without this, iOS now and then ends the helper that is started next.
    await pause(pauseAfter)
    return gone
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

  private static let tools = [
    "rewrite", "rotate", "extract", "merge 2", "merge 10", "encrypt", "decrypt", "compress", "compress smallest",
    "privacy", "organize", "organize, pages twice", "sign", "redact", "redact 10 pages", "fill form",
  ]
  private static let sizes = [1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30]

  func run() async {
    FileManager.default.createFile(atPath: results.path, contents: nil)
    await record("device", [
      "system": ProcessInfo.processInfo.operatingSystemVersionString,
      "memoryMB": Int(ProcessInfo.processInfo.physicalMemory >> 20),
    ])
    do {
      let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .engines)
      guard let identity = monitor.identities.first else { return await record("stopped", ["why": "no helper found"]) }
      let output = Shared(size: 96 << 20)
      for kind in ["scans", "picture", "text"] {
        for tool in Self.tools {
          for inPlace in tool.hasPrefix("redact") ? [false] : [false, true] {
            try await climb(identity, tool, kind, inPlace, output)
          }
        }
      }
      await record("finished", [:])
    } catch {
      await record("stopped", ["why": "\(error)"])
    }
  }

  /// One document of about `size` MB, in shared memory.
  private struct Document {
    let memory: Shared
    let lengths: [Int]
    let pages: UInt32
    var total: Int { lengths.reduce(0, +) }

    init?(_ tool: String, _ kind: String, _ size: Int) {
      memory = Shared(size: (size + 24) << 20)
      var lengths = [Int](repeating: 0, count: 10)
      var pages: UInt32 = 0
      let count = trial_make(tool, kind, size << 20, memory.bytes, memory.size, &lengths, &pages)
      guard count > 0 else { memory.free(); return nil }
      self.lengths = Array(lengths[..<count])
      self.pages = pages
    }
  }

  /// Larger and larger documents until one fails; that one again, twice; and
  /// the last one that worked, four more times.
  private func climb(
    _ identity: AppExtensionIdentity, _ tool: String, _ kind: String, _ inPlace: Bool, _ output: Shared
  ) async throws {
    var best: (size: Int, runs: [Run])?
    var worst: (size: Int, runs: [Run])?
    var before = 0
    for size in Self.sizes {
      guard let document = Document(tool, kind, size) else { break }
      defer { document.memory.free() }
      // Small sizes can come to the same document.
      if document.total == before { continue }
      before = document.total
      let run = try await self.run(identity, tool, document, inPlace, output)
      if run.worked { best = (size, [run]); continue }
      worst = (size, [run])
      for _ in 1...2 { worst!.runs.append(try await self.run(identity, tool, document, inPlace, output)) }
      break
    }
    if let size = best?.size, let document = Document(tool, kind, size) {
      for _ in 1...4 { best!.runs.append(try await self.run(identity, tool, document, inPlace, output)) }
      document.memory.free()
    }
    func tell(_ of: (size: Int, runs: [Run])?) -> [String: Any] {
      guard let of else { return [:] }
      return [
        "inputMB": tenths(of.runs[0].input), "outputMB": tenths(of.runs.map(\.output).max()!),
        "pages": of.runs[0].pages, "worked": of.runs.filter(\.worked).count, "runs": of.runs.count,
        "peakMB": tenths(of.runs.map(\.peak).max()!), "ms": of.runs.map(\.ms).max()!,
        "answers": Array(Set(of.runs.map(\.answer))).sorted(),
      ]
    }
    await record("limit", [
      "tool": tool, "kind": kind, "way": inPlace ? "in place" : "as the service", "largestThatWorked": tell(best),
      "smallestThatFailed": tell(worst),
    ])
  }

  private struct Run {
    let worked: Bool
    let answer: String
    let input, output, peak: Int
    let pages: UInt32
    let ms: Double
  }

  private func run(
    _ identity: AppExtensionIdentity, _ tool: String, _ document: Document, _ inPlace: Bool, _ output: Shared
  ) async throws -> Run {
    let helper = try await Running.start(identity)
    let pid = try await helper.pid()
    let notes = Shared(size: Int(vm_page_size))
    defer { notes.free() }
    let begin = ContinuousClock().now
    var answer: String
    var written = 0
    var peak = 0
    do {
      let reply = try await helper.ask("job", within: 25) {
        $0["tool"] = tool
        $0["in place"] = inPlace
        $0["pages"] = document.pages
        $0["count"] = document.lengths.count
        for (n, length) in document.lengths.enumerated() { $0["length\(n)"] = length }
        document.memory.put("in", in: $0)
        output.put("out", in: $0)
        notes.put("notes", in: $0)
      }
      answer = reply["answer", as: String.self] ?? "?"
      written = reply["written", as: Int.self] ?? 0
      peak = reply["peak", as: Int.self] ?? 0
    } catch { answer = "\(error)" }
    let ms = milliseconds(ContinuousClock().now - begin)
    let seen = Int(notes.number)
    await helper.endAndWait(pid)
    return Run(
      worked: answer.hasPrefix("Transformed"), answer: answer, input: document.total, output: written,
      peak: max(peak, seen), pages: document.pages, ms: ms)
  }
}

func tenths(_ bytes: Int) -> Double { (Double(bytes) / 104857.6).rounded() / 10 }
