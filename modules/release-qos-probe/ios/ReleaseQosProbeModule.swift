import ExpoModulesCore
import Foundation

/// The parts of the reproducer that must run natively:
/// - `dropPromises` makes expo-modules-jsi release JS values from the JavaScript thread, which sends
///   one `scheduleTask` per batch through its `expo.modules.jsi.release` queue;
/// - `startPressure` keeps every CPU busy with threads at `.userInitiated`, above `.utility` and
///   below the main and JavaScript threads (`.userInteractive`), like any app doing background work
///   on a phone that is busy or thermally throttled;
/// - `startMainProbe` schedules an empty task on the JavaScript thread from the main thread every
///   millisecond and times each `scheduleTask` call. That call takes React Native's
///   `RuntimeScheduler_Modern::schedulingMutex_`, so its duration is how long the main thread waited
///   for that mutex.
public final class ReleaseQosProbeModule: Module {
  private var pressureThreads: [Thread] = []
  private let pressureRunning = NSLock()
  private var pressureOn = false
  private var promisesDropped = 0

  private var timer: DispatchSourceTimer?
  private var waits: [UInt64] = []
  private var probeStart: UInt64 = 0
  private let stall = StallCapture()

  public func definition() -> ModuleDefinition {
    Name("ReleaseQosProbe")

    Function("dropPromises") { (count: Int) in
      let runtime = try self.appContext!.runtime
      try JavaScriptActor.assumeIsolated {
        for _ in 0..<count {
          // Dropped at once: its `deinit` runs here, on the JavaScript thread, and calls
          // `scheduleRelease`.
          _ = try JavaScriptPromise(runtime)
        }
      }
      self.promisesDropped += count
    }

    Function("startPressure") { (count: Int, busyMicroseconds: Int, sleepMicroseconds: Int) in
      self.setPressure(true)
      for i in 0..<count {
        let thread = Thread { [weak self] in
          while self?.isPressureOn() == true {
            // Busy, then a short sleep: each wake-up preempts the lowest-priority thread that is
            // running, when every CPU is taken.
            let end = DispatchTime.now().uptimeNanoseconds + UInt64(busyMicroseconds) * 1_000
            var x: UInt64 = 0
            while DispatchTime.now().uptimeNanoseconds < end { x &+= 1 }
            usleep(useconds_t(sleepMicroseconds))
          }
        }
        thread.qualityOfService = .userInitiated
        thread.name = "pressure-\(i)"
        thread.start()
        self.pressureThreads.append(thread)
      }
    }

    /// `simctl launch <device> <bundle id> --threads 48 --busy-us 100 --sleep-us 50` overrides the
    /// defaults in App.tsx.
    Function("launchArguments") { () -> [String] in
      return ProcessInfo.processInfo.arguments
    }

    Function("stopPressure") {
      self.setPressure(false)
      self.pressureThreads.removeAll()
    }

    Function("startMainProbe") {
      let runtime = try self.appContext!.runtime
      DispatchQueue.main.async {
        self.waits.removeAll(keepingCapacity: true)
        self.waits.reserveCapacity(40_000)
        self.promisesDropped = 0
        self.probeStart = DispatchTime.now().uptimeNanoseconds
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(1), leeway: .microseconds(100))
        let stall = self.stall
        stall.start()
        timer.setEventHandler { [weak self] in
          stall.enter()
          let t0 = DispatchTime.now().uptimeNanoseconds
          runtime.schedule(priority: .normal) {}
          let t1 = DispatchTime.now().uptimeNanoseconds
          stall.exit()
          self?.waits.append(t1 - t0)
        }
        self.timer = timer
        timer.resume()
      }
    }

    Function("stopMainProbe") { () -> [String: Any] in
      // Runs on the JavaScript thread; the samples belong to the main thread.
      return DispatchQueue.main.sync {
        self.timer?.cancel()
        self.timer = nil
        var report = self.report()
        report["stalls"] = self.stall.stop()
        return report
      }
    }

    Function("writeReport") { (json: String) -> String in
      let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("report.json")
      try json.write(to: url, atomically: true, encoding: .utf8)
      NSLog("QOS_REPRO_RESULT %@", json)
      return url.path
    }
  }

  private func setPressure(_ on: Bool) {
    pressureRunning.lock()
    pressureOn = on
    pressureRunning.unlock()
  }

  private func isPressureOn() -> Bool {
    pressureRunning.lock()
    defer { pressureRunning.unlock() }
    return pressureOn
  }

  private func report() -> [String: Any] {
    let sorted = waits.sorted()
    func pct(_ p: Double) -> Double {
      guard !sorted.isEmpty else { return 0 }
      let i = min(sorted.count - 1, Int(Double(sorted.count) * p))
      return Double(sorted[i]) / 1_000
    }
    func over(_ ms: Double) -> Int {
      return sorted.filter { Double($0) / 1_000_000 >= ms }.count
    }
    return [
      "releaseQueueQos": Self.releaseQueueQos,
      "durationMs": Double(DispatchTime.now().uptimeNanoseconds - probeStart) / 1_000_000,
      "pressureThreads": pressureThreads.count,
      "promisesDropped": promisesDropped,
      "samples": sorted.count,
      "p50Us": pct(0.5),
      "p99Us": pct(0.99),
      "p999Us": pct(0.999),
      "maxMs": Double(sorted.last ?? 0) / 1_000_000,
      "over1ms": over(1),
      "over5ms": over(5),
      "over16ms": over(16),
      "over100ms": over(100),
      "totalWaitMs": Double(sorted.reduce(0, +)) / 1_000_000,
    ]
  }

  /// Written by `scripts/set-release-qos.sh` together with the expo-modules-jsi source, so the report
  /// says which build it came from.
  static let releaseQueueQos = installedReleaseQueueQos
}
