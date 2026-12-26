import Darwin
import Foundation
import XPC

// The app and the helper talk in XPCDictionary messages, and share memory for
// the documents: on a device, open files do not reach the helper.

/// Memory both processes see.
struct Shared: @unchecked Sendable {
  let start: UnsafeMutableRawPointer
  let size: Int

  init(size: Int) {
    self.size = size
    start = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0)
  }

  /// The one the app put in `message`, if it arrived.
  init?(_ key: String, in message: XPCDictionary) {
    var region: UnsafeMutableRawPointer?
    size = message.withUnsafeUnderlyingDictionary { dictionary -> Int in
      guard let shared = xpc_dictionary_get_value(dictionary, key) else { return 0 }
      return xpc_shmem_map(shared, &region)
    }
    guard size > 0, let region else { return nil }
    start = region
  }

  func put(_ key: String, in message: XPCDictionary) {
    message.withUnsafeUnderlyingDictionary { xpc_dictionary_set_value($0, key, xpc_shmem_create(start, size)) }
  }

  func free() { munmap(start, size) }

  var bytes: UnsafeMutablePointer<UInt8> { start.assumingMemoryBound(to: UInt8.self) }

  /// The first number in it.
  var number: Int64 {
    get { shared_read(start) }
    nonmutating set { shared_write(start, newValue) }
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
