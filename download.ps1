# ============================================================================
# spike-intel / download.ps1  —  ADR-005 行动项 #1 依赖准备
# 在 EliteBook 840 G11（Intel Core Ultra, 无 N 卡）上准备低配 spike 所需的
# 运行时、二进制与模型。能自动拉的自动拉；需要手动装的（VS BuildTools /
# Vulkan SDK / iGPU 驱动）只检测并明确报缺，绝不假装装好。
#
# 用法:  powershell -ExecutionPolicy Bypass -File .\download.ps1
#        可选: -Skip @('vulkan')  跳过某条线
# ============================================================================
param(
  [string]$Work = 'D:\Interview APP\spike-intel',
  [string[]]$Skip = @()
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # 让 Invoke-WebRequest 快很多

function Section($t){ Write-Host "`n==== $t ====" -ForegroundColor Cyan }
function Need($cmd){ $null -ne (Get-Command $cmd -ErrorAction SilentlyContinue) }
function Get-File($url,$out){
  if (Test-Path $out) { Write-Host "  exists: $out"; return }
  Write-Host "  GET $url"
  Invoke-WebRequest -Uri $url -OutFile $out
}

New-Item -ItemType Directory -Force -Path `
  "$Work\bin","$Work\models","$Work\openvino-ir","$Work\runtime","$Work\logs" | Out-Null

# ---------------------------------------------------------------------------
# 0) 先把机器现状写进 logs，spike 报告要引用（避免事后凭记忆）
# ---------------------------------------------------------------------------
Section '0. 机器与加速器探测'
$envLog = "$Work\logs\machine.txt"
"timestamp = $((Get-Date).ToString('o'))"                    | Out-File $envLog -Encoding utf8
"computer  = $env:COMPUTERNAME"                              | Add-Content $envLog
"cpu       = $((Get-CimInstance Win32_Processor).Name)"     | Add-Content $envLog
"ramGB     = $([math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory/1GB))" | Add-Content $envLog
"== Display/Compute adapters =="                            | Add-Content $envLog
Get-CimInstance Win32_VideoController |
  Select-Object Name,DriverVersion,AdapterRAM |
  Format-Table -Auto | Out-String | Add-Content $envLog
# NPU / iGPU 是否在设备里露出（名字含 NPU / AI Boost / Arc / Graphics）
"== PnP compute devices =="                                 | Add-Content $envLog
Get-PnpDevice -Class 'System','Display' -Status OK -ErrorAction SilentlyContinue |
  Where-Object { $_.FriendlyName -match 'NPU|AI Boost|Arc|Graphics|Neural' } |
  Select-Object FriendlyName | Format-Table -Auto | Out-String | Add-Content $envLog
Get-Content $envLog | Write-Host

# ---------------------------------------------------------------------------
# 1) ggml 量化模型（D1 whisper.cpp+OVencoder / C Vulkan / CPU baseline 共用）
#    small-q5 为主，base-q5 为保险丝（ADR-005 决策二）
# ---------------------------------------------------------------------------
Section '1. ggml 模型 small-q5 / base-q5'
$ggmlBase = 'https://huggingface.co/ggerganov/whisper.cpp/resolve/main'
Get-File "$ggmlBase/ggml-small-q5_1.bin" "$Work\models\ggml-small-q5_1.bin"
Get-File "$ggmlBase/ggml-base-q5_1.bin"  "$Work\models\ggml-base-q5_1.bin"
# 注: 官方仓库的量化文件名是 q5_1（不是 q5_0）。run 脚本里按此名引用。

# ---------------------------------------------------------------------------
# 2) OpenVINO Runtime（D1 的 encoder 加速 + D2 GenAI 共同基座）
#    走 Python venv 最省事：openvino + openvino-genai + optimum-intel。
#    ADR-005 记录的版本敏感点: transformers==4.52 / optimum-intel==1.25.2
# ---------------------------------------------------------------------------
Section '2. OpenVINO Python 环境 (venv)'
if (-not (Need python)) {
  Write-Warning '缺 python。请先装 Python 3.11 x64（勾 Add to PATH）后重跑本脚本。'
} else {
  $venv = "$Work\runtime\ov"
  if (-not (Test-Path "$venv\Scripts\python.exe")) { python -m venv $venv }
  $py = "$venv\Scripts\python.exe"
  & $py -m pip install --upgrade pip | Out-Null
  # 固定到 ADR 记录的兼容组合；openvino-genai 会带 openvino 运行时
  & $py -m pip install `
      "openvino==2025.0.*" "openvino-genai==2025.0.*" `
      "optimum-intel[openvino]==1.25.2" "transformers==4.52.*" `
      "librosa" "soundfile" 2>&1 | Tee-Object "$Work\logs\pip-openvino.log" | Out-Null
  Write-Host "  venv: $venv"
  & $py -c "import openvino as ov; from openvino import Core; print('  OpenVINO', ov.__version__); print('  devices', Core().available_devices)"
}

# ---------------------------------------------------------------------------
# 3) D2 模型：用 optimum-cli 导出 OpenVINO IR（NPU/iGPU 跑的是 IR 不是 ggml）
#    INT8 权重；small 与 base 各一份。stateful 由 2025 版默认处理。
# ---------------------------------------------------------------------------
Section '3. 导出 OpenVINO IR (small/base, INT8)'
$py = "$Work\runtime\ov\Scripts\python.exe"
if (Test-Path $py) {
  foreach ($m in @(@{hf='openai/whisper-small'; out='whisper-small-ov-int8'},
                   @{hf='openai/whisper-base';  out='whisper-base-ov-int8'})) {
    $dst = "$Work\openvino-ir\$($m.out)"
    if (Test-Path "$dst\openvino_encoder_model.xml") { Write-Host "  exists: $dst"; continue }
    Write-Host "  export $($m.hf) -> $dst"
    & "$Work\runtime\ov\Scripts\optimum-cli.exe" export openvino `
        --model $($m.hf) --task automatic-speech-recognition `
        --weight-format int8 $dst 2>&1 | Tee-Object "$Work\logs\export-$($m.out).log" | Out-Null
  }
} else {
  Write-Warning '跳过 IR 导出：OpenVINO venv 未就绪（见第 2 步）。'
}

# ---------------------------------------------------------------------------
# 4) whisper.cpp 二进制
#    D1 需要 OpenVINO-encoder 构建，C 需要 Vulkan 构建 —— v1.8.5 官方 release
#    没有这两种预编译包，必须本机自构建。这里只准备源码 + 检测工具链，
#    构建命令在 README 给出（CMake），不在脚本里硬跑（避免半截失败留垃圾）。
# ---------------------------------------------------------------------------
Section '4. whisper.cpp 源码 + 工具链检测'
$wcDir = "$Work\bin\whisper.cpp"
if (-not (Test-Path $wcDir)) {
  if (Need git) { git clone --depth 1 --branch v1.8.5 https://github.com/ggml-org/whisper.cpp $wcDir }
  else { Write-Warning '缺 git，无法拉 whisper.cpp 源码。装 git 后重跑，或手动下载 v1.8.5 源码到 ' + $wcDir }
}
# CPU baseline 可直接用官方预编译（和 ADR-004 spike 同款），省一次构建
$cpuZip = "$Work\bin\whisper-cpu.zip"
if (-not (Test-Path "$Work\bin\cpu\whisper-cli.exe")) {
  Get-File 'https://github.com/ggml-org/whisper.cpp/releases/download/v1.8.5/whisper-bin-x64.zip' $cpuZip
  Expand-Archive -Path $cpuZip -DestinationPath "$Work\bin\cpu" -Force
}
# 工具链体检（构建 D1/C 用）
$haveCmake = Need cmake
$haveVulkan = Test-Path "$env:VULKAN_SDK\Include\vulkan\vulkan.h"
Write-Host ("  cmake      : {0}" -f ($(if($haveCmake){'OK'}else{'缺 —— 装 VS BuildTools + CMake'})))
Write-Host ("  Vulkan SDK : {0}" -f ($(if($haveVulkan){"OK ($env:VULKAN_SDK)"}else{'缺 —— C(Vulkan) 线需装 LunarG Vulkan SDK'})))
Write-Host ("  OpenVINO   : 见第 2 步 venv（D1 构建需 -DWHISPER_OPENVINO=1 指向该 runtime）")

# ---------------------------------------------------------------------------
# 5) D1 encoder IR：whisper.cpp 自带转换脚本，把 small/base 的 encoder 转成
#    OpenVINO IR sidecar（与 ggml 同目录，运行时 -oved GPU 自动加载）
# ---------------------------------------------------------------------------
Section '5. D1 encoder → OpenVINO IR（提示）'
Write-Host @'
  whisper.cpp 的 OpenVINO 只加速 encoder，需要把 encoder 单独转 IR：
    cd bin\whisper.cpp\models\openvino
    pip install -r requirements-openvino.txt   (用第2步的 venv)
    python convert-whisper-to-openvino.py -m small   # 生成 ggml-small-encoder-openvino.xml/.bin
    python convert-whisper-to-openvino.py -m base
  生成物放到 models\ 目录，与 ggml-small-q5_1.bin 同级。详见 README。
'@

Section '完成'
Write-Host '下载/准备阶段结束。缺项见上方 Warning。下一步：按 README 构建 D1/C，再跑 run-*.ps1。' -ForegroundColor Green
"DOWNLOAD_DONE $((Get-Date).ToString('o'))" | Out-File "$Work\logs\DOWNLOAD_DONE.marker" -Encoding ascii
