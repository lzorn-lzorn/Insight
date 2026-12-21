# Insight 分层设计：细化与评审

> 输入：用户草图（Viewer/Editor · PluginsManager · Application · UI Widget/SceneElement · UI Framework · UIRenderer/SceneRenderer · RDG · SDL3+SDL_GPU）、[architecture.md](architecture.md) v2.0、[design.md](design.md)（启动后先呈现打开文件视图）。
>
> 结论先行：渲染栈的切分方向是对的（控件/框架/渲染器/设备分层、UI 与场景共用设备）。主要问题不是"盒子选错了"，而是**缺三块层（文档数据、View、平台/事件）+ Application 与 PluginsManager 的位置/依赖倒置 + 渲染合成者与 RDG 职责未定义 + SceneElement 与 UI 混层 + 插件边界过窄**。

---

## 1. 对草图的解读（本文采用的假设）

1. 方框**从上到下表示依赖**：上层调用下层，箭头方向向下。
2. **Viewer / Editor** 是同一程序的两种用户工作形态（查看、编辑），不是两个可执行文件。
3. **PluginsManager** 负责格式发现、能力注册与解析器选择（草图右侧注释："注册各种格式，以及对应的解析器"）。
4. **SceneElement** 是场景侧对象（3D 视口/网格/相机这一类），与 UI Widget 并列放在渲染栈顶部。
5. **RDG** 是渲染图/Pass 调度层，位于两个 Renderer 与 SDL_GPU 之间。
6. 底部 **SDL3 + SDL_GPU** 同时提供窗口/平台与图形设备。

---

## 2. 逐层细化（按原图，不改变层次）

### 2.1 各盒子的职责与边界

| 盒子 | 拥有 / 产出 | 依赖 / 调用 | 禁止 |
|---|---|---|---|
| **Viewer** | 只读呈现：文档标签、当前 View、导航控件（缩放/滚动/播放/查找）、状态栏 | Application 的文档接口（DocApi） | 直接调插件、直接碰 GPU、写文件 |
| **Editor** | 在 Viewer 基础上启用编辑会话：文本输入、图片裁剪/缩放/调色、2D 资产操作；撤销/重做/保存/另存为 | 与 Viewer 相同的文档接口 + 编辑命令 | 同上；不得拥有另一份文档状态 |
| **PluginsManager** | 插件清单与**能力位图**（probe → capabilities）；动态库加载/卸载（`std.DynLib`，Windows 用 LoadLibraryW 薄封装）；ABI 版本/清单校验；插件生命周期、引用计数、崩溃熔断 | `abi` 包、Platform | 碰 UI/GPU；持有文档内容；直接决定 View |
| **Application** | 应用核心：主循环、窗口、事件分发、文档表、写回仲裁、撤销栈、配置、日志、插件生命周期编排 | PluginsManager、Views、UI、Renderers、Platform | 解析格式、画 UI |
| **UI Widget** | 即时模式控件（按钮/标签/滑块/面板/树/菜单/工具栏/进度条/状态栏）；每帧产出 DrawList 并返回交互结果 | UI Framework | 读文件、认识格式、持有 GPU 资源 |
| **SceneElement** | 3D 视口的保留对象：几何、材质、相机、动画状态（**建议改为 SceneViewport，见 §3-6**） | SceneRenderer、Document 数据 | 让插件直接构造；持有文档/格式逻辑 |
| **UI Framework** | 输入路由与焦点栈、命中测试、布局、文本 shaping（FontBook）、DrawList、裁剪栈；少量持久 UI 状态（焦点、滚动、折叠） | Platform events | 认识文档/格式；直接调 `SDL_GPU*` |
| **UIRenderer** | 2D 单管线（R8 字形图集、预乘 alpha、圆角 SDF、按纹理分组批次）、纹理池、每帧上传；DrawList → draw calls | FrameGraph | 决定 pass 全局顺序、读文件、认识格式 |
| **SceneRenderer** | 3D 前向管线（材质/相机）、离屏颜色+深度目标；把结果作为 TextureId 交给 UI | FrameGraph、TexturePool | 读文件、构造 UI 控件 |
| **RDG** | 每帧 Pass 列表、瞬态目标（离屏颜色/深度等）的创建/复用/释放、Pass 排序；**单 command buffer** | Renderers、SDL_GPU | 交互、格式、文档 |
| **SDL3 + SDL_GPU** | 平台（窗口、事件、IME、剪贴板、拖放、音频设备、计时器、线程）+ 图形（device、swapchain、shader/pipeline、buffer/transfer） | — | 任何 UI/文档逻辑 |

### 2.2 按原图推演：打开文件与一帧

```
启动 → Application 建窗口/GPU → 打开文件视图（design.md：先呈现此视图）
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

## 3. 这个设计的问题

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
若是两个顶层模块：文档、插件句柄、缓存重复；从查看切到编辑要重建状态。建议：一个 **Workspace**，两种模式（能力决定能否编辑），文档切换能力不重载；`design.md` 的"启动先呈现打开文件视图"是 Workspace 的无文档状态（Welcome/Open-file），用同一套 Widget 体系实现，不做特例分支。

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

## 4. 修正后的结构（建议）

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

## 5. 关键接口草图（Zig 0.17 风格，示意非最终 ABI）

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

（最终类型与 ABI 细节以 [architecture.md](architecture.md) §4 为准。）

---

## 6. 目录结构建议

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

## 7. 最小修正版（只改五处）

1. **Application 提到最上**做组合根（拥有主循环/窗口/文档/写回；调用 PluginsManager，而不是被它调用）。
2. 在 Application 与 View 之间加 **DocumentSession**（缓存/撤销/写回/失效）。
3. 加 **View 四原型层**；Viewer/Editor 变成 Workspace 的两种模式；格式插件不决定 UI。
4. 拆出 **Platform 层**（窗口/事件/IME/音频；事件上行；帧由 Application 驱动）。
5. 定义 **FrameScheduler + 固定 FramePlan**（v1 不引入通用 RDG）；**SceneElement 降为 SceneViewport**。
