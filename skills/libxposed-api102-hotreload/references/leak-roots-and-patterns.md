# ClassLoader 泄漏根全景清单、并发退场模式与 ART DEX 安全回收策略

本文汇总 **KeiHome** 与 **KeiMi** 在 Android 15–17 / HyperOS 4 + `libxposed` API 102 下经真实 HPROF 堆转储、字节码与连续多轮真机验证确立的泄漏根因及并发模式。

---

## 1. 14 类已实证 ClassLoader 泄漏根及精确修法

| # | 泄漏根与强引用链 | 典型宿主 / 症状 | 标准根治模式 |
| --- | --- | --- | --- |
| 1 | **工作线程 `contextClassLoader` 继承**：Java `Thread` / `HandlerThread` 会自动继承创建线程（即旧模块加载器）作为 `contextClassLoader` | 所有在宿主内起线程的模块；长期累积触发上限 | 所有模块线程与 `ThreadFactory` 创建时显式设定 `isDaemon = true` 且 `contextClassLoader = ClassLoader.getSystemClassLoader()`。 |
| 2 | **`Executors.newSingleThreadExecutor()` 的 JDK `Cleaner` 强根**：`AutoShutdownDelegatedExecutorService.shutdown()` 会触发 `cleanable.clean()`，但继承自父类的 **`shutdownNow()` 不会解除 Cleaner 注册** | `Cleaner registered list -> PhantomCleanableRef -> AutoShutdownDelegatedExecutorService -> ThreadPoolExecutor.threadFactory -> old ClassLoader` | 使用 `shutdownNowAndRelease()`：在 `try { executor.shutdownNow() }` 之后，**在 `finally` 再调用公开 `executor.shutdown()`**，接着 `awaitTermination` 并 `join` 已追踪线程。 |
| 3 | **`kotlinx.coroutines.Dispatchers.IO` / `Default`**：加载在模块 `ClassLoader` 内的 `DefaultScheduler` 创建常驻核心线程 | 宿主进程内跑协程导致整代加载器永久不死（如 Bilibili 上报线程） | 宿主进程内禁用 `Dispatchers.IO`/`Default`；改用模块自管且启用 `allowCoreThreadTimeOut(true)` 的 `ThreadPoolExecutor` + 系统 `contextClassLoader` + 追踪每个创建出的线程并在 `retire()` 中 join。 |
| 4 | **宿主共享线程上的 `ThreadLocal`（自建及 `SQLiteDatabase.mThreadSession`）**：Binder 线程池线程或主线程长期存活，其 `ThreadLocalMap` 持有模块类或 `SQLiteConnectionPool.mClosedBy -> Throwable.backtrace -> old Class` | `system_server` 重入标记；跨进程服务查询 DB 尽管每次关 Cursor 仍留旧代 | ① 禁止用 `ThreadLocal` 存模块类型/闭包做重入锁（改用 `ConcurrentHashMap.newKeySet<Int>()` 存 `Process.myTid()` 或仅传引导类 `BooleanArray(1)`）；<br>② 在宿主进程自建 SQLite 查询时，事务与 Cursor 结束后于 `finally` 清理当前线程 `SQLiteDatabase.mThreadSession` 的 `ThreadLocal.remove()` 再 `helper.close()`。 |
| 5 | **`LoadedApk` 注册诊断异常栈**：`LoadedApk.mReceivers` / `mServices` → `ReceiverDispatcher.mLocation` → `IntentReceiverLeaked.backtrace` 存有 ART 原始 `Class<?>` 数组（当宿主在模块 Hook 调用栈内注册接收器/服务时产生） | 互传、SystemUI、`system_server`、跨设备服务无模块自漏却滞留旧代 | 绝不能注销宿主自身的 Receiver。在交接后的后台整理线程里，于注册表锁外快照 `mBoundApplication`、`mSystemContext` 及 `mPackages` 中的 `mLocation` / `mUnregisterLocation`，只筛选原始 `backtrace` 含目标退役 `ClassLoader` 的 `Throwable`，调用其公开 `getStackTrace()` 转为纯字符串 `StackTraceElement[]` 释放 `Class<?>`（`ModulePlatformRoots` / `ModuleRegistrationTraceCache`）。 |
| 6 | **`ConnectivityManager.sMethodFlagsCache`**：框架 `LruCache<Class<*>, ...>(100)` 按 `Class` 缓存 `NetworkCallback` 标志位；`unregisterNetworkCallback()` 只移实例不移类键 | SystemUI 多次热重载后仍被 `sMethodFlagsCache` 钉住多代加载器 | 先注销并排空全部自建 `NetworkCallback`，再通过 `LruCache.snapshot()` / `remove()` 仅删除 `key.classLoader === retiredLoader` 的条目（不调 `evictAll()`）。 |
| 7 | **`Parcel.mCreators` / `sPairedCreators` 缓存**：`LoadedApk.ReceiverDispatcher.Args` 先将 Intent `extras` 加载器设为模块 `ClassLoader`，再执行 `prepareToEnterProcess` 读取 `BluetoothDevice` 等跨进程对象，导致引导类 `Creator` 被缓存到模块加载器键下 | 广播接收后旧加载器被 `Parcel` 静态 Map 强引用 | **按风险分级选型**：<br>① **保守观测（KeiHome 基线）**：因为 AOSP `readParcelableCreatorInternal` 先在 `sPairedCreators` 锁外读取再进锁写入，直接删桶有并发风险，故默认仅作诊断观测；<br>② **严格受控清理（KeiMi 路径）**：仅在无 `-g` HPROF 实证确为主强根、且先核对本机 `framework.jar` 锁契约、且确保所属代全部广播及回调彻底排空后，在 `synchronized(sPairedCreators)` 下仅移除该已退役加载器的键。 |
| 8 | **系统 Binder 回调包装捕获字段**：如 `TelephonyRegistryManager$1` 在 `JNI global root` 下同时捕获 `val$listener` 与 `val$executor`；调用公开 `removeOnSubscriptionsChangedListener` 后本地 Map 已删，但远端释放前 Binder wrapper 仍强持有旧模块类 | SystemUI 订阅监听在连续热重载后偶发被 JNI 根拉住 | 注册时记录该唯一平台 Binder wrapper 身份；注销并排空后验证本地 Map 已移除，仅对属于本代的包装对象将捕获的 listener/executor 替换为**平台自带的空操作实现与平台 mainExecutor**（绝不可换成模块自己的空 lambda！）。 |
| 9 | **传给系统注册表的动态 `Proxy` 未正确实现 `equals`**（如 `BluetoothAdapter.OnMetadataChangedListener` 返回 `null` 导致公开 `unregister` 失败） | `system_server` 蓝牙元数据监听残留多代 | 所有传入系统注册表的动态 `Proxy` 的 `InvocationHandler` 必须妥善分发 `Object.equals`/`hashCode`/`toString`。 |
| 10 | **自定义 `View` 子类 / 匿名 `ViewOutlineProvider` / `Drawable` 与 Compose `SlotTable`**：① OEM 或第三方扩展（如 `com.os4.musiccover.d`）会把插入系统的 `View::class.java` 缓存在静态 `HashMap` 中；② Compose `MutableState` / `SlotTable` 会持有模块对象与 `Proxy` `InvocationHandler` | SystemUI 连续 16 次更新触发 `MAX_PENDING`；Bilibili 切后台后仍不释放旧加载器 | ① 注入系统 UI 时**绝不继承 `View`**（只组合原生 `FrameLayout`/`View` + 系统 `ShapeDrawable`），分离时置空 `background = null` 并重置 `outlineProvider = ViewOutlineProvider.BACKGROUND`；<br>② 挂在宿主 View Tag 或 Compose `MutableState` 的快照严格只存引导类 `Object[]`；<br>③ 携带 Compose 浮层的场景在分离/退场时立即调 `AbstractComposeView.disposeComposition()`（Activity 未销毁时再重建空壳或随新代恢复）。 |
| 11 | **未取消的 `Handler` 消息与帧/布局监听**：`registerFrameCommitCallback`、匿名 `decor.post { ... }`、`nightModeHandler` 延时消息 | Bilibili、SystemUI 退场瞬间或之后回调触碰已退役对象 | 全部保存显式回调对象 / 具名 `Runnable` 引用，在 `close()` / `prepare` 中无条件注销并 `removeCallbacksAndMessages`。 |
| 12 | **跨代重复 `new PathClassLoader`**：如为获取外部包（如 `com.miui.aod`）资源/类每次更新新建一个 `PathClassLoader` | `system_server` 每次产生一个无法复用且易落入系统缓存的新加载器 | 复用系统已缓存的 `LoadedApk` 加载器：`context.createPackageContext(pkg, CONTEXT_INCLUDE_CODE or CONTEXT_IGNORE_SECURITY).classLoader`。 |
| 13 | **Scoped 宿主内直接用 `MMKV` / 未 `destroy()` 的 `DexKit`**：MMKV JNI 会对 `com.tencent.mmkv.MMKV` 类持有永不 `JNI_OnUnload` 的全局引用；`DexKitCacheBridge.RecyclableBridge.close()` 只把 wrapper 放进弱引用池 | AICR / 超级小爱等宿主内积压 9 个旧加载器 | 把 `MMKV` + `DexKit` 收拢到**不在 `scope.list` 内**的独立 `:resolver` Provider 进程，宿主仅收发序列化字符串；`RecyclableBridge` 在 `finally` 中必调 `destroy()`。 |
| 14 | **未替换 / 未接管的继承 `HookHandle`**：功能未启用、异步分阶段安装延迟或新代找不到宿主 `ClassLoader` 时遗留的旧句柄 | 旧代 `Hooker` 闭包持续被框架 Hook 链强引用执行 | 新代 `onHotReloaded()` 中对所有未替换句柄 fail-closed 执行 `unhook()`；异步阶段初始化前可用透传 `{ it.proceed() }` 中和旧代回调（`neutralizeRetired`）。 |
| 15 | **LSPosed 2.2.2-log (7971) 应用进程冷启动首代框架句柄表常驻（框架侧非模块泄漏）**：`ROOT:JNI_GLOBAL -> Host PathClassLoader -> ActivityThread$<RandomName>.d[0][51] -> .c -> .b -> LspModuleClassLoader` | 所有应用进程（含零 Hook 被动哨兵）最低停在 `pending=1`，唯独 `system_server` 可归 `pending=0`；原无差异预算会反复对首代打无效 GC 并饿死后续干净旧代 | **严禁反射修改框架私有 `ActivityThread$<RandomName>` 表**，也不放宽 `MAX_PENDING` 上限。<br>排查时须通过无 `-g` HPROF + `smaps` 区分「冷启动第 1 代被框架 `d[0][51]` 持有」与「后续热重载代零强根」；在 `RetiredDexQueue` 中对耗尽无进展预算仍强可达的旧代做纯引导类 `stalled` 隔离（仅在单个常驻首代时一次性重置普通尾量预算并保留冷却与 `tailDelay`，新代关闭后不对已隔离首代再打 GC；若出现 ≥2 个强可达旧代则停止续费防泄漏死循环；自然 GC 清空后自动移出 `stalled` 支持 `pending=0`）。 |

---

## 2. 经实机千锤百炼的并发与退场设计模式

### 2.1 可逆两阶段事务（`prepare` → `saveState` → `commit`）
- **`prepare()`**：
  1. 原子关闭新工作/新 Hook 准入（`HookHotReloadCallGate`）。
  2. 在**释放监视器锁之后**等待在途调用计数归零（带超时，如 `750ms–1s`；**如当前就在主线程且需阻塞等待未结束任务，直接返回 `false` 拒绝，严禁阻塞 Looper**）。
  3. 停并排空工作线程、主线程已投递任务（`MainThreadRuntimeBarrier` 把哨兵标记排到目标 Looper 队首等待）及外部回调；同时按「退役前归属 + 已尝试注销」双标志记录所有外部注销。
- **失败回滚 `abort()`**：
  - 严格按 `prepare` 的**精确逆序**重启工作器、对每个「退役前拥有且尝试过注销」的项执行补偿再注册、重开准入。只有全部补偿确认成功才安全返回 `false`；补偿失败则上抛不可逆降级状态 `restartRequired`。
- **单向 `commit()`**：
  - 仅在 `param.setSavedInstanceState(...)` 成功后调用：清空持有引用、销毁已证明空闲的一次性启动 worker、再做一次主线程尾部 drain。**进入 `commit` 后绝不能因异常再返回 `false`**，避免框架继续运行一个半关闭的旧代。

### 2.2 常见竞态陷阱防线
- **`RetiringHandlerThread` 世代防逃逸**：在 `prepare()` 与 `stop()` 竞态时引入单调递增 `stopGeneration` 计数、跟踪所有待停线程集合并配 `interrupt()`，防止刚启动的子线程漏进排空等待。
- **非 ABA 令牌 CAS（如 `BilibiliFooterRetirement`）**：切主线程清理不用 `FutureTask.get()` 长阻塞，改为每次尝试分配唯一 `Attempt` 对象做 CAS（`ACTIVE -> Attempt -> CLAIMED -> RETIRED`）；超时前若尚未 `CLAIMED`，立即把状态原子还原为 `ACTIVE`，迟到的主线程任务见令牌不符直接成为空操作。
- **外部进程瞬时竞争与 Direct-Boot 解锁**：更新后模块 `ContentProvider` 可能短暂不可达（`Unknown authority`）或目标同伴进程同步热重载（`UnsupportedContract`），Client 侧保留有界指数退避重试（如 `500/1000/2000/4000ms`）；在 OTA 开机早期须检测 `UserManager.isUserUnlocked`，未解锁前跳过或延后跨进程状态发布。
- **进程内 `FileObserver` 共享目录复用（防 inotify `wfd` 互相驱逐）**：Android `FileObserver.ObserverThread` 用进程全局 `HashMap<Integer, WeakReference>` 按 Linux inotify `wfd` 索引观察者；若同一宿主（如 `system_server`）内两个模块组件对同一规范目录各自 `new FileObserver().startWatching()`，后启动者会复用同一 `wfd` 覆盖事件掩码并**静默驱逐前者**，且对旧实例调 `stopWatching()` 会直接 `inotify_rm_watch` 误杀新观察者。必须在每代模块内按规范路径复用单一目录多路复用器（`SharedDirectoryObserver`）：合并订阅掩码；扩宽掩码重建时**务必先 `stop()` 旧 watch 再 `start()` 新 watch**；仅在最后一位订阅者退订或 `onHotReloading()` 退场时停止底层 watch。
- **宿主 Compose 视图防重入 `disposeComposition()`（多模块换肤/主题共存）**：当挂钩的宿主 `AbstractComposeView` 可能被同伴模块或换肤广播异步重建时，严禁在 Compose 正在执行组合（`inComposition == true`）期间同步调用 `disposeComposition()`，否则易触发 `IllegalStateException` 或跳漏观察回调。遇到组合内正常绑定替换或自然分离时仅释放绑定不强拆组合；组合内异常/多命中中止则投递可取消的 `decor.post` 延迟清理（在 `close()` 中取消）；而在 `onHotReloading()` 退场、功能关闭及组合外绘图失败时保持**立即同步释放**，确保 API 102 热重载绝不滞留旧代 `Proxy` 处理器或 `ClassLoader`。
- **宿主服务长耗时同步 Binder 事务可中断化（防 `retire()` 1s 必超时）**：若受钩服务（如主题壁纸）在 `onTransact` 入口持准入闸门（`gate.enter()`）并同步执行多秒批处理（如 NPU 超分、全量归档裁剪），期间发生 API 102 热重载必定因 `activeCallbacks > 0` 超过 1s 退场超时失败，同时连带拖死对端 `system_server` 同步 `transact()` 线程。规范：① 客户端拆分合理小批（如 ≤32 项/次）；② 服务端用并发集合登记活跃长事务线程，在 `onAdmissionClosed` 中逐个 `interrupt()`，批循环内逐项检查 `Thread.currentThread().isInterrupted` 速退并在 `finally` 调 `Thread.interrupted()` 清中断标志后再归还 Binder 线程池；③ 涉及进程全局原生模型（`loadModel`/`releaseModel`）时加 `ReentrantLock.tryLock()` 单飞保护防并发卸载崩溃。
- **跨进程服务绑定与退场锁层次隔离**：在 `system_server` 后台工作线程中绑定外部服务严禁使用 3 参 `Context.bindService(intent, conn, flags)`（回调会绕道 `system_server` 主线程并在热重载时滞留旧代引用），应使用 4 参 `bindService(intent, flags, Executor { it.run() }, conn)`；含内锁、套接字 `Os.shutdown()` 或线程池任务的 `stop()` 严禁包在全局 `lifecycle.lock` 监视器内执行，防止与 Hook 追踪锁形成嵌套死锁；对 `PairService` BLE Binder、`stopService`、`ContentProvider` 等外部 OEM 调用一律放在内部状态锁之外执行，并在在途回调计数退场门控中强制执行有界超时释放，避免单一卡死回调阻塞整轮 `onHotReloading()`。
- **延时 `Handler.postDelayed` 逃逸防护与 `ACTIVE -> PREPARING -> CLOSED` 单向封口**：`MainThreadRuntimeBarrier` 只排空当前已到期的 Looper 消息，**无法拦住未来才到期的 `postDelayed` 回调**（例如防抖同步或 800ms 状态收敛复核）；一旦 `onHotReloading()` 返回 `true` 后延时任务才触发，旧代闭包就会在退场后复活并残留 `ClassLoader`。标准做法：为每代分配私有 `syncToken = Any()`，所有延时任务经 `postAtTime(r, syncToken, uptime + delay)` 投递；配合 `ReentrantLock + Condition` 单向状态机（`ACTIVE -> PREPARING -> CLOSED`），在 `prepare()` 时先切 `PREPARING` 并原子调用 `handler.removeCallbacksAndMessages(syncToken)`、锁外等待在途回调完成；若 `abort()` 则切回 `ACTIVE` 并重放一次状态同步；进入 `CLOSED` 后永久封口，任何迟到回调均直接空操作返回。
- **多进程 `Application.onCreate()` 冷启回刷守卫、前窗热重载交接与 Direct Boot 对称性**：当目标包在 `Application.onCreate()` 中对**全部进程**（含被动哨兵子进程）无条件重置共享系统开关或组件状态（如设备互联多进程重置 `supportDistFiles`）时，须在 `onPackageReady` 安装跨进程轻量前置守卫：① 非主进程在功能关闭时保持零额外 Hook；② 若热重载恰好落在 `onPackageReady` 与 `Application.onCreate()` 窗口之间，新代 `onHotReloaded()` 须交接/恢复该前置守卫而不能简单卸掉丢空；③ 在被动进程或 `onCreate()` 之前尚未初始化主进程安全模式客户端时，必须在 OEM 工作线程中经权威 Provider 契约实时校验安全模式；④ 确保常规冷启动、Direct Boot 解锁与 `onHotReloaded()` 三条路径对主进程功能生命周期执行完全对称的恢复。
- **HyperOS SystemUI 息屏自动深浅色切换（`MODE_NIGHT_AUTO` / `MODE_NIGHT_CUSTOM`）与多控制器热重载契约**：HyperOS SystemUI 不向 `ComponentCallbacks` 转发 `Application.onConfigurationChanged`，且 `ConfigurationControllerImpl.onConfigurationChanged` 在仅 `uiMode` 变更时不清理 `AppIconsManager` 缓存或 `ExpandedNotification.mAppIcon`（`IconManager` 亦仅监听 `onMiuiThemeChanged`），同时 HyperOS 4 存在主/副屏多个 `ConfigurationControllerImpl` 实例。正确范式：① 通过 API 102 `replaceHook` 挂载 `ConfigurationControllerImpl.onConfigurationChanged`，以传入的 `Configuration` 作为权威 `uiMode`（`preferDeliveredConfig`）修复预切换竞态；② 在 `chain.proceed()` 之前同步清理**经合约核实的**原生图标缓存（全用户槽位 + 具名辅助缓存，严禁盲清未知 `SparseArray`/`Map` 宿主字段）与存活管道 `mAppIcon`；③ 将 `IconManager.updateIconsSafe` 按每帧有界分片（如首帧 16 条、超出部分每帧 16 条并带世代/停止取消）执行以防大通知队列主线程 ANR；④ 以 `(stamp, deliveredNightMask, paletteRevision)` 对多控制器实例与延迟回调做零 IPC 去重（始终优先读已投递权威 `nightMask` 而非滞后的 `context.resources.configuration`），并短路已找到的 owner 扫描；⑤ 退场时同步向子状态栏运行时发 `requestStop()` 并在 `worker.join` 捕获 `InterruptedException` 恢复中断标志。
- **异步 RPC Worker 队列排空与宿主 UI Listener 退场解绑**：当宿主内注册了 `BroadcastReceiver` + 独立 `HandlerThread` 处理跨进程 RPC 时，`prepareForHotReload()` 必须：① 拒绝从 `workerThread` 自身重入（防自锁）；② 先在状态锁外 `unregisterReceiver()` 阻断新请求；③ 在锁外同时等待活跃回调闸门归零 **并**通过 `MainThreadRuntimeBarrier` 排空 `workerHandler` 上已入队的历史消息；④ 进入 `commit` 时先 `quitSafely()` + 有界 `join`，若超时仍存活再降级 `quit()` + `interrupt()` + 二次 `join`，并仅在确认线程已退出后清空持有引用。若宿主 Hook 曾向宿主设置入口/弹窗注入 `Dialog` 或 `OnClickListener`，退场时必须显式置空/注销该 listener，防止宿主 UI 反拉旧代 `ClassLoader`。
- **延后事件重放走 OEM 原生 `Message.what`（零模块闭包滞留）**：若拦截并延后宿主事件（例如等待媒体 `IS_PENDING=0` 后重放剪贴板同步），重放时优先向宿主原有 `Handler` 投递 OEM 原生 `Message.obtain(handler, MSG_NATIVE_WHAT, ...)` 而非 `handler.post { moduleLambda() }`，彻底避免 API 102 热重载后宿主 Looper 队列仍持有旧代匿名闭包。
- **`system_server` 跨 UID 保护广播与 `KeyguardLockedStateListener` 退场对称性**：在 `system_server`（UID 1000）中监听由非 UID 1000 系统组件发出的受保护广播（典型如 `com.android.systemui` 发出的 `Intent.ACTION_USER_PRESENT`）时，若传 `Context.RECEIVER_NOT_EXPORTED`，Android `BroadcastSkipPolicy` 会直接以 `Exported Denial` 静默丢弃广播，导致息屏/充电亮屏或解锁后的状态恢复静默失效。须在清除调用方身份后以 `Context.RECEIVER_EXPORTED` 注册接收器，并配合 `KeyguardManager.addKeyguardLockedStateListener(Executor, listener)` 覆盖无锁屏密码亮屏与锁屏态切换；API 102 `onHotReloading()` 退场时须在状态锁外同时移除 `KeyguardLockedStateListener` 与 `unregisterReceiver` 再排空监控 `HandlerThread`（`abort()` 失败回滚时双路对称恢复）。
- **零 Hook 进程与历史只含 `close()` 的宿主**：前者直接 O(1) 返回 `true`；后者暂不放进可回滚 `prepare`，仅放在 `setSavedInstanceState` 成功后的 `commit` 阶段执行并把失败标为 `restartRequired`，避免拒绝路径提前弄死旧代。

---

## 3. 退役 DEX 回收分层策略（Android 15–17 / ART API 37）

Android ART 中，旧 `ClassLoader` 变成不可达并**不**自动等价于匿名 DEX 映射 `[anon:dalvik-DEX data]` 立即卸载；`DexFile.finalize()` 只尝试关闭一次，失败会抛出 `java.lang.AssertionError: Failed to close dex file in finalizer.` 并在重度常驻服务积累数 GiB ZRAM 占用。按模块体量与目标进程特性分两层处理：

### Tier 1：轻量代际台账 + 延迟错峰 GC 提示（适合 KeiHome 等精简 Java 宿主）
- 在 `savedInstanceState` 仅维护引导类台账 `RetiredGenerationLedger`（记录每代 ID、时间戳与 `WeakReference<ClassLoader>`，严格校验字段精确类，设置上限如 `MAX_PENDING = 16`）。
- 新代 `onHotReloaded()` **不阻塞 Binder 线程**：在有界可排空守护线程中先静默等待一段 settle 窗口（如 `>= 250ms–5s`）避开交接帧，再跑 `ModulePlatformRoots` 栈物化；仅在非 `system_server` 且较安静的应用宿主（且达到阈值或间隔周期）触发一次 `Runtime.getRuntime().gc()` 提示，不靠高频强 GC 换回收。

### Tier 2：重度多作用域常驻服务的安全 `DexFile.close()`（KeiMi 模式，API 37 硬规则）
如果需要在宿主中主动调用 `DexFile.close()` 防止常驻服务（SystemUI / 互传 / 跨设备服务）DEX 无限积压，**必须全部满足以下 6 条缺一不可的条件**：

1. **禁止使用 `Reference.get()` 轮询存活**：存活探测全部改用 Java 16+ / Android **`Reference.refersTo(null)`**，避免在 R8/JIT 栈帧上短暂重新延长旧加载器生命周期。
2. **禁止仅凭 `WeakReference` 清空关闭 DEX**：在 HyperOS 4 / ART API 37 上，`WeakReference` 清空时 ART 并发线程可能仍在 `ConcurrentCopying::ReclaimPhase → ClassLinker::CleanupClassLoaders → ClassHierarchyAnalysis::ResetSingleImplementationInHierarchy` 阶段遍历该加载器。此时立刻调 `DexFile.close()` 会直接导致 **SIGSEGV 崩溃**（使 SystemUI 进入 LSPosed 安全模式）。
3. **必须建立“虚引用 + 完成 GC 屏障”**：
   - 先观测到配对的 **`PhantomReference`** 清空；
   - 记录此刻 `Debug.getRuntimeStat("art.gc.gc-count")` 完成 GC 次数，**本次观察不关闭**；
   - 直到后续某次读取到 `art.gc.gc-count` **严格大于**屏障建立时的计数（计数缺失、解析失败或回退时重设屏障且不关闭），才允许在无队列锁的背景下调用公开 `DexFile.close()` 并核对 `mInternalCookie` 是否清零。
4. **有预算 + 进度记账的后台 GC 提示 + 静默窗口**：
   - 只有在队列出现 `postAdoptQuietMillis`（例如 **≥ 5 秒 + 按 PID 抖动**）之后才允许安排后台提示，彻底把 `77–108ms` 的 STW 停顿移出多进程并发自动热重载交接窗（避免把缓存态进程推向 UMMS 回收）。
   - 无实际进度（既未新清弱/虚引用也未真实关掉 DEX）时严格封顶次数（如普通 2 次 + ≥4 代时备用 2 次，冷却 ≥ 30 秒，且**绝不因再次热重载而重置冷却与配额**）。
   - **框架常驻单首代隔离（针对 LSPosed 7971 应用进程 `d[0][51]` 固定 `pending=1`）**：当某强可达旧代已耗尽当前层级无进展预算时将其记入纯引导类 `stalled` 集合；仅剩 `stalled` 代时暂停主动 `aged-tail` 提示并重置 `tailDueAt`（保留 `dueAt` 冷却与被动 `ReferenceQueue` 监听，避免新代关闭后反复白打 GC，且不阻断自然 GC 清空归零）；仅在 `stalledCount <= 1` 时一次性归零普通尾量计数，使后续干净热重载旧代无需囤满 4 代即可按 `tailDelayMillis` 及时回收；一旦出现第 2 个强可达泄漏代立即封顶，绝不演变为无限 GC 循环。
5. **只关本代 `DexClassLoader` 自有 `DexFile`**：从当前模块 `BaseDexClassLoader.pathList -> dexElements -> dexFile` 只捕获模块自己的平台 `DexFile` 对象传给新代队列，绝不触碰宿主或框架的 DEX。
6. **硬容量上限保底**：保留队列上限（如 `8` 代）。到达上限且确认清理仍未收敛时，必须在修改宿主状态前返回 `false` 拒绝本次交接并保持当前活跃代运行，绝对禁止靠继续堆高上限或强改 native cookie 硬过。
