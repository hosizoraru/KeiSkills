# Dart AOT / Flutter ARM64 ABI、汇编桥接与 GC 栈图契约

本手册沉淀在 Android `arm64-v8a` 上直接对 Flutter `libapp.so`（bare-instructions Dart AOT 快照）编写汇编桥接、内联对象分配与安全调用 Dart 方法的底层规则与真实踩坑教训。

---

## 1. ARM64 Dart AOT 寄存器与对象模型速查

### 1.1 保留寄存器契约
Dart AOT 不遵循普通 C/C++ 的 AAPCS64 调用约定，以下寄存器具有全局架构语义，桥接代码严禁破坏：

| 寄存器 | Dart AOT 角色 | 关键访问偏移与实操要点 |
| --- | --- | --- |
| **`x15`** | **Dart 栈指针（`SPREG`）** | 所有桥接溢出保存与 Dart 入参传递**只能使用 `x15`**（`stp ..., [x15, #-N]!`），**绝不可动用原生 `sp`（CSP）**。Dart 栈传参位于 `[x15, #0]`、`[x15, #8]` 等处。 |
| **`x21`** | **全局分派表（`GDT`）** | 按 `CID * 8` 索引（如 `bool` CID 63 位于 `[x21, #0x1f8]`）；所有桥接须原样保留。 |
| **`x22`** | **`NULL_REG`（规范 `null`）** | 规范布尔值为固定偏移：**`true = x22 + 0x20`**、**`false = x22 + 0x30`**；第 4 位（`0x10`）区分 `true`（0）与 `false`（1），可直接 `tbz`/`tbnz reg, #4` 判定。 |
| **`x26`** | **`THR`（`dart::Thread*`）** | 可作隔离体身份标识。关键字段：**`[x26, #0x60]`** = 年轻代 TLAB `top`；**`[x26, #0x68]`** = TLAB `end`；**`[x26, #0x78]`** = 隔离体静态字段表（`field_table_values_`，每槽 8 字节全长 tagged 指针）。 |
| **`x27`** | **`PP`（全局对象池）** | Bare-instructions AOT 模式下直接通过 `x27` 寻址常量池（无需 `CODE_REG`/`x24`）。**`[x27, #0x40]`** 为 Dart `late` 哨兵（sentinel），解引用任何字段前须与 `w22`（`null`）和 Smi 位 `#0` 一并排查。 |
| **`x28`** | **`HEAP_BITS`（压缩堆高 32 位）** | 低 32 位存压缩堆基址的高 32 位。读取压缩指针 `ldur wD, [obj, #off]`（零扩展到 64 位）后，用 **`add xD, xD, x28, lsl #32`** 解压；归属同堆检验用 `lsr x10, reg, #32; cmp w10, w28`。 |
| **`x29` / `x30`** | **Dart 帧指针 `FP` / 返回地址 `LR`** | 标准序言：`stp x29, x30, [x15, #-0x10]!`（`0xa9bf79fd`）+ `mov x29, x15`（`0xaa0f03fd`）；尾声：`mov x15, x29`（`0xaa1d03ef`）+ `ldp x29, x30, [x15], #0x10`（`0xa8c179fd`）+ `ret`（`0xd65f03c0`）。`[x29, #8]` 为调用方返回 PC，`[x29, #-8..-N]` 为局部变量与 GC 根槽。 |
| **`x18–x30`、`v8–v15`** | **跨调用保留寄存器** | 桥接除非经精确反汇编证明后续指令必然覆写，否则一律原样保留。 |

### 1.2 Tagged 指针、对象头与内置类型布局
- **Smi vs HeapObject**：
  - 最低位 `bit 0 == 0` 为 **Smi**（值为 `n << 1`，有符号解码用 `asr #1` 或 `sbfx`）；
  - 最低位 `bit 0 == 1` 为 **HeapObject**（实际地址 `+ 1`，因此合法堆指针满足 `(ptr & 7) == 1`）。
  - 对 HeapObject 读写字段一律使用奇数偏移（`raw_offset - 1`）：对象头位于 `[obj, #-1]`，首个字段通常在 `[obj, #7]`，压缩 4 字节字段依次位于 `+0xb`、`+0xf`、`+0x13` 等处。
- **64-bit 对象头（`[obj, #-1]`）**：
  - **Bits `[31:12]`**：20 位 Class ID（`CID`），用 `ubfx wD, wS, #12, #20` 提取。
  - **Bits `[11:8]`**：年轻代对象大小（以 16 字节为单位，`ubfx x11, tag, #8, #4; lsl #4`），常见如 `0x11c`（16 B）、`0x15c`（16 B 装箱 `Double`）、`0x21c`（32 B）、`0x31c`（48 B）、`0x41c`（64 B）、`0x51c`（80 B）、`0xe1c`/`0xf1c`（224/240 B）。
- **常用固定 VM CID（仍须对照目标构建核验）**：
  - `Mint`（61 / `0x3d`）：`[obj, #7]` 为 64 位非装箱整数；
  - `Double`（62）：`[obj, #7]` 为 IEEE-754 双精度浮点；
  - `bool`（63）：GDT 槽 `0x1f8`；
  - `OneByteString`（94，须显式拒绝 `TwoByteString` 95）：`[obj, #7]` 为 Smi 长度，`[obj, #15]` 起为原始字节；
  - `Function`（对象池常量）：入口 PC 位于 `[fn, #7]`。

---

## 2. 汇编桥接编写铁律

1. **热路径零 C / JNI 调用**：
   - 所有 `.S` 桥接严禁直接跳入 C/C++ 或 JNI（避免切换原生 `sp`、破坏 Dart 栈遍历或触发安全点死锁）。
   - 控制面参数只通过**无锁原子标量**或 **RCU 读固定**（`LDAXR`/`STLXR` 增减 `readers` + `DMB ISH` + `LDAR policy`）传递。**120 Hz 热路径须克制使用 `ldar`/`stlr`**：对于启动后不可变的只读位（`boot_active`）、单线程独享字段（如 Dart UI 线程的 `applied`）及无附属结构体/指针载荷的独立对齐 32 位标量标志（`enabled`/`options`），ARM64 上普通 `ldr`/`str` 已天然单拷贝原子，可省去每帧数十次的获取屏障停顿；仅对与附属状态形成 Release-Acquire 配对发布的版本号（如 `revision`）保留 `ldar`。
2. **零屏障快退优先于一切原子 RMW**：
   - 挂载在高频共享入口（如全局 `Object.==`）的桥接，入口先用 1 个溢出寄存器 + 无标志指令（`eor x16, x16, x30; cbnz`）过滤非目标调用方，**零内存屏障**直接尾跳原函数；字符串比对优先先查开关、再判尾字节差异、最后查前缀。
3. **精细保留 `NZCV` 与死亡寄存器证明**：
   - **不破坏标志位套路**：整数比较改用 `sub` + `cbz`/`cbnz`、`eor` + `cbnz`、`tbz`/`tbnz`；20 位 CID 常量比对可分解为多条逻辑立即数 `eor` + `cbnz`；浮点量化用 `fcvtzs` + `scvtf` 不改整数/浮点条件码。需保存标志位时用 `mrs`/`msr nzcv` 暂存至 `x15`。
   - **尾跳寄存器（`br xR`）必须有静态死亡证明**：例如尾跳 `br x16` 或 `br x0` 仅在解析器明确证明目标跳转点的下一条原始指令无条件覆写该寄存器（如 `ldr x16, [x27, #...]` 或 `ldur w0, [x1, #0x1f]`）时才合法。
   - **SIMD 寄存器仅存非根标量**：可借未跨调用的 `d17`/`d22–d26` 暂存标量标志或头字，**严禁**在任何跨安全点区间把托管对象指针藏入 SIMD 寄存器。
4. **BTI 合规**：所有被间接分支（`br`/`blr`）落入的桥接入口均以 `hint #38`（`bti jc`，在无 BTI 的 ARMv8 上为 NOP）起头，并在汇编单元附带 `.note.gnu.property`。

---

## 3. TLAB 年轻代内联分配契约

在汇编桥接中绕过重型分配桩构造小型包装对象（如 `IgnorePointer`、`TickerMode`、`Color`、`SizedBox`、`ValueKey` 等）时，必须严格遵守 Dart VM 的年轻代 bump 分配契约：

1. **原子保留与严格压力判定**：
   ```asm
   ldp   x9, x10, [x26, #0x60]   // x9 = top, x10 = end
   adds  x11, x9, #ARENA_BYTES   // 防地址回绕溢出
   b.cs  .Lfallback
   cmp   x11, x10
   b.hs  .Lfallback              // 必须严格 new_top < end（== 也算压力！）
   str   x11, [x26, #0x60]       // 提交后不可再回退或插入 safepoint
   ```
2. **压力回退零副作用**：进入 `.Lfallback` 前不得修改任何堆内存、`THR` 字段或 Dart 栈槽，原样走原始逻辑。
3. **提交后全字节初始化（含 padding 与条件省略槽）**：
   - 从 `x9` 到 `x11` 的每一个字（包括对齐填充和本次未启用的可选对象槽）都必须写入合法的对象头 Tag 或 `stp w22, w22`（规范 `null`），否则下一次堆线性扫描（Scavenger/Mark-Sweep）会读到残留脏字崩溃。
   - 返回给 Dart 的对象指针必须打上堆标签 `add obj, raw_addr, #1`。
4. **写屏障豁免边界**：
   - 刚刚从 TLAB bump 分配、**尚未经历任何 Dart 函数调用或 safepoint** 的新对象必位于年轻代，对其写入压缩指针字段无需调用写屏障；
   - 一旦该对象跨过任何可能触发 GC 晋升或重定位的 Dart 调用，后续**严禁**再向其无屏障写入新堆指针（只允许写入规范 `null`/`true`/`false` 或 Smi）。

---

## 4. 不伪造栈帧调用 Dart 函数与动态 `CompressedStackMaps` 验证

**核心禁忌**：Dart GC 在 safepoint 沿 `x29`/`x30` 回溯调用栈时，按返回 PC 在快照 `InstructionsTable` 中查表解码 `CompressedStackMaps` 来定位每个栈槽是否包含待更新的对象指针。**在匿名桥接页中凭空 `bl` 调用 Dart 函数会导致返回 PC 查无栈图、GC 直接崩溃或漏更新移动后的对象。**

### 4.1 合法的跨调用模式
1. **复用原始已映射返回 PC**：
   - 桥接用 `br`（而非 `bl`）跳入目标 Dart 函数，保持 `x30` 等于宿主代码段中一个**真实存在、已有合法 `CompressedStackMap`** 的原始返回 PC；待调用返回至该原始 PC 处的二次钩子后继续下一阶段。
   - 多阶段回调若无额外状态需求，可直接复用返回值 `x0` 的类型差异（如 `null` vs 枚举 vs 规范 `bool`）区分阶段，做到零新增根槽。
2. **借用既有活跃 GC 根槽保活新对象**：
   - 若新分配的年轻对象必须跨越一次 Dart 调用（如先测量文本、再查询页面可见性/编辑态），**不能**把它放在栈图未标记为根的临时栈槽。
   - 做法：把原槽里已有的活跃对象（例如 `String` 或 `List`）先暂存到新年轻对象的字段（如 `key`/`child`）中，再把新对象指针写入那个**已知被栈图标记为 GC 根的活跃槽位** `[x29, root_slot]`，使 GC 顺着根槽追踪并同步更新整个临时子图；调用返回后再取出原对象还原槽位并把临时借用的 `key` 字段重置为 `null`。
3. **启动期动态解码 VM `InstructionsTable` 与 `CompressedStackMaps` 自证**：
   - 解析器可直接读取 `libapp.so` 内存中 `_kDartIsolateSnapshotInstructions` 前后的快照头（magic `0xdcdcf5f5`、Dart 快照变长整数、`InstructionsTable` `[code_offset, stackmap_offset]` 对、ULEB128 编码的 `CompressedStackMaps` 全局/局部位图），在打补丁前动态验证目标返回 PC 的溢出槽数量与精确 GC 根位图（例如确认某预留槽在当前 PC 确实未被使用，仅存放 Smi 令牌）。
4. **无重启实时切换：GC 安全的尾声尾调用（Epilogue Tail-Call）同步**：
   - 当 Dart 控制器把形态/布局缓存到状态字段（如 `RecentsLayoutType`），需要在不重启进程的前提下于下次进入时触发 Dart 刷新方法（如 `refreshLayoutType(this)`）时，**严禁在函数体中部发起调用**。
   - 正确范式：钩住若干 `void` 控制器入口函数的**尾声**（无帧叶函数替换 `ret` 时 `x1` 仍为 `this`；有帧函数替换 `mov x15, x29` 且 `[x29, #-8]` 保存 `this`）。快速路径仅用 3 条指令比对 `ldar(revision) == ldar(applied)`；仅当版本变化时 `stlr(applied, rev)`，恢复 `x1 = this`，**先完整弹出当前帧（`mov x15, x29; ldp x29, x30, [x15], #0x10`）**，再以直接 `B refreshMethod` 尾跳——使 `x29`/`x30` 100% 归属于真实的原始上层 Dart 调用方，天然满足 `CompressedStackMaps` 契约且零栈帧伪造。

---

## 5. 无重定位多槽桥接表、多形态外科门控与已实证 Dart AOT 典型坑

1. **单页（`<= 4 KiB`）无重定位 `.rodata.<feature>` 统一槽表与写码期惰性保底**：
   - 当单一特性需要改写 20–70+ 个分散的 `tbz`/`tbnz` 形态判定或直接 `bool` 存储位点时，切忌为每个位点手写独立汇编或分配多页。把统一 24 字节分支槽（安装时按位点动态写入 1 字门控 `cbnz w16, +8` 强制落空 / `cbnz w16, +12` 开启强制跳转 / **`cbz w16, +12` 关闭强制跳转**，再以 `(orig & 0xfff8001fu) | (2u << 5u)` 重定向原 `tbz`/`tbnz` 到 `+8` 并回填两条 `B`）与 24 字节 `bool` 写槽（`add x<rt>, x22, #0x20` + 原 `stur` + `B`）排入同一个无重定位 `.rodata.<feature>` 段（全部内部跳转指向本地 `.L` 标签），复制进单张 `±128 MiB` RX 匿名页即可装下 70+ 位点。
   - **顺序写码期零副作用不变量**：落盘 4 字节 `B` 前必须保持 `enabled = 0` 且 `revision == applied`（使任意中途位点写失败时已打入的槽位 100% 透传原逻辑），仅在全部位点落盘成功后才 release 置位 `installed = 1`；若存在少数在 `enabled == 0` 路径上仍会主动改写控制流的特殊位点（如默认关闭时即强制跳转到 `belowScreen` 的隐藏钩子），必须排在补丁数组**最末位**，配合批量写码的写前全校验杜绝半成品非静默残留。
2. **多形态统一 APK 的外科门控（严禁全局伪造 `isPad` / `DeviceType`）**：
   - 当 OEM 将手机/折叠屏/平板桌面合并为字节完全一致的同一 APK 时，全局劫持 `DeviceConfig.isPad` 会破坏主屏网格、状态栏、旋屏与无关页面。应组合四层精准门控：
     - **硬件形态特征守卫**：在原生侧按 `ro.build.characteristics` 的精确词元 `tablet` 区分真实平板与手机，对统一版平板放行共享钩子同时跳过手机专属钩子，并对旧版非统一平板以共享核心解析器结果 fail-closed 隔离；
     - **调用方返回地址门控**：在共享 getter 中检查 `[x29, #8]`（有帧）或 `x30`（叶函数）是否精确等于目标工厂调用方的已解析返回 PC，仅放行该唯一调用点、其余全部调用方原样执行；
     - **容器/作用域与运行时模式门控**：在手势命中（`_handleDown`/`_hitTestIconHot`/`_handlePanDown`）、Hero 标签、长按菜单宽度等共用路径中按 `container` Smi 范围（如仅 Dock `-101..-106`，排除桌面 `-100`）条件改写，并刻意保留边缘返回判定（如 `_isInEdgeGestureArea`）未挂钩以防破坏手机侧滑返回；启用平板应用内悬浮窗（如 `type=2997`）时，其手势门控（如 `isDockGestureEnabled`）**严禁在桌面常开**（否则会将平板 `~204 dp` 悬浮手势安全区泄漏到桌面导致短上滑进入最近任务大面积失效），必须在桥接中通过隔离体静态表 `[x26, #0x78]` 实时读取模式管理器单例与应用内标志（偏移按版本结构化提取并做空表/`late` 哨兵/Smi 标记/惰性路径 `NZCV` 完整防呆），仅在应用内放行悬浮手势；
     - **竖屏锁定宿主内的旋屏分层协调**：当手机桌面进程锁定竖屏、仅靠内层 `Stack` 旋转实现横屏界面（`curRotation == 1` [90°] 或 `3` [270°]）时，根 `Overlay` 按钮不会随内层旋转，且竖屏锚定的底栏会遮挡横屏右侧卡片。须同步处理根 `Overlay` 横屏隐藏（写规范 `false = x22 + 0x30`）、内层旋转栈承载横屏按钮、就地切换 `PositionedDirectional` 边槽（如 `.end #0x17` ↔ `.start #0x0b` 与纵坐标/留白，零帧中 Dart 分配）及横屏藏起竖屏底栏；读取旋转角时优先采用由进入生命周期已最终化的控制器单例字段（如 `RecentsViewController.curRotation`，跨版本多点共识定位，旧版缺失时再降级回全局 `RotationHelper`），避免横屏应用内按 `KEYCODE_APP_SWITCH` 切入竖屏最近任务时被过期的全局旋转状态误隐藏底栏。
3. **同库补丁顺序碰撞（Prepare 与 Patch 必须分离）**：
   - 若 Dock 或最近任务钩子先于 Monet 改写了 `libapp.so` 中的共用方法（如 `IconComposer.applyStyle`），后运行的 Monet 解析器会因字节已被改动而拒接。
   - 规范：对同一 `.so` 拆成「阶段 1：原始只读镜像上共享 `Arm64DartEntryIndex` 完成全部模块 `Prepare` 发现」→「阶段 2：按稳定顺序落盘各模块补丁，写前再次校验 `expected` 字节」。
4. **共享未克隆缓存对象导致的 `RawImage` / `_SnappedRawImage` 生命周期崩溃**：
   - 当 OEM 图标缓存在淘汰或刷新时直接对共享 `ui.Image` 调用 `dispose()`、且 `State.dispose` 被优化为空操作时，重建 `RawImage.updateRenderObject → Image.clone` 会因 `disposed == true` 抛异常；新版桌面（如 `1383+`）还会按请求尺寸分支构造像素对齐兄弟控件 `_SnappedRawImage` / `_RenderSnappedRawImage` 走同一 `Image.clone` 入口。
   - 最小安全修法在叶节点 `Image.clone` 入口拦截，并预留**可选第二恢复槽位** `(return_pc, cid, spill_slot, image_field)`（旧版本自动置 `0` 零开销）：精确核对调用方返回 PC、`x29 - frame_size == original x15`、`x1` 已释放但同帧 `RenderImage` / `_RenderSnappedRawImage` 仍持有未释放且底层 engine 句柄完全一致的活包装器时，才将 `x1` 重定向到该活包装器并尾跳原 `Image.clone`；零堆变异、零泄漏、不伪造首次挂载图像。
5. **离屏渲染/Ticker 泄漏与编辑态拖拽冲突**：
   - 给桌面标签加长文本滚动（`Marquee`）或离屏卡片挂钩时，缓存页的隐藏 Ticker 可烧掉 >95% 单核 CPU；用 `TickerMode` 依页面可见性暂停离屏 Ticker，但须同时判断编辑态（拖拽跨页期间保持激活，避免落位动画卡死）。
6. **对象尺寸漂移防越界写入**：
   - 不可假设两个相似 Widget 的对象头大小恒定（例如 `ClipRRect` 在新版本扩至 `0x31c` 48 B，而 `ClipRSuperellipse` 仍为 `0x21c` 32 B；若盲目替换分配器，后续初始化存储将写穿对象末尾破坏相邻堆对象）。必须在解析器中显式核验尺寸标签与字段偏移配对（如 `RenderImage` `0xe1c + 0x63` vs `0xf1c + 0x6f`），不匹配即关闭对应替换。
7. **编译器寄存器互换、内联偏移与负收益回滚**：
   - 小版本升级常出现寄存器分配互换（如 `x1` ↔ `x4`）或微小 getter 被内联进调用方，解析器应通过结构验证提取真实寄存器编号/槽偏移传给桥接配置，而不是硬编码。
   - 任何性能向钩子必须以成对真机 A/B 指标验收：曾实测在 `RawImage.updateRenderObject` 中跳过克隆直接复用 `RenderImage` 句柄反而让 4 组 A/B 中 3 组的 late presents 恶化（111 → 138），**发现负收益须果断回滚并留档原因**。
8. **叶函数浮点早退绕过（严禁篡改兼控原生步长的静态标志）与入口 `null` 早退动作触发**：
   - 放宽动态图标降采样（如 `MamlImageDownsample.rootTargetPxFor`）时，切忌直接改写隔离体静态表中的全局开关（如 `[field_table+0x6ad8]` 可能同时控制 C/FFI `NativeImage` 结构体步长 `0x30` vs `0x28`，篡改会诱发原生越界崩溃）；应核验全部调用方是否以 `fcmp d0, 0.0; b.le <skip>` 判定跳过降采样，在叶函数返回处直接返回 `0.0` 或按倍率缩放 `d0`，做到零原生 ABI 副作用。
   - 拦截动作入口（如全局搜索胶囊 `startGlobalSearchByWindow`）时，先确认全部调用方均接受返回 Dart `null`（`x22`），再在 `.rodata.*` 无帧桥接中以 `ldar` 读开关、原始 AArch64 `svc #0`（`__NR_write = 64`）写 `EFD_NONBLOCK` `eventfd` 唤醒原生线程，随后直接 `mov x0, x22; ret`，全程不建栈帧、不触碰 `sp`、零 C/JNI 调用。
9. **同帧未装箱栈槽传递、结构体偏移结构化校验与 ARM64 浮点边界**：
   - 当同一函数中部两个位点需共享上下文而不想引入全局状态（保持可重入与多隔离体安全）时，须先查 `CompressedStackMaps` 确认目标溢出槽为未装箱原始槽（GC 根位图对应位为 `0`），并在生产解析器中结构化校验序言帧大小、依赖槽位的 `ldur`/`stur` 偏移及中间区间零写入；同时**惰性路径（`enabled == 0`）必须在检查开关后再清零栈槽**，避免未启用时改写调用方栈帧。
   - 桥接中直接按偏移读取外部 Dart 对象字段（如 `GridConfig.cellWidth` `+0x2b` 或 `Size.width/height` `+7/+0xf`）时，必须在解析器中锚定对应 getter 或访问序列结构化校验该偏移（`count == 1`），防止 OEM 结构体新增字段时静默将压缩指针误作 IEEE-754 `double` 读出。
   - 严守 ARM64 浮点硬件边界：`fmov` 浮点立即数最大仅 `31.0`；`fcmp` 遇 `NaN` 置 `N=0, Z=0, C=1, V=1`（`b.le`/`b.lt`/`b.ne` 跳转而 `b.gt`/`b.ge` 落空），因此在 `b.gt` 或 `fcvtzs` 前必须先校验 `double` 指数 `!= 0x7ff`；将 `double` 打包为 `float32` 存槽前还需额外拒绝 `float32` 溢出指数 `0xff`；若需严格匹配区间门控（如 `BaseOverlayView.setAlpha` 仅接受 `[0.0, 1.0]`，拒绝负数与 `NaN`），隐藏态判断必须用 `fcmp d0, #0.0; b.ne <clear>` 仅对 `±0.0` 标记隐藏、对 `>0`/`<0`/`NaN` 一律 fail-open 清零（严禁误用 `b.le` 吞入 `NaN` 或 `b.ls` 把被拒负值错标为隐藏）。
10. **Flutter 多视图隐藏浮窗的空 `_dirtyViewIds` 合成风暴抑制**：
    - 当宿主通过多视图引擎挂载全透明待命的辅助浮窗（如 `OverlayViewLight`、`alpha == 0.0` 的悬浮窗 `viewId > 0`）时，任意离屏/后台 Ticker 触发 `ScheduleFrame` 却未标脏任何 `RenderObject` 时，`RendererBinding.drawFrame` 的空 `_dirtyViewIds` 兜底分支（`cbz x1, composite`）仍会对该隐藏 `RenderView` 逐帧执行 `compositeFrame`，持续唤醒 SurfaceFlinger / 邻近 `passBlur` 层、阻止 LTPO 降至 1 Hz 并触发 OEM `powerkeeper` 低帧率异常上报。
    - 最小安全原生抑制闭环由“三处生命周期写点 + 一处热路径读点”构成，状态收敛为单个进程内 `alignas(8) uint64_t`（`stlr`/`ldar`，零额外 IPC）：
      - **创建点（先于响应式赋值）**：挂在窗口对象赋给 `RxObjectMixin.value=` **之前**，保证同步监听器里立刻调用 `setAlpha` 的写入永远晚于并胜出创建点；同时经 `[x26, #0x78]` 静态表动态校验当前处于隐藏初始态（如 `isLaptopMode == false`），仅在成立且非装箱 `viewId > 0`（有符号 `gt` 排除主视图 `0` 与非法负值）时记录，否则清 `0`；
      - **关闭点（无条件汇合）**：挂在关闭函数的**无条件**移除后汇合点（而非判空分支内），确保即使包装字段已先置空，也能可靠清 `0` 防止后续复用相同 `viewId` 的其它浮窗被误拦；
      - **`setAlpha` 点（动态槽拷贝 + 精确零值）**：若原指令为栈帧浮点加载（如 `ldur d0, [x29, #simm9]`）且偏移跨版本浮动，由解析器把原指令字动态写入 `.rodata.*` 桥接槽；仅 `±0.0` 写入 `viewId > 0`，`>0`/`<0`/`NaN` 一律 fail-open 清 `0`；
      - **`RendererBinding.drawFrame` 热路径**：首条指令即 `cbnz x1, .Lnonempty`（非空 `_dirtyViewIds` 时 1 条指令零访存、零 `NZCV` 修改直接快退，100% 放行首次挂载、主题/布局/最近任务更新与呼出动画）；仅当 `_dirtyViewIds` 为空且 `boot_active != 0`、`hidden_view_id != 0` 时，逐级对 `renderView` 与压缩 `flutterView`（动态注入字段偏移 + `add x16, x16, x28, lsl #32` 解压）执行 `null (w22)` + `late` 哨兵（`[x27, #0x40]`）+ HeapObject 标签（`tbz #0`）三重防呆，仅在 `viewId == hidden_view_id (> 0)` 时跳过 `compositeFrame`。
11. **离屏/未绘制 MAML 根 `Ticker` 的配对泊车与无条件尾跳唤醒闭环（禁止在 `V:0` 短路 `drawFrame`）**：
    - 当 `V:1` 浮窗已归零而主窗口 `V:0` 仍在空 `_dirtyViewIds` 下以 60–70 fps 空合成锁死 60 Hz LTPO 时，**严禁**把空 `_dirtyViewIds` 跳过扩展到 `V:0`（会误杀首帧、`scheduleForcedFrame`/`scheduleWarmUpFrame`、`didChangeMetrics` 与无脏节点合成回调），也**严禁**直接篡改 `Ticker._muted`、调 `Ticker.stop()` 或触发业务层 `pause_maml`（破坏组件状态机与唤醒契约）。
    - **配对双钩子（单页 `<= 4 KiB` `.rodata.*` + 四组精确栈图 `DartSpillLayout<true>`）**：
      - **Hook 1（泊车，`Ticker._tick` 调用 `Ticker.scheduleTick` 的 `BL` 位点）**：对非目标 `Ticker` 零 `NZCV` 污染快退；核验 `enabled != 0`、目标 tick 闭包、`MamlViewState ↔ _ticker ↔ _painter ↔ _canvasOriginPx` 双向闭环、`mounted`/`ready`/`1..33 ms` Smi 间隔、唯一重绘监听器为已认证 CID 的 `RenderCustomPaint`（`rcp._painter == painter && rcp._owner != null && rcp._needsPaint == true`），随后沿 `_parent` 最多向上走 8 步寻找满足同 `PipelineOwner`（`boundary._owner == rcp._owner`）与 `boundary._needsPaint == true` 的离屏边界：
        1. **已绘制后离屏**：`_layerHandle != null && _layer != null && layer._owner == null`；
        2. **冷启从未绘制过（真机实证必含）**：`_layerHandle != null && _layer == null && _wasRepaintBoundary == true`（`+0x2f` 须在解析器中对照 `RenderObject.markNeedsPaint` 的 `+0x5c..+0x78` 结构化验证）。冷启预构建但未曾翻页到达的离屏 `RepaintBoundary` 从未分配过 `OffsetLayer`，漏判此分支会导致 `.Lnode` 穿透边界撞满跳数而一直锁死 60 Hz；而即便对首帧刚挂载的可见控件触发泊车，当帧随后 0.2 ms 的 `handleDrawFrame` 首次绘制也会经 Hook 2 即时续排，零丢帧。
        命中后把 VM 永生常量 `true`（`x22 + 0x20`，无需写屏障）写入 `_painter._needsTick`（保证 `< 100 ms` 返回也能立刻 tick Rust）并返回 `null` 跳过本次 `scheduleTick`。
      - **Hook 2（唤醒，`_RustMamlPainter.paint` 清理完成后的唯一正常尾声）**：**永远常驻激活（绝不读开关/租约，也绝不检查 `layer.attached`）**——关闭开关或租约过期后已泊车实例仍可在下次绘制恢复，且 Flutter 合成子节点先 `paint` 后挂接 `layer`。从真实 GC 根槽 `[x29, #-0x70]` 恢复 `painter`，反向校验存活根与泊车态（`_future != null && !_muted && _animationId == null`），拆除当前栈帧、置 `x1 = ticker`，复用真实调用方 `RenderCustomPaint._paintWithPainter + 0x108` 的九槽栈图尾跳 `B Ticker.scheduleTick`（解析器同时须认证 `Ticker.scheduleTick` 零栈参/不吃入参 `x4` 以及 `SchedulerBinding.scheduleFrameCallback` 默认 `scheduleNewFrame = true (x22 + 0x20) -> BL scheduleFrame()`）。
