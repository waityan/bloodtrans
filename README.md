# BloodTrans — Blood 菜单栏翻译小工具

> **macOS only** — tested on Apple Silicon; Intel untested; no Windows/Linux version.
> **仅 macOS** — Apple Silicon 实测，Intel 未验，无 Windows/Linux 版。

菜单栏点开弹窗，一个输入框查词/查句，选引擎出译文，一键复制。
整个 app **492K**，无 Dock 图标，不申请任何系统权限
（热键走 Carbon，不需 TCC）。

![BloodTrans 弹窗](evidence/popover.png)

## 功能 / Features

- 菜单栏弹窗：一个输入框查词查句，方向自动检测（有汉字→英，
  否则→简中）或手动中→英/英→中，翻译按钮或 ⌘⏎，一键复制译文。
- 全局热键默认 **⌃⌥D** 唤出/关闭弹窗，设置里可改键。
- 打开弹窗自动填入剪贴板并翻译（设置可关）；同内容不重复请求。
- 引擎两档，默认 Bing：
  - **Bing**：免 key，走 Edge 无鉴权端点
    `POST edge.microsoft.com/translate/translatetext`。
    这是非官方接口、**无 SLA**，微软可能随时变更或下线
    （原 `translate/auth` 通道已于 2026 年下线），失败时界面如实报错。
  - **大模型**：OpenAI 兼容 `/chat/completions`，设置里自填
    base URL / model / API key，key 存 macOS 钥匙串（Keychain），
    不落文件。DeepSeek、通义等 OpenAI 兼容服务换 base/model 即可。
- 单词模式：输入单个英文单词时，译文下方出词典卡（单词+音标+发音按钮，
  词性缩写+中文释义分行；dictionaryapi.dev 免费无 key，释义经 Bing 译中文，
  失败静默不影响主译文；非单词不显示、弹窗高度自适应）。
- 历史记录二级页：标题行时钟图标点开，最近 20 条点选回填翻译，
  本地存储，底部可清空。
- 设置（标题后齿轮图标）：开机启动开关（SMAppService，
  状态按系统回显）、热键改键、剪贴板自动填译开关、大模型三框。
- 记住上次引擎与方向；编辑快捷键 ⌘V/⌘C/⌘X/⌘A/⌘Z 全支持。

English summary: a 492K macOS menu-bar translator written in Blood
with a small ObjC/Swift integration layer. One input for words and
sentences, ⌃⌥D global hotkey (rebindable), clipboard auto-fill +
auto-translate on open, two engines — Bing (keyless, unofficial Edge
endpoint, no SLA) and any OpenAI-compatible LLM API (bring your own
key, stored in Keychain) — phonetics and definitions for single
English words, a 20-entry local history page, and a launch-at-login
toggle. No Dock icon, no TCC permissions.

## 架构 / Architecture

诚实分层，同 BloodSnap 套路：

- **Blood**（`app/main.blood` + `app/detect.blood`，含测试）：事件循环、
  方向检测、引擎/方向解析决策。
- **ObjC shim**（`app/native/bt_app.m`）：NSStatusItem + NSPopover、
  NSURLSession 异步网络、Keychain、设置窗、Carbon 热键。
  翻译请求经事件队列进 Blood、决策后回令本层异步执行，
  无 C→Blood 回调，UI 不冻结，请求可取消。
- **Swift helper**（`app/helper/bt-helper.swift`，约 128KB）：Apple
  Translation 通路代码保留休眠，UI 不暴露
  （2026-12-31 定：语言包占硬盘，不用 Apple 档）。

## 构建 / Build

macOS Apple Silicon + Blood **0.0.26**（钉版）：

```sh
cd app
bash build-mac.sh   # blood check/test/build + swiftc helper + 签名 + 装 /Applications
```

签名用登录钥匙串自签代码签名身份（默认名 `BloodSnap Signing`，
可用 `BLOODTRANS_SIGN_IDENTITY` 覆盖；先在钥匙串建同名自签证书
并设信任）。禁止 ad-hoc——ad-hoc 每次重装 cdhash 变，
系统授权随之失效。私钥只留本机钥匙串，不入仓。

## 自验 / Self-tests

```sh
BIN=/Applications/BloodTrans.app/Contents/MacOS/BloodTrans
$BIN --selftest-ui /tmp/popover.png        # IME 预编辑注入+上屏、复制、离屏渲染
$BIN --selftest-paste                      # 合成 ⌘V/⌘X/⌘Z/⌘A/⌘C：输入框/译文区/设置三字段
$BIN --selftest-settings-ui /tmp/settings.png  # 设置窗离屏渲染+开机启动状态
$BIN --selftest-login-item status          # 开机启动状态（on/off 切换）
$BIN --selftest-hotkey                     # 热键注册+toggle 开/关弹窗
$BIN --selftest-clipboard                  # 剪贴板自动填入+译（Bing）+同内容不重译
$BIN --selftest-dict                       # 单词模式 serendipity 音标+中文释义
$BIN --selftest-dict-ui run /tmp/dict.png  # 词典卡离屏渲染+发音按钮触发
$BIN --selftest-history                    # 历史写入/去重/回填/清空（Bing）
$BIN --selftest-history-ui /tmp/main.png /tmp/history.png  # 主页无列表+二级页20条截图/返回/回填/清空
$BIN --selftest-memory                     # 引擎/方向记忆恢复
$BIN --selftest-default-engine             # 两档引擎/默认 Bing/旧 Apple 迁移/Bing 实译
$BIN --selftest-translate 1 1 "The weather is nice today."   # Bing 英→中
$BIN --selftest-translate 1 2 "今天天气不错。"                  # Bing 中→英
python3 app/tools/mock-llm.py 18765 &      # 大模型 mock（/slow 延迟3s /err 401）
BT_LLM_BASE_URL=http://127.0.0.1:18765/slow/v1 BT_LLM_KEY=test $BIN --selftest-async
```

## 许可 / License

[MIT](LICENSE) © 2026 Wayne Chan
