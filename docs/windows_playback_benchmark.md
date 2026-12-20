# Windows video playback benchmark

The [measurements](windows_playback_results.csv) cover one NVIDIA GeForce RTX 3050 6GB Laptop GPU. Each run used a new Windows Release process with the app's playback service, native video plugin and Flutter video widget. The isolated runner leaves the user's library, queue and settings alone. It excludes the rest of the UI.

## Reproduction

Use PowerShell 7.4 or newer with Flutter, FFmpeg, the Windows build tools and access to GPU performance counters. Close the running player and run `./tool/benchmark_video.ps1 -Label local` from the project root. The script creates the clips if missing, builds the app, then uses a separate copy of the runner under `build/video-bench`. The label identifies the counter and frame logs in that folder.

Both clips use FFmpeg's moving test pattern with silent AAC audio, 8-bit H.264, 30 fps and 35 seconds of playback. Each clip contains 1,050 frames. The balanced preset is unchanged. The renderer publishes 1920×1080 or 3840×2160 textures. The Windows compositor can scale those textures to the window. This test does not establish physical display resolution, pixel equivalence or performance for HDR, HEVC or 60 fps.

## Interpreting the results

- CPU is process CPU time divided by elapsed time, with 100% corresponding to one logical processor. GPU values are Windows per-process engine running times divided by elapsed time, grouped by engine type. Engines can run concurrently. These measurements do not establish power consumption.
- Counters span approximately seconds 5–30 of each process. Startup drops are sampled two seconds after opening the clip. The final counters include startup. Memory is the highest sampled resident set, so short peaks can be missed.
- The renderer counts completed renders, including redraws. Flutter can combine texture notifications. Neither counter guarantees each unique frame reached the monitor. Decoder and output drops are libmpv counters. The [libmpv rendering code](https://github.com/mpv-player/mpv/blob/master/video/out/vo_libmpv.c) also counts a pending frame left unconsumed after its presentation timeout.
- Compare `before` with `verified` and `repeat`. The `control` runs pair the final Dart service with the original renderer. Each row is an individual observation. Clock speeds and background activity can vary.
- Intermediate runs examined paused startup (`preroll`), alternating targets with temporary frame-drop protection (`swap`), event-driven sizing with normal drop policy (`asyncsize`), bypassing placeholder rendering (`direct`), and a different hardware decoder (`nv`). The final build uses D3D11VA copy decoding and normal frame dropping.
