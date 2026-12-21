# Insight 设计文档（总集）

> **合并说明**: 本文档由 `proposals/` 下的三份文档合并而成(原文件已删除, 内容保留于 git 历史):
>
> | 来源 | 在本文中的位置 |
> |---|---|
> | architecture.md —— 整体架构设计 v2.0(架构决策记录 + 实施蓝图) | **Part A** |
> | layering.md —— 分层设计: 细化与评审 | **Part B** |
> | design.md —— 渲染器定位 + MerakUI 声明式 UI JSON 格式 | **Part C** |
> | 本文新增 —— Merak 反射实现方案(comptime 反射 + 运行时查表; 代码: `src/infra/reflect.zig`、`src/infra/registry.zig`) | **Part D** |
> | 本文新增 —— Generic 平台抽象层设计(RHI / Event / Time / Window; 已实现, 代码 `src/generic/` + `src/platform.zig`) | **Part E** |
>
> **冲突裁决**(合并时发现的三处矛盾, 按此执行):
>
> 1. **RDG**: 原 design.md 写"Renderer 直接引用 RDG(渲染依赖图)"; Part B 评审结论是 v1 规模不需要通用 render graph, 用固定 FramePlan + 离屏目标池即可, 待后处理/多 Pass 链出现后再演进为图. → 采用后者, Part C 的 Renderer 表述已按此更新.
> 2. **控件范式**: Part A/B 描述"UI Widget 是即时模式控件", Part C 的 Merak 是保留模式(JSON 控件树). → 两者并存: Merak 负责窗口/布局/基础控件的声明式树, 每帧由控件树产出 DrawList 交给 Part A §6 的渲染管线; View 的复杂交互按架构约定用即时模式自绘叠加层. 这不是矛盾, 是"声明式树 + 即时渲染出口"的组合.
> 3. **文档权威性**: 以 Part A(architecture v2.0)为准 —— 它已吸收 Part B 的全部 P0/P1 修正(见 Part A §0 修订说明 R1–R12); Part B 保留为评审记录, 用于理解 Part A 各项决策的动机.
> 4. **目录重组(2026-12, 最终态)**: `src/infra/` = 基础库(反射 `reflect.zig`/`registry.zig` + JSON 解析器 `json.zig`); `src/generic/` = 平台抽象层(SDL3 封装在 `src/generic/sdl/`, 另有 `headless/` 测试后端, 见 Part E); `src/platform.zig` = 平台聚合点(backend+generic 双模块别名注入 + 生命周期封装); `src/application/` = 应用层(`app.zig` 组合根 + `window_manager.zig` 窗口管理器); `src/merak/` = UI 系统(`widget_tree.zig` 控件树); `src/renderer/` = 渲染层预留. Part A §8.1 与 Part B 评审 6 的目录树以本文当时描述为准, 实际布局按本条执行, 不再逐处修订.
>
> **阅读顺序建议**: Part A(架构全景) → Part B(分层评审) → Part C(MerakUI 格式细节). 跨部分引用: Part A 内部 § 编号保持不变; Part B 的章节号改写为"评审 N"以避免与 Part A 的 §N 冲突.

## 目录

- **Part A · 架构设计**(原 architecture.md): §0 修订说明 · §1 目标与不变量 · §2 分层架构 · §3 关键机制(插件双档位/能力路由/内存规则/错误模型/编辑写回/媒体帧/3D 离屏) · §4 C ABI · §5 文档模型与 View 四原型 · §6 UI 框架(DrawList/渲染管线) · §7 格式处理器与库选型 · §8 目录与构建 · §9 分阶段路线 · §10 测试策略 · §11 权衡与拒绝的替代方案 · §12 风险清单 · §13 问题索引 · §14 事实清单
- **Part B · 分层评审**(原 layering.md): 评审 1 草图解读 · 评审 2 逐层细化 · 评审 3 问题清单(P0/P1/P2) · 评审 4 修正后的结构 · 评审 5 接口草图 · 评审 6 目录结构 · 评审 7 最小修正版
- **Part C · Core 与 MerakUI**(原 design.md): Renderer · MerakUI(文档格式总览 / 命名与类型映射规则 / 窗口描述 / 公共属性 / Slot 布局 / 基础控件 / 布局容器 / 虚拟化容器 / 媒体视图 / 加载与校验规则 / 修订记录与已知缺口)
- **Part D · Merak 反射实现方案**(本文新增): 目标与约束 · 三层结构 · 名称契约 · 解析管线 · manual 字段边界 · 新控件两步扩展 · 运行时能力边界 · 与 Part C 校验规则的对应
- **Part E · Generic 平台抽象层**(本文新增, 已实现): 定位与目标 · comptime 后端分派 · 目录结构 · 各抽象边界(Time/Event/Window/RHI/Audio) · 模块图与依赖方向 · 验收标准与验证矩阵 · 明确不做 · 实施踩坑记录

---

# Part A · 架构设计（原 architecture.md v2.0 全文）

> 本部分为 architecture.md 全文原样收录, 内部 § 编号保持不变, 文中"见 §N"类引用继续有效.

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

---

# Part B · 分层评审（原 layering.md 全文）

> 本部分为 layering.md 全文收录, 章节号由 1..7 改写为"评审 1..评审 7"以避免与 Part A 的 §N 冲突; 其修正结论已被 Part A 吸收(见 Part A §0 的 R1–R12), 本部分保留为评审记录.


> 输入：用户草图（Viewer/Editor · PluginsManager · Application · UI Widget/SceneElement · UI Framework · UIRenderer/SceneRenderer · RDG · SDL3+SDL_GPU）、本文 Part A（原 architecture.md v2.0）、本文 Part C（原 design.md，启动后先呈现打开文件视图）。
>
> 结论先行：渲染栈的切分方向是对的（控件/框架/渲染器/设备分层、UI 与场景共用设备）。主要问题不是"盒子选错了"，而是**缺三块层（文档数据、View、平台/事件）+ Application 与 PluginsManager 的位置/依赖倒置 + 渲染合成者与 RDG 职责未定义 + SceneElement 与 UI 混层 + 插件边界过窄**。

---

## 评审 1 · 对草图的解读（本文采用的假设）

1. 方框**从上到下表示依赖**：上层调用下层，箭头方向向下。
2. **Viewer / Editor** 是同一程序的两种用户工作形态（查看、编辑），不是两个可执行文件。
3. **PluginsManager** 负责格式发现、能力注册与解析器选择（草图右侧注释："注册各种格式，以及对应的解析器"）。
4. **SceneElement** 是场景侧对象（3D 视口/网格/相机这一类），与 UI Widget 并列放在渲染栈顶部。
5. **RDG** 是渲染图/Pass 调度层，位于两个 Renderer 与 SDL_GPU 之间。
6. 底部 **SDL3 + SDL_GPU** 同时提供窗口/平台与图形设备。

---

## 评审 2 · 逐层细化（按原图，不改变层次）

### 评审 2.1 各盒子的职责与边界

| 盒子 | 拥有 / 产出 | 依赖 / 调用 | 禁止 |
|---|---|---|---|
| **Viewer** | 只读呈现：文档标签、当前 View、导航控件（缩放/滚动/播放/查找）、状态栏 | Application 的文档接口（DocApi） | 直接调插件、直接碰 GPU、写文件 |
| **Editor** | 在 Viewer 基础上启用编辑会话：文本输入、图片裁剪/缩放/调色、2D 资产操作；撤销/重做/保存/另存为 | 与 Viewer 相同的文档接口 + 编辑命令 | 同上；不得拥有另一份文档状态 |
| **PluginsManager** | 插件清单与**能力位图**（probe → capabilities）；动态库加载/卸载（`std.DynLib`，Windows 用 LoadLibraryW 薄封装）；ABI 版本/清单校验；插件生命周期、引用计数、崩溃熔断 | `abi` 包、Platform | 碰 UI/GPU；持有文档内容；直接决定 View |
| **Application** | 应用核心：主循环、窗口、事件分发、文档表、写回仲裁、撤销栈、配置、日志、插件生命周期编排 | PluginsManager、Views、UI、Renderers、Platform | 解析格式、画 UI |
| **UI Widget** | 即时模式控件（按钮/标签/滑块/面板/树/菜单/工具栏/进度条/状态栏）；每帧产出 DrawList 并返回交互结果 | UI Framework | 读文件、认识格式、持有 GPU 资源 |
| **SceneElement** | 3D 视口的保留对象：几何、材质、相机、动画状态（**建议改为 SceneViewport，见问题 6**） | SceneRenderer、Document 数据 | 让插件直接构造；持有文档/格式逻辑 |
| **UI Framework** | 输入路由与焦点栈、命中测试、布局、文本 shaping（FontBook）、DrawList、裁剪栈；少量持久 UI 状态（焦点、滚动、折叠） | Platform events | 认识文档/格式；直接调 `SDL_GPU*` |
| **UIRenderer** | 2D 单管线（R8 字形图集、预乘 alpha、圆角 SDF、按纹理分组批次）、纹理池、每帧上传；DrawList → draw calls | FrameGraph | 决定 pass 全局顺序、读文件、认识格式 |
| **SceneRenderer** | 3D 前向管线（材质/相机）、离屏颜色+深度目标；把结果作为 TextureId 交给 UI | FrameGraph、TexturePool | 读文件、构造 UI 控件 |
| **RDG** | 每帧 Pass 列表、瞬态目标（离屏颜色/深度等）的创建/复用/释放、Pass 排序；**单 command buffer** | Renderers、SDL_GPU | 交互、格式、文档 |
| **SDL3 + SDL_GPU** | 平台（窗口、事件、IME、剪贴板、拖放、音频设备、计时器、线程）+ 图形（device、swapchain、shader/pipeline、buffer/transfer） | — | 任何 UI/文档逻辑 |

### 评审 2.2 按原图推演：打开文件与一帧

```
启动 → Application 建窗口/GPU → 打开文件视图（原 design.md：先呈现此视图）
  → 用户选文件 → PluginsManager.probe（魔数/置信度）→ 选插件+能力 → 建文档
  → ？（图上没有文档/数据层：解码像素/文本行/帧放哪、谁失效、谁释放）
  → ？（图上没有 View 层：谁来消费数据、决定交互范式、产 DrawList）
  → UI Widget / SceneElement → UI Framework → DrawList
  → UIRenderer / SceneRenderer → RDG → SDL_GPU submit
  → ？（谁 poll 事件、谁驱动帧、谁把事件路由到控件/视图）
  → ？（编辑结果如何经写回仲裁落到文件）
```

**推演暴露的空白：**

1. 插件数据到 DrawList 的路径没有层（缺文档/数据层）；
2. 谁消费插件数据、谁接管交互状态（缺 View 层）；
3. 谁调度帧、谁保证 scene 离屏 Pass 在 UI Pass 之前（缺 FrameScheduler/合成者）；
4. 事件从 SDL3 到 Widget/View 的流向没有画（缺输入路由落点）；
5. 编辑→撤销→写回的链路没有画（缺写回仲裁位置）。

---

## 评审 3 · 这个设计的问题

### P0：结构性（不改会返工）

**1. 缺少文档/数据层（最大缺口）。**
草图里 PluginsManager 之下直接就是 Application，再往下是 UI Widget。解码出来的像素、文本行窗口、媒体帧、3D 几何**放在哪、谁失效、谁释放、谁拥有**没有落点。结果是：View/UI 要么直接调插件（绕过写回纪律与崩溃处理），要么把数据塞进控件（污染 UI 框架）；插件重载后缓存无法批量失效；文档状态出现两份。
**修正：** 增加 **DocumentSession**（`plugin_doc` 令牌 + capability + state + dirty + undo + cache + generation）。Application 持有；View 通过它读数据、发编辑意图；缓存失效 = generation 递增。

**2. Application 的位置与职责颠倒。**
图上 PluginsManager 在 Application 之上。若按"上依赖下"，则插件管理器依赖应用；且 Viewer/Editor 直接依赖 PluginsManager——可以绕过写回仲裁、撤销栈、隔离策略。同时图里没有"主循环由谁拥有"。
**修正：** Application 是**组合根**：拥有窗口/设备、事件循环、文档表、写回、撤销、配置；它向下调用 PluginsManager、Views、UI、Renderers。Viewer/Editor 只拿 Application 的文档接口，不直接拿 PluginsManager。

**3. 缺 View 层（交互范式）。**
Viewer/Editor 之下直接是 UI Widget：这意味着每个格式都要把文本光标、缩放平移、播放控制、树展开写进应用或控件里，格式一多 UI 就爆炸。而且"查看/编辑"两种顶层形态不足以表达媒体播放、结构检查、画布编辑。
**修正：** 加 **View 四原型**：TextView / CanvasView / InspectorView / MediaView。View 拥有交互状态、消费 DocumentSession 数据、产 DrawList、发 EditOp；插件永远不决定 UI。Viewer/Editor 只是 Workspace 的两种模式（见问题 7）。

**4. SDL3 被缩成了图形底座，缺 Platform/事件层。**
SDL3 还提供窗口、事件泵、IME、剪贴板、拖放、音频设备、计时器；谁 poll 事件、谁触发帧、谁把输入路由给控件和 View，图上都没有。音频播放需要 SDL_AudioStream + PCM ring，也没有落点。
**修正：** 拆出 **Platform**（window / events → InputEvent / audio / clock / threads）；事件向上流到 Application，帧由 Application 驱动；GPU 仍由 platform/gpu 持有。

**5. UIRenderer 与 SceneRenderer 缺合成者；RDG 的必要性与职责未论证。**
两个渲染器并列，下面直接 RDG 再下面 SDL_GPU：没有谁拥有 swapchain、谁排序 Pass、谁保证"场景离屏 Pass 先于 UI Pass（UI 采样离屏纹理）"。若两个渲染器各自拿 command buffer/submit，顺序无保证；若 UIRenderer 忽略 RDG 直接调 SDL_GPU，就出现两套提交路径。
**修正：** Application 内加 **FrameScheduler**：收集 FrameDesc（各 DrawList、上传请求、场景视口）→ 交给 **FrameGraph** → 统一排序、分配瞬态目标、单 command buffer 提交。渲染器只**声明 Pass**。
**关于 RDG：** SDL_GPU 本身就是显式 Pass 模型，本项目的规模（2D UI + 少量离屏 3D）**不需要通用 render graph**（依赖图/资源别名/自动同步的收益远小于成本）。v1 用"固定 FramePlan + 离屏目标池 + 资源生命周期"即可，出现后处理/多 Pass 链后再长成图。不要让它成为第一个过度工程，也不要做成空层。

**6. SceneElement 与 UI Widget 不同范式，且插件不得造 UI 对象。**
Widget 是即时模式、每帧重建的 UI；SceneElement 是保留模式的场景对象（网格/变换/相机），生命周期、所有权、输入处理都不同。若允许插件/文档直接实例化 SceneElement，就违反"插件不认识 UI/GPU"；若 SceneElement 持有 GPU 资源，又和 TexturePool/FrameGraph 的瞬态目标冲突。
**修正：** UI 层只保留 **SceneViewport（视口引用：矩形、相机、离屏纹理 TextureId）**；场景数据（几何/材质/纹理）留在 DocumentSession（来自插件）；离屏渲染归 SceneRenderer；输入归 CanvasView。图片/视频帧是纹理四边形，**不是 SceneElement**。

### P1：能力与边界

**7. Viewer 与 Editor 不应是两个顶层系统。**
若是两个顶层模块：文档、插件句柄、缓存重复；从查看切到编辑要重建状态。建议：一个 **Workspace**，两种模式（能力决定能否编辑），文档切换能力不重载；原 design.md 的"启动先呈现打开文件视图"是 Workspace 的无文档状态（Welcome/Open-file），用同一套 Widget 体系实现，不做特例分支。

**8. PluginsManager 被描述成"注册格式和解析器"，太窄。**
插件能力不止 parser：probe（魔数/置信度/read_at）、preview、edit、serialize、frame、scene、inspector 行流；还需要：动态库发现/加载（`std.DynLib`；Windows 无实现需 LoadLibraryW）、清单与 ABI 版本校验、引用计数与延迟卸载（文档开着不能卸载）、崩溃熔断、取消/进度、内存归属（跨 ABI 缓冲必须调用方分配）。
**路由未定义：** 置信度排序、多插件歧义的处理、"打开方式"菜单、扩展名只做 tie-break、无匹配时 hex/文本兜底。

**9. 无线程模型与帧交接。**
视频/音频解码必须有线程：谁拥有解码线程、帧如何交给 UI（帧槽池 acquire/commit）、UI 线程独占 GPU、上传集中在帧首、音频设备回调如何拉 PCM——图里全无。不设计就会解码卡 UI 或驱动级崩溃。

**10. 无 GPU 资源所有者。**
纹理池、管线/采样器缓存、离屏目标、transfer buffer、swapchain 归谁？多个渲染器并存时最容易各自持有资源导致释放竞争。建议：渲染层持有 TexturePool/PipelineCache，FrameGraph 持有瞬态目标，swapchain 归 platform/gpu。

**11. 编辑→写回→撤销链路缺位。**
Editor 在顶层，但没有通向"插件序列化 → 内核原子写回"的路径。必须明确：View 只发 `EditOp`；DocumentSession/Application 做写回仲裁与撤销；插件永远不自己写文件；保存 = serialize → 临时文件 → fsync → 原子 rename。

**12. 没有依赖方向（无箭头）。**
容易写出循环依赖：App↔PluginsManager 互指、View→Renderer 直连、UI 框架 import 格式库。规则必须写死：只向下依赖；插件只依赖 ABI；View 只产 DrawList；UI 不 import 格式；内核只链 SDL3 + FreeType。

### P2：工程细节（简记）

- 多文档/多标签/多窗口；resize 与 DPI；插件卸载与文档引用计数；错误显示与日志；Welcome 状态。
- 命名粒度建议：**Widgets**（控件）/ **UiCore**（路由、布局、文本、DrawList）/ **UiRenderer**（GPU 提交）/ **FrameGraph**（原 RDG）。"UI Framework"这个名字现在同时指框架和渲染，边界含糊。
- 两个 Renderer 共享 device 与 command buffer 是对的方向；但要在接口上体现"Renderers 声明 Pass、FrameGraph 提交"，而不是各拿各的 command buffer。

---

## 评审 4 · 修正后的结构（建议）

```
┌────────────────────────────────────────────────────────────────────┐
│ Workspace（Viewer / Editor 是同一工作区的两种模式）                    │
│   Welcome（打开文件视图，无文档时）                                    │
│   DocumentTab ⇄ 当前 View 原型 + 编辑会话（可切换，不重载文档）          │
└───────────────────────────────┬────────────────────────────────────┘
                                │
┌───────────────────────────────▼────────────────────────────────────┐
│ Application（组合根：窗口/文档/主循环/写回/撤销/配置/日志）               │
│   DocumentManager ── DocumentSession ── Undo ── Writeback           │
│   FrameScheduler（每帧收集 Widgets + View 的 DrawList 与场景请求）      │
└───────┬───────────────────────┬───────────────────────────┬────────┘
        │                       │                           │
┌───────▼────────────┐ ┌────────▼─────────────┐ ┌───────────▼─────────┐
│ PluginsManager      │ │ Views（四原型）        │ │ Platform            │
│ registry / loader   │ │ TextView/CanvasView/  │ │ SDL3: window/input/ │
│ probe / ABI 校验     │ │ InspectorView/MediaView│ │ audio/IME/clock     │
│ 托管 / 熔断          │ └────────┬─────────────┘ └─────────────────────┘
└───────┬─────────────┘          │ DrawList + 输入事件
        │ C ABI                  │
┌───────▼─────────────┐ ┌────────▼───────────────────────────────────┐
│ 格式插件（动态库）     │ │ UI 层                                       │
│ 解码/文档模型/编辑原语 │ │  Widgets（即时模式控件） + UiCore（输入路由、   │
│ 不碰 UI/GPU           │ │  焦点、布局、文本 shaping、DrawList）         │
└─────────────────────┘ │  SceneViewport（离屏视口引用，不是场景数据）     │
                        └────────┬───────────────────────────────────┘
                                 │ FrameDesc（DrawList + 上传请求 + 视口）
┌────────────────────────────────▼───────────────────────────────────┐
│ 渲染层：UIRenderer（2D 单管线 + 纹理池）│ SceneRenderer（3D→离屏）      │
└────────────────────────────────┬───────────────────────────────────┘
                                 │ Pass 声明（先 scene，后 UI）
┌────────────────────────────────▼───────────────────────────────────┐
│ FrameGraph（RDG 的最小形态）：瞬态目标池 + Pass 排序 + 单 command buffer │
└────────────────────────────────┬───────────────────────────────────┘
                                 │ SDL_GPU 调用（仅 UI 线程）
┌────────────────────────────────▼───────────────────────────────────┐
│ SDL3 + SDL_GPU：device / swapchain / pipelines / buffers             │
└────────────────────────────────────────────────────────────────────┘
```

**新增/调整的层：** DocumentSession、Views（四原型）、Platform、FrameScheduler、FrameGraph（RDG 最小形态）。

---

## 评审 5 · 关键接口草图（Zig 0.17 风格，示意非最终 ABI）

```zig
// ---- DocumentSession：Application 持有；View 只读 + 发编辑意图 ----
pub const DocSession = struct {
    plugin_doc: *abi.Doc,          // 插件不透明令牌
    capability: abi.Capability,
    state: enum { opening, ready, error, crashed },
    dirty: bool,
    generation: u64,               // 缓存失效键（+1 即全部失效）
    undo: UndoStack,
    cache: DocCache,
};

// ---- View：只产 DrawList，只发 EditOp ----
pub const ViewApi = struct {
    build: *const fn (self: *View, ctx: *FrameCtx) void,
    input: *const fn (self: *View, ctx: *FrameCtx, ev: InputEvent) bool,
    retain: *const fn (self: *View, out: *[16]TextureId) usize,
};

// ---- 一帧的产出；Renderers 只声明 Pass，FrameGraph 统一提交 ----
pub const FrameDesc = struct {
    draw_lists: []const DrawList,
    uploads: []const UploadReq,
    scene_views: []const SceneViewReq,
    swapchain: SwapchainTexture,
};

pub const PassDesc = struct {
    kind: enum { copy, scene, ui },
    reads: []const ResourceId,
    writes: []const ResourceId,
    run: *const fn (ctx: *PassCtx) void,
};
```

（最终类型与 ABI 细节以本文 Part A §4 为准。）

---

## 评审 6 · 目录结构建议

```
src/
  app/        Application（loop / documents / writeback / config / log / frame_scheduler）
  doc/        DocumentSession（cache / undo / fetch）
  plugins/    PluginsManager（registry / loader / runtime）
  views/      TextView / CanvasView / InspectorView / MediaView
  ui/
    widgets/  即时模式控件
    core/     输入路由、焦点、布局、文本、DrawList
  scene/      SceneViewport、相机、SceneRenderer
  render/     UIRenderer、FrameGraph、TexturePool
  platform/   窗口、事件、音频、GPU 设备
abi/          插件 ABI（独立版本化包）
plugins/      各格式插件（各自 build.zig）
```

**约定：** 任何模块的内部实现子目录统一命名为 `impl/`，不使用 `detail/`。
**现状：** 当前仓库没有 `detail` 目录（全仓检索含 git 已跟踪文件，零命中），因此没有可重命名的对象；后续骨架遵守此约定。

---

## 评审 7 · 最小修正版（只改五处）

1. **Application 提到最上**做组合根（拥有主循环/窗口/文档/写回；调用 PluginsManager，而不是被它调用）。
2. 在 Application 与 View 之间加 **DocumentSession**（缓存/撤销/写回/失效）。
3. 加 **View 四原型层**；Viewer/Editor 变成 Workspace 的两种模式；格式插件不决定 UI。
4. 拆出 **Platform 层**（窗口/事件/IME/音频；事件上行；帧由 Application 驱动）。
5. 定义 **FrameScheduler + 固定 FramePlan**（v1 不引入通用 RDG）；**SceneElement 降为 SceneViewport**。

---

# Part C · Core 与 MerakUI（原 design.md 全文）

> 本部分为 design.md 原文收录; Renderer 一节关于 RDG 的表述已按文首合并说明裁决更新.


## Renderer
渲染器部分分为: UIRenderer 和 SceneRenderer. 两者共用同一 device 与 command buffer, 底层基于某一种 RHI 的封装(目前是 SDL_GPU), 每帧按固定 FramePlan(copy → scene 离屏 → ui)顺序执行; v1 不引入通用渲染依赖图(RDG), 待后处理/多 Pass 链出现后再演进为图(裁决见文首合并说明). 
这基本上就是一个游戏引擎的渲染器.

## MerakUI
Merak 是一套完整的 UI 框架, 其支持从 json 文件中解析为 UI 控件树. 其使用以下规则:

每一个 json 文件就是**一个窗口**的完整描述, 顶层固定三个字段:

```json
{
    "version": 1,                     // 格式版本号, 见"加载与校验规则"
    "schema": {                       // 窗口自身的元数据描述
        // ...
    },
    "root": {                         // 控件树根节点, 是一个普通控件对象
        "type": "VerticalBox",
        // ...
    }
}
```

### 文档格式总览

- **注释**: 设计稿与开发期文件允许 `//` 行注释(JSONC 子集); **尾逗号不允许**. 运行时写回时输出严格 JSON, 注释会丢失.
- **单位约定**: 尺寸/间距/边距 = 逻辑像素 px(整数); 角度 = 弧度(浮点); 锚点/pivot/进度/权重 = 0~1 归一化; 颜色 = RGBA 0~255 整数, 直通 alpha(上传 GPU 时转预乘).
- **数值类型**: 示例中的 `0` 与 `0.0` 按字段语义解析为整数或浮点; 布局尺寸必须是整数, 权重/弧度/倍率允许浮点.
- **坐标系**: 所有坐标、锚点、pivot 均为"左上原点, x 向右, y 向下".

### 命名与类型映射规则(重要)

JSON 是**名称驱动**的: 解析器可能通过反射/代码生成, 用字符串直接生成类与枚举成员, 因此名字必须与代码里的类型名逐字符一致, **不允许任何别名映射表**(别名表本身就是腐化点). 规则分两层:

1. **键名一律 `snake_case` 小写**. 键会按名字映射到生成的字段(字段名在 Zig 中是 snake_case), 所以 `font-color`、`rollback-font`、`wordwrap` 这类写法一律禁止, 统一为 `font_color`、`rollback_font`、`word_wrap`.

2. **字符串值分三类, 只有前两类强制大驼峰(PascalCase)**:

   | 类别 | 说明 | 命名 | 示例 |
   |---|---|---|---|
   | 类型判别值与封闭枚举值 | `"type"`、`slot.type`、`background.type` 以及所有取值封闭的枚举字段 | **PascalCase, 与生成的类型名/枚举成员名逐字符一致** | `"type": "TextBlock"`、`"layout": "StretchAll"`、`"fit": "Contain"` |
   | 注册表键 | 运行时按名字查找的引用: 处理器 id、主题、字体、键位方案、模板、语言 | 自由字符串; **内置条目约定 PascalCase** | `"on_click": "OnSaveClicked"`、`"theme": "Dark"`、`"language": "Plaintext"` |
   | 自由数据字符串 | 路径、URL、显示文本、ID、正则、编码名 | 原样, 不做任何约束 | `"source": "textures/icon.png"`、`"text": "hello"`、`"encoding": "utf-8"` |

   PascalCase 的约束: 只允许字母与数字、以大写字母开头、不出现 `_`/`-`/空格/缩写折衷; `"TextBlock"` 不能写成 `"textblock"`、`"text_block"` 或 `"Text-Block"`.

3. **为什么判别值必须 PascalCase**: 解析 `"type": "TextBlock"` 时, 代码生成器会在 comptime 控件注册表里按名字精确查找类型:

   ```zig
   // "type" 值 → 类型名: 逐字符匹配, 任何大小写/分隔符差异都导致查找失败
   const T = widget_registry.get("TextBlock") orelse
       return error.UnknownWidgetType;

   // 枚举值 → 枚举成员: 同一规则
   const preset = std.meta.stringToEnum(CanvasPreset, "StretchAll").?;
   ```

   若字符串里混入 `_`/`-` 或大小写不一致, 就必须维护一张"字符串 → 类型"的映射表才能救回来, 这张表与类型定义分离、极易腐化 —— 所以规则是**让字符串本身就是类型名**.

4. **`type` 的解析上下文**: 嵌套对象如果自身是判别联合, 也携带自己的 `type`, 其合法取值由**父字段声明的域**决定, 而不是全局查表: `root.type` 在控件注册表里解析, `background.type` 在背景类型域里解析, `slot.type` 在槽类型域里解析. 每个域内部依然遵循 PascalCase 规则.

5. **集中枚举表**(所有取值封闭的字段; 除 `WidgetType` 外, 每个枚举生成一个共享枚举类型, 各控件在自己的字段上声明合法子集, 由校验规则把关):

   | 枚举名 | 取值(PascalCase) | 使用位置 |
   |---|---|---|
   | `WidgetType` | `TextBlock` `Image` `RingLoader` `LoadingIndicator` `Hyperlink` `Button` `RadioButton` `ComboBox` `Checkbox` `Slider` `ProgressBar` `TextInput` `CanvasPanel` `HorizontalBox` `VerticalBox` `LinearPanel` `Grid` `StackPanel` `SizeBox` `ScaleBox` `SafeZone` `Border` `ScrollBox` `ListView` `TileView` `TreeView` `Viewport` `VideoView` `AudioView` `TextView` `EditorView` | 所有控件的 `type` |
   | `SlotType` | `CanvasSlot` `FlexibleSlot` `LeafSlot` `GridSlot` `StackSlot` | 所有 `slot.type` |
   | `ChildrenLayout` | `None` `DontCare` `FlexHorizontalLeft` `FlexHorizontalRight` `FlexVerticalTop` `FlexVerticalBottom` `TilingHorizontalLeft` `TilingHorizontalRight` `TilingVerticalTop` `TilingVerticalBottom` | `schema.children_layout` |
   | `CanvasPreset` | `TopLeft` `TopCenter` `TopRight` `CenterLeft` `Center` `CenterRight` `BottomLeft` `BottomCenter` `BottomRight` `StretchTop` `StretchCenter` `StretchBottom` `StretchLeft` `StretchMiddle` `StretchRight` `StretchAll` | `CanvasSlot.layout` |
   | `AlignSelf` | `Auto` `Start` `Center` `End` `Stretch` | `FlexibleSlot.align_self` |
   | `HAlign` | `Start` `Center` `End` `Fill` `Justify` | `LeafSlot.horizontal_alignment`、`TextBlock`/`TextView.horizontal_alignment` |
   | `VAlign` | `Top` `Center` `Bottom` `Fill` | `LeafSlot.vertical_alignment`、`TextBlock`/`TextView.vertical_alignment` |
   | `Justify` | `Start` `Center` `End` `SpaceBetween` `SpaceAround` | `HorizontalBox`/`VerticalBox`/`LinearPanel.justify` |
   | `Align` | `Start` `Center` `End` `Stretch` | `HorizontalBox`/`VerticalBox`/`LinearPanel.align` |
   | `GridTrackMode` | `Auto` `Fixed` `Star` | `Grid` 行/列定义 |
   | `Overflow` | `Clip` `Ellipsis` `Scroll` | `TextBlock.overflow`(无 `Scroll`)、`TextView.overflow` |
   | `ImageFit` | `Contain` `Cover` `Stretch` `None` | `Image.fit`、`VideoView.fit` |
   | `ImageLoading` | `Eager` `Lazy` | `Image.loading` |
   | `IconPosition` | `Left` `Right` `Top` `Bottom` | `Button.icon_position` |
   | `ButtonType` | `Normal` `Primary` `Danger` | `Button.button_type` |
   | `InputType` | `Text` `Number` `Email` `Password` | `TextInput.input_type` |
   | `Orientation` | `Horizontal` `Vertical` | `Slider`/`ProgressBar`/`AudioView.orientation`、`ListView.orientation`、`LinearPanel.orientation` |
   | `ScaleStretch` | `None` `Uniform` `Fill` | `ScaleBox.stretch` |
   | `StretchDirection` | `Both` `Horizontal` `Vertical` | `ScaleBox.stretch_direction` |
   | `SelectionMode` | `None` `Single` `Multiple` | `ListView`/`TileView`/`TreeView.selection_mode` |
   | `ScrollMode` | `Vertical` `Horizontal` `Both` | `ScrollBox`/`TextView`/`EditorView.scroll_mode` |
   | `ScrollbarPosition` | `Right` `Left` | `ScrollBox`/`TextView`/`EditorView.scrollbar_position` |
   | `TextDirection` | `Ltr` `Rtl` | `TextView.direction` |
   | `CameraMode` | `Perspective` `Orthographic` | `Viewport.camera_mode` |
   | `ToneMapping` | `None` `Reinhard` `Aces` | `Viewport.post_process.tone_mapping` |
   | `BackgroundType` | `Color` `Skybox` `Scene` | `Viewport.background.type` |
   | `RenderTargetMode` | `Auto` `Named` | `Viewport.render_target_mode` |
   | `CameraControlMode` | `None` `Orbit` `Fly` `FirstPerson` `PanZoom` | `Viewport.camera_control.mode` |
   | `UpdateMode` | `Auto` `Always` `OnDemand` | `Viewport.update_mode` |
   | `ControlsPosition` | `Bottom` `Top` `Overlay` | `VideoView.controls_position` |
   | `LineEnding` | `Lf` `Crlf` `Cr` `Auto` | `EditorView.line_ending` |

   `HAlign`/`VAlign` 是所有对齐字段共享的枚举, 各控件只使用子集: `LeafSlot` 用 `Start`/`Center`/`End`/`Fill`(垂直方向为 `Top`/`Center`/`Bottom`/`Fill`), `TextBlock` 用 `Start`/`Center`/`End`(垂直 `Top`/`Center`/`Bottom`), `TextView` 的水平方向额外允许 `Justify`. 原设计里同一字段名在不同控件里取值不同(`start|center|end` vs `top|center|bottom`), 反射生成时会撞名 —— 统一为共享枚举 + 每字段合法子集后, 只生成两个枚举类型.

### 窗口描述(schema)

`schema` 是 ui 元数据字段, 记录该窗口自身的描述属性:

```json
{
    "schema": {
        // "name": "main_window",         // 窗口唯一标识(注册表键), 供代码查找, TODO 这里真的需要吗? 代码里就有 id
        "title": "Insight",            // 标题栏显示文本; 可被代码在运行时覆盖

        // 大小相关设置
        "size": [1920, 1080],          // 初始窗口大小, px
        "position": [0, 0],            // 初始窗口位置, px; 字段缺省时由引擎居中
        "min_size": [640, 480],        // 最小尺寸, px; [0,0] 表示不限制
        "max_size": [0, 0],            // 最大尺寸, px; [0,0] 表示不限制
        "zorder": 1,                   // 全局 Z 序, 数值越大越靠上, 允许负值
        "minimizable": true,           // 是否可以最小化, 即有没有最小化按钮
        "maximizable": true,           // 是否可以最大化, 即有没有最大化按钮
        "fullscreen": false,           // 是否全屏窗口, 是则 size/decorated 无效
        "resizable": true,             // 是否可变大小

        // 交互相关设置
        "moveable": false,             // 窗口是否可以拖动
        "modal": false,                // 是否模态窗口: 创建后强制获得焦点并阻塞其他窗口, 无视 focusable
        "closable": true,              // 是否可关闭, 即有没有关闭按钮
        "focusable": true,             // 是否可获得焦点
        "active": true,                // 是否接受事件
        "always_on_top": false,        // 是否始终置顶

        // 渲染相关设置
        "transparent": false,          // 是否透明窗口
        "visible": true,               // 创建后是否立即显示
        "decorated": true,             // 是否带有系统边框

        // 子窗口
        // workspace, child_windows, owned_windows 不是运行时信息
        "workspace": "windows",        // 子窗口文件的搜索根目录; 缺省为当前 ui 文件所在目录
        "child_windows": [],           // 子窗口文件相对路径(相对 workspace); 仅文件名时在根目录查找, 不递归
        "owned_windows": [],           // 持有窗口文件相对路径; 规则同上
        "child_default_position": [0, 0],   // 子窗口被创建时的相对坐标, px
        "owned_default_position": [0, 0],   // 被持有窗口被创建时的相对坐标, px

        // 子窗口布局: 当新的子窗口被创建时, 其默认的位置(枚举 ChildrenLayout):
        // None:                   就放在 child_default_position
        // DontCare:               交给引擎自己决定
        // FlexHorizontalLeft:     放在上一个被创建子窗口的左边,  size.y = 父窗口的 size.y
        // FlexHorizontalRight:    放在上一个被创建子窗口的右边,  size.y = 父窗口的 size.y
        // FlexVerticalTop:        放在上一个被创建子窗口的上面,  size.x = 父窗口的 size.x
        // FlexVerticalBottom:     放在上一个被创建子窗口的下面,  size.x = 父窗口的 size.x
        // TilingHorizontalLeft:   网格布局, 水平向左延伸, 一行排满后换行
        // TilingHorizontalRight:  网格布局, 水平向右延伸, 一行排满后换行
        // TilingVerticalTop:      网格布局, 垂直向上延伸, 一列排满后换列
        // TilingVerticalBottom:   网格布局, 垂直向下延伸, 一列排满后换列
        // Tiling* 的格子数量根据父窗口大小与当前显示的子窗口数量自动计算, 保证永远不会被裁剪
        "children_layout": "DontCare",

        // 窗口级事件: 值为注册的处理器 id(见"命名与类型映射规则"的注册表键类)
        // on_close 的处理器可返回 false 阻止关闭
        "events": {
            "on_open": "handler_id",
            "on_close": "handler_id",
            "on_focus": "handler_id",
            "on_blur": "handler_id",
            "on_resize": "handler_id",
            "on_move": "handler_id",
            "on_drop_file": "handler_id"
        }
    }
}
```

> **子窗口和持有窗口**
> 如果两个窗口互为父子关系: 子窗口的渲染范围不能超过父窗口, 超过则会被剪裁. 子窗口有独立的事件路由、焦点机制, 其 Z 序在父窗口内部比较;
> 如果两个窗口互为持有关系: 被持有者的生命周期被持有者绑定, 当持有者被关闭时被持有者也会被关闭, 但是在空间上不会被剪裁, 同时在 Z 序上**永远**在持有者上面(其全局 zorder 强制为持有者 zorder + 1, 不接受配置 —— 原设计里 `owned_default_position` 携带可配置的 `z` 与此规则矛盾, 已删除).

### 控件树与公共属性

`root` 及所有 `children` 元素都是控件对象. 每个控件对象除 `type` 外, 支持以下公共属性:

```json
{
    "type": "TextBlock",                 // 必需: 控件类型名(WidgetType 域, PascalCase)
    "slot": {                            // 布局参数, 由父容器类型决定其格式; slot 必须带 type
        "type": "CanvasSlot"
    },
    "name": "widget_id",                 // 控件名: 建议窗口内唯一, 供运行时查找
    "visible": true,                     // 是否渲染; false 时不渲染、不参与命中测试, 但仍占据布局空间
    "active": true,                      // 是否接受事件(false ≈ 禁用: 不参与命中与焦点)
    "moveable": false,                   // 是否可被拖动(设计期自由摆放场景)
    "allow_clip": true,                  // 是否允许被父容器/窗口裁切
    "tab_order": 0,                      // Tab 焦点遍历顺序, 按值升序; 0 表示按树序自动
    "render_transform": {                // 渲染变换: 只影响绘制, 不影响布局与命中测试
        "translation": [0, 0],           // 平移, px
        "scale": [1, 1],                 // 缩放倍率(可负, 实现镜像)
        "rotation": 0.0,                 // 旋转, 弧度
        "pivot": [0.5, 0.5]              // 变换中心, 自身归一化坐标
    }
}
```

- 变换顺序: 先绕 `pivot` 缩放/旋转, 再平移 `translation`; 渲染时再叠加 `slot` 得到的位置.
- 命中测试: 按 `zorder` 从高到低、同 zorder 按树的后序遍历顺序; `visible=false` 或 `active=false` 的控件不参与命中.
- 可见性语义说明: `visible=false` 只是不画、不命中, **仍占布局空间**; 需要"完全不占位"的 collapsed 语义见"修订记录与已知缺口".

### Slot 布局

不同父容器要求不同格式的 slot. 与控件同理, **slot 对象必须显式携带 `type`**(PascalCase), 解析器据此校验与父容器的兼容性(原设计依赖父类型推断, 无法在解析期校验, 且不利于反射):

| 父容器 | 子控件 slot 类型 |
|---|---|
| `CanvasPanel` | `CanvasSlot` |
| `HorizontalBox` / `VerticalBox` / `LinearPanel` | `FlexibleSlot` |
| `SizeBox` / `ScaleBox` / `SafeZone` / `Border` / `ScrollBox` | `LeafSlot` |
| `Grid` | `GridSlot` |
| `StackPanel` | `StackSlot` |

slot 类型与父容器不匹配 → 加载错误(见"加载与校验规则").

#### CanvasSlot
对应父级: CanvasPanel

```json
{
    "type": "TextBlock",
    "slot": {
        "type": "CanvasSlot",
        "anchors": {                   // 归一化锚点, 相对父容器内容矩形; 允许小于 0 或大于 1(越界绘制)
            "min": [0.5, 0.5],
            "max": [0.5, 0.5]
        },
        "position": [0, 0],            // pivot 点相对锚点 base_min 的偏移, px
        "size": [0, 0],                // 尺寸, px; 分量为 0 表示该方向取控件固有尺寸
        "pivot": [0.5, 0.5],           // 自身对齐点/旋转中心, 归一化
        "rotation": 0.35,              // 旋转, 弧度, 绕 pivot
        "zorder": 0,                   // 同级 Z 序, 越大越靠上
        "offsets": { "start": [0, 0], "end": [0, 0] },   // 拉伸方向的边距, px(见下)
        "layout": "Center"             // 预设: 只是 anchors/pivot 的快捷方式
    }
}
```

布局计算规则(引擎按此顺序求值):

1. `base_min = parent_min + anchors.min ⊙ parent_size`, `base_max = parent_min + anchors.max ⊙ parent_size`;
2. **点锚点**(`min == max`): 尺寸 = `size` 分量大于 0 取之, 否则取控件固有尺寸(文本按字形、图片按像素); 位置 = `base + position - size ⊙ pivot`, 即 pivot 落在 `base + position` 处;
3. **拉伸锚点**(`min != max`): 拉伸方向的尺寸 = `(base_max - base_min) - offsets.start - offsets.end`, 位置 = `base_min + offsets.start`(此时 `size` 在该方向无效); 非拉伸方向仍按第 2 条;
4. `rotation` 绕 pivot 旋转最终矩形; `zorder` 只参与同父级内的命中排序.

`layout` 预设与显式字段的优先级: 显式给出的 `anchors`/`pivot` 覆盖预设; 未显式给出时按预设填充; `layout` 缺省为 `TopLeft`. 原设计里 `alignment` 与 `pivot` 两处描述同一概念, 已统一为 `pivot`; 原 `auto_size` 与拉伸预设的尺寸语义冲突, 已并入 `size` 的"0 = 固有尺寸"约定.

layout 有以下取值:

| 预设名 | anchors (min -> max) | pivot | 含义 |
| `TopLeft` | (0,0) -> (0,0) | (0,0) | 固定于左上角, 按自身尺寸展开 |
| `TopCenter` | (.5,0) -> (.5,0) | (.5,0) | 顶部水平居中 |
| `TopRight` | (1,0) -> (1,0) | (1,0) | 固定于右上角 |
| `CenterLeft` | (0,.5) -> (0,.5) | (0,.5) | 左侧垂直居中 |
| `Center` | (.5,.5) -> (.5,.5) | (.5,.5) | 正中央 |
| `CenterRight` | (1,.5) -> (1,.5) | (1,.5) | 右侧垂直居中 |
| `BottomLeft` | (0,1) -> (0,1) | (0,1) | 固定于左下角 |
| `BottomCenter` | (.5,1) -> (.5,1) | (.5,1) | 底部水平居中 |
| `BottomRight` | (1,1) -> (1,1) | (1,1) | 固定于右下角 |
| `StretchTop` | (0,0) -> (1,0) | (.5,0) | X 拉伸满宽, Y 钉在顶部 |
| `StretchCenter` | (0,.5) -> (1,.5) | (.5,.5) | X 拉伸满宽, Y 垂直居中 |
| `StretchBottom` | (0,1) -> (1,1) | (.5,1) | X 拉伸满宽, Y 钉在底部 |
| `StretchLeft` | (0,0) -> (0,1) | (0,.5) | Y 拉伸满高, X 钉在左侧 |
| `StretchMiddle` | (.5,0) -> (.5,1) | (.5,.5) | Y 拉伸满高, X 水平居中 |
| `StretchRight` | (1,0) -> (1,1) | (1,.5) | Y 拉伸满高, X 钉在右侧 |
| `StretchAll` | (0,0) -> (1,1) | (.5,.5) | 双向拉伸铺满父容器 |

#### FlexibleSlot
对应父级: HorizontalBox, VerticalBox, LinearPanel(原文档提到的 FlexBox 未定义控件, 其语义已由 LinearPanel 承担)

```json
{
    "type": "TextBlock",
    "slot": {
        "type": "FlexibleSlot",
        "flex_grow": 1.0,              // 剩余空间放大权重
        "flex_basis": 0.0,             // 基准尺寸, px; 0 表示按内容测量
        "flex_shrink": 1.0,            // 空间不足收缩权重
        "align_self": "Stretch",       // 交叉轴对齐: Auto | Start | Center | End | Stretch; Auto = 继承父容器的 align
        "margin": {                    // 外边距, px
            "left": 0,
            "top": 0,
            "right": 0,
            "bottom": 0
        }
    }
}
```

#### LeafSlot
对应父级为"内部只摆一个内容区"的单一布局(SizeBox/ScaleBox/SafeZone/Border/ScrollBox)

```json
{
    "type": "TextBlock",
    "slot": {
        "type": "LeafSlot",
        "padding": {                   // 内边距, px
            "left": 0,
            "top": 0,
            "right": 0,
            "bottom": 0
        },
        "horizontal_alignment": "Fill",    // HAlign: Start | Center | End | Fill
        "vertical_alignment": "Center",    // VAlign: Top | Center | Bottom | Fill
        "enable_layout": true              // false 时忽略 padding/alignment, 由子控件自定
    }
}
```

挖掉 padding 之后的内部矩形里, 子控件沿水平/垂直方向怎么摆放, 要不要撑满. `HAlign`/`VAlign` 是共享枚举(见枚举表), 本字段的合法子集如下:

| 取值 | horizontal(水平方向) | vertical(垂直方向) |
| `Start` | 靠左 | — |
| `Top` | — | 靠上 |
| `Center` | 水平居中 | 垂直居中 |
| `End` | 靠右 | — |
| `Bottom` | — | 靠下 |
| `Fill` | 撑满宽度(忽略测量宽) | 撑满高度(忽略测量高) |

```
┌──────────────────────────────┐
│  ← padding 14                │
│  ┌────────────────────────┐  │
│  │ 文字控件(Fill: 宽 = W)  │  │   ← 水平: 撑满整行
│  │        (Center)        │  │   ← 垂直: 在剩余高度里居中
│  └────────────────────────┘  │
│  ← padding 6                 │
└──────────────────────────────┘
```

#### GridSlot
对应父级: Grid

```json
{
    "type": "TextBlock",
    "slot": {
        "type": "GridSlot",
        "row": 0,          // 起始行, 0-based
        "column": 1,       // 起始列, 0-based
        "row_span": 1,     // 行跨度(向下占几行), 最小 1
        "column_span": 2   // 列跨度(向右占几列), 最小 1
    }
}
```

```
         列0             列1           列2
     ┌─────────┬───────────────────┬─────────┐
行0  │         │<---- 该控件 -----> │ column_span=2: 横跨 2 列
     │         │ (row=0, column=1) │
     ├─────────┼───────────────────┼─────────┤
行1  │         │                   │         │
     └─────────┴───────────────────┴─────────┘
```

#### StackSlot
对应父级: StackPanel

```json
{
    "type": "TextBlock",
    "slot": {
        "type": "StackSlot",
        "offset": [0, 0],      // 相对父左上偏移, px
        "pivot": [0.5, 0.5],   // 自身对齐点(offset 落在 pivot 处)
        "zorder": 5            // 同级 Z 序, 越大越靠上
    }
}
```

### 基础控件

以下示例省略公共属性, 均默认沿用前文.

#### 文字块 TextBlock
短文本展示控件; 长文档用 TextView, 编辑用 TextInput/EditorView.

```json
{
    "type": "TextBlock",
    "text": "hello world",
    "word_wrap": false,                // 是否按宽度自动换行
    "font_color": { "r": 0, "g": 0, "b": 0, "a": 255 },
    "font_size": 16,                   // 字号, px
    "font": "ui/default",              // 主字体(注册表键或资源路径)
    "rollback_font": "",               // 回退字体
    "font_family": [],                 // 候选字体集合(注册表键数组)
    "background_color": { "r": 0, "g": 0, "b": 0, "a": 0 },
    "line_height": 1.2,                // 行高倍数
    "horizontal_alignment": "Start",   // HAlign 子集: Start | Center | End
    "vertical_alignment": "Center",    // VAlign 子集: Top | Center | Bottom
    "overflow": "Clip"                 // Overflow 子集: Clip | Ellipsis(Scroll 仅长文本控件使用)
}
```

说明: 原设计的 `editable` 与 TextInput 职责重叠(短文本"就地编辑"没有独立语义), 已删除; 原 `overflow=wrap` 与 `word_wrap` 重复表达同一语义, 也已删除, 换行只由 `word_wrap` 控制.

#### 图片 Image

```json
{
    "type": "Image",
    "source": "textures/icon.png",     // 图片资源路径
    "fit": "Contain",                  // ImageFit: Contain | Cover | Stretch | None
    "tint": { "r": 255, "g": 255, "b": 255, "a": 255 },  // 着色, 白色表示不改变
    "nine_slice": {                    // 九宫格边距, px; 全 0 表示不启用
        "left": 0,
        "top": 0,
        "right": 0,
        "bottom": 0
    },
    "preserve_aspect": true,           // 是否保持宽高比; fit=None 时忽略
    "alt": "",                         // 无障碍/占位文本
    "loading": "Eager",                // ImageLoading: Eager | Lazy
    "on_load": "handler_id",           // 加载完成事件
    "on_error": "handler_id"           // 加载失败事件
}
```

#### 环形加载器 RingLoader
轻量旋转指示器, 不带遮罩; 需要"遮罩 + 挡输入"的加载态用 LoadingIndicator.

```json
{
    "type": "RingLoader",
    "spinning": true,                  // 是否旋转
    "color": { "r": 255, "g": 255, "b": 255, "a": 255 },
    "thickness": 4,                    // 环线宽, px
    "speed": 1.0,                      // 旋转速度倍率
    "preferred_size": [32, 32]         // 固有尺寸, px; 布局未约束时使用
}
```

#### 加载指示器 LoadingIndicator

```json
{
    "type": "LoadingIndicator",
    "loading": false,                  // 是否显示加载状态
    "progress": 0.0,                   // 0.0–1.0; indeterminate=true 时忽略
    "indeterminate": true,             // 是否不确定进度
    "text": "",                        // 加载提示文字
    "block_input": true,               // 是否阻挡下层输入(命中测试拦截)
    "overlay_color": { "r": 0, "g": 0, "b": 0, "a": 128 },
    "spinner_size": [32, 32]           // 指示器尺寸, px
}
```

#### 超链接 Hyperlink

```json
{
    "type": "Hyperlink",
    "text": "链接文字",
    "url": "https://example.com",
    "open_in_new": true,               // 是否新窗口打开
    "underline": true,
    "color": { "r": 0, "g": 102, "b": 204, "a": 255 },
    "hover_color": { "r": 0, "g": 80, "b": 160, "a": 255 },
    "visited_color": { "r": 128, "g": 0, "b": 128, "a": 255 },
    "on_click": "handler_id",          // 点击事件绑定名
    "on_hover": "handler_id",          // hover 事件名
    "on_pressed": "handler_id",
    "on_up": "handler_id"
}
```

#### 按钮 Button

```json
{
    "type": "Button",
    "text": "确定",
    "icon": "",                        // 图标资源路径, 空表示无图标
    "icon_position": "Left",           // IconPosition: Left | Right | Top | Bottom
    "button_type": "Normal",           // ButtonType: Normal | Primary | Danger
    "repeat": false,                   // 按住是否连续触发 on_click
    "loading": false,                  // 是否显示加载态(按钮内小指示器)
    "on_click": "handler_id",
    "on_hover": "handler_id",
    "on_pressed": "handler_id",
    "on_up": "handler_id"
}
```

#### 单选框 RadioButton

```json
{
    "type": "RadioButton",
    "group": "quality",                // 同组互斥; 组名为自由字符串
    "value": "high",                   // 该单选框的值(自由字符串, 可重复)
    "checked": false,                  // 初始是否选中
    "label": "高",                     // 显示文字
    "on_change": "handler_id"          // 选中变化事件
}
```

#### 下拉框 ComboBox

```json
{
    "type": "ComboBox",
    "options": [                       // 选项列表; value 必须唯一, 否则加载校验错误
        { "label": "低", "value": "low" },
        { "label": "中", "value": "mid" },
        { "label": "高", "value": "high" }
    ],
    "selected": ["mid"],               // 当前选中值数组; multi=false 时最多 1 个元素
    "placeholder": "请选择",           // 未选择时占位文字
    "searchable": false,               // 是否可搜索
    "multi": false,                    // 是否多选
    "max_visible_items": 8,            // 下拉列表最多可见项
    "on_change": "handler_id"          // 选择变化事件
}
```

说明: 原设计 `selected` 在 `multi=true` 时类型变为数组, 字符串/数组二义会让反射生成的字段类型不稳定, 已统一为数组.

#### 复选框 Checkbox

```json
{
    "type": "Checkbox",
    "checked": false,                  // 是否勾选
    "indeterminate": false,            // 是否半选(仅展示态, 下次点击回到未选)
    "label": "启用",                   // 显示文字
    "on_change": "handler_id"          // 勾选变化事件
}
```

#### 滑块 Slider

```json
{
    "type": "Slider",
    "min": 0,                          // 最小值
    "max": 100,                        // 最大值; 校验要求 min < max
    "value": 50,                       // 当前值; 越界时夹取到 [min,max]
    "step": 1,                         // 步长; 0 表示连续
    "orientation": "Horizontal",       // Orientation: Horizontal | Vertical
    "show_value": true,                // 是否显示当前值
    "continuous": false,               // true: 拖动过程中连续触发 on_change; false: 释放时才触发
    "on_change": "handler_id",         // 值变化事件
    "on_commit": "handler_id"          // 拖动结束(提交)事件
}
```

#### 进度条 ProgressBar

```json
{
    "type": "ProgressBar",
    "min": 0,
    "max": 100,
    "value": 40,
    "indeterminate": false,
    "orientation": "Horizontal",
    "show_text": true,                 // 是否显示百分比/文本
    "bar_color": { "r": 64, "g": 160, "b": 255, "a": 255 },
    "background_color": { "r": 40, "g": 40, "b": 40, "a": 255 }
}
```

#### 输入框 TextInput

```json
{
    "type": "TextInput",
    "value": "",                       // 当前文本
    "placeholder": "请输入",           // 占位文字
    "editable": true,                  // 是否可编辑
    "multiline": false,                // 是否多行(多行仍不支持富文本)
    "max_length": 0,                   // 最大长度(字符数); 0 表示不限
    "input_type": "Text",              // InputType: Text | Number | Email | Password; Password 自动启用掩码显示
    "validation": "",                  // 附加校验正则; 空表示不校验; input_type 自带的基础校验优先执行
    "select_all_on_focus": false,      // 获得焦点时是否全选
    "on_change": "handler_id",         // 文本变化事件
    "on_submit": "handler_id"          // 回车/提交事件
}
```

说明: 原设计的 `password` 布尔字段与 `input_type=Password` 的掩码语义重复, 已删除.

## 布局容器

### 画布面板 CanvasPanel

```json
{
    "type": "CanvasPanel",
    "children": [],                    // 子控件数组; 子控件 slot 必须使用 CanvasSlot
    "clip_children": true              // 是否裁切超出面板的子控件
}
```

### 水平面板 HorizontalBox

```json
{
    "type": "HorizontalBox",
    "spacing": 8,                      // 子控件间距, px
    "justify": "Start",                // Justify: Start | Center | End | SpaceBetween | SpaceAround
    "align": "Stretch",                // Align: Start | Center | End | Stretch
    "wrap": false,                     // 是否允许换行
    "children": []                     // 子控件数组; 子控件 slot 必须使用 FlexibleSlot
}
```

### 垂直面板 VerticalBox

```json
{
    "type": "VerticalBox",
    "spacing": 8,
    "justify": "Start",
    "align": "Stretch",
    "wrap": false,
    "children": []
}
```

说明: 原设计 HorizontalBox 与 VerticalBox 的 `align` 默认值不一致(center vs stretch), 已统一为 `Stretch`, 需要居中时显式声明.

### 线性面板 LinearPanel

```json
{
    "type": "LinearPanel",
    "orientation": "Horizontal",       // Orientation: Horizontal | Vertical
    "spacing": 8,
    "justify": "Start",
    "align": "Stretch",
    "wrap": false,
    "children": []
}
```

说明: HorizontalBox/VerticalBox 是 LinearPanel 固定 orientation 的特化, 实现上复用同一套布局; 原 FlexibleSlot 注释里出现的 FlexBox 未定义, 其语义由本控件承担.

### 网格面板 Grid

```json
{
    "type": "Grid",
    "row_definitions": [               // 行定义; 空数组 = 按内容自动推导(等效于全部 Auto)
        { "mode": "Auto" },                    // Auto: 按行内内容的测量高度
        { "mode": "Fixed", "size": 40 },       // Fixed: 固定高度, px
        { "mode": "Star", "weight": 1.0 }      // Star: 按权重均分剩余空间
    ],
    "column_definitions": [],          // 列定义, 结构与行定义相同
    "row_gap": 8,                      // 行间距, px
    "column_gap": 8,                   // 列间距, px
    "children": []                     // 子控件数组; 子控件 slot 必须使用 GridSlot
}
```

说明: 原设计的 `rows`/`columns`(0 表示自动)与 `auto_rows`/`auto_columns`(auto|fixed|star)是两套重叠的机制, 且 `Fixed` 无法表达"固定到多少", 已合并为行/列定义数组; 行/列号越界、span 越界、单元格重叠均为加载校验错误.

### 覆盖层面板 StackPanel

```json
{
    "type": "StackPanel",
    "children": []                     // 子控件数组; 子控件 slot 必须使用 StackSlot
}
```

### 尺寸框 SizeBox

```json
{
    "type": "SizeBox",
    "width": 0,                        // 固定宽, px; 0 表示不约束
    "height": 0,                       // 固定高, px; 0 表示不约束
    "min_width": 0,                    // 最小宽, px
    "min_height": 0,                   // 最小高, px
    "max_width": 0,                    // 最大宽, px; 0 表示不限
    "max_height": 0,                   // 最大高, px; 0 表示不限
    "children": []                     // 通常 0..1 个子控件; slot 使用 LeafSlot
}
```

### 缩放框 ScaleBox

```json
{
    "type": "ScaleBox",
    "scale": [1.0, 1.0],               // 缩放比例 x/y
    "stretch": "None",                 // ScaleStretch: None | Uniform | Fill
    "stretch_direction": "Both",       // StretchDirection: Both | Horizontal | Vertical
    "children": []                     // 通常 0..1 个子控件; slot 使用 LeafSlot
}
```

### 安全区 SafeZone

```json
{
    "type": "SafeZone",
    "insets": {                        // 安全区内边距, px
        "left": 0,
        "top": 0,
        "right": 0,
        "bottom": 0
    },
    "children": []                     // slot 使用 LeafSlot
}
```

### Border

```json
{
    "type": "Border",                  // 原设计为小写 "border", 已修正
    "border_width": 1,                 // 边框宽度, px
    "border_color": { "r": 255, "g": 255, "b": 255, "a": 255 },
    "corner_radius": 0,                // 圆角半径, px
    "padding": {                       // 内容区内边距, px
        "left": 0,
        "top": 0,
        "right": 0,
        "bottom": 0
    },
    "children": []                     // 通常 0..1 个子控件; slot 使用 LeafSlot
}
```

### 滚动容器 ScrollBox
原设计只定义了 ScrollSlot 却没有定义 ScrollBox 控件, 且 ScrollSlot 与 LeafSlot 字段完全相同 —— 已删除 ScrollSlot, 滚动容器统一使用 LeafSlot, 并在此补齐 ScrollBox:

```json
{
    "type": "ScrollBox",
    "scroll_mode": "Vertical",         // ScrollMode: Vertical | Horizontal | Both
    "show_scrollbar": true,            // 是否显示滚动条
    "scrollbar_position": "Right",     // ScrollbarPosition: Right | Left
    "smooth_scroll": true,             // 是否平滑滚动
    "scroll_step": 48,                 // 滚轮单步滚动距离, px
    "children": []                     // 通常 0..1 个子控件; slot 使用 LeafSlot
}
```

## 虚拟化容器

### 模板与数据绑定

`ListView`/`TileView` 的 `item_template` 是**模板引用**: 注册的模板 id 或 `.ui` 片段路径. 模板内文本类字段(`text`/`label`/`placeholder` 等)支持 `"${field.path}"` 占位符绑定数据项字段, 例如模板里 `"text": "${name}"` 表示取数据项的 `name` 字段; 未匹配的路径渲染为空串. 绑定是纯字符串替换, 不做表达式求值. `items` 只是静态初始数据, 运行时数据一律由代码 API 注入(数据源、增量更新、选择状态不经过 json).

### ListView: 虚拟化列表

```json
{
    "type": "ListView",
    "items": [],                       // 静态初始数据项(对象数组); 运行时数据由 API 注入
    "item_template": "list_item",      // 列表项模板 id 或 .ui 片段路径
    "item_height": 0,                  // 固定项高, px; 0 表示变高列表(按 estimated_item_height 虚拟化)
    "estimated_item_height": 32,       // 估算项高, px; 用于虚拟化布局
    "orientation": "Vertical",         // Orientation: Vertical | Horizontal
    "selection_mode": "Single",        // SelectionMode: None | Single | Multiple
    "overscan": 4,                     // 视口外预渲染项数
    "on_item_click": "handler_id",     // 项点击事件
    "on_selection_change": "handler_id" // 选择变化事件
}
```

### TileView: 瓦片网格列表

```json
{
    "type": "TileView",
    "items": [],
    "item_template": "tile_item",
    "tile_size": [128, 128],           // 瓦片尺寸, px
    "columns": 0,                      // 固定列数; 0 表示按可用宽度自动
    "spacing": 8,                      // 瓦片间距, px
    "selection_mode": "Single",
    "on_item_click": "handler_id"
}
```

说明: 原设计 `auto_columns` 与 `columns=0` 表达同一语义, 已删除前者.

### TreeView: 树形列表

```json
{
    "type": "TreeView",
    "nodes": [                         // 静态初始树; 运行时数据由 API 注入
        {
            "id": "root",              // 节点唯一 ID(自由字符串); 树内必须唯一, 否则加载校验错误
            "label": "根",             // 显示文字
            "expanded": true,          // 该节点初始是否展开; 与 expanded_keys 并存时以节点声明为准
            "children": []             // 子节点数组, 结构同上
        }
    ],
    "indent": 16,                      // 每级缩进, px
    "expanded_keys": [],               // 默认展开的节点 ID 数组
    "selection_mode": "Single",        // SelectionMode: None | Single | Multiple
    "on_expand": "handler_id",         // 展开/折叠事件
    "on_select": "handler_id"          // 选择事件
}
```

## 媒体视图

### ViewPort

```json
{
    "type": "Viewport",
    // 公共属性 slot / name / visible / active / moveable / allow_clip / render_transform 沿用前文.
    // 本控件为叶子控件, 不包含 UI 子控件; 需要叠加 UI 时用 StackPanel 包裹.

    "scene": "scenes/main.scene",      // 场景资源路径或场景节点 ID
    "camera": "main_camera",           // 相机节点 ID 或相机资源路径

    "camera_mode": "Perspective",      // CameraMode: Perspective | Orthographic
    "fov": 60.0,                       // 透视相机垂直视场角, 度; Orthographic 时忽略
    "ortho_size": 10.0,                // 正交相机半高, 世界单位; Perspective 时忽略
    "near_clip": 0.1,                  // 近裁剪面, 世界单位
    "far_clip": 1000.0,                // 远裁剪面, 世界单位
    "aspect": 0.0,                     // 宽高比; 0 表示自动跟随控件尺寸

    "render_target_mode": "Auto",      // RenderTargetMode: Auto = 视口自身尺寸; Named = 使用 render_target 指定的目标
    "render_target": "",               // 渲染目标资源名; 仅 render_target_mode=Named 时使用
    "resolution_scale": 1.0,           // 渲染分辨率缩放, 1.0 为原生分辨率
    "msaa": 4,                         // 多重采样抗锯齿: 0 | 2 | 4 | 8

    "background": {                    // 视口背景: 嵌套判别联合, 其 type 在 background 字段域内解析
        "type": "Color",               // BackgroundType: Color | Skybox | Scene
        "color": {                     // type=Color 时使用
            "r": 0,
            "g": 0,
            "b": 0,
            "a": 255
        },
        "skybox": "",                  // type=Skybox 时使用, 天空盒资源路径
        "scene": ""                    // type=Scene 时使用, 背景场景资源路径
    },

    "environment": "env/default.env",  // 环境资源: IBL/雾/环境光等
    "lights": [],                      // 附加灯光节点 ID 数组; 空表示仅使用场景灯光

    "post_process": {                  // 后处理
        "enabled": true,               // 是否启用后处理
        "tone_mapping": "Aces",        // ToneMapping: None | Reinhard | Aces
        "exposure": 1.0,               // 曝光倍率
        "bloom": {                     // 泛光
            "enabled": false,          // 是否启用泛光
            "threshold": 1.0,          // 泛光阈值
            "intensity": 0.5           // 泛光强度
        }
    },

    "rendering": {                     // 渲染相关开关
        "layer_mask": 1,               // 渲染层掩码, 位掩码
        "culling_mask": 4294967295,    // 剔除层掩码, 位掩码(u32 上限)
        "frustum_culling": true,       // 是否启用视锥剔除
        "show_grid": false,            // 是否显示地面网格
        "show_gizmos": true,           // 是否显示调试 Gizmo
        "wireframe": false,            // 是否线框渲染
        "lod_bias": 1.0,               // LOD 偏置, 1.0 为默认
        "max_draw_distance": 1000.0    // 最大绘制距离, 世界单位; 0 表示不限
    },

    "picking": {                       // 鼠标拾取
        "enabled": true,               // 是否启用拾取
        "layer_mask": 1,               // 可拾取层掩码
        "max_distance": 1000.0,        // 最大拾取距离, 世界单位
        "on_pick": "handler_id",       // 点击拾取事件
        "on_hover": "handler_id"       // 悬停拾取事件
    },

    "camera_control": {                // 相机控制
        "enabled": true,               // 是否启用相机控制
        "mode": "Orbit",               // CameraControlMode: None | Orbit | Fly | FirstPerson | PanZoom
        "speed": 1.0,                  // 移动速度倍率
        "rotate_speed": 1.0,           // 旋转速度倍率
        "pan_speed": 1.0,              // 平移速度倍率
        "zoom_speed": 1.0,             // 缩放速度倍率
        "invert_y": false,             // 是否反转 Y 轴
        "min_distance": 1.0,           // Orbit 最小距离, 世界单位
        "max_distance": 100.0          // Orbit 最大距离, 世界单位
    },

    "input_capture": true,             // 是否捕获鼠标/键盘用于视口交互; 相机控制开启时通常为 true
    "paused": false,                   // 是否暂停场景逻辑/动画; 仍可按 update_mode 渲染
    "update_mode": "Auto",             // UpdateMode: Auto | Always | OnDemand; Auto 按可见性和脏标记更新

    "on_ready": "handler_id",          // 场景/相机就绪事件
    "on_resize": "handler_id",         // 视口尺寸变化事件
    "on_camera_change": "handler_id"   // 相机变化事件
}
```

说明: 原设计 `render_target` 把枚举值("auto")与自由字符串(资源名)混在同一个字段里, 反射无法区分, 已拆为 `render_target_mode` + `render_target` 两个字段.

### VideoView

```json
{
    // 公共属性 slot / name / visible / active / moveable / allow_clip / render_transform 沿用前文.
    // VideoView 为叶子控件, 不包含 UI 子控件; 需要叠加控件时用 StackPanel 包裹.
    "type": "VideoView",
    "source": "videos/intro.mp4",        // 视频资源路径或 URL
    "poster": "textures/poster.png",     // 封面图资源路径; 空表示无封面
    "auto_play": false,                  // 是否自动播放
    "loop": false,                       // 是否循环播放
    "muted": false,                      // 是否静音
    "volume": 1.0,                       // 音量, 0.0–1.0
    "playback_rate": 1.0,                // 播放速度倍率
    "start_time": 0.0,                   // 起始播放时间, 秒; 0 表示从头
    "end_time": 0.0,                     // 结束播放时间, 秒; 0 表示播放到结尾
    "show_controls": true,               // 是否显示播放控制条
    "controls_position": "Bottom",       // ControlsPosition: Bottom | Top | Overlay
    "fit": "Contain",                    // ImageFit: Contain | Cover | Stretch | None
    "background_color": { "r": 0, "g": 0, "b": 0, "a": 255 },
    "hardware_acceleration": true,       // 是否启用硬件解码/加速
    "keep_aspect_ratio": true,           // 是否保持视频宽高比
    "on_ready": "handler_id",            // 视频就绪事件
    "on_play": "handler_id",             // 开始播放事件
    "on_pause": "handler_id",            // 暂停事件
    "on_end": "handler_id",              // 播放结束事件
    "on_error": "handler_id",            // 播放错误事件
    "on_time_update": "handler_id"       // 播放进度更新事件
}
```

### AudioView

```json
{
    // 公共属性 slot / name / visible / active / moveable / allow_clip / render_transform 沿用前文.
    // AudioView 为叶子控件; 可显示播放控制条或音频波形.
    "type": "AudioView",
    "source": "audio/bgm.ogg",           // 音频资源路径或 URL
    "auto_play": false,
    "loop": false,
    "muted": false,
    "volume": 1.0,
    "playback_rate": 1.0,
    "start_time": 0.0,
    "end_time": 0.0,
    "show_controls": true,               // 是否显示播放控制条
    "show_progress": true,               // 是否显示进度条
    "show_waveform": false,              // 是否显示波形
    "waveform_color": { "r": 64, "g": 160, "b": 255, "a": 255 },
    "waveform_background_color": { "r": 20, "g": 20, "b": 20, "a": 255 },
    "orientation": "Horizontal",         // Orientation: Horizontal | Vertical
    "background_color": { "r": 0, "g": 0, "b": 0, "a": 0 },
    "on_ready": "handler_id",
    "on_play": "handler_id",
    "on_pause": "handler_id",
    "on_end": "handler_id",
    "on_error": "handler_id",
    "on_time_update": "handler_id"
}
```

### TextView
用于显示长篇文本的只读文本视图.

```json
{
    // 公共属性 slot / name / visible / active / moveable / allow_clip / render_transform 沿用前文.
    // TextView 为叶子控件, 不包含 UI 子控件; 定位是长篇只读文本视图, 不是输入框.
    // 与 TextBlock 区别: TextBlock 面向短文本; TextView 面向大段/长文档文本,
    // 支持虚拟化渲染、滚动、选择复制、查找高亮、段落排版.
    "type": "TextView",

    // 文本来源
    "text": "",                          // 直接传入的文本内容; 与 text_source 二选一
    "text_source": "",                   // 长文本资源路径/URL; 大文本建议用此字段按需加载
    "encoding": "utf-8",                 // 文本编码(text_source 加载时使用); 自由字符串, 如 utf-8/gbk/utf-16le

    // 只读展示语义: 不提供 editable / read_only 输入语义
    "selectable": true,                  // 是否允许选择文本
    "copyable": true,                    // 是否允许复制选中文本
    "context_menu": true,                // 是否启用右键菜单(复制/全选等)

    // 换行与溢出
    "word_wrap": true,                   // 是否自动换行; false 时水平滚动
    "overflow": "Scroll",                // Overflow: Clip | Ellipsis | Scroll; 长文本通常 Scroll
    "max_lines": 0,                      // 最大显示行数; 0 表示不限

    // 长文本虚拟化/性能
    "virtualized": true,                 // 是否启用虚拟化渲染, 只布局/绘制可见区域
    "overscan_lines": 16,                // 视口外预渲染行数
    "chunk_size": 4096,                  // 文本分块/懒加载块大小, 字符数
    "lazy_load": true,                   // text_source 是否按需分块加载
    "max_cached_lines": 2048,            // 最大缓存已排版行数; 0 表示不限

    // 滚动
    "scrollable": true,                  // 是否允许滚动; 长文本通常 true; overflow=Scroll 时校验要求为 true
    "scroll_mode": "Vertical",           // ScrollMode: Vertical | Horizontal | Both
    "show_scrollbar": true,              // 是否显示滚动条
    "scrollbar_position": "Right",       // ScrollbarPosition: Right | Left
    "smooth_scroll": true,               // 是否平滑滚动
    "auto_scroll_to_end": false,         // 内容追加时是否自动滚到底部
    "scroll_step": 48,                   // 滚轮单步滚动距离, px

    // 段落与行排版
    "line_height": 1.5,                  // 行高倍数
    "paragraph_spacing": 8,              // 段落间距, px
    "first_line_indent": 0,              // 首行缩进, px
    "tab_width": 4,                      // Tab 展开宽度, 空格数
    "preserve_whitespace": false,        // 是否保留连续空白和换行
    "horizontal_alignment": "Start",     // HAlign 子集: Start | Center | End | Justify
    "vertical_alignment": "Top",         // VAlign 子集: Top | Center | Bottom
    "direction": "Ltr",                  // TextDirection: Ltr | Rtl

    // 字体
    "font": "ui/default",                // 主字体
    "rollback_font": "",                 // 回退字体
    "font_family": [],                   // 候选字体集合
    "font_size": 16,                     // 字号, px
    "font_weight": 400,                  // 字重
    "font_color": { "r": 0, "g": 0, "b": 0, "a": 255 },

    // 颜色与内边距
    "background_color": { "r": 0, "g": 0, "b": 0, "a": 0 },
    "selection_color": { "r": 64, "g": 128, "b": 255, "a": 128 },
    "padding": {                         // 内边距, px
        "left": 0,
        "top": 0,
        "right": 0,
        "bottom": 0
    },

    // 查找与高亮
    "search_query": "",                  // 当前查找文本; 空表示未查找
    "highlight_color": { "r": 255, "g": 220, "b": 0, "a": 160 },
    "highlight_all": true,               // 是否高亮全部命中
    "current_match_index": -1,           // 当前命中索引; -1 表示无

    // 锚点/定位
    "anchor": "",                        // 初始定位锚点 ID; 空表示从顶部开始
    "initial_scroll_line": 0,            // 初始滚动到指定行; 0 表示顶部

    // 事件
    "on_ready": "handler_id",            // 文本加载/排版就绪事件
    "on_scroll": "handler_id",           // 滚动事件
    "on_text_selected": "handler_id",    // 文本选择事件
    "on_copy": "handler_id",             // 复制事件
    "on_search_result": "handler_id",    // 查找结果更新事件
    "on_error": "handler_id"             // 文本加载错误事件
}
```

### EditorView
大量文本撰写/编辑视图; 与 TextView 的区别: TextView 只读展示长文本, EditorView 可编辑、具备完整编辑语义.

```json
{
    // 公共属性 slot / name / visible / active / moveable / allow_clip / render_transform 沿用前文.
    // EditorView 为叶子控件, 不包含 UI 子控件.
    "type": "EditorView",

    // 文档来源与保存
    "document": "",                      // 文档资源路径/URI; 空表示内存新文档
    "text": "",                          // 初始文本; 与 document 二选一, document 优先
    "encoding": "utf-8",                 // 文档编码(自由字符串)
    "line_ending": "Auto",               // LineEnding: Lf | Crlf | Cr | Auto(按检测结果)
    "read_only": false,                  // 是否只读; true 时禁止编辑但可浏览
    "modified": false,                   // 是否有未保存修改; 通常由编辑器维护, 可作初始值
    "auto_save": false,                  // 是否自动保存
    "auto_save_interval": 30.0,          // 自动保存间隔, 秒
    "max_file_size": 0,                  // 最大可打开文件大小, 字节; 0 表示不限
    "large_file_mode": false,            // 是否启用大文件模式: 关闭部分高亮/折叠以保性能

    // 编辑缓冲与性能
    "virtualized": true,                 // 是否虚拟化渲染可见行
    "overscan_lines": 16,                // 视口外预渲染行数
    "chunk_size": 4096,                  // 文本分块大小, 字符数
    "incremental_layout": true,          // 是否增量排版, 仅重排变化区域
    "max_undo_stack": 1000,              // 撤销栈最大步数; 0 表示不限
    "max_cached_lines": 2048,            // 最大缓存已排版行数; 0 表示不限

    // 光标与选区
    "cursor": {                          // 初始光标位置
        "line": 0,                       // 行号, 0-based
        "column": 0                      // 列号, 0-based; 按字符计
    },
    "selection": null,                   // 初始选区; null 表示无选区(原设计"空对象表示无选区"有歧义, 已明确)
    // 选区结构: { "anchor": { "line": 0, "column": 0 }, "active": { "line": 0, "column": 0 } }
    "multi_cursor": false,               // 是否允许多光标
    "column_selection": false,           // 是否允许列选择/矩形选择
    "select_all_on_focus": false,        // 获得焦点时是否全选
    "cursor_blink": true,                // 光标是否闪烁
    "cursor_blink_interval": 0.5,        // 光标闪烁周期, 秒
    "cursor_width": 2,                   // 光标宽度, px
    "cursor_color": { "r": 255, "g": 255, "b": 255, "a": 255 },

    // 输入与编辑行为
    "editable": true,                    // 是否可编辑
    "input_method": true,                // 是否启用 IME/输入法组合输入
    "overwrite_mode": false,             // 是否覆盖模式; false 为插入模式
    "auto_indent": true,                 // 换行时是否自动缩进
    "indent_size": 4,                    // 缩进宽度, 空格数
    "indent_with_tabs": false,           // 是否用 Tab 缩进
    "tab_width": 4,                      // Tab 显示宽度, 空格数
    "auto_close_brackets": true,         // 是否自动闭合括号/引号
    "auto_pair_quotes": true,            // 是否自动配对引号
    "bracket_matching": true,            // 是否高亮匹配括号
    "trim_trailing_whitespace_on_save": false, // 保存时是否去除行尾空白
    "insert_final_newline": false,       // 保存时是否确保文件末尾换行
    "word_wrap": false,                  // 是否自动换行; false 时水平滚动
    "line_height": 1.4,                  // 行高倍数
    "font": "monospace",                 // 主字体; 编辑器建议等宽字体
    "rollback_font": "",                 // 回退字体
    "font_family": [],                   // 候选字体集合
    "font_size": 14,                     // 字号, px
    "font_weight": 400,                  // 字重

    // 行号与边栏
    "show_line_numbers": true,           // 是否显示行号
    "line_number_width": 0,              // 行号栏宽度, px; 0 表示自动
    "show_gutter": true,                 // 是否显示边栏
    "show_fold_gutter": true,            // 是否显示折叠边栏
    "show_indent_guides": true,          // 是否显示缩进参考线
    "show_whitespace": false,            // 是否显示空白字符
    "highlight_current_line": true,      // 是否高亮当前行
    "current_line_color": { "r": 255, "g": 255, "b": 255, "a": 20 },
    "selection_color": { "r": 64, "g": 128, "b": 255, "a": 128 },
    "background_color": { "r": 30, "g": 30, "b": 30, "a": 255 },
    "font_color": { "r": 220, "g": 220, "b": 220, "a": 255 },
    "padding": {                         // 内边距, px
        "left": 0,
        "top": 0,
        "right": 0,
        "bottom": 0
    },

    // 滚动
    "scrollable": true,                  // 是否允许滚动
    "scroll_mode": "Vertical",           // ScrollMode: Vertical | Horizontal | Both
    "show_scrollbar": true,              // 是否显示滚动条
    "smooth_scroll": true,               // 是否平滑滚动
    "scroll_step": 48,                   // 滚轮单步滚动距离, px

    // 语法高亮与语言服务
    "language": "Plaintext",             // 语言 ID(注册表键, 内置值 PascalCase): Plaintext | Json | Xml | Yaml | Markdown | Cpp | Python | ...
    "syntax_highlighting": true,         // 是否启用语法高亮
    "theme": "Dark",                     // 高亮主题 ID(注册表键, 内置值 PascalCase)
    "highlight_color": { "r": 255, "g": 220, "b": 0, "a": 160 },
    "code_folding": false,               // 是否启用代码折叠
    "folded_ranges": [],                 // 初始折叠区域数组; 元素为 { "start_line": n, "end_line": m }
    "autocomplete": false,               // 是否启用自动补全
    "autocomplete_delay": 150,           // 自动补全触发延迟, 毫秒
    "autocomplete_max_items": 20,        // 补全候选最大数量
    "parameter_hints": false,            // 是否显示参数提示
    "diagnostics": false,                // 是否显示诊断/错误标记
    "lsp_server": "",                    // LSP 服务标识(注册表键); 空表示不启用

    // 查找与替换
    "search_query": "",                  // 当前查找文本
    "replace_query": "",                 // 当前替换文本
    "search_case_sensitive": false,      // 查找是否区分大小写
    "search_whole_word": false,          // 是否全词匹配
    "search_regex": false,               // 是否正则查找
    "highlight_all": true,               // 是否高亮全部命中
    "current_match_index": -1,           // 当前命中索引; -1 表示无

    // 撤销/重做与命令
    "undo_redo": true,                   // 是否启用撤销/重做
    "command_palette": false,            // 是否启用命令面板
    "keybindings": "Default",            // 键位方案 ID(注册表键, 内置值 PascalCase): Default | Vim | Emacs | 自定义注册的方案名

    // 事件
    "on_ready": "handler_id",            // 文档加载/排版就绪事件
    "on_change": "handler_id",           // 文本变化事件
    "on_cursor_change": "handler_id",    // 光标/选区变化事件
    "on_selection_change": "handler_id", // 选区变化事件
    "on_scroll": "handler_id",           // 滚动事件
    "on_save": "handler_id",             // 保存事件
    "on_undo": "handler_id",             // 撤销事件
    "on_redo": "handler_id",             // 重做事件
    "on_search_result": "handler_id",    // 查找结果更新事件
    "on_error": "handler_id"             // 文档加载/保存错误事件
}
```

### 加载与校验规则

解析流程: JSONC 剥离注释 → 严格 JSON 解析 → 语义校验 → 构建控件树. 校验规则汇总:

1. **版本**: 顶层 `version` 缺失视为 1; 高于解析器支持的版本 → 加载失败并提示升级; 低于当前版本的旧文件按旧规则尽力兼容.
2. **未知字段**: 一律忽略(向前兼容, 为将来扩展预留; 不因加字段而破坏旧文件).
3. **未知 `type`/枚举值/slot 与父容器不匹配 → 加载失败**(fail fast), 错误信息带文件路径、键路径与行号; 不做"忽略未知控件"的静默降级(UI 静默缺一块比报错更难排查).
4. **数值域校验**: 颜色分量 0–255; 锚点/pivot 建议 [0,1](越界仅告警, 锚点越界是合法用法); `min < max`; `step >= 0`; `span >= 1`; `msaa ∈ {0,2,4,8}`; GridSlot 不得越界/重叠; zorder 为整数.
5. **引用完整性**: `name` 建议窗口内唯一(重复时告警, 运行时查找返回首个); 注册表键类字符串(处理器/模板/主题/字体/语言)在加载期**不强制**存在性检查 —— 允许运行时再注册, 但缺失时运行时回调会得到明确错误日志.
6. **写回**: 运行时修改控件状态后由 API 序列化, 输出严格 JSON; 原文件中的注释会丢失, 键序不保证保留 —— 因此设计期文件应视为"源", 运行时不回写.

### 修订记录与已知缺口

本次修订(检查发现的冲突、错误与遗漏):

1. **命名规则固化**: 键名统一 snake_case(`font-color`→`font_color`、`rollback-font`→`rollback_font`、`wordwrap`→`word_wrap`、`render-transform`→`render_transform`); 判别值与枚举值一律 PascalCase(如 `"border"`→`"Border"`), 并新增"命名与类型映射规则"与集中枚举表.
2. **示例 JSON 语法错误**: 未加引号的键(TextBlock 颜色、LinearPanel/Grid 的 type、ScrollSlot 的 slot)、缺失逗号(Image/VideoView 的 type 后)、多余尾逗号(Hyperlink/Button)、分号(TextBlock text 后)全部修正.
3. **slot 显式判别**: slot 增加 `type` 字段并给出父容器兼容表; 删除与 LeafSlot 完全重复的 ScrollSlot; 补齐缺失的 ScrollBox 控件.
4. **冲突消解**: ComboBox `selected` 单值/数组二义 → 统一数组; Grid 的 rows/columns 与 auto_rows/auto_columns 双轨 → 行/列定义数组; TileView `auto_columns` 与 `columns=0` 重复 → 删除前者; TextBlock `editable` 与 TextInput 重叠 → 删除; TextInput `password` 与 `input_type=Password` 重叠 → 删除; TextBlock `overflow=wrap` 与 `word_wrap` 重叠 → 删除; CanvasSlot `alignment` 与 `pivot` 重复 → 统一 `pivot`; `auto_size` 与拉伸预设冲突 → 并入 `size=0` 语义; `owned_default_position.z` 与"永远在持有者上方"矛盾 → 删除 z; HorizontalBox/VerticalBox 的 `align` 默认不一致 → 统一 `Stretch`; Viewport `render_target` 枚举/自由串混用 → 拆为 `render_target_mode`+`render_target`; FlexBox 被引用但未定义 → 由 LinearPanel 承担; 对齐枚举三套取值(start/end vs top/bottom vs justify)撞名 → 统一为共享 HAlign/VAlign + 子集.
5. **遗漏补齐**: 文档根 `version`; 窗口 `title`/`position`/`min_size`/`max_size`/`events`; 控件公共属性补齐 `tab_order` 并给出 `render_transform` 完整定义; Image `on_load`/`on_error`; Slider `on_commit`; ListView `on_selection_change`; TreeView 节点级 `expanded`; ListView/TileView 的模板与数据绑定规则; ScrollBox; 加载与校验规则章节.
6. **表述修正**: `children_layout` 注释中 TilingVertical 误写"水平延伸"→"垂直延伸"、"换行"→"换列"; schema `children`/`owned` 改名 `child_windows`/`owned_windows`(与控件 `children` 区分); 公共属性引用里的 `cropped` → `allow_clip`; `hander_name` 拼写 → `handler_id`; `always_on_top` 注释修正; `min -> maxx` 表头修正; EditorView `selection` 空对象歧义 → 明确 `null`.

已知缺口(待后续版本, 不在本次范围):

- **常用控件未定义**: Separator、MenuBar/MenuItem、Toolbar、Tooltip、TabPanel/TabItem、ColorPicker、SpinBox、WrapPanel、日期/时间选择器、Popup/ContextMenu(目前仅有 TextView 的右键菜单开关).
- **样式/主题系统**: 颜色与字体在每个控件上重复声明, 无 style 引用/样式表/继承机制; 建议后续引入 `"style"` 引用 + 主题表, 主题 ID 沿用注册表键规则.
- **数据绑定仅覆盖简单占位符**: 无表达式、条件、循环; ListView/TileView/TreeView 的运行时数据源协议待定义.
- **无 collapsed 语义**: `visible=false` 仍占布局空间; 无动画/过渡系统.
- **保留模式与即时模式的共存方式(已裁决, 见文首合并说明)**: 本部分(Merak)为声明式保留模式 —— JSON 解析为控件树, 每帧由控件树产出 DrawList 交给 Part A §6 的渲染管线; View 的复杂交互(文本光标、画布缩放、播放控制)仍按架构约定用即时模式自绘叠加层, 二者经同一 DrawList 出口合成.
- **拖放、剪贴板、IME 细节、右键菜单**等交互事件未在 JSON 层定义, 由代码 API 提供.

---

# Part D · Merak 反射实现方案（comptime 反射 + 运行时查表）

> 本部分为新增内容, 落地 Part C "命名与类型映射规则"里"通过反射生成类与枚举成员"的机制.
> 配套代码(通用反射层与 Merak 注册表层, 含演示与测试):
> [src/infra/reflect.zig](../src/infra/reflect.zig)、[src/infra/registry.zig](../src/infra/registry.zig)
>
> 运行方式(需要 zig 0.17.x): `zig test src/infra/reflect.zig` · `zig test src/infra/registry.zig` · `zig run src/infra/registry.zig`(演示解析示例窗口)

## D1 目标与约束

Part C 对反射机制提出的运行时需求:

1. 按字符串**创建类型**: `"type": "TextBlock"` → 一个 TextBlock 实例; `slot.type`、`background.type` 同样按域创建;
2. 按字符串**创建枚举成员**: `"layout": "StretchAll"` → `CanvasPreset.StretchAll`;
3. **运行时检查信息**: 遍历字段元数据、按名字读取/写入字段值(数据绑定 `${field.path}`、属性面板、序列化、调试都需要);
4. 校验 fail-fast, 错误信息带**合法值清单**(未知类型列出注册表全部名字, 非法枚举值列出全部成员).

Zig 的现实: **没有 Java/C# 式运行时反射**(没有全局运行时类型表, 不能拿字符串找构造器). 但有 **comptime 反射**: 编译期能枚举类型的全部字段与枚举成员, 并据此**生成代码与静态表**. 因此本方案的本质是:

> **comptime 反射在编译期生成"名字 → 元数据/创建函数"的静态表, 运行时只做查表.**

运行时能做什么、不能做什么:

| 能力 | 运行时? | 机制 |
|---|---|---|
| 字符串 → 类型条目(名字/大小/对齐/字段表) | ✅ | 注册表二分查找 |
| 字符串 → 创建实例 + 填充字段 | ✅ | 条目里的 create_fn/parse_fn(comptime 生成) |
| 字符串 → 枚举成员(双向) | ✅ | EnumTable 二分查找 / @tagName |
| 按名字读/写字段值 | ✅ | Reflected(T).getField/setField(inline for 展开) |
| 遍历字段元数据(名字/类型/默认值/合法枚举值) | ✅ | comptime 生成的 FieldMeta 数组 |
| 运行时定义新类型 | ❌ | 新控件必须随内核编译(对 Merak 无害: 控件集本来就在内核里) |
| 任意调用任意函数 | ❌ | 只经预生成的函数指针(类型安全, 无字符串 → 任意代码路径) |

## D2 三层结构

```zig
// 1. 枚举反射 —— 名字↔值 双向表(成员名 PascalCase 由编译期断言强制)
pub fn EnumTable(comptime E: type) type;   // entries/names/fromName/parse/nameOf

// 2. 结构体反射 —— 字段元数据 + 按名字取/设/解析
pub fn Reflected(comptime T: type) type;   // name/fields/getField/setField/parse

// 3. 类型注册表 —— 字符串 → 类型条目 → 创建实例
pub fn TypeRegistry(comptime types: []const type) type; // entries/lookup/create/parseAndCreate
```

- **`EnumTable(E)`**: 编译期读出 `@typeInfo(E).Enum.fields` 的全部 `{名字, 值}`, 按名字排序成静态表(非连续枚举值也正确); 运行时 `fromName` 二分查找, `parse` 严格解析(未知名字报 `InvalidEnum`, 调用点附 `names` 清单).
- **`Reflected(T)`**: 为 T 生成 `fields: []const FieldMeta`(name / kind / type_name / offset / 默认值快照 / 枚举合法值清单); `getField`/`setField` 用 `inline for` 把运行时名字与编译期字段逐一比对展开; `parse` 逐键解析对象, 缺键保持 struct 默认值, 未知键报 `UnknownField`(严格模式), `"type"` 作为保留判别键跳过.
- **`TypeRegistry(types)`**: 每个 T 的条目 = 名字 + 大小/对齐 + 字段表 + `create_fn`(分配 + 默认初始化)/ `parse_fn` / `destroy_fn`(先调可选的 `deinit` 钩子再释放). `parseAndCreate` 读 `"type"` 判别键 → 查表 → 创建 → 填充, 一步完成"字符串 → 实例".

## D3 名称契约由编译器保证

Part C 的规则"判别值必须与类型名逐字符一致、不允许别名映射表", 在这里**不是纪律而是构造**:

1. **注册名从 `@typeName(T)` 派生**(去掉模块前缀): 名字永远等于类型名, 没有第二处可写错的地方;
2. **PascalCase 编译期断言**: `Reflected` 与 `EnumTable` 里 `comptime` 检查名字是否 `^[A-Z][A-Za-z0-9]*$`, 违规直接 `@compileError` —— 定义 `text_block` 类型的瞬间, 编译就失败;
3. **联合成员名 == 类型名 == JSON 字符串**: `WidgetTag = enum { TextBlock, ... }` 与 `Widget = union(WidgetTag) { TextBlock: TextBlock, ... }` 让判别 tag 与注册表共享同一套名字, 解析出的实例 `@tagName` 回写时自然正确;
4. **枚举成员名 == JSON 枚举值**: `HAlign = enum { Start, Center, ... }` 的成员名即 JSON 里的 `"Start"`; 要支持新值就加成员, 字符串表自动更新.

## D4 解析管线（字符串 → 实例）

```
JSONC 源 → 剥离注释 → 严格 JSON 解析 → 借用转换为 refl.Value(不拷贝)
  └─ parseWindow(v)
       ├─ v.get("schema") → Reflected(Schema).parse        (通用路径: 标量/枚举/[2]i32 数组)
       └─ v.get("root")   → WidgetRegistry.parseAndCreate  (控件域)
            ├─ 读 "type" → lookup("HorizontalBox")          (二分查找, 未命中 → UnknownType)
            ├─ create_fn: 分配 + 默认初始化
            ├─ parse_fn: 逐键转换
            │    ├─ "type"          跳过(保留判别键)
            │    ├─ 匹配字段        convert(): bool/int/float/string/enum/struct/optional/数组
            │    ├─ manual 字段     跳过, 留给 parseSpecial
            │    └─ 未匹配          严格模式 → UnknownField
            └─ parseSpecial 钩子: children → 递归 parseAndCreate
  └─ slot: parseSlotFor(ctx, parent, v)
       ├─ "type" → EnumTable(SlotTag).parse → tag        (槽成员名 == 类型名, 契约复用)
       ├─ slotParentAllows(parent, tag)?                   (Part C 兼容表; 不匹配 → SlotMismatch)
       └─ SlotRegistry.parseAndCreate → 包装进 Slot 联合
```

错误契约(全部 fail-fast, 调用点补上下文):

| 错误 | 触发 |
|---|---|
| `UnknownType` | 注册表无此名字(附 `registry.names` 清单) |
| `InvalidEnum` | 字符串不是枚举成员(附 `EnumTable.names` 清单) |
| `UnknownField` | 严格模式下出现未声明键(拼错的键立刻暴露) |
| `TypeMismatch` | Value 形态与字段类型不符 |
| `ArrayLengthMismatch` | 定长数组(`size: [2]i32` 等)长度不符 |
| `SlotMismatch` | slot 类型与父容器不兼容 |

## D5 通用解析路径与 manual 字段边界

通用路径覆盖: `bool` / 整数 / 浮点 / 字符串(借用源缓冲) / 枚举(EnumTable) / 纯数据嵌套结构体(Rgba、Insets 递归) / optional(含 `null`) / 定长数组(`[2]f32`、`[2]i32`).

**manual 字段**(切片、联合、函数指针等)不进通用路径, 由类型的 `parseSpecial` 钩子处理: `children`、`options`、`nodes`、`items`(需要分配 + 注册表递归)、`slot`、`background`、任意所有权指针. 每个控件类型的约定:

| 约定 | 作用 |
|---|---|
| 全部字段带默认值(可 `T{}`) | create_fn 的默认实例是合法状态 |
| `pub fn parseSpecial(ctx, self, v)` | manual 字段解析(缺省可不声明) |
| `pub fn deinit(ctx, self)` | 销毁前释放自持内存(缺省可不声明) |

## D6 扩展新控件的步骤(两步)

1. 定义 struct: 字段带默认值, 枚举字段用 PascalCase 枚举类型, manual 字段写 `parseSpecial`/`deinit`;
2. 把它加进对应域的 `TypeRegistry(&.{...})` 列表与 `Widget` 联合.

编译器自动完成其余全部: 名字派生、字段元数据表、create/parse/destroy 函数生成、PascalCase 断言、枚举字符串表. 无反射框架的第三方扩展点, 新增控件 = 一次内核编译.

## D7 运行时能力边界与注意事项

- **数值边界**: `Value.int` 为 `i64`; `u64` 位掩码(如 `culling_mask: 4294967295`)解析可用, 但 `getField` 对超过 i64 的值返回 null(读时用类型化接口);
- **字符串所有权**: 解析为**借用源缓冲**(与 architecture Part A 的"调用方分配"精神一致), 控件树生命周期不得长于 JSON 源缓冲; 需要脱离源存活时在 parseSpecial 里 `dupe`;
- **std.json 适配**: 0.17 的 `std.json` API 以当时标准库为准(Part A §14 事实清单), 适配层只做"`std.json.Value` → `refl.Value`"的借用转换, 反射层与注册表层零改动;
- **getField 边界**: 数组与 optional 复合类型返回 null(数据绑定当前只承诺标量/枚举/嵌套结构体视图, 见 Part C 已知缺口);
- **已在 Zig 0.17.1 实机验证**: `zig test src/infra/reflect.zig` 5/5 通过, `zig test src/infra/registry.zig` 11/11 通过(含反射层全部测试), `zig run src/infra/registry.zig` 演示正常; SDL 封装五个模块(`sdl/window/gpu/events/audio`)全部通过编译检查(完整 `zig build` 需先按 build.zig 注释产出 `build/sdl/libSDL3.dll.a`)。0.17 反射 API 要点与踩坑记录: `@typeInfo` 返回 `std.lang.Type`, 标签为小写/引号形式(`.@"struct"`/`.@"enum"`), `std.meta.fields` 已移除 → 用 `field_names`/`field_types`/`field_attrs` 三平行数组; `align` 是关键字不能做字段名; 函数参数不得与容器内声明同名(遮蔽报错); tagged union 与结构体布局不同, 严禁把具体结构体指针 `ptrCast` 成联合指针(必须按值拷贝进联合, 见 registry.zig 的 parseWidget);

## D8 与 Part C 校验规则的对应

| Part C "加载与校验规则" | 代码落点 |
|---|---|
| 未知 `type`/枚举值/slot 不匹配 → 加载失败 | `TypeRegistry.parseAndCreate` / `EnumTable.parse` / `slotParentAllows` |
| 未知字段忽略(向前兼容) | `ParseCtx.strict = false`(默认为严格, 与"拼错键立刻报错"一致) |
| 数值域校验(min<max、span≥1、msaa∈{0,2,4,8}…) | 控件类型的 `parseSpecial`(跨字段约束无法由单字段转换表达) |
| 顶层 `version` 校验 | `parseWindow` 调用方先行(演示未含, 生产解析器加) |
| `name` 窗口内唯一 | Window 层构建后校验(不在单控件域) |
| PascalCase 契约 | `Reflected`/`EnumTable` 的 `@compileError` 断言(编译期) |
| 写回严格 JSON | 序列化经 `getField` 反向遍历字段表输出(不在本演示范围) |

---

# Part E · Generic 平台抽象层设计（RHI / Event / Time / Window）

> **状态: 已实现并通过 zig 0.17.1 验证**(验证矩阵见 E10)。
> 代码: `src/generic/`(接口 + sdl/headless 两后端)、`src/platform.zig`(聚合点)、`build.zig`(`-Dbackend` 注入)、`src/main.zig`(组合根接入)。

## E1 定位与目标

`generic/` = **平台抽象层**:渲染器与 UI 框架只依赖 generic 接口,**不 import 任何后端**;原生句柄(`SDL_Window*` 等)不越过本层(Part B 评审 2.1)。后端两个:`sdl`(生产)、`headless`(测试, 无 GPU)。依据: Part A §2.1 依赖规则、§6.7 平台适配层。

## E2 后端分派: comptime 静态, 拒绝运行时 vtable

一个构建只带一个后端 → build 选项 `-Dbackend=sdl|headless` 决定模块别名 `"backend"` 的注入目标。零运行时开销; "接口即约定" —— generic 文件里是共享类型 + 签名文档, 后端实现同名同签名类型, 经 `platform.zig` 再导出。不引入函数指针表。

## E3 目录结构(实现后)

```
src/
├── infra/             # 基础库(平台无关): reflect.zig / registry.zig
├── generic/           # 平台抽象层
│   ├── generic.zig    # "generic" 模块聚合根(后端引用共享类型的唯一入口)
│   ├── time.zig       # Instant / Duration / FixedStep + Clock 契约
│   ├── event.zig      # InputEvent union + EventPump 契约
│   ├── window.zig     # Size / WindowFlags + Window 契约
│   ├── rhi.zig        # 句柄 / 枚举 / 描述符 + Rhi/Cmd/Pass 契约
│   ├── sdl/           # SDL3 后端
│   │   ├── sdl.zig    # 后端聚合: Clock/EventPump/Window/Rhi + init/quit
│   │   ├── bindings.zig / bindings.h   # translate-c 原始绑定(勿手改)
│   │   ├── gpu.zig    # SDL_GPU 薄封装(被 rhi.zig 使用)
│   │   ├── time.zig / events.zig / window.zig / rhi.zig   # 契约实现
│   │   └── audio.zig  # 音频(暂不抽象, 后端直用)
│   └── headless/      # null 后端(测试): 时钟拨动 / 事件注入 / 操作记录
├── platform.zig       # 组合点(属主模块): backend+generic 双别名注入, 再导出四接口 + 生命周期封装
├── app.zig            # Application 组合根(阶段 0): 窗口/RHI/事件泵/时钟/路由 + 主循环; 只依赖 platform
├── renderer/          # 渲染层预留(空): DrawList/TexturePool/FramePlan 的家, 依赖 generic 不依赖 UI
├── merak/             # UI 系统(当前为空, 待 MerakUI 控件落地)
└── main.zig           # 组合根: 只经 platform; 允许触碰 backend 的 init/quit
```

**为什么 `platform.zig` 在 `src/` 顶层而不在 `generic/` 下**: Zig 0.17 规定**一个文件只属于一个模块**;`generic/` 目录整体属于 `"generic"` 模块, 而 platform.zig 需要同时引用 `"backend"` 与 `"generic"` 两个别名 → 它必须待在主模块(`src/`)里做组合点。同理, 后端文件引用共享类型统一用 `@import("generic").xxx` 别名, 不用相对路径(相对路径会越过后端模块根)。

## E4–E8 各抽象边界(要点)

- **Time**: 契约 `Clock.now() Instant`(单调纳秒)+ `Clock.ticks() u64`;共享逻辑 `FixedStep` 固定步进累加器(帧时间可变、逻辑定步、防死亡螺旋)放 generic, 与后端无关;SDL 实现用 `SDL_GetPerformanceCounter`(u128 中间量防溢出)。
- **Event**: 契约 = Part A §6.7 的 `InputEvent` union + `EventPump.poll`;SDL 后端的指针借用字段(`ime_commit`/`file_drop`)由后端内部缓冲保证生命周期(有效期到下次 poll);一个 `SDL_EVENT_TEXT_INPUT` 拆为 `text_input`(首码点)+ `ime_commit`(整串)经 pending 队列发出;drop 数据按 SDL3 规则由调用方 `SDL_free`。
- **Window**: `create/destroy/sizeInPixels/sizeInPoints/displayScale/setTitle/getTitle`, 创建标志经 `WindowFlags` 结构体映射;`SDL_Window*` 不外泄。
- **RHI**: **完整单后端 RHI**(2026-12 按 pictor Rhi.h 蓝本升级)。句柄 `{index, generation}` 防 ABA(index 0 恒无效, release 后 generation+1, 与 Part A §6.4 TexturePool 语义一致);swapchain 以 `ColorTarget.swapchain` 变体表达, 渲染器拿不到裸纹理指针。面: 格式全集(62 项, 含 BC/ASTC 预留/sRGB/深度模板 + isDepth/isStencil/isCompressed/blockSize)、顶点格式 31 项、完整 Sampler/Pipeline 状态描述(混合分量/模板前后脸/图元/光栅/深度偏置/多重采样)、呈现模式(Immediate/Mailbox/VSync)+ SwapchainComposition + Supports 查询、Fence 同步(waitIdle/submitFenced/waitFences)、`Capabilities` 能力报告(蓝本 Rhi.h BackendCapabilities 模型)。**裁剪**(SDL_GPU 内建, 不重复实现, 各条目在代码注释写明): 显式 barrier(pass 自动同步)、BindGroup/DescriptorSet(槽位直绑)、多队列(单队列折叠)、时间线信号量(用 Fence)、RenderPass/Framebuffer 对象(动态渲染)。**预留**(能力门控): 查询池/DeviceLimits 结构/ClampToBorder/LogicOp/采样着色/光追/网格着色器(SDL 3.4.22 无)。泄漏点显式化: `ShaderBinary.format`(DXIL/SPIRV/MSL 三产物)、transfer buffer 映射单帧有效、Frame/Cmd 仅 UI 线程(Part A §2.2)。v1 不含深度目标(2D UI 用不到, 3D 离屏 pass 阶段 5 再补)。
- **Audio**: v1 不抽象 —— `SDL_AudioStream` 已跨平台跨线程(Part A §3.6 依赖此性质), 薄封装后端直用。

## E9 模块图与依赖方向

```
main(组合根) ──► platform.zig ──► backend(sdl | headless) ──► generic
                     │                                            │
                     └────────────► generic(time/event/window/rhi) │
renderer(预留) ──► generic(RHI/Clock) + infra                       │
merak(预留)   ──► generic(Event/Time/Window) + infra                │
backend/sdl   ──► bindings.zig(SDL3) + gpu.zig                     ▼
                                                        (无环; 所有箭头向下)
```

- **renderer 绝不依赖 merak**(渲染器是 UI 系统的底层出口; Part E 讨论的结论);
- `main.zig` 是唯一允许触碰 `backend.c` 常量的地方(组合根特例, Part B 评审 3 问题 2)。

## E10 验收标准与验证矩阵(zig 0.17.1 实测)

| 验收 | 结果 |
|---|---|
| 渲染器/UI 框架代码 0 处直接 SDL import | ✅ 唯一例外是组合根 main.zig 的 `backend.c` 常量(声明为特例) |
| `zig build -Dbackend=headless` 完整构建 + `--smoke 3` 运行 | ✅ 输出 "GPU driver: headless / done: 3 frames" |
| 各模块 `zig test` 编译通过 | ✅ generic/time 1/1 测试通过; sdl 全部模块、headless、main.zig(双后端注入)编译通过 |
| infra 回归 | ✅ reflect 5/5、registry 11/11 |
| `zig build`(sdl 默认) | ✅ 完整构建 + 真实渲染运行: `zig build run -- --smoke 60` → "SDL versionnum 3004022 · GPU driver: metal · done: 60 frames (12.02 ms/frame)"(经 GenericWindow 描述符创建 + WindowRouter 事件路由) |

## E11 明确不做

完整**多后端** RHI(bgfx 级, 并行实现 Vulkan/D3D12/DX11/GL/Metal 后端)、运行时 vtable / 动态后端加载、audio 抽象、fs/thread/math 抽象(归 infra)、DrawList/TexturePool/FramePlan(归 renderer 层, 后续)。

## E12 实施踩坑记录(0.17 实测)

0. **SDL 依赖管理**: `external/SDL` 为 git 子模块(见仓库 `.gitmodules`, pin 到 release-3.4.22; 初始提交登记的 pin 在上游不可达, 已重 pin)。macOS 构建: `cmake -S external/SDL -B build/sdl -DCMAKE_BUILD_TYPE=Release -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF -DSDL_SHARED=ON -DSDL_STATIC=OFF -DSDL_FRAMEWORK=OFF -DSDL_INSTALL=OFF && cmake --build build/sdl -j` → `libSDL3.dylib`(install name `@rpath/libSDL3.0.dylib`)。build.zig 按平台分支: Windows 链 `libSDL3.dll.a` + 安装 `SDL3.dll`;macOS/Linux 链 `libSDL3.dylib` + `addRPath("build/sdl")`。着色器格式按平台: Windows=DXIL|SPIRV, 其余=METALLIB|SPIRV(否则 macOS 上 `SDL_CreateGPUDevice` 报 "No supported SDL_GPU backend found")。bindings.zig 由 `zig translate-c -I external/SDL/include -target aarch64-macos src/generic/sdl/bindings.h` 从 3.4.22 头文件重新生成(旧绑定是 Windows 目标的 3.5.3 dev 快照, 顶部带 mingw CRT 垃圾; 新绑定 13860 行, 干净)。
1. `**`(数组重复)已在 0.17 移除 → 用 `@splat`(`[N]?*T = @splat(null)`);
2. 一文件一模块: 后端模块根是 `sdl/`, 相对路径 `../time.zig` 越界 → 增加 `generic.zig` 聚合模块 + `@import("generic").xxx` 别名;`platform.zig` 因此移到 `src/` 顶层;
3. `std.ArrayListUnmanaged` 0.17 新增 `pointer_stability` 字段, `{}` 初始化非法 → 用 `.empty`;
4. 语句开头的结构体字面量方法调用须加括号(`(X{ .ptr = p }).end()`);
5. `@intCast` 需已知结果类型, 比较表达式里要给 `@as(u32, ...)`;
6. `-M` 命令行模块: 第一个 `-M` 是主模块, `--dep` 作用于其后的 `-M`(独立测试命令见各文件注释);
7. 3.4.22 绑定里 `SDL_MouseWheelDirection` 是 c_uint 别名而非枚举, 不能 `@intFromEnum`;
8. 后端原始绑定保持私有, 组合根需要的最小常量面(如 SCANCODE_ESCAPE)由后端显式导出;
9. RHI 升级踩坑: `{}` 是 void 不是空结构体字面量(必须 `.{ }`);切片字段默认值必须 `&.{}` 或 `""`;`Size` 等值类型字段要给默认值否则 `.{}` 报"missing struct field";SDL 3.4.22 的 `SDL_CommonEvent` **没有** windowID, 取窗口 id 必须按事件类型从 `ev.key/ev.motion/ev.window/...` 各自成员读;0.17 对未使用函数参数报错(冗余参数应删除而非 `_ = x` 保留, 否则报"pointless discard")。

## E13 窗口契约与事件路由(2026-12 补充)

`generic/window.zig` 完整化(用户蓝图 + 补全):

- **GenericWindow 描述符**: `id/title/pos/size/min_size/max_size/zorder/children_layout/flags(EnumSet(EWindowFlags))/children/owned(结构递归)/child_default_position/owned_default_position/events` —— Part C schema 的 Zig 形态;后端契约: `create(desc) → Window` + `destroy/id/sizeInPixels/sizeInPoints/displayScale/setTitle/getTitle`(原生句柄不外泄)。
- **WindowEvents 事件回调**: `userdata + on_open/on_close(返回 false 阻止关闭)/on_focus/on_resize/on_move/on_drop_file`, 与 Part C schema 的 `events` 键一一对应;JSON 层 handler_id → 本结构由 Merak 层装配。
- **WindowRouter 事件路由**: 后端事件按 `InputEvent.window` 直投对应窗口;焦点唯一(setFocused);关闭请求经显式 `requestClose(id)` 走 on_close 否决;输入类事件(键鼠/文本)不消费(应用层 InputRouter 负责, Part A §6.6)。
- **InputEvent 扩展**: 除 quit 外全部事件携带 `window: u64`(后端原生窗口 id);新增 `close_requested { window }`(与全局 quit 区分, 关闭可被否决);SDL 后端逐事件填 SDL windowID。
- **命名提醒**: `EWindowFlags` 成员为 snake_case(`is_*`), 与 Part C "枚举值 PascalCase"反射契约不一致 —— 该枚举只作窗口标志位集合, 不进 infra 反射注册表; 若将来需经 `EnumTable` 注册, 先统一命名。

## E14 窗口管理器与 JSON 驱动(2026-12 补充)

窗口与控件**全部经 JSON 加载**(design.md Part C 格式), 由窗口管理器统一管理:

- `infra/json.zig` —— 极简 JSON 解析器(基础库): 源文本借用、零拷贝字符串(含转义时 arena 解码副本)、产出 `refl.Value`; 不支持注释(JSONC 需先剥离)。
- `merak/widget_tree.zig` —— Merak 控件树: `load(Value)` 经 infra 注册表反射创建根控件; `tick` 递归整树(容器递归子控件, 叶子预留动画/布局挂点); `count` 统计; `deinit` 递归释放容器自持切片。
- `application/window_manager.zig` —— **WindowManager**: `createFromJson`(schema → GenericWindow: 13 个布尔键合并进 EnumSet、children_layout 经 EnumTable 解析; root → 控件树)、`destroyWindow`/`destroyAll`、`tickAll`(逐窗口 tick 控件树)、`route`/`requestClose`(转发 WindowRouter)、`widgetCount`; RHI 设备借用(App 拥有), 新窗口创建时 claim。布尔键按 **Part C schema 默认值播种**(minimizable/maximizable/resizable/closable/focusable/active/visible/decorated 缺省 true, 先插入, JSON 显式 false 才移除)——否则未写 `visible` 的窗口会被误建为隐藏。
- `application/app.zig` —— App 组合根: 内嵌演示窗口 JSON(静态文本, 解析借用), 主循环 = 事件 → 路由 → 固定步进 → `tickAll` → **逐窗口** beginFrame/render/submit; 最后一个窗口关闭即退出。
- 验证: sdl 后端 `window loaded from json: id=3, windows=1, widgets=3`, 60 帧 10.78ms/帧; headless 同链路 0ms。

## E15 asset/ui/open.json 调试通全流程(2026-12 补充)

以真实文件 `asset/ui/open.json`(CanvasPanel + Image + TextBlock + VerticalBox + 3×Button, 7 控件, 全部带 slot)打通链路, 过程中补齐:

- **slot 支持**(控件公共属性): registry 的 slot 结构体重做对齐 Part C JSON —— `CanvasSlot{anchors: Anchors{min,max}, position, size, pivot, rotation, zorder, offsets: Offsets{start,end}, layout: CanvasPreset}`; 每个控件增加 `slot: ?Slot = null` 字段 + `parseSpecial` 经 `Slot.parseFromJson`(按 slot 的 "type" 判别键查 SlotRegistry 创建)装配;
- **VerticalBox 控件**: `spacing/justify(Justify)/@"align"(Align)/children/slot`(align 是 Zig 关键字, 引号标识符 `@"align"` 保持字段名与 JSON 键一致);
- **文件加载**: App 经 `std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1MB))`(0.17 已移除 `std.fs.cwd`)读入并持有文件缓冲(解析字符串借用它, 释放顺序: 窗口树 → 文件缓冲 → 设备); `--ui <path>` 参数, 默认 `asset/ui/open.json`;
- **反射层修复**: `kindOf` 中 optional 的子类型为 manual(如 `?Slot` 的联合)时整体视为 manual, 避免 convert 递归进 union 报 UnsupportedKind。
- 验证: `zig build run -- --smoke 60` → `window loaded from json: id=3, windows=1, widgets=7`, 60 帧 18.47ms/帧; headless 同链路 0ms; 全量回归(json 7/7、reflect 5/5、registry 11/11、time 1/1)通过。
- **运行目录**: `zig build run` 的 cwd 默认不是项目根 → build.zig 加 `run.setCwd(b.path("."))` 并把 `asset/` 安装到产物旁(`zig-out/bin/asset/`); 直接运行 exe 需在含 `asset/` 的目录执行或传绝对路径。

## E16 UI 渲染管线落地(2026-12 补充, 复刻 asset/ui/open.json 界面)

此前 renderFrame 只有清屏; 本轮落地了真正的 2D UI 渲染管线(全部经 generic RHI + SDL_GPU):

**新增模块**
- `infra/png.zig`: 极简 PNG 解码器(8-bit RGB/RGBA, 非隔行; zlib 经 `std.compress.flate.Decompress`, 原地反滤波)。
- `infra/font.zig` + `infra/freetype_bindings.zig`: FreeType 封装(translate-c 生成绑定); 系统字体候选 `Hiragino Sans GB.ttc`(face0=W3, face2=W6)→ STHeiti/Noto/DejaVu; `renderText` 输出白色字形 + 覆盖率 alpha 的 RGBA 位图。
- `renderer/ui_renderer.zig`: 布局 + 绘制列表 + 纹理缓存 + RHI 提交; 单管线(纹理 × 顶点色), 四个顶点属性(float2 pos NDC / float2 uv / ubyte4_norm color); MSL 源码着色器(SDL_GPU_SHADERFORMAT_MSL); 顶点缓冲经 transfer buffer 每帧上传; 纹理首次出现时排队上传; 圆角矩形与文件夹图标由 CPU SDF 生成并缓存; 命中测试(按钮 on_click → handler id)。

**控件数据模型扩展**(open.json 用来描述界面):
- TextBlock: `background_color`(空文本 + 背景色可作分隔线)、`font_weight`(>=600 取粗体 face);
- Button: `background_color/text_color/font_size/font_weight/corner_radius/padding/min_width/min_height/icon_size`, 图标名 "folder" 画文件夹;
- CanvasPanel: `background_top/background_bottom` 垂直渐变背景(天空);
- Image: `white_transparent`(近白像素镂空, 让背景渐变透出)、`fit_anchor`(Cover/Contain 溢出对齐, [0,0]=左上);
- HorizontalBox 对齐 Part C: `justify: Justify` + `@"align": Align`; CanvasSlot 增加解析期标记 `anchors_explicit/pivot_explicit`(JSON 显式值优先于 layout 预设)。
- 布局实现: CanvasSlot(预设锚点/枢轴表、拉伸轴/点锚定轴、size/offsets/position/pivot)、VerticalBox/HorizontalBox(flex_grow/flex_basis、justify Start/Center/End/SpaceBetween/SpaceAround、align/align_self Start/Center/End/Stretch、margin)、intrinsic 测量(文本/图片/按钮内容/容器)。
- 窗口控制: Borderless(decorated=false) + 自绘标题栏; 按钮 handler id → 内置动作(OnMinimize/OnMaximize/OnRestore/OnClose/OnOpenDirectory/OnOpenFile/OnRecent); Window 契约新增 `minimize/maximize/restore`。

**open.json** 完整描述目标界面: schema(size 1920x1080, borderless, visible 等)、root CanvasPanel(天空渐变) + Image bg/bg.png(Cover, top 锚定, 白底镂空) + 标题 FileInsight + 分隔线 + 顶部右窗控 HorizontalBox(—/□/×) + VerticalBox 三按钮(打开图录/打开文件/最近文件, folder 图标, 圆角, 半透明白底)。

**本轮修复的既有 bug**
1. `sdl/rhi.zig Pool.add` 从 0 号槽分配, 但 index 0 恒无效 → createPipeline 拿不到 shader 报 InvalidHandle; 改为从 1 号槽开始。
2. `toSdlSamples` 直接把 SampleCount 枚举值(1)强转 → `SDL_GPU_SAMPLECOUNT_1 = 0`, 实际创建了 2x MSAA 纹理(触发 Metal 上传 bytesPerRow 校验失败); 改为显式映射。
3. `PipelineOptions.sample_mask` 默认 0xFFFF 而 enable_sample_mask=false → SDL 断言 "sample_mask must be 0"; 默认改 0(generic MultisampleState 同步)。
4. `mapTransferBuffer` cycle=true(否则复用 transfer buffer 不安全); `createShader` 按 stage 传 num_samplers/num_uniform_buffers(顶点 0/0, 片段 1/0)。
5. `gpu.createGraphicsPipeline` color_write_mask 需 `@intCast` 到 u8。
6. 窗口大于显示器可用区域时收缩并居中(`SDL_GetDisplayUsableBounds` + `SDL_SetWindowSize/Position`), 否则 1920x1080 在 16" 屏上被裁掉标题/关闭按钮。

**验证**: `zig build run` 实拍屏幕截图与目标一致(标题/分隔线/窗控/三按钮/背景天空与角色画面); `zig build run -- --smoke 60` 通过(18.80ms/帧); headless 同链路 0ms; 回归 json 7/7、reflect 5/5、registry 11/11、png 编译、time 1/1。

## E17 UIRenderer 完整化: M1~M4 落地(2026-12 补充)

按"完整 UIRenderer 设计方案"四阶段全部实现, renderer 层结构:

- `renderer/font_atlas.zig` —— **字形图集**(M2): FreeType 单字形栅格化 → R8 图集(1024² 起步, 行式打包, 满时翻倍扩容, 旧 UV 不变), `(face,size,cp)` 缓存, 字重回退(主 face 无字形切另一 face); 新字形置 dirty → 每帧整图重传(1MB/帧, 仅新字形帧)。
- `renderer/image_loader.zig` —— **异步图片解码**(M3): 单工作线程 + 自旋锁队列(0.17 无条件变量, 用 `std.atomic.Mutex` + `std.Io.sleep` 轮询), 主线程每帧 drain 结果建纹理; 解码期间先画透明占位。
- `renderer/ui_renderer.zig` —— 完整重写:
  - **M1 合批 + 材质化**: 顶点加 `aux(w,h,radius,stroke)`, 圆角/描边/实心矩形在 MSL shader 内 SDF(fwidth 自适应抗锯齿), 不再按尺寸生成 CPU 圆角纹理; 连续同纹理+同裁剪命令自动合并为一个 draw; 渐变用逐顶点颜色(无 uniform)。
  - **M2 裁剪 + 九宫格**: `clip_children` 真实生效(scissor 栈, 裁剪矩形按 scale 换算像素); `Image.nine_patch`(Insets)九宫格绘制; 文本全走字形图集。
  - **M3 离屏合成 + 阴影**: `CanvasPanel.opacity<1` 整棵子树渲染到离屏纹理(color_target|sampler)再合成; `Button.shadow_radius/shadow_color/shadow_offset` 用 CPU SDF+双通道盒式模糊纹理(按尺寸缓存)实现阴影。
  - **M4 布局 + 交互**: 新增 `Grid`(columns/rows/gaps/align + GridSlot row/column/span)与 `StackPanel`(StackSlot offset/pivot/zorder 排序叠放); 文本 `word_wrap`(贪心换行, 空格优先断行)/`line_spacing`/`max_lines`/`opacity`; Button hover/pressed 交互态(`hover_background_color/pressed_background_color`, 缺省自动提亮/压暗), 命中区域带控件指针, App 在 mouse_move/button 时维护悬停/按下状态并经 `renderer.setPointer` 传入。
- **数据模型**: registry 新增 Grid/StackPanel 控件 + 上述字段; Widget 联合/注册表/解析/销毁/tick 全链路补齐; 新增解析测试(registry 12/12)。

**本轮修复的 0.17 坑**
1. `std.Thread` 无 sleep/Mutex/Condition → `std.Io.sleep(io, Duration, .awake)` + `std.atomic.Mutex`(tryLock 自旋)。
2. `x catch null` 对 struct 载荷的推断结果非 optional(对 u32 是 ?u32)——需显式 `const tb: ?T = ... catch null`。
3. `TextureUsage` 位掩码组合值需在枚举上加 `_` 尾巴(sampler|color_target)。
4. 0.17 无 `std.fs.cwd`; 文件读取统一 `std.Io.Dir.cwd().readFileAlloc(io,...)`。
5. pending 图缓存 key 与 pending_keys 共享同一内存, deinit 双 free → 只释放一次。
6. **悬垂指针 ×2(用户实测三个症状的根因)**: `FontAtlas` 存 `*FontSet` 指向 `UiRenderer.init` 的局部变量, `Loader.init` 返回结构体值但工作线程持有指向 init 局部 `self` 的指针 —— 值拷贝返回后线程/图集拿野指针(字体时灵时不灵、点击后崩溃); 修复: 图集不再存指针(每次调用传入 `&self.fonts`), Loader 改堆分配返回 `*Loader`。
7. **R8 字形图集染色错误**: R8 纹理采样是 (r,0,0,1), `t*color` 会让文字只剩红通道(白字变红字); 修复: 字形 quad 用 aux.w=-2 材质标记, shader 里 `t = float4(1,1,1,t.r)`。
8. **异步图片路径拼接缺失**: 工作线程拿到的是原始相对路径("bg/bg.png" 而非 "asset/bg/bg.png")→ FileNotFound → 背景永远透明; 修复: getImage 提交前拼 asset_root。附带修 drainImages 的 use-after-free(先 free 再哈希查找)。

**验证**: `zig build run -- --smoke 60` 18.5ms/帧; headless 同链路 0ms; 截屏像素级校验(天空渐变/按钮半透明白底/深色文字/画面内容全部存在); 回归: json 7/7、reflect 5/5、registry 12/12、png/font/time 通过。
