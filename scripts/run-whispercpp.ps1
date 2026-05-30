# ============================================================================
# spike-intel / run-whispercpp.ps1  —  whisper.cpp 栈三条线的低配矩阵
#   cpu          : CPU baseline（对照）
#   ov-igpu (D1) : whisper.cpp + OpenVINO encoder，-oved GPU（encoder 上 iGPU）
#   vulkan  (C)  : whisper.cpp Vulkan，全 GGML 计算上 iGPU
# 模型: small-q5_1（主）、base-q5_1（保险丝）
# 口径与 ADR-004 spike 完全对齐: 同 4 样本、同 ground truth、同 score.js CER、
# warm compute = total - load。每次推理并行采 iGPU/NPU 利用率。
#
# 用法: powershell -ExecutionPolicy Bypass -File .\scripts\run-whispercpp.ps1
#       -Backends @('cpu','ov-igpu','vulkan')   # 只跑已构建好的线
# ============================================================================
param(
  [string]$Work = 'D:\Interview APP\spike-intel',
  [string[]]$Backends = @('cpu','ov-igpu','vulkan')
)
$ErrorActionPreference = 'Continue'

. "$Work\scripts\sample-utilization.ps1"   # 提供 Invoke-WithUtil

$audioDir = 'D:\Interview APP\spike-whispercpp\audio'   # 复用同一批样本
$gtDir    = 'D:\Interview APP\TEST FILE'
$outDir   = "$Work\results"
$tmpDir   = "$Work\tmp"
$score    = "$Work\scripts\score.js"
New-Item -ItemType Directory -Force -Path $outDir,$tmpDir | Out-Null

$samples = @(
  @{ name='Part1-Interview-q1';          dur=10.784 },
  @{ name='Part3-Speech-q1';             dur=27.264 },
  @{ name='Part4-Graph Presentation-q1'; dur=30.965 },
  @{ name='Part5-Role Play-q1';          dur=47.569 }
)
$models = @(
  @{ id='small-q5_1'; path="$Work\models\ggml-small-q5_1.bin" },
  @{ id='base-q5_1';  path="$Work\models\ggml-base-q5_1.bin"  }
)

# 每条线的 exe + 额外参数 + 利用率采哪个引擎
$backendDefs = @{
  'cpu'     = @{ exe="$Work\bin\cpu\whisper-cli.exe";     extra=@('-t','8');               util='none' }
  'ov-igpu' = @{ exe="$Work\bin\openvino\whisper-cli.exe"; extra=@('-t','8','-oved','GPU'); util='igpu' }
  'vulkan'  = @{ exe="$Work\bin\vulkan\whisper-cli.exe";   extra=@('-t','8');               util='igpu' }
}

$results = @()
foreach ($bLabel in $Backends) {
  $b = $backendDefs[$bLabel]
  if (-not $b)            { Write-Warning "未知后端 $bLabel，跳过"; continue }
  if (-not (Test-Path $b.exe)) { Write-Warning "$bLabel 未构建（缺 $($b.exe)）—— 见 README 构建步骤，跳过"; continue }

  foreach ($m in $models) {
    if (-not (Test-Path $m.path)) { Write-Host "skip model missing: $($m.path)"; continue }

    # warmup（丢弃）：付一次 OpenVINO/Vulkan kernel JIT + 磁盘缓存，保证计时是 warm-vs-warm
    $warm = @('-m',$m.path,'-l','ja','-f',"$audioDir\Part1-Interview-q1.wav",'-nt') + $b.extra
    & $($b.exe) @warm 2>$null | Out-Null

    foreach ($s in $samples) {
      $wav   = "$audioDir\$($s.name).wav"
      $ofBase= "$tmpDir\$($bLabel)_$($m.id)_$($s.name)"
      $cliArgs = @('-m',$m.path,'-l','ja','-f',$wav,'-nt','-otxt','-of',$ofBase) + $b.extra

      # 并行采利用率地跑一次推理
      $run = Invoke-WithUtil -Engine $b.util -Action {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $err = & $($b.exe) @cliArgs 2>&1 | Out-String
        $sw.Stop()
        [pscustomobject]@{ wallMs=[math]::Round($sw.Elapsed.TotalMilliseconds); stderr=$err }
      }
      $stderr = $run.Result.stderr
      Set-Content "$ofBase.stderr.txt" $stderr -Encoding UTF8

      $loadMs  = if ($stderr -match 'load time\s*=\s*([\d.]+)\s*ms')  { [double]$Matches[1] } else { $null }
      $totalMs = if ($stderr -match 'total time\s*=\s*([\d.]+)\s*ms') { [double]$Matches[1] } else { $null }
      $encMs   = if ($stderr -match 'encode time\s*=\s*([\d.]+)\s*ms'){ [double]$Matches[1] } else { $null }
      # 生产里 whisper.cpp 是常驻子进程（模型加载一次），per-segment final 延迟 = total - load
      $computeMs = if ($totalMs -ne $null -and $loadMs -ne $null) { [math]::Round($totalMs - $loadMs) }
                   elseif ($totalMs -ne $null) { [math]::Round($totalMs) } else { $run.Result.wallMs }

      $hyp = if (Test-Path "$ofBase.txt") { (Get-Content "$ofBase.txt" -Raw -Encoding UTF8) } else { '' }
      $gtFile = "$gtDir\$($s.name)-text.txt"
      $cer = $null
      try { $cer = (& node $score --file $gtFile "$ofBase.txt" 2>&1 | Out-String).Trim() | ConvertFrom-Json } catch {}
      $rtf = if ($computeMs) { [math]::Round($computeMs / ($s.dur*1000), 3) } else { $null }
      $crash = ($LASTEXITCODE -ne 0) -or ($hyp.Trim().Length -eq 0)

      $results += [pscustomobject]@{
        backend=$bLabel; model=$m.id; sample=$s.name; audioSec=$s.dur
        wallMs=$run.Result.wallMs; loadMs=$loadMs; totalMs=$totalMs; encodeMs=$encMs
        computeMs=$computeMs; rtf=$rtf
        cerPct=$cer.cerPct; editDistance=$cer.editDistance; refLen=$cer.refLen; hypLen=$cer.hypLen
        utilEngine=$b.util; utilAvgPct=$run.UtilAvg; utilMaxPct=$run.UtilMax
        emptyOrCrash=$crash; transcript=$hyp.Trim()
      }
      Write-Host ("[{0}/{1}] {2}  compute={3}ms rtf={4} cer={5}% util(avg/max)={6}/{7}" -f `
        $bLabel,$m.id,$s.name,$computeMs,$rtf,$cer.cerPct,$run.UtilAvg,$run.UtilMax)
    }
  }
}

$meta = [ordered]@{
  timestamp = (Get-Date).ToString('o'); host = $env:COMPUTERNAME
  cpu = (Get-CimInstance Win32_Processor).Name
  stack = 'whisper.cpp'; backends = $Backends; models = ($models | % { $_.id })
  whisperCppVersion = 'v1.8.5'
}
$ts = (Get-Date).ToString('yyyy-MM-ddTHH-mm-ss')
$outPath = "$outDir\whispercpp-intel-$ts.json"
[ordered]@{ meta=$meta; runs=$results } | ConvertTo-Json -Depth 6 | Set-Content $outPath -Encoding UTF8
Copy-Item $outPath "$outDir\whispercpp-intel-latest.json" -Force
"WHISPERCPP_DONE $outPath" | Out-File "$Work\logs\WHISPERCPP_DONE.marker" -Encoding ascii
Write-Host "`nWHISPERCPP_DONE $outPath" -ForegroundColor Green
