// GPT-2 and Llama (GGUF) prefix-tree scorer on ggml's CPU backend.
//
// Every tree node is one token with one KV cell; a node attends to its ancestor chain only, so
// candidates that share a prefix share its computation. flush() runs, in one batch, only the nodes
// added since the last flush. Scores come from the parent's final hidden state:
// log p(tok | ancestors) = output[tok] . h(parent) - lse(parent).
#pragma once

#include <cstdlib>
#include <filesystem>
#ifndef _WIN32
#include <dlfcn.h>
#else
#include <windows.h>
#endif
#ifdef __APPLE__
#include <Accelerate/Accelerate.h>
#endif
#include <ggml-alloc.h>
#include <ggml-backend.h>
#include <ggml.h>
#include <gguf.h>

#include <algorithm>
#include <cstdint>
#include <cmath>
#include <map>
#include <stdexcept>
#include <utility>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace nova_lm {

struct Head {
  ggml_tensor *fc1 = nullptr, *fb1 = nullptr, *fc2 = nullptr, *fb2 = nullptr;
  int layer = 0, h = 0, nout = 0;
  bool ok = false;
};

class TreeLM {
 public:
  TreeLM() = default;
  TreeLM(const TreeLM &) = delete;
  TreeLM &operator=(const TreeLM &) = delete;

  ~TreeLM() {
    if (galloc_) ggml_gallocr_free(galloc_);
    for (auto *b : {kbuf_, wbuf_, rbuf_})
      if (b) ggml_backend_buffer_free(b);
    for (auto *c : {kctx_, wctx_, rctx_})
      if (c) ggml_free(c);
    if (be_) ggml_backend_free(be_);
  }

  // cap = number of KV cells (tree nodes, context included) kept at once.
  // backend_dir: where the ggml CPU backend libraries are (libggml-cpu-*.so); empty means
  // ggml's built-in search path.
  bool load(const std::string &path, int threads, int cap, const std::string &backend_dir = "", bool want_ent = false,
            bool want_seg = false, bool allow_repack = true) {
    if (be_ || threads <= 0 || cap <= 0) return false;
    // The CPU backend runs on libomp, whose workers busy-wait 200 ms after each parallel region by default.
    // In an input method that burns several cores after every key. 0 is slower (a graph wakes
    // the workers many times); 5 ms keeps them warm within one key: 400 typed sentences give
    // p50/p99 3.5/7.2 ms against 4.2/10.0 at 200 and 8.0/12.3 at 0. Read when libomp starts;
    // a setting already in the environment wins.
#ifndef _WIN32
    setenv("KMP_BLOCKTIME", "5", 0);
#endif
    load_cpu_backend(backend_dir);
    be_ = ggml_backend_init_by_type(GGML_BACKEND_DEVICE_TYPE_CPU, nullptr);
    if (!be_) return false;
    auto set_threads = (ggml_backend_set_n_threads_t)ggml_backend_reg_get_proc_address(
        ggml_backend_dev_backend_reg(ggml_backend_get_device(be_)), "ggml_backend_set_n_threads");
    if (set_threads) set_threads(be_, threads);
    // Matmul weights go to the CPU "repack" buffer (interleaved Q8_0 for the i8mm GEMM kernels),
    // everything else (embeddings for get_rows, norms, biases) to the plain buffer.
    ggml_backend_buffer_type_t repack = nullptr;
    ggml_backend_dev_t dev = ggml_backend_get_device(be_);
    auto reg = ggml_backend_dev_backend_reg(dev);
    if (auto fx = (ggml_backend_dev_get_extra_bufts_t)ggml_backend_reg_get_proc_address(
            reg, "ggml_backend_dev_get_extra_bufts"))
      for (auto *b = fx(dev); b && *b; b++)
        if (strstr(ggml_backend_buft_name(*b), "REPACK")) repack = *b;
    // ggml repacks Q8_0 only for ARM (NEON with i8mm or dotprod). On x86 a Q8_0 tensor in the repack buffer gets no
    // traits (extra == nullptr), and loading it or the first matmul then dereferences null. Use the buffer only where
    // ggml has a layout for the weights.
    if (!allow_repack) repack = nullptr;
    if (repack) {
      bool neon = false, i8mm_or_dot = false;
      if (auto gf = (ggml_backend_get_features_t)ggml_backend_reg_get_proc_address(reg, "ggml_backend_get_features"))
        for (auto *ft = gf(reg); ft && ft->name; ft++) {
          if (!strcmp(ft->name, "NEON")) neon = true;
          if (!strcmp(ft->name, "MATMUL_INT8") || !strcmp(ft->name, "DOTPROD")) i8mm_or_dot = true;
        }
      if (!(neon && i8mm_or_dot)) repack = nullptr;
    }

    ggml_context *meta = nullptr;
    gguf_init_params gp{true, &meta};
    gguf_context *g = gguf_init_from_file(path.c_str(), gp);
    if (!g) return false;
    auto u32 = [&](const char *k) {
      int64_t id = gguf_find_key(g, k);
      return id < 0 ? 0 : (int)gguf_get_val_u32(g, id);
    };
    int64_t ak = gguf_find_key(g, "general.architecture");
    arch_ = ak < 0 ? "" : gguf_get_val_str(g, ak);
    if (arch_ != "gpt2" && arch_ != "llama") { gguf_free(g); ggml_free(meta); return false; }
    auto key = [&](const char *suffix) { return arch_ + "." + suffix; };
    L_ = u32(key("block_count").c_str());
    D_ = u32(key("embedding_length").c_str());
    NH_ = u32(key("attention.head_count").c_str());
    NKV_ = arch_ == "llama" ? u32("llama.attention.head_count_kv") : NH_;
    if (!NKV_) NKV_ = NH_;
    npos_ = u32(key("context_length").c_str());
    auto f32 = [&](const char *k, float fallback) {
      int64_t id = gguf_find_key(g, k);
      return id < 0 ? fallback : gguf_get_val_f32(g, id);
    };
    rms_eps_ = f32("llama.attention.layer_norm_rms_epsilon", 1e-5f);
    rope_freq_base_ = f32("llama.rope.freq_base", 10000.f);
    int64_t tk = gguf_find_key(g, "tokenizer.ggml.tokens");
    if (L_ <= 0 || D_ <= 0 || NH_ <= 0 || NKV_ <= 0 || D_ % NH_ || NH_ % NKV_ ||
        (arch_ == "llama" && (npos_ <= 0 || (D_ / NH_) % 2)) || tk < 0) { gguf_free(g); ggml_free(meta); return false; }
    for (size_t i = 0, n = gguf_get_arr_n(g, tk); i < n; i++) tokens_.push_back(gguf_get_arr_str(g, tk, i));
    // Entity head (nova.ent.*) and segmentation head (nova.seg.*), see probs(); a file without one, or with one this
    // code does not know, just has no such head.
    bool ent_meta = false, seg_meta = false;
    {
      int64_t et = gguf_find_key(g, "nova.ent.tags");
      static const char *kTags[] = {"O", "B-PER", "I-PER", "B-LOC", "I-LOC"};
      ent_meta = et >= 0 && gguf_get_arr_n(g, et) == 5;
      for (int i = 0; ent_meta && i < 5; i++) ent_meta = !strcmp(gguf_get_arr_str(g, et, i), kTags[i]);
      ent_.layer = u32("nova.ent.layer");
      ent_.h = u32("nova.ent.hidden");
      ent_.nout = 5;
      ent_meta = ent_meta && u32("nova.ent.window") == 3;
      seg_.layer = u32("nova.seg.layer");
      seg_.h = u32("nova.seg.hidden");
      seg_.nout = 2;
      seg_meta = u32("nova.seg.window") == 3;
    }

    int64_t nt = gguf_get_n_tensors(g);
    ggml_init_params ip{ggml_tensor_overhead() * (nt + 1), nullptr, true};
    wctx_ = ggml_init(ip);
    rctx_ = ggml_init(ip);
    auto is_mm = [](const char *n) {
      for (const char *s : {"attn_qkv.weight", "attn_q.weight", "attn_k.weight", "attn_v.weight",
                            "attn_output.weight", "ffn_gate.weight", "ffn_up.weight", "ffn_down.weight"})
        if (strstr(n, s)) return true;
      return false;
    };
    // Validate the file's original tensors before replacing any group with a fused tensor.
    auto *embedding = ggml_get_tensor(meta, "token_embd.weight");
    V_ = embedding ? (int)embedding->ne[1] : 0;
    if (arch_ == "gpt2") {
      auto *positions = ggml_get_tensor(meta, "position_embd.weight");
      npos_ = positions ? (int)positions->ne[1] : 0;
    }
    if ((int)tokens_.size() != V_ || !validate_weights(meta)) { gguf_free(g); ggml_free(meta); return false; }
    struct Upload {
      ggml_tensor *tensor = nullptr, *tied = nullptr;
      std::vector<int64_t> parts;
    };
    std::vector<Upload> uploads;
    std::vector<bool> fused(nt, false);
    std::map<ggml_type, size_t> type_bytes;
    // GGUF stores contiguous rows. Concatenating rows preserves quantization blocks verbatim;
    // the fused tensor is uploaded once, which is also required by the CPU repack buffer.
    auto fuse = [&](const std::string &prefix, const char *name, std::initializer_list<const char *> suffixes) {
      std::vector<int64_t> parts;
      ggml_tensor *first = nullptr;
      int64_t rows = 0;
      for (const char *suffix : suffixes) {
        int64_t id = gguf_find_tensor(g, (prefix + suffix).c_str());
        if (id < 0) return;
        auto *t = ggml_get_tensor(meta, gguf_get_tensor_name(g, id));
        if (!ggml_is_contiguous(t) || (first && (t->type != first->type || t->ne[0] != first->ne[0] ||
                                               t->nb[1] != first->nb[1]))) return;
        first = first ? first : t;
        rows += t->ne[1];
        parts.push_back(id);
      }
      ggml_tensor probe = *first;
      probe.ne[1] = rows;
      probe.nb[2] = probe.nb[3] = rows * probe.nb[1];
      bool rp = can_repack_tensor(&probe, repack);
      auto *t = ggml_new_tensor_2d(rp ? rctx_ : wctx_, first->type, first->ne[0], rows);
      ggml_set_name(t, (prefix + name).c_str());
      if (rp) ++repacked_; else ++plain_;
      for (int64_t id : parts) {
        fused[id] = true;
        type_bytes[first->type] += ggml_nbytes(ggml_get_tensor(meta, gguf_get_tensor_name(g, id)));
      }
      uploads.push_back({t, nullptr, std::move(parts)});
    };
    if (arch_ == "llama") for (int l = 0; l < L_; ++l) {
      const std::string prefix = "blk." + std::to_string(l) + ".";
      fuse(prefix, "attn_qkv.weight", {"attn_q.weight", "attn_k.weight", "attn_v.weight"});
      fuse(prefix, "ffn_gate_up.weight", {"ffn_gate.weight", "ffn_up.weight"});
    }
    bool has_out = gguf_find_tensor(g, "output.weight") >= 0;
    for (int64_t i = 0; i < nt; i++) {
      if (fused[i]) continue;
      const char *n = gguf_get_tensor_name(g, i);
      ggml_tensor *src = ggml_get_tensor(meta, n);
      bool rp = is_mm(n) && can_repack_tensor(src, repack);
      ggml_tensor *t = ggml_dup_tensor(rp ? rctx_ : wctx_, src);
      if (rp) ++repacked_; else ++plain_;
      if (is_mm(n)) type_bytes[src->type] += ggml_nbytes(src);
      ggml_set_name(t, n);
      ggml_tensor *tied = nullptr;
      if (!has_out && !strcmp(n, "token_embd.weight") && can_repack_tensor(t, repack)) {
        // get_rows/logp need plain rows; a tied output can separately use repack.
        tied = ggml_dup_tensor(rctx_, t);
        ggml_set_name(tied, "output.weight");
        ++repacked_;
      }
      uploads.push_back({t, tied, {i}});
    }
    wbuf_ = ggml_backend_alloc_ctx_tensors(wctx_, be_);
    if (repacked_) rbuf_ = ggml_backend_alloc_ctx_tensors_from_buft(rctx_, repack);
    if (!wbuf_ || (repacked_ && !rbuf_)) { gguf_free(g); ggml_free(meta); return false; }
    // Final guard before any repack set_tensor can dereference tensor->extra.
    for (auto &d : uploads)
      if ((rbuf_ && d.tensor->buffer == rbuf_ && !d.tensor->extra) || (d.tied && !d.tied->extra)) {
        gguf_free(g); ggml_free(meta); return false;
      }
    weight_bytes_ = ggml_backend_buffer_get_size(wbuf_) + (rbuf_ ? ggml_backend_buffer_get_size(rbuf_) : 0);
    size_t dominant = 0;
    for (auto &entry : type_bytes) if (entry.second > dominant) {
      dominant = entry.second; quant_ = ggml_type_name(entry.first);
    }
    FILE *f = fopen(path.c_str(), "rb");
    bool ok = f != nullptr;
    std::vector<char> tmp;
    for (const auto &upload : uploads) {
      if (!ok) break;
      tmp.resize(ggml_nbytes(upload.tensor));
      size_t offset = 0;
      for (int64_t id : upload.parts) {
        size_t bytes = ggml_nbytes(ggml_get_tensor(meta, gguf_get_tensor_name(g, id)));
        ok = fseek(f, (long)(gguf_get_data_offset(g) + gguf_get_tensor_offset(g, id)), SEEK_SET) == 0 &&
             fread(tmp.data() + offset, 1, bytes, f) == bytes;
        if (!ok) break;
        offset += bytes;
      }
      if (!ok) break;
      ggml_backend_tensor_set(upload.tensor, tmp.data(), 0, tmp.size());
      if (upload.tied) ggml_backend_tensor_set(upload.tied, tmp.data(), 0, tmp.size());
    }
    if (f) fclose(f);
    gguf_free(g);
    ggml_free(meta);
    if (!ok) return false;
    wte_ = W("token_embd.weight");
    wpe_ = W("position_embd.weight");
    out_ = W("output.weight");
    if (!out_) out_ = wte_;
    score_out_ = has_out ? out_ : wte_;
    if (!wte_ || !out_ || (arch_ == "gpt2" && !wpe_)) return false;
    V_ = (int)wte_->ne[1];
    if (arch_ == "gpt2") npos_ = (int)wpe_->ne[1];
    output_norm_ = W("output_norm.weight");
    output_bias_ = W("output_norm.bias");
    layers_.resize(L_);
    for (int l = 0; l < L_; ++l) {
      auto &w = layers_[l];
      const std::string prefix = "blk." + std::to_string(l) + ".";
      auto get = [&](const char *suffix) { return W((prefix + suffix).c_str()); };
      w.attn_norm = get("attn_norm.weight");
      w.attn_bias = get("attn_norm.bias");
      w.qkv = get("attn_qkv.weight");
      w.qkv_bias = get("attn_qkv.bias");
      w.q = get("attn_q.weight"); w.k = get("attn_k.weight"); w.v = get("attn_v.weight");
      w.attn_out = get("attn_output.weight");
      w.attn_out_bias = get("attn_output.bias");
      w.ffn_norm = get("ffn_norm.weight");
      w.ffn_bias = get("ffn_norm.bias");
      w.gate_up = get("ffn_gate_up.weight"); w.gate = get("ffn_gate.weight");
      w.up = get("ffn_up.weight");
      w.up_bias = get("ffn_up.bias");
      w.down = get("ffn_down.weight");
      w.down_bias = get("ffn_down.bias");
    }
    ent_.ok = want_ent && ent_meta && bind(ent_, "ent");
    seg_.ok = want_seg && seg_meta && bind(seg_, "seg");
    // Both heads read the same node vector e: with the two at different layers, the segmentation head goes.
    if (ent_.ok && seg_.ok && seg_.layer != ent_.layer) seg_.ok = false;
    e_layer_ = ent_.ok ? ent_.layer : seg_.ok ? seg_.layer : 0;

    cap_ = cap;
    tv_.reserve(cap_);
    pv_.reserve(cap_);
    // Only 0 and -inf are needed; reserve once so mask construction never allocates in flush().
    mh_.reserve((size_t)cap_ * cap_);
    ggml_init_params kp{ggml_tensor_overhead() * (2 * L_ + 1), nullptr, true};
    kctx_ = ggml_init(kp);
    for (int l = 0; l < L_; l++) {
      kc_.push_back(ggml_new_tensor_2d(kctx_, GGML_TYPE_F16, NKV_ * (D_ / NH_), cap_));  // [kv_dim, cell]
      vc_.push_back(ggml_new_tensor_2d(kctx_, GGML_TYPE_F16, NKV_ * (D_ / NH_), cap_));
    }
    kbuf_ = ggml_backend_alloc_ctx_tensors(kctx_, be_);
    if (!kbuf_) return false;
    kv_bytes_ = ggml_backend_buffer_get_size(kbuf_);
    galloc_ = ggml_gallocr_new(ggml_backend_get_default_buffer_type(be_));
    meta_.resize(ggml_tensor_overhead() * 8192 + ggml_graph_overhead_custom(8192, false));
    row_.resize(D_);
    ebuf_.resize(V_);
    return true;
  }

  const std::string &arch() const { return arch_; }
  int n_layer() const { return L_; }
  int d_model() const { return D_; }
  int n_head() const { return NH_; }
  int n_kv_head() const { return NKV_; }
  int vocab_size() const { return V_; }
  int repacked_count() const { return repacked_; }
  int plain_count() const { return plain_; }
  size_t weight_bytes() const { return weight_bytes_; }
  size_t kv_bytes() const { return kv_bytes_; }
  const std::string &main_quant_type_name() const { return quant_; }
  static bool can_repack_type(ggml_type t) {
    return t == GGML_TYPE_Q4_0 || t == GGML_TYPE_Q4_K || t == GGML_TYPE_IQ4_XS || t == GGML_TYPE_Q8_0;
  }

  const std::vector<std::string> &tokens() const { return tokens_; }
  bool has_ent() const { return ent_.ok; }
  bool has_seg() const { return seg_.ok; }
  bool ent_probs(const std::vector<int> &chain, std::vector<float> *out) { return probs(ent_, 0, chain, out); }
  // Segmentation head: out[2 * k + 1] is the chance that a block starts at character k (trained for k >= 1).
  bool seg_probs(const std::vector<int> &chain, std::vector<float> *out) { return probs(seg_, 1, chain, out); }

  // A head (entity or segmentation). Per character k of a sentence (chain[k] = flushed node whose token is character k, so the
  // chain is the sentence's own prefixes): the residual stream after `nova.ent.layer` blocks, LayerNorm without
  // parameters, e_k; input [e_k, e_k+1, e_k+2, has k+1, has k+2] with a missing state 0; Linear -> GELU -> Linear;
  // softmax over the head's labels (entity: O, B-PER, I-PER, B-LOC, I-LOC; segmentation: no cut, cut). out[nout * k + t].
  // The first Linear splits by input block, so each node keeps W_j e (3 x hidden) the first time a head reads it
  // (proj[slot]) and a character costs three additions.
  bool probs(const Head &hd, int slot, const std::vector<int> &chain, std::vector<float> *out) {
    if (!hd.ok) return false;
    const int n = (int)chain.size(), H = hd.h, ld = 3 * D_ + 2, T = hd.nout;
    const float *W1 = (const float *)hd.fc1->data, *b1 = (const float *)hd.fb1->data;
    const float *W2 = (const float *)hd.fc2->data, *b2 = (const float *)hd.fb2->data;
    for (int c : chain) {
      Node &nd = nodes_[c];
      if ((int)nd.e.size() != D_) return false;
      std::vector<float> &proj = nd.proj[slot];
      if (!proj.empty()) continue;
      proj.resize(3 * H);
      for (int j = 0; j < 3; j++)
#ifdef __APPLE__
        cblas_sgemv(CblasRowMajor, CblasNoTrans, H, D_, 1.f, W1 + j * D_, ld, nd.e.data(), 1, 0.f, proj.data() + j * H, 1);
#else
        for (int r = 0; r < H; r++) {
          double acc = 0;
          const float *w = W1 + j * D_ + (size_t)r * ld;
          for (int k = 0; k < D_; k++) acc += (double)w[k] * nd.e[k];
          proj[j * H + r] = (float)acc;
        }
#endif
    }
    out->assign((size_t)n * T, 0.f);
    std::vector<float> pre(H);
    float lg[8];
    for (int k = 0; k < n; k++) {
      const float *p0 = nodes_[chain[k]].proj[slot].data();
      const float *p1 = k + 1 < n ? nodes_[chain[k + 1]].proj[slot].data() + H : nullptr;
      const float *p2 = k + 2 < n ? nodes_[chain[k + 2]].proj[slot].data() + 2 * H : nullptr;
      for (int r = 0; r < H; r++) {
        float v = b1[r] + p0[r];
        if (p1) v += p1[r] + W1[(size_t)r * ld + 3 * D_];
        if (p2) v += p2[r] + W1[(size_t)r * ld + 3 * D_ + 1];
        pre[r] = 0.5f * v * (1.f + std::erf(v * 0.70710678118654752f));
      }
      float mx = -INFINITY, sum = 0;
      for (int t = 0; t < T; t++) {
        lg[t] = b2[t];
        for (int r = 0; r < H; r++) lg[t] += W2[(size_t)t * H + r] * pre[r];
        mx = std::max(mx, lg[t]);
      }
      for (int t = 0; t < T; t++) sum += (lg[t] = std::exp(lg[t] - mx));
      for (int t = 0; t < T; t++) (*out)[(size_t)T * k + t] = lg[t] / sum;
    }
    return true;
  }
  int size() const { return (int)nodes_.size(); }
  int max_pos() const { return npos_; }

  // Drop every node from `keep` on (their KV cells are reused).
  void truncate(int keep) {
    if (keep < 0 || keep > size()) throw std::out_of_range("truncate keep");
    nodes_.resize(keep);
    if (done_ > keep) done_ = keep;
  }

  // parent < 0 starts a root. Returns the node id, or -1 when the tree is full.
  int add(int parent, int tok) {
    if ((int)nodes_.size() >= cap_ || parent >= size() || tok < 0 || tok >= V_) return -1;
    int pos = parent < 0 ? 0 : nodes_[parent].pos + 1;
    if (pos >= npos_) return -1;
    nodes_.push_back({parent, pos, tok, 0.f, {}, {}, {}});
    return (int)nodes_.size() - 1;
  }

  // log p(tok | node and its ancestors). The node must be flushed.
  float logp(int node, int tok) {
    if (node < 0 || node >= done_ || tok < 0 || tok >= V_) throw std::out_of_range("logp node/token");
    const Node &p = nodes_[node];
    const char *src = (const char *)score_out_->data + (size_t)tok * score_out_->nb[1];
    if (score_out_->type == GGML_TYPE_F32) memcpy(row_.data(), src, D_ * sizeof(float));
    else ggml_get_type_traits(score_out_->type)->to_float(src, row_.data(), D_);
    float s;
#ifdef __APPLE__
    vDSP_dotpr(row_.data(), 1, p.h.data(), 1, &s, D_);
#else
    double acc = 0;
    for (int k = 0; k < D_; k++) acc += (double)row_[k] * p.h[k];
    s = (float)acc;
#endif
    return s - p.lse;
  }

  // Run all nodes added since the last flush.
  void flush() {
    int c0 = done_, n = (int)nodes_.size() - c0, nkv = (int)nodes_.size();
    if (n <= 0) return;
    ggml_init_params cp{meta_.size(), meta_.data(), true};
    ggml_context *ctx = ggml_init(cp);
    ggml_cgraph *gf = ggml_new_graph_custom(ctx, 8192, false);
    ggml_tensor *tok = ggml_new_tensor_1d(ctx, GGML_TYPE_I32, n), *pos = ggml_new_tensor_1d(ctx, GGML_TYPE_I32, n);
    ggml_tensor *mask = ggml_new_tensor_2d(ctx, GGML_TYPE_F16, nkv, n);
    ggml_set_input(tok);
    ggml_set_input(pos);
    ggml_set_input(mask);
    const int hd = D_ / NH_;
    ggml_tensor *x = ggml_get_rows(ctx, wte_, tok);
    if (arch_ == "gpt2") x = ggml_add(ctx, x, ggml_get_rows(ctx, wpe_, pos));
    ggml_tensor *ent_x = nullptr;
    for (int l = 0; l < L_; l++) {
      const auto &w = layers_[l];
      if (arch_ == "llama") {
        const int kv_dim = NKV_ * hd;
        ggml_tensor *h = ggml_mul(ctx, ggml_rms_norm(ctx, x, rms_eps_), w.attn_norm);
        auto rope = [&](ggml_tensor *t) {
          return ggml_rope_ext(ctx, t, pos, nullptr, hd, GGML_ROPE_TYPE_NEOX, npos_,
                               rope_freq_base_, 1.f, 0.f, 1.f, 0.f, 0.f);
        };
        ggml_tensor *q, *k, *v;
        if (w.qkv) {
          auto *qkv = ggml_mul_mat(ctx, w.qkv, h);
          // RoPE reads the token stride from nb[2] and produces a contiguous result.
          q = rope(ggml_view_3d(ctx, qkv, hd, NH_, n, hd * sizeof(float), qkv->nb[1], 0));
          k = rope(ggml_view_3d(ctx, qkv, hd, NKV_, n, hd * sizeof(float), qkv->nb[1], D_ * sizeof(float)));
          v = ggml_view_2d(ctx, qkv, kv_dim, n, qkv->nb[1], (D_ + kv_dim) * sizeof(float));
        } else {
          q = rope(ggml_reshape_3d(ctx, ggml_mul_mat(ctx, w.q, h), hd, NH_, n));
          k = rope(ggml_reshape_3d(ctx, ggml_mul_mat(ctx, w.k, h), hd, NKV_, n));
          v = ggml_mul_mat(ctx, w.v, h);
        }
        q = ggml_permute(ctx, q, 0, 2, 1, 3);
        k = ggml_reshape_2d(ctx, k, kv_dim, n);
        ggml_build_forward_expand(gf, ggml_cpy(ctx, k, ggml_view_2d(ctx, kc_[l], kv_dim, n, kc_[l]->nb[1], c0 * kc_[l]->nb[1])));
        ggml_build_forward_expand(gf, ggml_cpy(ctx, v, ggml_view_2d(ctx, vc_[l], kv_dim, n, vc_[l]->nb[1], c0 * vc_[l]->nb[1])));
        ggml_tensor *K = ggml_view_3d(ctx, kc_[l], hd, nkv, NKV_, kc_[l]->nb[1], hd * kc_[l]->nb[0], 0);
        ggml_tensor *Vv = ggml_view_3d(ctx, vc_[l], hd, nkv, NKV_, vc_[l]->nb[1], hd * vc_[l]->nb[0], 0);
        ggml_tensor *a = ggml_flash_attn_ext(ctx, q, K, Vv, mask, 1.f / std::sqrt((float)hd), 0.f, 0.f);
        a = ggml_mul_mat(ctx, w.attn_out, ggml_reshape_2d(ctx, a, D_, n));
        x = ggml_add(ctx, x, a);
        h = ggml_mul(ctx, ggml_rms_norm(ctx, x, rms_eps_), w.ffn_norm);
        // ggml_swiglu([gate | up]) = silu(gate) * up, in both supported ggml builds.
        ggml_tensor *gated = w.gate_up ? ggml_swiglu(ctx, ggml_mul_mat(ctx, w.gate_up, h)) :
            ggml_swiglu_split(ctx, ggml_mul_mat(ctx, w.gate, h), ggml_mul_mat(ctx, w.up, h));
        h = ggml_mul_mat(ctx, w.down, gated);
        x = ggml_add(ctx, x, h);
      } else {
        ggml_tensor *h = ggml_norm(ctx, x, 1e-5f);
        h = ggml_add(ctx, ggml_mul(ctx, h, w.attn_norm), w.attn_bias);
        ggml_tensor *qkv = ggml_add(ctx, ggml_mul_mat(ctx, w.qkv, h), w.qkv_bias);
        ggml_tensor *k = ggml_view_2d(ctx, qkv, D_, n, qkv->nb[1], D_ * sizeof(float));
        ggml_tensor *v = ggml_view_2d(ctx, qkv, D_, n, qkv->nb[1], 2 * D_ * sizeof(float));
        ggml_build_forward_expand(gf, ggml_cpy(ctx, k, ggml_view_2d(ctx, kc_[l], D_, n, kc_[l]->nb[1], c0 * kc_[l]->nb[1])));
        ggml_build_forward_expand(gf, ggml_cpy(ctx, v, ggml_view_2d(ctx, vc_[l], D_, n, vc_[l]->nb[1], c0 * vc_[l]->nb[1])));
        ggml_tensor *q = ggml_permute(ctx, ggml_view_3d(ctx, qkv, hd, NH_, n, hd * sizeof(float), qkv->nb[1], 0), 0, 2, 1, 3);
        ggml_tensor *K = ggml_view_3d(ctx, kc_[l], hd, nkv, NH_, kc_[l]->nb[1], hd * kc_[l]->nb[0], 0);
        ggml_tensor *Vv = ggml_view_3d(ctx, vc_[l], hd, nkv, NH_, vc_[l]->nb[1], hd * vc_[l]->nb[0], 0);
        // CPU flash attention skips -inf mask cells, so cost follows the ancestor chain, not the tree size.
        ggml_tensor *a = ggml_flash_attn_ext(ctx, q, K, Vv, mask, 1.f / std::sqrt((float)hd), 0.f, 0.f);
        a = ggml_reshape_2d(ctx, a, D_, n);
        a = ggml_add(ctx, ggml_mul_mat(ctx, w.attn_out, a), w.attn_out_bias);
        x = ggml_add(ctx, x, a);
        h = ggml_norm(ctx, x, 1e-5f);
        h = ggml_add(ctx, ggml_mul(ctx, h, w.ffn_norm), w.ffn_bias);
        h = ggml_gelu(ctx, ggml_add(ctx, ggml_mul_mat(ctx, w.up, h), w.up_bias));
        h = ggml_add(ctx, ggml_mul_mat(ctx, w.down, h), w.down_bias);
        x = ggml_add(ctx, x, h);
      }
      if (e_layer_ && l + 1 == e_layer_) {
        ent_x = ggml_norm(ctx, x, 1e-5f);  // F.layer_norm(h, (768,)): no weight, no bias
        ggml_set_output(ent_x);
      }
    }
    if (arch_ == "llama") x = ggml_mul(ctx, ggml_rms_norm(ctx, x, rms_eps_), output_norm_);
    else {
      x = ggml_norm(ctx, x, 1e-5f);
      x = ggml_add(ctx, ggml_mul(ctx, x, output_norm_), output_bias_);
    }
    ggml_tensor *logits = ggml_mul_mat(ctx, out_, x);
    ggml_set_output(x);
    ggml_set_output(logits);
    ggml_build_forward_expand(gf, x);
    ggml_build_forward_expand(gf, logits);
    if (ent_x) ggml_build_forward_expand(gf, ent_x);
    if (!ggml_gallocr_alloc_graph(galloc_, gf)) {
      ggml_free(ctx); throw std::runtime_error("graph allocation failed");
    }

    tv_.resize(n);
    pv_.resize(n);
    mh_.resize((size_t)nkv * n);
    std::fill(mh_.begin(), mh_.end(), ggml_fp32_to_fp16(-INFINITY));
    for (int r = 0; r < n; r++) {
      tv_[r] = nodes_[c0 + r].tok;
      pv_[r] = nodes_[c0 + r].pos;
      for (int c = c0 + r; c >= 0; c = nodes_[c].parent) mh_[(size_t)r * nkv + c] = 0;
    }
    ggml_backend_tensor_set(tok, tv_.data(), 0, n * sizeof(int32_t));
    ggml_backend_tensor_set(pos, pv_.data(), 0, n * sizeof(int32_t));
    ggml_backend_tensor_set(mask, mh_.data(), 0, mh_.size() * sizeof(ggml_fp16_t));
    if (ggml_backend_graph_compute(be_, gf) != GGML_STATUS_SUCCESS) {
      ggml_free(ctx); throw std::runtime_error("graph compute failed");
    }

    const float *hx = (const float *)x->data, *lg = (const float *)logits->data;
    for (int r = 0; r < n; r++) {
      Node &nd = nodes_[c0 + r];
      nd.h.assign(hx + (size_t)r * D_, hx + (size_t)(r + 1) * D_);
      if (ent_x) {
        const float *ex = (const float *)ent_x->data;
        nd.e.assign(ex + (size_t)r * D_, ex + (size_t)(r + 1) * D_);
      }
      const float *row = lg + (size_t)r * V_;
      float mx, sum, neg;
#ifdef __APPLE__
      vDSP_maxv(row, 1, &mx, V_);
      neg = -mx;
      vDSP_vsadd(row, 1, &neg, ebuf_.data(), 1, V_);
      int nv = V_;
      vvexpf(ebuf_.data(), ebuf_.data(), &nv);
      vDSP_sve(ebuf_.data(), 1, &sum, V_);
#else
      mx = row[0];
      for (int k = 1; k < V_; k++) mx = std::max(mx, row[k]);
      neg = -mx;
      double acc = 0;
      for (int k = 0; k < V_; k++) {
        ebuf_[k] = std::exp(row[k] + neg);
        acc += ebuf_[k];
      }
      sum = (float)acc;
#endif
      nd.lse = mx + std::log(sum);
    }
    ggml_free(ctx);
    done_ = nkv;
  }

 private:
  static void load_cpu_backend(const std::string &backend_dir) {
    if (ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU)) return;
    namespace fs = std::filesystem;
    std::vector<fs::path> dirs;
    if (!backend_dir.empty()) dirs.emplace_back(backend_dir);
    else {
#ifndef _WIN32
      Dl_info info{};
      if (dladdr(reinterpret_cast<void *>(&ggml_backend_load), &info) && info.dli_fname) {
        auto lib = fs::path(info.dli_fname).parent_path();
        dirs.push_back(lib);
        dirs.push_back(lib / "../libexec");  // Homebrew's CPU variants
      }
#endif
      std::error_code ec;
      auto cwd = fs::current_path(ec);
      if (!ec) dirs.push_back(cwd);
    }
    fs::path best, base;
    int best_score = 0;
    // Match ggml's runtime CPU scoring, retaining only the best compatible DSO.
    // Loading every CPU variant would register multiple devices in directory order.
    for (const auto &dir : dirs) {
      std::error_code ec;
      fs::directory_iterator it(dir, ec), end;
      for (; !ec && it != end; it.increment(ec)) {
        const auto path = it->path();
        const auto name = path.stem().string(), ext = path.extension().string();
        if ((name != "libggml-cpu" && name != "ggml-cpu" && name.find("libggml-cpu-") != 0 &&
             name.find("ggml-cpu-") != 0) || (ext != ".so" && ext != ".dylib" && ext != ".dll")) continue;
        if (name == "libggml-cpu" || name == "ggml-cpu") { if (base.empty()) base = path; continue; }
#ifndef _WIN32
        void *handle = dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
        auto score = handle ? reinterpret_cast<int (*)()>(dlsym(handle, "ggml_backend_score")) : nullptr;
#else
        auto handle = LoadLibraryW(path.c_str());
        auto score = handle ? reinterpret_cast<int (*)()>(GetProcAddress(handle, "ggml_backend_score")) : nullptr;
#endif
        if (score) {
          int value = score();
          if (value > best_score) { best_score = value; best = path; }
        }
#ifndef _WIN32
        if (handle) dlclose(handle);
#else
        if (handle) FreeLibrary(handle);
#endif
      }
    }
    if (!best.empty()) ggml_backend_load(best.string().c_str());
    else if (!base.empty()) ggml_backend_load(base.string().c_str());
    else if (backend_dir.empty()) {
#ifdef _WIN32
      ggml_backend_load("ggml-cpu.dll");
#else
      ggml_backend_load("libggml-cpu.so");
#endif
    }
  }

  static bool can_repack_tensor(const ggml_tensor *src, ggml_backend_buffer_type_t buft) {
    if (!buft || !can_repack_type(src->type)) return false;
    // The allowlist alone is insufficient: support also depends on shape and backend build.
    // Probe init_tensor without uploading data; a null extra must stay in the plain buffer.
    auto probe_buf = ggml_backend_buft_alloc_buffer(buft, 64);
    if (!probe_buf) return false;
    ggml_tensor probe = *src;
    probe.extra = nullptr;
    const bool ok = ggml_backend_buffer_init_tensor(probe_buf, &probe) == GGML_STATUS_SUCCESS && probe.extra;
    ggml_backend_buffer_free(probe_buf);
    return ok;
  }

  bool validate_weights(ggml_context *meta) const {
    auto get = [&](const char *name) { return ggml_get_tensor(meta, name); };
    auto *output = get("output.weight");
    if (!output) output = get("token_embd.weight");
    auto shape = [&](const std::string &name, int64_t a, int64_t b = 1) {
      auto *t = get(name.c_str());
      return t && t->ne[0] == a && t->ne[1] == b && t->ne[2] == 1 && t->ne[3] == 1;
    };
    if (!shape("token_embd.weight", D_, V_) || !output || output->ne[0] != D_ || output->ne[1] != V_ ||
        !shape("output_norm.weight", D_)) return false;
    if (arch_ == "gpt2" && (!shape("position_embd.weight", D_, npos_) || !shape("output_norm.bias", D_))) return false;
    const int kd = NKV_ * (D_ / NH_);
    for (int l = 0; l < L_; ++l) {
      std::string p = "blk." + std::to_string(l) + ".";
      for (auto s : {"attn_norm", "ffn_norm"}) {
        if (!shape(p + s + ".weight", D_)) return false;
        if (arch_ == "gpt2" && !shape(p + s + ".bias", D_)) return false;
      }
      auto *up = get((p + "ffn_up.weight").c_str());
      if (!up || !shape(p + "ffn_up.weight", D_, up->ne[1]) ||
          !shape(p + "ffn_down.weight", up->ne[1], D_) || !shape(p + "attn_output.weight", D_, D_)) return false;
      if (arch_ == "llama") {
        if (!shape(p + "attn_q.weight", D_, D_) || !shape(p + "attn_k.weight", D_, kd) ||
            !shape(p + "attn_v.weight", D_, kd) || !shape(p + "ffn_gate.weight", D_, up->ne[1])) return false;
      } else {
        if (!shape(p + "attn_qkv.weight", D_, 3 * D_) || !shape(p + "attn_qkv.bias", 3 * D_) ||
            !shape(p + "attn_output.bias", D_) || !shape(p + "ffn_up.bias", up->ne[1]) ||
            !shape(p + "ffn_down.bias", D_)) return false;
      }
    }
    return true;
  }

  ggml_tensor *W(const char *n) const {
    ggml_tensor *t = ggml_get_tensor(rctx_, n);
    return t ? t : ggml_get_tensor(wctx_, n);
  }

  struct LayerWeights {
    ggml_tensor *attn_norm = nullptr;
    ggml_tensor *attn_bias = nullptr;
    ggml_tensor *qkv = nullptr;
    ggml_tensor *qkv_bias = nullptr;
    ggml_tensor *q = nullptr, *k = nullptr, *v = nullptr;
    ggml_tensor *attn_out = nullptr;
    ggml_tensor *attn_out_bias = nullptr;
    ggml_tensor *ffn_norm = nullptr;
    ggml_tensor *ffn_bias = nullptr;
    ggml_tensor *gate_up = nullptr, *gate = nullptr;
    ggml_tensor *up = nullptr;
    ggml_tensor *up_bias = nullptr;
    ggml_tensor *down = nullptr;
    ggml_tensor *down_bias = nullptr;
  };
  struct Node {
    int parent, pos, tok;
    float lse;
    std::vector<float> h;
    std::vector<float> e;        // heads: layer-norm'd residual stream after e_layer_ blocks
    std::vector<float> proj[2];  // its three projections per head (0 entity, 1 segmentation), lazy
  };
  // Tensors fc1.w [hidden, 3D+2], fc1.bias, fc2.w [nout, hidden], fc2.bias, all F32.
  bool bind(Head &hd, const char *pre) {
    char nm[32];
    auto get = [&](const char *s) { snprintf(nm, sizeof nm, "%s.%s", pre, s); return W(nm); };
    hd.fc1 = get("fc1.w"); hd.fb1 = get("fc1.bias"); hd.fc2 = get("fc2.w"); hd.fb2 = get("fc2.bias");
    return hd.fc1 && hd.fb1 && hd.fc2 && hd.fb2 && hd.layer >= 1 && hd.layer < L_ && hd.h > 0 && hd.nout <= 8 &&
           hd.fc1->type == GGML_TYPE_F32 && hd.fc2->type == GGML_TYPE_F32 && hd.fb1->type == GGML_TYPE_F32 &&
           hd.fb2->type == GGML_TYPE_F32 && hd.fc1->ne[0] == 3 * D_ + 2 && hd.fc1->ne[1] == hd.h &&
           hd.fc2->ne[0] == hd.h && hd.fc2->ne[1] == hd.nout && hd.fb1->ne[0] == hd.h && hd.fb2->ne[0] == hd.nout;
  }
  int L_ = 0, D_ = 0, NH_ = 0, NKV_ = 0, V_ = 0, npos_ = 0, cap_ = 0, done_ = 0;
  std::string arch_, quant_ = "unknown";
  float rms_eps_ = 1e-5f, rope_freq_base_ = 10000.f;
  int repacked_ = 0, plain_ = 0;
  size_t weight_bytes_ = 0, kv_bytes_ = 0;
  ggml_backend_t be_ = nullptr;
  ggml_context *wctx_ = nullptr, *rctx_ = nullptr, *kctx_ = nullptr;
  ggml_backend_buffer_t wbuf_ = nullptr, rbuf_ = nullptr, kbuf_ = nullptr;
  ggml_gallocr_t galloc_ = nullptr;
  ggml_tensor *wte_ = nullptr, *wpe_ = nullptr, *out_ = nullptr, *score_out_ = nullptr;
  ggml_tensor *output_norm_ = nullptr, *output_bias_ = nullptr;
  std::vector<LayerWeights> layers_;
  std::vector<int32_t> tv_, pv_;
  std::vector<ggml_fp16_t> mh_;
  Head ent_, seg_;
  int e_layer_ = 0;  // layer whose residual stream nodes keep for the heads; 0 = none
  std::vector<ggml_tensor *> kc_, vc_;
  std::vector<Node> nodes_;
  std::vector<std::string> tokens_;
  std::vector<char> meta_;
  std::vector<float> row_, ebuf_;
};

}  // namespace nova_lm
