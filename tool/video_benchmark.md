# Windows playback benchmark

Run from the repository root with PowerShell 7.4+, Flutter dependencies restored, FFmpeg on PATH and Mpvson closed.

```powershell
./tool/benchmark_video.ps1 -Label sample
flutter test --no-pub -r expanded test tool/playback_perf_test.dart tool/queue_performance_test.dart
```

Use a different label for each run. Results go to `build/video-bench/<label>-<size>.json` (usage) and `.jsonl` (timeline). The script uses a separate copy of the Release runner with the production playback service, default settings, muted audio and the Flutter video widget. It excludes the rest of the UI. It reuses or generates 90-second H.264 testsrc2 clips with silent AAC at 30 fps. Each resolution starts in a new process. The default 90 seconds can be set to 35–600 seconds. Keep the same input files for all comparisons. Use a fresh label when changing duration.

```powershell
./tool/benchmark_video.ps1 -Label repeat -ReuseBuild -Sizes 3840x2160
./tool/benchmark_video.ps1 -Label lean -ReuseBuild -Sizes 3840x2160 -ExtraFrames 2
./tool/benchmark_video.ps1 -Label dx -ReuseBuild -Sizes 3840x2160 -Decoder dxva2-copy
```

Add `-SampleNvidia` on systems with nvidia-smi to capture device-wide CSV samples every two seconds. The columns are timestamp, video clock in MHz, graphics clock in MHz, decoder utilization in percent and power in watts. These readings include other processes. Only reuse a build after running the first command with the current sources. Overrides apply to the benchmark process alone.

## 90-second playback

The extended run used an NVIDIA GeForce RTX 3050 6GB Laptop GPU and a separate Release runner with an independent instance name. The regular player remained open. Counters cover seconds 5–85, and resident memory averages samples at seconds 10 through 80. The source clips contain 2,700 frames each. Hardware clocks were not locked. Windows reports engine busy time, which varies with GPU frequency and other activity. Each engine has its own counter.

| Video | Run | CPU % of one logical core | 3D % | Decode % | RSS MiB | Drops | Renders |
|---|---|---:|---:|---:|---:|---:|---:|
| 1080p | D3D11VA default | 10.68 | 19.89 | 7.41 | 264.8 | 0 | 2700 |
| 1080p | Intel-only experiment | 18.41 | 24.52 | 5.78 | 365.1 | 0 | 2700 |
| 4K | Original 6212905 | 18.73 | 42.56 | 14.86 | 464.0 | 4 | 2700 |
| 4K | Original with clock sampling | 18.52 | 46.42 | 19.14 | 462.3 | 8 | 2696 |
| 4K | D3D11VA default | 17.13 | 42.43 | 17.26 | 466.1 | 0 | 2700 |
| 4K | D3D11VA repeat | 17.08 | 46.06 | 18.37 | 461.5 | 0 | 2700 |
| 4K | D3D11VA with clock sampling | 17.16 | 42.28 | 15.40 | 462.7 | 0 | 2700 |
| 4K | Intel-only experiment | 35.65 | 56.11 | 12.49 | 824.8 | 0 | 2700 |
| 4K | DXVA2 experiment | 18.91 | 19.05 | 17.36 | 805.2 | 0 | 2700 |
| 4K | D3D11VA two spare frames | 18.74 | 44.85 | 17.39 | 462.7 | 0 | 2700 |

Across two original and three optimized 4K trials with NVIDIA rendering, mean CPU went from 18.63% to 17.12% of one logical core (about 8% lower). Mean 3D engine time went from 44.49% to 43.59%. The variation between runs exceeded the 3D difference. Decoder time averaged 17.00% and 17.01%, respectively. These results do not establish a sustained change in decoder load or RSS.

Windows per-process adapter IDs showed Intel UHD decoding and NVIDIA rendering in the sampled optimized run. The 3D column sums busy time across both adapters. NVIDIA clock readings cannot explain Intel decoder utilization. Letting Windows select the GPU in the test runner placed both stages on Intel. It reduced decoder time at a high CPU and memory cost. The production runner now reads the saved Windows GPU preference before creating Flutter. It honors a power-saving request and retains the high-performance fallback when no choice is saved. The Intel experiment used the system-selected adapter and did not modify any registry setting.

All decoder modes in this table used copy-back. DXVA2 incurred about 340 MiB more process memory and higher CPU use. Reducing the spare frame pool from four to two saved little memory. The player keeps D3D11VA with four spare frames. The benchmark script supports both experiments without changing user preferences.

All optimized trials reported zero output and decoder drops and no import or render failures. The original code reported four and eight drops in the two trials. The native render count includes redraws and does not establish how many distinct frames reached the monitor.

The benchmark excludes controller and menu work. Separate widget tests feed 150 position reports over ten seconds, observing 50 display updates in the foreground and 10 in the background. They also verify that the closed menu does not read shortcuts when the player notifies its listeners.


## Earlier 35-second comparison

One control run from 6212905 between two optimized runs on an NVIDIA GeForce RTX 3050 6GB Laptop GPU. The control used the same benchmark entry point with the original Dart code and Windows plugin. All runs used d3d11va-copy at source resolution.

| Resolution | Run | CPU % | GPU 3D % | GPU decode % | RSS MiB | Drops by 2 s | Final drops | Renders |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 1920×1080 | mainControl | 11.75 | 18.04 | 8.20 | 256.1 | 7 | 7 | 1047 |
| 1920×1080 | mainStable | 10.64 | 17.76 | 7.67 | 255.6 | 0 | 0 | 1050 |
| 1920×1080 | mainRepeat | 12.45 | 18.77 | 9.14 | 255.7 | 0 | 0 | 1050 |
| 3840×2160 | mainControl | 18.08 | 46.93 | 17.66 | 447.3 | 8 | 8 | 1046 |
| 3840×2160 | mainStable | 18.02 | 47.89 | 19.22 | 445.1 | 0 | 0 | 1050 |
| 3840×2160 | mainRepeat | 18.46 | 44.23 | 19.76 | 464.5 | 0 | 0 | 1050 |

CPU is process time as a percentage of one logical processor. GPU values are per-process Windows engine busy times, reported separately. The counter window runs from approximately 5 to 30 seconds after launch. RSS averages process resident memory at 10, 20 and 30 seconds. Drops use libmpv's frame-drop-count. Decoder drops, render failures and import failures were zero throughout. Renders count native render calls that succeeded, including redraws. These counters cannot verify each monitor presentation or pixel fidelity.

The startup improvement repeated. Steady resource use varied, with higher 4K decoder utilization in both optimized runs. These samples do not establish a sustained resource reduction or a 10× speedup.


## Full-application 90-second 4K playback (`tool/benchmark_full_app.ps1`)

Run with Windows PowerShell 5.1+ against the full built Release app (`build/windows/x64/runner/Release/mpvson.exe`) in an isolated instance (`MPVSON_ISOLATED_INSTANCE=1`) with real UI, library, `PlayerController`, and `MPVSON_BENCH_LOG` telemetry:

```powershell
powershell -ExecutionPolicy Bypass -File .\tool\benchmark_full_app.ps1 -Label final_90s_clean -SampleNvidia
```

Measured on 1920×1080 @ 144 Hz (Intel UHD Graphics + NVIDIA GeForce RTX 3050 6GB Laptop GPU) playing a 90-second 3840×2160 H.264 30 fps 50.9 Mbps clip (`build/bench-realworld-90s-4k-h264-30fps.mp4`, 547.9 MiB, 2,700 frames) at 1532×862 viewport across an ~80 s steady-state window:

| Metric | Cross-adapter `d3d11va-copy` (Intel dec + NV ren) | Final `nvdec-copy` + single DXGI handle + lazy seek preview | Delta |
|---|---:|---:|---:|
| CPU % (1 logical core) | 23.04% | **18.83%** | **-18.3%** |
| Total GPU 3D % | 58.73% (Intel 28.95% + NV 29.78%) | **35.70%** (Intel 8.96% + NV 26.74%) | **-39.2%** |
| GPU VideoDecode % | 19.95% (Intel) | **33.60%** (NVIDIA, 0% Intel) | Same-adapter NV |
| GPU Shared Memory (mean) | 474.6 MiB (Intel 418.5 + NV 61.9) | **223.4 MiB** (Intel 14.6 + NV 214.5) | **-52.9%** (-96.5% Intel) |
| WDDM Dedicated VRAM (mean/peak) | 26,511 MiB (ping-pong leak) / 861 MiB (Optimus) | **998.9 / 1045.1 MiB** (flat, 0 leak) | Leak fixed |
| RAM Working Set (mean/peak) | 520.9 / 544.8 MiB | 627.8 / 646.0 MiB | Steady across 90s |
| Dropped frames (output / decoder) | 0 / 0 | **0 / 0** (2704 renders, 30.000 fps, 0 failures) | Zero drops |
