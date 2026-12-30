# 原生入口加固、四层 Patch 引擎、Rust/C++ 钩子与热重载安全 IPC

本手册沉淀 Android `arm64-v8a` 环境下 `libxposed` / LSPosed 原生钩子的运行时基础设施：构建加固、安全 ELF 遍历、四层写码引擎、剥离版 Rust/C++ `.so` 适配以及跨 SELinux 与 API 102 Java 热重载的通信架构。

---

## 1. 模块入口、编译加固与 Spawner 进程隔离

### 1.1 最小导出与链接加固
- `META-INF/xposed/native_init.list` 声明原生 `.so` 文件名（例如 `libfoo_lsp.so`）；切勿把无 `native_init` 导出的普通 JNI 分析库（如 `libdexkit.so`）写入此文件。
- 版本脚本 `exports.map` 仅导出 `native_init`，其余全部隐藏，避免与宿主或其它模块符号冲突：
  ```text
  {
    global:
      native_init;
    local:
      *;
  };
  ```
- 推荐 NDK / CMake 编译与链接基线（`arm64-v8a`，C++17，关闭扩展与非必要运行时）：
  - 编译：`-fno-exceptions -fno-rtti -fno-threadsafe-statics -fvisibility=hidden -fvisibility-inlines-hidden -ffunction-sections -fdata-sections -mbranch-protection=standard -Wall -Wextra -Werror`
  - 链接：`-Wl,--version-script=exports.map -Wl,--gc-sections -Wl,--no-undefined -Wl,-z,relro -Wl,-z,now`
  - 仅链接必要系统库（如 `log dl binder_ndk android`），不引入重型 C++ STL 或第三方 Hook 引擎。

### 1.2 进程门控与 ART-less Spawner 生存规则
- `native_init(const NativeAPIEntries* entries)` 入口必须先校验 `entries && entries->hookFunc && entries->unhookFunc`，再通过 `/proc/self/cmdline`（目标包名）或 `readlink("/proc/self/exe")`（如 `/system_ext/bin/hyos_spawner`）严格放行目标进程，其它进程直接返回 `nullptr`。
- **绝不在 Spawner 阶段起任何后台线程**：IPC 工作线程、延迟释放线程与线程优先级策略必须推迟到进程完成特化（`argv[0]` 已变为目标包名）后再启动。
- **子进程隔离与 `fork` 锁安全**：
  - 在 Spawner 中装入共享 Rust/C++ `.so` 的钩子会被 `fork` 继承到所有非目标子进程；钩子执行体必须按实时 `getpid() == authorized_pid` 或 `/proc/self/cmdline` 校验归属，且**绝不在 `argv[0]` 特化完成前缓存否定结果**。
  - 跨 `fork` 存活的全局互斥锁/缓存表必须注册 `pthread_atfork(BeforeFork, AfterFork, AfterFork)`，避免子进程继承已锁定互斥量导致死锁。
- **回填已加载库必须用 `RTLD_NOW | RTLD_NOLOAD`**：在 `native_init` 中探测已提前映射的库时严禁触发二次加载，并辅以 `dl_iterate_phdr` 跨越 linker namespace 盲区；若关键动态语言镜像（如 `libapp.so`）在 `native_init` 时已映射并可能处于运行态，必须标记 `fresh_load = false`，跳过所有非原子多指令改写，仅保留只读状态上报。
- **多桌面单包绑定与无重启迭代部署红线**：若模块同时支持多个原生桌面（如 `com.miui.home` 与国际版 POCO `com.mi.android.globallauncher`），在 `META-INF` 中显式声明支持列表，每代进程按 system user 的真实 `HOME` 组件**唯一绑定**当前包名（绝不把两包身份混信）；真机迭代更新原生库严禁 `setprop`、严禁单独推送 `.so`，应通过完整 APK 安装（可回滚）→ 证明 Java 宿主 API 102 热重载不重启 → 仅替换 `USER=root && PPID=1 && exe=/system_ext/bin/hyos_spawner` 的唯一 spawner → 校验新桌面子进程父 PID、当前 APK inode、双向认证握手与零新增 tombstone。

---

## 2. 安全 ELF、`PT_LOAD` 与 `/proc/self/maps` 校验

真实事故教训（LSPosed 7949 在 ART-less `hyos_spawner` 中因缺少 `libart.so` 触发 ELF phdr 遍历越过最后 `PT_LOAD` 导致连续 17 次 `SIGSEGV`）证明：**任何解析运行时 ELF 的代码都必须把宿主映射视为不可信输入**。

1. **单遍镜像验证快照（`VerifiedDartImage` 模式）**：
   - 同一次目标库加载仅执行一次 `dl_iterate_phdr`、一次 `/proc/self/maps` 校验、至多一次 backing-file SHA-256 计算，供全部解析器复用。
   - 限制 `dlpi_phnum`（如 `<= 64/128`）、总跨度（如 `<= 128 MiB`）与段数（`<= 16`），所有地址/长度加法前显式做溢出检查；`PT_LOAD` 区间须不相交、页对齐、无 `W+X`；遇未知 `PT_GNU_PROPERTY`（`0x6474e553`）在涉及自定义跳板时可按策略 fail-closed 拒绝，防止硬件 BTI/PAC 契约静默变化。
2. **`/proc/self/maps` 整行排空红线**：
   - 使用定长缓冲区 `fgets` 解析 `/proc/self/maps` 时，遇到未以 `\n` 结尾的超长路径行，**必须循环排空至行尾或 EOF**，否则剩余尾部碎片会被当成下一条合法映射解析。
3. **线上虚拟地址 vs 离线文件偏移换算红线**：
   - 进程内（`dl_iterate_phdr`）映射地址为 `dlpi_addr + p_vaddr`；`PT_DYNAMIC` 中 `d_ptr` 需兼容相对 `p_vaddr` 与已被 linker 重定位后的绝对指针两种形式。
   - 离线主机分析/测试读取磁盘 ELF 时，虚拟地址到文件字节偏移必须按段计算 `p_offset + (vaddr - p_vaddr)`（许多 OEM `.so` 的 `.text` 存在非零 `p_vaddr - p_offset`，如 `0x4000`，直接拿文件偏移当 RVA 会引发假失败或错位）。
   - 计算已打包在 APK 中未压缩 `.so`（`path.apk!/lib/arm64-v8a/foo.so`）的磁盘 SHA-256 时，可直接解析 ZIP 本地头偏移并 `mmap(PROT_READ)` 哈希，避免整包解压。

---

## 3. 四层 Patch 引擎实现与回滚契约

### 3.1 `MADV_DONTNEED` 保护盾（所有改写的前置门槛）
- 文件映射的代码页经 `mprotect(PROT_WRITE)` 写码后变成私有 CoW 页。若宿主引擎（如 Flutter/OEM runtime）对其所在区间调用 `madvise(addr, len, MADV_DONTNEED)`，内核会丢弃私有页，下次访问直接从磁盘重新缺页加载原始未打补丁字节，导致 Hook 静默失效甚至跳板半残崩溃。
- **标准防御实现**：
  1. 在安装任何 PLT/Inline/4B/16B 补丁前，先在运行时库（如 `libhyper_os_flutter.so`）的 `.rela.plt` 与 `.rela.dyn` 中收集全部 `madvise` 槽位（`R_AARCH64_JUMP_SLOT` + `R_AARCH64_GLOB_DAT`）。
  2. 为每个槽位分配独立模板函数 `GuardedMadviseSlot<0..N-1>`，把该槽原本的函数指针（可能是上游另一模块的钩子，而非裸 `libc::madvise`）存入槽位专属备份，**完整维系多模块 GOT 链**（无论另一模块采用直接 GOT 覆写还是 `lsplt::RegisterHook`，双向加载顺序均可串行保护各自受护页）。
  3. 维护充足上限的无锁/自旋保护页数组（多特性 Dart 钩子如 Pad Dock + Pad Recents + Monet + Glass 叠加可跨 ~200+ 页，建议上限 `512` 仅增 2 KiB `.bss` 以彻底消除 `256` 饱和悬崖）及 `[min_page, max_page]` 包围盒，满容时必须输出 `ANDROID_LOG_ERROR` 而非静默失败：快速路径先检查 `advice == MADV_DONTNEED`、`count > 0` 与区间相交，不命中零扫描直透 `original`；命中时把原区间沿受保护页切分为若干未保护子段分别透传（始终用运行时 `sysconf(_SC_PAGESIZE)` 兼容 4K/16K 页）。
  4. **时序红线、跨库延迟重试与互斥串行化**：任何写码动作（包括调用 `entries->hookFunc` 覆写 `[target, target+31]` 的 1–2 个页）都必须在**实际写码之前**将涉及页加入保护表，消除并发 `MADV_DONTNEED` 竞态。若待挂钩的辅助业务库（如 `libapp_launcher.so`）早于持有 `madvise` 的运行时库加载，导致 `EnsureMadviseGuard()` 首次返回 `false`，安装状态机**必须保持未完成态等待运行时库加载后重入（绝不可永久置为 `disabled`）**，且须用「快速原子判 `>= 2` + `pthread_mutex_t` 串行化」并在 `dl_iterate_phdr` 之前先检查 `EnsureMadviseGuard()`——严禁用非阻塞 try-CAS 导致并发 `dlopen` 线程在一次回退期间把另一线程的重试信号直接丢弃。

### 3.2 进程内 ELF PLT/GOT 钩子
- 通过 `dl_iterate_phdr` 解析 `DT_SYMTAB`/`DT_STRTAB`/`DT_HASH`/`DT_GNU_HASH`/`DT_JMPREL`/`DT_RELA` 定位目标符号的所有重定位槽。
- 在统一写码互斥锁下：先注册 GOT 所在页至 `madvise` 保护表 → **先发布 `original` 函数指针** → 临时加 `PROT_WRITE` → `__atomic_store_n(slot, replacement, __ATOMIC_RELEASE)` → 恢复原页权限；任一槽失败时回滚已写槽。

### 3.3 框架 Inline Hook（`NativeAPIEntries::hookFunc`）的并发发布安全
- 调用前确认 `madvise` 保护已启用，且目标 `[target, target+31]` 覆盖页已预注册；`hookFunc` 返回后立即校验 `*original != nullptr`（为空须立刻 `unhookFunc`）。
- **并发入口竞态防护**：`hookFunc` 刚写完跳板到调用方把返回值写入全局 `g_original` 之间存在极窄时间窗，热路径并发线程可能立刻冲入替换函数。替换函数在读到 `g_original == nullptr` 时用短循环 `sched_yield()` 等待原子发布；若 `hookFunc` 失败或提前退出，必须把**未打补丁的原函数入口地址**发布进 `g_original` 唤醒等待者，杜绝永久活锁。

### 3.4 原子 4 字节近跳与近邻 `±128 MiB` RX 桥接页
- AArch64 直接分支 `B`（`0x14000000`）/ `BL`（`0x94000000`）覆盖 `[-0x8000000, +0x8000000)`。
- **密集 ASLR 下的双向近邻分配与 `/proc/self/maps` 空洞页回退**：在 Android 15–17 密集共享库 ASLR 布局下（实测目标库周边 12 个粗步长提示仅 `0–1/12` 空闲，但存在 30–60+ 处真实空洞），纯粗步长 `mmap(hint)` 极易失效。正确做法先按全站点交集 `[max_site - 0x7ff0000, min_site + 0x7ff0000]` 算定双向可达窗（保证 `site ↔ [code, code+bytes-4]` 在 4K/16K/64K 页下均可回跳），先用 `MAP_FIXED_NOREPLACE`（严禁裸 `MAP_FIXED`；遇 `EEXIST` 零拷贝跳过不触发远端分配）快速探测粗步长，未命中时单遍扫描 `/proc/self/maps`（务必整行排空）收集真实空洞页、按空洞从大到小优先尝试（空洞 `>= bytes + 2*page` 时两侧各留 1 页未映射隔离保护页），写入模板代码与紧邻配置常量 → `__builtin___clear_cache` → `mprotect(PROT_READ | PROT_EXEC)` 封页（绝不留 `W+X`）。
- 写目标指令前校验当前页 `PROT_EXEC`、注册 `madvise` 保护、确认当前字等于 `expected`（若已等于 `replacement` 幂等返回）→ `mprotect(prot | PROT_WRITE)` → `__atomic_store_n(target, replacement, __ATOMIC_RELEASE)` → `__builtin___clear_cache` → 恢复原权限（失败时回写 `expected` + 清缓存）。
- **多站点按页批量写码（`PatchArm64InstructionsBatch`）**：当单个特性需要打入 40–100+ 处 4 字节跳板时，逐点调用单次 `PatchArm64Instruction` 会触发 100+ 次完整 `/proc/self/maps` 内核 VMA 扫描与 ~200 次 `mprotect` TLB shootdown（冷启动耗时 ~100–250 ms）。应提供批量接口：加写码互斥锁一次 → 单遍读取 `/proc/self/maps` 收集全部唯一目标页权限（全部匹配即早停）→ **写码前一次性完成全部位点的 `expected` 校验与保护页预登记** → 按唯一页分组执行单次 `mprotect(RWX) → 原子写入该页全部位点 → __builtin___clear_cache → mprotect(RX)`（HyperOS 4 Home 1036 真机实测：Pad Dock 40 处 + Pad Recents 72 处共 112 处站点 `< 1 ms` 完成）。
- **启动锁存关闭态免打补丁**：对于 `boot_active` 在进程生命周期内永不翻转的特性（如默认关闭的 Pad Dock 或仅开基础态未开悬浮扩展态），在结构解析与原始字校验、保护盾就绪后直接置位能力掩码并**跳过未激活分组的 `mmap` 与代码补丁**（例如基础态仅打共享前置位点 `B1`，跳过 `B2..B13`），实现默认关闭态零受护页占用与零热路径跳转开销。

### 3.5 精确 16 字节绝对跳转（`PatchArm64Tail16`）
- 指令模板：`LDR x0/x16, [PC, #8]; BR x0/x16; .quad bridge_addr`（按位点死亡寄存器选 `x0` 或 `x16`，避免误伤活跃寄存器）。
- 硬约束清单：
  1. 强制要求 `fresh_image == true`（16 字节 `memcpy` 非原子，严禁在运行中线程可触达时打入）。
  2. 对 `expected[4]` 实施按类型硬编码指令白名单校验，并在 `mprotect` 前后各做一次 `memcmp(target, expected, 16)`。
  3. 计算起止两页（可能跨 4K/16K/64K 页边界），校验均为 `PROT_READ | PROT_EXEC` 并注册保护表。
  4. **临时加写权保留 `PROT_EXEC`**（`protections[i] | PROT_WRITE`）：即使恢复只读失败，活跃代码页也不会变成不可执行而诱发全局崩溃。
  5. 若写码发布后权限恢复失败，先重新加写权尝试回滚原 16 字节 + `__builtin___clear_cache`；无论回滚成败，**绝不 `munmap` 已暴露给目标指令的桥接页**（策略开关保持关闭即可永久安全透传）。

---

## 4. 剥离版 C++/Rust `.so` 钩子实战范式

剥离后的 Rust/C++ 库没有内部函数符号，但保留了 libc 导入（`.dynsym`/`.rela.plt`）与 `.rodata` 日志/接口常量，适合以下三种稳健定位与运行时范式：

1. **`.rodata` 唯一字符串 → `ADRP+ADD` 逆推 + 结构体偏移提取**：
   - 在只读段定位唯一日志/Binder 接口字符串，扫描代码段中 `ADRP` + lookahead `<= 4` 条指令内的 `ADD` 唯一引用，向后追溯标准函数序言，并直接从指令流解码目标 Rust `ArcInner`/原子标记/互斥量偏移与 `anyhow::Error` `vtable[0]` 析构 ABI（零硬编码结构体偏移）。
2. **PLT 锚点 + 抗 LLVM Outliner 的有界静态 CFG 安全验证器**：
   - 例如定位 Rust `Arc<Shared>::drop_slow`：先校验 `PT_DYNAMIC` 中 `libc.so` 的 `free` `R_AARCH64_JUMP_SLOT` 对应的 `ADRP+LDR+ADD+BR` PLT 桩，再对候选析构函数执行有界工作表 CFG 验证（`<= 1024` 指令、可达 `free@PLT`、含原子 RMW 与 `RET`、严格指令白名单**禁止** `ADR`/`ADRP`/字面量加载/MTE/间接调用）；对结构体字段顺序变化（如 `rustc` 重排 `kReaderFirst` vs `kSharedFirst`）与 LLVM Machine Outliner 抽出的 2 字辅助函数通过 `StepOrHelper` 动态兼容。
3. **重型 Rust 对象的安全共享与异步延迟释放**：
   - **只读共享缓存**：对只读系统主题归档共享不可变 `Arc<Shared>`，限定白名单只读目录并拒绝已 unlink 文件（`st_nlink == 0` / `" (deleted)"`）；缓存命中路径仅做 `fstat` 比对 `(st_dev, st_ino, st_size, mtime)` 跳过 `readlink`；手动释放严格遵循 Rust `Arc::drop` 内存序（Release 递减计数，归零后加 Acquire 栅栏再调 `drop_slow`）。
   - **无锁 MPSC 延迟析构环**：把原本在 UI 线程同步执行的纯元数据析构卸载至单个 detached 后台线程，生产者仅做一次 `compare_exchange_strong` 预留槽位（零锁、零分配、零自旋），通过信号量配额保序；加入**反递归判定**（`pthread_equal(worker, pthread_self())` 直接同步回退）；后台线程采用滞回式动态 `nice`（如默认 `nice 10`，积压 `>= 32` 提至 `0`，降至 `<= 8` 恢复 `10`，并经 `getpriority` 验真，异常即永久停用调优）。
4. **受控线程优先级治理与可取消退避自愈**：
   - 通过 PLT 钩子拦截 `setpriority`，仅对显式白名单后台 worker 线程名（如 `maml-async-*`、`*-frb-pool`）将激进的 `nice -20` 钳位至 `0`（严禁误伤 UI/Raster/RenderThread），并用定长跟踪表 + `busy`/`generation` 纪元与条件变量确保策略关闭或租约过期时无竞态恢复原始 `nice`。
   - 对 Binder 断连自愈钩子用 `thread_local bool` 防重入、对非 UI 线程做短切片轮询等待（如 15 ms 切片），并按周期节流触发重连。
5. **剥离版 Rust 函数中部无状态 4 字节 `B` 绕行（复用原函数 RAII 解锁与析构尾声）**：
   - 当需要拦截 Rust 函数中段的某次状态覆写（例如阻止稀疏回调清空 `TopTaskTracker` 缓存项），但又必须保留函数前半段副作用与 `RwLockWriteGuard` / 栈对象析构时，不必做高侵入的入口 `hookFunc` 重写：可在覆写指令（如 `memmove` 之前）打入单条原子 4 字节近跳 `B` 至近邻 RX 桥接（如 52 B 无状态模板）。
   - 解析器通过唯一 `.rodata` 日志锚点 + 调用链两端结构核验（如构造函数字段写入偏移 + `drop_in_place<T>` 对 `Option<String>` niche `-1 == None` 的精确判定）零硬编码确认栈上新对象与锁内旧对象布局；桥接在发现应跳过覆写前须额外比对 **`display_id` 偏移**（放行跨屏迁移事件，避免吞掉副屏/自由窗口回主屏的状态更新），确认同屏稀疏覆写后再直接 `B` 跳至原函数已有的 `RwLockWriteGuard` 解锁 + `drop_in_place(new_entry)` 尾声块，不触碰锁状态与前半段投递，且零分配、零全局状态。

---

## 5. 跨 SELinux 与 API 102 热重载的安全 IPC

Android SELinux 策略禁止 `system_server` 与应用进程直接监听或连接 Unix domain socket，且 `libxposed` API 102 热重载仅替换 `system_server` 中的 Java 代码、**不会替换或重启常驻原生 `.so` 宿主**。

### 5.1 Binder 传递 `socketpair` + 双向零信任认证
1. **建立通道**：原生工作线程通过 `libbinder_ndk.so`（`RTLD_NOW | RTLD_NOLOAD`）获取系统服务（如 `package`），发送私约定 Binder 事务请求 socket FD；Java 侧 Broker 校验同步标志、`Binder.getCallingUid()/Pid()` 并在 `ParcelFileDescriptor.createSocketPair()` **前后两次**复核目标前台进程 UID 与 `/proc` 身份。
2. **对端验身**：原生端拿到 FD 后必须校验 `SO_PEERCRED`（`uid == 1000`）与 `SO_PEERSEC`（如 `"u:r:system_server:s0"`），任意不符立即关 FD 拒绝通信。
3. **无信号安全 I/O**：所有 `send`/`recv` 使用 `MSG_NOSIGNAL | MSG_DONTWAIT` 杜绝 `SIGPIPE`，`poll`/`recv`/`send`/`sem_wait` 一律包裹 `EINTR` 重试循环，模块不安装任何进程级 signal handler。

### 5.2 能力位图、启动锁存引导、连接生命周期租约（v2）与热重载无缝续连
- **启动锁存（Boot-Latched）vs 实时可变拆分与冷启动首启引导**：对于会实例化互斥控制器或系统窗口生命周期的特性（如替换整套 Dock 控制器或创建常驻悬浮窗），严禁在运行中的 Dart 隔离体内混跑两套生命周期；必须在 `libapp.so` 启动隔离体之前，通过同一经认证的系统 Binder 事务执行一次**同步 Pre-Dart 引导查询**锁定本进程启动态，并用**成对能力位**区分“已安装支持（`CAP`）”与“本次启动生效（`CAP_ACTIVE`）”，方便 App 侧准确展示“需重启宿主以生效”提示；其余轻量参数（间距、数量、附加图标、材质）及尾调用同步开关仍走策略 socket 实时生效且无需重启（提交实时子选项时应掩码屏蔽仅重启生效的启动锁存位，避免切换它们时触发无谓的材质刷新）。冷启动首启必须堵死三处竞态：
  1. **首次原生握手懒恢复 Broker**：`onSystemServerStarting` 早于 `SystemServer.startOtherServices()` 发布 `LauncherAppsServiceInternal`，而原生宿主冷启动时 `libapp.so` 早于 Dart 注册 `LauncherApps` 回调约 2 s 即发起 Pre-Dart 引导查询。`IPackageManager.onTransact` 拦截到私有事务码时，须先在 `Binder.clearCallingIdentity()` 保护下（认证前务必 `restoreCallingIdentity` 保留真实调用方 UID/PID）按需懒恢复 `LauncherAppsImpl`，必要时在该活进程 Binder 路径兜底 `ActivityThread.getSystemContext()`（**切勿**在 `onSystemServerStarting` 早启动阶段兜底，以免 AMS 未就绪时注册广播失败），使首条引导请求即命中就绪 Broker。
  2. **偏好读取异常禁止静默回落 `0`**：服务端读取 `RemotePreferences` 抛异常时绝不可吞掉并返回 `status=0, options=0`（会伪造“关闭态”永久锁死本次进程生命周期），应记录日志并返回 `STATUS_BUSY` 触发重试。
  3. **C++ 端重试 `STATUS_BUSY` 与 `STATUS_INACTIVE`**：引导调用对 `kChannelNoService`、`kBrokerStatusBusy (2)` 与 `kBrokerStatusInactive (3)` 一并做有限退避重试（如最多 4 次、`50/100/200 ms`，其余异常 fail-closed 为 `0`），同时覆盖冷启动早期握手与 API 102 热重载切换窗口。
- **跨代向后兼容的选项位裁剪、协议降级与状态码隔离**：当模块热更新新增高层选项位（如扩展位或高位数段），而原生宿主尚未重启仍在运行旧版 `.so` 时：
  1. **状态码严禁混用**：Pre-Dart 同步引导（如 `kind 5 -> 4 -> 2`）必须严格区分 `STATUS_REJECTED (1)`（协议 kind/帧/调用方拒收，允许步进降级）与 `STATUS_BUSY (2)`（前台用户切换瞬态、`/proc` 瞬时 `IOException` 或偏好暂不可读，只退避重试不降级）；切勿把瞬态竞态折算为 `STATUS_REJECTED` 或将 `kBrokerStatusRejected` 误设为 `2`，否则单次瞬态竞态会触发静默降级并在整次进程生命周期丢失新选项位。
  2. **按进程单调裁剪掩码与重连预算**：Java 协议层对显式缺能力位的新位直接前置剥离；对无独立能力位区分的多代旧宿主（收到 `ack == 1` 并断连），按进程身份 `(pid, startTicks)` 缓存单调递增的裁剪位掩码逐级重连降级，且降级重连获取 socket 须改用完整总预算 `EXCHANGE_BUDGET_MS`（而非较短的首连 `CONNECT_BUDGET_MS`），避免叠合服务端 `PolicyWorker` 退避导致提前超时拖垮同轮其余通道；状态层则识别被降级回执，引导用户重启宿主启用新能力。
- **帧协议、能力位图上限与持久保活**：握手 Greeting 携带进程 PID、协议版本与 **能力位图**（仅在每项能力全部解析校验并写码成功后才 release 置位；Java 侧有符号 `Int` 能力位图应严格留在 31 个正整数位 `0..30` / `KNOWN <= Int.MAX_VALUE`，保持负数作错误哨兵，满载后若需继续扩展须新增协议扩展字而绝不复用符号位 bit 31，同步将非法掩码单测更新为 `Int.MIN_VALUE`）；支持持久通道与轻量能力确认帧（如 24 B `PING` 帧），避免常规状态查询反复拆建 Binder 通道；若后续晚加载的 `.so` 改变了能力位图，在 ACK 后主动关链触发重握广播新能力。
- **从固定 45 s `CLOCK_BOOTTIME` 轮询升级为连接生命周期租约（v2，根治深睡与 OEM 冻结误刷新）**：
  - **为什么固定窗口轮询 + `CLOCK_BOOTTIME` 会在真机失效**：Java `Handler.postDelayed` 走 `uptimeMillis`（深睡暂停），而 `CLOCK_BOOTTIME` / `elapsedRealtime` 深睡照走，导致每次深睡 >45 s 唤醒即全量撤销与刷新；即便只改为 `CLOCK_MONOTONIC`，白天用户切到其他应用 >45 s 时 SoC 清醒且 OEM 后台冻结（如 HyperOS Greezer / `cgroup.freeze`）冻结宿主进程，Java 15 s 心跳向冻结 socket 写包仍会撞 `IO_TIMEOUT_MS` 超时、拆毁健康 `socketpair` 并将同值续租标脏（真机日志中可引发日均 350–440 次全量图标刷新）。
  - **零新位图、零 SELinux 改动的协议协商**：严禁占用 `greeting[3]` 符号位 bit 31 或修改 `protocolVersion`。直接在既有频道申请 Binder 事务 `words[3]` 中分配与引导/动作事务全局互斥的 profile 值（如 `1` = 遗留 v1、`7` = `V2_CLEAN` 策略未撤销重连、`8` = `V2_NEEDS_RESYNC` 首连或 `RevokeAll()` 后重同步）。
    - **双向 API 102 混跑兼容**：新 `.so` 遇旧 Java 返回 `STATUS_REJECTED (1)` 时仅在明确拒收时降级回 `1` 并为已开启特性补挂 45 s v1 过期；新 Java 收到瞬态用户切换或 `/proc` `IOException` 必须返回 `STATUS_BUSY (2)`，防止 v2+v2 被瞬态竞态永久误降为 v1 轮询。无任何原生能力的 status-only 宿主（`GreetingCapabilities() == 0`）固定走 v1 (`1`)，避免因无持久确认能力而在 `V2_NEEDS_RESYNC` 上无限递增 epoch 空转。
  - **v2 在线态零被动过期、`poll(-1)` 溢出安全与懒加载 `eventfd` 唤醒**：
    - 建连期所有特性与 RCU deny-list 的被动 `expires_at` 置 `0`（仍须预分配 RCU `expiration` 回退快照保证 OOM 安全撤销）；`WaitForFd` 使用显式 `has_deadline` 标志，无定时任务且 `retired == nullptr` 时传 `timeout = -1` 进入 `poll` 休眠（**严禁**传 `UINT64_MAX` 进 `(wake - now + 1ms - 1)/1ms`，并须对 `INT_MAX` 做饱和截断与 `NowMonotonicNs() == 0` 保护）。
    - 懒加载 `.so`（如 `librust_maml_sdk.so`）晚于主镜像安装新 hook 并重调 `StartNativeMonetPolicyServer()` 时，向已并入 `WaitForFd` 的专用 `EFD_NONBLOCK | EFD_CLOEXEC` `eventfd` 写 1 唤醒 `poll(-1)`，检测 `GreetingCapabilities() != advertised_capabilities` 即无退避断开重连广播新能力位；Java 侧记录每进程已观测能力位图，对新增能力位 `(newCaps and prevCaps.inv())` 仅增量补发对应频道（且缺失懒加载能力位时不提前 park 连接）。
  - **断连 10 s `CLOCK_MONOTONIC` 宽限与严格 fail-closed**：
    - `POLLHUP` / EOF / I/O 错断连时不立刻撤销（API 102 Java 热重载与瞬态 Greezer 重连全程零闪烁），仅当存在活跃策略时挂 `10 s` `CLOCK_MONOTONIC` 宽限计时器；重连并收到首个已接受命令（含轻量 `AdoptChannel` + `confirmCapabilities` 确认帧，须在 Broker `PENDING_TTL_MS` 如 5 s 内接管以免退化为 5 s 定时风暴）即取消宽限并清 `needs_resync`。
    - 宽限超时立刻执行 `RevokeAll()`（撤全部特性 + 发布预分配 RCU 过期快照 + 置 `needs_resync = true`），且宽限在请求分发临界点到期时直接关闭 socket、**绝不回发 `ACK=1`**（避免触发旧宿主选项降级剥离掩码）。
  - **Java 停掉空载 15 s 心跳后的 4 项事件驱动闭环**：
    1. 仅在遗留 v1、Monet/传输待重试、任一 `RemotePreferences` 尚未连通或存在脏材质时才调度 `heartbeat`；v2 全就绪空载后彻底停止 15 s 定时轮询。
    2. 同值未过期续租写超时（`!old.isExpired(started) && isSameValue(old.value, value)`）不得置 `dirty = true`；Broker `resyncEpoch` 跨 `start()` 严格单调递增且 `stop()` 清空 `latestChannel`，杜绝拒绝热重载回滚后的 epoch 碰撞。
    3. 协议层显式回调 `onUnsupportedCapability` 区分“真的缺能力位”与“读完 greeting 后写前超时/取消”，防止后者把脏材质永久丢弃；同步周期内遇到 `OperationCanceledException` / `WriteFailed` / `SelectionChanged` / 异常必须保持重试置位。
    4. 撤销通道（`withdraw()`）瞬态失败时保留既有已复位进程记录（避免下次幂等关闭误报 `Restored` 触发全量刷新），同时在未确认撤销且存在活跃策略或传输失败时返回 `NativeUnavailable` 驱动退避重试且不提前抹除系统归属标记。
- **Java 热重载无缝交接与防 0 ms 自旋**：
  - 旧代 Java 退场时调用 Broker `stop()`，通过 `Os.shutdown(fd, SHUT_RDWR)` 唤醒阻塞读写、关闭持有的所有 `socketpair`，对交接期的新请求返回明确状态码（如 `STATUS_BUSY` / `STATUS_INACTIVE`）。
  - 原生工作线程侦测断连后关闭旧 FD，按有界退避重试（遇 `STATUS_BUSY` 立即重置为最小退避如 250 ms，上限 1000 ms），退避期间继续执行租约到期检查，并在新代 Java Broker 就绪后自动重连恢复，**全程无需重启原生宿主进程**。
  - **区分“正常 greeting 探测”与“异常 0 ms 紧循环”**：若 `HandleConnection` 在 greeting 后收到非法被拒请求（`!accepted`）或连续出现多次（如 `>= 4` 次）无任何已接受请求的短命断开（`< 250 ms`），必须回落至指数退避防打爆 `system_server` Binder 线程池；但对于客户端单次正常的“读完 greeting 即关”连通性探测，应保持 `kChannelOk` 立即续连，**切勿**误记为 `greeting failed` 警告或立即施以 250 ms 惩罚。
- **应用内重启宿主后的零竞态同步、后台兜底唤醒与收敛判定**：
  - **服务端先同步再回报**：当 App 触发重启宿主后立刻轮询状态，服务端 `checkStatus` 可能阻塞等待新进程连接并比 `onLauncherReady()` 投递的材质同步早数毫秒醒来，导致首份状态报告虽已带新 PID 和能力位，但所有配置 ACK 均为 `null`。应在状态探针 `isAvailable()` 观测到新进程身份或队列存在脏配置时，先在同条持久连接上同步脏材质（约 6 ms）再构造并回报状态，确保首份回报即带齐全部 ACK。
  - **非侵入式后台唤醒兜底**：`ActivityManagerInternal.killProcess` 杀掉桌面后通常由 SystemUI 绑定的 `TouchInteractionService` 自动拉起，但在重启退避或未绑定场景下可能停留在未启动态直至用户返回桌面。可在重启控制广播返回 `SENT` 后挂一条可取消的延时兜底（如 `1.8 s`），仅当 Broker 仍未观测到新进程时，在后台短时 `acquireUnstableContentProviderClient` 目标宿主安全 Provider 后立即 `close()`，既唤醒进程加载原生库又不切离前台 App。
  - **App 侧严格收敛判定与自适应轮询**：重启收敛判定（`isSettled`）绝不可仅取 `!requiresRestart`（因为 `report == null` 或 `UNAVAILABLE` 时 `requiresRestart` 也可能为 `false` 而提前终止重试），必须同时校验：① 收到新的非空 `READY` 进程 `(pid, startTicks) != previous`；② 启动锁存能力位与已保存偏好一致；③ 当前页面全部受支持项已退出 `PENDING`/`CHECKING`/`UNKNOWN`。同时页面轮询在待确认或断连态应采用有界短退避（如 `3s → 3s → 5s → 10s → 30s`）并支持由未收敛重启事件主动唤醒休眠循环；重启横幅在 `restarting` 期间锁定可见并保留上一非空重启原因，防止进程短暂离线时卡片闪烁或误清失败态。

### 5.3 热路径零分配、RCU 与日志限频
- **可变长策略 RCU 读固定**：读者通过 `LDAXR`/`STLXR` 递增活跃读者计数（带 `UINT32_MAX` 饱和检查 + `CLREX`）→ `DMB ISH` → `LDAR` 读不可变快照指针 → 读完后递减；写者预分配新快照（及到期回退快照）→ `__atomic_exchange_n(..., __ATOMIC_SEQ_CST)` + 全栅栏 → 旧快照挂入定长退役链表（上限如 4 个），待 `readers == 0` 惰性回收。
- **诊断日志限频**：高频路径（`madvise` 护页、ZIP 共享命中、图像恢复、IPC 错误）须按前几次 + 2 的幂抽样（如 `hit <= 4 || (hit & 255) == 0`）、时间窗节流（`>= 1 s`）或状态跃迁去重输出，避免刷爆 logd。

### 5.4 Dart 汇编零 C 唤醒、活跃观察者排空与 `A → B → A` 发布一致性
当 Dart 汇编观察者需要向原生后台发布线程推送异步状态事件（而非被动等策略轮询）时，须守住以下四项并发边界：
1. **无 C/JNI 直写 `eventfd` 唤醒**：后台发布线程创建 `eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK)`，**仅在 `pthread_create` 成功后**才 `__atomic_store_n(&g_event_fd, fd, __ATOMIC_RELEASE)`（避免创建失败关闭 fd 后被复用遭汇编误写）；Dart 汇编侧通过 `ldar` 读取 fd、若非负则直接 `mov x8, #64; svc #0`（`SYS_write` 8 字节）唤醒阻塞中的发布线程。`fork` 后子进程第一时间关闭继承 fd、重置所有观测状态，并用 `max(inherited + 1, CLOCK_BOOTTIME_ns)` 单调推进 `owner_epoch`。
2. **双原子活跃观察者排空（卸载/重映射修复前必做）**：每条汇编观察者入口用 `ldaxr`/`stlxr` 递增 `active_count` 后再 `ldar` 读 `retiring`（非零即直跳出口并递减）；执行 `RemoveInlineHook` 或补丁重映射修复前，先置 `retiring = 1` 并推进 `owner_epoch` 失效旧观测，循环等待全部 `active_count == 0` 且隔 `1 ms` 二次确认静默后才允许改写或卸载，超时则延迟修复绝不硬拆。
3. **`A → B → A` 状态回执记录实发值**：异步发布完成后，`RecordPublication` 必须写入**本次实际发送的 `(state, generation, owner_epoch)` 快照**，绝不可把发送完毕瞬间已变化的当前实时值记作“已送达”，否则发送 `B` 期间状态切回 `A` 会被误认为已同步而永久丢失修正广播。
4. **轻量按需重映射自检**：可在低频用户输入边界检查关键补丁页是否被意外还原，检测到重映射时先失效旧 `owner_epoch`、完成上述双静默排空后再重装，避免盲目高频轮询 `/proc/self/maps`。
5. **复用现有策略工作线程 `WaitForFd` 派发 Dart→Java 用户动作（零新增线程）**：当 Dart 汇编钩子需要触发由 Java 侧执行的低频用户动作（例如桌面搜索胶囊改跳指定应用）时，不必另起后台线程；直接把 `EFD_NONBLOCK` `eventfd` 并入既有策略线程的 `WaitForFd` 与断连退避等待循环中 `poll`，醒来排空计数后向 `system_server` Java Broker 发送专属已认证 Binder 事务执行启动逻辑，既维持恒定线程数、复用 `SO_PEERCRED`/调用方身份校验，又天然跨越 API 102 Java 热重载自愈。
6. **32 位能力掩码满载（bit 31 / `0xFFFFFFFF`）防有符号 `-1` 哨兵碰撞，以及默认开启偏好的未连通竞态门控**：
   - 当 32 位能力掩码用满 bit 31（`1u << 31u`）且全能力就绪时，C++ `uint32_t` 掩码 `0xFFFFFFFF` 在 Kotlin/Java 有符号 `Int` 中等于 **`-1`**。若运行时状态文本协议把 `null`/缺失哨兵编码为 `"-1"`、把有效掩码按 `Int.toString()` 输出，全能力就绪会被静默解码成 `null` 导致全套能力离线！必须按**无符号十进制**编码与解析（`caps.toUInt().toString()` → `"4294967295"`，解码走 `toLongOrNull()?.toInt()`，严格保留 `"-1"` 仅作 `null` 哨兵），所有十六进制日志用 `toUInt().toString(16)`；未来扩第 33 位时须先升级 64 位能力掩码或 greeting 扩展。
   - 凡引入**默认开启**开关（`default = true`）且由原生租约控制的功能，Java 同步器在 `RemotePreferences == null`（尚未连通）时**严禁**回退读默认值直接下发 `enabled = 1`（否则会抢在用户持久化的 `false` 之前短暂开启），必须早退等待 `RemotePreferences` 连通回调与脏通道重同步后再按真实偏好下发。
