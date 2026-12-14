# expo-modules-jsi release queue: priority inversion on React Native's scheduler mutex

A blank Expo SDK 58 app that shows the main thread waiting on a `.utility` thread. The thread is expo-modules-jsi's `expo.modules.jsi.release` queue, and it holds React Native's `RuntimeScheduler_Modern::schedulingMutex_`.

- expo-modules-jsi `JavaScriptRuntimeScheduler.swift` creates `releaseQueue` with `qos: .utility`.
- Its block calls `scheduleTask`, which takes React Native's `schedulingMutex_`. The main thread and the JavaScript thread take the same mutex whenever they schedule work.
- `schedulingMutex_` is a `std::shared_mutex`. In libc++ it is a `std::mutex`, two condition variables and a state flag. While a thread holds it, the kernel doesn't know which thread that is, so it can't raise that thread's priority for the threads that wait (react/react-native#60768).
- So when other work preempts the `.utility` thread inside the critical section, the main thread waits until a CPU is free for a `.utility` thread. In production this was an 18 s fatal hang on an iPhone that was thermally throttled (expo/expo#55320).

The proposed fix creates the queue at `.userInteractive`, the QoS of the threads that wait for the mutex. This app measures both.

## What the app does

`App.tsx` runs two 15 s phases: one with no extra load, then one under CPU load. In each phase:

1. **JavaScript thread:** a loop creates and drops a `JavaScriptPromise` from Swift (`ReleaseQosProbe.dropPromises`). Each `deinit` calls `scheduleRelease`, which batches the release and schedules it from `expo.modules.jsi.release`. This is the same path as a dropped promise or `@JS` closure in any app.
2. **Main thread:** every 1 ms, a timer calls `runtime.schedule {}` and times the call. The call ends in `RuntimeScheduler_Modern::scheduleTask`, so its duration is how long the main thread waited for `schedulingMutex_`.
3. **Load (second phase only):** 32 threads at `.userInitiated` spin for 50 µs and then sleep for 20 µs. This is above `.utility` and below the main and JavaScript threads, so it stands in for any background work on a busy or throttled phone. Each wake-up preempts the lowest-priority running thread.
4. **Watchdog:** when one main-thread call has waited 8 ms, a `.userInteractive` thread suspends the app's threads for a moment. It records the stack, QoS, run state and dispatch queue of the main thread, the JavaScript thread and any thread inside the scheduler. It does this at most 3 times per phase.

The report is shown on screen and written to the app's `Documents/report.json`. The control (`--drop 0`) runs the same loop without dropping values, so the release queue stays idle.

## Steps

```sh
npm install
./scripts/set-release-qos.sh utility          # as published
npx expo prebuild -p ios
npx expo run:ios --configuration Release       # wait about 35 s for "done"
./scripts/set-release-qos.sh userInteractive  # the proposed fix
npx expo run:ios --configuration Release
```

`set-release-qos.sh` edits the one line in `node_modules/expo-modules-jsi`, and the build compiles expo-modules-jsi from that source. The report's `releaseQueueQos` says which build it came from. Launch arguments change the load. For example, the control:

```sh
xcrun simctl launch booted dev.repro.expomodulesjsireleaseqos --drop 0
```

The other launch arguments are `--threads`, `--busy-us`, `--sleep-us` and `--phase-ms`.

To read the stacks of a report with the build's dSYM, run `./scripts/symbolicate.sh report.json path/to/App.app.dSYM`.

## Results

Environment: expo 58.1.3, expo-modules-jsi 58.0.24, expo-modules-core 58.2.2, react-native 0.88.2 (New Architecture, Hermes, prebuilt React Native core). Release build, iPhone 17 Pro simulator on iOS 27.2, Xcode 27.2, Apple silicon Mac with 16 cores.

Phase under load. Each row has 15,000 main-thread `scheduleTask` calls, timed one by one. The reports are in [`results/`](results).

| Build | Run | Promises dropped | Max wait | Waits ≥ 1 ms | Waits ≥ 16 ms | Waits ≥ 100 ms | p99 | Sum of all waits | Stalls captured (≥ 8 ms) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `.utility` | 1 | 1,812,066 | 124.92 ms | 3 | 1 | 1 | 6.4 µs | 173 ms | 3 |
| `.utility` | 2 | 1,793,904 | 125.14 ms | 5 | 3 | 2 | 6.4 µs | 311 ms | 3 |
| `.utility` | 3 | 1,602,929 | 95.47 ms | 2 | 1 | 0 | 6.7 µs | 137 ms | 2 |
| `.utility` | control | 0 | 0.02 ms | 0 | 0 | 0 | 6.3 µs | 32 ms | 0 |
| `.userInteractive` | 1 | 1,177,951 | 0.02 ms | 0 | 0 | 0 | 5.8 µs | 30 ms | 0 |
| `.userInteractive` | 2 | 1,195,784 | 0.02 ms | 0 | 0 | 0 | 6.3 µs | 32 ms | 0 |
| `.userInteractive` | 3 | 1,022,100 | 0.02 ms | 0 | 0 | 0 | 6.2 µs | 30 ms | 0 |
| `.userInteractive` | control | 0 | 0.02 ms | 0 | 0 | 0 | 7.4 µs | 32 ms | 0 |

In the phase without load, both builds stay below 1 ms on every call.

With `.utility`, a few calls under load wait 95–125 ms. A 120 Hz frame is 8.3 ms. With `.userInteractive`, the longest call is 0.02 ms, the same as the control in which the release queue does nothing.

The JavaScript loop drops fewer promises with `.userInteractive` (1.0–1.2 M against 1.6–1.8 M in 15 s). I think that is because the release batches now run on the JavaScript thread as they arrive, instead of waiting for the release queue to get a CPU. I did not measure it.

### Who the main thread waits on

Every stall captured with `.utility` has the same shape. From [`results/utility-2.stacks.txt`](results/utility-2.stacks.txt), stall 1, where the main thread had waited 8.7 ms:

```
-- main thread  qos=userInteractive  state=waiting  queue=com.apple.main-thread
     libsystem_kernel.dylib __psynch_cvwait
     libsystem_pthread.dylib _pthread_cond_wait
     libc++.1.dylib std::__1::condition_variable::wait(std::__1::unique_lock<std::__1::mutex>&)
     libc++.1.dylib std::__1::__shared_mutex_base::lock()
     React facebook::react::RuntimeScheduler_Modern::scheduleTask(std::__1::shared_ptr<facebook::react::Task>)
     React facebook::react::RuntimeScheduler_Modern::scheduleTask(facebook::react::SchedulerPriority, …)
     ExpoModulesCore expo::dispatchOnReactScheduler(void*, int, void () block_pointer)
     ExpoModulesJSI expo::RuntimeScheduler::scheduleTask(expo::RuntimeScheduler::Priority, void () block_pointer)
     ExpoModulesJSI JavaScriptRuntime.schedule(priority:_:)
     ReleaseQosProbeModule.definition() closure (the main-thread timer)
-- release queue thread  qos=utility  state=waiting  queue=expo.modules.jsi.release
     libsystem_kernel.dylib __psynch_mutexwait
     libsystem_pthread.dylib _pthread_mutex_firstfit_lock_wait
     libc++.1.dylib std::__1::mutex::lock()
     libc++.1.dylib std::__1::__shared_mutex_base::unlock()
     React facebook::react::RuntimeScheduler_Modern::scheduleTask(std::__1::shared_ptr<facebook::react::Task>)
     React facebook::react::RuntimeScheduler_Modern::scheduleTask(facebook::react::SchedulerPriority, …)
     ExpoModulesCore expo::dispatchOnReactScheduler(void*, int, void () block_pointer)
     ExpoModulesJSI expo::RuntimeScheduler::scheduleTask(expo::RuntimeScheduler::Priority, void () block_pointer)
     ExpoModulesJSI closure in JavaScriptRuntime.Scheduler.scheduleRelease(_:)
     libdispatch.dylib _dispatch_call_block_and_release
-- JavaScript thread  qos=userInteractive  state=waiting  name=com.facebook.react.runtime.JavaScript
     libc++.1.dylib std::__1::__shared_mutex_base::lock()
     React facebook::react::RuntimeScheduler_Modern::selectTask()
     React facebook::react::RuntimeScheduler_Modern::runEventLoop(facebook::jsi::Runtime&)
```

The `.utility` release queue owns `schedulingMutex_`. It is inside `scheduleTask`, on its way out through `__shared_mutex_base::unlock()`, which waits for the `std::mutex` that libc++ builds the shared mutex on. `unlock()` clears the shared mutex's state only after it gets that `std::mutex`, so until the release queue runs again, the `.userInteractive` main and JavaScript threads wait in `__shared_mutex_base::lock()`. All 8 captures in `results/` show the release queue at `.utility` in that frame (7 waiting, 1 runnable). An earlier build of the probe, which read the QoS after the threads resumed, also caught it runnable in `std::priority_queue::push` inside the critical section ([`results/utility-earlier-probe.stacks.txt`](results/utility-earlier-probe.stacks.txt), stall 1). That is the frame in the production report. With `.userInteractive` the watchdog never fired.

## Limits

- This is a simulator, and the load comes from threads in the same app. A phone that is thermally throttled slows `.utility` work in other ways, but the result is the same: a `.utility` thread holds the mutex and doesn't run.
- The sample is 3 runs of 15 s per build, and a long wait happens a few times per run. The difference between the builds is large and repeats, but the counts themselves are noisy.
- The watchdog suspends threads to read their stacks, so a stall in which it fires lasts a little longer than it would without it.
