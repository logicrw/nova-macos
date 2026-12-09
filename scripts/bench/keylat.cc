// Per-key latency probe: times what the host waits for on each key
// (process_key, then get_commit + get_status + get_context as SquirrelInputController.rimeUpdate does).
// Usage: keylat <shared_dir> <user_dir> <eval.tsv> <max_rows> <inter_key_ms> <end: commit|clear|esc|bs|space> <out.tsv> [cand_out.tsv]
// KEYLAT_SOAK=1: long-uptime soak. No per-row model reset or injected context (context grows from what is committed),
// and the eval file is replayed from the top again until max_rows rows have been typed.
// Reads only the zrm and context columns of the eval file.
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <vector>
#include <pthread.h>
#include <pthread/qos.h>
#include <mach/mach.h>
#include "librime/src/rime_api.h"

using clk = std::chrono::steady_clock;
static double ms(clk::time_point a, clk::time_point b) { return std::chrono::duration<double, std::milli>(b - a).count(); }

static double footprint_mb() {
  task_vm_info_data_t vm; mach_msg_type_number_t c = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &c) != KERN_SUCCESS) return -1;
  return vm.phys_footprint / 1048576.0;
}
static int split_tab(char *line, char **f, int maxf) {
  int n = 0; f[n++] = line;
  for (char *c = line; *c && n < maxf; c++) if (*c == '\t') { *c = 0; f[n++] = c + 1; }
  return n;
}
static int find_col(char **hdr, int n, const char *name) {
  for (int i = 0; i < n; i++) if (!strcmp(hdr[i], name)) return i;
  fprintf(stderr, "missing column %s\n", name); exit(1);
}
static std::string tail_utf8(const char *s, size_t max_chars) {
  if (!s || !*s) return "-";
  std::vector<size_t> st; size_t len = strlen(s);
  for (size_t i = 0; i < len;) { st.push_back(i); unsigned char b = (unsigned char)s[i]; i += (b < 0x80) ? 1 : (b < 0xE0) ? 2 : (b < 0xF0) ? 3 : 4; }
  if (st.size() <= max_chars) return std::string(s);
  return std::string("\x1e") + (s + st[st.size() - max_chars]);
}

int main(int argc, char **argv) {
  if (argc < 8) return 2;
  if (getenv("KEYLAT_QOS")) pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
  const char *shared_dir = argv[1], *user_dir = argv[2], *eval_path = argv[3];
  int max_rows = atoi(argv[4]), inter = atoi(argv[5]);
  std::string end = argv[6];
  FILE *out = fopen(argv[7], "w");
  FILE *cand = argc > 8 ? fopen(argv[8], "w") : nullptr;
  FILE *in = fopen(eval_path, "r");
  if (!in || !out) return 1;
  static char hline[4096], line[1 << 16];
  char *hdr[16], *fld[16];
  if (!fgets(hline, sizeof hline, in)) return 1;
  hline[strcspn(hline, "\r\n")] = 0;
  int nh = split_tab(hline, hdr, 16);
  int c_id = find_col(hdr, nh, "id"), c_keys = find_col(hdr, nh, "zrm"), c_ctx = find_col(hdr, nh, "context");

  RimeApi *api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = shared_dir; traits.user_data_dir = user_dir;
  traits.app_name = "rime.nova-keylat"; traits.log_dir = ""; traits.min_log_level = 2;
  api->setup(&traits); api->initialize(&traits);
  if (api->start_maintenance(true)) api->join_maintenance_thread();
  RimeSessionId s = api->create_session();
  if (!s || !api->select_schema(s, "nova")) { fprintf(stderr, "no schema\n"); return 1; }
  // KEYLAT_PROPS="name=value;name=value": session properties set before typing (e.g. nova_sp_mixed=1).
  if (const char *props = getenv("KEYLAT_PROPS")) {
    std::string all = props;
    size_t at = 0;
    while (at <= all.size()) {
      size_t end = all.find(';', at);
      if (end == std::string::npos) end = all.size();
      std::string kv = all.substr(at, end - at);
      size_t eq = kv.find('=');
      if (eq != std::string::npos) api->set_property(s, kv.substr(0, eq).c_str(), kv.substr(eq + 1).c_str());
      at = end + 1;
    }
  }
  // KEYLAT_OPTIONS="zrm;..." : options switched on before typing, as the front end does for the chosen layout.
  if (const char *opts = getenv("KEYLAT_OPTIONS")) {
    std::string all = opts;
    size_t at = 0;
    while (at <= all.size()) {
      size_t end = all.find(';', at);
      if (end == std::string::npos) end = all.size();
      if (end > at) api->set_option(s, all.substr(at, end - at).c_str(), True);
      at = end + 1;
    }
  }
  const bool wait_lm = !getenv("KEYLAT_NOLM");
  const bool spin = getenv("KEYLAT_SPIN") != nullptr;
  // KEYLAT_WARM=<ms>: untimed busy work on the calling thread right before each process_key (after the inter-key gap).
  const double warm_ms = getenv("KEYLAT_WARM") ? atof(getenv("KEYLAT_WARM")) : 0;
  if (wait_lm) {
    char r1[16] = {0};
    for (int i = 0; i < 600; ++i) {
      api->clear_composition(s); api->process_key(s, 'n', 0); api->process_key(s, 'i', 0);
      api->get_property(s, "nova_lm_ready", r1, sizeof r1);
      if (!strcmp(r1, "1")) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    if (strcmp(r1, "1")) { fprintf(stderr, "FATAL: nova_lm not ready\n"); return 1; }
    api->clear_composition(s);
  }
  // <out>.end: per row, the time of the row-ending action (commit / Esc / backspaces) and the process footprint after it.
  FILE *endf = fopen((std::string(argv[7]) + ".end").c_str(), "w");
  fprintf(endf, "row\tnkeys\tend_ms\tend_max_key_ms\tfootprint_mb\n");
  fprintf(out, "row\tkidx\tnkeys\tpk\tcommit\tstatus\tctx\tlm\tpull\n");
  int rows = 0;
  const bool soak = getenv("KEYLAT_SOAK") != nullptr;
  while (rows < max_rows) {
    if (!fgets(line, sizeof line, in)) {
      if (!soak) break;
      rewind(in);
      if (!fgets(line, sizeof line, in)) break;  // header
      continue;
    }
    line[strcspn(line, "\r\n")] = 0;
    if (!*line) continue;
    int n = split_tab(line, fld, 16);
    if (n < nh) continue;
    ++rows;
    if (!soak) {
      api->set_property(s, "nova_lm_reset", "1");
      api->set_property(s, "nova_lm_surrounding", tail_utf8(fld[c_ctx], 200).c_str());
    }
    int nkeys = (int)strlen(fld[c_keys]), kidx = 0;
    for (const char *c = fld[c_keys]; *c; ++c, ++kidx) {
      if (kidx > 0 && inter > 0) {
        if (spin) { auto e = clk::now() + std::chrono::milliseconds(inter); while (clk::now() < e) {} }
        else std::this_thread::sleep_for(std::chrono::milliseconds(inter));
      }
      api->set_property(s, "nova_lm", "");
      if (warm_ms > 0) { auto e = clk::now() + std::chrono::microseconds((long)(warm_ms * 1000)); volatile double x = 1; while (clk::now() < e) { for (int i = 0; i < 2000; ++i) x = x * 1.0000001 + 1e-9; } }
      auto t0 = clk::now();
      api->process_key(s, (unsigned char)*c, 0);
      auto t1 = clk::now();
      RIME_STRUCT(RimeCommit, cm);
      if (api->get_commit(s, &cm)) api->free_commit(&cm);
      auto t2 = clk::now();
      RIME_STRUCT(RimeStatus, stt);
      if (api->get_status(s, &stt)) api->free_status(&stt);
      auto t3 = clk::now();
      RIME_STRUCT(RimeContext, ctx);
      bool ok = api->get_context(s, &ctx);
      auto t4 = clk::now();
      char dbg[256] = {0}; double lm = -1, pull = -1;
      if (api->get_property(s, "nova_lm", dbg, sizeof dbg) && dbg[0]) sscanf(dbg, "%lfms pull=%lfms", &lm, &pull);
      fprintf(out, "%d\t%d\t%d\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\n", rows, kidx, nkeys, ms(t0, t1), ms(t1, t2), ms(t2, t3), ms(t3, t4), lm, pull);
      if (ok) {
        if (cand) {
          fprintf(cand, "%s\t%d\t%s", fld[c_id], kidx, ctx.composition.preedit ? ctx.composition.preedit : "");
          for (int i = 0; i < ctx.menu.num_candidates; ++i) fprintf(cand, "\t%s", ctx.menu.candidates[i].text);
          char tree[8192] = {0};
          if (api->get_property(s, "nova_tree", tree, sizeof tree)) fprintf(cand, "\t|%s", tree);
          fputc('\n', cand);
        }
        api->free_context(&ctx);
      }
    }
    double end_ms = 0, end_max = 0;
    auto timed = [&](auto &&fn) {
      auto a = clk::now(); fn();
      RIME_STRUCT(RimeCommit, cm2); if (api->get_commit(s, &cm2)) api->free_commit(&cm2);
      RIME_STRUCT(RimeStatus, st2); if (api->get_status(s, &st2)) api->free_status(&st2);
      RIME_STRUCT(RimeContext, cx2); if (api->get_context(s, &cx2)) api->free_context(&cx2);
      double d = ms(a, clk::now()); end_ms += d; if (d > end_max) end_max = d;
    };
    if (end == "commit") timed([&] { api->commit_composition(s); });
    else if (end == "space") timed([&] { api->process_key(s, ' ', 0); });
    else if (end == "esc") timed([&] { api->process_key(s, 0xff1b, 0); });
    else if (end == "bs") { for (int i = 0; i < nkeys + 2; ++i) timed([&] { api->process_key(s, 0xff08, 0); }); }
    api->clear_composition(s);
    fprintf(endf, "%d\t%d\t%.3f\t%.3f\t%.1f\n", rows, nkeys, end_ms, end_max, footprint_mb());
  }
  fclose(out); fclose(endf); if (cand) fclose(cand);
  api->destroy_session(s); api->finalize();
  return 0;
}
