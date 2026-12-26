import Darwin
import Foundation
import XPC

// The app and the helper talk in XPCDictionary messages: iOS refuses an
// NSXPCConnection to an Enhanced Security extension ("NSXPC connection type
// unavailable"). Documents cross as bytes: on a device, open descriptors do
// not arrive (see the "handles" step).

extension XPCDictionary {
  func set(_ key: String, _ data: Data) {
    data.withUnsafeBytes { bytes in
      withUnsafeUnderlyingDictionary { xpc_dictionary_set_data($0, key, bytes.baseAddress!, bytes.count) }
    }
  }

  func data(_ key: String) -> Data? {
    withUnsafeUnderlyingDictionary {
      var length = 0
      guard let bytes = xpc_dictionary_get_data($0, key, &length) else { return nil }
      return Data(bytes: bytes, count: length)
    }
  }
}

/// A number both processes see, in shared memory.
struct Notes: @unchecked Sendable {
  private static let size = Int(vm_page_size)
  private let memory: UnsafeMutableRawPointer

  init() {
    memory = mmap(nil, Self.size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0)
    value = -1
  }

  /// The one the app put in `message`, if it arrived.
  init?(in message: XPCDictionary) {
    var region: UnsafeMutableRawPointer?
    let size = message.withUnsafeUnderlyingDictionary { dictionary -> Int in
      guard let shared = xpc_dictionary_get_value(dictionary, "notes") else { return 0 }
      return xpc_shmem_map(shared, &region)
    }
    guard size > 0, let region else { return nil }
    memory = region
  }

  func put(in message: XPCDictionary) {
    message.withUnsafeUnderlyingDictionary {
      xpc_dictionary_set_value($0, "notes", xpc_shmem_create(memory, Self.size))
    }
  }

  var value: Int64 {
    get { shared_read(memory) }
    nonmutating set { shared_write(memory, newValue) }
  }
}

/// `usleep` takes less than a second only.
func sleep(ms: Int) { Thread.sleep(forTimeInterval: Double(ms) / 1000) }

/// This process's memory footprint, as the system counts it for its limit.
func footprint(peak: Bool = false) -> Int {
  var info = task_vm_info_data_t()
  var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
  let result = withUnsafeMutablePointer(to: &info) {
    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
      task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
    }
  }
  return result == KERN_SUCCESS ? Int(peak ? UInt64(info.ledger_phys_footprint_peak) : info.phys_footprint) : -1
}
