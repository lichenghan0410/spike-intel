# ============================================================================
# spike-intel / run-genai.ps1  —  D2: OpenVINO GenAI 全流水线矩阵
#   device : NPU、GPU(iGPU)  各一遍（ADR-005 行动项 #1 要求 NPU 与 iGPU 各测）
#   model  : whisper-small-ov-int8（主）、whisper-base-ov-int8（保险丝）
# 同 4 样本、同 ground truth、同 score.js CER、warm compute 计时，并行采利用率。
# 结果 JSON 字段与 run-whispercpp.ps1 对齐，便于 analyze.js 合并。
#
# 用法: powershell -ExecutionPolicy Bypass -File .\scripts\run-genai.ps1
#       -Devices @('NPU','GPU')
# ============================================================================
param(
  [string]$Work = 'D:\Interview APP\spike-intel',
  [string[]]$Devices = @('NPU','GPU')
)
$ErrorActionPreference = 'Continue'
. "$Work\scripts\sample-utilization.ps1"

$py       = "$Work\runtime\ov\Scripts\python.exe"
$tx       = "$Work\scripts\genai-transcribe.py"
$audioDir = 'D:\Interview APP\spike-whispercpp\audio'
$gtDir    = 'D:\Interview APP\TEST FILE'
$outDir   = "$Work\results"; $tmpDir = "$Work\tmp"; $score = "$Work\scripts\score.js"
New-Item -ItemType Directory -Force -Path $outDir,$tmpDir | Out-Null

if (-not (Test-Path $py)) { Write-Error "OpenVINO venv 未就绪（缺 $py）。先跑 download.ps1 第2步。"; exit 1 }

$samples = @(
  @{ name='Part1-Interview-q1';          dur=10.784 },
  @{ name='Part3-Speech-q1';             dur=27.264 },
  @{ name='Part4-Graph Presentation-q1'; dur=30.965 },
  @{ name='Part5-Role Play-q1';          dur=47.569 }
)
$models = @(
  @{ id='small'; dir="$Work\openvino-ir\whisper-small-ov-int8" },
  @{ id='base';  dir="$Work\openvino-ir\whisper-base-ov-int8"  }
)
# device → 利用率采哪个引擎
$utilOf = @{ 'NPU'='npu'; 'GPU'='igpu'; 'CPU'='none' }

$results = @()
foreach ($dev in $Devices) {
  foreach ($m in $models) {
    if (-not (Test-Path "$($m.dir)\openvino_encoder_model.xml")) {
      Write-Warning "IR 缺失（$($m.dir)）—— 先跑 download.ps1 第3步导出，跳过"; continue
    }
    foreach ($s in $samples) {
      $wav = "$audioDir\$($s.name).wav"
      $run = Invoke-WithUtil -Engine $utilOf[$dev] -Action {
        & $py $tx --model $($m.dir) --device $dev --audio $wav --language '<|ja|>' --warmup 1 2>&1 | Out-String
      }
      $line = ($run.Result -split "`n" | Where-Object { $_ -match '^\s*\{' } | Select-Object -Last 1)
      $obj = $null; try { $obj = $line | ConvertFrom-Json } catch {}
      if (-not $obj -or $obj.error) {
        Write-Warning ("[{0}/{1}] {2}  FAILED: {3}" -f $dev,$m.id,$s.name,($obj.error ?? $run.Result.Trim()))
        $results += [pscustomobject]@{
          backend="genai-$($dev.ToLower())"; model=$m.id; sample=$s.name; audioSec=$s.dur
          computeMs=$null; loadMs=$null; rtf=$null; cerPct=$null
          utilEngine=$utilOf[$dev]; utilAvgPct=$run.UtilAvg; utilMaxPct=$run.UtilMax
          emptyOrCrash=$true; error=($obj.error ?? 'parse-fail'); transcript=''
        }
        continue
      }
      $hypFile = "$tmpDir\genai-$($dev.ToLower())_$($m.id)_$($s.name).txt"
      Set-Content $hypFile $obj.text -Encoding UTF8
      $gtFile = "$gtDir\$($s.name)-text.txt"
      $cer = $null
      try { $cer = (& node $score --file $gtFile $hypFile 2>&1 | Out-String).Trim() | ConvertFrom-Json } catch {}
      $rtf = if ($obj.computeMs) { [math]::Round($obj.computeMs / ($s.dur*1000),3) } else { $null }

      $results += [pscustomobject]@{
        backend="genai-$($dev.ToLower())"; model=$m.id; sample=$s.name; audioSec=$s.dur
        computeMs=$obj.computeMs; loadMs=$obj.loadMs; rtf=$rtf
        cerPct=$cer.cerPct; editDistance=$cer.editDistance; refLen=$cer.refLen; hypLen=$cer.hypLen
        utilEngine=$utilOf[$dev]; utilAvgPct=$run.UtilAvg; utilMaxPct=$run.UtilMax
        emptyOrCrash=($obj.text.Trim().Length -eq 0); transcript=$obj.text.Trim()
      }
      Write-Host ("[{0}/{1}] {2}  compute={3}ms rtf={4} cer={5}% util(avg/max)={6}/{7}" -f `
        $dev,$m.id,$s.name,$obj.computeMs,$rtf,$cer.cerPct,$run.UtilAvg,$run.UtilMax)
    }
  }
}

$meta = [ordered]@{
  timestamp=(Get-Date).ToString('o'); host=$env:COMPUTERNAME
  cpu=(Get-CimInstance Win32_Processor).Name
  stack='openvino-genai'; devices=$Devices; models=($models | % { $_.id })
}
$ts = (Get-Date).ToString('yyyy-MM-ddTHH-mm-ss')
$outPath = "$outDir\genai-intel-$ts.json"
[ordered]@{ meta=$meta; runs=$results } | ConvertTo-Json -Depth 6 | Set-Content $outPath -Encoding UTF8
Copy-Item $outPath "$outDir\genai-intel-latest.json" -Force
"GENAI_DONE $outPath" | Out-File "$Work\logs\GENAI_DONE.marker" -Encoding ascii
Write-Host "`nGENAI_DONE $outPath" -ForegroundColor Green
