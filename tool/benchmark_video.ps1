#Requires -Version 7.4
# Run with Flutter, FFmpeg and Windows GPU counters available.
# CPU is percent of one logical processor. GPU is summed engine busy time by
# type for this process. Neither is a whole-machine utilization metric.
param([ValidatePattern('^[a-zA-Z0-9_-]+$')][string]$Label = 'run')
$ErrorActionPreference='Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$dir = 'build/video-bench'
if (Get-Process mpvson -ErrorAction SilentlyContinue) {throw 'Close Mpvson before testing'}
foreach ($size in '1920x1080','3840x2160') {
    $clip = "build/bench-$size.mp4"
    if (!(Test-Path $clip)) {
        New-Item -ItemType Directory -Path build -Force | Out-Null
        ffmpeg -nostdin -hide_banner -loglevel error -n -f lavfi -i "testsrc2=size=${size}:rate=30:duration=35" -f lavfi -i 'anullsrc=r=48000:cl=stereo:d=35' -c:v libx264 -threads 6 -preset ultrafast -crf 20 -pix_fmt yuv420p -c:a aac $clip
        if ($LASTEXITCODE) {throw 'Clip generation failed'}
    }
}
flutter build windows --release --no-pub
if ($LASTEXITCODE) {throw 'Release build failed'}
flutter assemble --output=build/video-assets '-dTargetFile=tool/video_benchmark.dart' -dBuildMode=release -dTargetPlatform=windows-x64 -dTreeShakeIcons=false release_bundle_windows-x64_assets
if ($LASTEXITCODE) {throw 'Benchmark compilation failed'}
$release = 'build/windows/x64/runner/Release'
New-Item -ItemType Directory -Path $dir -Force | Out-Null
Copy-Item -Path "$release/*.dll","$release/mpvson.exe" -Destination $dir
Copy-Item -LiteralPath "$release/data" -Destination $dir -Recurse -Force
Copy-Item -LiteralPath build/video-assets/windows/app.so -Destination "$dir/data/app.so"

function Read-PlayerCounters($Process) {
    $Process.Refresh()
    $row = [ordered]@{ time = [DateTime]::UtcNow.Ticks; cpu = $Process.TotalProcessorTime.Ticks }
    $engines = Get-CimInstance Win32_PerfRawData_GPUPerformanceCounters_GPUEngine -Filter "Name LIKE 'pid_$($Process.Id)_%'"
    foreach ($engine in $engines) {
        if ($engine.Name.StartsWith("pid_$($Process.Id)_") -and $engine.Name.Contains('engtype_')) {
            $key = ($engine.Name -split 'engtype_')[-1]
            $row[$key] = [long]$row[$key] + [long]$engine.RunningTime
        }
    }
    if (!$row.Contains('3D')) {throw 'No 3D engine counter for this process'}
    return $row
}

foreach ($size in '1920x1080','3840x2160') {
    if (Get-Process mpvson -ErrorAction SilentlyContinue) {throw 'Close Mpvson before testing'}
    $clip=(Resolve-Path "build/bench-$size.mp4").Path
    $log = "$dir/frames.jsonl"
    $base = "$dir/$Label-$size"
    if (Test-Path $log) {throw 'Previous benchmark log still present'}
    $player=Start-Process -FilePath "$dir/mpvson.exe" -WorkingDirectory (Get-Location).Path -PassThru -WindowStyle Hidden -Environment @{MPVSON_BENCH_FILE=$clip}
    Start-Sleep -Seconds 5
    if (!$player.HasExited) {
        $start = Read-PlayerCounters $player
        Start-Sleep -Seconds 25
        $end = Read-PlayerCounters $player
        $usage = [ordered]@{}
        foreach ($key in $end.Keys) {
            if ($key -ne 'time') {
                $usage[$key]=[math]::Round(100*($end[$key]-$start[$key])/($end.time-$start.time),3)
            }
        }
        $usage | ConvertTo-Json | Set-Content "$base.json"
        $usage | Format-Table
    }
    if (!$player.WaitForExit(20000)) {throw 'Playback timed out'}
    Move-Item -LiteralPath $log -Destination "$base.jsonl" -Force
    if ($player.ExitCode -ne 0) {Get-Content "$base.jsonl" | Select-Object -Last 1; throw 'Player failed'}
    $samples = Get-Content "$base.jsonl" | ConvertFrom-Json
    $samples | Select-Object ms,position,width,height,frameSeq,'frame-drop-count','decoder-frame-drop-count','hwdec-current',avsync | Format-Table
    $last = $samples[-1]
    if ($last.position -lt 34900 -or "$($last.width)x$($last.height)" -ne $size -or
        $last.renderFailures -or $last.importFailures -or $last.frameSeq -lt 1049 -or
        $last.'frame-drop-count' -ne '0' -or $last.'decoder-frame-drop-count' -ne '0') {
        Write-Warning "Check playback quality in $base.jsonl"
    }
}
