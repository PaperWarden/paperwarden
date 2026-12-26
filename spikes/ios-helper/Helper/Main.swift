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
    switch message["do", as: String.self] ?? "" {
    case "hello":
      reply["pid"] = Int(getpid())
    case "job":
      reply["answer"] = job(message, &reply)
    case "quit":
      exit(0)
    default:
      reply["answer"] = "unknown request"
    }
    return reply
  }

  private func job(_ message: XPCDictionary, _ reply: inout XPCDictionary) -> String {
    guard let input = Shared("in", in: message), let output = Shared("out", in: message),
      let notes = Shared("notes", in: message)
    else { return "no shared memory" }
    // The most memory used so far, as the app last sees it should iOS end
    // the helper.
    Thread.detachNewThread {
      while true {
        notes.number = Int64(footprint(peak: true))
        usleep(200)
      }
    }
    // As on Android: the helper ends itself when the time is up.
    Thread.detachNewThread {
      sleep(ms: 20_000)
      abort()
    }
    let lengths = (0..<(message["count", as: Int.self] ?? 0)).map { message["length\($0)", as: Int.self] ?? 0 }
    var buffer = [CChar](repeating: 0, count: 256)
    let written = trial_tool(
      message["tool", as: String.self] ?? "", pdfium, input.bytes, lengths, lengths.count,
      message["pages", as: UInt32.self] ?? 0, message["in place", as: Bool.self] ?? false, output.bytes, output.size,
      &buffer, buffer.count)
    reply["written"] = written
    reply["peak"] = footprint(peak: true)
    return String(cString: buffer)
  }
}
