# ZG-040 SDL3 playback lookup scaling profile

## Decision

Keep the current `std.ArrayList(LoadedSource)` and `std.ArrayList(ActivePlayback)` containers in `src/audio/backends/sdl3/audio_sdl3.zig` (`profiled-no-change` for the measured workload).

Across typical voice counts (`16`, `64`, `128`) on Apple M2 (`ReleaseFast`, `SDL_AUDIODRIVER=dummy`):

- At `16` voices, linear lookup adds `0.14–0.85 ns/op` (`0.8%–4.9%`) to `setVolume`, `setSpeed`, and `isFinished`.
- At `64` and `128` voices, linear lookup grows to `51.5%–68.0%` of those lightweight metadata calls (`~18.5–33.3 ns/op`), yet a complete per-frame sweep of both `setVolume` and `isFinished` across every active voice totals only `4.6 µs` (`64` voices, `0.028%` of a `16.67 ms` 60 Hz frame) and `12.6 µs` (`128` voices, `0.076%` of a 60 Hz frame).
- Even at the synthetic `1,024`-voice stress ceiling, a full `isFinished` polling sweep takes `0.198 ms` (`1.2%` of a 60 Hz frame), while `setPaused` (`24.5 µs/op`) and `play_stop` churn (`59.8 µs/op`) are `94%–98%` dominated by SDL3's own internal stream binding/teardown cost (`SDL_BindAudioStream`, `SDL_UnbindAudioStream`, `SDL_DestroyAudioStream`), which itself scales linearly inside SDL3 across bound streams.
- Steady-state sweeps and warm `.once` `play_stop` churn perform `0` heap allocations. Replacing the simple arrays with hash maps would add insertion capacity/OOM rollback complexity without material frame-time benefit on realistic workloads. Should a future workload maintain thousands of active SDL3 streams with frequent random-order `stop` or multi-pass updates per frame, `AutoHashMapUnmanaged(u64, ...)` remains straightforward to adopt.

## Method

- **Measured revision:** `fix/0.4-post-merge-validation` at `4bd61d2` (working linear-array `SdlAudioState` after fixing the PR #27 `dst_spec = null` bug in `play()`, which caused unmodified `a6a9bbf` to fail every `play()` call with `error.SdlAudioStreamFailed`).
- **Machine & toolchain:** macOS `27.0.1` (Build `26A434`, Darwin `27.0.0`, `arm64`), Apple M2 (`8` cores, `8 GiB` RAM), Zig `0.17.1`, `-Ofast` (`ReleaseFast`), SDL3 `release-3.4.20`, `SDL_AUDIODRIVER=dummy`.
- **Build & measurement harness:** Standalone executable (`/Users/.../scratch/zg040_bench`) linking `libSDL3.0.dylib` against `src/engine.zig`, `src/audio/audio.zig`, `src/audio/backends/sdl3/audio_sdl3.zig`, translated `sdl3_c`, and `benchmarks/workload.zig` (`CountingAllocator`, `std.Io.Clock.now(.awake)`).
- **Execution protocol:** `5` independent process executions; each process tests `16`, `64`, `128`, `256`, `512`, and `1,024` active voices with `64` loaded `pcm_f32` sources (1 s silent stereo f32 @ 48 kHz), running `1` untimed warm-up plus `5` timed samples per operation (`25` timed samples total per cell). Checksums are validated outside timed regions.
- **Cost separation:** Each voice count runs three isolated phases so container lookup cost is never conflated with SDL3 native stream calls:
  1. `e2e`: `AudioBackendVTable` calls through `SdlAudioState` (`setVolume`, `setSpeed`, `isFinished` using a deterministic stride-5 index permutation so lookups visit `~N/2` elements on average; `setPaused` toggle pause+unpause; `play_stop` FIFO stop+play churn on `.once` voices).
  2. `direct_sdl3`: direct SDL3 C API calls (`SDL_SetAudioStreamGain`, `SDL_SetAudioStreamFrequencyRatio`, `SDL_GetAudioStreamQueued`, `SDL_UnbindAudioStream`/`SDL_BindAudioStream`, and `SDL_DestroyAudioStream`+`SDL_CreateAudioStream`+`SDL_PutAudioStreamData`+`SDL_FlushAudioStream`+`SDL_BindAudioStream`) over a plain `*c.SDL_AudioStream` array without backend ID lookup.
  3. `lookup_only`: isolated `findPlaybackMut`-equivalent linear scan over `N` `ActivePlayback`-sized structs without any SDL3 C calls.

## Measured distributions (5 processes x 5 samples = 25 samples/cell)

Values are `median_of_process_medians (min–max process median) [P95/P99 across 25 samples]` in nanoseconds per operation. Steady-state sweeps and warm `.once` `play_stop` churn recorded `0` allocations, `0` bytes allocated, and `0` peak temporary bytes in `CountingAllocator`.

| Voices | Op | `e2e` med (min–max) [P95/P99] ns/op | `direct_sdl3` med (min–max) [P95/P99] ns/op | Lookup share (`e2e - direct`) | Isolated `linear_scan` ns/op |
|---:|---|---:|---:|---:|---:|
| 16 | `setVolume` | 16.28 (15.60–29.35) [29.88/30.35] | 16.08 (16.04–18.63) [18.65/19.04] | +0.20 ns (+1.2%) | 5.06 (4.75–5.50) |
| 16 | `setSpeed` | 17.32 (16.42–30.93) [30.97/31.02] | 16.47 (16.43–19.12) [19.51/21.49] | +0.85 ns (+4.9%) | — |
| 16 | `isFinished` | 18.58 (17.97–29.26) [29.64/30.30] | 18.44 (18.34–21.32) [21.33/21.33] | +0.14 ns (+0.8%) | — |
| 16 | `setPaused` | 378.15 (369.26–553.30) [560.40/599.17] | 437.22 (431.71–489.94) [492.81/495.39] | -59.07 ns (-15.6%) | — |
| 16 | `play_stop` | 7553.06 (7392.13–7965.45) [8397.42/9015.22] | 6909.10 (6762.74–7362.10) [7659.42/7692.63] | +643.96 ns (+8.5%) | — |
| 64 | `setVolume` | 35.31 (33.37–38.73) [38.73/38.90] | 15.69 (14.79–16.78) [16.79/16.81] | +19.62 ns (+55.6%) | 15.60 (14.70–16.75) |
| 64 | `setSpeed` | 34.55 (34.29–39.87) [39.87/39.87] | 16.08 (15.16–17.21) [17.22/17.64] | +18.47 ns (+53.5%) | — |
| 64 | `isFinished` | 37.14 (35.17–39.63) [39.64/40.03] | 18.03 (16.99–19.70) [20.26/21.64] | +19.11 ns (+51.5%) | — |
| 64 | `setPaused` | 1446.80 (1413.28–1499.50) [1873.18/2118.74] | 1529.14 (1466.38–1581.59) [2482.32/3034.69] | -82.34 ns (-5.7%) | — |
| 64 | `play_stop` | 11901.86 (11405.40–12330.28) [12603.96/12728.88] | 8732.54 (8525.06–8792.36) [9160.93/9284.87] | +3169.32 ns (+26.6%) | — |
| 128 | `setVolume` | 48.97 (46.24–52.76) [52.78/52.86] | 15.66 (14.75–16.73) [17.70/18.92] | +33.31 ns (+68.0%) | 32.15 (32.06–36.36) |
| 128 | `setSpeed` | 47.28 (44.80–50.20) [50.42/51.05] | 15.20 (15.11–17.15) [17.15/17.15] | +32.08 ns (+67.9%) | — |
| 128 | `isFinished` | 49.63 (46.81–52.48) [52.52/53.78] | 17.14 (16.94–19.23) [19.26/19.93] | +32.49 ns (+65.5%) | — |
| 128 | `setPaused` | 2684.79 (2676.94–2832.33) [3217.47/3775.21] | 2827.02 (2726.02–3116.16) [3620.90/3899.18] | -142.23 ns (-5.3%) | — |
| 128 | `play_stop` | 14718.26 (14225.02–15141.97) [15365.15/15555.18] | 11479.90 (11203.98–11662.84) [11896.48/11901.94] | +3238.36 ns (+22.0%) | — |
| 256 | `setVolume` | 75.01 (74.57–80.01) [80.54/82.46] | 15.73 (12.61–16.82) [16.82/17.21] | +59.28 ns (+79.0%) | 59.70 (55.97–64.01) |
| 256 | `setSpeed` | 73.30 (72.37–76.68) [78.92/80.89] | 15.18 (12.97–17.23) [17.23/20.32] | +58.12 ns (+79.3%) | — |
| 256 | `isFinished` | 74.55 (73.59–79.51) [79.54/79.57] | 16.92 (14.45–19.21) [19.22/19.28] | +57.63 ns (+77.3%) | — |
| 256 | `setPaused` | 5372.97 (5302.09–5739.43) [6201.02/10229.67] | 5520.81 (5459.88–7561.81) [8034.23/8045.61] | -147.84 ns (-2.8%) | — |
| 256 | `play_stop` | 20626.51 (19881.23–27981.53) [28202.51/47709.31] | 17486.53 (17272.79–17631.19) [17969.28/18830.08] | +3139.98 ns (+15.2%) | — |
| 512 | `setVolume` | 118.89 (114.90–123.54) [124.05/125.28] | 15.72 (14.86–16.29) [22.52/35.94] | +103.17 ns (+86.8%) | 114.29 (108.37–116.93) |
| 512 | `setSpeed` | 119.14 (111.23–127.57) [135.50/140.31] | 15.18 (15.15–16.27) [29.92/32.15] | +103.96 ns (+87.3%) | — |
| 512 | `isFinished` | 116.21 (110.04–120.84) [122.98/123.56] | 17.60 (16.51–19.88) [20.50/23.58] | +98.61 ns (+84.9%) | — |
| 512 | `setPaused` | 12059.72 (11383.74–12376.17) [14473.09/14495.61] | 11620.92 (11200.29–12451.10) [16136.66/16506.92] | +438.80 ns (+3.6%) | — |
| 512 | `play_stop` | 32737.55 (31942.18–34394.53) [34822.23/35656.94] | 29410.64 (28845.21–31018.39) [32835.29/33172.12] | +3326.91 ns (+10.2%) | — |
| 1024 | `setVolume` | 189.16 (185.26–202.73) [212.99/214.80] | 14.24 (13.70–14.32) [14.66/14.75] | +174.92 ns (+92.5%) | 219.69 (206.06–234.71) |
| 1024 | `setSpeed` | 193.98 (190.91–200.02) [210.23/213.64] | 14.50 (13.60–14.62) [14.62/14.62] | +179.48 ns (+92.5%) | — |
| 1024 | `isFinished` | 193.33 (186.42–201.58) [205.56/218.03] | 16.93 (16.82–20.15) [26.18/27.46] | +176.40 ns (+91.2%) | — |
| 1024 | `setPaused` | 24478.15 (24065.68–25112.63) [25335.02/26964.35] | 23864.84 (23778.29–25227.07) [26013.03/27442.38] | +613.31 ns (+2.5%) | — |
| 1024 | `play_stop` | 59813.46 (58696.45–61540.06) [61857.06/62532.08] | 56342.39 (55653.63–56425.46) [58263.02/58402.30] | +3471.07 ns (+5.8%) | — |

Note on `play_stop`: the constant `~3.2–3.5 µs` delta above `direct_sdl3` for `64–1,024` voices reflects `AudioBackendVTable` indirect dispatch, `SDL_GetAudioDeviceFormat`, and scanning the `64`-entry `sources` list (at `16` voices only `16` distinct sources were indexed, yielding `+0.64 µs`). FIFO `stop` removes near the head of `playbacks`.

## Validation and limits

- Smoke tests covering `SdlAudioState` lifecycle, `loopRefill` polling stall, paused startup, and source unload pass under `SDL_AUDIODRIVER=dummy` (`std.testing.allocator`, 0 leaks).
- Benchmarks used `SDL_AUDIODRIVER=dummy` on one Apple M2 macOS host; physical CoreAudio/WASAPI/PipeWire device thread contention and audible loop continuity were not exercised.
