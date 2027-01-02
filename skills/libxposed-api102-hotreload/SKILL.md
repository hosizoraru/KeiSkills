---
name: libxposed-api102-hotreload
description: >-
  Design, audit, diagnose, and fix libxposed API 102/103 automatic hot reload
  (`autoHotReload=true`, `onHotReloading`/`onHotReloaded`, `HookHandle.replaceHook`,
  `XposedService.getRunningTargets`/`hotReloadModule`) and API 103 `openDex`/`DexDatabase`
  migration for Android Xposed modules on LSPosed. Use whenever an in-place update triggers
  LSPosed "Auto hot reload failed" or stuck "RELOADING" notifications (`status=1`/`status=4`/
  `PROCESS_DIED`/`FAILED`/`STALE`/`UNSUPPORTED`), when post-update `RemotePreferences`
  broadcasts silently stop reaching reloaded hosts (e.g. infinite runtime-status query timeout
  despite `UP_TO_DATE`), when migrating from DexKit to API 103 `openDex`/`DexDatabase`
  (`SinceApiDetector`, `CancellationSignal` hot-reload retirement, wrapper `ClassLoader`
  parent unwrapping), or when auditing API 102/103 hook retirement, ClassLoader/DEX leaks, or
  native `.so` boundaries.
---

# libxposed API 102 自动热重载工程指南

本技能沉淀自 `io.github.libxposed:{api,service,interface}:102.0.0` 官方契约及 **KeiHome**、**KeiMi** 在 Android 15–17 / HyperOS 4 + LSPosed 下的长期实机实战经验，用于根治 `autoHotReload=true` 下的热重载失败、卡死、内存泄漏与假阳性误判。

---

## 核心铁律（不可违背红线）

1. **严禁关闭 `autoHotReload=true`**：绝不允许通过把 `module.prop` 改为 `autoHotReload=false`、注册 `MY_PACKAGE_REPLACED` 抢占正常框架更新事务所有权、或把 `system`/`system_server` 作用域降级为“需重启”来掩盖失败通知。`XposedService.hotReloadModule()` 仅用于框架自动事务之后的 `FAILED`/`STALE` 补救与诊断。
2. **严禁对包级静态作用域内的被动/非功能子进程调用 `detach()`**：`staticScope=true` 按包注入所有进程（且应用可声明任意绝对进程名）。一旦调用 `XposedInterfaceWrapper.detach()`，框架会永久移除该入口引用，导致后续每次更新永久报 `"The old module has already detached its entry"`。被动子进程必须保留**零 Hook 生命周期哨兵**（`onHotReloading` 直接返回 `true`，`onHotReloaded` 仅卸载残留 `oldHookHandles` 后返回）。
3. **严禁把 LSPosed 通知中的“自动热重载失败”笼统归为一类**：动代码前必须先核对原始 `HotReloadResult.Status`（`0..4`）+ `message` + `HookedTarget.State`（`0..3`）+ 模块/框架日志 + `exit-info` / `cgroup.freeze`。
4. **严禁强行绕过 ART 安全边界**：禁止提高 `MAX_PENDING` 掩盖 ClassLoader 泄漏、禁止强制 `unmap` / `dlclose` / 篡改 native DEX cookie、禁止仅凭 `WeakReference` 清空就在 API 37 上立即调用 `DexFile.close()`（会与 ART `CleanupClassLoaders` 并发竞争触发 SIGSEGV）。
5. **严禁把 `onHotReloaded()` Binder 回调变成同步重活风暴**：`onHotReloaded()` 只允许做轻量 `Application.onCreate` 入口恢复、原子替换稳定 Hook（`HookHandle.replaceHook()`）以及解码 classloader-neutral `savedInstanceState`。DexKit、Resolver IPC、健康上报、`system_server` 同步出站 Binder 与反射扫描全部移入可排空的守护工作线程。
6. **严禁混淆四类独立证据**：安装成功 ≠ Java 热重载成功 ≠ 旧 ClassLoader/DEX 已回收 ≠ 常驻 Native `.so` 已更新。

---

## 第一步：60 秒故障分诊决策树

遇到 LSPosed “自动热重载失败 / 热重载中”或模块状态异常时，先按下列 wire 状态分诊，禁止猜测：

| 现象 / API 102 状态 | 真实语义 | 诊断与处置路径 |
| --- | --- | --- |
| `status=4` (`PROCESS_DIED`), `message=null` | 目标进程在交接完成前已退出（常见 HyperOS `umms_selfcheck` / `umms_pressure` / `umms_launch` / `LOW_MEMORY` 回收 `empty`/cached 进程） | 查 `dumpsys activity exit-info` 与 `logcat -b events` (`am_kill`) 核实。<br>**不要重试已死亡 PID**（下次冷启动自动加载新版）。若活跃宿主或大批被动哨兵高频撞上 UMMS：① 检查 `onHotReloaded()` 是否在 Binder 线程做了同步重活；② 检查退役 GC 提示是否在交接窗内集中触发（须加 `postAdoptQuietMillis >= 5s` + PID 错峰）。 |
| `status=1` (`FAILED`), `message=null` | 旧代 `onHotReloading()` 主动返回 `false`（旧代仍然存活） | 立刻查同 PID 的 `modules_*.log` 退场拒绝原因：<br>① 若为线程未退出 / 注销失败 / 锁超时 → 按第二步排查两阶段退场与门控；<br>② 若为达到退役代上限（如 `pending == 8` / `16`） → 按 [references/leak-roots-and-patterns.md](./references/leak-roots-and-patterns.md) 采**无 `-g` HPROF** 追强引用根。 |
| `status=1` (`FAILED`), `message!=null` | 旧代 `onHotReloading()` 或后续框架交接步骤抛出异常 | LSPosed **不保证把原始 Java cause 文本透传给 `XposedService` 回调**，必须查 `verbose_*.log` 与 `modules_*.log` 拿完整异常堆栈。App 侧严禁对带异常的 `processName#pid` 自动重试。 |
| `status=2` (`UNSUPPORTED`) | 目标不支持热重载 | 检查 ① `META-INF/xposed/java_init.list` 是否**恰好声明 1 个** Java 入口类；② 含 native `.so` 的模块在目标已为 `UP_TO_DATE` 时强行触发同版本 `hotReloadModule` 会返回 `UNSUPPORTED`（需递增 `versionCode` 安装）。 |
| `status=3` (`IN_PROGRESS`) 或长期停留 `RELOADING` | 已有热重载事务进行中，或目标在冻结状态未执行回调 | **严禁重复提交该 PID**！先查模块日志是否已进入 `onHotReloading()`：<br>① **无入口日志** → 读取 `/proc/<PID>/cgroup` 实际路径下的 `cgroup.freeze` / `cgroup.events`（AMS 的 `isFrozen=false` 不可信！）。可正常打开有界面的目标 App 唤醒并完成 ~100–200ms 交接；禁止写 freezer 或强杀。<br>② **有入口日志未结束** → 排查回调死锁、同步 Binder 阻塞或主线程屏障。 |
| App 恢复成功后 LSPosed 安装通知仍残留“失败” | LSPosed 聚合通知只记录安装瞬间的首次自动派发结果 | 不主动修改框架通知；以实时 `XposedService.getRunningTargets()` 中 `UP_TO_DATE` 且 `loadedVersionCode == installedVersion` 为准。 |
| 目标全员 `UP_TO_DATE`，但 App 侧状态查询无限超时 / `RemotePreferences` 修改全部不生效 | LSPosed 原地更新 **`IXposedService` 信道分裂（Split-Brain）**：App 在 `PACKAGE_ADDED` 重建模块缓存前启动（如 `MY_PACKAGE_REPLACED` 或安装后秒开）拿到旧 `LSPInjectedModuleService` binder，而热重载后的宿主全部监听在新 channel 上 | 查 `verbose_*.log` 中 `sent module binder to <pkg>` 是否早于 `PACKAGE_ADDED` / 缓存完成，以及 `modules_config.db` 已落库但宿主零 `OnSharedPreferenceChangeListener` 回调（**警惕假阳性**：宿主热重载首次 `getRemotePreferences` 会从 SQLite 读一次初始快照，导致首查偶发成功、10s 后起无限超时）。通过同 UID 短命辅助服务触发标准 `IProcessObserver` 补发新 binder 恢复全部远程配置通道，详见 [references/api102-contract-and-triage.md](./references/api102-contract-and-triage.md#34-原地更新-ixposedservice--remotepreferences-信道分裂split-brain与自愈模式)。 |

完整常量、Wire 枚举与有界 `adb`/日志/cgroup/smaps 排查命令见 [references/api102-contract-and-triage.md](./references/api102-contract-and-triage.md)。

---

## 第二步：API 102 模块生命周期与架构硬规范

1. **清单与 R8 边界**：
   - `META-INF/xposed/module.prop` 保持 `minApiVersion=102`、`targetApiVersion=102`、`staticScope=true`、`exceptionMode=protective`、`autoHotReload=true`；`java_init.list` 仅保留 **1 个**入口类。
   - ProGuard/R8 保留入口类及回调（如 `-adaptresourcefilecontents META-INF/xposed/java_init.list` 与 `-keep,allowoptimization class <Entry> { *; }`）；禁止把宿主使用的 `androidx.*` 类名硬编码成 `Class.forName` 字面量（会被 R8 改写成本模块混淆名）。
   - 可选作用域必须在 `scope.list` 静态声明，并在运行时用 `XposedService.requestScope` / `removeScope` 按需管理，避免长期挂起被冻结的可选后台 App 拖慢整轮交接。
2. **被动哨兵 O(1) 退场与作用域隔离**：
   - `onModuleLoaded()`、`onPackageReady()`、`onHotReloaded()` 与退场路径先按包/进程分类，被动子进程绝不安装 Hook、绝不分配运行时状态、绝不 `detach()`，在 `onHotReloading()` 直接 O(1) 返回 `true`。
   - `moduleApplicationInfo.nativeLibraryDir` 等可选字段一律按可空处理；更佳实践是将 `java_init.list` 入口类拆分为**钉入主 `classes.dex`（startup-prof）的超薄零分配被动壳** + 首次命中活跃宿主才懒加载的 `ActiveModuleHost`，入口类及各作用域 owner 均 `by lazy` 惰性构造并配可空 backing 引用，清理时只遍历已实例化对象，显著压缩被动哨兵热重载字节码加载窗并降低 HyperOS `umms_selfcheck` 撞杀概率。
   - **禁止嵌套延迟初始化**：已被顶层 `HostStartupDeferredInitializer` 调度到后台延迟初始化的宿主，其内部生命周期不得再二次嵌套一层延迟初始化队列，确保 `onHotReloading()` 的排空边界单一且可预测。
   - **API 102 `void` 拦截钩子必须返回 `null`**：拦截 `void` 宿主方法且跳过 `chain.proceed()` 时，hooker 必须显式返回 `null`（不可返回 `Unit` 或非空对象，避免 ART 返回值类型异常）。
3. **可逆两阶段退场（`prepare` → `saveState` → `commit`）**：
   - **进入 `prepare`**：用带计数器的可重入调用屏障（`HookHotReloadCallGate`：锁 + 条件变量等待 `activeCalls == 0`，不可用裸 `@Volatile Boolean` 替代）关闭新 Hook 准入并排空在途调用；可逆注销 listener/receiver/observer，并同时记录“退役前归属 + 注销已尝试”双维度；中断并有界等待工作线程与主线程回调排空（若当前就在主线程回调中，直接 fail-fast 返回 `false`，绝不阻塞 Looper）。
   - **严禁 AB-BA 锁反转**：在持准入监视器锁期间严禁调用 `unregisterOnSharedPreferenceChangeListener`、`unregisterReceiver` 或导出状态；必须先在锁内关闭准入并取快照，释放锁后再执行注销与导出。
   - **严格逆序 `abort`**：任一 `prepare` 或 `setSavedInstanceState` 失败时，按 `prepare` 的精确逆序执行补偿恢复并验证外部重新注册成功，才可安全返回 `false`；补偿失败必须标记为 `restartRequired`，避免保留半退役旧代。
   - **单向 `commit`**：`setSavedInstanceState` 成功后进入不可逆提交阶段，清空持有引用、关闭已证明 idle 的启动 worker、清理本代平台缓存并做一次主线程尾部 drain；进入 `commit` 后**不再返回 `false`**，若发生异常须显式记入 `cleanupFailures` 暴露出来。
4. **轻量 `onHotReloaded()` 与原子 Hook 交接**：
   - 热重载**不会**自动重放 `onPackageLoaded`/`onPackageReady`/`onSystemServerStarting`。
   - 所有稳定 Hook 应设置唯一 `HookBuilder.setId(...)`，在新代优先通过 `HookHandle.replaceHook(hooker)` 原子替换（或在 `prepare`/`onHotReloaded` 读取旧句柄 `executable`）；对未替换、过期、功能已关或宿主 `ClassLoader` 无法找回的旧句柄必须 **fail-closed 全部 `unhook()`**（分段异步初始化场景可用透传 `chain.proceed()` 中和旧 `Hooker`）。
   - 依赖冷启动边界的宿主须在 `onHotReloaded()` 中核对并替换/保留 `Application.onCreate` Hook，否则下一轮冷启动将丢失入口。
   - 避免在 `system_server` 的 `onHotReloaded()` 同步发出带返回的 Binder 事务（会触发 `Outgoing transactions from this process must be FLAG_ONEWAY` 警告与锁竞争），统一延迟到可排空后台线程初始化。
5. **`savedInstanceState` 严格 ClassLoader 中立**：
   - 传给 `HotReloadingParam.setSavedInstanceState()` 的对象图**只能**包含引导类加载器（Bootstrap ClassLoader）类型（如原始类型、`String`、`Bundle`、`Object[]`、`WeakReference`/`PhantomReference`、`ReferenceQueue`、平台 `DexFile`、宿主 `ClassLoader`）。
   - 恢复端校验精确类身份（`obj.javaClass === WeakReference::class.java` / `Array<Any?>::class.java`），严禁将模块自定义类、匿名 lambda、枚举或模块 `Parcelable` 跨代保存。
   - **跨代描述符 `handoffBundle` 必须双键门控**：任何宿主通过 `savedInstanceState` 复用上一代的解析器 `handoffBundle` 时，必须同时校验 `hostVersionCode` **与显式 `bundleSchemaVersion`**；若只核对 `hostVersionCode`，新版修复扫描器或升级 Schema 后仍会静默复用旧代不完整/降级 Bundle 而跳过 `:resolver`。
6. **线程、协程、本地存储与系统缓存防泄漏基线**：
   - 所有模块自建 `Thread` / `HandlerThread` / 线程池工厂必须设置 `isDaemon = true` 且 **`contextClassLoader = ClassLoader.getSystemClassLoader()`**。
   - 宿主内禁止使用 `kotlinx.coroutines.Dispatchers.IO` / `Default`（核心线程永驻并钉死旧 `ClassLoader`），改用受控 `ThreadPoolExecutor`；调用 `Executors.newSingleThreadExecutor()` 退出时必须在 `shutdownNow()` 后额外在 `finally` 调用 `shutdown()` 解除 JDK `Cleaner` 注册。
   - 宿主内禁止直接实例化 `MMKV` 或长期持有 `DexKit`：移至不在 `scope.list` 内的独立 `:resolver` Provider 进程，宿主只传序列化字符串；`RecyclableBridge` 必须在 `finally` 调 `destroy()`（而非仅 `close()`）。若目标框架为支持 API 103 `openDex`/`DexDatabase` 的 LSPosed（`8013+`），可直接迁移至框架内建 DexSQL 并彻底移除内置 DexKit：保持 `minApiVersion=102 / targetApiVersion=103` 直接探测 `openDex`、单文件隔离 `@SuppressLint("XposedNewApi")`、仅用带 `CancellationSignal` 的 `Batch.execute()` 在退场时 `cancelAll()`（严禁在 `onHotReloading()` 跨线程 `close()`）、对 `AppComponentFactory` 包装 `ClassLoader`（如 `PathRootClassLoader`）做带 `expectedPath` 守卫的父链解包、`FileChannel.map` 仅限不可变系统分区；字节码表查询务必保留并按 `(file_id, method_idx)` 与 `VALUES` 分片批查（+ `callee IN (...)` 批量反查），图节点类严禁用 `inner class` 以免与同模块 Compose 编译器增量构建触发 `$stable` `NoSuchFieldError`；完整契约见 [references/api103-opendex-migration.md](./references/api103-opendex-migration.md)。
   - 全部 **15 类已实证保留/泄漏根（含 `LoadedApk.mLocation`、`ConnectivityManager.sMethodFlagsCache`、`SQLiteDatabase.mThreadSession`、`TelephonyRegistryManager` Binder 包装、自定义 `View`/Compose `SlotTable`，以及 LSPosed 7971 应用进程冷启动首代框架句柄表常驻与 `stalled` 隔离策略）与并发退场模式**及 **DEX GC 完成屏障** 见 [references/leak-roots-and-patterns.md](./references/leak-roots-and-patterns.md)。
7. **App 侧恢复与跨代回执身份**：
   - `XposedService.getRunningTargets()` 是唯一真值；`FAILED` 与 `STALE` 均须纳入恢复列表，并移除 App 侧二次进程白名单过滤。
   - 仅对 `SUBMISSION_FAILED`、`CALLBACK_TIMEOUT`、`FAILED` 且 `message == null` 按 `processName#pid` 做一次有界自动重试（若任一目标处于 `RELOADING` 则暂缓）；`message != null` 的异常拒绝及 `PROCESS_DIED` 均不再重提同一 PID。
   - 跨进程运行态/健康回执必须绑定 `moduleVersion + hostVersion + Build.FINGERPRINT + pid + generationStartedAt`，不把旧代布尔状态与新代 `OR` 合并。
   - **原地更新后 `IXposedService` 信道分裂自愈**：模块 App 应记录每次 `onServiceBind` 的单调 `generation` 与 `boundAtWallMs`。当绑定落在更新竞态窗内（或同代绑定曾观测到 `system` 未达 `UP_TO_DATE`），待 `system` 达到当前 `versionCode` 的 `UP_TO_DATE` 后立即主动换绑；同时为 `UP_TO_DATE` 下的状态查询超时保留有界冷却兜底（每代一次、上限 2 次、成功清零）。换绑通过不导出、同 UID 独立短命进程（如 `:binder_refresh`）触发框架标准 `IProcessObserver` 向主进程 `XposedProvider` 补发新 binder，解绑后 150ms 自退出；`Application.onCreate()` 必须按 `Application.getProcessName() == packageName` 隔离主进程初始化（避免辅进程碰 MMKV/日志/服务注册），且 ViewModel 切换 `XposedService` 时须主动取消旧代共享探针以立即释放串行互斥锁，并用 `ensureActive()` 避免误杀页面轮询协程。

---

## 第三步：Native `.so` 与 Java 热重载边界

- **Java 热重载不会卸载、重注册或替换常驻 `.so`**：API 102 明确不会触发 `UnregisterNatives`、`JNI_OnUnload` 或 `dlclose`。如果旧代残留运行中的 native 线程/回调/JNI 全局引用而 Java 引用已清空，后续运行时卸载或调用将直接崩溃。
- **JNI 卸载规则**：
  - 模块自有 JNI 库只使用标准 `System.loadLibrary(...)`（由框架处理模块 `ClassLoader` 与 `system_server` 库目录），不自行拼接 `nativeLibraryDir` 路径，也不在退场时调用 `dlclose`。
  - `onHotReloading()` 返回 `true` 前必须停止所有模块 native 工作线程、注销 native 回调、清空缓存的 OEM 函数指针与对模块类的 JNI 全局引用。
- **Java 宿主与常驻 Native 进程解耦通信**（例如 `system_server` ↔ 注入了原生 `.so` 的目标进程之间的 socket 通道）：
  - Java 侧关闭准入时在锁内清空 `latestChannel` 并调用 `Os.shutdown(fd, SHUT_RDWR)` 立即唤醒对端阻塞读写，将真正 `close()` 排入有序关停队列并等线程退出；`resyncEpoch` 跨同代拒绝热重载回滚后的 `Broker.start()` 保持严格单调递增（不归零），避免旧/新 epoch 碰撞跳过重同步；
  - 优先采用连接生命周期租约（在线期零被动过期、`poll(-1)` 休眠；断连挂短时 `CLOCK_MONOTONIC` 宽限如 10s，API 102 热重载窗口内零闪烁，真失联仍快速 fail-closed 撤销）；常驻 native 侧在断连后按有界退避重连新代 Java 宿主，并严格区分协议不兼容 `STATUS_REJECTED (1)`（允许向旧版 v1 Java 降级）与瞬态竞态 `STATUS_BUSY (2)`（仅重试不降级），无需重启 native 宿主即可完成新旧双向混跑热重载。
- **Native 字节实际变更时**：必须按递增 `versionCode` 安装后重启目标原生进程（或整机），并校验 `/proc/<pid>/maps` 映射无 `(deleted)` 且为新 APK inode，绝不宣称 Java 热重载已更新 native `.so`。

---

## 第四步：真机验收最小闭环（防止假阳性）

1. **至少连续两轮递增 `versionCode` 原地安装（`旧版 → 修复 A → 修复 B`）**：第一轮只跑旧版的 `onHotReloading()` 逻辑；只有进入第 2 轮（`修复 A → 修复 B`）才能验证修复版自身的完整退场与新代接管。
2. **四项证据严格分栏核对**：
   - **构建与安装**：实际 `versionCode`、签名身份、`adb install -r` 结果；
   - **框架与模块日志**：`verbose_*.log` 中逐目标 `HotReloadResult.Status` 与 `modules_*.log` 中目标的 `retired`/`adopted`/`atomically replaced`/零重复 ID（注意日志轮转与非 UTF-8 字节）；
   - **进程连续性与实时状态**：以 `/proc/<pid>/stat`（`start_tick` 与 `ppid`，不用 `pidof`）确认关键宿主未重启，且 `XposedService.getRunningTargets()` 最终为 `UP_TO_DATE` 且 `loadedVersionCode == installedVersion`；涉及 `RemotePreferences` 时，必须验证热重载完成 **之后** 至少连续两次实时写入都能触发宿主 `OnSharedPreferenceChangeListener` 回调（不能把首次 `getRemotePreferences` 的 SQLite 快照读取误判为实时推送正常），并确认无残留辅助刷新进程；
   - **DEX/内存收敛（如涉及泄漏排查）**：在**无手动强制 GC、无带 `-g` 导堆**的自然窗口内观察队列 `pending` 回落与 `/proc/<pid>/smaps` `[anon:dalvik-DEX data]` 基线，且区分虚拟 `Size` 与 `PSS`/`SwapPSS`。
3. **一次性历史包迁移边界**：若设备目标进程仍在运行修补前旧代且已撞上 8/16 代上限或残留旧代强引用，新 APK 代码没有执行机会；需如实报告须定向重启该受损目标进程（涉及 `system_server` 时先经用户确认重启整机），且不得将该迁移重启统计为同 PID 热重载通过。

---

## 外部社区参考备忘（非权威）

针对 Direct Boot（`libxposed:service` `102.0.1`+）、`proceedWith`/`Invoker`/`<clinit>`/`RemotePreferences` 边角语义、DexKit 2.3.1 性能要点、`native_init`/`JNI_OnLoad` 时序及多模块共存排查，已将外部开源仓库摘录（完整保留出处、核验状态及已证伪/冲突项）隔离归档在 [references/external-reference-notes.md](./references/external-reference-notes.md)。**该文件属于第三方经验备忘而非本技能权威结论**，涉及关键决策时须对照本地解析的依赖字节码与实机实证复核并随实战修正。
