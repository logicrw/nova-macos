// 双拼方案金标准探针：按前端（NovaSettings.swift）的设法选方案，逐键记下 input、preedit、前 5 个候选、词块树、
// nova_qp_raw / nova_qp_map / nova_qp_caret / nova_cursor；每句打完再按 ← ← ← 退格、空格，记上屏。
// 用法：probe <shared> <user> <log> <layout|none> <layout_dir> <rows.txt>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <string>
#include <thread>
#include <chrono>
#include "librime/src/rime_api.h"
static RimeApi* api; static RimeSessionId sid; static std::string commits;
static void key(int k) { api->process_key(sid, k, 0); RIME_STRUCT(RimeCommit, cm); if (api->get_commit(sid, &cm)) { if (cm.text) commits += cm.text; api->free_commit(&cm); } }
static std::string prop(const char* n) { static char b[65536]; b[0] = 0; api->get_property(sid, n, b, sizeof b); return b; }
static std::string esc(std::string s) { std::string o; for (char c : s) { if (c == '\n') o += "\\n"; else if (c == '\t') o += "\\t"; else if (c == '\x1f') o += "~"; else o += c; } return o; }
static void dump(const std::string& id, const std::string& step) {
  RIME_STRUCT(RimeContext, ctx); std::string pre, cands;
  if (api->get_context(sid, &ctx)) {
    if (ctx.composition.preedit) pre = ctx.composition.preedit;
    for (int i = 0; i < ctx.menu.num_candidates && i < 5; ++i) cands += std::string(ctx.menu.candidates[i].text) + "|";
    api->free_context(&ctx);
  }
  const char* in = api->get_input(sid);
  std::printf("%s\t%s\tin=%s\tpre=%s\tc=%s\traw=%s\tmap=%s\tcaret=%s\tcur=%s\ttree=%s\n", id.c_str(), step.c_str(), in ? in : "",
              esc(pre).c_str(), esc(cands).c_str(), esc(prop("nova_qp_raw")).c_str(), prop("nova_qp_map").c_str(),
              prop("nova_qp_caret").c_str(), prop("nova_cursor").c_str(), esc(prop("nova_tree")).c_str());
}
int main(int c, char** v) {
  api = rime_get_api(); RIME_STRUCT(RimeTraits, tr);
  tr.shared_data_dir = v[1]; tr.user_data_dir = v[2]; tr.log_dir = v[3];
  tr.distribution_code_name = "Squirrel"; tr.distribution_name = "Nova"; tr.distribution_version = "1.0.6"; tr.app_name = "rime.golden";
  api->setup(&tr); api->initialize(&tr); api->join_maintenance_thread();
  sid = api->create_session(); api->select_schema(sid, "nova");
  for (int i = 0; i < 60 && prop("nova_lm_ready") != "1"; ++i) { key('a'); std::this_thread::sleep_for(std::chrono::milliseconds(50)); key(0xff08); }
  api->clear_composition(sid);
  std::string layout = v[4];
  if (layout != "none") {  // NovaSettings.all / properties
    api->set_option(sid, "zrm", layout == "zrm" ? True : False);
    api->set_option(sid, "quanpin", layout == "quanpin" ? True : False);
    for (const char* o : {"flypy", "mspy", "sogou"}) api->set_option(sid, o, False);
    api->set_property(sid, "nova_layout", layout.c_str());
    api->set_property(sid, "nova_layout_type", "");
    api->set_property(sid, "nova_layout_dir", v[5]);
    api->set_property(sid, "nova_plugins_gen", "1");
  }
  std::ifstream rows(v[6]); std::string line;
  while (std::getline(rows, line)) {
    size_t t = line.find('\t'); std::string id = line.substr(0, t), keys = line.substr(t + 1);
    api->clear_composition(sid); api->set_property(sid, "nova_lm_reset", "1"); commits.clear();
    for (size_t i = 0; i < keys.size(); ++i) { key((unsigned char)keys[i]); dump(id, std::to_string(i)); }
    for (int i = 0; i < 3; ++i) key(0xff51);
    dump(id, "left3");
    key(0xff08); dump(id, "bs");
    key(' '); dump(id, "space");
    std::printf("%s\tcommit\t%s\n", id.c_str(), commits.c_str());
  }
  api->destroy_session(sid); api->finalize(); return 0;
}
