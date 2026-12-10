# Nova 插件格式（设计稿 + 实现规格）

状态：11 种插件类型都已定义，并有统一校验。它们是双拼方案（`shuangpin`）、辅助码（`aux`）、形码（`table`）、词库（`dict`）、主题（`theme`）、键位映射（`keymap`）、短语（`phrase`）、Lua 钩子（`hook`）、拼写规则（`algebra`）、符号与标点（`punct`），以及第三方语言模型（`model`，`1.0.6`）。所有类型都可以带一份可选的 `README.md`。

校验有三份实现，规则逐条对齐：`scripts/novaplugin.py`（CI 和 nova-plugins 用）、`sources/NovaPlugins.swift`（macOS）、`nova-windows/include/NovaPlugins.h`（Windows）。本文写的「校验」指这三份；「运行时」指 `nova-schema/lua/*.lua`、`nova-lm/nova_lm.cc` 等实际读插件的代码。和最初设计不同、或设计时没写到的地方，见文末「实现说明」。

| 版本 | 插件类型 |
|---|---|
| 1.0.5.5 | 双拼方案（`shuangpin`）、辅助码（`aux`）、形码方案（`table`）、词库（`dict`）、主题（`theme`）、键位映射（`keymap`）、短语（`phrase`）、Lua 钩子（`hook`）、拼写规则（`algebra`） |
| 1.0.6 | 第三方语言模型（`model`）、符号与标点（`punct`）、全类型插件可选 `README.md`、独立插件中心（`NovaPlugins.app`） |

## 原则

1. **数据插件只是数据，钩子插件跑在沙盒里。** 除 `hook` 外的 10 种插件只装码表、配置、模型文件和一份 `manifest.yaml`。带脚本或可执行文件扩展名（`.lua`、`.py`、`.sh`、`.js`、`.dll`、`.exe`、`.bin` 等）的文件一律拒绝。`hook` 插件里唯一允许的脚本是 `hook.lua`；它也可以带其他数据文件，用 `nova.read_file` 读。`hook.lua` 跑在 Lua 沙盒里，有调用配额，`ctx` 和候选都是只读代理，不能访问 OS 和 IO。导入时还会静态扫描，引用了危险全局符号就拒绝。详见「Lua 钩子插件」。
2. **内置方案也是插件。** 内置的双拼方案和辅助码按同一格式打包进 app，和用户导入的插件走同一套代码。以后加方案不用改代码。
3. **两个平台同一格式。** 同一个插件文件夹在 macOS 和 Windows 上都能导入。所以任何类型的插件，文件名都不能用 Windows 保留设备名，见下文。
4. **第三方模型由用户自担风险。** 引擎在运行时不限制模型的内存和速度。插件中心有下载上限：模型包最大 4 GiB，其他插件包最大 32 MiB。从本地文件或文件夹导入时不查大小。

## 存放位置

| | 内置插件 | 用户插件 |
|---|---|---|
| macOS | `NovaSquirrel.app/Contents/SharedSupport/plugins/<id>/` | `~/Library/NovaSquirrel/plugins/<id>/` |
| Windows | `<安装目录>\data\plugins\<id>\` | `%APPDATA%\Nova\plugins\<id>\` |

用户插件和内置插件 `id` 相同时，用户插件优先；类型不同时不用这个用户插件。导入就是校验通过后，把文件夹（或 `.novaplugin`/`.zip` 解开的内容）复制到用户插件目录。

## manifest.yaml

```yaml
id: shouda              # 小写字母、数字、- 和 _，1–64 个字符，须与文件夹名一致（quanpin 保留）
type: shuangpin         # shuangpin | aux | table | dict | theme | keymap | phrase | hook | algebra | model | punct
name: 首道双拼           # 设置里显示的名字
version: 1.0.0
author: 某某
license: CC-BY-4.0
description: 一句话简介  # 可选
homepage: https://…     # 可选
source: rime-wanxiang v18.2.1   # 可选：数据来源
min_nova: 1.0.6         # 可选：最低 Nova 版本
api_version: 2          # 可选：1 或 2
files:                  # 插件里的每个文件和它的 SHA-256。不在列表里的文件、列了却不存在的文件，都拒绝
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
  - `theme`：`appearance`（`light` | `dark`）。校验会查这个值，但运行时不读，深浅以 `theme.yaml` 为准
  - `keymap`：`bindings`。白名单允许写，但运行时不读。按键绑定只从 `keys.yaml` 读
  - `hook`：`priority`（`-1000..1000`）、`hook_point`、`capabilities`（`clear_composition`、`override_empty_tree`）
  - `algebra`：`mode`（`append` | `replace`，默认 `append`）
  - `model`：`arch`、`role`、`tokenizer`、`context`、`tau`、`repick_tau`、`reranker_weight`、`eval`、`charmap`、`rare`（哪些真正生效见「模型插件」）
  - `phrase`、`punct`：无额外顶层字段。
- manifest 只支持 YAML 的一个子集：顶层写「键: 值」，值可以是标量、`[a, b]` 或 `{a: b}`；「键:」后面空着时，下一层缩进正好 2 个空格。缩进不能用 Tab，也不能有非 ASCII 空白字符。
- **版本比较只看数字。** 版本号里连续的数字取出来按段比较，其他字符都忽略：`1.0.6-beta` 当作 `1.0.6`，`1.0.6.0` 比 `1.0.6` 新。`min_nova` 比当前 Nova 新时拒绝导入；插件中心按 registry 里的 `min_nova_version` 拒绝下载。

**文件名规则（所有类型通用）：**
- 文件名匹配 `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`，不能有子文件夹和链接。
- 文件名不能是 Windows 保留设备名，带不带扩展名都算：`CON`、`PRN`、`AUX`、`NUL`、`COM1`–`COM9`、`LPT1`–`LPT9`，不分大小写。比如 `aux.tsv`、`con.txt` 都会被拒绝。三端校验器都拦。
- `.gguf`、`.json` 只允许出现在 `type: model` 插件里。

`type` 不同，必须有的文件也不同，见下面各节。

### 各文件的空行和注释

| 文件 | 空行 | `#` 注释行 |
|---|---|---|
| `keys.tsv`（shuangpin） | 不允许 | 不允许 |
| `codes.tsv`（aux） | 不允许 | 不允许 |
| `table.tsv`（table） | 允许 | 不允许 |
| `words.tsv`（dict） | 允许 | 允许（行首 `#`） |
| `phrases.tsv`（phrase） | 允许 | 允许（行首 `#`） |
| `rules.tsv`（algebra） | 允许 | 允许（行首 `#`） |
| `theme.yaml`、`keys.yaml`、`symbols.yaml` | 允许 | 允许（YAML 注释：行首 `#`，或前面有空白的 `#`） |

文件末尾可以有一个换行；文件开头的 UTF-8 BOM 会被忽略。

### 可选说明文档（`README.md`，所有类型通用）

任何类型的插件都可以附带一份可选的 `README.md`：
- 必须是合法的 UTF-8 文本，体积不超过 **256 KB**。
- 和插件里的其他文件一样，必须列进 `manifest.yaml` 的 `files:`，SHA-256 要对。
- 插件中心会在详情区显示 `README.md` 的内容。

### 可视化设置（`settings`）

`settings:` 下每一项是 `<键>: {type: …, label: …, default: …}` 这样的流式映射。键只能用字母、数字和 `_`，长度 1–64。`type` 只能是这三种：
- `bool`：`default` 只能是 `true` 或 `false`。
- `slider`：要写 `min`、`max`、`default`，且 `min < max`、`min ≤ default ≤ max`；`step` 可选，写了必须是正数。
- `select`：`options` 写成 `值:名称|值:名称`，值不能重复；`default` 必须是其中一个值。

每一项都要有 `label`。钩子插件在运行时读全部值（`nova.settings` / `nova.get_setting`）；符号插件只读 `lead`（前导键，见符号插件一节）；其他类型不读。

## 双拼方案插件（`type: shuangpin`）

Nova 内部始终用自然码编码。其他双拼方案每两个键查一次表，得到音节，再从 `nova_quanpin.txt` 查出自然码编码，见 `lua/nova_quanpin.lua`。所以一份双拼方案就是一张「两个键 → 音节」的表。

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

**`codes.tsv`**：每行 `<字>\t<辅助码>`，几个辅助码用逗号隔开。文件名用 `codes.tsv`，因为 `aux` 是 Windows 保留设备名，见「旧版 `aux.tsv`」。

```
你	re
好	nz,nv
```

- 第一列正好一个字（一个 Unicode 码位）。
- 每个辅助码**正好两个**小写字母（`[a-z]{2}`）。原因见「实现说明 · 辅助码」。
- 同一个字只能出现一行。不能有空行和注释行。
- 一个字的辅助码在所有词里都一样。

**导入校验：**
- 覆盖词库里 99% 以上的字（按字在词条里出现的次数算）。没覆盖的字仍能打，只是不能用辅助码筛选。
- 列出缺码最多的 20 个常用字（提示，不拒绝）。

**选用后：** 和现在换辅助码一样，用 `nova_wx.base.txt` 加这张表，在本机重新生成词库（`NovaAuxGen.generate`）。

**旧版 `aux.tsv`：** 1.0.5.5 及更早的辅助码插件，表文件叫 `aux.tsv`。
- macOS：启动扫描用户插件目录时，会把旧插件的 `aux.tsv` 改名为 `codes.tsv`，并同步改 `manifest.yaml` 里 `files:` 的键（内容和 SHA-256 不变）。导入旧 `.novaplugin` 时也先在内存里这样改再校验。内置插件不做这一步。
- Windows：解包前就拒绝带 `aux.tsv` 的包，提示把它改名为 `codes.tsv`、同步改 `files:` 后重新打包。
- `novaplugin.py` 不做迁移，直接按保留设备名报错。

**从万象继承的方案：** 汉心、虎码、五笔、首右、首右+、万象。

**全拼也能用辅助码。** 设置的帮助页单独写一节，例子用全拼（`niRE`、`` ni`re `` 都是「你」）。

## 形码方案插件（`type: table`）

形码插件（如五笔 86）选用后成为一种「打法」：在「输入方式」页的打法列表里，排在双拼方案和全拼后面。选中后，app 把会话属性 `nova_layout` 设成插件 id，`nova_layout_type` 设成 `table`，由 `lua/nova_table.lua` 接管按键和候选。

**`table.tsv`**：每行 `<编码>\t<字词>`，UTF-8。

```
a	工
aa	式
aaaa	工
```

- 正好两列，两列都不能空。编码里的每个字母都要在 `alphabet` 里，长度不超过 `max_code_len`。
- 可以有空行；**不支持注释**，`#` 开头的行会因为编码不在字母表里报错。
- 至少 100 条有效词条。格式错误的行只逐条列出前 5 行，其余的汇总成一句。
- 一个编码可以对应多个字词，多行写即可；同一编码、同一字词重复的只算一条。

**manifest 里另加的可选字段：**

| 字段 | 默认 | 规则 | 含义 |
|---|---|---|---|
| `max_code_len` | `4` | 单个数字 `1`–`6`（`04`、`+4` 都不行） | 最长码长。连续打字母时，打满这么多个字母自动切块 |
| `alphabet` | `abcdefghijklmnopqrstuvwxy` | 非空，只含 `a`–`z` | 编码用的字母。不在里面的字母不当编码 |
| `delimiter` | `;` | 正好一个可见 ASCII 符号（0x21–0x7E），不能在 `alphabet` 里；空字符串也报错 | 手动断开短码，比如 `q;shsvny;`。不在组词时按它照常输出这个符号 |

**候选怎么排：** 同一编码下的候选**不是**严格按文件顺序排的。`nova_table.lua` 的 `options()` 给每个候选算一个分，由三部分组成：
- Nova 自带 `nova_lexicon.txt` 里的词频。
- 文件里的先后：排第 i 个的扣 `0.9·ln(i)`。
- 用户在这个编码下选过它的次数，记在用户目录的 `nova_table_choices.tsv`。

分数相同时按文件顺序。多块整句再交给下游的语言模型重排。所以文件顺序只是一个先验：排得越前，越容易靠前。

**交互（运行时）：**
- 只有一块且有重码时，用普通候选列表，数字键直接选。有多块时输出词块树（`nova_tree`），Tab / Shift+Tab 在块之间移动焦点，焦点块里按 1–9 选词。选过的词会被记住。
- 大写字母（如 `RCC`、`V2`）直接当英文缩写混输；反引号 `` `...` `` 括起来的小写或带空格的英文原样输出。
- keymap 插件在形码下支持这些动作：三个 toggle、`commit`、`backspace`/`delete_char`/`cancel`、`home`/`end`、`focus`、`page`、`select_char`、`cycle_alt`、`delete_word`、`select_num`。toggle 以外的动作只在输入中、且不在英文模式时生效。`kill_line`、`kill_block`、`transpose` 在形码下不做事，只吞掉按键。`letter`、`syllable`、`resize` 在形码下没有对应处理。

## 词库插件（`type: dict`）

- 必须包含 `words.tsv`：UTF-8 文本，空行和行首 `#` 的注释行都忽略，至少 1 条有效词条。格式错误的行只逐条列出前 5 行。
- 可选清单字段 `lang`（`zh` 或 `en`，默认 `zh`）。

**`lang: zh`：** 每行 `<词>\t<空格分隔的小写全拼>[\t<非负整数权重>]`。
- 字数按 Unicode 码位数算（三端一致），必须等于音节数。
- 音节按 `nova_quanpin.txt` 的写法，ü 写成 `v`（`lv`、`nve`）。校验时如果给了音节表，表外音节只提示「加载时会跳过」，不拒绝。运行时这一整条都不加载。
- 运行时（`lua/nova_dicts.lua`）：
  - 全拼转成自然码编码后，并进整句解码。所有打法共用，开关后立刻生效，不用重新编译主词库。
  - 权重不写时默认 **100**。几个词库插件里有同一个词、同一个读音时，取最大的权重。
  - 同一个编码按权重从高到低只留前 **20** 个词，权重相同按字典序。

**`lang: en`：** 每行 `<英文单词>[\t<非负整数权重>]`，单词须匹配 `^[A-Za-z][A-Za-z0-9'.-]{0,63}$`。
- 运行时（`lua/nova_english.lua`）：这些词加进中英混输的英文词表，用来判断一串字母是不是英文词。
- 权重被忽略，单词一律转成小写。
- 少于 3 个字母的词，只认内置的一小组两字母词（`ok`、`ai`、`ui`、`js` 等），其余的忽略。
- 上屏的是用户实际打的字母，不按词库改大小写。
- 只在「中英混输」开着时参与混输判断。

## 主题插件（`type: theme`）

- 必须包含 `theme.yaml`：非空的 UTF-8 YAML 文件，必须有 `name:` 字段，不能有未知字段（错误最多逐条列出 5 个）。
- `theme.yaml` 允许的字段：
  - 顶层：`version`、`name`（必填）、`author`、`appearance`（`light` | `dark`）、`font`、`shape`、`colors`。
  - `font`：`face`、`mono`、`size`。
  - `shape`：`card_radius`、`chip_radius`、`edge`、`chip_padding`、`column_gap`、`row_height`、`chip_height`。
  - `colors`：`blue`、`purple`、`orange`、`green`、`chip_text`、`focus`、`focus_text`、`alt_fill`、`alt_hover`、`card`、`text`、`dim`、`share`、`branch`。
- **深浅只看 `theme.yaml` 的 `appearance`。** 不写时按深色算。manifest 里的 `appearance` 只做校验，运行时不读。
- **颜色写法：** 6 位或 8 位十六进制，`RRGGBB` 或 `RRGGBBAA`，`#` 可有可无，8 位时最后两位是透明度。带 `#` 时必须加引号，比如 `blue: "#4a90e2"`：不加引号时，`#` 开头的值会被当成注释，读出来是空的。
- **数字会被夹到范围内**（`nova-ui/src/theme.cc`）：

  | 字段 | 范围 | 默认 |
  |---|---|---|
  | `font/size` | 10–40 | 15 |
  | `shape/card_radius` | 0–24 | 10 |
  | `shape/chip_radius` | 0–16 | 6 |
  | `shape/edge` | 2–30 | 10 |
  | `shape/chip_padding` | 2–24 | 8 |
  | `shape/column_gap` | 0–40 | 12 |
  | `shape/row_height` | 1.1–2.5（字号的倍数） | 1.5 |
  | `shape/chip_height` | 1.1–2.5（字号的倍数） | 1.6 |

  没写的字段用默认值。值看不懂（颜色格式不对、数字不是数）时，这一行跳过并记一条问题，字段保持默认。
- **id 撞名：** 主题列表先列 app 自带和用户 `nova_themes/` 目录里的主题，再列开着的主题插件。插件 id 和已有主题 id 相同时，这个插件**不显示**。
- 主题插件在列表里显示 `theme.yaml` 的 `name`，为空时显示插件名。

## 键位映射插件（`type: keymap`）

- 必须包含 `keys.yaml`：非空的 UTF-8 YAML 文件，缩进不能用 Tab。
- 运行时（`lua/nova_hotkeys.lua`）只读 `keys.yaml`，manifest 里的 `bindings` 不读。
- `keys.yaml` 里可以写两类内容：
  - **预设覆盖**（顶层）：`letter`、`syllable`、`focus`、`resize` 四个动作，各自选一组键。`letter` 和 `syllable` 可选 `plain`、`alt`、`ctrl`、`shift`；`focus` 可选 `tab`、`shift`、`alt`、`ctrl`、`plain`；`resize` 可选 `brackets`、`comma`、`shift`。写了别的值，运行时会忽略，校验不报错。
  - **开关 `pending_punctuation: true`**（市场插件「标点暂存」，1.0.6+）：任一启用的 keymap 插件写了就打开。运行时在 `lua/nova_pending_punctuation.lua`：中文标点把当前一句连同标点存进属性 `nova_pending_prefix` 并清空输入；librime 补丁让 `GetCommitText` / `GetPreedit` / `CommitText` 带上这段前缀、`IsComposing` 在只有前缀时也为真；`nova_lm` 把它接在上文后面打分。只剩前缀时空格/回车整段上屏，退格撤回上一次暂存，Esc 清空；切英文、`commitComposition`（切应用）时前缀照常上屏。核心 Lua 里判断「有没有正在打的编码」一律看 `ctx.input`，不用 `is_composing()`（`nova_pairs` 除外：有前缀时不该把退格当成删配对符号）。
  - **开关 `sp_mixed: true`**（双拼简拼混输，1.0.6+）：任一启用的 keymap 插件写了就打开（`nova_hotkeys.sp_mixed`；测试也可设属性 `nova_sp_mixed=1`）。运行时在 `lua/nova_quanpin.lua`：自然码也走转码层（转码是原样）；改动时整串重切。`sp_slide` 滑动切分（两键成音节取音节，否则单键作声母 + `V`，末尾单键也作声母进整句，只有整段就这一个键时是待定音节，归 `sp_single_letter`）。末尾单键简拼的身份只在 `publish` 里定一次，写进属性 `nova_qp_tail`（当时整串编码）：`nova_sentences` 据此保留前面的词、只把最后一个词和猜的字一起解码，并把猜字前的树存进 `nova_tree_base`，`nova-lm` 同样存下猜字前的记忆（块稳定计数、音节数、人名合并标记、首选整句），离开这一步时两边都放回去，下一键和不开插件时一样；`sp_pure` 纯简拼：偶数长度、按两键对齐没有一对是音节、每对两个声母用独立 `script_translator` 查得到两字词（不算整句候选，按编码缓存 512 条）时整串按声母。已打的键按两键能切成完整双拼时，和不开时逐键逐字节一致（门禁比偶数个键的状态，含块稳定计数）；后面紧跟大写（辅助码）的字母段不滑动；紧挨着用户打的分隔符 `'` 的单独一个键当声母（`sp_slide` 的 `closed` 与 `after_abbr`）。门禁 `scripts/test-sp-mixed.sh`。见 AGENTS.md 一.1.4。
  - **开关 `sp_single_letter: true`**（市场插件「双拼单键出字」，1.0.6+）：任一启用的 keymap 插件写了就打开（`nova_hotkeys.sp_single_letter`）。运行时在 `lua/nova_sentences.lua`：双拼只打一个键、还没有词块时，默认把树设成空行、首选换成原样字母（面板不显示）；开关打开时跳过这一步，树为空、面板显示普通候选列表，首选是引擎按这个键补全的字。门禁 `scripts/test-sp-single-letter.sh`。
  - **`bindings:` 自定义绑定**：每行 `<按键>: <动作>[:<参数>]`。
- 支持的 21 种动作：
  - `letter`（`±1`，逐字母移动光标）
  - `syllable`（`±1`，按音节移动光标）
  - `focus`（`±1`，切换焦点词块）
  - `resize`（`±1`，伸缩焦点词块）
  - `toggle_ascii`（中/英文切换）
  - `toggle_punct`（中/英文标点切换）
  - `toggle_full_shape`（全/半角切换）
  - `page`（`-1` 上一页 / `1` 下一页）
  - `select_char`（以词定字：`-1` 首字 / `1` 末字）
  - `commit`（上屏当前首选）
  - `select_num`（`1..9`，按序号选备选；必须带参数）
  - `delete_word`（删词/遗忘用户偏好）
  - `home` / `end`（光标移到句首 / 句尾）
  - `cycle_alt`（`±1`，在焦点块的备选里上下循环）
  - `backspace` / `delete_char`（删光标前 / 后一个字母）、`cancel`（清空输入）
  - `kill_line`（删掉光标到末尾的字母）、`transpose`（交换光标两侧的字母，光标在末尾时交换最后两个）
  - `kill_block`（`-1` 删光标前那个词块的字母 / `1` 删光标后那个词块的字母）
  - 带方向的动作不写参数时按 `1` 算；不带方向的动作不能写参数。
- **按键写法与安全规则：**
  - 修饰键写在前面，用 `+` 连接：`ctrl`/`control`、`alt`/`option`/`opt`/`meta`、`shift`。
  - **可以不带修饰键**的键：方向键 `left`、`right`、`up`、`down`，`home`、`end`，`page_up`（`pageup`、`pgup`），`page_down`（`pagedown`、`pgdn`），`delete`（`del`），以及 `f1`–`f12`。
  - **必须带 `ctrl` 或 `alt`** 的键：任何单个可打印 ASCII 字符（字母、数字、标点），以及 `tab`、`iso_left_tab`、`return`/`enter`、`backspace`、`escape`/`esc`、`space`、`comma`、`period`、`bracketleft`、`bracketright`、`semicolon`、`minus`、`equal`、`slash`、`backslash`。这些键只加 `shift` 不够，比如 `shift+space`、`shift+a` 都拒绝。可以不带修饰键的键加上 `shift`（如 `shift+left`）是允许的。
  - 带 Cmd（super）的按键不处理。
- **生效时机：**
  - 插件绑定默认只在**输入中（composing）**生效。
  - `toggle_ascii`、`toggle_punct`、`toggle_full_shape` 在空闲时也能用，但仅限两种按键：功能键 `f1`–`f12`，或同时按两个修饰键（`ctrl+alt`、`ctrl+shift`、`alt+shift`）。只带一个修饰键的组合在空闲时不触发，免得抢系统快捷键。
- **冲突：** 几个 keymap 插件绑了同一个键、或改了同一个预设时，后加载的覆盖先加载的，并记日志。加载顺序就是插件列表的顺序（见「实现说明 · Lua 怎么知道用哪个方案」）。插件绑定优先于设置里选的预设。

## 符号与标点插件（`type: punct`）

- 必须包含 `symbols.yaml`：UTF-8 YAML 文件，至少 1 条 `/<分类>: <符号或列表>` 映射。
  - 键名须匹配 `^/[a-z]{1,16}$`，而且**不能以 `o` 或 `u` 开头**（禁止 `/o…`、`/u…`）。
  - 值可以是单个符号、流式列表 `["§", "#", "※"]`，或者下一行起缩进的 `- 项` 块列表。
  - 值里可以写日期模板占位符（见短语插件），打字那一刻展开；单引号里的反斜杠原样保留（`'¯\_(ツ)_/¯'`）。
- 本体从 1.0.6 起不再内置符号表、日期时间、表情：`symbols.yaml` 的 `punctuator/symbols` 清空，recognizer 去掉 `date`，
  改成市场插件「符号大全」（`symbols`）、「日期时间」（`datetime`）、「表情」（`emoji`）。三个插件默认 `o` 引导时，
  166 个编码的候选和 1.0.5 内置逐项一致（`/hi` 一条例外：内置那条被 Rime 的 YAML 解析截断了，插件按源文件原样）。
- 运行时（`lua/nova_phrases.lua`）：
  - **前导键**看插件设置 `lead`（manifest `settings` 里声明，用户在插件中心选，存 `plugin_settings/<id>.tsv`；读法经
    `nova_hooks.plugin_settings`，值不在 `options` 里按默认）：
    - `o`（默认）：`/fh` 打 `ofh`。全拼和别家双拼下，`lua/nova_quanpin.lua` 把启用插件的 `o<分类>` 整段原样交过来，不切音节
      （`o` 加一个字母正好是当前打法的合法音节时除外）。
    - `slash`：`/fh` 打 `/fh`，候选由 recognizer 的 `punct` 段给出。只要有一个启用的 punct 插件选了 `slash`，
      `lua/nova_symbol_lead.lua`（processor，在 `ascii_composer` 之后、形码和全拼换码之前）接管空输入时的 `/`：
      `/` 进输入框、第一个候选是 `/` 对应的标点（通常「、」）；字母能接成选了 `slash` 的分类名开头就收；接不上就上屏「、」，
      重送之前收的字母，当前键往后传（`/nihk` → 「、你好」）；接数字、标点先上屏「、」再让这个键往后走（数字交给应用插入）；
      `//` 是「、」加新的 `/`；分类名后接标点先上屏第一个符号；打到一半没有候选时空格原样上屏、数字不起作用。上屏「、」时先上屏再清空输入，标点暂存的前文一起上屏。输入中按 `/`、英文标点、英文模式不管。
      没有插件选 `slash` 时 `/` 照旧按下即上屏顿号。回放测试：`scripts/test-symbol-plugins.sh`。
  - 同一分类在多个插件里时合并：带 `{{模板}}` 的排前，其余按插件列表顺序，同样的符号只出一次。
  - 插件开关、导入、改设置（都会让 `nova_plugins_gen` 变）后立即重读，不用重启。
- **和英文词撞码：** 中英混输开着时，`o<分类>` 是两个字母的英文词（`ok`、`on`、`of`、`os`）或 `off` 时不出这组符号；
  更长的（`osx`、`open`）照常出。混输关着时都出。`/` 引导不受影响。

## 短语插件（`type: phrase`）

- 必须包含 `phrases.tsv`：UTF-8 文本，每行 `<短语>\t<编码>`，编码只能是小写字母 `[a-z]+`。正好两列；空行和行首 `#` 的注释行忽略；至少 1 条有效记录。
- 运行时（`lua/nova_phrases.lua`）：
  - **整段输入正好等于编码**时才出，不做前缀匹配。
  - 出的时候排在拼音整句前面，按这个顺序：用户自己的 `nova_phrases.txt`、短语插件（多个插件按列表顺序，插件内按文件顺序）、符号插件。同样的文字只出一次。
  - 短语和符号插件里可以写模板占位符，出候选时替换，可以拼着写（`{{date}} {{time}}`）：
    - `{{date}}`（YYYY-MM-DD）、`{{date_cn}}`（YYYY年M月D日）
    - `{{time}}`（HH:MM）、`{{time_sec}}`（HH:MM:SS）
    - `{{weekday}}`（星期X）、`{{year}}`、`{{month}}`、`{{day}}`
    - `{{timestamp}}`（Unix 秒）
    - `{{date_slash}}`（YYYY/MM/DD）、`{{date_compact}}`（YYYYMMDD）、`{{date_md_cn}}`（M月D日）、`{{date_zh}}`（二〇二六年十二月九日）
    - `{{time_cn}}`（H点MM分）、`{{weekday_short}}`（周X）

    不认识的占位符原样保留。

## Lua 钩子插件（`type: hook`）

- 必须包含 `hook.lua`：UTF-8 Lua 文件，返回一个表，里面放可选的回调：
  - `on_key(key, ctx)`：返回 `true`/`1` 吃掉按键，`0` 拒绝，`nil`/`false`/`2` 放行。
  - `on_translate(input, seg, ctx)`：返回候选列表，元素可以是字符串、`{text, comment, type, quality, …}` 表，或 Candidate。
  - `on_filter(cands, ctx)`：必须返回新的列表才生效，原地改不算；返回 `nil` 表示不改。
  - `on_commit(text, ctx)`：上屏后通知。
  - `on_idle(ctx)`：用户停下打字、到了 `nova.request_idle` 设的时间时触发，之后自动重跑过滤。
- 可选清单字段：
  - `priority`：`-1000..1000` 的整数，默认 `0`。数值越大越先执行，同级按加载顺序。
  - `hook_point`：只挂这些回调。可以写列表，也可以写逗号分隔的字符串，取值是 `key`/`translate`/`filter`/`commit`/`idle`，带不带 `on_` 前缀都行。
  - `api_version`：`1` 或 `2`，默认 `2`。运行时跳过大于 2 的插件。
  - `capabilities`：显式声明的能力，有 `clear_composition` 和 `override_empty_tree` 两种。
  - `settings`：可视化设置项，见上文。
- 导入时静态扫描 `hook.lua`：去掉注释和字符串后，只要还引用了 `os.`、`io.`、`package.`、`debug.`、`require(`、`dofile(`、`loadfile(`，就拒绝导入。
- 插件里不能有 `hook.lua` 以外的 `.lua` 或其他脚本、可执行文件。

### 沙盒提供的 API

- **全局：** 运行时（`lua/nova_hooks.lua`）只给这些：
  - `math`（去掉了 `randomseed`）、`string`（`rep` 有上限）、`table`、`utf8`
  - `ipairs`、`pairs`、`next`、`tonumber`、`tostring`、`type`、`select`
  - `pcall`、`xpcall`（吞不掉超限错误）、`error`、`assert`
  - 只读的 `nova` 表。
- **`nova` 表：** `id`、`dir`、`read_file`、`settings`、`get_setting`、`storage`、`lookup`、`lookup_pinyin`、`layout`、`sp_to_zrm`、`sp_initial`、`sp_keys`、`commit_text`、`clear_composition`、`request_idle`、`is_idle`、`set_alt_gate`、`alt_gate_allow`、`services`、`tree`、`now_ms`、`random`。
- **`ctx` 代理：** 只读。可以读：
  - `input`、`caret_pos`
  - `is_composing()`、`get_commit_text()`、`get_option(k)`
  - `get_property(k)`，只限白名单里的 `nova_tree`、`nova_qp_raw`、`nova_layout`、`nova_layout_type`、`nova_cursor`、`nova_idle_state`、`nova_idle_ms`、`nova_plugins_gen`。

  往 `ctx` 写任何字段都会报错。
- **候选代理：** `on_filter` 拿到的候选是只读代理，可以读 `text`、`comment`、`type`、`start`、`_start`、`_end`、`quality`、`preedit`，写会报错。
- **`nova.read_file(rel)`：** 只能读插件自己目录里的文件。绝对路径、`..` 都拒绝。
- **`nova.storage`：** 每个插件一份键值存储，存在用户目录的 `plugin_data/<id>.tsv`。值存成字符串。上限：
  - 键 1–128 字节，单个值不超过 4096 字节。
  - 最多 1000 个键，总共不超过 64 KiB。超了 `set` 返回 `false`。
- **`nova.services`：** 插件之间共享数据的注册表，有三个接口：
  - `register(name, value)`：只收纯数据（字符串、数字、布尔，以及由它们组成的表，嵌套最多 8 层，表的键只能是字符串或数字）。写入时深拷贝。带函数、userdata、线程的直接返回 `false`。几个插件注册同一个名字会记一条冲突。
  - `unregister(name)`
  - `get(name)`：返回 `{ {plugin_id, value}, … }`，`value` 也是深拷贝，只列没被禁用的插件。

  只传数据是为了防止插件 B 调用插件 A 导出的函数，借用 A 的能力和配额。
- **`nova.tree.blocks(ctx)`：** 把词块树解析成列表。每项有：
  - `index`、`flags`、`from`、`to`、`key`、`text`
  - `pinned`、`focused`、`overview`
  - `typo`（`t` 标记：打错键尾块）、`aux`（`x` 标记：辅助码筛字）
  - `alts`：每个备选是 `{text, to, from, code}`。
- **`nova.tree.add_alts(ctx, block_idx, alts, opts)`：** 给一个词块追加备选，见下面「强制规则」。`opts.max_alts` 是这个块的备选总数上限，会被夹到 1–9，默认 9。`opts.open_overview ~= false` 时，如果当前没有焦点块、也没有别的块在显示备选列，就给目标块加 `o` 标记，让它的备选直接带数字显示。
- **`nova.tree.clear(ctx)`：** 要声明 `override_empty_tree`，而且只能清空**空**词块树。
- **`nova.now_ms()`：** 单调时钟的毫秒数，只能用来算时间间隔，不能当墙钟时间戳存进 `nova.storage`。宿主提供单调时钟；没有时，从第一次调用起按秒级精度相对计数。

### 强制规则（沙盒在代码里拦）

以下几条由 `nova_hooks.lua` 和宿主强制执行，插件绕不过去：

1. **不能直接改输入串和会话状态。** `ctx` 是只读代理，写 `ctx.input`、调 `set_property`、`clear` 都做不到。插件只能通过 `nova` 的接口间接改：`tree.add_alts`、`tree.clear` 写词块树，`request_idle` / `set_alt_gate` 设停顿计时，`clear_composition`（要声明能力）清空输入，`commit_text` 上屏。
2. **不能换首选。** 这条只在 `on_filter` 里检查：
   - 存在词块树时，插件返回列表的第一项必须和原来的 `cands[1]` 是同一个对象（`rawequal`），同文本的伪造对象也不行，否则这个插件这次的返回整个作废，并记日志。
   - 没有词块树时也一样，除非插件声明了 `override_empty_tree`。
   - `on_translate` 产出的候选不受这条约束，见下文「约定」。
3. **辅助码和错键尾块优先，`add_alts` 一律拒绝。** 以下两种情况，`nova.tree.add_alts` 直接返回 `false`，什么都不挂：
   - `ctx.input` 去掉全拼简拼占位符 `V` 后仍有大写字母（即辅助码），或含反引号（与 AGENTS.md 一.1.3 的判断一致）。
   - 任一词块的标记头带 `x`（辅助码筛字）或 `t`（打错键尾块）。
4. **`add_alts` 的字段会被清洗。**
   - 备选文字和 `code` 里的控制字符（`\t`、`\n`、`\31` 等）都会被删掉。
   - 插件自己给的 `to`/`from` 必须是 `0..#input` 内的整数，而且 `from < to`，否则这一条备选丢掉。不给时用词块自己的位置。
   - 和主文字或已有备选重复的不挂。
5. **`services` 只传数据。** 见上文。
6. **`commit_text` 只能在 `on_key` / `on_idle` 里调用。** 在其他回调里调用返回 `false`，不上屏。
7. **配额。** 每次回调调用：
   - **50,000 条**累计指令上限（`debug.sethook` 每 1000 条计一次）。
   - **256 次**宿主调用上限。只计走 `run_trusted` 的接口：`lookup`、`lookup_pinyin`、`layout`、`sp_to_zrm`、`sp_initial`、`sp_keys`。
   - **64 次**词典查询上限：超过后 `lookup` / `lookup_pinyin` 直接返回空表 `{}`，不报错。每次最多返回 32 条，默认 8 条。
   - **8 MiB** 单次回调增量内存上限：由宿主的 `lua_Alloc` 强制。这需要编进 `nova-lm/librime-lua-gc.patch` 提供的 `nova_set_mem_limit`；macOS 的 `scripts/build-librime.sh` 和 Windows 的 `win-setup/build.bat` 都会打这个补丁。宿主调用期间暂停计数，核心词库不受限。
   - `string.rep` / `:rep()` 单次输出不超过 65,536 字节。

   超过指令、宿主调用或内存上限，或者回调本身报错，插件都会被**禁用**，记日志，一直到插件列表重新加载（`nova_plugins_gen` 变化）为止。`pcall`/`xpcall` 吞不掉超限错误。
8. **能力要先声明。** 没声明就调 `clear_composition`、`tree.clear` 会报错；插件没有自己 `pcall` 住这个错误时，会因此被禁用。
9. **静态扫描。** 导入时拦截危险全局符号，见上文。

### 约定（沙盒不拦，靠作者遵守、靠评审和对拍）

这些规则来自 `nova-ime/AGENTS.md` 一.1，代码里没有完全拦住：

- 增强扩展（双拼简拼、句末声母补全、邻键/顺序纠错、英文缩写等）要做成 `on_filter` 后置只读查词，用 `nova.tree.add_alts` 挂成备选。不要用 `on_translate` 产出可能抢首选的候选：`on_translate` 的候选可以自带 `quality`，沙盒不拦，可能影响排序和首选。
- **辅助码与错键尾块优先，钩子提前返回。** 只要 `info.input:gsub("V", ""):find("%u")` 为真，或者词块树里有 `x` / `t` 标记，所有增强钩子都应该立刻原样返回 `cands`。沙盒只保证这时 `add_alts` 挂不上；插件在 `on_filter` 里删改其他候选、在 `on_translate` 里产出候选，沙盒都不管。
- **完整双拼零打扰。** `sp-jianpin` 这类插件，在没有聚焦的词块（`not info.focused`）、而整串输入已经能切成完整双拼（偶数长度，且 `nova.sp_to_zrm(raw, info.id) ~= nil`）时，不能主动弹出跨音节的简拼备选。这条完全靠插件自己检查。
- 主解码器和语言模型的输入输出，必须和没装插件时一致；不要往主 `speller/algebra` 注入全局单声母 `abbrev` 规则。

## 拼写规则插件（`type: algebra`）

给全拼和双拼方案提供自定义模糊音 / 拼写规则。可选清单字段 `mode: append`（默认）或 `mode: replace`。

- 必须包含 `rules.tsv`：UTF-8 文本，空行和行首 `#` 的注释行忽略，至少 1 条有效规则。
- 每行格式：`<kind>\t<from>\t<to>[\t<cost>]`
  - `<kind>`：`initial`（声母）、`final`（韵母）或 `syllable`（整音节）。
  - `<from>`、`<to>`：小写字母 `[a-z]+`，双向生效（`from ↔ to`）。运行时会跳过 `from` 和 `to` 相同的规则。
  - `<cost>`：可选，正数，写成 `1` 或 `1.5` 这样（不能写 `.5`），默认 `1`。
- 运行时（`lua/nova_quanpin.lua`）：
  - 按插件列表顺序（见「实现说明 · Lua 怎么知道用哪个方案」）读取所有开着的 algebra 插件，规则累加。
  - 读到 `mode: replace` 的插件时，先清空**它之前**的插件已经加载的规则，再加它自己的；排在它后面的插件照常追加。
  - 内置的老模糊音规则（平翘舌、前后鼻音等）已经不再启用，现在生效的模糊音只有 algebra 插件提供的规则。
  - 同一音节的声母规则和韵母规则可以叠加，叠加后的 cost 相加。

## 模型插件（`type: model`，1.0.6）

**文件：**
- `model.gguf`：必须有，不能为空，前 4 字节必须是 ASCII `GGUF`。
- `.gguf` 和 `.json` 扩展名**只允许**出现在 `type: model` 插件里；脚本和可执行文件扩展名照样拒绝。
- 引擎加载 `model.gguf`。分词器、架构、上下文长度等都从 GGUF 本身的元数据和词表读，manifest 里的 `tokenizer` 指向的文件不会被读。
- 唯一的例外：**重排模型**插件目录里如果还有 `co_char.gguf`，引擎会把它当停顿时的逐字辅助打分模型一起加载（「双模型」融合）。它必须是逐字词表的模型，不能是通用 BPE 或 `qwen35`。这个文件同样要列进 `files:`。

**manifest 里另加的可选字段，以及哪些真正生效：**

| 字段 | 校验规则 | 实际作用 |
|---|---|---|
| `role` | `primary`（默认）\| `reranker` | **生效**。决定是主模型还是重排模型；两种角色各自单选 |
| `tau` | `0.x` 形式的小数，在 (0, 1) 之间 | **生效**（仅主模型）。块的份额低于它就标橙。不写时用 `nova.schema.yaml` 的 `nova_lm/tau`，默认 **0.075** |
| `repick_tau` | 同上 | **生效**（仅主模型）。某块另一种写法份额更大、而当前写法份额低于它时，直接换成那种写法。不写时默认 **0.2** |
| `reranker_weight` | 0–5 的数字 | **生效**（仅重排模型），见下文。不写时默认 **1.0** |
| `arch` | `gpt2` \| `llama` \| `qwen2` \| `qwen3` \| `qwen35` | **只作记录**：插件中心不显示，引擎也不读，可以不写。引擎用的是 GGUF 的 `general.architecture` |
| `eval` | 不校验内容 | **只用于显示**：插件中心详情里只显示 `dataset`、`exact`、`strict` 三项。Nova 不核实 |
| `tokenizer` | 插件内的文件名，必须列在 `files:` 里 | **不使用**。引擎和插件中心都不读 |
| `context` | 正整数 | **不使用**。和引擎配置 `nova_lm/context`（上文字数，默认 30）无关 |
| `charmap`、`rare` | 不校验内容 | **不使用**。引擎用 Nova 自带的 `nova_lm/charmap.tsv`、`nova_rare.txt` |

app 只把这几项交给引擎：`model.gguf` 的路径，主模型的 `tau`、`repick_tau`，重排模型的 `reranker_weight`。它们以会话属性传过去：`nova_lm_model`、`nova_lm_tau`、`nova_lm_repick_tau`、`nova_lm_reranker`、`nova_lm_reranker_weight`。

**架构与推理模式：**
- 引擎读 GGUF 的 `general.architecture`，支持 `gpt2`、`llama`、`qwen2`、`qwen3`、`qwen35`、`gemma3`，其他架构加载失败。manifest 的 `arch` 白名单里没有 `gemma3`，但它只管显示，不影响加载。
- 推理模式由引擎按 GGUF 的架构和词表自动选择，manifest 里设不了。加载成功后日志里会记 `mode=`：
  - `beam`：字对齐束搜索。词表是 Nova 的逐字词表或中英混合分词，比如内置 Nova-1、Lite。
  - `bpe_v3`：音节同步的多 token BPE 束搜索。用于通用字节级 BPE / SentencePiece 词表（Qwen、Llama 3.2 等），且不是 `qwen35` 的模型；条件是能用 Nova 的字表把词表里的汉字 token 对上编码。
  - `rerank`：整句重排。用于 `qwen35` 混合架构，或者对不上字表的通用 BPE 模型。

**重排模型（`role: reranker`，实验）**

模型插件分两种角色，靠 `role` 字段区分：

| `role` | 作用 | 同时能开几个 |
|---|---|---|
| `primary`（默认） | 主模型：每次按键实时出整句 | 1 个 |
| `reranker` | 重排模型：手停后对主模型给出的候选整句再排一次 | 1 个 |

两种角色各自单选：在插件中心打开一个模型，会自动关掉同角色的另一个。可以同时开 1 个主模型和 1 个重排模型。没开主模型插件时，重排模型配合内置 Nova-1 使用。官方不提供重排模型，这个角色开放给社区自行训练和分享。

**什么时候会触发重排**（全部满足才会跑）：

- 主模型走的是 `beam` 模式（内置 Nova-1、Lite，或逐字词表的 `gpt2` / `llama` 模型）。主模型是通用 BPE 词表或 `qwen35`（`bpe_v3` 或 `rerank` 模式）时，不调用重排模型。
- 当前输入至少 **3 个音节**（`nova_lm/reranker_min_syllables`）。
- 没有带辅助码的词块，也没有正在聚焦（`Tab` 选中）的词块。
- 手停约 **120 ms**（`nova_lm/reranker_idle_ms`）。打字过程中重排一律不跑，按键延迟不受影响；推理在后台线程进行，优先用 GPU。

**重排做什么：** 以主模型的首选整句为基准，扩出最多 36 条候选整句（`nova_lm/reranker_topk`），用重排模型结合最多 180 字上文（`nova_lm/reranker_context`）打分，再和主模型分数、读音信号融合，决定是否换首选。

**重排改不动的东西**（和主模型同一套保护）：

- 句末真词保护：输入末尾、右边还没打字的多字词典词，不会被词表外的散字组合顶掉。
- 辅助码和用户手动选过的词块固定不动。
- 重排只改候选排序，不改输入串，不影响增强钩子插件。

**`reranker_weight`（可选，0–5，默认 1.0）：** 重排模型在融合里说话的分量。它按比例缩放融合中**来自重排模型的证据**（重排分、句末分、重排名次），主模型那部分不变，校准融合和通用融合都一样：
- `1.0` 是内置融合权重评测时的设置（评测记录见 `nova-lm/tools/rerank-fit/README.md`）；
- 大于 1 更信重排模型，小于 1 更信主模型原判；
- `0` 关闭重排，不做任何 Stage-2 计算。

内置融合系数是按官方评测集、针对特定重排模型拟合的；第三方重排模型若改判过多或过少，用这个字段调。

**作者建议：**

- 重排模型可以比主模型大得多，因为它只在停顿时跑。但请在 `README.md` 里写清体积、需要的内存，以及在 CPU-only 机器上的停顿耗时。
- `eval` 只能写一组 `dataset` / `exact` / `strict`（manifest 只支持一层嵌套），插件中心也只显示这一组。「只开主模型」和「主模型 + 你的重排模型」的对比数字请写在 `README.md` 里。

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
arch: qwen3              # 只作记录，可以不写；引擎按 GGUF 元数据加载
reranker_weight: 1.0
eval:                    # 只能写一组；对比数字放 README.md
  dataset: nova-eval v1
  exact: 0.8298
  strict: 0.7955
files:
  README.md: <sha256>
  model.gguf: <sha256>
```

**开关默认值：**
- `model` 插件（无论内置还是导入）默认**关闭**，导入后不会自动接管推理，要用户手动打开。

**安装时的提示**（插件中心 `NovaPluginsApp/PluginsModel.swift`，市场下载和本地导入都会弹）：

```
安装语言模型插件

请确认该模型来自可信来源：

· 模型文件由引擎直接加载运行，体积较大时可能增加内存占用与响应延迟。
· 安装完成后模型默认保持停用（更新除外），可在「已安装」列表中手动开启。

名称：<名称>  作者：<作者>  许可：<许可>  大小：<x>

[确认安装]  [取消]
```

**运行：**
- 在插件中心开关模型；全部关掉就回到内置默认模型。
- 引擎在运行时不限制内存和速度。插件中心下载时，模型包上限 4 GiB（`MarketplaceClient.swift`）；`nova-plugins` 的 `build_registry.py` 也按 4 GiB / 32 MiB 拦截超限的包。
- 加载失败（文件损坏、架构不支持）时，日志里记一条 `load FAILED`，引擎继续用之前能用的模型（一般是内置默认模型）。同一个路径只尝试加载一次，不会每次按键都重试。

## 设置界面

- 「输入方式」页：
  - **打法**：开着的双拼插件，全拼（不是插件，总列出来，排在自然码、小鹤、微软、搜狗之后），再往后是开着的形码插件。
  - **辅助码**：开着的辅助码插件。换了要在本机重新生成词库。
  - 「打开插件中心…」按钮，旁边写「更多方案与辅助码可在「Nova 插件中心」在线安装」。
  - 列表跟着插件的导入、删除、开关刷新。
- 插件中心（`1.0.6`）：
  - 独立应用 `NovaSquirrel.app/Contents/Helpers/NovaPlugins.app`，输入法进程本身不联网。
  - 顶栏分「已安装」和「插件市场」，可以按类型筛选和搜索。
  - 详情里显示插件元信息和 `README.md`；模型插件另外显示大小和自报的评测成绩。
  - 正在用的插件关不掉；内置插件不能删除。
  - 校验没通过时，在这里列出原因。

**开关的默认值。** 默认开：`zrm`、`flypy`、`mspy`、`sogou`、`aux-zrm`、`aux-flypy`、`aux-moqi`。其余内置插件默认关。模型插件（`type: model`）无论内置还是导入，默认都关，要用户手动打开。其余导入的插件导入时打开。只记用户动过的开关（macOS：UserDefaults 的 `NovaPluginsEnabled`，id → 开/关），没动过的按上面的默认值。

## 分发

**文件格式：** 插件以 `.novaplugin` 文件分发。它实际是一个 zip，解开后就是上面的插件文件夹，`manifest.yaml` 放在根目录。

**双击导入：**
- macOS：`Info.plist` 声明类型 `im.nova.plugin`（扩展名 `novaplugin`）。`application(_:open:)` 收到 `.novaplugin`、`.zip` 或文件夹后，交给 `NovaPlugins.app` 校验导入。
- Windows：
  - 安装器登记 `.novaplugin` 的文件关联。
  - 双击时运行 `WeaselDeployer.exe /importplugin "%1"`，校验后导入。
  - 解包前先检查文件名，带保留设备名（含旧版 `aux.tsv`）的包直接拒绝。
- 插件中心的导入按钮也能选 `.novaplugin`/`.zip` 文件，或者选解开后的文件夹。

**公开插件仓库：** `nova-ime/nova-plugins`。
- 每个插件一个目录。`scripts/build_registry.py` 用 `novaplugin.py` 逐个校验，打出确定性的 `dist/<id>.novaplugin`，并生成 `registry.json`（带整包 SHA-256 和大小）。
- 包大小上限：非模型插件 32 MiB，模型插件 4 GiB。超了 `build_registry.py` 报错，插件中心也拒绝下载。
- 放不进仓库的大包（比如模型）可以写进 `external.json`：要给 `https://` 下载地址、SHA-256 和大小，同样受上面的大小上限约束。
- 插件中心下载后，先做整包 SHA-256 校验，再走和本地导入相同的校验。

**开发工具：** `scripts/nova_plugin_cli.py` 提供 `schema` / `validate` / `bench` / `install` / `rollback` 五个子命令。
- `validate` 除了做自己的检查，还会调 `novaplugin.check`，以它为准。
- `bench` 用本机 `lua` 加载 `hook.lua`，在沙盒里配上空实现的 `nova` API，真正调用每个 `on_*` 回调并计时，预算 5 ms。

## 升级迁移

内置方案改成插件后，老用户的选择要原样保留：
- 打法：现在的 layout 选项（`flypy`、`mspy`、`sogou`、`quanpin`，没设时是自然码），对应到同名的内置双拼插件 id。
- 辅助码：UserDefaults 的 `NovaAux`（`zrm`、`flypy`、`moqi`），对应到同名的内置辅助码插件 id。
- 只迁移一次，迁移后记一个标记。
- 升级后的打字结果必须和升级前逐字节一致。用三套回归评测验证：自然码、全拼、中英混输。
- 旧版辅助码插件的 `aux.tsv` 改名为 `codes.tsv`，见「辅助码插件」。

## 实现说明（1.0.5.5，macOS）

代码：
- `sources/NovaPlugins.swift`：manifest、校验、导入。
- `sources/NovaPluginsView.swift`：插件存储与开关、迁移。
- `NovaPluginsApp/`：插件中心。
- `scripts/novaplugin.py`：同一套校验，给 nova-plugins 的 CI 用；`seal` 写 `files:`，`pack` 打 `.novaplugin`。
- `scripts/shuangpin_table.py`：生成双拼插件的 keys.tsv。

内置插件的源在仓库的 `plugins/`。辅助码插件在仓库里只有 manifest，`codes.tsv` 由 `scripts/build-nova.sh` 从词库缓存放进去再 `seal`，打包前用同一套规则校验。

**id。** 双拼和辅助码共用一个 id 空间（文件夹都是 `plugins/<id>/`），而「同名」迁移会让小鹤、自然码两边撞名，所以辅助码插件一律以 `aux-` 开头：`aux-zrm`、`aux-flypy`、`aux-moqi`、`aux-hanxin`、`aux-tiger`、`aux-wubi`、`aux-shouyou`、`aux-shyplus`、`aux-wx`。双拼插件照设计稿用 `zrm`、`flypy`、`mspy`、`sogou`，新加的是 `abc`、`shouda`、`ziguang`、`pyjj`、`guobiao`、`lantian`、`daniu`。`quanpin` 保留，不能当 id：全拼是 Nova 自己的输入方式，不是两键一音节的表，不做成插件。用户插件和内置插件同 id 但类型不同时不收。

**manifest 的写法。** 只用 YAML 的一个子集（Swift、Python、Lua 都是手写解析）：顶层「键: 值」，值可以是标量、`[a, b]`、`{a: b}`；「键:」后面空着时，下一层缩进两个空格，是「名: 值」或「- 项」。`#` 后面是注释。
另加的可选字段：
- `description`：设置里名字后面的一句说明。
- `label`：辅助码插件写进生成词库文件头的名字。
- `unreachable`：见下。

`min_nova` 比当前版本新时拒绝（只比数字，见上文）。

**双拼的覆盖。** 「覆盖全部音节」按 Nova 内部的编码算：nova_quanpin.txt 里每个自然码编码至少有一对键能打出来。lo 和 luo 在自然码里都是 `lo`，有一个就算覆盖（小鹤、微软、搜狗本来就打不出 lo）。方案本身把两个音节放在同一对键上、因此打不出的音节，要写进 `unreachable` 列表：列出的音节校验时只提示、不拒绝；写了却其实打得出的算错误。首道、蓝天、大牛的 den 和 dia 同是 `dk`，留了 dia，den 写在 `unreachable` 里。

**保留键。** `;` 不能做第一个键（`;` 是选第一个候选）。第二个键是 `;` 时，manifest 要写 `semicolon: true`；写了 `semicolon: true` 就必须用到 `;`。

**从万象继承的双拼。** 用 `wanxiang_algebra.yaml` 的 `pro:` 规则，给每个音节造 4 个声调加轻声 5 种写法跑一遍。蓝天、国标改用 `base:` 的规则：`pro:` 里蓝天没有零声母规则（a、e、o、ang、eng 打不出），国标的 er 成了单键 `l`；`base:` 里这两处是对的，其余和 `pro:` 相同。**万象双拼不收**：它按声调把同一个韵母放在不同的键上，去掉声调后 640 对键里有 570 对对到不止一个音节，178 个音节打不出，不是「两个键一个音节」能表示的（和乱序17 一样）。

**辅助码。** 辅助码必须正好两个小写字母：方案的拼写规则只认 `;` 后面两个字母，一个字母的码打不出来（万象各版里不是两个字母的码不到万分之一，`aux_tables.py` 本来就丢掉它们）。

覆盖率按「字在词条里出现的次数」算，不按不同的字算：汉心、首右+ 只给约 8000 个常用字编码，按不同的字只覆盖 19%，按出现次数是 99.3%。「缺码的常用字」按词频加权的次数排。

新加的六种辅助码取自万象 v18.2.1，词条表仍用 v18.1.8：
- v18.2.1 各版的词条表彼此逐字相同，但和 Nova 现在用的 v18.1.8 不同。
- 辅助码表只跟字有关：自然码的 v18.1.8 和 v18.2.1 两张表逐字相同，所以新表直接用。
- v18.2.1 的「活力28」里 2 没有辅助码，「2型糖尿病」里有。`aux_tables.py aux` 改成没写辅助码的不算另一种（原来三张表的输出不变）。

**导入。**
- `.novaplugin`、`.zip` 或文件夹都行；Finder「压缩」出来的 zip 外面多一层文件夹，也认。
- zip 里有 `..`、绝对路径、链接、子文件夹，或带脚本、可执行文件扩展名的文件，都拒绝。`.DS_Store`、`__MACOSX` 忽略。
- 校验通过后，先写到 `plugins/.importing-<随机>`，再整个换成 `plugins/<id>`。
- 本地导入不限制大小；大小上限只在插件中心下载时检查。

**Lua 怎么知道用哪个方案。**
- app 设会话属性 `nova_layout`（双拼或形码插件的 id），形码时另设 `nova_layout_type=table`。同时把开关 `zrm`、`quanpin` 都关掉。
- `nova_quanpin.lua` 按 id 读 `plugins/<id>/keys.tsv` 和 manifest 里的 `semicolon`。
- app 另设 `nova_layout_dir`（校验过的那份插件的文件夹）。有它就只读那里；没有时用户目录优先，其次 app 的共享目录。
- 其他类型的插件目录按类型放进各自的会话属性：`nova_dicts`、`nova_hooks`、`nova_phrases_dirs`、`nova_keymap_dirs`、`nova_algebra_dirs`、`nova_punct_dirs`。每行一个目录，按插件列表顺序：macOS 上先按 `zrm`、`flypy`、`mspy`、`sogou`、`aux-zrm`、`aux-flypy`、`aux-moqi` 的固定顺序，其余插件按显示名、再按 id 排。所以对 keymap、algebra、hook 等类型来说，实际就是按显示名排；这决定 keymap 冲突谁赢、`mode: replace` 清掉谁。主题插件不走会话属性，由 app 自己读。
- 属性 `nova_plugins_gen` 在导入、删除、开关后加一，Lua 看到变了就重读。
- 旧的单选开关 `flypy`、`mspy`、`sogou` 仍然认，对到同名插件。`nova_shuangpin.txt` 不再使用。

**迁移。** 两步，各做一次，各记一个标记。
- 第一步（`NovaPluginsMigrated`）：打法的旧值和插件 id 同名，原样保留；`NovaAux` 的 `zrm`、`flypy`、`moqi` 换成 `aux-zrm`、`aux-flypy`、`aux-moqi`。
- 第二步（`NovaPluginsSwitchesMigrated`）：正在用的打法和辅助码记成开，哪怕是默认关的新内置方案。

选着的插件被删了或坏了，打法回到自然码，辅助码回到自然码形码。

**键位图（issue #31）。** 菜单栏 Nova 菜单的「双拼键位图」打开一个浮动窗口，画当前双拼方案的键位图（换方案时跟着变）；用全拼时菜单里没有这一项。内置插件的 manifest 都不写 `keymap`，和导入的插件一样从 `keys.tsv` 推（`NovaKeymap`，在 `NovaPlugins.swift`）：
- 音节拆成声母和韵母：zh/ch/sh 或单个辅音（y、w 也算声母）；a、o、e 开头的是零声母。
- 声母画在第一个键上，只画和键名不同的（小鹤 v 上的 zh，智能ABC a 上的 zh）。
- 韵母取带声母的音节的第二个键。同一个韵母落在几个键上时，只留次数不少于最多那个键一半的键（小鹤 ju 也能打成 jv，u 只算在 u 键上；微软 ue/üe 在 t、v 上一样多，两个都画）。韵母里的 v 写成 ü。
- 零声母音节不拆（不然 ai 会把韵母 ai 画到 i 键上），在键盘下面单独列一行写法，几种写法用 / 隔开（微软 a aa/oa）。
- `;` 键只在方案用到它（第二个键是 `;`）时画。
- manifest 写了 `keymap` 时，`initials`、`finals` 照它画（值是一个键，或几个键用空格、`/` 隔开），零声母仍从表里推；看不懂的那一项照样从表里推。

**Windows（1.0.6，nova-windows）。**
- 内置插件随数据装进 `<安装目录>\data\plugins\`（rime 的共享目录，lua 没有 `nova_layout_dir` 时也在这里找）；用户插件在用户目录的 `plugins\`。
- 校验在 `include/NovaPlugins.h`（C++，和 `novaplugin.py`、`NovaPlugins.swift` 同一套规则）；`nova/tests/plugins/run.sh` 用一批夹具三端逐条对拍。
- 插件管理、市场与导入都在随包独立应用 `NovaPlugins.exe`（插件中心）：托盘与任务栏「中」右键菜单「插件中心…」、开始菜单快捷方式、双击 `.novaplugin` 都打开它；`WeaselDeployer.exe /plugins`、`/importplugin` 转发给它。输入法进程（`NovaServer.exe`、`weasel*.dll`）不联网。
- zip 用系统自带的 `tar.exe` 解；解之前先检查条目名，含路径穿越或 Windows 保留设备名的直接拒绝（`aux.tsv` 会提示改名为 `codes.tsv`）。
- 开关存在 `HKCU\Software\Nova\NovaPluginsEnabled`（id → DWORD），迁移标记是同名的 DWORD；开关语义与 macOS 相同，模型插件按 role 各自单选。
- 已迁入插件市场的旧本体开关（`sp_abbrev`、`last_alts`、`quanpin_partial`、`fuzzy_*`、`overview_mode`）由 `include/NovaOptions.h` 固定下发关闭/默认态。
