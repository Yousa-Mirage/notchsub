# NotchSub 改造方案（自用分支）

在现有的"系统声音 → Whisper → Apple 翻译 → 刘海字幕"基础上，独立发展，不回馈上游。新增：

- **指定显示器**
- **会议记录落库**（SQLite）
- **通用 LLM 接口**：本地或网络都能接，用于翻译和摘要
- **模型管理**：Whisper、Apple 语音和翻译资源、本地 LLM
- **可切换的转写引擎**：Whisper / Apple SpeechTranscriber
- **会后精修、摘要和待办**
- **麦克风"我"声道**

最低系统版本提到 macOS 26。

> 环境备注：本机 `sw_vers` 报告 macOS 27.3，只装了 Command Line Tools，没有 Xcode。默认的 27.3 SDK 编译会失败（`@State` 宏的插件只随 Xcode 提供），用 CLT 自带的 MacOSX26.5.sdk 可以编译和运行。本方案用到的 `SpeechAnalyzer`/`SpeechTranscriber`、`TranslationSession(installedSource:target:)`、`FoundationModels` 都已在 26.5 SDK 里确认存在。系统 SQLite 为 3.54。

---

## 总体结构

```
Audio (系统声音 / 麦克风)
  → TranscriptionEngine (Whisper | SpeechTranscriber)       ← ModelManager
  → SegmentPipeline (时间戳、标记、落库)                       → Database (GRDB)
  → TranslationEngine (Apple | LLM)                           ← LLMProvider
  → 刘海 UI / 记录窗口
会后：Refine (Whisper 批量) → Summary (LLMProvider)          → Database
```

新增目录：

| 目录 | 内容 |
|---|---|
| `Sources/NotchSub/Storage` | 数据库、迁移、记录类型 |
| `Sources/NotchSub/LLM` | 提供方协议、各家适配器、配置、钥匙串 |
| `Sources/NotchSub/Models` | 模型目录、下载、删除、磁盘占用 |
| `Sources/NotchSub/History` | 记录窗口、导出 |

---

## 阶段 0：基线与工程准备（进行中）

**已完成**

1. **工具链**：已装 Xcode 27.3，用默认的 27.3 SDK 编译，`@State` 宏的报错已消失。`build-app.sh` 开头检查是否装了完整 Xcode，没有就报错退出。不再使用 CLT 加 26.5 SDK 的兜底办法。
2. **最低系统版本**：`Package.swift` 改为 `swift-tools-version: 6.2`、`.macOS(.v26)`；`Info.plist` 的 `LSMinimumSystemVersion` 设为 `26.0`。
3. **修正 SDK 版本号**：SwiftPM 和 Xcode 链接时都用 `--sysroot` 传 SDK，clang 因此读不到 SDK 版本，把二进制里的 SDK 版本写成了最低系统版本，系统随之套用旧版兼容行为。`Package.swift` 用链接参数 `-platform_version` 显式写入版本（`minimumMacOS`、`linkedSDKVersion`），`swift build`、`build-app.sh` 和 Xcode 里运行都生效，现在都是 `minos 26.0 / sdk 27.3`。代价是 SDK 版本要手写：`build-app.sh` 打包后会比对，升级 Xcode 后版本不符时提示去改。（SwiftPM 不允许在 `unsafeFlags` 里用 `$(SDKROOT)` 这类变量，所以没法自动取。）
4. **签名**：`build-app.sh` 自动使用钥匙串里第一张有效的 "Apple Development" 证书，也可以用 `CODESIGN_IDENTITY` 指定，找不到才用 ad-hoc。已补装 Apple WWDR G3 中间证书，严格签名校验通过。
5. **编译警告**：修掉 `AppController` 里 4 处闭包捕获警告，现在编译零警告。
6. **自测工具**：
   - `--selftest` 按实时速度送入音频（最后补 2 秒静音）。
   - 输出每句确认延迟（平均、中位数、P90、最大）、推理次数和耗时、引擎占用率、实时率。
   - 选项：`--model`、`--lang`、`--speed`、`--out file.tsv`。
   - 为此 `StreamingTranscriber` 的确认事件改为携带绝对时间戳（`TranscriptSegment`），提前完成了阶段 2.1 的一部分。
7. **README**：更新了编译要求、签名说明和自测用法。

**合成语音基线**（`say` 生成的 37 秒英文、6 句；Large v3 Turbo 压缩版；M5）

| 指标 | 数值 |
|---|---|
| 模型加载 | 有缓存 2 秒；重编译后首次 122 秒（CoreML 重新编译） |
| 确认延迟 | 中位数 0.64 秒，P90 2.63 秒 |
| 推理 | 每次 0.43 秒，引擎占用 79%，实时率 0.90 |

**观察到的问题**（原有逻辑，留到后续阶段处理）

- **丢词**：第 5 句 "…about the onboarding screens?" 被确认成 "…about the omg-"，后面几个词没有进入任何一句；再跑一次又是完整的 "…about the omelettes?"，不稳定复现。
  - 阶段 2 已排除一个原因：被判为幻觉、低置信度的句子现在只打标记、照样入库，不再被丢掉。
  - 现在的假设：Whisper 把一个窗口切成几段时，在"稳定段的结尾"到"最后一段的开头"之间按最安静的点切缓冲区，这段音频可能没有进入任何一句。2 倍速自测里也见过一句被拆成 "…about the" / "omg" / "quarterly goals…" 并且顺序错乱。
  - 下一步：等真实会议录音。会议音频现在会存档，可以拿同一段音频反复离线对比。
- **引擎接近饱和**：实时跑 Large v3 Turbo 占用 79%，再加一路麦克风（阶段 7）会不够用，印证了那一路用 SpeechTranscriber 的打算。

**待完成**

- **真实会议基线**：用 10–20 分钟真实英文会议录音跑 `--selftest … --lang auto --out baseline.tsv`。需要你提供录音。

**版本管理**：仓库是 jj 和 git 共存（colocated）模式，每个独立的修改单独一个 jj change。远端只保留自己的 fork（`origin` = `https://github.com/Yousa-Mirage/notchsub.git`），已移除上游，`main` 跟踪 `main@origin`。阶段 0–2 已合入 `main` 并推送到 `origin`。合并规则：从其他分支或 workspace 合并时聚合成一个 merge 提交；直接在 `main` 这条线上做的修改快进，保留每个 change。

---

## 阶段 1：指定显示器（已完成，待实机测试）

**完成情况**：在单独的 jj workspace（`../notchsub-display`）里由子代理实现，拆成 3 个 change，已合入 `main`：

1. `DisplaySelection.swift`：`DisplayMode`（auto / followMouse / fixed，按屏幕 UUID 存储）、`DisplayResolver`、`NotchGeometry.init(display:)`，以及对应的单元测试。
2. `NotchWindowController`：按解析出的屏布局，跟随鼠标模式下每块屏都有热区，屏幕变化时重新布局。
3. 设置页的"显示器"选择器、菜单栏"显示在 ▸"子菜单，新文案的简繁中文。

**待实机测试**：只有刘海屏、外接屏、合盖只用外接屏、展开时插拔、跟随鼠标、外接屏隐藏菜单栏、全屏应用、不同缩放比例、屏幕顶边悬停、子菜单勾选状态、名字带特殊字符的屏幕。

**现状**：`NotchGeometry.current()`（`Notch/NotchPanel.swift`）固定选第一块有刘海的屏，否则用 `NSScreen.main`。

**设计**

- **设置项** `displayMode`，三种模式：
  - `auto`：有刘海的屏优先（现状）
  - `followMouse`：展开时跟随鼠标所在的屏
  - `fixed(displayUUID)`：固定某块屏
- **屏幕标识**：用 `CGDisplayCreateUUIDFromDisplayID` 得到的 UUID 持久化。`CGDirectDisplayID` 插拔后会变，不能用。同时保存 `localizedName`，屏幕断开时显示为"XXX（未连接）"。
- **解析函数** `NotchGeometry.resolve(mode:mouse:)`：
  - 指定的屏不在线时，按 `auto` 回退。
  - 屏幕接回后，在 `didChangeScreenParametersNotification` 里自动回到指定的屏。
- **无刘海屏**：沿用"假刘海"。外接屏隐藏菜单栏时（`visibleFrame` 等于 `frame`），高度回落到 24。
- **`NotchWindowController`**：
  - `layout()`、`hotZone` 跟随解析出的屏。
  - `followMouse` 模式下，所有屏都有热区。
  - 展开时屏幕被拔掉，立即重新布局到回退屏。
- **界面**：
  - 设置页加"显示位置"，列出在线屏幕，并标出哪块有刘海。
  - 菜单栏加"显示在 ▸"子菜单。
- **测试场景**：单屏有刘海、外接屏、合盖只用外接屏、插拔、外接屏上的全屏应用、不同缩放比例。

---

## 阶段 2：存储（SQLite + GRDB，基本完成）

**完成情况**（每项一个 jj change，已合入 `main`）：

1. GRDB 依赖和 v1 表结构（会话、句子、译文、两张 trigram FTS5 表）。
2. 收听时落库：`MeetingRecorder` 通过 `asyncWrite` 按顺序写入，不阻塞界面；启动时收尾上次异常退出留下的会话。
3. 句子标记：幻觉、低置信度、重复的句子打 `flags`，字幕里隐藏，数据库保留。
4. 翻译不丢：去掉 20 条的队列上限；换语言只取消临时结果的翻译；译文记录实际的目标语言和耗时。
5. 音频存档（设置里可关，默认开）：边录边编码，32 kbps，每小时约 14 MB。存成 ADTS `.aac` 而不是 `.m4a`：实测 m4a 在崩溃后整个文件读不出来，ADTS 已写入的部分仍可播放。代价是解码出来开头多约 0.13 秒编码器延迟。会话在采集开始前创建，句子的 `startMs` 就是它在存档音频里的位置。
6. 会议记录窗口（菜单栏"会议记录…"）：
   - 会话列表、逐句原文和译文，用 `ValueObservation` 实时更新，收听中的会议也会刷新。
   - 搜索原文和译文：3 个字符以上走 FTS5，更短的用 LIKE。
   - 改标题；导出 Markdown、SRT；`VACUUM INTO` 整库备份；删除会话连同音频。
   - 点时间戳从该句开始回放。用 `AVAudioFile` 按帧精确定位，不用 `AVAudioPlayer`，因为 ADTS 没有索引，它会按码率估算位置而跳偏。

**开发用**：环境变量 `NOTCHSUB_DATA_DIR` 可以把数据库和音频存档指到别的目录（模型不受影响），测试数据不会混进真实记录。`--selftest … --db x.sqlite` 会同时把音频存到 `x.sqlite` 同目录的 `sessions/`。

**待完成**：真实会议的长时间落库测试；会议记录窗口里搜索、回放、导出、删除的手动测试。

### 为什么选 GRDB.swift

| 方案 | 结论 |
|---|---|
| **GRDB.swift**（MIT，SwiftPM，链接系统 SQLite） | **推荐** |
| 系统 `SQLite3` C 接口手写 | 可行，但迁移、线程安全、参数绑定都要自己写，几百行样板代码，容易出错 |
| SwiftData / Core Data | 表结构不透明，迁移弱，没有全文检索，不方便导出和用 SQL 查询。不适合这种"高频追加 + 检索"的日志型数据 |
| SQLite.swift | 能用，但并发模型和维护活跃度不如 GRDB |

**GRDB 解决的具体问题**：

- **边写边读**：`DatabasePool`（WAL）。转写线程每句写入，记录窗口同时读，互不阻塞。
- **表结构演进**：`DatabaseMigrator`。后面每个阶段都会加表，迁移按版本号顺序执行。
- **全文检索**：FTS5 外部内容表加触发器同步。用 **`trigram` 分词器**，系统 SQLite 3.54 支持；它能做中文、日文的子串搜索，默认的 `unicode61` 不会切分中文。
- **界面联动**：`ValueObservation` 直接驱动 SwiftUI 的记录列表。
- **随时可用 SQL**：`Codable` 记录类型，没有 ORM 魔法，复杂查询直接写 SQL。

### 位置与备份

- **数据库**：`~/Library/Application Support/NotchSub/notchsub.sqlite`（暂不改名）。
- **音频**：放在旁边的 `sessions/` 目录，`sessions.audioPath` 只存文件名。
- **备份/导出整库**：`VACUUM INTO`。

### 表结构（v1，后续阶段的表通过迁移追加）

```sql
sessions(id TEXT PK, started_at, ended_at, title, source_lang, target_lang,
         asr_engine, asr_model, audio_path, notes)
segments(id TEXT PK, session_id FK, channel TEXT CHECK(channel IN ('remote','me')),
         start_ms, end_ms, original, language, flags INTEGER,
         revision TEXT CHECK(revision IN ('live','refined')), created_at)
translations(segment_id FK, engine TEXT, model TEXT, target_lang, text, latency_ms, created_at,
             PRIMARY KEY(segment_id, engine, model))      -- 同一句可以保留多个引擎的译文，方便对比
segments_fts USING fts5(original, content='segments', tokenize='trigram')
translations_fts USING fts5(text, content='translations', tokenize='trigram')
glossary_terms(id, source, target, note, enabled)         -- 阶段 3，迁移 v3
summaries(id, session_id FK, profile_id, model, created_at, markdown, action_items_json)  -- 阶段 6
llm_profiles(id, name, kind, base_url, model, headers, timeout, …, is_local_override)  -- 阶段 3，迁移 v2；不存密钥
```

**存储规则**：
- **密钥**只存钥匙串：`kSecClassGenericPassword`，service 是 `com.notchsub.app.llm`，account 是 `profile.id`。
- **普通设置**继续放 `UserDefaults`。

### 落库流程

1. **时间戳**：`SampleBuffer` 累计已丢弃的样本数，片段的绝对时间 = 已丢弃样本 / 16000 + `segment.start`。`Events.confirmed` 改为携带 `ConfirmedSegment(text, language, start, end, flags)`。
2. **写入**：
   - 开始收听时建 session。
   - `AppController.confirm()` 每确认一句插入一行，一句一个事务。
   - 译文回来后按 segment id 写进 `translations`，不再依赖界面里最多 60 行的 `SubtitleStore.lines`。
3. **不再丢句**：`StreamingTranscriber.clean()` 对 "thank you"、"bye"、低置信度等句子改为打 `flags` 标记。界面照旧隐藏，数据库保留。
4. **翻译不丢**：`AppleTranslator.translate()` 的队列超过 20 条会丢任务。改为：界面任务可以丢，存档任务不能丢。
5. **音频存档**（可关闭）：16 kHz 单声道 AAC 写到 `sessions/<id>.aac`（ADTS，崩溃后仍可读），1 小时约 14 MB。
6. **记录窗口**：
   - 会话列表、逐句原文/译文、全文搜索。
   - 导出 Markdown、SRT、整库备份。

---

## 阶段 3：通用 LLM 接口与 LLM 翻译（已实现，待真实测试）

**完成情况**（每项一个 jj change）：

1. **LLM 接口**（`Sources/NotchSub/LLM/`）：`LLMProvider` 协议加 3 个适配器，用假的 URLProtocol 测过请求格式和 SSE 解析，没有发过真实请求。
   - OpenAI 兼容：流式 `chat/completions`，`GET /models` 列模型，可加额外请求头；推理模型的思考内容（`reasoning_content`、`<think>`）不输出。
   - Anthropic：`anthropic-version: 2026-10-21`，不发 `temperature`；`effort` 默认 `low`；官方 API 默认开启服务端拒答回退（`fallbacks: "default"`，beta 头 `server-side-fallback-2026-07-01`），第三方兼容端点默认关闭；拒答时回退到 Apple 翻译。
   - Apple 设备端模型（FoundationModels）：检查 Apple 智能是否可用，流式快照换算成增量。
2. **LLM 配置**：`llm_profiles` 表（迁移 v2），密钥存钥匙串（service `com.notchsub.app.llm`，account 是 profile id），不进数据库。按地址自动判断本地/网络，可手动改。预设：Ollama、LM Studio、Apple 智能、Claude、OpenAI、DeepSeek、OpenRouter、其他 OpenAI 兼容服务。
3. **LLM 翻译**（`LLMTranslator`）：
   - 只翻译已确认的句子；未说完的实时文本仍用 Apple 翻译。
   - 每句附最近 4 句原文和译文作上下文；按提交顺序开始，并发数按 profile（默认 2）。
   - 流式更新刘海里的译文；本地服务 20 秒、网络服务 10 秒超时；超时、出错、拒答都回退到 Apple 翻译，数据库记下实际用的引擎（`llm:<profile id>` 或 `apple`）和模型；同一配置下只提示一次失败。
   - 相同原文加相同上下文直接用缓存。
4. **界面**：设置里的"翻译引擎"选择（网络服务带 ☁︎，并说明句子会发到哪个地址）；"LLM 服务"窗口（增删改、刷新模型列表、测试连接：列模型 + 试翻一句，显示首字延迟和总耗时）；刘海标题栏在用 LLM 时显示芯片（本地）或云（网络）图标。
5. **术语表**：`glossary_terms` 表（迁移 v3）和编辑窗口；每次请求只放进在当前句或上下文里出现过的术语。

**待完成**
- 真实测试：Ollama / LM Studio、Claude、Apple 智能各跑一次会议，看首字延迟、译文质量和回退是否正常。
- 术语表注入 Whisper（`promptTokens`）：阶段 4 已合并，可以做了；要评估会不会诱发幻觉。
- Apple 翻译改用 `TranslationSession(installedSource:target:)`，不再依赖刘海里不可见的 `TranslationHost`：现在刘海收起时 Apple 翻译（包括 LLM 失败后的回退）会暂停。改动大，需要真机测，单独做。
- 可选"实时文本也走 LLM"（每秒最多 1 次）。
- ~~设置窗口越来越长，改成 `TabView`~~：已在整理阶段改成六个标签页。


### 3.1 统一协议

```swift
protocol LLMProvider: Sendable {
    var profile: LLMProfile { get }
    func listModels() async throws -> [LLMModelInfo]
    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, Error>
}

struct LLMRequest {
    var system: String
    var messages: [LLMMessage]           // role: user/assistant
    var maxOutputTokens: Int
    var temperature: Double?             // 部分提供方会拒绝，由适配器决定是否发送
    var responseFormat: ResponseFormat   // .text / .json(schema)，用于待办提取
    var timeout: Duration
}

enum LLMEvent { case delta(String), finished(stopReason: String?, usage: LLMUsage?) }
```

调用方（翻译、摘要）只依赖这个协议，不关心是哪家。

### 3.2 适配器（第一版做 3 个，覆盖绝大多数场景）

| kind | 接入方式 | 覆盖 |
|---|---|---|
| `openAICompatible` | `POST {baseURL}/chat/completions`，`Authorization: Bearer`，`stream: true`；解析 SSE 的 `choices[0].delta.content`，直到 `data: [DONE]`。`GET {baseURL}/models` 列模型。可加自定义请求头 | **本地**：Ollama（`http://localhost:11434/v1`）、LM Studio（`:1234/v1`）、llama.cpp server、vLLM。**网络**：OpenAI、DeepSeek、通义（兼容模式）、OpenRouter、Groq，以及各种自建代理 |
| `anthropic` | `POST {baseURL}/v1/messages`，请求头 `x-api-key`、`anthropic-version: 2026-10-21`；解析 SSE 事件 `content_block_delta`（`text_delta`）和 `message_delta`（`stop_reason`）。Swift 没有官方 SDK，用 URLSession 直接请求 | Claude。默认模型 `claude-opus-5-5`，可以改。翻译这种短任务设 `output_config.effort: "low"` 来压延迟。这个 API 版本会拒绝 `temperature`，适配器不发送它。要处理 `stop_reason: "refusal"`，此时回退到 Apple 翻译 |
| `appleFoundationModels` | 系统自带的设备端模型：`SystemLanguageModel.default`，先检查 `availability`（需开启 Apple Intelligence），用 `LanguageModelSession.streamResponse` 流式输出 | 零配置、完全离线。上下文较小，适合逐句翻译和短的分段摘要 |

以后需要时再加 Gemini 原生接口等。大部分厂商都有 OpenAI 兼容端点，第一版不需要。

### 3.3 LLM 配置（profile）

- **字段**：名称、类型、Base URL、模型、密钥、额外请求头、超时、最大并发、是否本地。
- **是否本地**：按 host 自动判断（localhost、127.0.0.1、`.local`、内网地址），用户可以改。
- **"测试连接"按钮**：列出模型，发一句短请求，显示首字延迟和总耗时。
- **按用途分别指定 profile**：实时翻译、会后摘要、（可选）会后精修译文。比如实时翻译用本地小模型，摘要用云端大模型。
- **隐私提示**：用的是网络 profile 时，刘海标题栏显示 ☁︎ 图标。设置里明确说明"文字会发送到 XXX"。

### 3.4 翻译引擎抽象

```swift
protocol TranslationEngine {
    var id: String { get }   // "apple" / "llm:<profileID>"
    func translate(_ req: TranslationRequest) -> AsyncThrowingStream<String, Error>  // 流式，逐步更新
}
```

**`AppleTranslationEngine`**
- 用 macOS 26 的 `TranslationSession(installedSource:target:)`，按语言对缓存会话。
- 不再依赖刘海里不可见的 `TranslationHost`，面板收起也照常翻译。
- 下载语言包仍然走 `.translationTask`，因为需要用户在界面上确认。

**`LLMTranslationEngine(profile)`**
- **系统提示词**：目标语言、语气（会议口语转书面）、术语表、"只输出译文"。
- **用户消息**：最近 3–5 句已确认的原文和译文作为上下文，然后是当前句。上下文能明显改善代词和术语的一致性，这是相对 Apple 翻译的主要优势。
- **只翻译已确认的句子**：
  - 临时文本默认用 Apple 翻译，或者只显示原文。
  - 可选"临时文本也走 LLM"，节流为每秒最多 1 次。
- **流式更新**：译文边生成边显示在刘海里。
- **顺序和并发**：按句子顺序串行，保证上下文连贯；最多 2 个请求同时在途。
- **超时回退**：默认 8 秒，超时或出错就用 Apple 翻译兜底，并在 `translations.engine` 里记下实际用的引擎。
- **缓存**：相同原文 + 相同上下文命中时，直接复用结果。
- **提示词缓存**：翻译提示词很短，达不到 Anthropic 提示词缓存的最小长度，不必依赖它。只有术语表很大时才可能有收益。

### 3.5 术语表

- 存在 `glossary_terms` 表，在设置里管理。
- **注入 LLM 翻译提示词**。
- **注入 Whisper**：用 WhisperKit 的 `DecodingOptions.promptTokens` 作为识别提示，提高专业词汇的识别率。
- **SpeechTranscriber**：有对应的上下文接口的话同样注入，实现时再确认。

---

## 阶段 4：模型管理（约 3 天）

统一的"模型"设置页，只管理 NotchSub 自己下载的模型。磁盘上的文件是唯一事实来源，启动时扫描。

**不管理本地 LLM**：Ollama、LM Studio 等的模型下载、删除由它们自己的应用负责。NotchSub 只通过 LLM profile 调用它们，最多列出可用模型名供选择（见阶段 3）。

| 类别 | 列出 | 下载 | 删除 | 其他 |
|---|---|---|---|---|
| **Whisper（CoreML）** | 远端：`WhisperKit.fetchAvailableModels()`，再用 `recommendedModels()` 标出本机推荐的；本地：扫描模型目录 | `WhisperKit.download(variant:endpoint:progressCallback:)`，显示进度，可以取消 | 删目录 | **下载源可配置**（`endpoint` 参数支持 Hugging Face 镜像）；**导入自定义模型文件夹**，校验 `AudioEncoder`/`TextDecoder`/`MelSpectrogram.mlmodelc` 齐全；设为当前模型；首次加载提示"需要为 Neural Engine 编译几分钟" |
| **Apple 语音资源**（SpeechTranscriber） | 每个语言的状态 | 通过 `AssetInventory` 发起下载请求，显示进度 | `AssetInventory.release(reservedLocale:)` | 系统限制同时保留的语言数（`maximumReservedLocales`），界面要显示 |
| **Apple 翻译语言包** | `LanguageAvailability` 查询状态 | `.translationTask` 加 `prepareTranslation()` | 没有公开接口，提供"打开系统设置"按钮 | — |

**界面**
- 每个模型一行：大小、状态（未下载 / 下载中 / 已下载 / 使用中）、操作（下载、取消、删除、在 Finder 中显示、设为默认）。
- 顶部显示总磁盘占用，提供"清理未使用的模型"。
- 正在使用的模型不能删。

**引擎接入**：现有的 `ModelOption.all` 是写死的 3 个变体，改为从 `ModelManager` 动态获取，设置页的下拉框只列已下载的模型。

**设置窗口重构**：现在是单页 `Form`，改成 `TabView`：通用 / 显示 / 转写 / 翻译 / LLM / 模型 / 记录。阶段 3、4 并行开发，合并后再统一重构。

**范围**：本阶段先做 Whisper；Apple 语音资源随阶段 5 做；Apple 翻译语言包已由翻译设置里的下载按钮覆盖。

### 阶段 4 进度（Whisper 部分已合入 main）

**已完成**
1. **`ModelStorage`**：扫描模型目录，按 `AudioEncoder`/`TextDecoder`/`MelSpectrogram.mlmodelc` 和配置文件判断模型是否完整；加载前用同一套更严格的检查，不完整的会重新下载。
2. **`ModelHub`**：远端模型列表和本机推荐（`fetchModelSupportConfig`）；下载可取消，显示进度和速度；同时预取分词器；`endpoint` 可设为 Hugging Face 镜像（设置项 `modelEndpoint`，地址无效时用官方地址）。
3. **`ModelManager`**：下载、取消、继续、删除（使用中的模型不能删）、导入自定义模型文件夹、清理未使用的模型、在 Finder 中显示、总磁盘占用。
4. **界面**：设置里的"管理模型…"面板（已下载 / 可下载 / 下载源三部分，标出本机推荐）；模型下拉框只列已下载的模型。
5. 本地化和单元测试；联网测试默认跳过，设 `NOTCHSUB_NETWORK_TESTS=1` 才跑。

**待完成**
- 实机检查：下载、取消、继续、删除、导入、清理各走一遍；在国内网络下验证镜像（当前网络下 hf-mirror.com 会跳转到 huggingface.co，没法验证）。
- Apple 语音资源已随阶段 5 完成（见下）。

---

## 阶段 5：转写引擎抽象与 SpeechTranscriber（约 3–4 天）

1. **协议**：`TranscriptionEngine` 输出带时间戳的 partial/confirmed 事件。现有 Whisper 管道包成 `WhisperStreamingEngine`。
2. **`SpeechAnalyzerEngine`**：
   - `SpeechTranscriber(locale:preset: .timeIndexedProgressiveTranscription)` + `SpeechAnalyzer`，用 `AsyncStream<AnalyzerInput>` 输入音频。
   - 结果映射：`isFinal` 为 false 当作 partial，为 true 当作 confirmed，时间戳取 `audioTimeRange`。
   - 语言资源由阶段 4 的模型管理负责下载。
   - **限制**：没有自动识别语言。源语言为"自动"时回退到 Whisper。
3. **评测**：`--selftest --engine speech|whisper` 用阶段 0 的同一段录音对比，再决定默认引擎。
4. **按需加载**：Whisper 只在被选中或开启会后精修时才加载。

### 阶段 5 进度（已合入 main）

**已完成**
1. `StreamingTranscriber` 改名为 `WhisperStreamingEngine`；协议增加 `modelID`（Whisper 变体或 Apple Speech 的 locale），记为会话的 `asrModel`。
2. **`SpeechAnalyzerEngine`**：partial/confirmed 映射、`audioTimeRange` 时间戳、16 kHz Float32 → 分析器格式的转换。`SpeechLocaleResolver` 自己选地区（先本机地区，再该语言的主要地区），因为系统接口会把 "en" 映到 en_ZA。
3. **引擎选择**：设置里的"语音识别引擎"（默认 Whisper）。选了 Apple Speech 但语言为"自动"或不受支持时回退到 Whisper，设置页显示原因。
4. **按需加载**：只有计划需要 Whisper 时才加载；切到 Apple Speech 会卸载 Whisper。
5. **模型管理**：管理模型面板里的 Apple Speech 一栏（当前讲话语言的资源：下载带进度、保留、释放；其他已保留语言；"已保留 N/M 种语言"）。
6. `--selftest --engine whisper|speech`。

**评测**（`/tmp/ns-long.m4a`，36.9 秒合成英文；确认延迟 = 句尾音频到达 → 确认，秒）

| 引擎 / 送入速度 | 句数 | 平均 | P90 | 加载 |
|---|---|---|---|---|
| Whisper ×1 | 6 | 1.35 | 2.90 | 2.4 秒 |
| Whisper ×3 | 6 | 1.15 | 1.87–2.08 | 2.3 秒 |
| Apple Speech ×1 | 7 | 0.87 | 1.11 | 0.04 秒 |
| Apple Speech ×3 | 7 | 0.33–0.36 | 0.43–0.45 | 0 |

Apple Speech 延迟低得多、不占 630 MB 模型，但这段录音上有 3 处内容错误（"backend" 听成 "back and"，"20%" 听成 "2%"）。**默认引擎保持 Whisper**：准确率更好，而且能自动识别语言（英文系统默认源语言为"自动"）。拿到真实会议基线后再复核。

**待完成**
- 实机检查：管理模型面板里 Apple Speech 一栏（设置页已目测）；下载新语言资源的进度路径（本机 en-US 已存在，没走下载）。
- Apple Speech 的 final 结果不按句切分，真实会议里连续长段讲话可能出现很长的字幕行。

---

## 阶段 6：会后处理（摘要已实现，待真实测试；精修未做）

**顺序调整**：先做阶段 5、7、8，最后再做本阶段。

**摘要完成情况**（`Sources/NotchSub/Summary/`，每项一个 jj change）：

1. **存储**：`summaries` 表（迁移 v4）：会话外键级联删除、状态（running/done/failed）、错误、profile id 和名称、模型、语言、提示词版本、分段数、概要；要点、决定、待办存成一个 JSON 列（总是和摘要一起读写，不单独查询）。重新生成时先插一条 running，成功后删掉旧的；失败或取消时保留上一份成功的摘要。启动时把上次退出时没跑完的标成失败，可以重跑。
2. **流程**：只用未标记的句子（排除幻觉、低置信度、重复、回声），有"我"声道时标 Me/Others；不放译文。按 profile 分段：Apple 设备端约 4 分钟/1500 token，本地服务约 10 分钟/3000 token，网络服务约 20 分钟/12000 token。每段要求只返回 JSON（不用各家的 JSON 模式，兼容所有服务），宽松解析（代码块、`<think>`、多余文字、尾逗号、键名变体），解析失败重试一次。条目引用行号，映射回 segment id 和时间；没有有效引用的条目指向该段开头并标为近似。各段条目按时间拼接、去重；各段概要再请求一次合并（超长会议分层合并，合并失败就直接拼接）。用目标语言书写。
3. **触发**：设置"会议摘要"里选 profile（默认跟随翻译用的 LLM，否则第一个；可选"无"）和"会议结束时自动生成摘要"（默认关）。没有可用 profile 时按钮禁用并说明原因，自动摘要不执行。停止收听后等该会议的 LLM 译文完成（最多 60 秒），少于 8 句不自动摘要。会议记录窗口可手动生成、重新生成、取消、重试。
4. **界面**：会议记录窗口在逐句记录上方显示摘要（可折叠），点条目的时间跳到原句并从那里播放；Markdown 导出包含摘要。设置里说明完整的会议文字会发给所选模型（本地或网络）。
5. **开发用**：`NotchSub --summarize <数据库.sqlite | 结果.tsv> [--fake] [--profile 名称] [--save]`，不开界面跑摘要；`--fake` 用假模型。

**待完成**：用 Ollama、网络服务（Claude/OpenAI）、Apple 智能各跑一次真实会议，看分段大小、JSON 成功率、引用准确度和耗时；摘要的全文搜索（可选）。

1. **精修**（可选，默认关）：会话结束后，在后台用 Whisper 大模型对存档音频批量转写，写成 `revision = 'refined'`，保留实时版本用于对照。
2. **摘要和待办**（通过阶段 3 的 `LLMProvider`）：
   - **分段**：按约 10 分钟或 token 上限切分，每段提取要点、决定、待办（`responseFormat: .json(schema)`），最后合并。
   - **可追溯**：每条待办记录来源 segment id 和时间戳，记录窗口里点击可跳转原文和对应音频。
   - **触发**：停止收听时提示"生成摘要？"，也可以手动生成；结果存进 `summaries`，导出时一起输出。
   - **按 profile 适配**：Apple 设备端模型上下文小，分段要更细；云端模型可以一次处理更大的块。

---

## 阶段 7：麦克风"我"声道（约 3–5 天）

1. **采集**：`AVAudioEngine.inputNode` 开启 `setVoiceProcessingEnabled(true)`，用系统自带的回声消除。需要在 Info.plist 加 `NSMicrophoneUsageDescription`。默认关闭。
2. **独立管道**：第二个 `SampleBuffer` 加第二个引擎实例，`channel = 'me'`。这一路建议用 SpeechTranscriber，避免两路同时跑 Whisper。
3. **回声兜底**：
   - 输出设备是内置扬声器时，提示戴耳机。
   - 两路在 ±1.5 秒内出现高度相似的文本时，在"我"这路打回声标记。
4. **界面**：刘海默认只显示对方，可选同时显示"我"；记录里两路都保存。

### 阶段 7 进度（已合入 main）

**已完成**
1. **采集**：`MicrophoneCapture`（系统回声消除，对其他声音的压低设为最小，转 16 kHz，设备变化时重启）；麦克风权限；`NSMicrophoneUsageDescription`。
2. **时间线**：`ChannelClock` 在启动、重启和每 30 秒把麦克风时钟重新对齐到系统声音时钟。
3. **引擎**：系统声道用 Apple Speech，或 NotchSub 已保留当前语言的 Apple 语音资源时，"我"这一路用 Apple Speech（不会为它自动下载）；否则和系统声道共用 Whisper，`TranscriptionGate` 让两路依次推理（WhisperKit 不能并发调用）。
4. **回声**：`EchoDetector`（字符二元组相似度，±1.5 秒）；被判为回声的句子打 `echo` 标记，保存但不显示。内置扬声器时提示戴耳机。
5. **界面**：设置里"转写我的麦克风""在刘海中也显示我说的话"（都默认关）；会议记录标出"我/对方"，Markdown 和 SRT 导出带说话人。"我"这一路不翻译。
6. 隐私说明（Info.plist、设置页、README）改为"只有打开'转写我的麦克风'后才使用麦克风"。

**说明**
- 存档音频只有系统声音；在"我"的句子上"从这里播放"，听到的是那一刻对方的声音。
- 以后开启 hardened runtime 需要 `com.apple.security.device.audio-input` entitlement。

**待完成：实机检查**
1. 首次开启时的权限请求，以及拒绝后的提示。
2. 会议声音是否被压低（ducking）。
3. 外放和耳机两种情况下的回声标记。
4. 30 分钟以上会议的时间线是否对齐。
5. 会中切换输入/输出设备。
6. 收听中开关"转写我的麦克风"。
7. 两路都用 Whisper 时的 CPU 和延迟。
8. 麦克风底噪下的 VAD 阈值（0.006）是否合适。
9. 刘海里"我"的行的布局。

---

## 阶段 8：稳定性（贯穿全程，最后集中验收）

- **静音告警**：收听中音量连续 N 秒接近 0 但系统在播放，就提示并重建 tap。
- **睡眠唤醒**：`NSWorkspace.didWakeNotification` 后重建采集。
- **LLM 网络异常**：断网、限流（429）、超时都回退到 Apple 翻译，网络恢复后自动切回。
- **长时间运行**：连续 2 小时，检查内存、延迟漂移、数据库大小。
- **断句参数**：放进隐藏设置，用真实会议调参。

### 阶段 8 进度（前三项已合入 main）

**1. 静音告警**
- `CaptureWatchdog`：系统声音连续 30 秒只有静音、或 5 秒完全没有回调，而同时有别的应用在输出音频（Core Audio 进程对象的 `kAudioProcessPropertyIsRunningOutput`，排除自己），就重建 tap。
- 重建后仍无声时退避：30 秒起翻倍，最多 600 秒；一听到声音就复位。
- 只有"完全没有回调"才提示用户；只有静音的情况和会议软件在没人说话时输出的数字静音分不开，所以只重建、写日志，不打扰。
- 重启失败时在 2、4、8、16 秒后重试，都失败就停止收听并保留错误提示。
- 阈值集中在 `CaptureTunables`。

**2. 睡眠唤醒**
- 睡眠前（以及切换到其他用户时）干净地停掉系统声音和麦克风采集，保存半句话，但会话不结束；唤醒 2 秒后走正常的启动流程重建两路采集。
- 会话时间线跳过睡眠时间（和存档音频一致）；麦克风时钟在唤醒后重新对齐。

**3. LLM 网络异常**
- `LLMCircuitBreaker`：断网、429（按 `Retry-After`）立即暂停；超时、连不上、服务端错误连续 2 次暂停；冷却 15 秒起翻倍到 300 秒，之后用一句真实句子试探，成功就恢复。
- 401/403/404、地址或证书错误：停用 LLM 翻译直到 LLM 服务设置变化，不反复请求。拒答、返回无效内容只对该句回退。
- 暂停时排队和进行中的请求立即放弃，句子马上改用 Apple 翻译。
- `NetworkPathMonitor`：断网时远程服务立即暂停，网络恢复后立即试探；本机和局域网服务（包括 Apple 设备端模型）不受断网影响。
- 刘海标题栏显示暂停原因，恢复时显示"LLM 翻译已恢复"。阈值集中在 `LLMCircuitBreaker.Policy`。

**待完成：实机检查**
1. 外放、有线耳机、蓝牙耳机下合盖睡眠 1 分钟再唤醒（睡眠期间换输出设备也试一次）；开着"转写我的麦克风"再试一次。应在 2–3 秒内恢复，会议记录里只有一个会话。
2. 快速切换用户再切回。
3. 真实会议里长时间没人说话，看 `capture` 日志里的重建次数。
4. 远程 LLM 收听中关掉 Wi‑Fi 再打开；停掉 Ollama 再启动；错误的 API Key；触发 429。
5. 会议记录里暂停期间的句子应记为 Apple 翻译。

**未做**：第 4 项（连续 2 小时）和第 5 项（断句参数进隐藏设置）需要真实会议录音。

---

## 整理与易用性（已合入 main，待实机检查）

全部阶段完成后做了一轮整体整理，分三批合入。所有需要实机、真实会议或真实服务才能确认的事项都汇总在 [VERIFICATION.md](VERIFICATION.md)。

**第一批：结构和性能**
- `AppServices` 统一组装各部分；`ListeningController` 只负责开始、暂停、结束和接线，采集（`SystemCaptureSession`）、引擎（`EngineCoordinator`）、字幕（`SubtitleFlow`）、翻译（`TranslationCoordinator`）各自独立，都有测试替身。
- 设置改为有类型的键和选项；提示按来源管理（同一来源的新提示替换旧的，问题解决后自动消失）。
- Whisper 节奏自适应（0.35–1 秒），空闲时不再定时唤醒；会议记录窗口只在可见时监听数据库；去掉多余索引。

**第二批：会议流程和首次使用**
- 暂停和结束分开：暂停保留会议，继续后时间线无空档；只有"结束会议"才触发自动摘要；退出应用会结束会议但不生成摘要。
- 收起刘海只是隐藏；收起时两侧显示收听或暂停标记；菜单栏图标跟随状态。
- 启动时不下载任何东西：第一次开始时加载引擎，Whisper 闲置 15 分钟后卸载；缺模型时提示并打开设置向导。
- 欢迎窗口（语言、语音识别、权限、完成）；老用户静默跳过；菜单栏可重新打开。
- 系统录音权限检测：创建录音被拒绝，或别的程序在播放却只收到全零声音时提示，并能打开系统设置。
- 标准主菜单（编辑快捷键、⌘W）；音量条改用合并后的电平。

**第三批：设置和文案**
- 设置改为六个标签页：通用、字幕、语音识别、翻译、会议、关于；用不上的选项变灰或隐藏并写明原因；不常用的放进"高级"。
- 界面上"LLM"改称"AI 服务 / AI 翻译"（代码名不变）；统一用词（离线翻译语言、保留/移除、服务地址、思考程度、关闭、决议、文字记录等），去掉术语。
- 刘海提示完整显示并带操作按钮；不支持的语言组合建议改用 AI 服务；纯图标按钮都有无障碍名称；会议记录显示易懂的模型和服务名。
- 合并后修正：刘海不再成为键盘焦点（点刘海不会抢走会议软件的输入，因此不支持按 Esc 收起）；"自动检测 + 翻译成英语"被误判为不支持、导致 Apple 翻译不工作的问题；关于页链接改为自己的 fork。

**仍可选做**：LLM 流式结果按行限频（约 10 次/秒）；会议列表刷新限频；字幕记录增量追加；`SampleBuffer`/VAD 缓存；Apple 翻译改用 `TranslationSession(installedSource:target:)`，不再依赖刘海里的隐藏视图。

---

## 顺序与里程碑

**执行顺序**：0 → 1 → 2 → 3 和 4（并行）→ 5 → 7 → 8 → 6。会后处理（阶段 6）放到最后。

| 顺序 | 里程碑 | 内容 | 状态 | 可验证结果 |
|---|---|---|---|---|
| 1 | M0 | 阶段 0 | 基本完成，缺真实会议基线 | 一键编译，SDK 版本号正确，用开发证书签名，有基线评测 |
| 2 | M1 | 阶段 1 | 已合入，待实机测试 | 字幕可以放到指定显示器 |
| 3 | M2 | 阶段 2 | 已合入 | 每次会议完整落库，可搜索、可导出 |
| 4 | M3 | 阶段 3 | 已实现，待真实测试 | 本地 Ollama、Claude、任意 OpenAI 兼容服务、Apple 设备端模型都能做实时翻译；失败自动回退 |
| 4 | M4 | 阶段 4 | Whisper 部分已合入，待实机测试 | 在一个页面里下载、删除、切换 NotchSub 自己的模型 |
| 5 | M5 | 阶段 5 | 已合入，默认 Whisper；待实机检查 | 两个转写引擎的对比数据，确定默认引擎 |
| 6 | M7 | 阶段 7 | 已合入，待实机测试 | "我/对方"双声道 |
| 7 | M8 | 阶段 8 | 前三项已合入，待实机测试；第 4、5 项等真实会议录音 | 睡眠唤醒、断网、静音都能自动恢复；连续 2 小时稳定 |
| 8 | M6 | 阶段 6 | 摘要和待办已合入，待真实模型测试；精修未做 | 会后有摘要和可追溯的待办 |
| 9 | M9 | 整理 | 已合入，待实机检查 | 职责解耦、性能和内存优化；会议流程、首次使用、设置面板清晰易用 |

**依赖关系**：
- 阶段 1 是独立的。
- 阶段 3 的翻译结果要落库，依赖阶段 2 的 `translations` 表。
- 阶段 4 中 Whisper 的部分先做；SpeechTranscriber 语言资源的部分和阶段 5 一起做。
- 阶段 7 的"我"这一路在可用时用 SpeechTranscriber，依赖阶段 5 的转写引擎抽象（已完成）。
- 阶段 8 的集中验收在阶段 6 之前进行；阶段 6 加入后再补测会后处理相关部分。
- 阶段 6 依赖阶段 2 和阶段 3（都已完成），不阻塞其他阶段。

## 开发环境

| 工具 | 用途 | 安装方式 |
|---|---|---|
| **Xcode**（最新正式版，与系统的 macOS 27 SDK 对应） | 编译器、完整 SDK、SwiftUI 宏插件、调试器、SwiftUI 预览、Instruments 性能分析 | Mac App Store，或 developer.apple.com/download 下载 `.xip`。只选 macOS 平台，不用装 iOS 模拟器 |
| **免费 Apple ID 开发证书** | 用固定身份签名，系统权限不会因为重编译而失效 | Xcode → Settings → Accounts 登录 Apple ID → Manage Certificates → 新建 "Apple Development"。不需要付费开发者账号，付费账号只在公证和分发时需要 |
| **swift format** | 代码格式化 | 已随 Swift 6.4 自带，无需安装 |
| **Ollama**（阶段 3 再装） | 本地 LLM 测试 | `brew install ollama` 或官网安装包 |
| GRDB、WhisperKit | 依赖库 | SwiftPM 自动拉取，无需安装 |

装完 Xcode 后的一次性设置（需要管理员密码，自己在终端里运行）：

```bash
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -license accept
xcodebuild -runFirstLaunch
```

日常开发：用 `xed .` 或 `open Package.swift` 在 Xcode 里打开项目，可以直接运行、打断点、看预览；需要打包 `.app` 时仍然运行 `./scripts/build-app.sh`。

## 待定

1. 实时翻译默认用哪个 profile？建议默认 Apple 翻译，LLM 由用户开启。
2. 以后改名时，新的应用名和 Bundle ID 用什么？
