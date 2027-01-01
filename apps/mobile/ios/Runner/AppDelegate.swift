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
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "BackupFiles") {
      BackupFiles.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PdfiumLibrary") {
      PdfiumLibrary.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AppIcon") {
      AppIcon.register(with: registrar)
    }
  }
}

/// Shows the app icon of the chosen uniform. The names are those of the icon
/// sets in `Assets.xcassets`; navy is the app's own.
final class AppIcon: NSObject {
  private static let uniforms = ["navy", "khaki", "forest", "burgundy", "charcoal", "copper"]

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "dev.paperwarden/icon", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      guard call.method == "set" else { return result(FlutterMethodNotImplemented) }
      guard let uniform = call.arguments as? String, uniforms.contains(uniform) else {
        return result(FlutterError(code: "invalid", message: "unknown uniform", details: nil))
      }
      let name = uniform == "navy" ? nil : "AppIcon-\(uniform.capitalized)"
      let app = UIApplication.shared
      // iOS tells the user about every change, so only a real one is made.
      guard app.supportsAlternateIcons, app.alternateIconName != name else { return result(nil) }
      app.setAlternateIconName(name) { error in
        result(error.map { FlutterError(code: "failed", message: $0.localizedDescription, details: nil) })
      }
    }
  }
}

/// Where the app's PDFium is (#91, ADR-0007).
///
/// iOS has no isolated process, so the Rust core renders in this process,
/// behind its pre-check, with the `pdfium.framework` embedded and signed in
/// the app (`paperwarden_bridge.podspec`). This only answers the framework's
/// path inside the app bundle; it never loads PDFium or sees a document.
final class PdfiumLibrary: NSObject {
  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "dev.paperwarden/render", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "pdfiumPath": result(path())
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  /// The embedded framework's binary, or an error if the app has none.
  private static func path() -> Any {
    guard let frameworks = Bundle.main.privateFrameworksPath else {
      return FlutterError(code: "unavailable", message: "no frameworks directory", details: nil)
    }
    let binary = (frameworks as NSString).appendingPathComponent("pdfium.framework/pdfium")
    guard FileManager.default.isReadableFile(atPath: binary) else {
      return FlutterError(code: "unavailable", message: "PDFium is not in the app", details: nil)
    }
    return binary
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

/// The settings database's location and the settings backup file (#64).
///
/// - `databaseDir`: Application Support/PaperWarden, excluded from backups and
///   encrypted while locked unless open (ADR-0006).
/// - `save`: the bytes the core exported, written to a temporary file and
///   exported with the Files picker to where the user chooses.
/// - `open`: a file the user picks, read in place, at most `maxBytes`, for
///   the core to check. Nothing here reads the content.
final class BackupFiles: NSObject, UIDocumentPickerDelegate {
  private enum Kind { case save, open }
  private struct Pending {
    let kind: Kind
    let result: FlutterResult
    let maxBytes: Int
    let temporary: URL?
  }

  private var pending: Pending?
  private let io = DispatchQueue(label: "dev.paperwarden.backup")

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "dev.paperwarden/backup", binaryMessenger: registrar.messenger())
    let files = BackupFiles()
    channel.setMethodCallHandler { call, result in files.handle(call, result: result) }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "databaseDir": result(Self.databaseDir()?.path)
    case "save": save(call, result: result)
    case "open": open(call, result: result)
    default: result(FlutterMethodNotImplemented)
    }
  }

  private static func databaseDir() -> URL? {
    guard
      var dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("PaperWarden", isDirectory: true)
    else { return nil }
    do {
      // Encrypted while the device is locked unless already open, so SQLite
      // can keep an open database working in the background (#63).
      let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUnlessOpen]
      try FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true, attributes: protection)
      try FileManager.default.setAttributes(protection, ofItemAtPath: dir.path)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try dir.setResourceValues(values)
    } catch {
      return nil
    }
    return dir
  }

  private func save(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard pending == nil else {
      result(FlutterError(code: "busy", message: "a file dialog is already open", details: nil))
      return
    }
    // Either the bytes to save, or `path`: a finished file in this app's
    // temporary directory (a merged PDF, #111), copied without loading it.
    guard let arguments = call.arguments as? [String: Any] else {
      result(FlutterError(code: "invalid", message: "no bytes or file", details: nil))
      return
    }
    let bytes = arguments["bytes"] as? FlutterStandardTypedData
    let source = (arguments["path"] as? String).flatMap(Self.temporaryFile)
    guard (bytes == nil) != (source == nil) else {
      result(FlutterError(code: "invalid", message: "no bytes or file", details: nil))
      return
    }
    let name = (arguments["name"] as? String) ?? "PaperWarden settings.json"
    let temporary = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let file = temporary.appendingPathComponent((name as NSString).lastPathComponent)
    do {
      try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
      if let source {
        try FileManager.default.copyItem(at: source, to: file)
      } else if let bytes {
        try bytes.data.write(to: file, options: .completeFileProtection)
      }
    } catch {
      result("failed")
      return
    }
    let controller = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
    present(controller, Pending(kind: .save, result: result, maxBytes: 0, temporary: temporary))
  }

  /// `path` if it is an existing file inside this app's temporary directory.
  private static func temporaryFile(_ path: String) -> URL? {
    let file = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    let root = FileManager.default.temporaryDirectory.standardizedFileURL
      .resolvingSymlinksInPath().path
    var isDirectory: ObjCBool = false
    guard file.path.hasPrefix(root.hasSuffix("/") ? root : root + "/"),
      FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
      !isDirectory.boolValue
    else { return nil }
    return file
  }

  private func open(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard pending == nil else {
      result(FlutterError(code: "busy", message: "a file dialog is already open", details: nil))
      return
    }
    guard let arguments = call.arguments as? [String: Any],
      let maxBytes = (arguments["maxBytes"] as? NSNumber)?.intValue, maxBytes > 0
    else {
      result(FlutterError(code: "invalid", message: "no limit", details: nil))
      return
    }
    // Any file: the core decides what it is.
    let controller = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
    present(controller, Pending(kind: .open, result: result, maxBytes: maxBytes, temporary: nil))
  }

  private func present(_ controller: UIDocumentPickerViewController, _ request: Pending) {
    guard let presenter = Self.topViewController() else {
      finish(request, cancelled: true)
      return
    }
    controller.allowsMultipleSelection = false
    controller.delegate = self
    pending = request
    presenter.present(controller, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let request = pending else { return }
    pending = nil
    guard request.kind == .open, let url = urls.first else {
      finish(request, cancelled: urls.isEmpty)
      return
    }
    io.async {
      let answer = Self.read(url, maxBytes: request.maxBytes)
      DispatchQueue.main.async { request.result(answer) }
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    guard let request = pending else { return }
    pending = nil
    finish(request, cancelled: true)
  }

  private func finish(_ request: Pending, cancelled: Bool) {
    if let temporary = request.temporary {
      try? FileManager.default.removeItem(at: temporary)
    }
    switch request.kind {
    case .save: request.result(cancelled ? "cancelled" : "saved")
    case .open: request.result(["result": "cancelled"])
    }
  }

  private static func read(_ url: URL, maxBytes: Int) -> [String: Any] {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    var answer: [String: Any] = ["result": "unreadable"]
    var coordination: NSError?
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordination) {
      readable in
      guard let input = try? FileHandle(forReadingFrom: readable) else { return }
      defer { try? input.close() }
      var data = Data()
      do {
        while let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty {
          data.append(chunk)
          if data.count > maxBytes {
            answer = ["result": "tooLarge"]
            return
          }
        }
      } catch {
        return
      }
      answer = ["result": "picked", "bytes": FlutterStandardTypedData(bytes: data)]
    }
    return answer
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
