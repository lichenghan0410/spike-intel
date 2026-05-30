# ============================================================================
# spike-intel / sample-utilization.ps1  —  iGPU / NPU 利用率采集
# 提供 Invoke-WithUtil：在执行 -Action 的同时，后台轮询 Windows 性能计数器，
# 返回 { Result; UtilAvg; UtilMax }（百分比，采不到则为 $null）。
#
# 计数器口径:
#   igpu -> "\GPU Engine(*)\Utilization Percentage" 所有引擎实例求和（总占用）
#   npu  -> "\NPU Engine(*)\Utilization Percentage"（较新 Intel 驱动/Windows 才有；
#            采不到时返回 null，README 给 Task Manager 目视兜底）
# ADR-005 关注点: NPU 实测利用率常仅 ~20%，这条数据正是判 NPU 是否成熟的关键。
# ============================================================================

function Get-UtilCounterPath([string]$engine) {
  switch ($engine) {
    'igpu' { '\GPU Engine(*)\Utilization Percentage' }
    'npu'  { '\NPU Engine(*)\Utilization Percentage' }
    default { $null }
  }
}

function Invoke-WithUtil {
  param(
    [Parameter(Mandatory)] [scriptblock]$Action,
    [ValidateSet('igpu','npu','none')] [string]$Engine = 'none'
  )
  $path = Get-UtilCounterPath $Engine
  if (-not $path) {
    return [pscustomobject]@{ Result = (& $Action); UtilAvg = $null; UtilMax = $null }
  }

  # 计数器是否存在（不存在就别起采样，直接跑）
  $ok = $true
  try { Get-Counter -Counter $path -MaxSamples 1 -ErrorAction Stop | Out-Null }
  catch { $ok = $false; Write-Warning "利用率计数器不可用 ($path) —— 该项 util 记为 null。$($_.Exception.Message)" }
  if (-not $ok) {
    return [pscustomobject]@{ Result = (& $Action); UtilAvg = $null; UtilMax = $null }
  }

  $samplesFile = [System.IO.Path]::GetTempFileName()
  $stopFile    = [System.IO.Path]::GetTempFileName()
  Remove-Item $stopFile -Force   # 存在=停止；先删掉表示"未停"

  # 后台采样进程：每 ~200ms 读一次，把所有引擎实例求和写进文件，直到 stopFile 出现
  $job = Start-Job -ScriptBlock {
    param($counter, $out, $stop)
    while (-not (Test-Path $stop)) {
      try {
        $sum = (Get-Counter -Counter $counter -MaxSamples 1 -ErrorAction Stop).CounterSamples |
               Measure-Object -Property CookedValue -Sum
        [math]::Round($sum.Sum, 1) | Add-Content -Path $out
      } catch {}
      Start-Sleep -Milliseconds 200
    }
  } -ArgumentList $path, $samplesFile, $stopFile

  $result = & $Action          # 主线程跑真正的推理

  New-Item -ItemType File -Path $stopFile -Force | Out-Null   # 通知采样停
  Wait-Job $job -Timeout 10 | Out-Null
  Remove-Job $job -Force

  $vals = @()
  if (Test-Path $samplesFile) {
    $vals = Get-Content $samplesFile | ForEach-Object { [double]$_ } | Where-Object { $_ -ge 0 }
  }
  Remove-Item $samplesFile,$stopFile -Force -ErrorAction SilentlyContinue

  $avg = if ($vals.Count) { [math]::Round(($vals | Measure-Object -Average).Average, 1) } else { $null }
  $max = if ($vals.Count) { [math]::Round(($vals | Measure-Object -Maximum).Maximum, 1) } else { $null }
  [pscustomobject]@{ Result = $result; UtilAvg = $avg; UtilMax = $max }
}
