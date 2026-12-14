import { StatusBar } from 'expo-status-bar';
import { useEffect, useState } from 'react';
import { ScrollView, StyleSheet, Text } from 'react-native';

import Probe, { type ProbeReport } from './modules/release-qos-probe';

// How long each phase runs, and the `.userInitiated` threads that keep the CPUs busy in the second:
// how many, and how long each one spins and then sleeps. Launch arguments override them, e.g.
// `xcrun simctl launch booted dev.repro.expomodulesjsireleaseqos --threads 48 --busy-us 100`.
function launchArgument(name: string, fallback: number): number {
  const args = Probe.launchArguments();
  const i = args.indexOf(`--${name}`);
  return i >= 0 && i + 1 < args.length ? Number(args[i + 1]) : fallback;
}
const PHASE_MS = launchArgument('phase-ms', 15_000);
const PRESSURE_THREADS = launchArgument('threads', 32);
const BUSY_US = launchArgument('busy-us', 50);
const SLEEP_US = launchArgument('sleep-us', 20);
// `--drop 0` is the control: the same loop without dropping values, so the release queue stays idle.
const DROP = launchArgument('drop', 1) !== 0;

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

/**
 * Drops JS promises from the JavaScript thread for `ms`, in 2 ms chunks, yielding between chunks so
 * the JavaScript thread also runs the tasks that the release queue and the main thread schedule.
 */
async function dropPromisesFor(ms: number) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    const chunkEnd = Date.now() + 2;
    while (Date.now() < chunkEnd) {
      Probe.dropPromises(DROP ? 1 : 0);
    }
    await sleep(0);
  }
}

async function runPhase(pressure: boolean): Promise<ProbeReport> {
  if (pressure) {
    Probe.startPressure(PRESSURE_THREADS, BUSY_US, SLEEP_US);
  }
  Probe.startMainProbe();
  await dropPromisesFor(PHASE_MS);
  const report = Probe.stopMainProbe();
  if (pressure) {
    Probe.stopPressure();
  }
  return report;
}

export default function App() {
  const [status, setStatus] = useState('starting…');
  const [results, setResults] = useState<Record<string, ProbeReport>>({});

  useEffect(() => {
    (async () => {
      await sleep(2000);
      setStatus('phase 1/2: no CPU pressure');
      const idle = await runPhase(false);
      setResults({ idle });
      await sleep(1000);
      setStatus(
        `phase 2/2: ${PRESSURE_THREADS} .userInitiated threads, busy ${BUSY_US} µs / sleep ${SLEEP_US} µs`
      );
      const pressure = await runPhase(true);
      const all = {
        idle,
        pressure,
        settings: { PHASE_MS, PRESSURE_THREADS, BUSY_US, SLEEP_US, DROP },
      };
      setResults({ idle, pressure });
      const path = Probe.writeReport(JSON.stringify(all));
      setStatus(`done, written to ${path}`);
    })().catch((error) => setStatus(`error: ${String(error)}`));
  }, []);

  return (
    <ScrollView contentContainerStyle={styles.container}>
      <Text style={styles.title}>expo-modules-jsi release queue QoS</Text>
      <Text>{status}</Text>
      {Object.entries(results).map(([phase, r]) => (
        <Text key={phase} style={styles.mono} testID={`result-${phase}`}>
          {`${phase} (release queue .${r.releaseQueueQos})\n` +
            `main-thread scheduleTask calls: ${r.samples}\n` +
            `p50 ${r.p50Us.toFixed(1)} µs · p99 ${r.p99Us.toFixed(1)} µs · p99.9 ${r.p999Us.toFixed(1)} µs\n` +
            `max ${r.maxMs.toFixed(2)} ms · total wait ${r.totalWaitMs.toFixed(1)} ms\n` +
            `≥1 ms: ${r.over1ms} · ≥5 ms: ${r.over5ms} · ≥16 ms: ${r.over16ms} · ≥100 ms: ${r.over100ms}\n` +
            `promises dropped: ${r.promisesDropped}`}
        </Text>
      ))}
      <StatusBar style="auto" />
    </ScrollView>
  );
}

const styles = StyleSheet.create({
  container: { padding: 24, paddingTop: 80, gap: 16 },
  title: { fontSize: 18, fontWeight: '600' },
  mono: { fontFamily: 'Menlo', fontSize: 12 },
});
