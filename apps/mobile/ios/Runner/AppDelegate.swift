import Flutter
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PdfPicker") {
      PdfPicker.register(with: registrar)
    }
  }
}

/// Shows the Files picker and copies the picked file into app-private
/// storage (#89).
///
/// The Rust core prepares the destination, an empty file in a fresh workspace
/// under `pickedDir`, and checks the copy afterwards. This only moves bytes:
/// it reads the picked file in place, through the security-scoped access the
/// picker grants, stops past `maxBytes`, and never writes the original or
/// looks at the content. No entitlement is needed.
final class PdfPicker: NSObject, UIDocumentPickerDelegate {
  private struct Pending {
    let destination: URL
    let maxBytes: Int64
    let result: FlutterResult
  }

  private var pending: Pending?
  private let copies = DispatchQueue(label: "dev.paperwarden.picker")

  /// App-private, never backed up, and used for nothing else.
  static var pickedDir: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("picked", isDirectory: true)
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "dev.paperwarden/picker", binaryMessenger: registrar.messenger())
    let picker = PdfPicker()
    channel.setMethodCallHandler { call, result in picker.handle(call, result: result) }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "pickedDir": result(Self.pickedDir.path)
    case "pickPdf": pick(call, result: result)
    default: result(FlutterMethodNotImplemented)
    }
  }

  private func pick(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard pending == nil else {
      result(FlutterError(code: "busy", message: "the picker is already open", details: nil))
      return
    }
    guard let arguments = call.arguments as? [String: Any],
      let path = arguments["destination"] as? String,
      let maxBytes = (arguments["maxBytes"] as? NSNumber)?.int64Value, maxBytes > 0,
      let destination = Self.prepared(path)
    else {
      result(FlutterError(code: "invalid", message: "not a prepared destination", details: nil))
      return
    }
    guard let presenter = Self.topViewController() else {
      result(FlutterError(code: "unavailable", message: "nothing to present from", details: nil))
      return
    }
    // A hint for the picker only; the core checks what the file is.
    let controller = UIDocumentPickerViewController(forOpeningContentTypes: [.pdf], asCopy: false)
    controller.allowsMultipleSelection = false
    controller.delegate = self
    pending = Pending(destination: destination, maxBytes: maxBytes, result: result)
    presenter.present(controller, animated: true)
  }

  /// The destination is an existing, empty file inside `pickedDir`.
  private static func prepared(_ path: String) -> URL? {
    let root = pickedDir.resolvingSymlinksInPath().standardizedFileURL.path
    let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
    guard file.path.hasPrefix(root + "/"),
      let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
      attributes[.type] as? FileAttributeType == .typeRegular,
      (attributes[.size] as? NSNumber)?.int64Value == 0
    else { return nil }
    return file
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let request = pending else { return }
    pending = nil
    guard let url = urls.first else {
      request.result(["result": "cancelled"])
      return
    }
    copies.async {
      let answer = Self.copy(from: url, to: request.destination, maxBytes: request.maxBytes)
      DispatchQueue.main.async { request.result(answer) }
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pending?.result(["result": "cancelled"])
    pending = nil
  }

  private static func copy(from url: URL, to destination: URL, maxBytes: Int64) -> [String: Any] {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    var outcome = "unreadable"
    var coordination: NSError?
    // Lets the file's provider make it available before it is read.
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordination) {
      readable in
      outcome = copyBounded(from: readable, to: destination, maxBytes: maxBytes)
    }
    // The name to show; never used as a path.
    return ["result": outcome, "name": url.lastPathComponent]
  }

  /// Copies at most `maxBytes` and answers `picked`, or stops at the first
  /// byte past it and answers `tooLarge`.
  private static func copyBounded(from source: URL, to destination: URL, maxBytes: Int64) -> String {
    guard let input = try? FileHandle(forReadingFrom: source),
      let output = try? FileHandle(forWritingTo: destination)
    else { return "unreadable" }
    defer {
      try? input.close()
      try? output.close()
    }
    var total: Int64 = 0
    do {
      while let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty {
        total += Int64(chunk.count)
        if total > maxBytes { return "tooLarge" }
        try output.write(contentsOf: chunk)
      }
      try output.synchronize()
    } catch {
      return "unreadable"
    }
    return "picked"
  }

  private static func topViewController() -> UIViewController? {
    let window = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }
    var top = window?.rootViewController
    while let presented = top?.presentedViewController { top = presented }
    return top
  }
}
