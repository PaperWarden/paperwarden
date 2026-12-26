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
      reply["answer"] = job(engine, message.file("in"), message.file("out"), message["limitMs", as: UInt64.self] ?? 0)
      reply["footprint"] = footprint()
    case "grow":
      reply["answer"] = grow(message.file("notes"), ceiling: message["ceiling", as: Int.self] ?? 0)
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

  private func job(_ engine: String, _ input: FileHandle, _ output: FileHandle, _ limitMs: UInt64) -> String {
    var buffer = [CChar](repeating: 0, count: 256)
    if engine == "pdfium" {
      trial_render(pdfium, input.fileDescriptor, output.fileDescriptor, limitMs, &buffer, buffer.count)
    } else {
      trial_qpdf(input.fileDescriptor, output.fileDescriptor, &buffer, buffer.count)
    }
    return String(cString: buffer)
  }

  /// Takes memory until something stops it, noting each step in `notes`.
  /// With a ceiling, a thread ends the helper once its footprint passes it.
  private func grow(_ notes: FileHandle, ceiling: Int) -> String {
    if ceiling > 0 {
      Thread.detachNewThread {
        while footprint() < ceiling { usleep(2000) }
        abort()
      }
    }
    let step = 8 << 20
    // Capped, so that a system without a limit is not brought down.
    for taken in 1...512 {
      guard let block = mmap(nil, step, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), block != MAP_FAILED
      else { return "mmap refused after \((taken - 1) * 8) MB, errno \(errno)" }
      // Different bytes in every page, so that it cannot be compressed away.
      arc4random_buf(block, step)
      note(Int64(footprint()), in: notes)
    }
    return "no limit met at 4096 MB"
  }

  /// Never returns: spins, or does the same job over and over. Counts in
  /// `notes`, so the app can see whether it still runs. With a watchdog, the
  /// helper ends itself after that time.
  private func hang(_ engine: String, _ message: XPCDictionary) -> Never {
    let notes = message.file("notes")
    let watchdogMs = message["watchdogMs", as: Int.self] ?? 0
    if watchdogMs > 0 {
      Thread.detachNewThread {
        usleep(useconds_t(watchdogMs * 1000))
        abort()
      }
    }
    var count: Int64 = 0
    if engine == "spin" {
      while true {
        count += 1
        note(count, in: notes)
      }
    }
    let input = message.file("in")
    let output = message.file("out")
    while true {
      lseek(input.fileDescriptor, 0, SEEK_SET)
      ftruncate(output.fileDescriptor, 0)
      lseek(output.fileDescriptor, 0, SEEK_SET)
      _ = job(engine, input, output, 8000)
      count += 1
      note(count, in: notes)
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
