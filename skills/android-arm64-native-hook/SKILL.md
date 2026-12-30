---
name: android-arm64-native-hook
description: >-
  Design, implement, audit, debug, and upgrade ARM64 native hooks in Android
  Xposed/LSPosed modules (`native_init`, `META-INF/xposed/native_init.list`,
  `NativeAPIEntries`, ART-less spawners, ELF PLT/GOT, `MADV_DONTNEED` guards,
  atomic 4-byte near-`mmap` `B`/`BL` detours, exact 16-byte pre-isolate patches,
  stripped C++/Rust `.so` hooks, and Flutter/Dart AOT `libapp.so` assembly bridges).
  Use whenever adding or fixing native `.so` hooks, resolving obfuscated ARM64
  binary contracts fail-closed, writing Dart AOT `.S` bridges (`x15`/`x22`/`x26`/
  `x27`/`x28`, TLAB allocation, `CompressedStackMaps`, RCU atomics), diagnosing
  native crashes/patch eviction/startup ANRs/OEM binary upgrades (`.gnu_debugdata`
  diffing, pattern masking, anti-bloat), bridging native hooks across libxposed
  API 102 Java hot reloads via Binder `socketpair` IPC, or building Unicorn /
  linked-ARM64 / real-device verification harnesses.
---

# Android ARM64 Native Hook 工程指南

本技能沉淀自 Android 15–17（`arm64-v8a`）与 `libxposed` API 102 / LSPosed 生产实战，面向需要零第三方 Hook 引擎依赖、长期跨 OEM 二进制升级稳定运行的原生钩子工程（覆盖剥离版 C++/Rust `.so` 与 Flutter / Dart AOT `libapp.so`）。

---

## 核心铁律（不可违背红线）

1. **严禁在生产态凭版本号、APK/SO 哈希、`.gnu_debugdata` 符号名或固定 RVA 表选型**：`.gnu_debugdata` 仅作离线预言机与差分工具。生产解析必须全段扫描且严格唯一（`count == 1`），命中所有角色后仍须继续扫完以拒绝后续重复项，严禁取 `.first()` 或静默回退。
2. **严禁在未建立 `MADV_DONTNEED` 保护前对文件映射 `.so` 写入任何代码或 GOT 补丁**：运行时（如 Flutter/OEM 引擎）对文件映射调用 `madvise(..., MADV_DONTNEED)` 会把 CoW 改写页静默刷回磁盘原字节。必须先逐槽钩住其 `.rela.plt`/`.rela.dyn` 的 `madvise`（每槽保留独立 `original` 维系多模块链），且在**写码前**注册受保护页。
3. **严禁写码时暂时剥离 `PROT_EXEC`、遗漏 `__builtin___clear_cache`，或在已改写目标字节后 `munmap` 可达桥接页**：临时加写权必须保持 `prot | PROT_WRITE`（即使恢复权限失败也不让活跃代码页失去可执行权）；非原子多指令覆写（如 16 字节 `LDR+BR+.quad`）只允许用于未启动目标隔离体/线程的 `fresh_load` 新镜像。
4. **严禁在 ART-less Spawner（如 `hyos_spawner`）或预特化进程内起后台线程、缓存否定进程名、或无界遍历 ELF 表**：所有 `PT_LOAD`/`PT_DYNAMIC`/字符串/符号遍历必须以已校验映射区间与上界为栏杆；共享库钩子在子进程中必须按实时 PID / 进程名隔离，关键互斥锁配 `pthread_atfork`。
5. **严禁在 Dart AOT 汇编桥接中直接调用 C/C++ 或 JNI、使用原生 `sp` 压栈或伪造 Dart 栈帧**：桥接只能用 Dart 栈指针 `x15` 溢出，保持 `x18–x30`/`v8–v15` 及未证明死亡的 `NZCV`；跨语言控制面只走无锁原子量或 RCU 读固定；若从汇编进入额外 Dart 调用，必须保持 `x30` 为已认证的**原始映射返回 PC**（带有真实 VM `CompressedStackMap`）。
6. **严禁破坏 Dart 年轻代 TLAB 分配与写屏障契约**：内联 bump 分配必须校验加法溢出且严格 `new_top < end`（`==` 算压力，零变异回退原逻辑）；提交后必须填满全部字节（含 padding）且不可中途插入 safepoint；跨 Dart 调用后已可能晋升的对象严禁无写屏障写入新堆指针。
7. **严禁同库多模块在未解耦“只读发现（Prepare）”与“有序写码（Patch）”前交错打补丁**：后启动的解析器会读到前序模块已写入的跳板字节并误报失配。所有针对同一 `.so` 的解析必须先在原始只读镜像上一次完成，再按既定顺序落盘补丁。
8. **严禁在模式表中漏掩码对象池 `ADD+LDR` 的低 12 位 `LDR` 偏移，或放行未解码的 `ADR`/`ADRP`**：双字对象池加载的 `ADD` 与 `LDR` 必须同步掩码 `imm12`（`0xffc003ffu`），同时保留 `< 256` B 的低槽 VM 常量精确匹配；跨版本优先收敛结构图或归一共享尾桩，拒绝靠堆积整函数模板掩盖漂移。
9. **严禁在 `dlopen` 回调主线程里反复全段扫描或于热路径做分配/锁/日志风暴**：单次库加载共享单遍 `dl_iterate_phdr` + `/proc/self/maps` 验证与瞬态序言索引（OOM/满容自动回退全扫）；热路径在原子 RMW 前放置零屏障快退，诊断日志必须限频。
10. **严禁混淆四类独立验证证据**：主机单测与变异拒绝 ≠ 已打包 APK 内剥离 `.so` 与受测未剥离 `.so` 的 `.text` SHA-256 一致 ≠ API 102 Java 热重载成功 ≠ 原生同 PID 全能力位就绪、真实界面渲染与设备状态无损。

---

## 第一步：四层 Native Hook 选型矩阵

无需引入重型第三方 Hook 框架，按目标 ABI 与改写位置优先选用最小错误面层级：

| 层级 | 机制 | 适用目标 | 关键硬前提 | 典型应用 |
| --- | --- | --- | --- | --- |
| **L1：进程内 ELF PLT/GOT** | 解析 `PT_DYNAMIC` 的 `R_AARCH64_JUMP_SLOT` + `R_AARCH64_GLOB_DAT`，原子替换指针 | C/Rust `.so` 对 libc/外部导出函数的调用 | 逐槽独立备份函数指针（防止破坏多模块 GOT 链）；先注册 GOT 页防 `MADV_DONTNEED` | `madvise` 保护盾、`setpriority` 后台线程降权 |
| **L2：框架 Inline Hook** | `NativeAPIEntries::hookFunc` / `unhookFunc` | 标准函数入口（AAPCS64 C/Rust 或已认证无内部入边的 Dart 入口） | 先启用 `madvise` 保护并预注册 `[target, target+31]`；静态验证 `NoInteriorBranches`；并发调用端对 `original` 发布做 `sched_yield` 屏障且失败时回填原入口防死锁 | Rust `ZipArchive::new` / `Arc::drop_slow` / Binder 重连、Dart `Image.clone` / Monet 入口 |
| **L3：4 字节原子近跳 + 近邻 RX 桥接** | 在 `±128 MiB` 内 `mmap` 匿名页写入汇编模板与配置，封为 `RX`，用单条原子 `B`/`BL` 替换目标 1 字 | Dart AOT 函数中部/调用点/分支翻转，或剥离版 Rust/C++ 函数中部无状态绕行（复用原函数 RAII 解锁与析构尾声），避开不透明重定位器与寄存器破坏 | 4 字节原子存储 + `__builtin___clear_cache`；目标页已入 `madvise` 保护（跨库晚加载保护盾时须复位 `idle` 等待重入）；近邻分配失败即 fail-closed 放弃；多站点特性优先收敛为单页（`<= 4 KiB`）无重定位 `.rodata.<feature>` 统一槽表 | 单个 `TBZ→B` 翻转、Dock/标签/材质/调暗/模糊/离屏降帧、多站点平板 Dock/最近任务桥接、Rust `TopTaskTracker` 稀疏覆写守卫 |
| **L4：精确 16 字节非原子绝对跳转** | `LDR x0/x16, [PC,#8]; BR x0/x16; .quad bridge`（`PatchArm64Tail16`） | Dart 尾调用或 4 条连续指令可整块替代且不便受限于 `±128 MiB` 的位点 | **严格限定 `fresh_load`（未启动隔离体）**；硬编码允许列表 + 双重 `memcmp`；支持跨页（1/2 页）且临时加写权保留 `PROT_EXEC`；回滚失败绝不 `munmap` 桥接 | 图标高光、标签文本/行数、最近任务白底修正 |

---

## 第二步：60 秒故障分诊决策树

| 现象 | 常见根因 | 首选核查与修法 |
| --- | --- | --- |
| 目标进程（含 ART-less Spawner）在 `native_init` 前或加载期 `SIGSEGV` | 框架或自研 ELF 遍历越过最后 `PT_LOAD`；或 `/proc/self/maps` 超长行截断解析出假映射 | 先核 `tombstone` 崩点是否在框架 `.so`（如 ART 缺失触发的符号解析越界）；自研解析须校验 `dlpi_phnum`/偏移溢出，并对 `/proc/self/maps` 做整行排空。 |
| Hook 启动日志全部成功，运行数分钟或切后台后效果静默消失 | 运行时调用 `madvise(..., MADV_DONTNEED)` 驱逐了已写码的私有 CoW 页 | 检查是否已覆盖**全部** `.rela.plt` 与 `.rela.dyn` 的 `madvise` 槽，且受保护页是否在**写码前**注册、未超保护表容量。 |
| OEM 小版本更新后部分功能静默归零或解析拒接 | ① AOT 内联预算拐点改变函数体/调用偏移；② 对象池 `ADD+LDR` 漏掩码低 12 位 `LDR`；③ 多尾跳转共享桩仅归一第一条；④ 候选数撞上限 | 先用未改基线跑离线矩阵 + `.gnu_debugdata` 符号差分定位真实偏移，按 [references/binary-contracts-and-verification.md](./references/binary-contracts-and-verification.md) 修复掩码、去重计数或结构解析，绝不靠盲目堆变体硬凑。 |
| Dart 隔离体偶发崩溃、野指针或 `RawImage` 已释放抛错 | ① 汇编桥接在未证明安全的位点破坏 `x15`/`x22`/`x26`/`x27`/`x28` 或 `NZCV`；② 伪造栈帧或跨 Dart 调用未把年轻对象放入真实 GC 根槽；③ OEM 缓存共享未克隆包装器 | 对照 [references/dart-aot-arm64-abi.md](./references/dart-aot-arm64-abi.md) 检查 `CompressedStackMaps` 根位图、TLAB `< end` 与全字初始化、以及尾跳死亡寄存器证明。 |
| 宿主冷启动卡顿或 5s Input ANR（主线程卡在 `dlopen`） | ① 多模块重复全段扫描 `.text` 或逐字查找函数尾；② 100+ 位点逐一 `PatchArm64Instruction` 引发百次 `/proc/self/maps` 解析与 `mprotect`；③ 关闭态仍盲打几十处跳板或撞破 `kMaxProtectedPages` | 合并为单遍 `VerifiedDartImage` + 共享 `Arm64DartEntryIndex`（以 `O(log N)` 索引求函数尾 + 单检精确 `BL` 比对）+ 按页合并的 `PatchArm64InstructionsBatch`（保护页上限 512）；启动锁存关闭态免打补丁；重操作与 IPC 移入特化后的独立工作线程。 |
| `system_server` API 102 热重载后，原生宿主功能失效、深睡/后台冻结后高频误撤销或状态查询失联 | ① 旧版固定 45s `CLOCK_BOOTTIME` 租约 + `Handler` 15s 心跳在深睡（`uptimeMillis` 暂停）与 OEM 冻结（如 HyperOS Greezer）期间高频误超时；② Java 退场关旧 `socketpair` 后未妥善区分 `STATUS_BUSY`/`STATUS_REJECTED` 或未用连接态租约 | 升级为 **v2 连接生命周期租约**：建连期零被动过期、`WaitForFd` 显式无截止 `poll(-1)` + 懒加载 `eventfd` 唤醒、Java 空载停心跳；断连挂 `10s` `CLOCK_MONOTONIC` 宽限（热重载/瞬态冻结零闪烁，真断连 10s 内 fail-closed `RevokeAll()`），旧代双向降级兼容 v1。详见 [references/runtime-patching-and-ipc.md](./references/runtime-patching-and-ipc.md)。 |
| 重启设备后，启动锁存（Boot-Latched）特性首启不生效、手动重启一次宿主才恢复 | `onSystemServerStarting` 早于 `LauncherAppsService` 发布；宿主 `libapp.so` 早于注册回调即发 Pre-Dart 引导事务，Broker 尚未启动返回 `STATUS_INACTIVE (3)` 且 C++ 未重试该状态，或偏好异常被静默折算为 `0` | 私有 Binder `onTransact` 先清身份懒恢复服务/兜底 `systemContext` 并还原调用方身份再验权；偏好异常记日志返 `STATUS_BUSY`；C++ 同时对 `STATUS_BUSY` 与 `STATUS_INACTIVE` 做有限退避重试。 |
| App 内点击重启宿主后一直卡在“等待响应/接收”，切回宿主再回 App 才恢复 | ① 状态探针比新进程材质同步早数毫秒返回，首份报告带新 PID 但材质 ACK 全为 `null`；② 客户端 `isSettled` 在 `UNAVAILABLE` 或未收齐 ACK 时误判收敛提前退出重试；③ 页面轮询随后休眠 30s 且缺乏后台唤醒兜底 | 状态探针观测到新进程或脏变更时在同条持久通道先同步材质再回报；App 强校验新 `(pid, startTicks)` 与全项 ACK + 退避轮询唤醒；重启广播 1.8s 后仍无新进程时后台轻触宿主 Provider 兜底拉起。 |
| 同库新增 Hook 后，原本正常的旧模块解析突然失败 | 新模块在旧模块扫描 `libapp.so` 之前就改写了共享代码页 | 拆分为两阶段：在原始只读镜像上统一完成所有模块 `Prepare` 发现，再按固定顺序安装补丁。 |
| 启用 Flutter 多视图辅助浮窗（隐藏态 `alpha == 0`）后，静止时无法降频到 1 Hz LTPO、持续触发 `passBlur` 或 OEM `powerkeeper` 低帧率告警 | 任意非可视/离屏 Ticker 触发 `ScheduleFrame` 时，`RendererBinding.drawFrame` 的空 `_dirtyViewIds` 兜底路径（`cbz x1`）会对所有辅助 `RenderView`（含隐藏浮窗 `viewId > 0`）盲目执行 `compositeFrame` | 用跨层原子可选子组追踪隐藏态 `viewId`（创建前/无条件关闭汇合点/`setAlpha` 严格 `±0.0` 门控），在 `drawFrame` 空集合分支按 `cbnz x1` 零访存快退并仅跳过隐藏浮窗合成；详见 [references/dart-aot-arm64-abi.md](./references/dart-aot-arm64-abi.md) §5.10。 |
| 辅助浮窗 `V:1` 已压到 0 帧，但主窗口 `V:0` 静止时仍 60–70 fps 空合成锁死 LTPO 无法落 1 Hz | 离屏动态组件（如预构建轮播卡片）持 `< 34 ms` `Ticker` 持续续排 `ScheduleFrame`；冷启从未绘制过的离屏 `RenderRepaintBoundary` 往往 `_layerHandle != null` 但 `_layer == null`，若仅检 `layer._owner == null` 会穿透未绘边界漏泊车 | **严禁**把空 `_dirtyViewIds` 跳过扩展到 `V:0`；在源头用配对的「`Ticker._tick` 离屏泊车（兼容已分离图层与未绘制脏边界 `_wasRepaintBoundary == true && _layer == null` + 同 `PipelineOwner`）+ `_RustMamlPainter.paint` 无条件尾跳 `Ticker.scheduleTick` 唤醒」闭环治理；详见 [references/dart-aot-arm64-abi.md](./references/dart-aot-arm64-abi.md) §5.11。 |
| 离线 Unicorn/主机测试全绿，真机却无效果或闪退 | ① 离线未核对 APK 内剥离 `.so` 与受测未剥离 `.so` 的 `.text`/`.rodata.<feature>` SHA-256；② 离线对被调 Dart 函数打了桩，未跑真实 GC/渲染；③ 热重载后旧代原生 `.so` 仍在跑；④ 仅验静止截图漏掉 1–2 帧过渡闪烁或手势误触 | 核对 `.text`/`.rodata.*` 摘要、`/proc/<pid>/maps` 新 APK inode、同 PID 能力位图与策略往返实测；过渡动效须以逐帧/慢放录屏验收；Native 字节变更必须重启对应原生进程生效。 |

---

## 第三步：标准工程交付闭环

1. **静态逆向与 OEM 升级差分（先建档，后改码）**：
   - 留档目标 APK、校验签名证书连续性与逐条目 ZIP/SO 摘要；提取 `.gnu_debugdata` 为 `debug.elf` 仅作离线预言机。
   - 差分符号表时，显式剥离编译器噪声（共享 `:get:`/`:set:` 桩重命名、FFI 编号漂移、内联级联）与真实语义改动；用未改基线先跑一遍离线解析摸清实际受影响面。
2. **Fail-Closed 解析器与抗膨胀契约**：
   - 能用纯结构/语义图（`.rodata` `ADRP+ADD`、PLT 锚点 + CFG 验证器、Dart 调用重数/池槽语义）解决的，优先不引入生成式字节模式表。
   - 必须用模式表时，区分**完整样本库**与**最小生成集**（刻意留出若干版本验证泛化），并建立字节级重生成门禁与独立符号预言机对照。
3. **安全构筑、写码与跨进程通信**：
   - 编译开启 `-fno-exceptions -fno-rtti -fno-threadsafe-statics -fvisibility=hidden -mbranch-protection=standard -Wall -Wextra -Werror`，链接用 `exports.map` 仅导出 `native_init` 并启用 `-Wl,--gc-sections -Wl,-z,relro -Wl,-z,now`。
   - 所有补丁先护页再写码、写后清 I-cache、全项验证通过后才置位 `installed` 能力位；所有功能默认关闭，通过 Binder 传递的双向认证 `socketpair` 与连接生命周期策略租约（v2 在线零被动过期 + 断连 10s `CLOCK_MONOTONIC` 宽限 fail-closed 撤销，向后兼容旧版 v1 `CLOCK_BOOTTIME` 租约）受控开启。
4. **三层验证金字塔**：
   - **L1 主机 C++**：`-Werror` + ASan/UBSan/TSan + 单字/字段变异拒绝 + 复制函数到填充区验证歧义拒绝 + 5 类内部入边注入 + 保护页越界 + 回滚失败模拟 + **跨模块零位点重叠校验** + 分层子能力独立 fail-closed 探针 + **正重定位自证**（证明零硬编码 RVA/CID/哈希）。
   - **L2 链接态 ARM64**：用 Unicorn / Capstone 或 ARM64 原生主机直接执行未剥离 Release `.so` 桥接机器码，并校验打入签名 APK 内的剥离 `.so` 与受测未剥离 `.so` 的 `.text` 与无重定位 `.rodata.*` 桥接段 SHA-256 完全一致。
   - **L3 真机验收**：原地递增 `versionCode` 更新 → 核对 API 102 热重载（如适用）与原生进程同 PID 全能力位握手 → 实测开关往返（含重启生效型与无重启即时生效型）、日夜切换、多形态设备隔离（如真实平板防护）、实尺寸视觉与慢放过渡帧及用户数据/壁纸/布局无损，并诚实记录未测边界。

---

## 专题参考手册（按需加载）

- **入口加固、ELF 校验、四层 Patch 引擎、Rust/C++ `.so` 与热重载安全 IPC**：[references/runtime-patching-and-ipc.md](./references/runtime-patching-and-ipc.md)
- **Dart AOT / Flutter ARM64 ABI、零 C 调用汇编桥接、TLAB 分配与真实栈图调用**：[references/dart-aot-arm64-abi.md](./references/dart-aot-arm64-abi.md)
- **Fail-Closed 二进制契约、抗膨胀模式生成、OEM 升级差分与三层验证体系**：[references/binary-contracts-and-verification.md](./references/binary-contracts-and-verification.md)
