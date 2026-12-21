# Insight 多格式查看与编辑工具 — 整体架构设计 v2.0

**版本：** 2.0（对参考方案 v1.0 的完整修订版）
**目标栈：** Zig **0.17.1**（0.17.0 发布于 2026-10-02，0.17.1 为 2026-11-02 修复版，建议直接锁定 0.17.1）· SDL **3.4.22**（2026-12-01 稳定版，SDL_GPU 属 3.4 系列维护范围）· SDL_GPU（D3D12 / Metal / Vulkan）
**目标平台：** Windows 10+ / macOS 15+ / Linux 5.10+
**文档性质：** 架构决策记录 + 实施蓝图。所有 Zig 代码片段已按 0.17.1 标准库源码与发布说明校准（见 §14 事实清单）。

---

## 0. 相对参考方案 v1.0 的修订说明

参考方案整体方向正确（能力路由、DrawList、View 四原型、插件不碰 GPU），但有几处**与规格冲突、在工程上不可行、或缺失关键机制**。本版修订如下，理由详见对应章节：

| # | 修订 | 理由 |
|---|---|---|
| R1 | **插件默认在进程内用 `std.DynLib` 加载**（恢复规格硬约束）；`insight-host` 子进程降级为**插件自声明的可选执行档**（Tier 1），而非唯一路径 | v1.0 把所有插件塞进子进程，与"内核用 std.DynLib 运行时加载"的硬约束冲突，且让阶段 0 就背上 IPC 全副装备 |
| R2 | **跨 ABI 内存一律"调用方分配"**，两阶段查询（size → alloc → fill），废除 v1.0 的"插件分配、内核释放" | 跨运行时释放堆内存（Windows 上 ucrt/msvcrt/Zig libc 三套堆并存）必然崩溃；这是 v1.0 最危险的错误 |
| R3 | ABI 版本纪律用 **`api_size`(cbSize) + `abi_major` + 按主版本导出符号**，替换 v1.0 含糊的"末尾追加字段" | "追加字段"只有在双方都遵守 cbSize 纪律时才安全；v1.0 没写这个前提 |
| R4 | **文本按可见行窗口分页读取**（`read_lines`），替换 v1.0 的整文件 `get_text` | 100MB 日志/百万行文件会被整文件切片拖死 OOM；分页让大文件可行 |
| R5 | **视频帧走宿主帧槽池**（acquire/commit，SPSC 无锁），进程档只是同一 ABI 的转发 shim | v1.0 的"每帧 IPC 拷贝"被推迟到真正需要进程隔离的插件；1080p60 NV12 ≈ 180MB/s 的每帧 IPC 是纯开销 |
| R6 | **明确线程模型与锁纪律**：UI 线程独占 GPU；插件解码线程只经 HostServices 交数据；GPU 上传集中在帧首 | v1.0 完全没写并发模型；SDL_GPU 设备非线程安全，乱用会得到驱动级崩溃 |
| R7 | 按 Zig 0.17 现实修正接入方式：**`@cImport` 已移除**，C 头文件统一走官方 `translate_c` 外部包在 build.zig 中翻译 | v1.0 全篇使用 `@cImport`，在 0.17 上不编译 |
| R8 | **`std.DynLib` 在 0.17.1 仍存在**（`lib/std/dynamic_library.zig`），但 **Windows 无实现**：插件加载器需平台分叉（Unix→`std.DynLib`，Windows→`LoadLibraryW` 薄封装）；Linux 无 libc 时走纯 Zig ELF 加载器 | 规格引用 `std.DynLib` 成立，但需知道它的平台边界 |
| R9 | **字体光栅化（FreeType）定位为 UI 基础设施依赖**并明确写入例外条款；字体文件元数据/预览才是插件能力 | v1.0 把 FreeType 塞进 FontAtlas 却不解释这为何不违反"UI 框架不认识格式" |
| R10 | **撤销模型落地**：内核持有 (op, 逆op) 记录；文本逆op可推导，图片编辑用快照式撤销；宿主重启后丢弃撤销 | v1.0 只画了 `UndoStack` 一个方框 |
| R11 | 补上 v1.0 缺失的**错误码模型、取消协议、日志通道、libc 策略、测试策略（ABI 一致性/崩溃注入/模糊测试）、分发布局** | 没有这些，"可行"不成立 |
| R12 | 3D 库选型修正：**FBX 首选 ufbx（单文件 C 库，MIT）**，Assimp 仅作 DAE/ABC 兜底且默认进程档 | Assimp 历史 CVE 面大、是 C++ 库（Zig 无法直接吃 C++ 头），v1.0 把它当唯一选项不现实 |

---

## 1. 目标、范围与不变量

### 1.1 定位

Insight 是跨平台"查看 + 轻编辑"入口：对大量常见格式提供**基础预览**与**简单编辑**，不做专业 IDE/媒体编辑器。项目规模预期大、格式持续增长 → **可扩展性是第一优先级**。

### 1.2 能力矩阵（沿袭规格，是验收范围清单）

| 类别 | 格式 | 预览 | 编辑 | 说明 |
|---|---|---|---|---|
| 文本 | txt, log, json, xml, yml, code | ✅ | ✅ | 行号/光标/选区/滚动/撤销 |
| 图片 | jpg/jpeg, png, gif, webp, bmp, svg | ✅ | ✅ | 裁剪/缩放/调色/导出 |
| 视频 | mp4, mkv, webm, mov, avi, h264, h265 | ✅ | ❌ | 播放/暂停/seek/时间轴 |
| 音频 | mp3, flac, wav, ogg, opus, aiff | ✅ | ❌ | 播放/暂停/seek/波形 |
| 2D 资产 | dds, ktx, ktx2, basis, ase/aseprite, spine | ✅ | 视格式 | 至少预览；aseprite 帧/图层 |
| 字体 | ttf, otf | ✅ | ❌ | 元数据 + 字形渲染预览 |
| 3D 资产 | gltf/glb, obj, mtl, fbx, ply, stl, dae, abc | ✅ | ❌ | 只读：轨道相机、网格/材质/动画 |
| 编程相关 | dll/so, exe, readelf/objdump/nm 视图 | ✅ | ❌ | 符号/节头/导入导出/反汇编 |

**边界重申：** 3D、音视频、二进制只读；图片与文本是唯二需要写回的类别；2D 资产按格式逐个决定。

### 1.3 三个不变量（架构的宪法）

1. **内核不认识格式。** 内核永远不 `@import` 任何格式解析库；它只消费 ABI 返回的能力描述符与数据块。
2. **View 不认识 GPU。** View 只拥有交互状态、只生产 DrawList、只通过 `TextureId` 引用纹理；不调用任何 `SDL_GPU*` 函数。
3. **插件不认识 UI。** 插件只做解码、文档模型内存、可选编辑原语；不接触窗口/GPU/UI 控件；与内核的交互面只有 C ABI。

三个不变量成立时，**新增格式 = 写一个独立动态库放进插件目录**，内核、UI 框架、View 原型全部零改动。

---

## 2. 分层架构

### 2.1 分层图与依赖方向

```
┌──────────────────────────────────────────────────────────────────────┐
│ 内核层 core/                                                            │
│   App 状态机 · 事件循环 · DocManager · PluginManager · CapabilityRegistry│
│   WritebackArbiter · UndoStack · 配置 · 日志 · 崩溃监督与熔断             │
└───────┬─────────────────────┬────────────────────────┬────────────────┘
        │ 直接调用              │ 直接调用                 │ C ABI（唯一跨插件边界）
        ▼                      ▼                         ▼
┌────────────────┐   ┌────────────────────┐   ┌─────────────────────────┐
│ 平台适配层       │   │ UI 框架层 ui/        │   │ 插件（动态库，进程内 Tier 0）│
│ platform/       │   │ DrawList · Renderer  │   │ 或经由 insight-host（Tier 1）│
│ Window · GPU    │   │ TexturePool · Font   │   │ 解码/文档模型/编辑原语        │
│ EventPump ·     │   │ Atlas · InputRouter  │   │ 永远不碰 GPU / UI           │
│ AudioDevice ·   │   │ ScenePipeline        │   └────────────┬────────────┘
│ PluginLoader    │   └──────────┬──────────┘                │ 数据块（调用方分配）
└────────────────┘              │                           ▼
                                │              内核 DocHandle / DocCache
                                ▼
                     ┌──────────────────────────┐
                     │ 视图层 views/（四原型）     │
                     │ TextView · CanvasView     │
                     │ InspectorView · MediaView │
                     │ 只产 DrawList，只持 TextureId │
                     └──────────────────────────┘
```

**依赖方向规则（编译期强制）：**

- `core` 依赖 `platform`、`ui`、`abi`；不依赖 `views`（通过窄接口反向注入）。
- `views` 依赖 `ui`（DrawList 类型）与 `abi`（数据块类型）；不依赖 `platform`。
- `ui` 依赖 `platform`（`SDL_GPUDevice*` 只在 platform 与 ui 之间传递）；不依赖 `core`、`views`、任何插件。
- `platform` 只依赖 SDL3 与 `abi`；不认识文档、格式、View。
- 插件只依赖 `abi`（+ 自己链接的解码库）；**插件的编译不引入内核任何模块**（由独立 build.zig 保证）。

### 2.2 线程模型与锁纪律

| 线程 | 职责 | 约束 |
|---|---|---|
| **T0 UI 线程** | SDL 事件泵、DrawList 构建、**全部 GPU 调用**（SDL_GPU 设备非线程安全）、帧循环 | 唯一的 GPU 所有者；帧循环：输入 → View.build → 帧首上传 → 渲染 → submit |
| **Worker 线程池**（内核，`std.Io.Group`） | 并行 `probe`、打开文档时的同步数据请求、缩略图 | 只碰 DocHandle 的"待填充"槽位，不碰 UI 与 GPU |
| **插件解码线程**（插件自建） | 视频/音频解码循环、seek | 只经 `HostServices` 与内核交互；**绝不回调 UI/GPU**；遵守取消轮询 |
| **SDL 音频回调线程** | 从内核 PCM ring 拉样本喂设备 | 只读 ring 读指针，无锁 |

**锁纪律：** 高频数据面（帧槽、PCM ring、行窗口缓存）全部用**无锁单写单读**（原子序号 + 槽位池），跨线程互斥仅存在于低频控制面（打开/关闭/seek/配置），用 `std.Io.Mutex`/`std.Io.Event`。**任何线程都不持有锁跨过 ABI 调用**（插件回调期间内核不持锁，避免死锁与崩溃扩散）。

### 2.3 打开文件的完整时序（数据流主路径）

```
OpenFile(path)
 ├─ 1. 读取 head 4KB + tail 4KB，算缓存键（size, head-hash, tail-hash）
 ├─ 2. 命中 probe 缓存 → 跳过探测
 │    未命中 → worker 池并行调用所有已启用插件的 probe(head, tail, read_at)
 ├─ 3. 排序：所需能力命中 > 置信度 > 插件优先级 > 用户偏好 > 扩展名 tie-break
 │    多候选 → "打开方式"菜单（如 SVG：preview_image / edit_text）
 ├─ 4. plugin_mgr 加载/复用插件（Tier 0 进程内 DynLib；Tier 1 启动 insight-host）
 ├─ 5. create_doc(path, capability) → DocId；doc_info → 选择 View 原型
 ├─ 6. View 挂载；按需异步拉数据（文本行窗口 / 图片像素 / 帧流 / 场景）
 │    每步都带 progress 回调与取消
 └─ 7. 失败/崩溃 → 错误态视图（含"以十六进制打开"兜底）
```

---

## 3. 关键机制设计

### 3.1 插件执行双档位（Tiered Execution）

规格硬约束是"内核用 `std.DynLib` 运行时加载"。**Tier 0 进程内加载是默认与主路径**；进程隔离是为高风险插件提供的**可选执行档**，不是普遍义务。

```
plugin_runtime.zig
  PluginRuntime = union(enum) {
      in_proc: InProc,          // Tier 0：std.DynLib（Unix）/ LoadLibraryW（Windows）
      host:    HostClient,      // Tier 1：insight-host 子进程 + IPC shim
  };
  // 内核调用面完全一致：run 一个 Runtime，同一份 PluginApi 指针/代理
```

| | Tier 0（进程内，默认） | Tier 1（进程隔离，插件声明） |
|---|---|---|
| 适用 | 纯解析插件：文本、stb 图片、dr_libs 音频、cgltf/ufbx、二进制检查、字体元数据 | FFmpeg 视频、Assimp、第三方不可信大解析器 |
| 声明方式 | 清单默认 | `plugin.json` 里 `"isolation": "process"`（用户可在配置中覆盖） |
| 崩溃后果 | 无法硬捕获（诚实声明）→ 见下方缓解 | 子进程死亡不影响内核；文档转"插件已崩溃"状态，可一键重启 |
| 数据面 | 直通指针（零拷贝） | 同一 ABI 的转发 shim + 共享内存数据块（**阶段 3 才需要实现**） |
| 额外成本 | 无 | 宿主可执行 + IPC 协议 + 心跳看门狗 |

**进程内崩溃的缓解措施（Tier 0 的诚实边界）：** 段错误/栈溢出/OOM 无法在进程内安全捕获，因此：① 全局崩溃处理器写栈回溯日志（`std.options.enable_segfault_handler` + alt signal stack）；② 脏文档自动保存计时器（默认 60s，编辑后重置）；③ 崩溃计数熔断：同一插件 10 分钟内崩溃 3 次 → 自动禁用并提示升级到 Tier 1 或修复；④ 下次启动时提示"上次因插件 X 崩溃，是否禁用"。

**Tier 1 监督器：** `std.process.spawn(io, .{ .argv = &.{ host_exe, plugin_path, "--pipe", fd }, .stdout = .pipe, .stderr = .pipe })`；`child.wait(io)` 返回 `std.process.Child.Term`（`.exited`/`.signal`/`.stopped`/`.unknown`）；心跳 5s 超时 → `child.kill(io)` → 重启 → 连续 3 次熔断。管道 EOF 即崩溃信号。

### 3.2 能力路由（按能力而非扩展名）

**探测协议：** 内核读取 head 4KB + tail 4KB（zip 系格式的中央目录、MP3 的 ID3v1 在尾部），连同路径与 `read_at` 回调（插件按需再读任意偏移，如 MP4 moov 位置）交给 `probe`。`probe` 返回 **置信度 0–1000 + 能力位图**，多个插件可同时命中（PNG 既是图片也是字节流）。

**排序：** ① 请求能力 ∈ 能力位图（硬过滤）→ ② 置信度降序 → ③ 插件优先级 → ④ 用户偏好（"默认用 X 打开"）→ ⑤ 扩展名仅作**同置信度 tie-break**（如无魔数的纯文本文件）。

**缓存：** (文件大小, head-hash, tail-hash) 为键的小 LRU；命中则跳过全部探测（同目录下 1000 个同类文件的场景）。

**多能力文件：** 一个文件可暴露多能力（SVG：`preview_image` 光栅化视图 + `edit_text` XML 文本编辑）。`create_doc(path, capability)` 按能力创建**不同的文档实例**；内核可随时在同一文件上切换能力（"打开方式"菜单），无需重载文件字节。

**兜底链：** 无插件命中 → ① 编码检测通过则按 UTF-8/Latin-1 文本打开 → ② 否则内核**内置 hex dump 视图**（只读字节行，不解析任何格式，不违反不变量）。

### 3.3 内存所有权规则（跨 ABI 唯一纪律）

**规则（全部写入 ABI 头注释，并由一致性测试强制）：**

1. **一切跨边界缓冲由调用方（内核）分配**；插件只写入。两阶段：先 `*_size`/`stats`/`describe` 查询，再分配，再 `read_*` 填充。查询允许返回"本次写不下"（`out_written > cap` 的语义为截断 + `Status.ok`，调用方扩容重试）。
2. **插件永不把堆内存交给内核释放；内核永不释放插件分配的指针。** 插件内部对象（`Doc`、解码器状态）由插件 `destroy_doc` 自理。
3. **帧缓冲是内核持有的槽位池**：插件 `acquire_frame_slot` → 填充 → `commit_frame`（带 PTS）；槽位序号单调递增，UI 线程只消费最新，过期槽位由内核回收重发。视频帧**零拷贝**（插件直接写入内核提供的像素内存）。
4. 跨边界的字符串：`[*:0]const u8`（C 串）或 `ptr + len`；**不出现 Zig 切片、错误联合、可选类型、泛型**。

为什么不能"插件分配、内核释放"：Zig 程序与 C 库可以挂在不同的堆上（Windows：ucrt / msvcrt / Zig 自带 libc 三套；Linux：静态 musl 插件 vs 内核的堆）。跨堆 `free` 是未定义行为，且**没有任何运行时检测手段**。调用方分配在结构上消灭了这个问题。

### 3.4 错误模型、取消与日志

- **错误码：** `Status`（`extern enum(i32)`：ok/unsupported/invalid_arg/decode_error/cancelled/out_of_memory/io_error/internal）。所有 ABI 函数返回 `Status`；细节经 `last_error(doc)` 取 512 字节消息（插件内部环形缓冲，线程本地）。
- **取消：** 长任务（大图解码、seek）由内核置取消标志，插件在循环中轮询 `services.is_cancelled(user_data)`；返回 `Status.cancelled`。进程档下取消经共享标志字。**内核从不无限期等待插件**：同步调用默认带 30s 超时（配置可调），超时视为挂死（Tier 0 → 熔断计数；Tier 1 → kill+重启）。
- **日志：** 插件经 `services.log(level, msg)` 写入内核日志 sink（文件 + 可选 UI 控制台）；插件**不得**直接 printf（分发产物里没有可靠 stderr，且会污染日志格式）。

### 3.5 编辑、撤销与写回

**编辑操作流：**

```
View 捕获输入 → 构造 EditOp（纯数据）
  → 内核 UndoStack 记录 (op, inverse) 并转发插件 apply_edit
  → 插件更新内存模型，返回变更行范围（文本）/ 置脏（图像）
  → 内核标记 dirty、通知 View 失效缓存、触发自动保存计时器
```

- **文本编辑**（insert/delete/replace，字节偏移在文档坐标中，UTF-8 安全）：逆操作可由 op 推导（insert↔delete），内核**不重放整段历史**，undo = 对插件 apply 逆op。
- **图片编辑**（crop/resize/adjust）：不可逆 → **快照式撤销**（编辑前 RGBA 快照入栈；快照预算默认 512MB，超出则放弃该次撤销能力并提示）。
- **写回（WritebackArbiter）**：只有显式 Save / Save As 触发。`serialize_size` → 内核分配 → `serialize` 出字节流 → 内核写 `目标路径 + ".insight-tmp"` → flush+fsync → **原子 rename** → 清 dirty。插件永远不打开文件写；临时文件与目标同目录保证 rename 原子性。文本编码/换行风格由插件的解码器-编码器对保持（UTF-8 BOM、CRLF 不丢）。
- 宿主重启/插件重载后：撤销栈**整体丢弃**（逆op 对应的文档状态已不可信），文档保持最新内容，UI 提示"撤销历史已失效"。

### 3.6 媒体帧交接与 A/V 同步

**视频（拉-推混合）：** 控制面（play/pause/seek/速度）由内核调 `MediaApi` 的同步小函数；数据面由插件解码线程推送：

```
插件解码线程                             内核 UI 线程（帧首）
  acquire_frame_slot(w,h,fmt) ──►  槽位池（4 个 NV12/RGBA8 槽，原子序号）
  FFmpeg 解码写入槽内存               take_latest() 只拿最新序号
  commit_frame(slot, pts_ms)         → GPU 上传（copy pass）→ TextureId → MediaView
  槽满：复用最旧槽（覆盖写入）        （UI 线程零等待；解码器永不阻塞 UI）
```

帧率跟不上时丢旧帧保 UI 流畅；PTS 单调性由槽序号保证。1080p60 NV12 ≈ 3.1MB/帧，槽位池 4 槽 ≈ 12.5MB 常驻，可接受。

**音频：** 插件解码线程把 PCM `push_audio` 进内核持有的 `SDL_AudioStream`（SDL 保证跨线程 put/get 安全，自动重采样到设备格式）；设备回调侧由 SDL 拉取。音频驱动播放头 = **主时钟**；视频帧按 PTS 对主时钟：超前 > 阈值丢弃、落后 > 阈值等待/重采样策略由 MediaView 参数化。seek：内核置取消 → 解码线程 flush 槽池与音频流 → 重新定位 PTS 起点。

**波形：** 打开时插件一次性降采样全曲 → 峰值幅度 `f32[]`（≤ 4096 点）→ 内核缓存 → MediaView 以折线（DrawList 线段顶点）绘制，缩放时按窗口重采样。大文件按需分段请求。

### 3.7 3D 离屏渲染与合成

`ScenePipeline`（UI 框架层）拥有：离屏颜色纹理（`SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | SDL_GPU_TEXTUREUSAGE_SAMPLED`）+ 深度纹理 + 轨道相机状态。每帧顺序：

```
1. copy pass      ：顶点/索引/UI 顶点/新纹理像素上传（帧首集中）
2. 离屏 3D pass   ：绑定离屏颜色+深度，绘制网格（插件 CPU 采样动画后提交的几何）
3. 主 2D pass     ：swapchain 为目标；CanvasView 的 DrawList 里
                    blit(offscreen TextureId) → 作为普通纹理矩形采样合成
4. submit
```

插件只返回**按时间采样的几何**（`read_geometry(time_ms, ...)`：静态网格缓存一次，蒙皮动画每次由插件 CPU 计算顶点后填入调用方缓冲）——插件不接触 GPU，动画蒙皮发生在插件侧（对预览规模够用；性能上限在阶段 5 压测中显式测量）。相机旋转输入由 CanvasView 捕获后调用 ScenePipeline 相机控制器；3D **不是**独立 View 原型，而是 CanvasView 的一种纹理来源。

---

## 4. C ABI 设计（`abi/insight_abi.zig`，权威定义）

### 4.1 版本纪律

```
abi_major   —— 破坏性变更才 +1；不匹配 → 内核拒绝加载（明确报错文案）
api_size    —— struct 首字段 = @sizeOf(@This())；内核清零分配，插件填自己编译
               版本范围内的字段；内核按 min(api_size, 自己认知的大小) 读取。
               "末尾追加字段"只有在双方都遵守 cbSize 时才安全 —— 这是纪律本身。
导出符号    —— 固定为 insight_plugin_api；major 变更时新增 insight_plugin_api_v2，
               内核按 major 依次尝试。旧符号保留一版过渡。
清单校验    —— plugin.json 声明 { id, abi_major, api_size, capabilities,
               isolation, min_kernel }；与运行时读取交叉校验，不一致拒绝。
```

### 4.2 基础类型

```zig
// abi/insight_abi.zig —— 内核与插件共同 @import 的唯一 ABI 契约
// 规则：仅 extern struct / extern enum / callconv(.c) 函数指针 /
//       [*]const u8 + len / [*:0]const u8；无切片、无错误联合、无可选。

pub const ABI_MAJOR: u32 = 1;

pub const Capability = extern enum(u32) {
    preview_text = 1,
    preview_image = 2,
    preview_audio = 3,
    preview_video = 4,
    preview_2d_asset = 5,
    preview_font = 6,
    preview_3d = 7,
    preview_binary = 8,
    edit_text = 9,
    edit_image = 10,
    edit_2d_asset = 11,
};

pub const CapabilityMask = u64;
pub fn mask(comptime caps: []const Capability) CapabilityMask {
    comptime var m: CapabilityMask = 0;
    inline for (caps) |c| m |= @as(u64, 1) << @intCast(@backingInt(c));
    return m;
}

pub const Status = extern enum(i32) {
    ok = 0,
    unsupported = -1,
    invalid_arg = -2,
    decode_error = -3,
    cancelled = -4,
    out_of_memory = -5,
    io_error = -6,
    internal = -7,
};

pub const ProbeInput = extern struct {
    path: [*:0]const u8,
    head: [*]const u8, head_len: usize,
    tail: [*]const u8, tail_len: usize,
    file_size: u64,
    /// 按需再读任意偏移（MP4 moov、zip EOCD 等）。由内核实现。
    read_at: ?*const fn (ctx: ?*anyopaque, offset: u64,
                         buf: [*]u8, cap: usize,
                         out_len: *usize) callconv(.c) Status,
    read_ctx: ?*anyopaque,
};

pub const ProbeResult = extern struct {
    confidence: u32,          // 0..1000；0 = 不支持
    capabilities: CapabilityMask,
    display_name: [64]u8,     // "JPEG 图像" —— 打开方式菜单直接使用
};

pub const Doc = opaque {};    // 插件内部文档对象；内核视为不透明令牌

pub const OpenRequest = extern struct {
    path: [*:0]const u8,
    capability: Capability,
    read_only: bool,
    /// 内核侧 DocHandle 上下文；插件原样传给 HostServices 回调，不得解引用。
    user_data: ?*anyopaque,
};

pub const DocInfo = extern struct {
    capabilities: CapabilityMask,
    is_editable: bool,
    size_bytes: u64,
};
```

### 4.3 文档能力接口（按能力分组的可选函数表）

**巨大 union 被拒绝。** 每个能力一个 extern 子表；`PluginApi` 里该子表指针非空即代表支持。新增能力 = ABI minor bump + 追加一个子表指针字段（受 cbSize 纪律保护），内核不修改。

```zig
// ---- 文本：行窗口分页 + 编辑 ----
pub const Encoding = extern enum(u32) { utf8, utf16_le, utf16_be, latin1, unknown };
pub const NewlineStyle = extern enum(u32) { lf, crlf, cr, mixed };

pub const TextStats = extern struct {
    byte_len: u64,
    line_count: u64,
    encoding: Encoding,
    newline: NewlineStyle,
};

pub const TextLine = extern struct {
    byte_offset: u64,      // 行首在文档坐标中的偏移（UTF-8 字节）
    byte_len: u32,         // 行内容长度（不含换行符）
    newline_len: u8,       // 0 / 1 / 2
};

pub const LineRangeRequest = extern struct {
    first_line: u64,       // 0-based
    max_lines: u32,
    max_bytes: u32,
};

pub const LineRange = extern struct {
    // 行内容按行号顺序拼接（不含换行符）；行描述在 lines[]
    bytes: [*]u8, byte_cap: usize, byte_written: *usize,
    lines: [*]TextLine, line_cap: usize, line_written: *usize,
    total_lines: u64,
};

pub const TextApi = extern struct {
    stats: *const fn (doc: *Doc, out: *TextStats) callconv(.c) Status,
    /// 返回 [first_line, first_line+max_lines) 窗口；编辑后 first_line 之前
    /// 的偏移失效由内核按 EditResult 处理。
    read_lines: *const fn (doc: *Doc, req: *const LineRangeRequest,
                           out: *LineRange) callconv(.c) Status,
    apply_edit: *const fn (doc: *Doc, op: *const EditOp,
                           out: *EditResult) callconv(.c) Status,
    serialize_size: *const fn (doc: *Doc, out_bytes: *u64) callconv(.c) Status,
    serialize: *const fn (doc: *Doc, buf: [*]u8, cap: usize,
                          written: *usize) callconv(.c) Status,
};

// ---- 图像：两阶段 + 目标尺寸提示（大图预览）----
pub const PixelFormat = extern enum(u32) { rgba8, bgra8, r8 };
pub const ImageDesc = extern struct {
    width: u32, height: u32, stride_bytes: u32, format: PixelFormat,
};
pub const ImageApi = extern struct {
    /// max_dim = 0 取原图；否则长边缩到 max_dim（避免 100MP 图上传）
    describe: *const fn (doc: *Doc, max_dim: u32,
                         out: *ImageDesc) callconv(.c) Status,
    read_pixels: *const fn (doc: *Doc, max_dim: u32, buf: [*]u8, cap: usize,
                            written: *usize) callconv(.c) Status,
    apply_edit: *const fn (doc: *Doc, op: *const EditOp) callconv(.c) Status,
    serialize_size: *const fn (doc: *Doc, out_bytes: *u64) callconv(.c) Status,
    serialize: *const fn (doc: *Doc, buf: [*]u8, cap: usize,
                          written: *usize) callconv(.c) Status,
};

// ---- 媒体：控制面同步小函数 + 数据面帧槽推送（见 HostServices）----
pub const MediaInfo = extern struct {
    duration_ms: i64,
    has_audio: bool, has_video: bool,
    width: u32, height: u32,
    nominal_fps: f32,
};
pub const MediaApi = extern struct {
    info: *const fn (doc: *Doc, out: *MediaInfo) callconv(.c) Status,
    start: *const fn (doc: *Doc, start_ms: i64, speed: f32) callconv(.c) Status,
    seek: *const fn (doc: *Doc, ms: i64) callconv(.c) Status,
    pause: *const fn (doc: *Doc) callconv(.c) Status,
    stop: *const fn (doc: *Doc) callconv(.c) Status,
};

// ---- 场景（3D 只读）：插件按时间采样几何，CPU 侧蒙皮 ----
pub const SceneVertex = extern struct {
    px: f32, py: f32, pz: f32, nx: f32, ny: f32, nz: f32, u: f32, v: f32,
};
pub const MeshRange = extern struct {
    vertex_offset: u32, vertex_count: u32,
    index_offset: u32, index_count: u32,
    material_index: i32,
};
pub const Material = extern struct {
    base_color: [4]f32, metallic: f32, roughness: f32,
    tex_base_color: i32,      // -1 = 无；否则为场景纹理表索引
    alpha_mode: u32,          // 0 opaque / 1 blend
};
pub const SceneInfo = extern struct {
    mesh_count: u32, material_count: u32, texture_count: u32,
    has_animation: bool, duration_ms: i64,
    bounds_min: [3]f32, bounds_max: [3]f32,
};
pub const SceneApi = extern struct {
    info: *const fn (doc: *Doc, out: *SceneInfo) callconv(.c) Status,
    read_geometry: *const fn (
        doc: *Doc, time_ms: i64,
        verts: [*]SceneVertex, vert_cap: usize, vert_written: *usize,
        idx: [*]u32, idx_cap: usize, idx_written: *usize,
        meshes: [*]MeshRange, mesh_cap: usize, mesh_written: *usize,
        materials: [*]Material, mat_cap: usize, mat_written: *usize,
    ) callconv(.c) Status,
    read_texture: *const fn (doc: *Doc, tex_index: u32, buf: [*]u8, cap: usize,
                             out_desc: *ImageDesc, written: *usize) callconv(.c) Status,
};

// ---- 结构检查（字体元数据/二进制节表/2D 资产元数据统一走行-树通道）----
pub const RowKind = extern enum(u32) { group, leaf, key_value, header };
pub const InspectorRow = extern struct {
    kind: RowKind, indent: u16, flags: u16,     // flags: 可折叠/选中色等
    label_off: u32, label_len: u32,             // 指向 chunk.text
    value_off: u32, value_len: u32,
};
pub const InspectorRequest = extern struct { start_row: u64, max_rows: u32 };
pub const InspectorChunk = extern struct {
    text: [*]u8, text_cap: usize, text_written: *usize,
    rows: [*]InspectorRow, row_cap: usize, row_written: *usize,
    total_rows: u64, done: bool,
};
pub const InspectorApi = extern struct {
    read_rows: *const fn (doc: *Doc, req: *const InspectorRequest,
                          out: *InspectorChunk) callconv(.c) Status,
};
```

### 4.4 编辑操作与撤销挂钩

```zig
pub const EditOpKind = extern enum(u32) {
    text_insert, text_delete, text_replace,
    image_crop, image_resize, image_adjust,
    asset_op,           // 2D 资产：预留；语义由 payload 头部自描述
};

pub const EditOp = extern struct {
    kind: EditOpKind,
    offset: u64,          // 文本：文档字节偏移；图像：区域起始 x,y（packed）
    remove_len: u64,      // 文本删除长度；图像：区域宽高（packed）
    payload: [*]const u8, // insert 内容 / 调色参数 / asset 指令
    payload_len: usize,
    param: [8]f32,        // 数值参数（crop 比例、resize 尺寸、亮度/对比度…）
};

pub const EditResult = extern struct {
    /// 文本编辑后，从 first_changed_line 起的行号/偏移全部失效；
    /// View 据此丢弃行缓存窗口。
    first_changed_line: u64,
    new_line_count: u64,
    new_byte_len: u64,
};
```

**插件不实现撤销。** 内核 `UndoStack` 持记录：

```zig
// core/document.zig（内核侧，非 ABI）
const UndoRecord = union(enum) {
    text: struct { op: EditOp, inverse: EditOp },  // 逆op由内核推导
    image: struct { snapshot: []u8 },              // RGBA 快照，预算内
};
// undo = 对插件 apply(inverse)；redo = apply(op)。
```

### 4.5 宿主服务表（内核 → 插件；init 时传入，插件只存指针）

```zig
pub const AudioSpec = extern struct {
    sample_rate: u32, channels: u8, format: u32,  // SDL_AUDIO_* 值域
};

pub const FrameSlot = extern struct {
    id: u64,                 // 单调递增槽序号
    width: u32, height: u32,
    format: PixelFormat,     // 视频帧扩展：nv12 由插件私有扩展定义
    data: [*]u8, capacity: usize,
    used: usize,             // 实际填充字节数
    pts_ms: i64,
    keyframe: bool,
};

pub const HostServicesV1 = extern struct {
    api_size: u32,           // 同 cbSize 纪律
    log: *const fn (level: u8, msg: [*:0]const u8) callconv(.c) void,
    now_ms: *const fn () callconv(.c) i64,
    is_cancelled: *const fn (user_data: ?*anyopaque) callconv(.c) bool,
    report_progress: *const fn (user_data: ?*anyopaque, fraction: f32,
                                msg: [*:0]const u8) callconv(.c) void,
    // —— 帧槽池：内核持有内存，插件借用写入，零拷贝 ——
    acquire_frame_slot: *const fn (user_data: ?*anyopaque, width: u32, height: u32,
                                   format: PixelFormat,
                                   out: *FrameSlot) callconv(.c) Status,
    commit_frame: *const fn (user_data: ?*anyopaque, slot: *FrameSlot) callconv(.c) void,
    // —— 音频 ——
    get_audio_spec: *const fn (user_data: ?*anyopaque, out: *AudioSpec) callconv(.c) void,
    push_audio: *const fn (user_data: ?*anyopaque, samples: [*]const u8,
                           byte_len: usize) callconv(.c) Status,
};
```

`user_data` 是 `OpenRequest.user_data` 的透传（内核 DocHandle 上下文），插件**不得解引用**——它只是回传令牌。这避免插件持有关键数据结构的所有权。

### 4.6 插件函数表与导出

```zig
pub const PluginApi = extern struct {
    api_size: u32,            // = @sizeOf(@This())
    abi_major: u32,           // = ABI_MAJOR
    plugin_id: [64]u8,        // "insight.image_basic"，与清单一致

    init: *const fn (services: *const HostServicesV1) callconv(.c) Status,
    shutdown: *const fn () callconv(.c) void,
    probe: *const fn (input: *const ProbeInput,
                      out: *ProbeResult) callconv(.c) void,
    create_doc: *const fn (req: *const OpenRequest,
                           out_doc: *?*Doc) callconv(.c) Status,
    destroy_doc: *const fn (doc: *Doc) callconv(.c) void,
    doc_info: *const fn (doc: *Doc, out: *DocInfo) callconv(.c) void,
    last_error: *const fn (doc: ?*Doc, buf: [*]u8, cap: usize,
                           written: *usize) callconv(.c) void,

    // 可选能力子表：null = 不支持。新增能力在末尾追加（cbSize 保护）。
    text: ?*const TextApi,
    image: ?*const ImageApi,
    media: ?*const MediaApi,
    scene: ?*const SceneApi,
    inspector: ?*const InspectorApi,
};

/// 插件必须导出：返回静态函数表。
export fn insight_plugin_api() callconv(.c) *const PluginApi {
    return &api;
}
const api: PluginApi = .{
    .api_size = @sizeOf(PluginApi),
    .abi_major = ABI_MAJOR,
    .plugin_id = "insight.image_basic" ++ @splat(0),
    .init = init,
    .shutdown = shutdown,
    .probe = probe,
    .create_doc = createDoc,
    .destroy_doc = destroyDoc,
    .doc_info = docInfo,
    .last_error = lastError,
    .text = null,
    .image = &image_api,
    .media = null,
    .scene = null,
    .inspector = null,
};
```

**插件加载器（内核侧，平台分叉）：**

```zig
// platform/plugin_loader.zig
pub const LoadedLib = switch (builtin.target.os.tag) {
    // Unix：std.DynLib（0.17.1：lib/std/dynamic_library.zig）
    // 注意：Linux 上内核若以 !link_libc 或静态 musl 构建，
    // DynLib 走纯 Zig ELF 加载器（ElfDynLib），连 dlopen 都不需要。
    .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => struct {
        lib: std.DynLib,
        pub fn open(path: []const u8) !@This() {
            return .{ .lib = try std.DynLib.open(path) };
        }
        pub fn lookup(self: *@This(), comptime T: type, name: [:0]const u8) ?T {
            return self.lib.lookup(T, name);
        }
        pub fn close(self: *@This()) void { self.lib.close(); }
    },
    // Windows：0.17 的 std.DynLib 无 Windows 实现 —— 薄封装 kernel32
    .windows => struct {
        handle: std.os.windows.HMODULE,
        pub fn open(path: []const u8) !@This() { /* LoadLibraryW */ },
        pub fn lookup(self: *@This(), comptime T: type, name: [:0]const u8) ?T {
            // GetProcAddress + @ptrCast + @alignCast
        },
        pub fn close(self: *@This()) void { /* FreeLibrary */ },
    },
    else => @compileError("unsupported platform"),
};
```

### 4.7 进程档（Tier 1）IPC —— 阶段 3+ 才实现，ABI 不变

`insight-host` 是极小的可执行：`std.DynLib.open(plugin)` → `init` → 把 `PluginApi` 调用**原样转发**：控制面走双向管道（长度前缀帧：opcode + 请求体/响应体），数据面（帧槽、大像素、几何）走**共享内存块**（内核映射一块 arena 给宿主，槽位语义与进程内完全一致）。ABI 结构在两个进程间**按字节级复用**（全部 extern struct，无指针跨进程——指针字段在 IPC 帧中替换为块内偏移）。宿主的职责只有：加载、转发、心跳回应、崩溃即死。**插件代码不知道自己跑在哪个档位。**

### 4.8 C 头文件策略（Zig 0.17 现实）

Zig 0.17 **移除了 `@cImport`**。规则：

- `abi/insight_abi.zig` 是**权威定义**（Zig 插件直接 `@import`）。
- `abi/insight_plugin.h` 是为 C 插件作者维护的镜像；一致性由**编译期静态断言测试**保证（`comptime` 比对 sizeof/offsetof，跑在 `zig build test` 里）。
- 内核与插件要吃的 C 头（SDL3、FreeType、FFmpeg、Capstone…）统一在 build.zig 用官方 `translate_c` 包翻译：`zig fetch --save git+https://codeberg.org/ziglang/translate-c#zig-0.17.x`，生成 Zig 模块后 `@import("sdl3")`。**任何 .zig 源码里不得出现 `@cImport`。**

---

## 5. 内核文档模型与 View 原型

### 5.1 DocHandle 与缓存（内核侧）

```zig
// core/document.zig
pub const DocHandle = struct {
    id: u64,
    plugin_id: [64]u8,
    capability: Capability,
    runtime: *PluginRuntime,          // Tier 0/1 统一
    doc: ?*abi.Doc,                   // 插件不透明令牌
    view: View,                       // 四原型之一
    dirty: bool,
    generation: u64,                  // 数据每次失效 +1；缓存键
    undo: UndoStack,
    cache: DocCache,
    state: enum { opening, ready, error, crashed, closed },
};

pub const DocCache = struct {
    // 文本：可见行窗口 + 起始行 + generation；窗口外数据永远不缓存
    text_window: ?struct { first_line: u64, bytes: []u8, lines: []abi.TextLine },
    // 图像：预览像素（按当前 max_dim）
    image: ?struct { desc: abi.ImageDesc, pixels: []u8, gen: u64 },
    // 媒体：波形、MediaInfo、帧槽引用
    media: MediaCache,
    // 场景：静态几何缓存（动画帧不缓存）
    scene: ?struct { gen: u64, /* 顶点/索引/材质 + 纹理 TextureId 表 */ },
    // Inspector：已拉取的行块
    inspector: InspectorCache,
};
```

所有权：缓存内存**内核分配**（doc arena，关闭文档时整体释放）；插件内存插件自理。`generation` 使"插件重载后缓存全部失效"变成一次 +1。

### 5.2 View 四原型与窄接口

```zig
pub const View = union(enum) {
    text: TextView,
    canvas: CanvasView,
    inspector: InspectorView,
    media: MediaView,
};

pub const FrameCtx = struct {
    draw_list: *DrawList,
    fonts: *FontBook,                 // shape(text) → 字形四边形
    now_ms: i64,
    viewport: RectF,
    doc: *DocHandle,
    // 服务注入：View 不碰 GPU，但可以"申请"纹理/场景结果
    upload_image: *const fn (desc: abi.ImageDesc, pixels: []const u8) TextureId,
    scene_view: ?*const fn () TextureId,   // 3D 离屏结果；null = 无 3D
    request_media: *const fn (req: MediaRequest) void, // 播放/seek 意图
};

pub const ViewApi = struct {
    build: *const fn (self: *View, ctx: *FrameCtx) void,
    /// 返回 true = 消费该事件；false = 上抛（如全局快捷键）
    input: *const fn (self: *View, ctx: *FrameCtx, ev: InputEvent) bool,
    /// 声明本帧引用的 TextureId，供 TexturePool 引用计数
    retain: *const fn (self: *View, out: *[16]TextureId) usize,
    /// 文档事件：数据变更/重载/插件崩溃/能力切换
    on_doc_event: *const fn (self: *View, ev: DocEvent) void,
};
```

**View 的权利清单：** 读 DocHandle 缓存、产 DrawList、调 shape/upload_image/scene_view、发编辑意图（构造 `EditOp` 提交内核）。**View 的禁止清单：** 任何 `SDL_*` 调用、文件 IO、持有 GPU 句柄、调用插件函数。

### 5.3 各原型的职责与数据流

**TextView**（txt/log/json/xml/yml/code，含 SVG 的 edit_text 能力）：
- 状态：光标（字节偏移+行+列）、选区、滚动、行号栏宽、tab 策略。
- `build`：从 `DocCache.text_window` 取可见行（视口行数 ± 64 行余量），`fonts.shape` 每行 → 文本 run；选区矩形、光标矩形、行号 run；clip 视口。窗口外行**不 shape、不缓存**（百万行文件的开销与视口成正比）。
- 编辑：输入字符 → `EditOp` → 内核 → `EditResult.first_changed_line` → 丢弃该行起的所有缓存 → 下一帧重拉窗口。
- 文本模型本体在**插件**里（规格要求"文档模型内存"属插件）：提供一个共享 Zig 包 `packages/textdoc`（piece table + 行索引 + 编码转换 + 行尾策略），文本类插件直接依赖它，避免每个插件重写一遍。**该包是插件侧代码，内核不 import。**

**CanvasView**（图片、2D 资产、SVG 渲染、3D 视口）：
- 状态：缩放/平移、裁剪框、调色参数、图像编辑模式。
- 纹理来源三种（View 不区分）：① 插件 `read_pixels` → `upload_image`；② 帧槽最新帧（GIF 动画帧也是帧）；③ `scene_view()` 离屏 3D 结果。
- 3D：输入旋转 → ScenePipeline 相机控制器；`build` 里 `blit(offscreen TextureId)`。
- 编辑：裁剪/缩放/调色 → `EditOp{image_*}` 提交 → 插件 apply → 内核重新 `read_pixels` 刷新预览。

**InspectorView**（字体元数据、ELF/PE/Mach-O、2D 资产元数据、JSON 树视图）：
- 状态：行块缓存、折叠集、选中行、搜索过滤。
- 消费 `InspectorChunk`（文本池 + 行描述）：自己展开/折叠/渲染树图标与缩进；大节表按 `start_row` 分页拉取（100 万符号的 .so 不卡）。
- 反汇编视图是 Inspector 行流的特例（行 = 地址+字节+指令文本）。

**MediaView**（音视频）：
- 状态：播放/暂停、位置、速度、音量、波形窗口。
- 视频帧：帧槽最新 → 上传 → blit；波形：峰值数组 → DrawList 折线；进度条/时间戳 = 自绘叠加控件（不引入新控件类型）。

### 5.4 插件与 View 传什么数据（问题索引 Q2 的直接回答）

| 通道 | 载荷 | 所有权 | 方向 |
|---|---|---|---|
| 文本行窗口 | `LineRange`（行内容字节 + 行描述） | 内核分配，插件填充 | 拉取 |
| 图像像素 | `read_pixels` 缓冲 | 内核分配 | 拉取 |
| 视频帧 | `FrameSlot`（内核池） | 内核持有，插件借用 | 推送 |
| 音频 PCM | `push_audio` 缓冲 | 调用方临时缓冲 | 推送 |
| 波形 | 峰值 `f32[]` | 内核分配 | 拉取 |
| 3D 几何/材质/纹理 | `read_geometry`/`read_texture` 缓冲 | 内核分配 | 拉取（按时间） |
| 结构化行 | `InspectorChunk` | 内核分配 | 拉取（分页） |
| 编辑意图 | `EditOp` | View 构造，内核持有历史 | 上行 |
| 文档事件 | `DocEvent`（数据变更/崩溃/重载） | 内核广播 | 下行 |

---

## 6. UI 框架：DrawList 与渲染管线

### 6.1 DrawList（纯 CPU 数据，可单元测试）

```zig
// ui/draw_list.zig
pub const TextureId = struct { index: u32, generation: u32 }; // 无 ABA 复用

pub const Vertex = struct {
    pos: [2]f32, uv: [2]f32,
    color: [4]u8,          // 预乘 alpha
    rect: [4]f32,          // 圆角 SDF 参数：x,y,w,h（+radius 编码在 w 高位）
    // 展开式顶点格式与 GPU 顶点缓冲一一对应（32 字节）
};

pub const TexBinding = enum(u8) { atlas, texture, offscreen, _white };

pub const DrawCmd = union(enum) {
    quad_group: struct { binding: TexBinding, tex: TextureId, first: u32, count: u32 },
    clip_push: RectF,
    clip_pop,
};

pub const DrawList = struct {
    cmds: std.ArrayList(DrawCmd) = .empty,
    verts: std.ArrayList(Vertex) = .empty,   // 帧内临时；每帧 arena 重建

    pub fn addRect(dl: *DrawList, r: RectF, color: Rgba, radius: f32) void { ... }
    pub fn addTexturedQuad(dl: *DrawList, tex: TextureId, dst: RectF,
                           uv: RectF, tint: Rgba) void { ... }
    pub fn addTextRun(dl: *DrawList, quads: []const GlyphQuad, ...) void { ... }
    pub fn addLine(dl: *DrawList, a: Point, b: Point, color: Rgba, width: f32) void { ... }
    pub fn pushClip(dl: *DrawList, r: RectF) void { ... }
    pub fn popClip(dl: *DrawList) void { ... }
};
```

DrawList 是**即时模式、帧内临时**的：View 每帧重建，Renderer 消费后整帧 arena 重置。它不跨帧、不持有 GPU 句柄、不含指针逃逸（golden test 可直接字节比对）。UI 控件（面板/标签页/工具栏）是生成 DrawList 的普通函数，与 View 走同一入口——控件集刻意精简，复杂交互一律由 View 自绘叠加层。

### 6.2 单管线批量渲染

- **一个 2D 管线**承担全部 UI：顶点着色器（正交投影 uniform）、片元着色器（纹理采样 + 顶点色 tint + 圆角 SDF 边缘 AA）。实心矩形 = 1×1 白纹理；文字 = R8 图集纹理；图片/视频帧/3D 离屏 = 各自纹理。**同一套着色器，区别只在纹理绑定。**
- **批策略（v1 定稿）：按纹理分组绑定。** Renderer 对 DrawList 命令按 (binding, tex) 排序合并 → 每组一次 `SDL_BindGPUFragmentSamplers` + 一次 `SDL_DrawGPUIndexedPrimitives`。典型帧的 draw 数 = 字体图集组 + 图片/帧纹理数 + 离屏组，个位数。**升级路径**（阶段 5 压测后按数据决定）：32–64 槽 sampler 数组 + 顶点携带 tex_slot，可压到 1–2 draw；v1 不做（Metal 纹理数组上限与调试成本不成比例）。
- 圆角/边框在片元里对 `rect` 参数做 SDF（`fwidth` 抗锯齿），不引第二管线；裁剪用 scissor 栈（DrawList clip 命令映射到 `SDL_SetGPUScissor`）。
- 顶点/索引：每帧 CPU 侧构造 → 帧首一次性上传（transfer buffer ring，容量 1MB/帧起步）。

### 6.3 SDL3.4 GPU 帧流程（每帧一个 command buffer）

```
cmd = SDL_AcquireGPUCommandBuffer(device)
SDL_WaitAndAcquireGPUSwapchainTexture(cmd, window, &swap_tex, &w, &h)   // 阻塞 vsync

① copy pass（帧首集中上传，SDL3 文档建议）
   SDL_BeginGPUCopyPass(cmd)
     - UI 顶点/索引：MapGPUTransferBuffer → memcpy → Unmap → SDL_UploadToGPUBuffer
     - 新纹理（图片/视频帧/字形页/3D 纹理）：SDL_UploadToGPUTexture
   SDL_EndGPUCopyPass(cmd)

② 离屏 3D pass（有 3D 视口时；2D 与 3D 共用 device 与 command buffer）
   SDL_BeginGPURenderPass(cmd, 离屏颜色+深度, load=clear)
     bind 网格管线 → 每 mesh：BindGPUVertexBuffers/IndexBuffer + PushGPUVertexUniformData(MVP)
   SDL_EndGPURenderPass(cmd)

③ 主 2D pass（目标 = swapchain 纹理，load=clear）
   SDL_BeginGPURenderPass(cmd, swap_tex)
     BindGPUGraphicsPipeline(ui_pipeline)
     PushGPUVertexUniformData(正交投影)
     for 每个 (binding,tex) 组：
         BindGPUVertexBuffers(顶点环偏移) + BindGPUIndexBuffer
         BindGPUFragmentSamplers(0, {texture, sampler})
         SetGPUScissor（clip 栈顶层）
         DrawGPUIndexedPrimitives
   SDL_EndGPURenderPass(cmd)

SDL_SubmitGPUCommandBuffer(cmd)
提交后：释放本帧已用 transfer buffer（SDL_ReleaseGPUTransferBuffer，环形复用）
```

设备生命周期：`SDL_CreateGPUDevice(后端枚举, debug, prefer_low_power)` → `SDL_ClaimWindowForGPUDevice`。着色器：HLSL 源码 → 构建期 `shadercross` 生成 `.spv/.dxil/.metallib` 三后端产物 → 运行时按后端加载（`SDL_CreateGPUShader`）。

### 6.4 TexturePool

- `TextureId{index, generation}`：删除后 generation+1，旧 ID 立即失效（无 ABA）。
- 上传：transfer buffer → copy pass（§6.3 ①）；采样器统一（linear/clamp 与 nearest 两枚预建）。
- 生命周期：View 每帧经 `retain()` 声明引用 → 引用计数；**延迟删除队列**：计数归零后延迟 2 帧再 `SDL_ReleaseGPUTexture`（在飞行中的 command buffer 完成后再放）。
- 显式分类：`atlas` 页 / 文档纹理（图片、帧）/ 离屏目标 / 白纹理。文档关闭时其纹理全部走引用计数自然回收。

### 6.5 FontAtlas 与字体策略（修订 R9 的落地）

- **定位**：`ui/font_atlas.zig` 链接 FreeType，属于 UI 基础设施——与 SDL 同级，不解析任何"文档"；**这是唯一写入文档的例外条款**："UI 框架不认识文件格式，但认识字体文件，因为字形光栅化是渲染基础设施而非文档能力"。若未来想保持绝对纯净，可把光栅化下沉为常驻内置插件（glyph 服务），v1 不做。
- FreeType 配置：自定义 `FT_Memory` 挂到 Zig 分配器；关闭 SVG/WOFF2/bzip2 模块缩减体积；许可证用 FTL 条款。
- 图集：`R8_UNORM` 覆盖率采样（规格指定），多页动态扩容（新字形光栅化按需、LRU 逐出）；字形 UV 缓存（codepoint → 页+UV+advance）。
- 排版：无 HarfBuzz（规格权衡）：UTF-8 码点 → 字形 → advance 的简单映射，支持 CJK（无需连字）；双向文本/连字不在范围。
- **字体文件预览**是另一回事：`preview_font` 能力由 `font_metadata` 插件提供（name/weight/charmap 表解析 → InspectorView；字形渲染预览 = 插件用 FreeType 光栅化后走图像通道）。

### 6.6 输入路由

- platform/events.zig 把 SDL 事件转为 `InputEvent` union（§6.7）；**原始 SDL 事件不越过 platform 层**。
- `InputRouter`：控件树矩形命中测试（面板/标签页/工具栏注册的可交互区）→ 焦点栈 → 未消费事件转发当前文档 View → View 再未消费 → 全局快捷键表。
- 文本输入：`SDL_StartTextInput` + `SDL_EVENT_TEXT_INPUT`（IME 合成走平台事件，Windows/macOS 正确接中文输入）；`text` 事件带码点，`ime_commit` 带整串。
- 拖放：`SDL_EVENT_DROP_FILE` → 内核 OpenFile 流程。

### 6.7 平台适配层（SDL3 薄封装清单）

| 模块 | 暴露 | 不暴露 |
|---|---|---|
| window.zig | 创建/销毁、像素尺寸、DPI scale、swapchain 目标 | SDL_Window* 不外泄到 core/views |
| gpu.zig | `GpuDevice` 薄类型：cmd 获取/提交、copy/render pass 原语、管线/纹理/缓冲创建 | 不暴露给 View 与插件 |
| events.zig | `InputEvent` union | 原始 SDL_Event |
| audio.zig | 设备打开、`SDL_AudioStream` 注入/拉取、时钟查询 | 无 |
| plugin_loader.zig | `LoadedLib`（§4.6 平台分叉） | 无 |

```zig
pub const InputEvent = union(enum) {
    mouse_move: struct { x: f32, y: f32, dx: f32, dy: f32 },
    mouse_button: struct { button: u8, pressed: bool, clicks: u8 },
    mouse_wheel: struct { x: f32, y: f32 },
    key: struct { scancode: u32, mods: u32, pressed: bool, repeat: bool },
    text_input: struct { codepoint: u21 },
    ime_commit: struct { ptr: [*]const u8, len: usize },
    file_drop: struct { path: [*:0]const u8 },
    focus: bool,
    resized: struct { w: u32, h: u32, scale: f32 },
    quit,
};
```

---

## 7. 格式处理器与库选型

### 7.1 选型总表（含许可、接入、隔离档位、自实现）

| 类别 | 格式 | 建议库 | 接入方式（0.17：build.zig translate_c 翻译 + 链接） | 许可 | 档位 | 自实现 |
|---|---|---|---|---|---|---|
| 文本 | 全部 | 无外部库 | `packages/textdoc`（piece table/编码/行尾） | — | T0 | 编辑器内核、编码检测、撤销 |
| 图片 | jpg/png/bmp/gif | `stb_image.h` + `stb_image_write.h` | 单头 C，插件内翻译链接；GIF 多帧用 stb 的 GIF 动画 API | public domain / MIT | T0 | 图片编辑管线 |
| 图片 | webp | `libwebp` | C ABI，静态链接进插件 | BSD-3 | T0 | — |
| 图片 | svg | `nanosvg` + `nanosvgrast`（v1）；`resvg` C API 可选升级 | C 源直接编译 | zlib / MPL-2.0 | T0 | XML 文本编辑能力（走 textdoc） |
| 视频 | mp4/mkv/webm/mov/avi/h264/h265 | FFmpeg（libavformat/avcodec/swscale） | **动态链接 LGPL 构建**（禁止 GPL 构建与静态链接非 GPL 主程序）；仅视频插件链接 | LGPL-2.1+（动态链接义务：分发须带 .so/.dll 与许可声明） | **T1 默认** | 解复用/解码线程/seek/帧槽推送 |
| 音频 | wav/flac/mp3 | `dr_wav` `dr_flac` `dr_mp3` | 单头 C | public domain | T0 | 波形降采样、播放循环 |
| 音频 | ogg/opus/aiff 及边角 | 复用视频插件（FFmpeg）或后续 `dr_libs` 扩展 | — | — | T1 | — |
| 2D | dds/ktx | 容器手写 + `bcdec`（BC1-7 解压） | 单头 C | public domain | T0 | DDS/KTX 容器解析（格式简单，Zig 手写） |
| 2D | ktx2/basis | 容器手写 + `std.compress.zstd` 解压（std 内置）+ `basisu_transcoder` | 单头 C++（仅转码器部分为 C 接口可用；否则隔离在 T1） | Apache-2.0 | T0/T1 视接入 | KTX2 头部/DFD 解析 |
| 2D | ase/aseprite | `cute_aseprite.h` | 单头 C | MIT/zlib | T0 | 帧/图层/cel 合成、图层视图 |
| 2D | spine | 手写解析（格式文档公开） | 纯 Zig | — | T0 | 骨架 JSON/二进制解析、附件图集 |
| 字体元数据 | ttf/otf | 表解析手写（head/name/OS2/cmap/hmtx）；或链接 FreeType | — / FTL | FTL | T0 | 元数据 → InspectorView |
| 字体光栅化 | （基础设施） | FreeType（FTL 条款、裁剪模块、自定义 allocator） | 内核 ui/font_atlas 链接（**例外条款 §6.5**）+ 字体插件也链接 | FTL | T0 | 图集管理 |
| 3D | gltf/glb | `cgltf` | 单头 C | MIT | T0 | 场景构建、材质映射、动画采样（CPU） |
| 3D | obj/mtl/ply/stl | 手写（格式简单） | 纯 Zig | — | T0 | 网格解析 |
| 3D | fbx | **`ufbx`**（首选，成熟单文件 C 库） | 单头 C | MIT | T0 | — |
| 3D | dae/abc | `Assimp` C API（仅兜底） | C API 动态链接；重依赖 | BSD-3 | **T1 默认** | — |
| 二进制 | elf/pe/mach-o | 手写 + std 已有 `elf.zig/coff.zig/macho.zig` 辅助 | 纯 Zig | — | T0 | 符号/节/导入导出 → InspectorView |
| 反汇编 | 多架构 | `capstone` | C ABI 静态链接 | BSD-3 | T0 | 反汇编行流 |
| 结构化 | json | `std.json`（插件内） | std | — | T0 | 树 → InspectorView |
| 结构化 | xml/yml | 文本预览为主；树视图可选 `libyaml`（yml） | MIT | MIT | T0 | v1 只保证文本编辑 |

**选择纪律：** 解码库**只链接进插件**；内核链接清单固定为 SDL3 + FreeType（+ Windows 的 kernel32）三个。任何新库进入内核必须过架构评审。

### 7.2 各格式的 probe 策略（插件作者指南）

| 格式 | 探测依据 |
|---|---|
| 图片/音频/视频 | 魔数（head）；MP4 需 read_at 找 moov；MP3 查 head 帧同步 + tail ID3 |
| zip 系（ktx2 可选） | head PK + read_at 读 EOCD（tail 不够时） |
| 文本 | 无魔数 → 编码检测（BOM/UTF-8 校验）+ 二进制率 < 5% → 低置信度（300），扩展名 tie-break |
| ELF/PE/Mach-O | `\x7fELF` / `MZ`+PE\0\0 / 魔数族 |
| glTF/glb | `glTF` JSON 头 / glb 魔数 |
| 兜底 | 内核 hex view（不调插件） |

---

## 8. 目录结构与构建系统

### 8.1 目录树

```
insight/
├── build.zig                      # 根：insight + insight-host + 测试
├── build.zig.zon                  # .name = .insight, minimum_zig_version = "0.17.1"
├── abi/                           # 独立版本化 Zig 包（插件唯一依赖）
│   ├── build.zig
│   ├── build.zig.zon              # .name = .insight_abi + .fingerprint
│   ├── insight_abi.zig            # 权威 ABI（§4）
│   └── insight_plugin.h           # C 镜像（一致性静态断言测试守护）
├── src/
│   ├── main.zig                   # pub fn main(init: std.process.Init) !void
│   ├── core/                      # 内核层（§2.1）
│   │   ├── app.zig document.zig registry.zig plugin_mgr.zig
│   │   ├── plugin_runtime.zig host_client.zig writeback.zig
│   │   ├── undo.zig config.zig log.zig crash.zig
│   ├── platform/                  # 平台层
│   │   ├── window.zig gpu.zig events.zig audio.zig plugin_loader.zig
│   ├── ui/                        # UI 框架层
│   │   ├── draw_list.zig renderer.zig texture_pool.zig
│   │   ├── input_router.zig font_atlas.zig font_book.zig
│   │   ├── scene_pipeline.zig widgets/
│   ├── views/                     # 四原型
│   │   ├── text_view.zig canvas_view.zig inspector_view.zig media_view.zig
│   └── shaders/                   # ui.hlsl + shadercross 产物（.spv/.dxil/.metallib）
├── host/                          # insight-host（Tier 1 宿主；阶段 3 实现）
│   ├── build.zig
│   └── src/main.zig
├── plugins/                       # 每个插件独立 build.zig，独立分发单元
│   ├── text_basic/ image_basic/ image_web/ svg_dual/
│   ├── audio_drlibs/ video_ffmpeg/ font_metadata/
│   ├── asset_2d/ asset_3d/ binary_inspect/
├── packages/textdoc/              # 共享文本模型包（仅供插件链接）
├── third_party/                   # 解码库源码（仅插件链接；不进内核链接清单）
├── tools/                         # 构建期小工具：shader 打包、manifest 校验、ABI 头生成
└── tests/                         # ABI 一致性、崩溃注入、probe 语料、golden 渲染
```

### 8.2 根 build.zig（0.17 语法骨架）

```zig
const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .safe });

    // 内核模块
    const core_mod = b.createModule("insight", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "insight_abi", .module = b.createModule("insight_abi", .{
                .root_source_file = b.path("abi/insight_abi.zig"), .target = target, .optimize = optimize }) },
        },
    });
    const exe = b.addExecutable(.{ .name = "insight", .root_module = core_mod });

    // C 头翻译：@cImport 已在 0.17 移除，统一走官方 translate_c 包
    //   $ zig fetch --save git+https://codeberg.org/ziglang/translate-c#zig-0.17.x
    const translator: @import("translate_c").Translator = .init(
        b.dependency("translate_c", .{}),
        .{ .c_source_file = b.path("third_party/SDL3/include/SDL3/SDL.h"),
           .target = target, .optimize = optimize },
    );
    exe.root_module.addImport("sdl3", translator.mod);

    // SDL3 静态库（官方发布物）与系统库
    exe.linkLibrary(sdl3_dep.artifact("SDL3"));     // 或 linkSystemLibrary
    exe.linkSystemLibrary("freetype", .{});          // 内核例外清单：仅 SDL3 + FreeType

    // 着色器交叉编译（shadercross：HLSL → 三后端）
    const bake_shaders = b.addSystemCommand(&.{
        "sdl-shadercross", "src/shaders/ui.hlsl", "-o", "ui.spv", "--msl-out", "ui.metallib", "--dxil-out", "ui.dxil",
    });

    // Tier 1 宿主（阶段 3 启用）
    const host = b.addExecutable(.{
        .name = "insight-host",
        .root_module = b.createModule("host", .{
            .root_source_file = b.path("host/src/main.zig"), .target = target, .optimize = optimize }),
    });

    b.installArtifact(exe);
    b.installArtifact(host);
    b.installDirectory(.{ .source_dir = b.path("data"), .install_dir = .lib, .install_subdir = "insight/data" });

    // 测试与工具（0.17：自定义 step 用"小工具可执行 + addRunArtifact"）
    const tests = b.addTest(.{ .root_module = core_mod });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "运行单元测试").dependOn(&run_tests.step);
}
```

（注：`addSharedLibrary` 字段与 `b.installDirectory` 细节以 0.17.1 的 `lib/std/Build.zig` 为准，本骨架已按 0.17 的 createModule/addExecutable/translate_c/小写 optimize 模式校准。）

### 8.3 插件 build.zig（独立构建、独立分发）

```zig
const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .safe });

    const abi_dep = b.dependency("insight_abi", .{});   // 版本锁定在 build.zig.zon
    const mod = b.createModule("image_basic", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "insight_abi", .module = abi_dep.module("insight_abi") } },
    });

    const lib = b.addSharedLibrary(.{
        .name = "insight_image_basic",
        .root_module = mod,
        .version = .{ 0, 1, 0 },
    });
    // stb 等单头 C：translate_c 或直接以 C 源编译进 lib
    lib.addCSourceFile(.{ .file = b.path("third_party/stb_impl.c"), .flags = &.{} });

    b.installArtifact(lib);
}
```

**关键纪律：**
1. 根构建**不 `linkLibrary` 任何插件**；插件产物由各自 `zig build` 产出（CI 聚合矩阵构建），运行时发现进入系统。
2. 插件构建**强制与内核同 target/abi 配置**（尤其 libc 策略，见 §8.4）；CI 里用同一份目标三元组矩阵构建两侧并做 ABI 一致性测试。
3. `abi` 是唯一共享代码：**版本化 + fingerprint 锁定**（0.17 的 build.zig.zon 要求 `.name = .pkg` + `.fingerprint`）；破坏性变更 bump 主版本，插件锁旧版本仍可运行（内核按 abi_major 兼容表加载）。
4. 插件分发单元 = `insight_<id>.{dll,so,dylib}` + `plugin.json`（{ id, abi_major, api_size, capabilities, isolation, min_kernel, sha256 }）。清单哈希不符 → 拒绝加载并提示。

### 8.4 libc 策略与"无 libc 目标"的现实边界（v1.0 未处理）

| 平台 | 内核 libc 策略 | 插件规则 |
|---|---|---|
| Linux | **可行**：内核 `-fno-libc` 或静态 musl（`std.DynLib` 自动走纯 Zig ELF 加载器，连 dlopen 都不用） | 进程内插件**必须静态链接同一 libc（或不链 libc）**——dlopen 的库绝不允许动态依赖另一套 libc（双 libc 冲突是 dlopen 著名地雷） |
| Windows | 无 libc 不可行（SDL3/系统 API 需要 CRT）；用 Zig 自带 ucrt 静态链接 | 插件静态链接同一 ucrt；插件加载器用 LoadLibraryW（0.17 `std.DynLib` 无 Windows 实现） |
| macOS | **必须链接 libSystem**（macOS 没有静态 libc） | 插件动态依赖 libSystem（唯一合法路径）；"无 libc"目标在 macOS 放弃 |

结论：**"无 libc 静态可执行"作为 Linux 的优先目标保留**（SDK 已支持：`ElfDynLib` + musl 静态）；Windows/macOS 退化为"静态链接 CRT/libSystem、无其他运行时依赖"。这个边界要在 README 里写清楚，否则会被误读为三平台无 libc。

### 8.5 产物与分发布局

```
dist/
├── insight(.exe)                 # 内核（Linux 下尽量静态）
├── insight-host(.exe)            # Tier 1 宿主
├── plugins/
│   ├── insight_image_basic.dll + plugin.json
│   ├── ...
├── data/
│   ├── shaders/                  # 三后端着色器产物
│   └── fonts/                    # 内置回退字体（含许可文件）
├── LICENSE.txt / NOTICE.txt      # 含 LGPL(FFmpeg)/FTL(FreeType) 义务声明
```

插件发现顺序：可执行旁 `plugins/` → 用户目录 `~/.insight/plugins/`（后者覆盖前者，允许用户降级/禁用）。配置文件 `~/.insight/config.zon`（0.17 用 `std.zon.parse`）。

---

## 9. 分阶段推进路线（每阶段验证一个架构切面）

> 单人估算仅供排序参考；每阶段以验收标准为准，不按时间验收。

**阶段 0 —— 最小闭环（验证：能力路由 + ABI + DrawList + 写回）**
范围：txt 预览/编辑、png/jpg 预览；单窗口无标签页。
- 验收：① 一个 txt 插件（textdoc 包）+ 一个 image 插件（stb）通过 ABI 全流程工作；② 打开 txt 显示文本、可编辑、Ctrl+S 原子写回且不丢 CRLF/编码；③ png 显示为纹理；④ probe 对改名文件（.png→.dat）仍正确路由；⑤ ABI 一致性测试（sizeof/offsetof + 两阶段缓冲纪律）通过。
- **不做什么：** 撤销以外的任何高级交互、3D、音视频、多文档、Tier 1。

**阶段 1 —— 文本/图片完整化 + 崩溃隔离（验证：撤销/大文件/监督器）**
范围：文本完整编辑（选区/撤销/重做/行号/大文件分页）、图片编辑（裁剪/缩放/调色/另存为）、自动保存计时器、崩溃熔断、hex 兜底。
- 验收：① 100MB 日志打开 < 500ms、滚动帧率稳定（行窗口分页生效）；② 撤销/重做 1000 步内存有界；③ 注入崩溃（测试插件故意段错误）→ 内核存活、文档进入 crashed 态、脏文档自动保存后恢复；④ 同插件 3 次崩溃自动熔断。

**阶段 2 —— 音频播放器（验证：音频时钟 + PCM ring）**
范围：wav/flac/mp3（dr_libs）、MediaView 播放/seek/波形。
- 验收：① 播放无欠载（ring 统计无 underrun）；② seek 后波形与播放位置一致；③ UI 线程帧时间不受解码影响（profile 证明）。

**阶段 3 —— 视频 + Tier 1 进程隔离（验证：帧槽交接 + IPC shim）**
范围：FFmpeg 视频插件（声明 `isolation: "process"`）、insight-host、帧槽零拷贝、A/V 同步。
- 验收：① 1080p60 播放丢帧率 < 2%、UI 帧率不受影响；② 杀死 insight-host 进程 → 内核存活、视频文档进 crashed 态、重启后恢复播放位置；③ 同一 ABI 在 Tier 0/1 两个档位跑同一套一致性测试。

**阶段 4 —— Inspector 矩阵（验证：结构化行通道 + 多能力切换）**
范围：字体元数据、ELF/PE/Mach-O（符号/节/导入导出）、Capstone 反汇编、DDS/KTX/aseprite 预览、SVG 双能力（preview_image ↔ edit_text 切换）、JSON 树。
- 验收：① 100 万符号的 .so 打开不卡（分页行流）；② SVG 在"渲染视图 ↔ 文本编辑"间切换不重载文件、编辑保存后渲染视图刷新；③ 改名/改扩展名文件全部正确路由。

**阶段 5 —— 3D 只读预览（验证：离屏合成 + 场景数据协议）**
范围：glTF/glb（cgltf）、OBJ/MTL/PLY/STL、FBX（ufbx）、DAE/ABC（Assimp@T1）；轨道相机；蒙皮动画 CPU 采样。
- 验收：① 3D 视口与 UI 在同一 command buffer 正确合成（裁剪/覆盖/缩放无瑕疵）；② 1M 三角形场景帧率 ≥ 30fps（静态路径一次上传）；③ 动画场景在插件进程崩溃后只影响自身。

**阶段 6 —— 生态化与压力验证（验证：第三方开发体验 + 分发）**
范围：插件 SDK（abi 包 + 文档 + 示例插件模板 `zig init` 化）、插件市场目录（manifest 仓库）、probe 回归语料库（所有格式 × 改名 × 截断 × 伪造魔数）、多机驱动矩阵测试（D3D12/Metal/Vulkan × 集成/独显）。
- 验收：① 第三方只看 `abi/insight_abi.zig` + 示例，不问内核任何源码即可产出可用插件；② 故意版本不匹配插件被优雅拒绝（含清晰文案）；③ fuzz 探测 24h 无崩溃（T0 插件崩溃不算失败，算熔断成功）。

---

## 10. 测试与质量策略

| 层 | 手段 |
|---|---|
| ABI 层 | `tests/abi_conformance/`：自测插件遍历全部函数指针（含零容量查询、cap 不足截断、NULL 输出）；Zig 头与 C 头 sizeof/offsetof 静态断言；**Tier 0/1 双档位跑同一套** |
| 内核层 | 单元测试（SafeAllocator 泄漏检测）；DocCache generation 失效；UndoStack 逆op 性质（apply(undo(op)) == 恒等） |
| 崩溃隔离 | `tests/crash_plugin/`：可编程注入段错误/死循环/栈溢出 → 断言熔断状态机 |
| 路由 | probe 语料库：全部格式 × {正常, 改名, 截断头, 伪造魔数, 空文件, 巨文件头}；置信度排序 golden 文件 |
| 渲染 | DrawList 顶点流 golden 测试（无 GPU）；离屏渲染截图对比（3 后端 CI）；帧时间预算（UI 帧 < 2ms CPU @60Hz） |
| 写回 | 原子性测试：rename 失败注入、磁盘满、编码往返（UTF-16/CRLF 保真） |
| 媒体 | ring 无锁性质（TSan 风格的竞争测试）、丢帧策略、A/V 漂移统计 |
| 性能 | 基准套件：1M 行文本打开/滚动、100MP 图预览、1080p60、1M 三角场景 |

---

## 11. 关键权衡与拒绝的替代方案

1. **双档位执行，而非"全子进程"或"全进程内"。** 全子进程（v1.0）违背规格且让阶段 0 背上 IPC；全进程内让 FFmpeg/Assimp 的 CVE 面直接威胁内核。双档位让 90% 插件零成本、10% 高风险插件有硬隔离，且 ABI 只有一份。
2. **调用方分配，拒绝"插件分配、内核释放"。** 跨运行时堆释放是结构性 UB；调用方分配 + 两阶段查询 + 帧槽池，同时消灭了拷贝与所有权争议。
3. **cbSize + abi_major，拒绝单一"末尾追加字段"幻术。** 追加字段安全的前提是 cbSize 纪律，把它显式化而不是当作默许。
4. **行窗口分页，拒绝整文件文本切片。** 大文件是"查看工具"的主场景之一；整文件切片在 100MB 日志上直接 OOM。
5. **帧槽池推送，拒绝每帧 IPC 拷贝。** 视频是带宽最高通道；零拷贝槽池 + UI 只取最新，是播放器领域验证过的模式。
6. **每纹理绑定组，拒绝 v1 就上 sampler 数组。** 单管线已满足"单管线批量渲染"；sampler 数组留作压测后的数据驱动升级（Metal 纹理数组上限、调试成本）。
7. **View 四原型 + 3D 为 CanvasView 纹理来源，拒绝"每种格式一个 View"与"统一场景图"。** 格式数量爆炸 vs View 数量爆炸的取舍；2D UI 是即时模式、3D 场景是保留模式，在 command buffer 层合并而不是场景图层合并。
8. **FreeType 作为 UI 基础设施例外（显式条款），拒绝"字体光栅化也插件化"。** 每个字形都过 ABI 会拖慢整个 UI；例外条款白纸黑字，保持诚实。
9. **无 HarfBuzz。** 查看+轻编辑不需要复杂排版；CJK 用 advance 映射即可；未来以 TextView 可选模块接入，不污染 UI 框架核心。
10. **内核只链 SDL3 + FreeType。** 解码库全在插件；分发、CVE、许可义务（LGPL 动态链接、FTL 声明）全部局域化。
11. **hex 兜底内置内核，拒绝"无插件就打不开"。** 十六进制视图不解析格式，不违反不变量，保证任何文件都有视图。
12. **快照式图片撤销，拒绝为图片设计逆操作代数。** 裁剪/调色的逆op在浮点域不可逆；快照 + 预算上限是预览工具的务实解。

---

## 12. 风险清单与缓解

| 风险 | 影响 | 缓解 |
|---|---|---|
| SDL_GPU 驱动差异（3.4 系列仍在修 GPU 边界 bug） | 渲染异常/崩溃 | 后端矩阵 CI（D3D12/Metal/Vulkan）、最小复现上报、降级路径（如遇严重驱动 bug 可切回 SDL_Renderer 仅限 2D，架构上 platform/gpu 已隔离此切换） |
| FFmpeg 许可合规 | 法律风险 | 仅 LGPL 构建 + 动态链接 + NOTICE 义务清单 + CI 检查链接方式 |
| 进程内插件崩溃不可捕获 | 内核死亡风险 | 自动保存 + 熔断 + 高 CVE 面库默认 T1（§3.1） |
| 双 libc 冲突（插件静态 musl vs 内核 glibc 等） | dlopen 地雷 | 构建纪律：CI 强制内核与插件同一 libc 策略（§8.4） |
| 大文件内存 | OOM | 行窗口分页、图像 max_dim 预览、Inspector 分页、波形降采样 |
| IME/复杂输入 | 中文等输入体验差 | SDL_StartTextInput + 平台 IME 事件路径（3.4.22 已修 Windows IME 偏移 bug）；阶段 1 内验证中文输入 |
| R8 图集在高 DPI 下模糊 | 文字质量 | 按 scale 光栅化整数倍（1x/2x 两档）+ 未来 MSDF 升级路径 |
| ktx2/basis 的 zstd/ETC1S 覆盖面 | 部分资产打不开 | 分层降级：BC7/UASTC 直读 → zstd 解压 → basisu_transcoder → 提示不支持 |
| FBX 覆盖不全（ufbx 支持范围外） | 个别 FBX 打不开 | ufbx 覆盖主流版本；兜底 Assimp@T1；错误信息给出文件版本号 |
| 0.17 自举期 std 不稳定（如 0.17.0→0.17.1 的 @intCast miscompile） | 隐式错误 | 锁定 0.17.1+；CI 里 `minimum_zig_version`；关键路径避免已知 bug 构造 |

---

## 13. 必须回答的问题索引（规格 Q → 章节）

| 规格问题 | 答案章节 |
|---|---|
| 文档模型如何用能力接口而非巨大 union？ | §4.3（可选子表 + cbSize）+ §3.2（路由） |
| 插件与 View 传什么数据、所有权如何划分？ | §5.4 表 + §3.3（内存规则） |
| 编辑如何序列化、内核决定写回、View 不写文件？ | §3.5 |
| 视频解码线程与 UI 线程如何安全交接帧？ | §3.6 + §2.2（线程模型） |
| 3D 离屏如何与 2D UI 合成？ | §3.7 + §6.3（帧流程） |
| 插件崩溃/版本不匹配如何隔离？ | §3.1（双档位）+ §4.1（版本纪律） |
| 构建系统如何组织多插件独立 build.zig？ | §8 |

---

## 14. 事实清单（2026-12 核实，供后续校验）

- **Zig 0.17.0** 发布于 2026-10-02，**0.17.1**（2026-11-02）修复了 `@intCast` 安全模式 miscompile 等回归，建议锁定 0.17.1；工具链 LLVM 22.1.8、musl 1.2.5。来源：[0.17.0 发布说明](https://ziglang.org/download/0.17.0/release-notes.html)、[0.17 API 迁移清单（已对 0.17.0 编译器验证）](https://gist.github.com/shreeve/57a74df35e17dacb30dcaa5d5164a27f)。
- `@cImport` 在 0.17 **已移除**；C 头经官方 [translate_c](https://codeberg.org/ziglang/translate-c) 外部包在 build.zig 翻译（`zig fetch --save git+https://codeberg.org/ziglang/translate-c#zig-0.17.x`）。
- `std.DynLib` 仍存在（0.17.1 源码 `lib/std/dynamic_library.zig`：`open(path) !DynLib` / `lookup(T, [:0]const u8) ?T` / `close()`）；Linux 无 libc 时走纯 Zig `ElfDynLib`；**Windows 无实现**（需 LoadLibraryW 薄封装，§4.6）。
- 0.17 关键 API 变化：Juicy Main `pub fn main(init: std.process.Init) !void`；`std.Io` 全接口 I/O；`std.process.spawn(io, .{...})` / `Child.Term` / `child.kill(io)`；`b.createModule` + `b.addExecutable(.{ .root_module })` + `pub fn build(b: *std.Build) !void`；optimize 小写 `.debug/.safe/.fast/.small`；`@backingInt/@fromBackingInt`；extern struct 禁 `@bitCast`（用 `@ptrCast`）；`SafeAllocator`/`smp_allocator`；build.zig.zon 需 `.fingerprint`。
- **SDL 3.4.22** 为当前稳定版（2026-12-01），发布说明显示 SDL_GPU 修复活跃（Windows swapchain、Vulkan framebuffer 等）。来源：[SDL 3.4.22 release](https://github.com/libsdl-org/SDL/releases/tag/release-3.4.22)。SDL_GPU 后端：Windows=D3D12、macOS=Metal、Linux=Vulkan；着色器经 SDL_shadercross 交叉编译。
- Zig 仓库已迁至 [Codeberg](https://codeberg.org/ziglang/zig)。
