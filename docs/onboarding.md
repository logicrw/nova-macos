# 使用引导（新手引导）

状态：macOS 已实现（NovaGuide.app）。Windows 照本文实现，内容文件两边共用。

装完第一次登录时打开。每一步先讲用法、给例子，再要求用户在练习框里亲手打一遍，打对了才算完成。升级时只列新加的功能。以后可以从菜单栏的 Nova 菜单和设置 →「使用说明」打开（「使用引导」）。

## 内容：`nova-schema/guide/guide.json`

两个平台读同一份。文案是中文；例子只写拼音音节，不写按键，要按的键由程序按用户当前的打法算出来。

### 顶层

| 字段 | 说明 |
|---|---|
| `format` | 格式版本，现在是 1。不认识的版本不要打开引导。 |
| `title` | 窗口标题。 |
| `baselineVersion` | 引导出现之前的最后一个版本。从这个版本升级的老用户没有「上次看过的版本」，按它算新功能。 |
| `links.qq` | QQ 群号。 |
| `links.issues.mac` / `.win` | 各平台提 issue 的地址。 |
| `keyNames` | 键名 → 显示的文字，如 `space` → `空格`。 |
| `hotkeys` | 设置里可选的快捷键：`动作 → 预设 → {prev, next}`，值是按键写法（见下）。和 macOS 的 `NovaOptions.hotkeyActions`、`lua/nova_hotkeys.lua` 一致。 |
| `hotkeyDefaults` | 用户没设过时每个动作用的预设。 |
| `auxFallback` | 找不到辅助码插件的码表时用的码（自然码形码）。 |
| `steps` | 步骤，按顺序显示。 |
| `symbolSets` | `oszq`、`ojt`、`osx`、`obq` 能上屏的全部符号。由 `scripts/guide-symbols.py` 从方案的 `symbols.yaml` 和 `lua/nova_phrases.lua` 生成，不要手改。 |

### 步骤

| 字段 | 说明 |
|---|---|
| `id` | 唯一。 |
| `kind` | `layout`：欢迎，选打法；`practice`：有练习；`info`：只有说明和按钮。 |
| `since` | 这一步讲的功能是哪个版本加的。 |
| `whatsNew` | 可选。`only`：只在「新功能」里出现；`always`：「新功能」里总带上（如「遇到问题」），但不算新功能。 |
| `title`、`body` | 标题、段落。段落里可以有占位（见下）。 |
| `example` | 可选。`keys`（带占位）、`then`（接着按的键，带占位，默认 `["{key:space}"]`）、`result`（打出来的字）、`note`。显示成键帽 → 结果。 |
| `legend` | 可选。颜色说明：`color` 取 `purple`、`orange`、`blue`、`green`、`yellow`，颜色和候选面板的默认主题一致。 |
| `tasks` | 练习，每一项都要做完，这一步才算完成。 |
| `actions` | 按钮：`export_logs`、`copy_qq`、`open_issues`、`open_settings`（`arg` 是设置页：`layout`、`options`、`appearance`、`plugins`、`help`、`advanced`）。 |

### 练习（`tasks`）

| 字段 | 说明 |
|---|---|
| `id` | 步骤内唯一。 |
| `text` | 要做什么，带占位。 |
| `hint` | 可选，没做完时显示。 |
| `requiresOption` | 可选。这个开关（如 `english`：中英混输）关着时，这一项变灰、显示 `disabledHint`，不算进完成条件。 |
| `done` | 完成条件，**全部**满足才算做完。 |

完成条件（`done` 的每一项）。「上屏」是从进入这一步起，练习框收到的全部上屏文字按顺序连起来（分几次上屏也算）：

| `kind` | 参数 | 满足的条件 |
|---|---|---|
| `commit_contains` | `text` | 上屏的字里有 `text`。 |
| `commit_any_of` | `items` 或 `set` | 上屏的字里有其中任意一个；`set` 指 `symbolSets` 里的一组。 |
| `commit_date` | | 上屏的字里有今天的日期，格式和 `orq` 出的相同：`2026-12-01`、`2026年12月1日`、`2026/12/01`、`12月1日`、`20261201`、`二〇二六年十二月一日`。 |
| `key_while_composing` | `keys` | 输入法正在组字时（练习框里有未上屏的文字），按过其中任意一个键。`keys` 里可以写快捷键动作（`focus.next`，按用户当前的设置换成具体的键），也可以写按键（`down`、`digit`）。 |
| `shift_tap` | | 单按过一下 Shift：按下、松开，中间没有按别的键，也没有别的修饰键。 |

粘贴进练习框的字不算上屏。条件不看顺序。

### 占位

| 写法 | 换成 |
|---|---|
| `{keys:jin tian qi}` | 当前打法下要按的键（键帽）。音节之间用空格分开。`qi*o` 表示这个音节的最后一个键故意按成 `o`（打错的例子）。 |
| `{aux:诗}` | 当前辅助码下「诗」的码，大写（`YS`）。 |
| `{auxtick:诗}` | `` ` `` 加小写的码（`` `ys ``）。 |
| `{hotkey:focus.next}` | 用户为这个动作选的键，如 `Tab`、`⌥→`。 |
| `{key:space}` | `keyNames` 里的固定键名。 |
| `{code:oszq}` | 原样的编码（符号、日期，不随打法变）。 |
| `{auxname}`、`{layout}`、`{qq}` | 辅助码名字、打法名字、QQ 群号（普通文字）。 |

紧挨着的两个键帽并成一个：`{keys:shi}{aux:诗}` 显示成 `uiYS`（自然码）、`shiYS`（全拼）。

### 按键写法

`修饰键+键名`，如 `shift+tab`、`alt+left`、`bracketleft`。修饰键：`shift`、`alt`、`ctrl`、`cmd`。键名：`tab`、`space`、`enter`、`backspace`、`escape`、`left`、`right`、`up`、`down`、`bracketleft`、`bracketright`、`comma`、`period`、`semicolon`、`grave`、`digit`（1–9 任意一个）。

显示：macOS 写成 `⇧Tab`、`⌥←`；Windows 写成 `Shift+Tab`、`Alt+←`（`⇧`→`Shift+`，`⌥`→`Alt+`，`⌃`→`Ctrl+`）。

## 音节 → 按键

- 全拼：按键就是拼音本身。
- 双拼（包括自然码）：读当前双拼插件的 `keys.tsv`（每行 `两个键\t音节`，见 `docs/plugins.md`），反过来查。一个音节有几种键法时（零声母），用和音节本身相同的那种，没有就用文件里第一种。
- 用的是校验过的那份插件（用户插件优先，坏了用内置的），和输入法读的是同一份。
- 有音节查不到时原样显示拼音。`scripts/test-guide.sh` 检查每个内置双拼插件都能打出文案里的全部音节。

辅助码：读当前辅助码插件的 `codes.tsv`（每行 `字\t码,码`），取第一个码；只查文案里用到的字。

## 运行时设置（输入法 → 引导）

引导启动时，输入法把当前设置写成一个 JSON 文件交给它（macOS：`$TMPDIR/rime.nova-squirrel/guide-context.json`，`--context` 传路径）：

```json
{
  "mode": "full",
  "since": "1.0.5.4",
  "appVersion": "1.0.5.5",
  "layout": "flypy",
  "layoutChosen": true,
  "layouts": [
    {"id": "zrm", "name": "自然码双拼", "hint": "…", "keys": "…/plugins/zrm/keys.tsv"},
    {"id": "quanpin", "name": "全拼", "hint": "…"}
  ],
  "aux": {"id": "aux-zrm", "name": "自然码形码", "table": "…/plugins/aux-zrm/codes.tsv"},
  "hotkeys": {"focus": "tab", "letter": "plain", "syllable": "alt", "resize": "brackets"},
  "options": {"english": true, "quanpin_partial": false},
  "novaExecutable": "…/Squirrel"
}
```

`layouts` 是设置里「输入方式」列出的打法（开着的插件和全拼），全拼没有 `keys`。设置变了（换打法、换快捷键、换辅助码、导入插件），输入法重写这个文件并通知引导，引导按新设置重新换算例子，已做完的练习保留。

引导 → 输入法（macOS 用分布式通知）：
- `NovaSquirrelGuideSetLayout`（`layout`）：在「欢迎」一步选了打法。输入法只接受 `layouts` 里有的。
- `NovaSquirrelGuideShowSettings`（`tab`）：打开设置的某一页。
- 输入法 → 引导：`NovaSquirrelGuideContextChanged`，设置文件已重写。

## 什么时候打开

装完第一次登录时问一次（`GuidePlan.atLogin`）：

| 上次看过的版本 | 选过打法 | 结果 |
|---|---|---|
| 没有 | 没有 | 新装：打开全部 |
| 没有 | 有 | 从引导出现之前的版本升级：按 `baselineVersion` 算新功能 |
| 有 | | 按它算新功能 |

「新功能」是 `上次 < since <= 当前版本` 的步骤（不含 `whatsNew: always` 的）。一个都没有、或者上次就是当前版本（重装），不打开。问过以后记下当前版本（macOS：`NovaGuideLastVersion`）。

模式 `full` 列出除 `whatsNew: only` 以外的全部步骤；`whatsnew` 列出新功能和 `always` 的步骤。

## macOS 的做法

- **练习框在单独的进程里。** 输入法给自己进程里的窗口打字靠不住，所以引导是单独的 app：`NovaSquirrel.app/Contents/Helpers/NovaGuide.app`（`NovaGuide/`，`scripts/build-guide.sh` 用 swiftc 编，`build-nova.sh` 调）。系统像对任何 app 一样让 Nova 给它打字。
- **判断做没做完不要权限。** 练习框是 `NSTextView` 的子类（`NovaGuide/PracticeTextView.swift`）：输入法上屏调 `insertText`，这里接住当作上屏；组字时调 `setMarkedText`（Nova 默认是全角空格占位），只用来判断「正在组字」。按键用 app 自己的本地事件监视器看，事件先经过它再交给输入法，所以 Nova 吃掉的 Tab、`[`、数字也看得到。不用辅助功能权限，不联网。
- 「导出日志」调 `Squirrel --export-logs`；「打开 GitHub issues」只是让浏览器打开地址。
- 装完的流程：postinstall 放的一次性 LaunchAgent 在下次登录时跑 `Squirrel --login-setup`，选中 Nova 以后调 `NovaGuide --check …`，再用 `open` 打开引导。
- 引导开着、或者 `--login-setup` 开始后两分钟内（`NovaGuideOpening`），Nova 不弹「先选输入方式」的设置窗口（引导的第一步就是选打法）。
- 设置变了重写 context 时沿用文件里原来的 `mode`、`since`：引导是 `--login-setup` 那个进程打开的，输入法进程不知道当时的模式。从菜单再打开「使用引导」会换成全部。
- 开发：`NovaGuide --render all <目录> [--demo] [--plugins … --layout flypy --hotkeys focus=alt]` 不显示窗口，把每一步画成 PNG；`--demo` 照输入法的调用往练习框送字。单元测试：`scripts/test-guide.sh`。

## Windows 实现要点

1. **单独的 `NovaGuide.exe`**，和小狼毫的服务进程分开，系统像对普通程序一样给它加载输入法。读安装目录里的 `guide\guide.json`。不联网。
2. **练习框**：普通的 Win32 编辑框（子类化）就够，判断用 IMM 消息，TSF 输入法在这类窗口里也会发：
   - 上屏：`WM_IME_COMPOSITION` 带 `GCS_RESULTSTR` 时，用 `ImmGetCompositionStringW(GCS_RESULTSTR)` 取上屏的字；不在组字时收到的 `WM_CHAR`（英文状态直接打的字）也算上屏。
   - 正在组字：`WM_IME_STARTCOMPOSITION` 到 `WM_IME_ENDCOMPOSITION` 之间。
   - 组字时按的键：输入法吃掉的键，程序收到的 `WM_KEYDOWN` 是 `VK_PROCESSKEY`，用 `ImmGetVirtualKey(hwnd)` 取真正的键；修饰键用 `GetKeyState`。
   - 单按 Shift：`VK_SHIFT` 按下、松开，中间没有别的 `WM_KEYDOWN`。
   - 粘贴（`WM_PASTE`、Ctrl+V）不算上屏。
3. **运行时设置**：由小狼毫这边按上面的 JSON 写一个文件，命令行传给引导；码表路径按 `docs/plugins.md` 的 Windows 位置（用户插件 `%APPDATA%\Nova\plugins\<id>\` 优先）。快捷键预设从 Windows 版的设置里读，没有的动作用 `hotkeyDefaults`。
4. **打开时机**：安装程序结束时（或装完第一次登录）跑 `--check` 的同一套规则，上次看过的版本记在当前用户的注册表里（建议 `HKCU\Software\Nova\GuideLastVersion`）。托盘菜单和设置里加「使用引导」。
5. **显示**：快捷键按上面的规则换成 `Shift+Tab`、`Alt+←`；issue 地址用 `links.issues.win`；「导出日志」调 Windows 版对应的功能。
6. **测试**：照 `NovaGuide/Tests/main.swift` 的用例写一遍（今天天气很好在自然码下必须是 `jntmtmqihfhk`，各双拼插件能打出全部音节，各完成条件），练习框用模拟的 IMM 消息测，不发真的按键。
