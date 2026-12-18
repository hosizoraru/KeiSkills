# 外部社区参考备忘（非权威，待实战核验）

> **权威性声明**：本文件收录的条目整理自外部开源 Skill 仓库的经验总结，**不构成本技能的一手权威结论**。遇到与实机现象、目标框架行为或本地依赖不一致时，一律以**本地实际解析的 `libxposed` JAR/AAR 字节码、上游源码以及 KeiHome / KeiMi 实机实证**为准；在后续实战中得到验证或证伪后，应直接原地更新核验状态或迁入主规范。

---

## 1. 来自 `sakura520222/skill` 的参考要点

- **出处**：[sakura520222/skill](https://github.com/sakura520222/skill) → `skills/lsposed-module-dev`（版本 `1.0.0`，快照核对日期 `2026-12-03`）

### 1.1 Direct Boot 前瞻兼容（`libxposed:service` `102.0.1`+）
- **原出处**：`skills/lsposed-module-dev/references/service-ipc.md`（援引 `libxposed/service` `master@0cfe0a4c` / `4eca9b61`）
- **核验状态**：已于 `2026-12-15` 对照上游源码确认 `service/src/main/AndroidManifest.xml` 在 `master` 已给 `XposedProvider` 添加 `android:directBootAware="true"`（此时尚未发布 `102.0.1` 到 Maven Central）；**尚未在 KeiHome 真机升级验证**。
- **参考结论**：
  - 升级到包含 `directBootAware="true"` 的 `libxposed:service` 后，设备重启**首次解锁前**框架即可拉起 `XposedProvider` 并执行 `Application.onCreate()` 与 `onServiceBind()`。
  - `Application.onCreate()` 与早期服务监听回调**不得**无条件访问凭据加密存储（CE，如默认 `MMKV`、默认 `SharedPreferences`、默认 `filesDir`），否则在未解锁阶段崩溃。
  - 早期确实需要持久化状态时改用 `context.createDeviceProtectedStorageContext()`（DE 存储），常规 CE 初始化须以 `UserManager.isUserUnlocked` 守卫（KeiMi 已有 `SafetyModeStore` / `UserUnlockGate`；KeiHome 升级 `service` 前须补齐 `KeiHomeApplication` 的解锁守卫）。

### 1.2 `libxposed` API 102 细粒度语义与常见陷阱
- **原出处**：`skills/lsposed-module-dev/references/lifecycle-hooks.md`、`service-ipc.md`、`quick-start.md`、`troubleshooting.md`（援引 `libxposed/api@79b75b49`、`libxposed/service@0cfe0a4c`）
- **核验状态**：**部分已由上游 Javadoc 说明，但多数尚未在 KeiHome / KeiMi 全场景逐项实测**；调用前对照当前解析 JAR/Javadoc。
- **参考结论**：
  - **`chain.proceedWith(newThis, newArgs)` 语义**：仅改变当前链后续使用的 `this` 实例，**不会**改变 `chain.executable`，也**不会**动态派发到子类重写实现；需要虚方法动态派发时须改用 `Invoker`。
  - **`Invoker` 高级模式**：支持 `Invoker.Type.ORIGIN`（跳过全部 Hook）、`Invoker.Type.Chain(maxPriority)`（从指定优先级续跑链），以及 `invokeSpecial`（类似 JNI `CallNonVirtual`）与 `newInstanceSpecial`（仅跑父类构造器，子类字段未初始化，慎用）。
  - **`hookClassInitializer` 前置条件**：必须通过 `Class.forName(name, false, param.classLoader)`（`initialize = false`）获取 `Class<?>`；一旦类先完成初始化，`<clinit>` Hook 永远不会触发。
  - **框架严重错误不吞错**：`XposedFrameworkError` 及其子类 `HookFailedError` 继承自 `java.lang.Error`（非 `RuntimeException`），代表框架底层异常，业务代码不应 `catch` 吞错掩盖。
  - **`RemotePreferences` 监听细节**：`targetSdk >= 30` 时 `clear()` 会回调 `key == null` 的 `onSharedPreferenceChanged`，监听器须对 `key` 判空；且内部用 `WeakHashMap` 存监听器，宿主侧必须由存活对象强引用该监听器防止被 GC 静默回收。
  - **`staticScope` 与特殊作用域**：`staticScope=true` 但 `scope.list` 为空时框架会忽略 `staticScope`；绑定 `system_server` 须写虚拟包名 `system`（写其内部共享进程包名如 `com.android.providers.settings` 不会触发注入），而 `android` 代表运行在独立进程中的系统组件。
  - **R8 / 打包细节**：`libxposed:service` 仅 `compileOnly` 引用 `androidx.annotation`，纯精简无 AndroidX 工程开 R8 需补 `-dontwarn androidx.annotation.**`；切勿照抄官方 example 的 `packaging.resources.excludes += "**"`（会误删 Kotlin/DexKit 元数据），仅保留 `merges += "META-INF/xposed/*"`。

### 1.3 DexKit 2.3.1 查询性能与打包备忘
- **原出处**：`skills/lsposed-module-dev/references/reflection-dexkit.md`（援引 `LuckyPray/DexKit@57701b7f` / `2.3.1`）
- **核验状态**：**性能数字来自 DexKit 官方基准摘录，待在本项目宿主 APK 上按需实测**（“宿主内禁止长期持有 `DexKit`、释放调用 `close()`/`destroy()`”已与主规范交叉核实）。
- **参考结论**：
  - 优先先 `findClass` 再链式 `findMethod` / `findField`，避免在 `findMethod` 里写重型 `declaredClass` 条件（否则对 DEX 内每个方法重复评估类条件，官方示例耗时差异可达数秒 vs 数十毫秒）。
  - 善用 `searchPackages` / `excludePackages` 缩小范围，多字符串查找合并为 `batchFindClassUsingStrings` / `batchFindMethodUsingStrings`。
  - 区分 `modifiers`（Java 反射语义）与 `accessFlags`（DEX 原始位标志，如 `CONSTRUCTOR`、`DECLARED_SYNCHRONIZED`）。
  - 可将 `toDexMethod().serialize()` / `toDexClass().serialize()` 连同宿主 `versionCode` 持久化，冷启动直接用 `DexMethod(descriptor).getMethodInstance(cl)` 恢复以跳过加载 `libdexkit.so`。
  - `libdexkit.so` 仅为普通 JNI 分析库（未导出 `native_init`），**严禁**写入 `META-INF/xposed/native_init.list`。

### 1.4 Native `native_init` 与 `JNI_OnLoad` 时序细节
- **原出处**：`skills/lsposed-module-dev/references/native-zygisk.md`（援引 `JingMatrix/Vector@7afa2b83` 框架实现核对）
- **核验状态**：**基于 Vector 实现核对，未对所有 LSPosed 发行版逐一校验**；具体到目标 LSPosed 版本须结合实机日志或对应框架源码确认。
- **参考结论**：
  - `native_init` 在框架拦截 `do_dlopen` 时触发，**早于** ART 的 `JNI_OnLoad`（此时尚无 `JavaVM*` / `JNIEnv*`）；涉及 `JavaVM*` 获取或 `JNIEnv` 操作应放在随后触发的 `JNI_OnLoad`。
  - `NativeAPIEntries` 所在内存页按 `PROT_READ` 只读保护，严禁写入结构体成员；`native_init` 与 `JNI_OnLoad` 在启用版本脚本（version script）隐藏符号时必须显式保留导出。
  - `system_server` 受 AOSP SELinux 限制不能直接把 `apk_data_file` 映射为可执行内存，依赖框架 native staging（复制到带 `xposed_data` 标签的目录再加载）。

---

## 2. 来自 `hujiayucc/lsposed-mod-dev.skill` 的参考要点

- **出处**：[hujiayucc/lsposed-mod-dev.skill](https://github.com/hujiayucc/lsposed-mod-dev.skill) → `guides/multi-module-coexistence.md`（仓库最后更新 `2026-08-01`）

### 2.1 多模块同进程共存排查思路
- **核验状态**：**通用排错方法论，按实际第三方模块冲突案例（如 B 站生态模块共存）验证并裁剪**。
- **参考结论**：
  - 定位同宿主多模块冲突时，严格做三组对照：**仅启本模块 → 仅启对端模块 → 同时启用**，对比 `hook_hit` 顺序与返回值变化。
  - 对可能被其他模块共同 Hook 的方法，优先先调用 `chain.proceed()`，校验上游返回类型符合预期后再决定是否改写，避免提前短路打断其他模块；非强顺序依赖不争抢极值 `PRIORITY`。
  - 配置键、Remote Preferences group、Hook ID、日志 Tag 与 `.so` 名称保持独立模块命名空间。

---

## 3. 已核实排除的外部误区与冲突（禁止采纳）

记录审阅上述两仓库时已明确证伪或与本技能铁律冲突的条目，避免后续重复踩坑：

1. **禁止采纳 `sakura520222/skill`（`lifecycle-hooks.md`）在非目标包/非首包直接调用 `detach()` 的示例**：与本技能铁律 #2 直接冲突；`staticScope=true` + `autoHotReload=true` 下被动子进程必须保留零 Hook 哨兵，调用 `detach()` 会永久破坏后续原地热重载。
2. **已证伪 `hujiayucc/lsposed-mod-dev.skill`（`02`/`07`/`api102-real-cases.md`）“Java API 枚举没有 `PROTECTIVE` 常量”的说法**：`2026-12-15` 经本地 `io.github.libxposed:api:102.0.0`（`api-102.0.0-api.jar`）`javap` 字节码核实，`XposedInterface$ExceptionMode` 明确包含 `DEFAULT`、`PROTECTIVE`、`PASSTHROUGH` 三值。
3. **禁止采纳 `hujiayucc/lsposed-mod-dev.skill` 默认 `autoHotReload=false` 与推荐 `io.github.libxposed:helper`**：前者违反本技能铁律 #1；后者经 `2026-12-15` 实时查证 Maven Central 为 404（上游停更于 `2023-02` 的 API 100 阶段）。
