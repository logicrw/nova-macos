# Nova 插件格式（设计稿）

状态：全部 11 种插件类型——双拼方案（`shuangpin`）、辅助码（`aux`）、形码（`table`）、词库（`dict`）、主题（`theme`）、键位映射（`keymap`）、短语（`phrase`）、Lua 钩子（`hook`）、拼写规则（`algebra`）、符号与标点（`punct`）以及第三方语言模型（`model`，`1.0.6`）——均已定义并实现统一校验；全类型插件均支持可选 `README.md`。和设计稿不同、或设计稿没写到的地方，见文末「实现说明」。

| 版本 | 插件类型 |
|---|---|
| 1.0.5.5 | 双拼方案（`shuangpin`）、辅助码（`aux`）、形码方案（`table`）、词库（`dict`）、主题（`theme`）、键位映射（`keymap`）、短语（`phrase`）、Lua 钩子（`hook`）、拼写规则（`algebra`） |
| 1.0.6 | 第三方语言模型（`model`）、符号与标点（`punct`）、全类型插件可选 `README.md`、独立插件管理器窗口 |

## 原则

1. **数据插件只是数据，钩子插件受严格沙盒限制。** 除 `hook` 外的 10 种插件里只有码表、配置、模型文件和一份 `manifest.yaml`，不能带 Lua、脚本或可执行文件，导入时发现就拒绝。`hook` 插件只能带 `hook.lua`，运行在严格限制配额（每次调用上限 50,000 条累计指令、256 次宿主调用、64 次词典查询）、受限只读 `ctx` 与 `Candidate` 代理且无 OS / IO 访问权限的 Lua 沙盒中，导入时静态扫描禁止引用危险全局符号。
2. **内置方案也是插件。** 现有的 5 种打法、3 种辅助码，以及从万象继承的方案，都按同一格式打包进 app，和用户导入的走同一套代码。以后加方案不用改代码。
3. **两个平台同一格式。** 同一个插件文件夹在 macOS 和 Windows 上都能导入。
4. **第三方模型由用户自担风险。** Nova 不限制模型的大小和速度。导入时提示风险，由用户决定。

## 存放位置

| | 内置插件 | 用户插件 |
|---|---|---|
| macOS | `NovaSquirrel.app/Contents/SharedSupport/plugins/<id>/` | `~/Library/NovaSquirrel/plugins/<id>/` |
| Windows | `<安装目录>\data\plugins\<id>\` | `%APPDATA%\Nova\plugins\<id>\` |

用户插件和内置插件 `id` 相同时，用户插件优先。导入就是把文件夹（或 `.zip`）复制到用户插件目录，并通过校验。

## manifest.yaml

```yaml
id: shouda              # 小写字母、数字、- 和 _，全局唯一（quanpin 保留）
type: shuangpin         # shuangpin | aux | table | dict | theme | keymap | phrase | hook | algebra | model | punct
name: 首道双拼           # 设置里显示的名字
version: 1.0.0
author: 某某
license: CC-BY-4.0      # 写进设置的插件详情；模型插件导入时显示
description: 一句话简介  # 可选
homepage: https://…     # 可选
source: rime-wanxiang v18.2.1   # 可选：数据来源
min_nova: 1.0.6         # 可选：最低 Nova 版本
api_version: 2          # 可选：1 或 2
files:                  # 插件里的每个文件和它的 SHA-256。不在列表里的文件导入时拒绝
  keys.tsv: 3f2a…
  README.md: 9a1c…      # 可选：插件说明文档（UTF-8，不超过 256 KB）
```

**顶层字段白名单（未知字段一律拒绝）：**
- 通用必填：`id`、`type`、`name`、`version`、`author`、`license`、`files`
- 通用可选：`description`、`homepage`、`source`、`min_nova`、`api_version`（`1` | `2`）、`settings`
- 按 `type` 允许的专属字段：
  - `shuangpin`：`semicolon`、`keymap`、`unreachable`
  - `aux`：`label`
  - `table`：`max_code_len`、`alphabet`、`delimiter`
  - `dict`：`lang`（`zh` | `en`，默认 `zh`）
  - `theme`：`appearance`（`light` | `dark`）
  - `keymap`：`bindings`
  - `hook`：`priority`（`-1000..1000`）、`hook_point`、`capabilities`（`clear_composition`、`override_empty_tree`）
  - `algebra`：`mode`（`append` | `replace`，默认 `append`）
  - `model`：`arch`、`role`、`tokenizer`、`context`、`tau`、`repick_tau`、`reranker_weight`、`eval`、`charmap`、`rare`
  - `phrase`、`punct`：无额外顶层字段。
- 缩进仅允许 0 或 2 个空格，禁止使用 Tab。

`type` 不同，必须有的文件也不同，见下面各节。

### 可选说明文档（`README.md`，所有类型通用）

任何类型的插件都可以附带一份可选的 `README.md`：
- 必须是合法的 UTF-8 文本，体积不超过 **256 KB**。
- 与插件内其他文件一样，必须列入 `manifest.yaml` 的 `files:` 并附带正确的 SHA-256 摘要。
- 插件管理器窗口会在详情区展示 `README.md` 内容，方便用户了解插件用途、按键或注意事项。

## 双拼方案插件（`type: shuangpin`）

Nova 内部始终用自然码编码。别家双拼是每两个键查一次表，得到音节，再从 `nova_quanpin.txt` 查出自然码编码，见 `lua/nova_quanpin.lua`。所以一份双拼方案就是一张「两个键 → 音节」的表。

**`keys.tsv`**：每行 `<两个键>\t<音节>`，UTF-8。

```
aa	a
ac	ao
uk	shuai
```

- 键只能是 `a`–`z` 和 `;`，正好两个。
- 音节写全拼，ü 写成 `v`（`lv`、`nve`）。
- 零声母音节（a、o、e 开头）也要列全，比如 `aa a`、`ah ang`。
- 同一对键只能对应一个音节。

**manifest 里另加的字段：**

```yaml
semicolon: true          # 方案用到 ; 键（如微软、搜狗）。默认 false
keymap:                  # 可选：画键位图用（issue #31）。不写时从 keys.tsv 推出来，见文末「键位图」
  initials: {zh: v, ch: i, sh: u}
  finals: {iu: q, ei: w, …}
```

**导入校验**（不通过就拒绝，并列出问题）：
- 覆盖 `nova_quanpin.txt` 里的全部音节。少了哪些，逐个列出。
- 没有重复的键对，没有表外的音节。
- 键对不和 Nova 保留的键冲突。

**和现有代码的改动：**
- `scripts/shuangpin_table.py` 改成按方案输出各自的 `keys.tsv`。现有的 flypy、mspy、sogou 照这个格式打成内置插件。万象的方案用它 `wanxiang_algebra.yaml` 里的拼写规则生成。
- `nova_quanpin.lua` 不再写死 `get_option("mspy")` 这类判断，改为读当前方案的 `keys.tsv` 和 `semicolon`。

**从万象继承的方案：** 智能ABC、首道、紫光、拼音加加、国标、蓝天、大牛、万象双拼。乱序17 只用 17 个键，不套用这个格式，不收。

## 辅助码插件（`type: aux`）

和现在内置的自然码、小鹤、墨奇三张表格式一样（`scripts/wanxiang/aux_tables.py aux` 的输出）。

**`codes.tsv`**：每行 `<字>\t<辅助码>`，几个辅助码用逗号隔开（避开 Windows 保留设备名 `AUX`）。

```
你	re
好	nz,nv
```

- 辅助码是 1–2 个小写字母。
- 一个字的辅助码在所有词里都一样。

**导入校验：**
- 覆盖词库里 99% 以上的字。没覆盖的字仍能打，只是不能用辅助码筛选。
- 列出缺码最多的 20 个常用字。

**选用后：** 和现在换辅助码一样，用 `nova_wx.base.txt` 加这张表，在本机重新生成词库（`NovaAuxGen.generate`）。

**从万象继承的方案：** 汉心、虎码、五笔、首右、首右+、万象。

**全拼也能用辅助码。** 设置的帮助页单独写一节，例子用全拼（`niRE`、`` ni`re `` 都是「你」）。

## 词库插件（`type: dict`）

- 必须包含 `words.tsv`：UTF-8 文本，空行和 `#` 开头注释行忽略，至少 1 条有效词条。
- 可选清单字段：`lang`（`zh` 或 `en`，默认 `zh`）：
  - `lang: zh`：每行 `<词>\t<空格分隔小写拼音>[\t<非负整数权重>]`，字数须与音节数一致。
  - `lang: en`：每行 `<英文单词>[\t<非负整数权重>]`，单词匹配 `^[A-Za-z][A-Za-z0-9'.-]{0,63}$`。

## 主题插件（`type: theme`）

- 必须包含 `theme.yaml`：非空 UTF-8 YAML 文件，禁止 Tab 缩进与未知字段，且必须包含 `name:` 字段。
- `theme.yaml` 允许的顶层与子层字段：
  - 顶层：`version`、`name`（必填）、`author`、`appearance`（`light` | `dark`）、`font`、`shape`、`colors`。
  - `font`：`face`、`mono`、`size`。
  - `shape`：`card_radius`、`chip_radius`、`edge`、`chip_padding`、`column_gap`、`row_height`、`chip_height`。
  - `colors`：`blue`、`purple`、`orange`、`green`、`chip_text`、`focus`、`focus_text`、`alt_fill`、`alt_hover`、`card`、`text`、`dim`、`share`、`branch`。
- 可选清单字段：`appearance`（`light` | `dark`）。

## 键位映射插件（`type: keymap`）

- 必须包含 `keys.yaml`：非空 UTF-8 YAML 文件，**禁止使用 Tab 缩进**。
- 支持预设覆盖（`letter`、`syllable`、`focus`、`resize`）和 `bindings:` 自定义按键绑定（`<按键>: <动作>[:<方向>]`）。
- 支持的 21 种 `bindings` 动作：
  - `letter`（`±1`，逐字母移动光标）
  - `syllable`（`±1`，按音节移动光标）
  - `focus`（`±1`，切换焦点词块，拼音/形码均生效）
  - `resize`（`±1`，伸缩焦点词块）
  - `toggle_ascii`（中/英文切换）
  - `toggle_punct`（中/英文标点切换）
  - `toggle_full_shape`（全/半角切换）
  - `page`（`-1` 上一页 / `1` 下一页）
  - `select_char`（以词定字：`-1` 首字 / `1` 末字）
  - `commit`（上屏当前首选）
  - `select_num`（`1..9`，按序号选备选）
  - `delete_word`（删词/遗忘用户偏好）
  - `home` / `end`（光标移到句首 / 句尾）
  - `cycle_alt`（`±1`，在焦点块备选中上下循环）
  - `backspace` / `delete_char`（删光标前 / 后一个字母）、`cancel`（清空输入）
  - `kill_line`（删掉光标到末尾的字母）、`transpose`（交换光标两侧的字母，光标在末尾时交换最后两个）
  - `kill_block`（`-1` 删光标前那个词块的字母 / `1` 删光标后那个词块的字母）
- **`bindings:` 按键安全规则**：
  - 所有可打印按键（字母、数字、标点符号）以及 `space`、`enter`、`backspace`、`tab`、`escape` **必须**包含 `ctrl` 或 `alt` 修饰键；
  - **拒绝**仅带 `shift` 的修饰组合（例如 `shift+space`、`shift+a`）；
  - 功能键 `f1`–`f12` 允许不带修饰键裸绑；
  - 插件绑定默认仅在**输入中（composing）**生效；`toggle_ascii`、`toggle_punct`、`toggle_full_shape` 在**空闲态**仅功能键（`f1`–`f12`）或双修饰键组合（`ctrl+alt`、`ctrl+shift`、`alt+shift`）生效，单修饰键组合空闲时不触发以免拦截系统快捷键；
  - `keys.yaml` 禁止使用 Tab 缩进。

## 符号与标点插件（`type: punct`）

- 必须包含 `symbols.yaml`：UTF-8 YAML 文件，至少 1 条 `/<小写分类>: <符号或列表>` 映射（例如 `'/fh': ["§", "#", "※"]`），键名须匹配 `^/[a-z]{1,16}$` 且**不能以 `o` 或 `u` 开头**（禁止 `/o...`、`/u...`），通过 `o<分类>` 触发，热加载免重启。

## 短语插件（`type: phrase`）

- 必须包含 `phrases.tsv`：UTF-8 文本，每行 `<短语>\t<小写 ASCII 编码>`（空行和 `#` 开头注释行忽略），至少 1 条有效记录。

## Lua 钩子插件（`type: hook`）

- 必须包含 `hook.lua`：UTF-8 Lua 文件，返回一个包含可选回调（`on_key`、`on_translate`、`on_filter`、`on_commit`、`on_idle`）的表。
- 可选清单字段：`priority`（`-1000..1000` 整数，默认 `0`，数值越大越先执行）、`hook_point`（限定挂载回调名，支持列表或逗号分隔字符串）、`api_version`（`1` 或 `2`，默认 `2`）、`capabilities`（显式能力声明：`clear_composition`、`override_empty_tree`）、`settings`（可视化设置项）。
- **沙盒与红线强制规则：**
  - 运行时在 `nova_hooks.lua` 的严格沙盒中执行：仅暴露安全标准库子集、只读 `nova` 表（`id`、`dir`、`read_file`、`settings`、`get_setting`、`storage`、`lookup`、`lookup_pinyin`、`layout`、`sp_to_zrm`、`sp_initial`、`sp_keys`、`commit_text`、`clear_composition`、`request_idle`、`is_idle`、`set_alt_gate`、`alt_gate_allow`、`services`、`tree`、`now_ms`、`random`）与只读 `ctx`、`Candidate` 代理，禁止直接写 `ctx.input` / `ctx:set_property` / `ctx:clear` 或修改候选对象字段；存在 `nova_tree` 时严禁篡改 `cands[1]` 首选整句，无 OS / IO 访问权限。
  - `nova.now_ms()`：单调毫秒，只能用于计算间隔，不可持久化（宿主机使用单调时钟，回退环境从首次调用起相对计数，严禁当作墙钟时间戳写入 `nova.storage`）。
  - 每次回调调用受 **50,000 条累计指令上限**、**256 次宿主调用上限**与 **64 次词典查询上限**保护；宿主机 `librime-lua` 通过自定义 `lua_Alloc` 仅在沙盒回调内强制限制单次增量内存上限 **8 MiB**（核心词库与形码表不受限），超限触发 `LUA_ERRMEM` 立即熔断禁用并回收内存（`pcall`/`xpcall` 无法吞掉）；另对 `string.rep` / `:rep()` 保留 65,536 字节单次输出快速上限。
  - 导入校验时对 `hook.lua` 做静态扫描，若在注释与字符串之外引用了禁止的全局符号（`os.`、`io.`、`package.`、`debug.`、`require(`、`dofile(`、`loadfile(`），直接拒绝导入。
  - 插件内仍禁止包含除 `hook.lua` 之外的 `.lua` 或其他脚本/可执行文件。

## 拼写规则插件（`type: algebra`）

为全拼（`quanpin`）和全部双拼方案（自然码、小鹤、微软、搜狗及双拼插件）提供自定义模糊音 / 拼写规则。支持可选清单字段 `mode: append`（默认）或 `mode: replace`（覆盖之前加载的规则）。

- 必须包含 `rules.tsv`：UTF-8 文本，空行和 `#` 开头注释行忽略，至少 1 条有效规则。
- 每行格式：`<kind>\t<from>\t<to>[\t<cost>]`
  - `<kind>`：`initial`（声母）、`final`（韵母）或 `syllable`（整音节）。
  - `<from>`、`<to>`：小写 ASCII 拼音声母、韵母或音节（`[a-z]+`），双向生效（`from ↔ to`）。
  - `<cost>`：可选正数代价，默认为 `1`。

## 模型插件（`type: model`，1.0.6）

前提：PR #23（只加载 CPU 后端）和 PR #24（Llama 架构、中英混合分词）已合入。

**文件：**
- `model.gguf`：必须有，非空，且前 4 字节必须为 ASCII `GGUF`。
- 分词器文件（如 `tokenizer.json`）：架构需要时才有，文件名写在 `manifest.yaml` 的 `tokenizer` 字段中，并列入 `files:`。
- `.gguf` 与 `.json` 扩展名**仅允许**出现在 `type: model` 插件中；脚本和可执行文件扩展名仍然一律拒绝。

**manifest 里另加的可选字段：**

```yaml
arch: llama              # 可选：gpt2 | llama | qwen2 | qwen3 | qwen35，默认 gpt2
tokenizer: tokenizer.json   # 可选：插件内的相对文件名，且必须在 files: 中列出
context: 512             # 可选：正整数，模型的上下文长度
tau: 0.35                # 可选：(0, 1) 之间的浮点数，整句重排/采样阈值
repick_tau: 0.8          # 可选：(0, 1) 之间的浮点数，重选阈值
role: primary            # 可选：primary（主模型，默认）| reranker（重排模型）
reranker_weight: 1.0     # 可选：0–5，仅 role: reranker 时有意义
eval:                    # 可选：作者自报的 nova-eval 成绩，导入时显示，Nova 不核实
  dataset: nova-eval v1
  exact: 0.8298
  strict: 0.7955
```

**`arch` 与推理模式：** `arch` 可选 `gpt2`、`llama`、`qwen2`、`qwen3`、`qwen35`。`gpt2` / `llama` 且词表与汉字一一对齐（逐字词表）时走快速的束搜索模式；`qwen2` / `qwen3` / `qwen35` 以及通用 BPE 词表的模型走整句重排模式。两种模式由 Nova 根据 `arch` 与词表自动选择，无需在 manifest 里设置。


**重排模型（`role: reranker`，实验）**

模型插件分两种角色，靠 `role` 字段区分：

| `role` | 作用 | 同时能开几个 |
|---|---|---|
| `primary`（默认） | 主模型：每次按键实时出整句 | 1 个 |
| `reranker` | 重排模型：手停后对主模型给出的候选整句再排一次 | 1 个 |

两种角色各自单选，可以同时开 1 个主模型 + 1 个重排模型；没开主模型插件时，重排模型配合内置 Nova-1 使用。官方不提供重排模型，这个角色开放给社区自行训练和分享。

**什么时候会触发重排**（全部满足才会跑）：

- 主模型走的是**字对齐束搜索模式**（内置 Nova-1、Lite，或 `gpt2` / `llama` 逐字词表模型）。主模型是通用 BPE 词表（整句重排模式）时，重排模型不会被调用。
- 当前输入至少 **3 个音节**。
- 没有带辅助码的词块，也没有正在聚焦（`Tab` 选中）的词块。
- 手停约 **120 ms**。打字过程中重排一律不跑，按键延迟不受影响；模型推理在后台线程进行，优先用 GPU。

**重排做什么：** 以主模型的首选整句为基准，扩出最多 36 条候选整句，用重排模型结合最多 180 字上文打分，再和主模型分数、读音信号融合，决定是否换首选。

**重排改不动的东西**（和主模型同一套保护）：

- 句末真词保护：输入末尾、右边还没打字的多字词典词，不会被词表外的散字组合顶掉。
- 辅助码和用户手动选过的词块固定不动。
- 重排只改候选排序，不改输入串，不影响增强钩子插件。

**`reranker_weight`（可选，0–5，默认 1.0）：** 当前版本只在**未命中内置校准融合**时生效（例如 `qwen35` 这类混合架构重排模型），此时它是主模型分数在融合里的权重：越大越偏向主模型原判，`0` 表示几乎完全听重排模型的。其他情况下 Nova 使用按官方评测集校准的固定融合权重，这个字段会被忽略。

**作者建议：**

- 重排模型可以比主模型大得多，因为它只在停顿时跑；但请在 `README.md` 里写清体积、需要的内存，以及在 CPU-only 机器上的停顿耗时。
- 用 `eval` 自报成绩时，请同时给出「只开主模型」和「主模型 + 你的重排模型」两组数字，方便用户判断值不值得装。

```yaml
# manifest.yaml（重排模型示例）
id: demo-reranker
type: model
role: reranker
name: 示例重排模型
description: 停顿时对整句候选重新排序的社区重排模型
version: 1.0.0
author: Nova Community
license: Apache-2.0
min_nova: 1.0.6
arch: qwen3
tokenizer: tokenizer.json
reranker_weight: 1.0
files:
  README.md: <sha256>
  model.gguf: <sha256>
  tokenizer.json: <sha256>
```

**开关默认值：**
- `model` 插件（无论是内置还是导入）默认**关闭**，不会在导入后自动接管推理，需用户确认并显式启用。

**导入时的提示：**

```
导入第三方模型

这个模型不是 Nova 官方提供的，请确认它来自你信任的来源。

· 模型文件由 Nova 直接读取并运行。来源不明的文件可能有安全风险。
· 模型越大，占用的内存越多，打字也可能变慢。Nova 不会替你限制。
· 模型的许可、效果和安全性，由模型作者和你自己负责，与 Nova 无关。
· 建议先用 nova-eval 跑分，和默认模型比较后再决定。

模型：<名称>  作者：<作者>  许可：<许可>  大小：<x> MB

[取消]  [我了解风险，导入]
```

**运行：**
- 设置里可以切换模型，随时能换回默认模型。
- 不限制内存和速度。
- 只有一条兜底：模型加载失败（文件损坏、架构不支持）时，退回默认模型，并在日志里记一条。

## 设置界面

- 「输入方式」页从上到下：
  - **打法**：开着的双拼插件和全拼（全拼不是插件，总列出来），名字后面是插件的说明（「ing 是 ;」「打不出 den」）。
  - **辅助码**：开着的辅助码插件，下拉菜单。说明写「音节后打两个大写字母筛字，全拼也能用」；换了要在本机重新编译词库，约 20 秒，编译时菜单变灰。
  - 「管理插件…」按钮跳到「插件」页，旁边写「更多方案在「插件」页打开」。
  - 两个列表跟着插件的导入、删除、开关立刻刷新。「选项」页不再有辅助码。
- 独立「插件管理器」窗口（`1.0.6`）：
  - 在设置页中点击「管理插件…」或直接从菜单打开独立的插件管理器窗口，集中浏览、筛选、开关、导入与删除所有类型插件（含 `model`）。
  - 详情面板展示插件元信息（名称、类型、作者、许可、来源、模型体积/架构/自报评测成绩）以及插件自带的 `README.md` 说明文档。
  - 列出全部插件（内置和已导入的），显示名称、类型、作者、许可、来源；每个插件一个开关。
  - 关了的插件不出现在「输入方式」里，文件照旧留着。正在用的插件开关变灰，下面写「正在使用，先在「输入方式」里换一个再关」。
  - 提供「导入插件…」和「删除」（只能删导入的）。删除前在窗口上弹确认，一次只弹一个。
  - 校验没通过时，在这里列出原因。

**开关的默认值。** 默认开：`zrm`、`flypy`、`mspy`、`sogou`、`aux-zrm`、`aux-flypy`、`aux-moqi`（原来就有的方案）。
后加的 7 种双拼、6 种辅助码默认关。模型插件（`type: model`）无论内置还是导入均默认关，需用户确认后手动开启。其余导入的插件导入时打开（重新导入以前关掉的也打开）。只记用户动过的开关
（macOS：UserDefaults 的 `NovaPluginsEnabled`，id → 开/关），没动过的按上面的默认值。删除导入的插件时忘掉它的开关。

## 分发

**文件格式：** 插件以 `.novaplugin` 文件分发。它实际是一个 zip，解开后就是上面的插件文件夹，`manifest.yaml` 放在根目录。

**双击导入：**
- macOS：
  - 在 `Info.plist` 里声明 `UTExportedTypeDeclarations`，类型 id 为 `im.nova.plugin`，扩展名 `novaplugin`。
  - 同时声明 `CFBundleDocumentTypes`。
  - 由 `application(_:open:)` 接收文件。打开设置的「插件」页，校验后导入。
- Windows：
  - 安装器登记 `.novaplugin` 的文件关联。
  - 双击时运行 `WeaselDeployer.exe /importplugin "%1"`，打开设置的「插件」页，校验后导入。
- 设置里的「导入插件…」按钮也能选 `.novaplugin` 文件，或者选解开后的文件夹。

**公开插件仓库：** 在 GitHub 建 `nova-ime/nova-plugins`。
- 每个插件一个目录。
- CI 用和 Nova 相同的校验规则检查每个插件，并打出 `.novaplugin`，挂到 Releases。
- 内置方案的源数据也放在这里，Nova 构建时从这里取。
- 模型插件只收链接和 manifest，不收 `.gguf` 本体。原因是体积大，许可也各不相同。

## 升级迁移

内置方案改成插件后，老用户的选择要原样保留：
- 打法：现在的 layout 选项（`flypy`、`mspy`、`sogou`、`quanpin`，没设时是自然码），对应到同名的内置双拼插件 id。
- 辅助码：UserDefaults 的 `NovaAux`（`zrm`、`flypy`、`moqi`），对应到同名的内置辅助码插件 id。
- 只迁移一次，迁移后记一个标记。
- 升级后的打字结果必须和升级前逐字节一致。用三套回归评测验证：自然码、全拼、中英混输。

## 实现说明（1.0.5.5，macOS）

代码：`sources/NovaPlugins.swift`（manifest、校验、导入）、`sources/NovaPluginsView.swift`（「插件」页、迁移）、
`scripts/novaplugin.py`（同一套校验，给 nova-plugins 的 CI 用；`seal` 写 `files:`，`pack` 打 `.novaplugin`）、
`scripts/shuangpin_table.py`（生成双拼插件的 keys.tsv）。内置插件的源在仓库的 `plugins/`；辅助码插件在仓库里只有
manifest，`codes.tsv` 由 `scripts/build-nova.sh` 从词库缓存放进去再 `seal`，打包前用同一套规则校验。

**id。** 双拼和辅助码共用一个 id 空间（文件夹都是 `plugins/<id>/`），而「同名」迁移会让小鹤、自然码两边撞名，
所以辅助码插件一律以 `aux-` 开头：`aux-zrm`、`aux-flypy`、`aux-moqi`、`aux-hanxin`、`aux-tiger`、`aux-wubi`、
`aux-shouyou`、`aux-shyplus`、`aux-wx`。双拼插件照设计稿用 `zrm`、`flypy`、`mspy`、`sogou`，新加的是 `abc`、
`shouda`、`ziguang`、`pyjj`、`guobiao`、`lantian`、`daniu`。`quanpin` 保留，不能当 id：全拼是 Nova 自己的
输入方式，不是两键一音节的表，不做成插件。用户插件和内置插件同 id 但类型不同时不收。

**manifest 的写法。** 只用 YAML 的一个子集（Swift、Python、Lua 都是手写解析）：顶层「键: 值」，值可以是标量、
`[a, b]`、`{a: b}`；「键:」后面空着时，下一层缩进两个空格，是「名: 值」或「- 项」。`#` 后面是注释。
另加的可选字段：`description`（设置里名字后面的一句说明）、`label`（辅助码插件写进生成词库文件头的名字）、
`unreachable`（见下）。`min_nova` 比当前版本新时拒绝。

**双拼的覆盖。** 「覆盖全部音节」按 Nova 内部的编码算：nova_quanpin.txt 里每个自然码编码至少有一对键能打出来。
lo 和 luo 在自然码里都是 `lo`，有一个就算覆盖（小鹤、微软、搜狗本来就打不出 lo）。方案本身把两个音节放在
同一对键上、因此打不出的音节，要写进 `unreachable` 列表：列出的音节校验时只提示、不拒绝；写了却其实打得出的
算错误。首道、蓝天、大牛的 den 和 dia 同是 `dk`，留了 dia，den 写在 `unreachable` 里。

**保留键。** `;` 不能做第一个键（`;` 是选第一个候选）；第二个键是 `;` 时 manifest 要写 `semicolon: true`，
写了 `semicolon: true` 就必须用到 `;`。

**从万象继承的双拼。** 用 `wanxiang_algebra.yaml` 的 `pro:` 规则，给每个音节造 4 个声调加轻声 5 种写法跑一遍。
蓝天、国标改用 `base:` 的规则：`pro:` 里蓝天没有零声母规则（a、e、o、ang、eng 打不出），国标的 er 成了单键 `l`；
`base:` 里这两处是对的，其余和 `pro:` 相同。**万象双拼不收**：它按声调把同一个韵母放在不同的键上，
去掉声调后 640 对键里有 570 对对到不止一个音节，178 个音节打不出，不是「两个键一个音节」能表示的（和乱序17 一样）。

**辅助码。** 辅助码必须正好两个小写字母：方案的拼写规则只认 `;` 后面两个字母，一个字母的码打不出来
（万象各版里不是两个字母的码不到万分之一，`aux_tables.py` 本来就丢掉它们）。覆盖率按「字在词条里出现的次数」算，
不是按不同的字算：汉心、首右+ 只给约 8000 个常用字编码，按不同的字只覆盖 19%，按出现次数是 99.3%。
「缺码的常用字」按词频加权的次数排。新加的六种辅助码取自万象 v18.2.1：v18.2.1 各版的词条表彼此逐字相同，
但和 Nova 现在用的 v18.1.8 不同；辅助码表只跟字有关，自然码的 v18.1.8 和 v18.2.1 两张表逐字相同，
所以词条表仍用 v18.1.8，新表直接用。v18.2.1 的「活力28」里 2 没有辅助码，「2型糖尿病」里有，
`aux_tables.py aux` 改成没写辅助码的不算另一种（原来三张表的输出不变）。

**导入。** `.novaplugin`、`.zip` 或文件夹都行；Finder「压缩」出来的 zip 外面多一层文件夹，也认。zip 里有 `..`、
绝对路径、链接、子文件夹，或带脚本、可执行文件扩展名的文件，都拒绝。`.DS_Store`、`__MACOSX` 忽略。
校验通过后先写到 `plugins/.importing-<随机>`，再整个换成 `plugins/<id>`。

**Lua 怎么知道用哪个方案。** app 设会话属性 `nova_layout`（双拼插件 id），同时把开关 `zrm`、`quanpin` 都关掉；
`nova_quanpin.lua` 按 id 读 `plugins/<id>/keys.tsv` 和 manifest 里的 `semicolon`；app 另设 `nova_layout_dir`
（校验过的那份插件的文件夹），有它就只读那里，没有时用户目录优先，其次 app 的共享目录。属性 `nova_plugins_gen` 在导入、删除后加一，Lua 看到变了就重读表。旧的单选开关 `flypy`、`mspy`、
`sogou` 仍然认，对到同名插件。`nova_shuangpin.txt` 不再使用。

**迁移。** 两步，各做一次，各记一个标记。第一步（`NovaPluginsMigrated`）：打法的旧值和插件 id 同名，原样保留；`NovaAux` 的 `zrm`、`flypy`、`moqi` 换成 `aux-zrm`、`aux-flypy`、
`aux-moqi`。第二步（`NovaPluginsSwitchesMigrated`）：正在用的打法和辅助码记成开，哪怕是默认关的新内置方案。选着的插件被删了或坏了，打法回到自然码，辅助码回到自然码形码。

**键位图（issue #31）。** 菜单栏 Nova 菜单的「双拼键位图」打开一个浮动窗口，画当前双拼方案的键位图（换方案时跟着变）；用全拼时菜单里没有这一项。内置插件的 manifest
都不写 `keymap`，和导入的插件一样从 `keys.tsv` 推（`NovaKeymap`，在 `NovaPlugins.swift`）：
- 音节拆成声母和韵母：zh/ch/sh 或单个辅音（y、w 也算声母）；a、o、e 开头的是零声母。
- 声母画在第一个键上，只画和键名不同的（小鹤 v 上的 zh，智能ABC a 上的 zh）。
- 韵母取带声母的音节的第二个键。同一个韵母落在几个键上时，只留次数不少于最多那个键一半的键
  （小鹤 ju 也能打成 jv，u 只算在 u 键上；微软 ue/üe 在 t、v 上一样多，两个都画）。韵母里的 v 写成 ü。
- 零声母音节不拆（不然 ai 会把韵母 ai 画到 i 键上），在键盘下面单独列一行写法，几种写法用 / 隔开（微软 a aa/oa）。
- `;` 键只在方案用到它（第二个键是 `;`）时画。
- manifest 写了 `keymap` 时，`initials`、`finals` 照它画（值是一个键，或几个键用空格、`/` 隔开），零声母仍从表里推；
  看不懂的那一项照样从表里推。

**Windows（1.0.5.5，nova-windows）。** 内置插件随数据装进 `<安装目录>\data\plugins\`（rime 的共享目录，
lua 没有 `nova_layout_dir` 时也在这里找）。校验是 `include/NovaPlugins.h`（C++，和这里同一套规则，
`nova/tests/plugins/run.sh` 拿 45 个插件和 `novaplugin.py` 对拍），zip 用系统自带的 `tar.exe` 解。开关存在
`HKCU\Software\Nova\NovaPluginsEnabled`（id → DWORD），迁移标记是同名的 DWORD。原来的待办：
- Lua 同 macOS（`nova_quanpin.lua`、`nova_raw_keys.lua`），前端按选中的插件设 `nova_layout`、`nova_plugins_gen`，
  并把 `zrm`、`quanpin`、`flypy`、`mspy`、`sogou` 开关设对；还在用 `nova_shuangpin.txt` 的地方改读插件。
- 按 `NovaPlugins.swift` 的规则写一份 C++/C# 校验（或调用 `novaplugin.py`）；辅助码的覆盖率要用 `nova_wx.base` 词条表。
- 换辅助码时按插件的 `codes.tsv` 生成词库（现在读的是 `nova_aux/<方案>.txt`）。
- 设置里的插件页、`.novaplugin` 文件关联（`WeaselDeployer.exe /importplugin`）和同样的两步迁移。
- 开关语义和 macOS 一样：同样的默认开列表，只记用户动过的开关，导入时打开，关了的不出现在输入方式里，
  正在用的关不掉；辅助码选择并进「输入方式」页，「管理插件…」跳到插件页。
- 托盘菜单的「双拼键位图」窗口：按上面「键位图」一节的规则从 keys.tsv 推（内置的也一样，manifest 里没有 keymap）。
- 增强功能（双拼简拼、末尾声母简拼、始终列出末词备选等）已迁入官方插件市场，本体不再维护 `sp_abbrev` / `last_alts` 开关。
- 设置里加「关于」页，内容同 macOS（版本、nova-update、仓库链接、QQ 群、许可、致谢），不联网。
