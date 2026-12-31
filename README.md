# BloodTrans — Blood 菜单栏翻译小工具

菜单栏点开弹窗，一个输入框查词/查句，选引擎出译文，一键复制。
设置入口是弹窗标题「BloodTrans 翻译」后面的齿轮图标，历史入口是齿轮旁的时钟图标（弹窗内二级页，20 条点选回填、底部清空）。
无划词，无 Dock 图标，不申请任何系统权限（热键走 Carbon，不需 TCC）。
全局热键默认 ⌃⌥D 唤出/关闭弹窗（设置可改键）；打开弹窗自动填入
剪贴板并翻译（设置可关）；单个英文单词附音标+词性释义
（dictionaryapi.dev 免费无 key）；
记住上次引擎与方向；设置含开机启动开关（SMAppService）。

## 引擎

| 引擎 | 实现 | 状态（2026-12-31 实测） |
|---|---|---|
| Apple 本地（休眠） | Swift helper 子进程保留代码，UI 不暴露 | 2026-12-31 用户定语言包占硬盘不用；引擎只剩 Bing/大模型，默认 Bing，旧 Apple 默认迁移 Bing，无下载按钮/提示/检测 |
| Bing | Edge 无鉴权端点 `POST edge.microsoft.com/translate/translatetext?from=&to=`，body 裸字符串数组（沉浸式翻译同款路线）；纯文本 `<>&` 转义送、输出 HTML entity decode（端点 tag aligner） | 2026-12-31 VM+Mac 实测中英双向 200。原 `translate/auth` 取 JWT 通道已被微软下线（404）。非官方接口、无 SLA，可能再变，失败界面如实报错 |
| 大模型 | OpenAI 兼容 `/chat/completions`，设置里填 base URL / model / API key，key 存 macOS 钥匙串 | mock server 端到端已验（快/慢 3s 异步不冻结/401 报错/未配置提示），真 API 待用户填 key 后验 |

方向：自动检测（有汉字→英，否则→简中）或手动中→英/英→中。
翻译：按钮或 ⌘⏎。请求异步执行，状态行显示翻译中，可取消。
编辑快捷键 ⌘V/⌘C/⌘X/⌘A/⌘Z 走启动时建的标准 mainMenu（App+Edit，
target=nil 响应链）——LSUIElement app 无菜单时键盘粘贴会失效。
设置窗含「开机启动」开关（SMAppService.mainAppService，状态按系统回显）。

## 架构（诚实分层，同 BloodSnap 套路）

- **Blood**（`app/main.blood` + `app/detect.blood`，含测试）：事件循环、
  方向检测、引擎/方向解析决策。
- **ObjC shim**（`app/native/bt_app.m`）：NSStatusItem + NSPopover、
  NSURLSession 异步网络、Keychain、设置窗。翻译请求经事件队列进 Blood、
  决策后回令本层异步执行，无 C→Blood 回调，UI 不冻结。
- **Swift helper**（`app/helper/bt-helper.swift`，约 128KB）：Apple
  Translation 直译 + 语言包下载窗口。

社区库评估结论（2026-12-31）：blood-menubar v0.7.0 需 Blood ≥0.0.28
且只给菜单不给输入面板、macml-blood 钉 Blood 0.0.22 且内嵌 helper
609KB 无下载触发、aiconnect.blood 当前版面向 Blood 0.0.28 且 1.7 万行
同步阻塞——三者均回退自写，证据见施工回报。Orlok（AGPL）未用。

## 构建

macOS Apple Silicon + Blood 0.0.26：

```sh
cd app
bash build-mac.sh   # blood check/test/build + swiftc helper + 签名 + 装 /Applications
```

签名复用登录钥匙串自签身份「BloodSnap Signing」（固定签名，
designated requirement 绑 bundle id `com.waityan.bloodtrans`），
禁止 ad-hoc。体积约 444KB（.app）。

## 自验

```sh
BIN=/Applications/BloodTrans.app/Contents/MacOS/BloodTrans
$BIN --selftest-ui /tmp/popover.png        # IME 预编辑注入+上屏、复制、离屏渲染
$BIN --selftest-paste                      # 合成 ⌘V/⌘X/⌘Z/⌘A/⌘C：输入框/译文区/设置三字段
$BIN --selftest-settings-ui /tmp/settings.png  # 设置窗离屏渲染+开机启动状态
$BIN --selftest-login-item status          # 开机启动状态（on/off 切换）
$BIN --selftest-hotkey                     # 热键注册+toggle 开/关弹窗
$BIN --selftest-clipboard                  # 剪贴板自动填入+译（Bing）+同内容不重译
$BIN --selftest-dict                       # 单词模式 serendipity 音标释义
$BIN --selftest-history                    # 历史写入/去重/回填/清空（Bing）
$BIN --selftest-history-ui /tmp/main.png /tmp/history.png  # 主页无列表+二级页20条截图/返回/回填/清空
$BIN --selftest-memory                     # 引擎/方向记忆恢复
$BIN --selftest-default-engine             # 两档引擎/默认 Bing/旧 Apple 迁移/Bing 实译
$BIN --selftest-translate 0 2 "你好"        # 引擎 0/1/2，方向 1 英→中 2 中→英
$BIN --selftest-translate 1 1 "The weather is nice today."   # Bing 英→中
$BIN --selftest-translate 1 2 "今天天气不错。"                  # Bing 中→英
python3 app/tools/mock-llm.py 18765 &      # 大模型 mock（/slow 延迟3s /err 401）
BT_LLM_BASE_URL=http://127.0.0.1:18765/slow/v1 BT_LLM_KEY=test $BIN --selftest-async
```
