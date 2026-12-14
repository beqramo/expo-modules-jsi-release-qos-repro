import { requireNativeModule } from 'expo';

export type ProbeReport = {
  releaseQueueQos: string;
  durationMs: number;
  pressureThreads: number;
  promisesDropped: number;
  samples: number;
  p50Us: number;
  p99Us: number;
  p999Us: number;
  maxMs: number;
  over1ms: number;
  over5ms: number;
  over16ms: number;
  over100ms: number;
  totalWaitMs: number;
  /** Stacks of the main thread, the JavaScript thread and the release queue during the first long waits. */
  stalls: unknown[];
};

type ReleaseQosProbeModule = {
  /** Creates and drops `count` JS promises on the JavaScript thread. Each drop goes through `scheduleRelease`. */
  dropPromises(count: number): void;
  startPressure(threads: number, busyMicroseconds: number, sleepMicroseconds: number): void;
  launchArguments(): string[];
  stopPressure(): void;
  startMainProbe(): void;
  stopMainProbe(): ProbeReport;
  writeReport(json: string): string;
};

export default requireNativeModule<ReleaseQosProbeModule>('ReleaseQosProbe');
