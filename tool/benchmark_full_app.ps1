# Windows full-application 4K playback benchmark (PowerShell 5.1+ compatible).
# Benchmarks the FULL built Windows Release app (mpvson.exe + lib/main.dart)
# on a longer real-world 4K video, measuring CPU %, per-adapter GPU 3D/Decode/Copy %,
# per-adapter GPU Dedicated VRAM & Shared memory, RAM WorkingSet & PrivateBytes,
# and mpv dropped frames / FPS / native stats.
param(
    [ValidatePattern('^[a-zA-Z0-9_-]+$')][string]$Label = 'baseline',
    [string]$VideoPath = '',
    [ValidateRange(35, 600)][int]$Seconds = 90,
    [ValidateSet('h264', 'hevc')][string]$Codec = 'h264',
    [ValidateRange(24, 60)][int]$Fps = 30,
    [string]$Decoder = '',
    [switch]$SkipBuild,
    [switch]$SampleNvidia
)

$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')

$outDir = 'build/video-bench'
New-Item -ItemType Directory -Path $outDir -Force | Out-Null

# 1. Resolve or generate a longer realistic 4K test video.
if ([string]::IsNullOrWhiteSpace($VideoPath)) {
    $VideoPath = "build/bench-realworld-${Seconds}s-4k-${Codec}-${Fps}fps.mp4"
    if (!(Test-Path $VideoPath)) {
        Write-Host "Generating ${Seconds}s realistic 4K (${Codec} ${Fps}fps) clip at $VideoPath ..."
        New-Item -ItemType Directory -Path build -Force | Out-Null
        # Use detailed moving source + temporal film grain so the decoder/GPU
        # handles realistic 4K detail, motion vectors, CABAC, and B-frames.
        $filter = "testsrc2=size=3840x2160:rate=${Fps},noise=alls=8:allf=t+u"
        if ($Codec -eq 'hevc') {
            ffmpeg -nostdin -hide_banner -loglevel warning -y `
                -t $Seconds -f lavfi -i $filter `
                -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$Seconds" `
                -c:v hevc_nvenc -preset p4 -cq 24 -b:v 0 -pix_fmt p010le `
                -c:a aac -b:a 192k -movflags +faststart $VideoPath
        } else {
            ffmpeg -nostdin -hide_banner -loglevel warning -y `
                -t $Seconds -f lavfi -i $filter `
                -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$Seconds" `
                -c:v h264_nvenc -preset p4 -cq 22 -b:v 0 -pix_fmt yuv420p `
                -c:a aac -b:a 192k -movflags +faststart $VideoPath
        }
        if ($LASTEXITCODE -ne 0) { throw "Failed to generate 4K benchmark video" }
    }
}
$resolvedVideo = (Resolve-Path $VideoPath).Path
Write-Host "Video: $resolvedVideo"

# Probe video metadata
$probeJson = ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height,r_frame_rate,bit_rate,duration,pix_fmt -of json $resolvedVideo | ConvertFrom-Json
$vStream = $probeJson.streams[0]
Write-Host ("Stream: {0}x{1} {2} ({3}) @ {4} fps, duration={5}s" -f $vStream.width, $vStream.height, $vStream.codec_name, $vStream.pix_fmt, $vStream.r_frame_rate, $vStream.duration)

# 2. Build full Windows Release app unless -SkipBuild.
if (!$SkipBuild) {
    Write-Host "Building Windows Release app..."
    flutter build windows --release --no-pub
    if ($LASTEXITCODE -ne 0) { throw "flutter build windows --release failed" }
}

$exePath = (Resolve-Path 'build/windows/x64/runner/Release/mpvson.exe').Path
$base = Join-Path (Resolve-Path $outDir).Path "fullapp-$Label"
$statsLog = "$base.jsonl"
$resultJson = "$base.json"
if (Test-Path $statsLog) { Remove-Item $statsLog -Force }

function Read-GpuEngineTicks([int]$ProcessId) {
    $engines = Get-CimInstance Win32_PerfRawData_GPUPerformanceCounters_GPUEngine -Filter "Name LIKE 'pid_${ProcessId}_%'" -ErrorAction SilentlyContinue
    $byType = @{}
    $byAdapterType = @{}
    foreach ($e in $engines) {
        if ($e.Name -match '^pid_\d+_luid_0x[0-9a-fA-F]+_(0x[0-9a-fA-F]+)_.*engtype_(.+)$') {
            $luid = $Matches[1].ToLower()
            $etype = $Matches[2]
            $val = [long]$e.RunningTime
            if (!$byType.ContainsKey($etype)) { $byType[$etype] = 0L }
            $byType[$etype] += $val
            $akey = "${luid}:${etype}"
            if (!$byAdapterType.ContainsKey($akey)) { $byAdapterType[$akey] = 0L }
            $byAdapterType[$akey] += $val
        }
    }
    return @{ byType = $byType; byAdapterType = $byAdapterType }
}

function Read-GpuProcessMemory([int]$ProcessId) {
    $rows = Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUProcessMemory -Filter "Name LIKE 'pid_${ProcessId}_%'" -ErrorAction SilentlyContinue
    $res = @{}
    $totalDed = 0L
    $totalShr = 0L
    foreach ($r in $rows) {
        if ($r.Name -match '^pid_\d+_luid_0x[0-9a-fA-F]+_(0x[0-9a-fA-F]+)_') {
            $luid = $Matches[1].ToLower()
            $ded = [long]$r.DedicatedUsage
            $shr = [long]$r.SharedUsage
            $totalDed += $ded
            $totalShr += $shr
            $res[$luid] = @{ dedicatedBytes = $ded; sharedBytes = $shr }
        }
    }
    return @{ totalDedicatedBytes = $totalDed; totalSharedBytes = $totalShr; adapters = $res }
}

# 3. Launch full app with isolated instance & benchmark logging env vars.
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $exePath
$psi.Arguments = "`"$resolvedVideo`""
$psi.WorkingDirectory = (Get-Location).Path
$psi.UseShellExecute = $false
$psi.EnvironmentVariables['MPVSON_ISOLATED_INSTANCE'] = '1'
$psi.EnvironmentVariables['MPVSON_BENCH_LOG'] = $statsLog
$psi.EnvironmentVariables['MPVSON_BENCH_MUTE'] = '1'
$psi.EnvironmentVariables['MPVSON_BENCH_EXIT_ON_EOF'] = '1'
if (![string]::IsNullOrWhiteSpace($Decoder)) {
    $psi.EnvironmentVariables['MPVSON_BENCH_DECODER'] = $Decoder
}

$nvidiaProc = $null
if ($SampleNvidia) {
    $smi = (Get-Command nvidia-smi -CommandType Application).Source
    $nvidiaProc = Start-Process -FilePath $smi -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput "$base.nvidia.csv" `
        -ArgumentList '--query-gpu=timestamp,clocks.current.video,clocks.current.graphics,utilization.gpu,utilization.decoder,memory.used,power.draw','--format=csv,noheader,nounits','-l','2'
}

Write-Host "Launching full Mpvson Release app (isolated instance) for ${Seconds}s benchmark..."
$proc = [System.Diagnostics.Process]::Start($psi)

try {
    $warmupSec = 6
    $measureSec = [math]::Max(10, $Seconds - 12)
    Start-Sleep -Seconds $warmupSec

    if ($proc.HasExited) {
        throw "Full app exited during warmup (exit code $($proc.ExitCode)). Ensure MPVSON_ISOLATED_INSTANCE=1 is supported if another Mpvson instance is running."
    }

    $proc.Refresh()
    $startTime = [DateTime]::UtcNow.Ticks
    $startCpu = $proc.TotalProcessorTime.Ticks
    $startGpu = Read-GpuEngineTicks $proc.Id

    $wsSamples = New-Object System.Collections.Generic.List[double]
    $privSamples = New-Object System.Collections.Generic.List[double]
    $vramDedSamples = New-Object System.Collections.Generic.List[double]
    $vramShrSamples = New-Object System.Collections.Generic.List[double]
    $adapterPeakDed = @{}
    $adapterPeakShr = @{}

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $measureSec) {
        if ($proc.HasExited) { break }
        $proc.Refresh()
        $wsSamples.Add($proc.WorkingSet64 / 1MB)
        $privSamples.Add($proc.PrivateMemorySize64 / 1MB)
        $gmem = Read-GpuProcessMemory $proc.Id
        $vramDedSamples.Add($gmem.totalDedicatedBytes / 1MB)
        $vramShrSamples.Add($gmem.totalSharedBytes / 1MB)
        foreach ($luid in $gmem.adapters.Keys) {
            $d = $gmem.adapters[$luid].dedicatedBytes / 1MB
            $s = $gmem.adapters[$luid].sharedBytes / 1MB
            if (!$adapterPeakDed.ContainsKey($luid) -or $d -gt $adapterPeakDed[$luid]) { $adapterPeakDed[$luid] = [math]::Round($d, 1) }
            if (!$adapterPeakShr.ContainsKey($luid) -or $s -gt $adapterPeakShr[$luid]) { $adapterPeakShr[$luid] = [math]::Round($s, 1) }
        }
        Start-Sleep -Seconds 2
    }

    if ($proc.HasExited) {
        Write-Warning "Process exited before measurement window completed (elapsed=$([math]::Round($sw.Elapsed.TotalSeconds,1))s)"
    }
    $proc.Refresh()
    $endTime = [DateTime]::UtcNow.Ticks
    $endCpu = $proc.TotalProcessorTime.Ticks
    $endGpu = Read-GpuEngineTicks $proc.Id

    $dt = [double]($endTime - $startTime)
    $cpuPct = [math]::Round(100.0 * ($endCpu - $startCpu) / $dt, 2)

    $gpuByType = [ordered]@{}
    foreach ($k in $endGpu.byType.Keys) {
        $sVal = if ($startGpu.byType.ContainsKey($k)) { $startGpu.byType[$k] } else { 0L }
        $pct = [math]::Round(100.0 * ($endGpu.byType[$k] - $sVal) / $dt, 2)
        if ($pct -gt 0 -or $k -in @('3D', 'VideoDecode', 'Copy', 'VideoProcessing')) {
            $gpuByType[$k] = $pct
        }
    }

    $gpuByAdapter = [ordered]@{}
    foreach ($k in ($endGpu.byAdapterType.Keys | Sort-Object)) {
        $sVal = if ($startGpu.byAdapterType.ContainsKey($k)) { $startGpu.byAdapterType[$k] } else { 0L }
        $pct = [math]::Round(100.0 * ($endGpu.byAdapterType[$k] - $sVal) / $dt, 2)
        if ($pct -gt 0.05) {
            $gpuByAdapter[$k] = $pct
        }
    }

    # Wait briefly for EOF exit, then close cleanly if still running.
    if (!$proc.HasExited) {
        if (!$proc.WaitForExit(15000)) {
            $proc.CloseMainWindow() | Out-Null
            if (!$proc.WaitForExit(5000)) {
                $proc.Kill()
            }
        }
    }

    function Avg($list) {
        if ($list.Count -eq 0) { return 0.0 }
        return [math]::Round(($list | Measure-Object -Average).Average, 1)
    }
    function Peak($list) {
        if ($list.Count -eq 0) { return 0.0 }
        return [math]::Round(($list | Measure-Object -Maximum).Maximum, 1)
    }

    $mpvSummary = $null
    if (Test-Path $statsLog) {
        $lines = Get-Content $statsLog | Where-Object { $_.Trim().Length -gt 0 } | ForEach-Object { $_ | ConvertFrom-Json }
        if ($lines.Count -gt 0) {
            $last = $lines[-1]
            $mpvSummary = [ordered]@{
                samples = $lines.Count
                hwdec = $last.'hwdec-current'
                videoFormat = $last.'video-format'
                width = $last.width
                height = $last.height
                positionMs = $last.position
                frameDropCount = $last.'frame-drop-count'
                decoderFrameDropCount = $last.'decoder-frame-drop-count'
                estimatedVfFps = $last.'estimated-vf-fps'
                avsync = $last.avsync
                adapterName = $last.adapterName
                backend = $last.backend
                renderCount = $last.renderCount
                renderFailures = $last.renderFailures
                importFailures = $last.importFailures
                gpuMissedPublishes = $last.gpuMissedPublishes
                lastMpvRenderUs = $last.lastMpvRenderUs
                maxMpvRenderUs = $last.maxMpvRenderUs
            }
        }
    }

    $result = [ordered]@{
        label = $Label
        timestamp = (Get-Date).ToString('o')
        video = $resolvedVideo
        stream = [ordered]@{
            codec = $vStream.codec_name
            width = [int]$vStream.width
            height = [int]$vStream.height
            fps = $vStream.r_frame_rate
            pixFmt = $vStream.pix_fmt
            durationSec = [math]::Round([double]$vStream.duration, 1)
        }
        measureWindowSec = [math]::Round($dt / 1e7, 1)
        cpuPctOneCore = $cpuPct
        gpuEnginePct = $gpuByType
        gpuEngineByAdapterPct = $gpuByAdapter
        ramWorkingSetMiB = [ordered]@{ mean = (Avg $wsSamples); peak = (Peak $wsSamples) }
        ramPrivateMiB = [ordered]@{ mean = (Avg $privSamples); peak = (Peak $privSamples) }
        gpuDedicatedVramMiB = [ordered]@{ mean = (Avg $vramDedSamples); peak = (Peak $vramDedSamples); peakByAdapter = $adapterPeakDed }
        gpuSharedMemMiB = [ordered]@{ mean = (Avg $vramShrSamples); peak = (Peak $vramShrSamples); peakByAdapter = $adapterPeakShr }
        mpv = $mpvSummary
    }

    $result | ConvertTo-Json -Depth 6 | Set-Content $resultJson
    Write-Host "`n=== Full-App 4K Benchmark Summary ($Label) ==="
    Write-Host ("CPU (1 core): {0}% | GPU 3D: {1}% | Decode: {2}% | Copy: {3}%" -f $cpuPct, $gpuByType['3D'], $gpuByType['VideoDecode'], $gpuByType['Copy'])
    Write-Host ("RAM WS: mean={0} MiB, peak={1} MiB | Private: mean={2} MiB, peak={3} MiB" -f $result.ramWorkingSetMiB.mean, $result.ramWorkingSetMiB.peak, $result.ramPrivateMiB.mean, $result.ramPrivateMiB.peak)
    Write-Host ("GPU Dedicated VRAM: mean={0} MiB, peak={1} MiB | Shared: mean={2} MiB, peak={3} MiB" -f $result.gpuDedicatedVramMiB.mean, $result.gpuDedicatedVramMiB.peak, $result.gpuSharedMemMiB.mean, $result.gpuSharedMemMiB.peak)
    if ($mpvSummary) {
        Write-Host ("mpv: hwdec={0} | drops={1} (decoder={2}) | fps={3} | renders={4} | failures={5}/{6}" -f $mpvSummary.hwdec, $mpvSummary.frameDropCount, $mpvSummary.decoderFrameDropCount, $mpvSummary.estimatedVfFps, $mpvSummary.renderCount, $mpvSummary.renderFailures, $mpvSummary.importFailures)
    } else {
        Write-Warning "No MPVSON_BENCH_LOG samples written to $statsLog"
    }
    Write-Host "Saved to $resultJson"
} finally {
    if ($nvidiaProc -and !$nvidiaProc.HasExited) { Stop-Process -InputObject $nvidiaProc -Force -ErrorAction SilentlyContinue }
    if ($proc -and !$proc.HasExited) { $proc.Kill() }
}
