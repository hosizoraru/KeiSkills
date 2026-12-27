# libxposed API 102 官方契约、配置矩阵与真机有界排查手册

> 权威核对基线：`io.github.libxposed:api:102.0.0`、`io.github.libxposed:service:102.0.0`、`io.github.libxposed:interface:102.0.0` 源码与字节码。

---

## 1. Gradle、清单资源与 R8 标准配置

### 1.1 Gradle 依赖

```kotlin
dependencies {
    compileOnly("io.github.libxposed:api:102.0.0")
    // 宿主管理/状态读取模块 App 进程需要 service：
    implementation("io.github.libxposed:service:102.0.0")
}
```

- `api` 绝不能打包进 APK（必须 `compileOnly`）；`service` 会通过 merged manifest 自动注入 `<provider android:name="io.github.libxposed.service.XposedProvider" android:authorities="${applicationId}.XposedService" android:exported="true" />`。
- `packaging.resources.merges += "META-INF/xposed/*"` 避免多模块打包冲突。

### 1.2 `app/src/main/resources/META-INF/xposed/`

- **`module.prop`**：
  ```properties
  minApiVersion=102
  targetApiVersion=102
  staticScope=true
  exceptionMode=protective
  autoHotReload=true
  ```
- **`java_init.list`**：**严格 1 行 1 个 Java 入口全类名**（继承 `io.github.libxposed.api.XposedModule`）。未恰好声明 1 个入口类时，API 102 热重载会返回 `HotReloadResult.Status.UNSUPPORTED`。
- **`native_init.list`**（如有原生注入）：声明 `.so` 文件名（例如 `libfoo_lsp.so`），只暴露 `native_init` 符号，默认隐藏其余符号。
- **`scope.list`**：每行一个作用域包名（系统框架写 `system`）。`staticScope=true` 下，`XposedService.requestScope(...)` 申请的任何可选包也必须预先写在 `scope.list` 中；首次不想默认勾选或容易后台冻结的包，可通过代码调用 `removeScope(...)` / 按需 `requestScope(...)` 管理。

### 1.3 ProGuard / R8 边界

```proguard
-dontwarn io.github.libxposed.annotation.**
-adaptresourcefilecontents META-INF/xposed/java_init.list
-keep,allowoptimization class your.pkg.YourModuleEntry {
    *;
}
```

- 若允许混淆入口类，则使用官方 `-keep,allowoptimization,allowobfuscation public class * extends io.github.libxposed.api.XposedModule { public <init>(); }` 并配合 `-adaptresourcefilecontents META-INF/xposed/java_init.list`。
- **R8 字符串字面量陷阱**：如果模块本身也依赖 AndroidX 且启用包重定位/混淆，切勿在模块代码中把宿主 AndroidX 类名写成 `"androidx.lifecycle.MutableLiveData"` 传入 `Class.forName(...)`——R8 可能将其改写为模块自己重命名后的内部类名，导致在宿主进程内 `ClassNotFoundException`；匹配宿主方法时改用参数 `simpleName` 或方法特征识别。

---

## 2. `XposedModuleInterface` 生命周期精确契约

API 102 模块入口继承 `XposedModule`（扩展 `XposedInterfaceWrapper` 并实现 `XposedModuleInterface`），共有 **6 个回调**（注意：API 102 没有 `onModuleUnload` 或 `onSystemServerReady`）：

| 回调 | 运行世代 / 线程特性 | 关键行为边界 |
| --- | --- | --- |
| `onModuleLoaded(ModuleLoadedParam)` | 首次加载的模块代（冷启动） | 记录 `isSystemServer`、`processName`、`Process.myUid()` 判定是否激活；**不要在此处之前执行静态初始化**。 |
| `onPackageLoaded(PackageLoadedParam)` | 首次加载，Package 默认 ClassLoader 就绪时 | `system_server` 首包不走这里（由 `onSystemServerStarting` 替代，首包下 `isFirstPackage` 永不为 `true`）。 |
| `onPackageReady(PackageReadyParam)` | 首次加载，`AppComponentFactory` 就绪后 | **热重载后不会自动重放**；支持获取 `param.classLoader` 与 `param.appComponentFactory`。 |
| `onSystemServerStarting(SystemServerStartingParam)` | 首次加载，`system_server` 关键服务就绪时 | **热重载后不会自动重放**。只同步安装必需最小 Hook；其余注册与 IPC 推迟到就绪后后台执行。 |
| `onHotReloading(HotReloadingParam): Boolean` | **运行在旧代代码中**；由框架按目标串行调度（`autoHotReload=true` 安装更新，或调用 `XposedService.hotReloadModule`） | 调用前框架已冻结旧代新增 Hook 注册；已在途的 Hook 调用继续沿进入时的链快照执行。<br>返回 `true` 前必须：停止模块自有 Java/native 线程、注销外部回调与 observer/receiver、释放 JNI 全局引用并清理宿主持有的模块对象引用，再通过 `param.setSavedInstanceState(neutralState)` 传入纯引导加载器状态（传旧加载器自定义对象会抛 `IllegalArgumentException`）。<br>返回 `false` 会保留旧代运行，框架返回 `FAILED` + `message=null`；抛出异常则返回 `FAILED` + 诊断文本。 |
| `onHotReloaded(HotReloadedParam)` | **运行在新代代码中**；继承自 `ModuleLoadedParam` | 必须显式从 `param.getOldHookHandles()` 取回旧代句柄并调用 `HookHandle.replaceHook(newHooker)`（保持 `executable`、`priority`、`exceptionMode` 和 `id`）或 `unhook()`。<br>回调返回或抛出后，框架才释放其自身对旧代入口及未残留句柄的引用；类加载器与 native `.so` 回收时机由运行时决定。<br>框架**不会**调用 `UnregisterNatives`、`JNI_OnUnload` 或 `dlclose`。 |

### `HookBuilder` 与 `HookHandle` 核心点
- **`HookBuilder.setId(String)`**：同模块在同一 `Executable` 上用相同 `id` 创建新 Hook 时会原子替换旧 Hook。
- **`HookHandle.replaceHook(Hooker)`**：即使是没有 `id` 的句柄也能按句柄原位原子替换；Hook 链基于快照，在途调用不受替换瞬间影响，但**新旧两代都会短暂经历链边界，因此调用计数屏障不可省略**。
- **`XposedInterfaceWrapper.detach()` 官方陷阱**：文档虽称可用于单次初始化后脱离生命周期回调，但对于静态包级作用域进程，一旦调用 `detach()`，模块更新时框架 `runningTargets` 会保留已脱离记录并在后续每次自动热重载直接失败报错（`"The old module has already detached its entry"`），故**严禁在静态作用域进程上调用 `detach()`**。
- **`onHotReloaded()` 宿主 `ClassLoader` 恢复防 `BootClassLoader` 陷阱**：当同一宿主同时挂有框架类 Hook（如 `ApplicationPackageManager.hasSystemFeature`、`Activity`/`Window` 等）与宿主自身类 Hook 时，切忌盲取第一条旧 `HookHandle.executable.declaringClass.classLoader`——它可能是 `BootClassLoader`（或 `null`），无法加载宿主 APK 自有 DEX 类并引发 `ClassNotFoundException`。应优先取 `ActivityThread.currentApplication()?.classLoader`（或 `savedInstanceState` 透传的宿主加载器），并对每个候选加载器以目标宿主锚点类 `Class.forName(anchor, false, loader)` 验明正身后才放行。同时，若新版宿主已移除某个可选次级 Hook（目标为空），热重载的补扫/重解析判定须按 `target != null && id !in oldHookIds` 门控，避免每次热重载重复触发 DexKit 扫描。

---

## 3. `XposedService` Wire 常量、状态机与 App 侧恢复矩阵

### 3.1 Wire 常量核对（来自 `IXposedService` / `HotReloadResult` / `HookedProcess` 字节码）

| 接口 / 类 | 数值 | 枚举名 | 真实含义 |
| --- | :---: | --- | --- |
| `HotReloadResult.Status` | `0` | `SUCCEEDED` | 热重载交接成功（新 `onHotReloaded` 完成） |
| `HotReloadResult.Status` | `1` | `FAILED` | `message == null` 表示旧代 `onHotReloading()` 返回 `false`；`message != null` 表示回调或替换期间抛出异常 |
| `HotReloadResult.Status` | `2` | `UNSUPPORTED` | 目标不支持热重载（如入口数 ≠ 1、无法提供新代，或带 native `.so` 模块对已 `UP_TO_DATE` 目标同版本调用） |
| `HotReloadResult.Status` | `3` | `IN_PROGRESS` | 框架当前已有该目标的进行中事务 |
| `HotReloadResult.Status` | `4` | `PROCESS_DIED` | 目标在交接完成前已退出（与旧代拒绝完全独立） |
| `HookedTarget.State` | `0` | `UP_TO_DATE` | 正在运行当前安装代（仍需核对 `loadedVersionCode == installedVersionCode`） |
| `HookedTarget.State` | `1` | `STALE` | 仍运行旧代代码，等待/可热重载 |
| `HookedTarget.State` | `2` | `RELOADING` | 正在热重载或阻塞等待执行回调（如 cgroup 冻结） |
| `HookedTarget.State` | `3` | `FAILED` | 上一次热重载尝试失败 |

### 3.2 `XposedService` 使用注意事项
- `HookedTarget` 是瞬时快照，**不要将 `target.pid` 或 `HookedTarget` 本身当成稳定身份键**；`loadedVersionCode` 仅作诊断值。
- `HotReloadCallback.onHotReloadResult(target, result)` 可能回调在 Binder 线程，触碰 UI 须切主线程。
- **`hotReloadModule` 严禁用于同步设置修改**：配置传播统一使用 `getRemotePreferences(group)` + `OnSharedPreferenceChangeListener`。
- 调用 App 侧恢复逻辑时，先以 `[0, 250, 750, 1500, 3000, 6000] ms` 快速复核 `runningTargets`（等待框架自动扇出结束）；若仍有 `RELOADING`，改为每 `30s` 只读轮询一次，期间**暂缓自动重试其它目标，绝不与框架并发叠加**。

### 3.3 App 侧恢复决策表（按 `processName#pid` 记账，服务重连清空）

| 本地结果分类 | 条件 | 自动恢复动作 | 手动重试入口 |
| --- | --- | --- | --- |
| `SUBMISSION_FAILED` | IPC 提交抛异常，未确认送达 | 重读 `runningTargets` 后最多自动重试 **1 次** | 2 次仍未收敛才展示 |
| `CALLBACK_TIMEOUT` | 超时（关键宿主如 `40s`，可选目标如 `8s`）未收到回调 | 先重读目标最新状态；仍旧且非 `RELOADING` 时补偿 **1 次** | 2 次仍未确认才展示 |
| `FAILED_REFUSED` | `Status.FAILED` 且 `message == null` | 重读 `runningTargets`（避让已达上限提示）仅按界有限补偿 **1 次** | 仅可重试拒绝未收敛时展示 |
| `FAILED_EXCEPTION` | `Status.FAILED` 且 `message != null` | **封锁该 `processName#pid` 自动重试**，等待新 PID | 不展示常规手动按钮 |
| `UNSUPPORTED` | `Status.UNSUPPORTED` | 保持等待冷启动 | 不展示常规手动按钮 |
| `PROCESS_EXITED` / `IN_PROGRESS` | `Status.PROCESS_DIED` / `Status.IN_PROGRESS` 或 PID 已消失 | 不提交请求；继续读取新快照 | 不展示手动按钮 |

### 3.4 原地更新 `IXposedService` / `RemotePreferences` 信道分裂（Split-Brain）与自愈模式

在 LSPosed `2.2.2-log (7971)` 等版本的 `daemon.apk` 中，原地更新模块 APK 存在一个高频竞态（实测由 `MY_PACKAGE_REPLACED` 自动拉起主进程或更新完 2 秒内打开模块 App 触发）：

1. **字节码根因链**：
   - 原地安装先删除旧 `/data/app/~~OLD.../base.apk` 并触发 `PACKAGE_REMOVED`。若模块 App 在 `PACKAGE_ADDED` 完成缓存重建（约 1–2s）之前启动，AMS 的 `IProcessObserver.onProcessStarted` 会立刻通过 `LSPModuleService` 给 App 下发**旧的** `IXposedService` binder（持有旧 `LSPInjectedModuleService` channel `Q_OLD`），并将 `(packageName, uid)` 加入已送达集合。
   - 随后 `PACKAGE_ADDED` 执行 `ConfigManager.cacheModules()`：先按 `new File(oldApkPath).exists()` 清理失效缓存，把旧模块条目从内存映射移除；紧接着重新构建新条目时，因旧条目刚被移除而查表得 `null`，未能复用 `Q_OLD`，于是新建了 **`Q_NEW`**；缓存完毕补发 binder 时又因已送达集合已含 `(packageName, uid)` 而跳过了正在运行的模块 App。
   - 随后的自动热重载把新条目（`Q_NEW`）下发给 `system_server` / `SystemUI` / `ThemeManager` 等全部宿主，所有宿主的 `getRemotePreferences(group)` 监听器都注册在 `Q_NEW` 上，且 `framework.dex` 的 `LSPosedRemotePreferences` 仅在首次构造时读一次 SQLite 快照、此后纯靠 `Q_NEW` 推送刷新本地内存 `Map`。
   - **现象与假阳性陷阱**：模块 App 仍永久持有指向 `Q_OLD` 的 `IXposedService`。后续所有 `edit().commit()` 都能成功写进 `modules_config.db`（单例写库），但广播全发往 0 监听者的 `Q_OLD`——导致**全部远程配置通道静默失联**；若某个状态查询请求刚好抢在宿主热重载首次 `getRemotePreferences` 前落库，首查会靠 SQLite 初始快照偶发成功，紧接着下一轮轮询（如 10s 后）便永久卡死在“状态查询超时”。
2. **无副作用自愈设计（不杀 UI 进程、不依赖 Root、修复全部远程配置组）**：
   - **绑定元数据**：`FrameworkConnection` 为每次 `onServiceBind` 分配单调 `generation` 与 `boundAtWallMs`（仅用纯 JVM `System.currentTimeMillis()`，不破坏 JVM 单测）。
   - **双触发受控策略（`StaleServiceBinderPolicy`）**：
     - **主动路径（`POST_UPDATE_SETTLED`）**：当 `lastUpdateTime > firstInstallTime` 且 `boundAtWallMs - lastUpdateTime in -5s..25s`，或在同代绑定上曾观测到 `system` 非当前版本 `UP_TO_DATE`（抗 NTP 时钟跳变），一旦 `FrameworkSnapshot` 观测到 `system` 达到当前 `versionCode` 的 `UP_TO_DATE`（严格证明 daemon 缓存已落定 `Q_NEW`），立即触发一次换绑，不等查询超时即可恢复全部远程配置组。
     - **兜底路径（`RUNTIME_STATUS_TIMEOUT`）**：若 `system` 已 `UP_TO_DATE` 仍状态查询超时，在 `15s` 冷却、每 `generation` 至多 1 次、连续失败上限 2 次（成功即重置）约束下补一次换绑，避免在其他框架或宿主真异常时死循环。
   - **标准进程观测补发机制**：在 `AndroidManifest.xml` 声明不导出、同 UID 独立进程服务（如 `android:process=":binder_refresh"`、`android:exported="false"`）。触发换绑时主进程短时 `bindService` 拉起新 PID → AMS 触发标准 `IProcessObserver.onProcessStarted` → LSPosed 对新 `(uid, pid)` 执行强制补发（绕过已送达集合，并按新模块对象身份创建指向 `Q_NEW` 的新 `IXposedService`）送达主进程 `XposedProvider`（实测 ~400–450 ms）→ 主进程观测到 `generation` 递增（或 2.5s 超时）后 `unbindService` → 辅助服务在 `onUnbind`/`onDestroy` 延迟 150 ms 调用 `Process.killProcess(Process.myPid())` 退出，避免残留缓存进程并确保下次仍能获得新 PID。
   - **配套工程护栏（缺一不可）**：
     - `Application.onCreate()` 须以 `!Process.isIsolated() && Application.getProcessName() == packageName` 门控主进程初始化，禁止 `:binder_refresh` 触发 MMKV / 日志采集 / `XposedServiceHelper.registerListener`。
     - ViewModel 切换 `XposedService` 时必须 `cancel()` 旧代共享 `Deferred`（如 `runtimeProbe` / `frameworkRead`），立刻释放串行 `mailboxMutex`，避免新 binder 被旧 `Q_OLD` 探针卡住整个超时窗；等待共享 `Deferred` 的轮询协程须用 `try { await() } catch (CancellationException) { currentCoroutineContext().ensureActive() }` 吸收被替代取消，不误杀页面轮询循环。
     - 各设置页（如 30s 轮询页）应通过 `FrameworkConnection.service.collectLatest` 驱动读取，换绑后立刻重读而非在空白 reset 态空等完整轮询周期。

---

## 4. 真机有界排查 Cookbook（ADB + LSPosed + ART/HyperOS）

> **命令铁律**：所有设备命令必须显式传 `-s <serial>`，带超时保护（`timeout 15`），`logcat` 必须带 `-d -t N` 或 `-T`，严禁无界流式管道、`pidof` 或对大目录递归扫全盘。

### 4.1 查 LSPosed 服务与模块日志（含轮转防丢）

```bash
# 1. 列出并截取最新 verbose 日志中的热重载结果（按需替换包名关键字）
adb -s "$SERIAL" shell "timeout 15 su -c 'f=\$(ls -1t /data/adb/lspd/log/verbose_*.log | head -n 1); echo FILE=\$f; tail -n 1500 \"\$f\" | grep -E \"Auto hot reload|Start hot reload|Loading module <pkg>|detached|Error when calling\"'"

# 2. 查模块自打退场/交接/回收日志（modules_*.log）
adb -s "$SERIAL" shell "timeout 15 su -c 'f=\$(ls -1t /data/adb/lspd/log/modules_*.log | head -n 1); echo FILE=\$f; tail -n 1500 \"\$f\" | grep -E \"Hot reload deferred|retired|adopted|atomically replaced|Retired module DEX|cleanup\"'"

# 3. 开发者模式 LSPosed 可直接读状态 JSON
adb -s "$SERIAL" shell "timeout 15 su -c '/data/adb/modules/zygisk_lsposed/lspctl --json status && /data/adb/modules/zygisk_lsposed/lspctl --json module show <pkg>'"
```

*注*：LSPosed 日志存在中途文件轮转（inode 切换）及偶发非 UTF-8 字节；脚本捕获长窗口时应跟踪 `(inode, offset)`（`exec 3< path`）并用 `errors="replace"` 解码。此外，向 9+ 个常驻宿主并发热重载大体积未混淆 Debug APK（如 `>100 MB`）时，LSPosed 日志守护进程可能短暂丢弃突发中间业务日志（可通过同一宿主进程日志序号后缀的十六进制跳号如 `-22c -> -237` 核实）；此时即便 `Auto hot reload succeeded` 全员通过，强依赖单条业务子串的自动化部署门禁仍可能误判超时回滚。正式热重载验收应优先使用 R8 混淆后的精简 Release APK，排障时对照 `verbose_*.log` 序号跳号区分“日志突发丢行”与真实交接失败（`status=1/4`、`Hot reload deferred`）。

### 4.2 区分 `status=4 (PROCESS_DIED)` 是否为系统内存回收

```bash
adb -s "$SERIAL" shell "timeout 15 dumpsys activity exit-info <target_pkg> | head -n 80"
adb -s "$SERIAL" logcat -d -b events -t 400 | grep -E "am_kill|umms_"
adb -s "$SERIAL" logcat -d -b main -t 400 | grep -E "Killing .*:.*umms_|lowmemorykiller|OutOfMemory"
```

### 4.3 排查长期卡在 `RELOADING` 是否为 cgroup 冻结

```bash
# 1. 按实际挂载点动态解析 PID 的 cgroup 路径（绝不硬编码 /sys/fs/cgroup/...）
adb -s "$SERIAL" shell "timeout 15 su -c '
  pid=<PID>
  cat /proc/\$pid/cgroup 2>/dev/null
  rel=\$(awk -F: \"NR==1{print \\\$NF}\" /proc/\$pid/cgroup 2>/dev/null)
  for m in /sys/fs/cgroup /dev/cg2_bpf; do
    if [ -f \"\$m\$rel/cgroup.freeze\" ] || [ -f \"\$m\$rel/cgroup.events\" ]; then
      echo \"MOUNT=\$m\$rel\"
      cat \"\$m\$rel/cgroup.freeze\" \"\$m\$rel/cgroup.events\" 2>/dev/null
    fi
  done
'"
```

- 看到 `cgroup.freeze=1` / `frozen 1` 即确认被内核/OEM 冻结；AMS 的 `isFrozen=false` 不能排除内核级冻结。
- 注意：`debuggerd -b <pid>` 等采样信号本身可能临时改变冻结/调度状态，采样后突然恢复不能误判为普通解冻；对于可启动普通 App，通过正常点开 Launcher 入口唤醒即可在 ~100–200ms 完成交接，切忌写 freezer 文件。

### 4.4 安全校验宿主 PID 连续性（禁用 `pidof`）

```bash
# 核对 PID 身份 + 父 PID + start_tick（以 ") " 切分 /proc/<pid>/stat 后取第 2 项 ppid 与第 20 项 starttime，避免 comm 含空格导致偏移）
adb -s "$SERIAL" shell "timeout 15 su -c '
  for p in /proc/[0-9]*; do
    cmd=\$(tr \"\\0\" \" \" < \"\$p/cmdline\" 2>/dev/null)
    case \"\$cmd\" in
      *system_server*|*com.android.systemui*|*com.miui.home*)
        stat_tail=\$(awk -F\"\\\\) \" \"NF>1{print \\\$2}\" \"\$p/stat\" 2>/dev/null)
        ppid=\$(echo \"\$stat_tail\" | awk \"{print \\\$2}\")
        start=\$(echo \"\$stat_tail\" | awk \"{print \\\$20}\")
        echo \"\${p#/proc/} | \$cmd | ppid=\$ppid start=\$start\" ;;
    esac
  done
'"
```

### 4.5 诊断旧代 DEX 映射与强引用根（无 `-g` 采堆）

```bash
# 1. 统计匿名 DEX 映射基线（Size 为虚拟映射，PSS/SwapPSS 为实际与交换占用）
adb -s "$SERIAL" shell "timeout 15 su -c 'awk \"/\\[anon:dalvik-DEX data\\]/{in=1; s=0; p=0; sw=0; next} in && /^Size:/{s+=\\$2} in && /^Pss:/{p+=\\$2} in && /^SwapPss:/{sw+=\\$2} in && /^VmFlags:/{in=0} END{printf \\\"DEX Size=%d KiB Pss=%d KiB SwapPss=%d KiB\\\\n\\\", s, p, sw}\" /proc/<PID>/smaps'"

# 2. 追热重载泄漏根时严禁加 -g（-g 会先强制 Full GC 把等待队列掩盖掉）
adb -s "$SERIAL" shell "timeout 15 am dumpheap <PID> /data/local/tmp/reload_audit.hprof"
```

### 4.6 仪器测试退出码陷阱核对

`adb shell am instrument` 在目标进程因 Provider 发布超时崩溃时仍可能以退出码 `0` 结束；脚本和人工核验都必须同时断言输出包含 `OK (<N> tests)` 与 `INSTRUMENTATION_CODE: -1`，且不含 `Process crashed` / `FAILURES!!!`。

### 4.7 核验 `RemotePreferences` 是否发生原地更新信道分裂

```bash
# 1. 对照 verbose_*.log 中“下发模块 binder”与“PACKAGE_ADDED / 热重载”的毫秒顺序
adb -s "$SERIAL" shell "timeout 15 su -c '
  f=\$(ls -1t /data/adb/lspd/log/verbose_*.log | head -n 1)
  tail -n 2500 \"\$f\" | grep -E \"LSPosedModuleService|handlePkgIntent.*<pkg>|Loading module <pkg>|Runtime status:|request notification\"
'"

# 2. 核实辅助换绑进程未驻留（仅主进程存活）
adb -s "$SERIAL" shell "timeout 15 su -c 'ps -ef | grep <pkg> | grep -v grep'"
```

- 若 `sent module binder to <pkg>` 早于 `PACKAGE_ADDED` 且其后无二次 `sent module binder`，而宿主热重载完成后 `modules_config.db` 有新请求时间戳却零 `request notification` 日志，即可 100% 确诊信道分裂。
- 验收修复时，应看到主进程保持同 PID、`sent module binder` 在辅助进程拉起 ~400ms 后补发一次、辅助进程随后消失，且宿主在随后的连续多轮查询中稳定收到 `request notification` 并快速返回。

---

## 5. 热路径减负、`deoptimize` Fail-Closed 与锁外偏好连接

在 `system_server`、`SystemUI` 等高频宿主中维护长期稳定的 API 102 钩子时，以下三条经跨项目实证的工程规范能显著降低热路径抖动与静默失效风险：

1. **小私有系统方法钩子必须检验 `XposedInterface.deoptimize()` 返回值与退场竞态**：
   - Hook `system_server`/`SystemUI` 中的小私有或高频辅助方法（如 `StatusBarManagerService.gatherDisableActionsLocked` / `manageDisableListLocked`、`Task.updateTaskDescription` 调用的 `notifyTaskDescriptionChanged`、`SplashViewBuilder.build` 调用的 `createIconDrawable`、控制中心或启动遮罩内部方法）时，ART AOT/JIT 可能已把被钩方法内联进调用方（包括编译器生成的 `-$$Nest$m*` 合成访问器）。
   - 必须枚举并反优化**全部已认证调用方**（含方法与构造器，`target.getCallers()`，避免只反优化被钩方法本身而漏掉调用方），**检查每个 `deoptimize(executable)` 的布尔返回值**并按 `succeeded == attempted` 区分 `INFO`/`WARN` 上报；若强依赖调用方不内联（如 `build -> createIconDrawable`），须在安装配对钩子**之前**校验 `check(deoptimize(caller))` 实现 fail-closed；若宿主已在安装竞态中进入 `stopped`/退场态并刚解绑句柄，则直接跳过 `deoptimize()`。
2. **热路径零分配 `XposedReflectionCache`、锁外反射与日志零反射门控**：
   - 避免在高频 Hook 回调或 `ATMS`/`WMS` `mGlobalLock` 锁内重复调 `getField`/`getMethod`/`getDeclaredField` 或拼装 `Pair`/字符串作为缓存 key；使用归属当前模块代次（绝不挂入宿主 `ClassValue`）的 `XposedReflectionCache`（`Class<*> -> memberName` 两级 `ConcurrentHashMap`，零参查询复用静态 `NO_PARAMS` 空数组避免 vararg 分配，`MISSING` 哨兵缓存未命中，保留重载歧义回调），并把静态方法/锁字段的首次反射移到 `synchronized(mGlobalLock)` 之外。
   - 当模块调试日志处于关闭状态时，必须短路跳过一切仅服务于日志输出的反射读取、`Handler.post`、Flow 收集或字符串格式化；并且**模块日志开关自身的 `OnSharedPreferenceChangeListener` 也必须在 `onHotReloading()` 中完整注销**，防止其成为漏网的旧代 ClassLoader 泄漏根。
3. **严禁在 `system_server` / WMS / `StatusBarManagerService` 全局锁内连接或重试 `RemotePreferences`**：
   - 当 Hook 落在持有系统全局锁（如 WMS `mGlobalLock`、`StatusBarManagerService.mLock`）的同步回调中时，绝不可直接在锁内调用 `getRemotePreferences(...)` 或触发同步重连。
   - 标准做法：在锁内仅做轻量 `AtomicBoolean.compareAndSet(false, true)` 防重入标记并 `Handler.post` 到服务自有 `Handler` 线程，在锁外以节流间隔（如 5 s）完成偏好连接、读取不可变快照并重新加锁应用；偏好不可读时一律 fail-closed 保持系统原生行为。
4. **HyperOS 4 多模块共享 `SystemUI` 视图与 `displayId` 协议兼容**：
   - **多状态栏位掩码（`1 << 24 = 0x01000000`）**：当其它模块（如 `MiuiBackGestureHook` 状态栏跟随）在 Android 17 启用 `BarFollowAnimationUtils.MULTIS_STATUSBAR_ENABLED()` 时，HyperOS `BarFollowAnimationImpl.getDisplayIdWithStatusIdBit` 会把所有非桌面 App 的 `onSystemBarAttributesChanged` 的 `displayId` 编码为 `0x01000000` 且未掩码透传到 `NavigationBar`。判断主屏时严禁硬比 `arg0 == Display.DEFAULT_DISPLAY`，必须掩码 `(raw and 0x00FFFFFF) == Display.DEFAULT_DISPLAY && (raw ushr 24) in 0..1`，否则所有 App 前台归属更新都会被静默丢弃。
   - **瞬态软画布截图保护**：其它模块做最近任务跟随动画时可能对 `NavigationBarFrame` 调用 `view.draw(new Canvas(softwareBitmap))`，产生 `canvas.isHardwareAccelerated == false` 但 `view.isHardwareAccelerated == true` 的瞬态回调。拦截 `onDraw` 的硬件 `ViewOverlay`/玻璃渲染器绝不可把这类瞬态软绘制当作永久降级并 `release(view)`，否则每次上滑都会销毁重建原生玻璃 Overlay 并触发 1 帧实色闪烁；应保持原硬件绑定存活，并在软画布上仅绘制轻量替代视觉或透传。
5. **短生命周期/冷启动宿主（如 `com.android.intentresolver:chooser`）的延迟初始化实例补收与合成项退场门控**：
   - 当模块按宿主启动时序规范把反射/DexKit 解析移出 `Application.onCreate` 放入异步延迟初始化器（`HostStartupDeferredInitializer`）时，系统分享页（`ChooserActivity`）等冷启动瞬态宿主往往在异步初始化结束前就已完成 `Activity.onCreate` / `onResume` 渲染，导致纯靠生命周期 Hook 漏接首次启动实例。
   - 正确做法：异步解析完成并切回主线程提交钩子时，主动扫描当前进程 `ActivityThread.currentActivityThread().mActivities` 中已存活的目标 `Activity` 实例，幂等补挂一次绑定/渲染链路（记录弱引用或实例级状态表防重入），并在 `onDestroy` 与 `onHotReloading()` 中完整拆除自定义视图与监听器。
   - 若模块向宿主列表/适配器注入合成对象（例如系统分享设备栏中的自定义设备项），所有适配器与点击拦截回调必须包在代次门控（如 `HookHotReloadCallGate.runGuarded(fallback = ...)`）中：一旦进入退场窗口，立即停止注入新合成项并对残余回调走原生降级路径，同时主动从存活适配器剔除已注入合成项并通知刷新，彻底消除退场竞态与跨代对象残留。
6. **`HookGroup` 回滚所有权、可选形态钩子隔离与 `system_server` 冷启动 Fail-Closed 探测**：
   - 必须在 `install()` **最顶部**即构造 `HookGroup(xposed, oldHooks)`（并将预检契约与状态在构造器内急切初始化，避免 `lateinit var` 竞态），确保任何预检或反射异常都能正确回滚全部 `oldHooks`，不会在降级到诊断桥时遗留未卸载旧钩子。
   - 针对**仅在特定形态存在的次级钩子**（如 Pad 专属 `PadTransToSplitActivity.onCreate(Bundle)`），必须把 `Class.forName(..., false, classLoader)` 连同反射校验与挂钩一起包入独立隔离边界：仅对 `ClassNotFoundException` 静默跳过，对 `LinkageError`（如 `NoClassDefFoundError`）与 `Exception` 记 `WARN` 且绝不连坐回滚核心主钩子；同时保持外层事务的 `removeUnreplacedOldHooks()`，确保旧代残留的可选钩子句柄仍能被清理。
   - 在 `system_server` 中依赖目标 APK 某个组件存在性的特性解锁运行时（例如早期 `ThemesFold 80.8.4.0` 缺失 `MiuiModIconService`），冷启动门控必须严格 **fail-closed**（要求 `cachedAvailable == true`，严禁把 `null` 当作 `!= false` 放行）；服务存在性探测必须在锁外执行并用 `Binder.clearCallingIdentity()` / `restoreCallingIdentity()` 清理调用者身份，`stop()` 退场时将 `cachedAvailable` 重置为 `null` 以保证热重载后重验当前 APK。
7. **跨形态非导出 Activity 的鉴权跳板桥接（`FLAG_ACTIVITY_FORWARD_RESULT` + API 102 退役防挂死）**：
   - 当某形态 OEM APK 将原导出目标页改为 `exported="false"`（如 HyperOS Pad `ThemeDetailActivity`）并改由导出的透明跳板 Activity（`PadTransToSplitActivity`）接管外部 URI 时，客户端须用 `PackageManager.MATCH_DISABLED_COMPONENTS` 按 `COMPONENT_ENABLED_STATE_ENABLED > DISABLED* > info.isEnabled` 优先级精确区分 `EXPORTED_ENABLED`、`PRIVATE_ENABLED`、`DISABLED`、`MISSING`，**仅**在目标为 `PRIVATE_ENABLED` 且跳板为 `EXPORTED_ENABLED` 时走桥接（绝不试图经桥修复真正被禁用的目标组件）。
   - 宿主跳板 `onCreate(Bundle)` 钩子必须将 **`gate.enter()` 置于 `chain.proceed()` 之前**（与其余钩子保持同一退役排空契约）；若入口 `gate.enter()` 返回 `false`（热重载退役切换窗），先执行 `chain.proceed()`，再仅用标准 SDK API 判断若为本模块发起的桥接请求，立即 `setResult(RESULT_CANCELED); finish()` 防止透明跳板挂死。
   - 严防 Intent Redirection：必须通过 API 34+ `launchedFromPackage == BuildConfig.APPLICATION_ID` 与 `launchedFromUid == getPackageUid(...)` 双重鉴权；在读 extras 前先处理 `!extrasReadable`（避免 `BadParcelableException` 导致关键键为 `null` 误走 `Ignore` 挂死）；对重建（`savedInstanceState != null`）或白名单校验失败一律 `setResult(RESULT_CANCELED); finish()`；仅用白名单字段从零构造显式目标 `Intent` 并附带 `Intent.FLAG_ACTIVITY_FORWARD_RESULT`（严禁加 `FLAG_ACTIVITY_NEW_TASK` 或透传原始 flags/`clipData`/`selector`/多余 extras），并在 `finally` 中无条件 `finish()`。
