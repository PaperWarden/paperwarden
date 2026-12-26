import Darwin
import ExtensionFoundation
import Foundation
import XPC
import os

protocol TrialExtension: AppExtension {}

extension TrialExtension {
  var configuration: some AppExtensionConfiguration {
    ConnectionHandler(onSessionRequest: { request in
      request.accept { _ in Helper() }
    })
  }
}

@main
struct TrialHelper: TrialExtension {
  @AppExtensionPoint.Bind
  var boundExtensionPoint: AppExtensionPoint {
    AppExtensionPoint.Identifier(host: "dev.paperwarden.helpertrial", name: "engines")
  }
}

struct Helper: XPCPeerHandler {
  /// The app's own PDFium: .../Trial.app/Extensions/Helper.appex -> Trial.app
  private var pdfium: String {
    Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Frameworks/pdfium.framework/pdfium").path
  }

  func handleIncomingRequest(_ message: XPCDictionary) -> XPCDictionary? {
    var reply = XPCDictionary()
    let engine = message["engine", as: String.self] ?? ""
    switch message["do", as: String.self] ?? "" {
    case "hello":
      reply["pid"] = Int(getpid())
      reply["footprint"] = footprint()
      reply["available"] = os_proc_available_memory()
    case "probe":
      for (key, value) in probe(path: message["path", as: String.self] ?? "") { reply[key] = value }
    case "job":
      // The footprint as the app last sees it, should the helper be ended.
      if let notes = Notes(in: message) {
        Thread.detachNewThread {
          while true {
            notes.value = Int64(footprint(peak: true))
            usleep(200)
          }
        }
      }
      let (answer, output) = job(engine, message.data("in") ?? Data(), message["limitMs", as: UInt64.self] ?? 0)
      reply["answer"] = answer
      reply["footprint"] = footprint(peak: true)
      if !output.isEmpty { reply.set("out", output) }
    case "handle":
      let file = message.withUnsafeUnderlyingDictionary { xpc_dictionary_dup_fd($0, "handle") }
      var byte: UInt8 = 0
      reply["answer"] = file < 0 ? "did not arrive" : read(file, &byte, 1) == 1 ? "arrived and readable" : "arrived, not readable"
    case "shared memory":
      let notes = Notes(in: message)
      notes?.value = 7
      reply["answer"] = notes == nil ? "did not arrive" : "arrived"
    case "grow":
      guard let notes = Notes(in: message) else { reply["answer"] = "no shared memory"; break }
      reply["answer"] = grow(notes, ceiling: message["ceiling", as: Int.self] ?? 0)
    case "quit":
      exit(0)
    case "crash":
      if message["how", as: String.self] == "abort" { abort() }
      UnsafeMutablePointer<Int>(bitPattern: 8)!.pointee = 1
    case "hang":
      hang(engine, message)
    default:
      reply["answer"] = "unknown request"
    }
    return reply
  }

  private func job(_ engine: String, _ input: Data, _ limitMs: UInt64) -> (String, Data) {
    var buffer = [CChar](repeating: 0, count: 256)
    let capacity = 16 << 20
    // Pages count only once written to.
    let memory = mmap(nil, capacity, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)!
    defer { munmap(memory, capacity) }
    let output = memory.assumingMemoryBound(to: UInt8.self)
    let written = input.withUnsafeBytes { bytes -> Int in
      let start = bytes.bindMemory(to: UInt8.self).baseAddress
      return engine == "pdfium"
        ? trial_render(pdfium, start, bytes.count, output, capacity, limitMs, &buffer, buffer.count)
        : trial_qpdf(start, bytes.count, output, capacity, &buffer, buffer.count)
    }
    return (String(cString: buffer), Data(bytes: output, count: written))
  }

  /// Takes memory until something stops it, noting each step in `notes`.
  /// With a ceiling, a thread ends the helper once its footprint passes it.
  private func grow(_ notes: Notes, ceiling: Int) -> String {
    if ceiling > 0 {
      Thread.detachNewThread {
        while footprint() < ceiling { sleep(ms: 2) }
        abort()
      }
    }
    let step = 1 << 20
    // Capped, so that a system without a limit is not brought down.
    for taken in 1...4096 {
      guard let block = mmap(nil, step, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), block != MAP_FAILED
      else { return "mmap refused after \(taken - 1) MB, errno \(errno)" }
      // Different bytes in every page, so that it cannot be compressed away.
      arc4random_buf(block, step)
      notes.value = Int64(footprint())
    }
    return "no limit met at 4096 MB"
  }

  /// Never returns: spins, or does the same job over and over. Counts in
  /// `notes`, so the app can see whether it still runs. With a watchdog, the
  /// helper ends itself after that time.
  private func hang(_ engine: String, _ message: XPCDictionary) {
    guard let notes = Notes(in: message) else { return }
    let watchdogMs = message["watchdogMs", as: Int.self] ?? 0
    if watchdogMs > 0 {
      Thread.detachNewThread {
        sleep(ms: watchdogMs)
        abort()
      }
    }
    var count: Int64 = 0
    if engine == "spin" {
      while true {
        count += 1
        notes.value = count
      }
    }
    let input = message.data("in") ?? Data()
    while true {
      autoreleasepool { _ = job(engine, input, 8000) }
      count += 1
      notes.value = count
    }
  }

  private func probe(path: String) -> [String: String] {
    func outcome(_ result: Int32) -> String { result >= 0 ? "allowed" : "refused: \(String(cString: strerror(errno)))" }
    var found: [String: String] = [:]
    found["read a file of the app by path"] = outcome(open(path, O_RDONLY))
    found["write next to it"] = outcome(open(path + ".helper", O_WRONLY | O_CREAT, 0o600))
    found["write in its own temporary folder"] =
      outcome(open(NSTemporaryDirectory() + "x", O_WRONLY | O_CREAT, 0o600))
    let own = socket(AF_INET, SOCK_STREAM, 0)
    if own < 0 {
      found["open a network socket"] = outcome(own)
    } else {
      // Port 9 of this device: no traffic leaves it.
      var address = sockaddr_in()
      address.sin_family = sa_family_t(AF_INET)
      address.sin_port = in_port_t(9).bigEndian
      address.sin_addr.s_addr = inet_addr("127.0.0.1")
      let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          connect(own, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      // "Connection refused" means that the sandbox let it try.
      found["connect to a network address"] = outcome(result)
    }
    // On Android, RLIMIT_AS is the job's memory ceiling. Is it one here?
    var limit = rlimit()
    getrlimit(RLIMIT_AS, &limit)
    limit.rlim_cur = 1 << 30
    found["set RLIMIT_AS to 1 GB"] = outcome(setrlimit(RLIMIT_AS, &limit))
    let large = mmap(nil, 2 << 30, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
    found["then reserve 2 GB"] = outcome(large == MAP_FAILED ? -1 : 0)
    return found
  }
}
