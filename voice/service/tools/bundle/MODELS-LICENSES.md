# Speech models used by Kitestring's local dictation

The models are not part of the App. Kitestring for Mac downloads them from Hugging Face when you
turn on local dictation, checks each file against a fixed SHA-256, and keeps them in
~/Library/Application Support/Kitestring/Dictation/models on your Mac.

| Model | From | License |
|---|---|---|
| Whisper large-v3-turbo, ggml format (`ggml-large-v3-turbo.bin`) | OpenAI Whisper, converted by the whisper.cpp project; huggingface.co/ggerganov/whisper.cpp | MIT (OpenAI Whisper); whisper.cpp MIT |
| Whisper large-v3-turbo encoder for CoreML (`ggml-large-v3-turbo-encoder.mlmodelc`) | huggingface.co/ggerganov/whisper.cpp | MIT |
| Qwen3-ASR 0.6B, int8 ONNX (`sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25`) | Qwen team (github.com/QwenLM/Qwen3-ASR), ONNX export by github.com/Wasser1462/Qwen3-ASR-onnx, packaged by the sherpa-onnx project (github.com/k2-fsa/sherpa-onnx); downloaded from huggingface.co/csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25 | Apache License 2.0 |

Full license texts: MIT — https://opensource.org/license/mit ; Apache License 2.0 —
https://www.apache.org/licenses/LICENSE-2.0
