#!/usr/bin/env python3
"""
spike-intel / genai-transcribe.py  —  D2: OpenVINO GenAI 全流水线 Whisper

把一个 16kHz 单声道 WAV 用 openvino_genai.WhisperPipeline 转写，device 可选
NPU / GPU(iGPU) / CPU。encoder+decoder 全在 OpenVINO 上（区别于 D1 只加速
encoder）。先 warmup 一次再计时，输出 warm compute 延迟，口径对齐 whisper.cpp
栈的 "total - load"（模型已加载的单段推理时间）。

输出: 一行 JSON  {"computeMs": <int>, "loadMs": <int>, "device": "<NPU|GPU|CPU>",
                  "text": "<transcript>", "audioSec": <float>}
用法:
  python genai-transcribe.py --model <ir_dir> --device NPU --audio <wav> [--warmup 1]
依赖: openvino-genai==2025.0.*, librosa, soundfile (见 download.ps1 venv)
"""
import argparse, json, sys, time

def load_audio(path):
    import librosa
    # 16kHz 单声道 float32 —— 与 whisper.cpp 喂的同采样率
    speech, sr = librosa.load(path, sr=16000, mono=True)
    return speech, len(speech) / 16000.0

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--model', required=True, help='OpenVINO IR 目录(含 openvino_encoder_model.xml)')
    ap.add_argument('--device', default='NPU', choices=['NPU', 'GPU', 'CPU'])
    ap.add_argument('--audio', required=True)
    ap.add_argument('--language', default='<|ja|>')
    ap.add_argument('--warmup', type=int, default=1)
    args = ap.parse_args()

    import openvino_genai as ov_genai

    speech, audio_sec = load_audio(args.audio)

    # ---- 模型加载（计入 loadMs，但不计入 computeMs）----
    t0 = time.perf_counter()
    try:
        pipe = ov_genai.WhisperPipeline(args.model, args.device)
    except Exception as e:
        # NPU 常见坑: STATIC_PIPELINE / stateful 导出 / 驱动版本。原样抛给上层记录，不吞。
        print(json.dumps({"error": f"{type(e).__name__}: {e}", "device": args.device}), flush=True)
        sys.exit(2)
    load_ms = round((time.perf_counter() - t0) * 1000)

    gen_kwargs = dict(language=args.language, task="transcribe")

    # ---- warmup（丢弃）：付一次 NPU/iGPU kernel 编译 ----
    for _ in range(max(0, args.warmup)):
        try:
            pipe.generate(speech, **gen_kwargs)
        except TypeError:
            # 老接口不接受 language/task kwargs 时退化为纯转写
            gen_kwargs = {}
            pipe.generate(speech)

    # ---- 计时（warm）----
    t1 = time.perf_counter()
    result = pipe.generate(speech, **gen_kwargs)
    compute_ms = round((time.perf_counter() - t1) * 1000)

    text = str(result).strip()
    print(json.dumps({
        "computeMs": compute_ms, "loadMs": load_ms, "device": args.device,
        "audioSec": round(audio_sec, 3), "text": text
    }, ensure_ascii=False), flush=True)

if __name__ == '__main__':
    main()
