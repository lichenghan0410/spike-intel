# spike-intel — ADR-005 行动项 #1：Intel 低配实时 spike

在 **HP EliteBook 840 G11**（Intel Core Ultra + AI Boost NPU + 集成 Intel 显卡，无 N 卡）上，实测拍板低配实时 STT 的三件事：**加速器（NPU vs iGPU）、集成路线（D1/D2/C）、模型（small vs base）**。

口径与 ADR-004 的 whisper.cpp spike **完全对齐**：同 4 个 Japrise 样本、同 ground truth、同 `score.js` 的 CER 归一化、warm compute = `total - load`（模型已加载的单段推理延迟）。所以本目录产出的 CER/延迟可直接和 ADR-004 的 CUDA 数字对比。

> ⚠️ 这套工装**只负责采真实数据**，不预设结论。ADR-005 反复强调：NPU 跑 Whisper「能跑但不成熟」（实测利用率常 ~20%），small/base 的日语 CER「未验证、有破 9% 风险」。跑完看数说话。

---

## 测试矩阵

| 线 | backend 标签 | 栈 | 加速器 | 脚本 |
|---|---|---|---|---|
| baseline | `cpu` | whisper.cpp | CPU | `run-whispercpp.ps1` |
| **D1** | `ov-igpu` | whisper.cpp + OpenVINO encoder | **iGPU**（仅 encoder，decoder 仍 CPU） | `run-whispercpp.ps1` |
| **C** | `vulkan` | whisper.cpp Vulkan | **iGPU**（encoder+decoder 全上） | `run-whispercpp.ps1` |
| **D2** | `genai-npu` | OpenVINO GenAI 全流水线 | **NPU** | `run-genai.ps1` |
| **D2** | `genai-gpu` | OpenVINO GenAI 全流水线 | **iGPU** | `run-genai.ps1` |

模型：**small（主）**、**base（保险丝）**。whisper.cpp 线用 ggml `q5_1`；GenAI 线用 OpenVINO IR `INT8`（同规模、量化格式随路线而定）。

**两条红线（analyze.js 自动判）：** CER(exclPart3) ≤ **9%**　|　warm compute ≤ **2000ms**。

---

## 一、前置依赖（手动装一次）

| 依赖 | 用途 | 装法 |
|---|---|---|
| Python 3.11 x64 | OpenVINO venv、IR 导出、D2 | 官网安装包，勾 *Add to PATH* |
| Node.js | `score.js` / `analyze.js` | 已随 app 装 |
| Git | 拉 whisper.cpp v1.8.5 源码 | winget install Git.Git |
| **VS Build Tools 2022** + CMake | 自构建 D1 / C 的 whisper-cli | `..\install-vs-buildtools.ps1`，勾 *Desktop C++* |
| **LunarG Vulkan SDK** | 仅 C(Vulkan) 线需要 | <https://vulkan.lunarg.com/sdk/home>（装后重开终端，确认 `$env:VULKAN_SDK`） |
| 最新 Intel 显卡 + NPU 驱动 | iGPU/NPU 被 OpenVINO 识别 | Intel 官网 / Windows Update |

> CPU baseline 用官方预编译包，无需构建。D1 和 C 都**没有 v1.8.5 预编译**，必须本机构建（下方第三步）。

---

## 二、下载与模型准备

```powershell
cd "D:\Interview APP\spike-intel"
powershell -ExecutionPolicy Bypass -File .\download.ps1
```

它会：探测机器/加速器写入 `logs\machine.txt` → 拉 ggml `small-q5_1`/`base-q5_1` → 建 OpenVINO venv（`openvino-genai==2025.0.*` / `optimum-intel==1.25.2` / `transformers==4.52.*`，**ADR-005 记录的兼容组合**）→ 用 `optimum-cli` 导出 small/base 的 OpenVINO IR(INT8) → 拉 CPU 预编译 + whisper.cpp 源码 → 体检 cmake/Vulkan。

缺的工具链会以 Warning 报出，**不会假装装好**。

---

## 三、构建 D1 / C 的 whisper-cli（手动，各一次）

源码已在 `bin\whisper.cpp`。用第二步建好的 venv 做 encoder IR 转换。

**D1 — OpenVINO encoder（iGPU）**
```powershell
# 1) 转 encoder IR（与 ggml 同目录，运行时 -oved GPU 自动加载）
& "runtime\ov\Scripts\python.exe" -m pip install -r "bin\whisper.cpp\models\openvino\requirements-openvino.txt"
cd "bin\whisper.cpp\models\openvino"
& "..\..\..\..\runtime\ov\Scripts\python.exe" convert-whisper-to-openvino.py -m small
& "..\..\..\..\runtime\ov\Scripts\python.exe" convert-whisper-to-openvino.py -m base
Copy-Item ggml-*-encoder-openvino.* "D:\Interview APP\spike-intel\models\"
# 2) 构建（指向 OpenVINO runtime；setupvars 来自 venv 里的 openvino 包或独立 toolkit）
cd "D:\Interview APP\spike-intel\bin\whisper.cpp"
cmake -B build-ov -DWHISPER_OPENVINO=1
cmake --build build-ov -j --config Release
New-Item -ItemType Directory -Force ..\openvino | Out-Null
Copy-Item build-ov\bin\Release\* ..\openvino\ -Recurse -Force
```

**C — Vulkan（iGPU）**
```powershell
cd "D:\Interview APP\spike-intel\bin\whisper.cpp"
cmake -B build-vk -DGGML_VULKAN=1
cmake --build build-vk -j --config Release
New-Item -ItemType Directory -Force ..\vulkan | Out-Null
Copy-Item build-vk\bin\Release\* ..\vulkan\ -Recurse -Force
```

> D1 若 `cmake` 找不到 OpenVINO，先 `& runtime\ov\Scripts\Activate.ps1` 或 source 独立 OpenVINO toolkit 的 `setupvars.bat`，让 `OpenVINO_DIR` 可见。哪条线没构建，`run-whispercpp.ps1` 会跳过并提示，不阻塞其它线。

---

## 四、跑矩阵

```powershell
cd "D:\Interview APP\spike-intel"

# whisper.cpp 三条线（已构建哪条跑哪条）
powershell -ExecutionPolicy Bypass -File .\scripts\run-whispercpp.ps1 -Backends @('cpu','ov-igpu','vulkan')

# OpenVINO GenAI 全流水线（NPU 与 iGPU 各一遍）
powershell -ExecutionPolicy Bypass -File .\scripts\run-genai.ps1 -Devices @('NPU','GPU')

# 汇总 + 红线判定
node .\scripts\analyze.js
```

每条线先 warmup 一次（丢弃，付 kernel JIT），再对 4 样本计时；每次推理**并行采 iGPU/NPU 利用率**。

---

## 五、记录口径（每个 cfg 都要有）

| 字段 | 含义 |
|---|---|
| `computeMs` | warm 单段推理延迟（`total - load`）；红线 ≤2000ms |
| `rtf` | computeMs / 音频时长 |
| `cerPct` | 日语字符错误率（NFKC 归一去标点空白后 Levenshtein/refLen） |
| `avgCerNoPart3` | **判 CER 红线用此口径**（Part3 是长沉默 outlier，ADR-004 已定性） |
| `utilAvgPct/utilMaxPct` | iGPU 或 **NPU 实测利用率** —— 判 NPU 是否成熟的关键 |
| `emptyOrCrash` | 空转写/崩溃/非零退出 |

`analyze.js` 输出双红线 ✅/❌、利用率、并给「双红线均过」的主路径候选。结果落 `results\summary.json`。

---

## 六、NPU 已知坑（来自 ADR-005 调研，遇到照此排查，别误判为模型问题）

- **利用率常仅 ~20%、80%+ 仍落 CPU**（openvino-plugins-ai-audacity #364）。`utilAvgPct` 很可能印证这点——这正是要采它的原因。
- **`STATIC_PIPELINE` / stateful 导出**：2025 版 GenAI 默认处理；若 `WhisperPipeline(model, "NPU")` 抛异常，`genai-transcribe.py` 会原样打出 error 不吞，按异常信息查导出参数 / 驱动版本。
- **transformers / optimum-intel 版本敏感**：已固定到 4.52 / 1.25.2（ADR 记录）。换版本前先确认 GenAI 兼容。
- **清理 bug**：连续多次 NPU 推理偶发资源未释放；矩阵已是逐样本独立子进程，规避长驻泄漏。
- **NPU 利用率计数器**：较新 Intel 驱动才暴露 `\NPU Engine(*)`；采不到时 `util` 记 `null`，用任务管理器「NPU」页目视兜底，手动记进报告。

---

## 七、跑完之后（行动项 #2）

把 `results\summary.json` 的结论填回 ADR-005：拍板 accelerator + 路线 + 模型 → 转 **Accepted** → 据实重写后端选择逻辑（`natively/electron/audio/whisper/hardwareDetect.ts` 翻转默认层）。**spike 数据出来前不要写后端逻辑**，避免把乐观假设写成既定结论。

## 目录结构

```
spike-intel/
├─ download.ps1              # 运行时 + 模型 + IR 导出 + 工具链体检
├─ README.md                 # 本文件
├─ scripts/
│  ├─ run-whispercpp.ps1     # cpu / ov-igpu(D1) / vulkan(C) 矩阵
│  ├─ run-genai.ps1          # genai-npu / genai-gpu (D2) 矩阵
│  ├─ genai-transcribe.py    # D2 单次转写（OpenVINO GenAI WhisperPipeline）
│  ├─ sample-utilization.ps1 # iGPU/NPU 利用率采集 (Invoke-WithUtil)
│  ├─ score.js               # CER（与 ADR-004 spike 逐字节一致）
│  └─ analyze.js             # 汇总 + 双红线判定 → summary.json
├─ models/                   # ggml q5_1 + encoder IR sidecar
├─ openvino-ir/              # D2 的 OpenVINO IR(INT8)
├─ bin/                      # cpu / openvino / vulkan / whisper.cpp 源码
├─ runtime/ov/               # OpenVINO Python venv
├─ results/  tmp/  logs/
```
