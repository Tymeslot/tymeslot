import { defineConfig } from 'vitest/config'

export default defineConfig({
  test: {
    environment: 'jsdom',
    globals: true,
    setupFiles: ['./vitest.setup.js'],
    // Isolation builds a fresh jsdom for every test file, which costs most of
    // the suite's CPU time. Files instead share one jsdom per worker, and
    // vitest.setup.js puts that environment back after each file, so a file
    // still starts from the same state whichever files ran before it.
    isolate: false,
    // The precommit gate runs this suite under `nice`, below the Elixir
    // partitions, so on a loaded machine a test that takes milliseconds alone
    // can be held off the CPU for seconds. The defaults (5 s per test, 10 s
    // per hook) would turn that wait into a failure; these leave room for it
    // while still stopping a test that genuinely hangs.
    testTimeout: 30_000,
    hookTimeout: 30_000,
    // A worker that takes over 60 seconds to start fails the run, and vitest
    // offers no setting for that limit. By default it starts nearly one worker
    // per core; under the gate that many compete to boot at once and some miss
    // it, so keep the number small.
    maxWorkers: 4,
  },
})
