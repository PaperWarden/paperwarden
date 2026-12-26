import Darwin
import Foundation
import XPC

// The app and the helper talk in XPCDictionary messages: iOS refuses an
// NSXPCConnection to an Enhanced Security extension ("NSXPC connection type
// unavailable"). Files cross as open descriptors only.

extension XPCDictionary {
  func set(_ key: String, _ file: FileHandle) {
    withUnsafeUnderlyingDictionary { xpc_dictionary_set_fd($0, key, file.fileDescriptor) }
  }

  func file(_ key: String) -> FileHandle {
    FileHandle(fileDescriptor: withUnsafeUnderlyingDictionary { xpc_dictionary_dup_fd($0, key) }, closeOnDealloc: true)
  }
}

/// This process's memory footprint, as the system counts it for its limit.
func footprint() -> Int {
  var info = task_vm_info_data_t()
  var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
  let result = withUnsafeMutablePointer(to: &info) {
    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
      task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
    }
  }
  return result == KERN_SUCCESS ? Int(info.phys_footprint) : -1
}

func note(_ value: Int64, in file: FileHandle) {
  var value = value
  pwrite(file.fileDescriptor, &value, 8, 0)
}

func noted(in file: FileHandle) -> Int64 {
  var value: Int64 = 0
  return pread(file.fileDescriptor, &value, 8, 0) == 8 ? value : -1
}
