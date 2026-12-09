# Nova-1 Stage-1 教师蒸馏训练管线（Medium 12L / Lite 6L）

使用 **真实 `librime` 50 万词库候选难负例 + Stage-1 Beam 候选** 与 **校准 `Qwen3` 软标签（`[BOS, '\n']` + `180` 字上文 + `0.55 * eos_lp`）** 蒸馏下一代纯 CPU `< 10 ms` Stage-1 模型（不增加任何推理体积与延迟）。

## 流水线 4 步

### 0. 编译 C++ 采集与本地 Metal 教师打分工具
```bash
bash nova-lm/tools/distill/build.sh
```

### 1. 抽取防泄漏语料子句（强制过滤全部评测集）
```bash
python3 nova-lm/tools/distill/prepare_clauses.py \
  --input /path/to/corpus.txt \
  --out /tmp/distill/clauses.tsv \
  --charmap nova-lm/model/charmap.tsv \
  --word-readings nova-schema/nova_word_readings.txt \
  --exclude-eval .scratch/bench/eval/nova-eval-full.tsv .scratch/bench/eval/dedi.gold.tsv .scratch/bench/eval/lat.gold.tsv
```
（也支持 `--mmap-dir .scratch/bench/retrain/runs/data/mix2_valid --limit 200` 直接从已有二进制流抽样。）

### 2. 真实 `librime` 难负例采集（硬断言校验 `nova_rare.txt` / `nova_word_readings.txt`）
```bash
SS=build-release/Build/Products/Release/Squirrel.app/Contents/SharedSupport
nova-lm/tools/distill/bin/mine_librime_cands "$SS" /tmp/distill/ud /tmp/distill/clauses.tsv /tmp/distill/mined.jsonl --shard 0/1
```
大规模语料可按 `--shard 0/8` … `--shard 7/8` 并行后 `cat` 合并。

### 3. 候选扩池 + 难句筛选 + Qwen3 软标签打分
- **本机 Apple Silicon（GGUF Metal，免下载 HF 权重）**：
```bash
nova-lm/tools/distill/bin/score_teacher_gguf \
  "$SS" /path/to/qwen3-17b-reranker/model.gguf \
  build-release/Build/Products/Release/Squirrel.app/Contents/Frameworks/rime-plugins/nova-lm \
  /tmp/distill/mined.jsonl /tmp/distill/scored.jsonl \
  --max-cands 20 --beam 20 --max-margin 3.5 --easy-keep 0.10
```
- **云端 CUDA / H100 用更大教师（`Qwen/Qwen3-4B-Base` / `8B-Base`）重打 `sT`**：
```bash
python3 nova-lm/tools/distill/score_teacher_hf.py \
  --model Qwen/Qwen3-4B-Base --in /tmp/distill/scored.jsonl --out /tmp/distill/scored_4b.jsonl
```

### 4. 蒸馏训练与导出 Q8_0 GGUF
```bash
uv run --no-project --with torch --with transformers --with numpy --with safetensors \
  python -I nova-lm/tools/distill/train_distill.py \
  --init .scratch/bench/retrain/runs/ckpt/G136k/step_136000 \
  --distill-data /tmp/distill/scored.jsonl \
  --vocab .scratch/bench/retrain/runs/data/mix2_valid/vocab.txt \
  --anchor-data .scratch/bench/retrain/runs/data/mix2_valid \
  --out /tmp/distill/run_v2 --steps 5000 --kd-bs 32 --lr 2e-5

python3 nova-lm/tools/to_gguf.py /tmp/distill/run_v2/best /tmp/distill/nova1_v2_f32.gguf
# 量化为 Q8_0（可直接替换 nova_lm/gpt2.gguf 或打包为 Nova-1 Lite 插件）
llama-quantize /tmp/distill/nova1_v2_f32.gguf /tmp/distill/nova1_v2_q8.gguf Q8_0
```

### 5. 现代 GQA 字级底座（Char-Qwen3）+ 前瞻拼音条件（柱子 1 & 3）
将 `Qwen3-0.6B/1.7B-Base` 的 151k 词表裁剪为 ~8k 字对齐词表（`lm_head` 提速 `~19×`，保留 100% 预训练单字权重 + RoPE/GQA/SwiGLU），可选保留 12/16 层并启用前瞻拼音 `[PY_SEP]..[GEN_SEP]`：
```bash
python3 nova-lm/tools/distill/prune_char_qwen3.py \
  --src Qwen/Qwen3-0.6B-Base \
  --charmap nova-lm/model/charmap.tsv \
  --out /tmp/distill/char_qwen3_12l \
  --keep-layers 12 --pinyin-cond

uv run --no-project --with torch --with transformers --with numpy --with safetensors \
  python -I nova-lm/tools/distill/train_distill.py \
  --init /tmp/distill/char_qwen3_12l \
  --distill-data /tmp/distill/scored.jsonl \
  --vocab /tmp/distill/char_qwen3_12l/vocab.txt \
  --ctx-chars 180 --pinyin-cond \
  --out /tmp/distill/char_qwen3_kd --steps 10000 --kd-bs 32 --lr 3e-5
```

### 6. 句级路由 LoRA 领域专家槽（柱子 4）
针对各领域（`tech` / `chat` / `formal` / `medical` / `legal`）训练轻量 rank-16 LoRA 专家并打包为单个 `lora_bank.gguf`（在 `nova.schema.yaml` 填 `lora_bank: nova_lm/lora_bank.gguf` 自动按前台 App 与上下文整句路由，每句零批处理膨胀）：
```bash
uv run --no-project --with torch --with transformers --with numpy --with safetensors \
  python -I nova-lm/tools/distill/train_lora_bank.py \
  --init .scratch/bench/retrain/runs/ckpt/G136k/step_136000 \
  --vocab .scratch/bench/retrain/runs/data/mix2_valid/vocab.txt \
  --domain tech=/tmp/distill/tech_scored.jsonl \
  --domain chat=/tmp/distill/chat_scored.jsonl \
  --rank 16 --alpha 16 --steps 400 --out /tmp/distill/lora_bank.gguf
```
