import Darwin
import Foundation
import MachO

/// While the main thread is inside `scheduleTask` for longer than `thresholdNs`, suspends every
/// thread of the app for a moment and records the stack, QoS, run state and dispatch queue of the
/// main thread, the JavaScript thread and the `expo.modules.jsi.release` queue. Frames in the app
/// binary are recorded as offsets, for `atos` with the dSYM (see `scripts/symbolicate.sh`); frames in
/// system libraries are named in-process.
final class StallCapture {
  private struct RawThread {
    var port: thread_act_t = 0
    var pc: UInt64 = 0
    var frames: [UInt64] = Array(repeating: 0, count: 48)
    var frameCount = 0
    var runState: Int32 = 0
    var cpuUsage: Int32 = 0
    var dispatchQueueAddress: UInt64 = 0
    /// Read while the thread is suspended: the queue it was running and its QoS at that moment.
    var queuePointer: UInt = 0
    var qos: qos_class_t = QOS_CLASS_UNSPECIFIED
  }

  private let lock = NSLock()
  private var inFlightSince: UInt64 = 0
  private var eventId = 0
  private var capturedEventId = -1
  private var running = false
  private(set) var captures: [[String: Any]] = []
  private let thresholdNs: UInt64
  private let maxCaptures: Int
  private var mainPort: thread_act_t = 0

  init(thresholdMs: Double = 8, maxCaptures: Int = 3) {
    self.thresholdNs = UInt64(thresholdMs * 1_000_000)
    self.maxCaptures = maxCaptures
  }

  /// Called on the main thread around each `scheduleTask` call.
  func enter() {
    lock.lock()
    if mainPort == 0 { mainPort = mach_thread_self() }
    inFlightSince = DispatchTime.now().uptimeNanoseconds
    eventId += 1
    lock.unlock()
  }

  func exit() {
    lock.lock()
    inFlightSince = 0
    lock.unlock()
  }

  func start() {
    lock.lock()
    running = true
    captures.removeAll()
    lock.unlock()
    let thread = Thread { [weak self] in
      while let self, self.isRunning() {
        usleep(1_000)
        self.lock.lock()
        let since = self.inFlightSince
        let id = self.eventId
        let due = since != 0 && id != self.capturedEventId && self.captures.count < self.maxCaptures
          && DispatchTime.now().uptimeNanoseconds - since > self.thresholdNs
        if due { self.capturedEventId = id }
        let main = self.mainPort
        self.lock.unlock()
        if due {
          let waited = Double(DispatchTime.now().uptimeNanoseconds - since) / 1_000_000
          let capture = self.capture(mainPort: main, waitedMs: waited)
          self.lock.lock()
          self.captures.append(capture)
          self.lock.unlock()
        }
      }
    }
    thread.qualityOfService = .userInteractive
    thread.name = "stall-capture"
    thread.start()
  }

  func stop() -> [[String: Any]] {
    lock.lock()
    running = false
    let result = captures
    lock.unlock()
    return result
  }

  private func isRunning() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return running
  }

  private func capture(mainPort: thread_act_t, waitedMs: Double) -> [String: Any] {
    var list: thread_act_array_t?
    var count: mach_msg_type_number_t = 0
    guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else {
      return ["error": "task_threads failed"]
    }
    let me = mach_thread_self()
    // Allocate before suspending: a suspended thread may hold the allocator's lock.
    var raw = [RawThread](repeating: RawThread(), count: Int(count))
    for i in 0..<Int(count) { raw[i].port = list[i] }
    for i in 0..<Int(count) where list[i] != me { thread_suspend(list[i]) }
    for i in 0..<Int(count) where list[i] != me {
      Self.read(&raw[i])
    }
    for i in 0..<Int(count) where list[i] != me { thread_resume(list[i]) }

    var threads: [[String: Any]] = []
    for t in raw where t.port != me {
      let name = Self.threadName(t.port)
      let queue = Self.queueLabel(pointer: t.queuePointer)
      let isMain = t.port == mainPort
      let frames = (0..<t.frameCount).map { Self.describe(t.frames[$0]) }
      let inScheduler = frames.contains { $0.contains("RuntimeScheduler") || $0.contains("ExpoModulesJSI") }
      let isReleaseQueue = queue == "expo.modules.jsi.release"
      let isJavaScript = name.contains("JavaScript")
      guard isMain || isReleaseQueue || isJavaScript || inScheduler else { continue }
      threads.append([
        "role": isMain ? "main" : isReleaseQueue ? "release queue" : isJavaScript ? "JavaScript" : "other",
        "name": name,
        "queue": queue,
        "qos": Self.qosName(t.qos),
        "runState": Self.runStateName(t.runState),
        "frames": frames,
      ])
    }
    for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
    vm_deallocate(
      mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
    mach_port_deallocate(mach_task_self_, me)
    return ["mainWaitedMsAtCapture": waitedMs, "threads": threads]
  }

  /// Reads one suspended thread: registers, frame-pointer chain, run state, dispatch queue.
  private static func read(_ t: inout RawThread) {
    #if arch(arm64)
    var state = arm_thread_state64_t()
    var stateCount = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &state) {
      $0.withMemoryRebound(to: natural_t.self, capacity: Int(stateCount)) {
        thread_get_state(t.port, ARM_THREAD_STATE64, $0, &stateCount)
      }
    }
    if kr == KERN_SUCCESS {
      let pc = UInt64(state.__pc) & 0x0000_000F_FFFF_FFFF
      let lr = UInt64(state.__lr) & 0x0000_000F_FFFF_FFFF
      var fp = UInt64(state.__fp)
      t.frames[0] = pc
      t.frames[1] = lr
      var n = 2
      while n < t.frames.count, fp != 0, fp % 8 == 0 {
        let frame = UnsafePointer<UInt64>(bitPattern: UInt(fp))!
        let next = frame[0]
        let ret = frame[1] & 0x0000_000F_FFFF_FFFF
        if ret == 0 || next <= fp { break }
        t.frames[n] = ret
        n += 1
        fp = next
      }
      t.frameCount = n
    }
    #endif
    var basic = thread_basic_info()
    var basicCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &basic) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
        thread_info(t.port, thread_flavor_t(THREAD_BASIC_INFO), $0, &basicCount)
      }
    }
    t.runState = basic.run_state
    t.cpuUsage = basic.cpu_usage
    var ident = thread_identifier_info()
    var identCount = mach_msg_type_number_t(
      MemoryLayout<thread_identifier_info>.size / MemoryLayout<natural_t>.size)
    let ik = withUnsafeMutablePointer(to: &ident) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(identCount)) {
        thread_info(t.port, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &identCount)
      }
    }
    if ik == KERN_SUCCESS {
      t.dispatchQueueAddress = ident.dispatch_qaddr
      if ident.dispatch_qaddr != 0, let slot = UnsafePointer<UInt>(bitPattern: UInt(ident.dispatch_qaddr)) {
        t.queuePointer = slot.pointee
      }
    }
    if let pthread = pthread_from_mach_thread_np(t.port) {
      var relative: Int32 = 0
      pthread_get_qos_class_np(pthread, &t.qos, &relative)
    }
  }

  private static func queueLabel(pointer queuePointer: UInt) -> String {
    guard queuePointer != 0, let raw = UnsafeRawPointer(bitPattern: queuePointer) else { return "" }
    return Unmanaged<DispatchQueue>.fromOpaque(raw).takeUnretainedValue().label
  }

  private static func threadName(_ port: thread_act_t) -> String {
    guard let pthread = pthread_from_mach_thread_np(port) else { return "" }
    var buffer = [CChar](repeating: 0, count: 128)
    pthread_getname_np(pthread, &buffer, buffer.count)
    return String(cString: buffer)
  }

  private static func qosName(_ qos: qos_class_t) -> String {
    switch qos {
    case QOS_CLASS_USER_INTERACTIVE: return "userInteractive"
    case QOS_CLASS_USER_INITIATED: return "userInitiated"
    case QOS_CLASS_DEFAULT: return "default"
    case QOS_CLASS_UTILITY: return "utility"
    case QOS_CLASS_BACKGROUND: return "background"
    default: return "unspecified"
    }
  }

  private static func runStateName(_ state: Int32) -> String {
    switch state {
    case TH_STATE_RUNNING: return "runnable"
    case TH_STATE_WAITING: return "waiting"
    case TH_STATE_STOPPED: return "stopped"
    case TH_STATE_UNINTERRUPTIBLE: return "uninterruptible"
    case TH_STATE_HALTED: return "halted"
    default: return "\(state)"
    }
  }

  /// `image+0xoffset symbol` for system images; `app+0xoffset` for the app binary (symbolicated
  /// offline with the dSYM, because a static Release build exports no symbols for `dladdr`).
  private static func describe(_ address: UInt64) -> String {
    var info = Dl_info()
    guard dladdr(UnsafeRawPointer(bitPattern: UInt(address)), &info) != 0, let base = info.dli_fbase else {
      return String(format: "0x%llx", address)
    }
    let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
    let offset = address - UInt64(UInt(bitPattern: base))
    if image == ProcessInfo.processInfo.processName {
      return String(format: "app+0x%llx", offset)
    }
    let symbol = info.dli_sname.map { String(cString: $0) } ?? "?"
    return String(format: "%@+0x%llx %@", image, offset, symbol)
  }
}
