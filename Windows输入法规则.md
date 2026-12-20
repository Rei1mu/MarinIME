# Windows 输入法（TSF）规则

> 本文是 MarinIME 的“Windows 侧规则”单一事实来源。每条规则都经过本机验证，
> 或来自微软官方文档（learn.microsoft.com / msctf.idl / Windows SDK 的 msctf.h）。
> 参考实现：Rime 小狼毫 `WeaselTSF/Register.cpp`（唯一真正常驻的开源 TSF 输入法）。
> 生效日期：2026-10-21。

## 0. 结论：有 SDK，就是 TSF

Windows 上做输入法有三代接口：

| 接口 | 说明 | 本项目 |
| --- | --- | --- |
| IMM32（`imm32.dll`） | 1990 年代老接口，`IME` 靠键盘布局 DLL。已被微软标记为传统接口。 | 不用 |
| **TSF（Text Services Framework，`msctf.dll` + `ctfmon.exe`）** | Windows XP 起的主流框架。COM 组件模型，接口定义在 `msctf.idl` / `msctf.h`（Windows SDK）。 | **就是这个** |
| UWP TextServices | 面向应用商店应用的子集。 | 不用 |

关键文件与进程：

- `msctf.dll`：TSF 引擎本体。`ITfInputProcessorProfileMgr`、`ITfCategoryMgr`、
  `ITfThreadMgr` 都在里面。
- `ctfmon.exe`：CTF 辅助进程，持有/枚举 TIP。**它不是受保护进程**，
  普通用户可直接结束，Windows 会自动重启它（这是 reload DLL 的原理）。
- 宿主进程（VS Code、浏览器、资源管理器）在自己的线程里创建 thread manager，
  激活 profile 时**在自己进程内加载 TIP DLL**（in-proc COM server）。
- `explorer.exe`：Win11 的 Win+Space 切换器（`InputSwitch`）和任务栏输入指示器
  都长在 explorer 里，且**绑定启动时连接的 ctfmon**。ctfmon 一旦重启，
  不重启 explorer 的话切换器会「按了没反应」——本机两次实证
  （15:06 InputSwitch 崩溃、15:36/17:40 陈旧 ctfmon 绑定）。
  **reload ctfmon 之后如果切换器失灵，第一动作是重启 explorer，不是查注册表。**
- `TextInputHost.exe`：Win+Space 浮层的宿主进程。它和 explorer 的 InputSwitch
  一样，绑定启动时连接的 ctfmon。**杀 ctfmon 后只重启 explorer 不够——
  TextInputHost 会死在旧 ctfmon 的连接上，症状是「切换有时有效有时没效」。**
  正确顺序：ctfmon 先重生并稳住 → 杀 TextInputHost → 杀 explorer →
  用户按 Win+Space 时系统拉起全新 TextInputHost。三者一致才谈得上切换。
- **绝对不要删除 `User Profile` 列表条目（`0804:{clsid}{profile}`）做隔离实验**：
  CTF 会连带删掉 `HKCU\SOFTWARE\Microsoft\CTF\TIP\{clsid}\LanguageProfile\...
  \Enable=1`，而恢复列表条目不会恢复它。症状：列表里有、切得动、但
  `DllGetClassObject` 永不出现，TIP 从不实例化。要恢复就重建该 Enable 键
  再杀一次 ctfmon。

### SDK 结论

- 官方"输入法 SDK"就是 **TSF 本身**：Windows SDK 里的 `msctf.h` +
  `msctf.idl`（`ITfTextInputProcessor` / `ITfKeyEventSink` / `ITfEditSession` /
  `ITfInputProcessorProfileMgr` / `ITfCategoryMgr` / `ITfContext` / `ITfRange` /
  `ITfComposition` / `ITfThreadMgr` / `ITfContextView`……）。
  没有比这更高级的封装。注册侧再加一个无导入库的 `input.dll!InstallLayoutOrTip`。
- UWP 应用另有一套（`Windows.UI.Text.Core`），桌面软件用不上。
- **开源参考实现**（按对我们的贴合度排序）：
  1. **Rime Weasel `WeaselTSF/`**（C++/ATL）：最贴近本项目结构的 TSF-only TIP。
     `Register.cpp` = 注册链标准答案；`TextService.cpp` = 服务主体；
     `EditSession.cpp` = 组字。它的行为与本文规则逐条一致。
  2. **Google Japanese Input / Mozc `src/win32/tip/`**（~79 个文件）：
     工业级最全实现。`tip_keyevent_handler` / `tip_edit_session_impl` /
     `tip_composition_util` / `tip_ui_element_*` / `tip_lang_bar` 可对照印证
     按键两段式、编辑会话组字、候选 UI、语言栏各自的做法。
  3. 微软拼音（本机注册表可直接读）——定义"正确形状"的对照面。

## 1. 注册链（顺序即规则）

一个 TIP 要被系统认下，必须走完四步，缺一步就出对应的故障：

### 1.1 COM 类注册（手写注册表，唯一允许手写的一处）

```
HKCR\CLSID\{clsid}\InprocServer32
    (默认)      = <DLL 绝对路径>
    ThreadingModel = Apartment          ← TIP 必须是 Apartment
```

- HKCU 覆盖 HKLM，两处都会写（HKCU 无需管理员）。
- `ThreadingModel=Apartment`：msctf 在自己的单线程套间里创建 TIP。写 `Both` 能跑但不规范。
- **路径必须是所有进程都能读的位置**。指向 `D:\dev\...` 时，Win11 记事本这类
  Store 包进程（AppContainer）根本加载不到，表现为“能选中、无候选”。
  正确做法同小狼毫：先拷贝到 `%ProgramFiles%\MarinIME\`，再注册那个副本。
- **x86/x64**：64 位 DLL 只能进 64 位宿主。32 位宿主（老 32 位应用）需要单独的
  x86 副本。本项目适配器不持有词典，理论上可直接编 x86 副本覆盖 32 位宿主。

### 1.2 语言 profile（走 API，不手写）

`ITfInputProcessorProfileMgr::RegisterProfile`，12 个参数
（`rclsid, langid, guidProfile, pchDesc, cchDesc, pchIconFile, cchFile,
uIconIndex, hklSubstitute, dwPreferredLayout, bEnabledByDefault, dwFlags`）：

- `langid`：`0x0804`（中文）。只注册中文，别注册 en-US——两个语言各出一个条目没意义。
- `hklSubstitute`：**必须是 0**。曾传入真实布局 `0x08040804`，等于宣称“本 profile
  顶替微软拼音的布局”，与 `HKCU\Keyboard Layout\Preload` 撞车，
  后果是 Win+Space 切换器连浮层都不弹。微软自己的 TIP 都没有 SubstituteLayout。
- `dwFlags`：0。带 `TF_RP_HIDDENINSETTINGUI` 会在设置界面隐藏条目。
- `bEnabledByDefault`：TRUE。
- **GUID/IID 只能来自 msctf.idl**。自造 IID 会让 QueryInterface 返回
  `E_NOINTERFACE`，服务从不被激活——本项目踩过：
  `IID_ITfInputProcessorProfileMgr` 是 `{71C6E74C-...}`（写错一位就全盘静默失败）。

### 1.3 Category（最关键、最少被写全的一步）

`ITfCategoryMgr::RegisterCategory(clsid, catid, clsid)`。

**只注册 `GUID_TFCAT_TIP_KEYBOARD` 一个，是“Win+Space 里列得出、切上去
毫无反应”的经典原因。** 中文资料原话：「TSF 注册种类不够，会造成 win8 以上
系统或其部分程序切换不了、输入法图标不正常、部分特别的程序码不了字」。

#### 注册哪些：以本机“能用的键盘 TIP”为准，不要照抄小狼毫的 16 个

2026-10-22 在本机逐字节测量了三方的实际注册集（工具
`tools/dump_ctf_tip.py` + `tools/who_registers_cat.py`）：

| | 微软拼音 | 青简 | 旧 MarinIME |
| --- | --- | --- | --- |
| 类目数 | **10** | **8** | 16 |

微软拼音注册的 10 个：`046B8C80` DISPLAYATTRIBUTEPROVIDER、`13A016DF`
IMMERSIVESUPPORT、`25504FB4` SYSTRAYSUPPORT、`34745C63` TIP_KEYBOARD、
`364215D9` COMLESS、`3AF314A2` DUALMODE、`49D2F9CE` SECUREMODE、
`49D2F9CF` UIELEMENTENABLED、`74769EE9` LOCALSERVER、`CCF05DD7`
INPUTMODECOMPARTMENT。其中 DUALMODE/LOCALSERVER 是**给 out-of-proc
本地服务器型 TIP 用的**（微软拼音就是 ChsIME.exe），我们是 in-proc DLL，
注册它会让 CTF 试图把我们当 EXE 启动 → 永远不加载 DLL。

青简注册的 8 个（**MarinIME 现在采用这一组**）：

| GUID | 名字 | 作用 |
| --- | --- | --- |
| {34745C63-B2F0-4784-8B67-5E12C8701A31} | TIP_KEYBOARD | 键盘输入处理器；没有它 CTF 不给派按键 |
| {49D2F9CE-1F5E-11D7-A6D3-00065B84435C} | TIPCAP_SECUREMODE | 安全桌面（UAC/CAD 界面）可用 |
| {49D2F9CF-1F5E-11D7-A6D3-00065B84435C} | TIPCAP_UIELEMENTENABLED | 允许显示 UI 元素（候选窗） |
| {CCF05DD7-4A87-11D7-A6E2-00065B84435C} | TIPCAP_INPUTMODECOMPARTMENT | 理解转换模式 compartment（中/英切换状态） |
| {364215D9-75BC-11D7-A6EF-00065B84435C} | TIPCAP_COMLESS | 支持 COM-less 宿主 |
| {13A016DF-560B-46CD-947A-4C3AF1E0E35D} | TIPCAP_IMMERSIVESUPPORT | Win8+ 新式 Win+Space 切换器据此激活 profile |
| {25504FB4-7BAB-4BC1-9C69-CF81890F0EF5} | TIPCAP_SYSTRAYSUPPORT | 出现在系统托盘输入法指示器 |
| {046B8C80-1647-40F7-9B21-B93B81AABC1B} | DISPLAYATTRIBUTEPROVIDER | 显示属性提供者 |

#### 不要再注册的 8 个（旧 MarinIME 照抄小狼毫多出来的）

全机测量（`tools/who_registers_cat.py`）显示，这 8 个 GUID **没有任何一个
键盘 TIP 注册**，注册它们的全是非键盘/基础设施类 TIP：

| GUID | 名字 | 本机唯一/主要注册者 |
| --- | --- | --- |
| {534C48C1-0607-4098-A521-4FC899C73E90} | CATEGORY_OF_TIP | `{78CB5B0E-…}` 内部 CTF TIP（无 CLSID 键、无 Description、无 Enable，不是键盘 TIP） |
| {364215DA-75BC-11D7-A6EF-00065B84435C} | TIPCAP_WOW16 | `{E429B25A-…}` 繁体大易输入法 |
| {9B7BE3A9-E8AB-4D47-A8FE-254FA423436D} | PROP_AUDIODATA | `{DCBD6FA8-…}` 语音识别 |
| {7C6A82AE-B0D7-4F14-A745-14F28B009D61} | PROP_INKDATA | `{F25E9F57-…}` CPenIMX 平板笔迹插入 |
| {24AF3031-852D-40A2-BC09-8992898CE722} | PROPSTYLE_CUSTOM | 语音识别 / CPenIMX / 多个校对类 TIP |
| {565FB8D8-6BD4-4CA1-B223-0F2CCB8F4F96} | PROPSTYLE_STATIC | CPenIMX / 校对类 TIP |
| {85F9794B-4D19-40D8-8864-4E747371A66D} | PROPSTYLE_STATICCOMPACT | CPenIMX |
| {B95F181B-EA4C-4AF1-8056-7C321ABBB091} | DISPLAYATTRIBUTEPROPERTY | `{78CB5B0E-…}` 内部 CTF TIP |

这些是在声明“我提供音频属性 / 墨迹属性 / 各种文本样式 / 显示属性”，而这个
DLL 一项都不实现。微软拼音和青简都不注册。

**清残留**：这 8 个的键不会因为改了 `CATEGORIES` 而自动消失
（`DllUnregisterServer` 只遍历 `CATEGORIES`）。代码里用
`tsf.LEGACY_CATEGORIES` + `pruneLegacyCategories()` 双向删除
（`Category\Category\{cat}\{clsid}` 与 `Category\Item\{clsid}\{cat}`），
`register.ps1` 里也列了同一份清单做兜底（HKLM + Wow6432Node 两处），
注册后验证段会检查类目数**恰为 8**，多一个少一个都算 FAIL。

本地验证方法（不靠猜，直接读键）：

```powershell
python tools\dump_ctf_tip.py marin qj pinyin   # 三方结构对比
python tools\who_registers_cat.py               # 每个类目 GUID 全机谁注册
python tools\ctf_user_state.py                  # 每用户 CTF 状态 + 列表排序
```

### 1.4 Win+Space 列表条目（决定“列不列得出”）

```
HKCU\Control Panel\International\User Profile\zh-Hans-CN
    0804:{clsid}{profileGUID} = DWORD <排序位次>
```

- **这是排序位次，不是布尔开关**。手写 1 会和已经占位 1 的微软拼音撞车，
  切换器行为变得不可靠。正确写法是 `InstallLayoutOrTip("0x0804:{clsid}{profile}")`
  （`input.dll` 导出，本机实测返回 TRUE 且会自动重排序）。
- 条目缺失 = IME 在 Win+Space 里不存在；条目在但 CTF 不认 = 切上去没反应。

### 1.5 每用户 CTF profile（决定“CTF 是否实例化 TIP”）

```
HKCU\SOFTWARE\Microsoft\CTF\TIP\{clsid}\LanguageProfile\0x00000804\{profile}
    Enable = DWORD 1
```

微软拼音有这个键（内容只有 `Enable=1`）。缺它，CTF 认为该 profile 对本用户
不可用，**不会实例化 TIP**——DLL 永远不会被加载，`DllGetClassObject` 都不会被调。

## 2. 激活与按键（实例化之后）

1. `DllGetClassObject` → `IClassFactory::CreateInstance`。
2. CTF 调 `ITfTextInputProcessor::Activate(this, tid)`。这里
   `QueryInterface(ITfKeystrokeMgr)` 后调 `AdviseKeyEventSink`。
   失败点都会留日志：`activate: AdviseKeyEventSink hr=0x...`。
3. **按键两段式**：先 `OnTestKeyDown` 问“吃不吃”，决定 `pfEaten`；吃了才有
   `OnKeyDown` 干活。`OnTestKeyDown` 不吃 = 字符直接进应用，表现为“打不出字”。
   `OnKeyUp` 永远不吃。
   **推论（2026-10-22 踩过）：`OnKeyDown` 只对“被自己吃掉的键”触发。** 放行的键
   （如 Shift、快捷键）可能根本收不到 `OnKeyDown`/`OnKeyUp`。凡是要**逐键追踪**
   一个“不吃”的键（典型：Shift 轻按切中英），必须把追踪放进**每键必调的过滤器
   `OnTestKeyDown`/`OnTestKeyUp`**，不能只写 `OnKeyDown`/`OnKeyUp`。
3b. **中英转换 = 轻按 Shift 切换**（2026-10-22 实现）。`TextService.english_mode`
   持久态；`classify()` 英文模式下一切键 `.pass`（字母直通、含小写）。`Shift+字母`
   仍是宿主原生大写、`Shift+Tab` 等组合都不触发切换——靠 `shift_used`（Shift 按住期间
   落下任何非 Shift 键即置位）区分“轻按”与“Shift+键”。切换逻辑 `maybeToggleShift()`
   幂等，`OnTestKeyUp`+`OnKeyUp` 都调（防个别宿主只触发其一）。切换有“中/英”toast 提示。
4. **组字只能走编辑会话**，且**必须异步**（`TF_ES_ASYNC|TF_ES_READWRITE`）：
   `RequestEditSession(TF_ES_ASYNC|TF_ES_READWRITE)` → `DoEditSession` →
   `ITfContextComposition::StartComposition` → `ITfRange::SetText` →
   `ITfComposition::EndComposition`。直接往文档塞字符是错的。
   `TF_ES_SYNC` 会崩宿主：Win11 新记事本等沉浸式应用的文本存区隔着进程边界，
   同步读写让 `textinputframework.dll` 访问违例（青简 2026-10-22 实证）。
   异步回调晚于按键返回，每次请求分配独立 `EditSession` COM 对象，
   文本在请求时快照进对象（`src/tsf.zig`）。
5. **失焦两条路都要接**：切文档走 `ITfKeyEventSink::OnSetFocus`；切应用窗口
   走 `ITfThreadFocusSink::OnKillThreadFocus`（`OnSetFocus` 不触发）。
   sink 经 thread mgr 的 `ITfSource::AdviseSink` 挂上。两条路汇到同一
   `setFocus(false)`：把开着的 reading 原样 commit。
6. **必须实现 `ITfCompositionSink::OnCompositionTerminated`**：应用（或别的 TIP）
   自行结束组字时清掉缓存的 `ITfComposition`，否则下次按键写穿野指针。
7. **TSF 线程内禁止 `PostQuitMessage`**：候选窗的阻塞泵只许在独立进程
   （`--ime` 模式）里用；在宿主进程发 WM_QUIT 会杀掉宿主的消息循环。
8. 30 秒无操作记得 `Deactivate` 里 Unadvise，否则句柄泄漏。

## 3. 候选窗规则

- 用 GDI 自绘窗口类，**不要 Direct2D**（本项目踩过：D2D 需要手写 COM vtable，
  参数个数写错窗口根本建不出来）。
- 定位三级回退：`ITfContextView::GetTextExt`（拼写串范围）→
  `GetScreenExt`（上下文区域）→ `GetCaretPos`/`GetCursorPos`。
- 焦点应用的前景窗口可以是嵌入的子窗口，`set_position` 必须用屏幕坐标。
- 窗口不得在宿主进程内跑阻塞消息泵；TSF 模式下只做非阻塞驱动
  （`PostMessage` 替换 `SendMessage`，泵深度设上限）。

## 4. 本机实测翻车清单（每条都是真实故障）

| # | 错误做法 | 后果 | 正确做法 |
| --- | --- | --- | --- |
| 1 | `IconFile` 指向自己的 DLL | 我们的 DLL 没有图标资源，`InputSwitch.dll` 解引用空指针崩溃 `0xc0000005`，Win+Space 没反应 | 指向 `%SystemRoot%\System32\InputMethod\Shared\ResourceDll.dll` + `IconIndex=0` |
| 2 | `hklSubstitute` 传真实布局 `0x08040804` | 切换器浮层不弹 | 传 0 |
| 3 | User Profile 列表值手写 1 | 与微软拼音抢排序位 | `InstallLayoutOrTip` |
| 4 | `InprocServer32` 指向 `D:\dev` | Win11 记事本（Store 包）加载不到 | 装 `%ProgramFiles%\MarinIME` 再注册副本 |
| 5 | 只注册 1~2 个 category | 列得出、切不动 | 注册 16 个（见 1.3） |
| 6 | 日志写在 DLL 同目录 | 装到 Program Files 后标准用户无写权限，日志静默失败，误判“DLL 从未加载” | 日志写 `%LOCALAPPDATA%\MarinIME\` |
| 7 | 引擎 exe 没跟 DLL 装一起 | 适配器按 `modulePathOf(DLL)` 找引擎，spawn 失败 = 无候选 | `register.ps1` 同时拷贝 `marin_tsf.dll` 和 `marin_engine.exe` |
| 8 | 重编译后不 reload | ctfmon 持有旧映像，改了半天没反应 | `reload.ps1`（杀 ctfmon，不需要管理员） |
| 9 | 在 Win11 记事本里测 TSF | 记事本是 Store 包，不加载 msctf，任何 TSF 输入法在它面前都“没反应” | 用 VS Code / 浏览器地址栏 / 资源管理器地址栏 |
| 10 | reload ctfmon 后不重启 explorer | Win+Space 切换器绑在死的旧 ctfmon 上，「按了没反应、切不到输入法」 | reload 后重启 explorer（`Stop-Process -Name explorer -Force`，系统自动拉起） |
| 11 | 用 ctypes+RichEdit 探针证明“CTF 拒绝加载” | 假阴性：该宿主里连微软自家 in-proc TIP 都不实例化。不能证明任何事 | 只信 DLL 自己的日志与真实程序里的行为 |
| 12 | register.ps1 每次先删 HKLM profile 再让 RegisterProfile 重建；HKCU `Enable` 只在杀 ctfmon **之前**写 | 2026-10-22 实测：注册时验证 OK（`per-user CTF profile (Enable=1)`），几分钟后键被 CTF 删掉。症状 = 列表里有、切得动、`DllGetClassObject` 只有一条 shell 探测、TIP 从不实例化，**从来打不了字** | 不删正确形状的 HKLM profile（RegisterProfile 幂等）；杀 ctfmon → 等重生 → **之后再写一次 HKCU Enable**。register.ps1 与 reload.ps1 都已按此实现（HKCU 写不需管理员） |
| 13 | 起组字用 `GetSelection` | 没有显式选区的上下文（普通编辑控件）返回 0 个选区，组字静默放弃 = 敲键无反应 | `ITfInsertAtSelection::InsertTextAtSelection(ec, TF_IAS_QUERYONLY, …)` 拿插入点 range（青简同款，IID `{55CE16BA-…}`） |
| 14 | ~~在**早就开着的 Windows Terminal** 里测（powershell 的默认宿主就是 WT）~~ **该理论已于 2026-10-22 实测证伪，见 #16** | ~~WT 进程启动早于注册时，它缓存的 TIP 列表里没有我们~~ —— 错。老进程**能**加载新注册的 TIP | 见 #16 |
| 15 | 以为 Win+Space 切一下全系统都生效 | `ActivateLanguageProfile` 是**每线程**的：切换器把激活落在切换器自己所在进程（explorer，日志里能看到它实例化我们的 TIP），目标线程/新窗口仍拿默认 profile（微软拼音，`GetProfile` dwFlags=0x3 ACTIVE）。表现为"图标切了、输入还是英文" | 每个新窗口都要在该窗口里切一次；想让新窗口默认就是 MarinIME 需要改默认 profile（User Profile 排序值**不是**开关，实测无效） |
| 16 | 拿"宿主进程启动早于注册"解释 TIP 不加载；照抄小狼毫的 16 个 category | **证伪实验（2026-10-22）**：青简 DLL 创建于 10/22 7:45:47，WindowsTerminal(35044) 启动于 10/21 9:45、WorkBuddyAI(17184) 启动于 10/17——青简比它们晚装 22 小时/5 天，却已被它们加载；MarinIME 10/22 6:39 安装、7:17 注册，同样晚于它们启动，却没加载。**进程新旧不是原因，注册内容才是。** 同期实测：msedge(27996, 10/5 启动)、explorer、conhost 都成功加载过 marin_tsf.dll，唯独 WT 与 WorkBuddyAI 从没加载过。真实差异 = 我们多注册的 8 个 category（见 1.3），青简和微软拼音都不注册它们 | 已把 CATEGORIES 减到青简同构 8 个 + `pruneLegacyCategories()` 清残留 + register.ps1 兜底清 HKLM/Wow6432Node。重注册后用 `python tools\dump_ctf_tip.py marin qj` 对比，类目数应恰为 8 |
| 17 | 用 PowerShell `Test-Path "HKCR:\CLSID\..."` 判断 COM 注册是否存在 | 本机 `HKCR:` PSDrive 不可用，对带花括号的路径返回**假阴性**（实测：reg.exe 查得到、Test-Path 说不存在），据此会误判"64 位 COM 视图缺失"而去做错修改 | 一律用 `reg query "HKCR\CLSID\{...}" /s`，或查 `HKLM:\SOFTWARE\Classes\CLSID\...`。register.ps1 的验证段早有此注释 |
| 18 | 用 `tasklist`/`Get-Process` 子进程检测"新起的控制台窗口" | tasklist 自身是控制台程序，会派生自己的 conhost → 检测到即退的幻影 PID | 用 EnumWindows 窗口快照差分（`tools/probe_host_e2e.py` 已实现） |

### 无法用来证明/证伪加载的方法

ctypes + `SES_USECTF` 的 RichEdit 宿主永远不会让 CTF 创建任何 TIP（实测：
微软拼音 out-of-proc 对照组不适用；`tiptsf.dll`（Tablet PC，in-proc、
`IsEnabledLanguageProfile=1`）同样不加载）。`ActivateLanguageProfile`
返回 S_OK 也不加载任何 TIP（探针里 tiptsf.dll 同样 absent）——实例化是懒的。
**唯一可靠信号是 `marin_debug.log` 里的 `DllGetClassObject called` + PID**，
以及真实程序里打字的行为。

可靠的端到端验证（2026-10-22 定型）：`python tools\probe_host_e2e.py
notepad.exe` —— 新起一个宿主窗口、强前台、点一下、Win+Space、打
`nihao`，然后读日志：出现 `DllGetClassObject`→`activate: done`→
`keydown vk=.. act=letter`→`convert .. -> N candidates`→`cw.show` 即全链路
通。Win11 记事本走 CoreWindow 现代输入栈，和 Windows Terminal 同代，可作
WT 的替身。

### 探针的四条必守规矩（2026-10-22 全部踩过，都表现成"IME 坏了"）

| # | 错误做法 | 实际发生了什么 | 正确做法 |
| --- | --- | --- | --- |
| 19 | `LETTERS = [ord(c) for c in "nihao"]` | **字母的虚拟键码是 `0x41–0x5A`，等于大写字母的 ASCII。**`ord('n')=0x6E` 是小键盘小数点键，TIP 收到非字母键、**正确地**放行 → 日志一片 `act=pass`，看起来像"IME 不吃键、打不出字"。为此冤枉了 Shift 两轮 | 一律 `ord(ch.upper())`。其他探针（`tsf_host_probe.py` 等）本来就对，只有三个 e2e 探针写错 |
| 20 | 用**整份日志**判断"TIP instantiated" | Win11 记事本是**单进程多窗口**，pid 跨轮不变，上一轮轮次里的 `[pid:` 行让整份匹配永远命中 → 连报三轮"instantiated"其实啥也没发生 | 只跟**启动前的日志增量**比；实例化判据也只看增量里有没有新的 `DllGetClassObject` |
| 21 | 固定按 N 次 Win+Space | Win+Space 是**循环切换**：MarinIME 已激活时第一按反而切走 | 按到增量日志里出现新的 `DllGetClassObject` 为止（至少留 6 次） |
| 22 | 每轮之间不杀宿主进程 | 进程一直持有旧 DLL 映像，新编译的字段（如 `sh=`）根本不出现，会以为没编译进去 | 每轮 `Stop-Process` 掉宿主再重开 |

另外：Win+Space 遮罩会抢焦点（TIP 打 `focus lost`），打完切换要**再点一次宿主窗口**再打字。

## 5. MarinIME 的标准流程

```powershell
# 改代码后：编译 → 提权注册（含安装副本 + 重载 ctfmon）
.\scripts\build.ps1
python tools\elevate_register.py        # 弹 UAC，用户点是
# 只改 marin_engine.exe 时不用 reload：独立进程，空闲 60s 自退
```

注册这件事**可以完全由助手自己做**，用户只需点 UAC 的"是"。两个入口：

- `python tools\elevate_register.py` —— 标准注册（跑 `scripts\register.ps1`，日志 `zig-out\bin\register.log`）
- `python tools\elevate.py <script.ps1>` —— 通用提权运行器，任何要写 HKLM 的诊断脚本都能用（日志 `zig-out\bin\elevated.log`）

**DLL 被宿主占用时注册会在写第一个键之前整体失败**（`Copy-Item` 报"正由另一进程使用"；
占用者通常是 msedge / msedgewebview2 / SearchHost / 多个 explorer）。
`register.ps1` 的 `Install-TipDll` 已解决：NTFS 允许重命名打开的文件 → 旧映像改名让位
（`marin_tsf.dll.old-<时间戳>`）→ 拷新的进去 → 结束删残留。**不需要杀用户浏览器、不需要重启。**

日志位置：`%LOCALAPPDATA%\MarinIME\marin_debug.log`（标记文件
`marin_debug.on` 放 DLL 同目录或该目录均可，删标记即停）。

排障判据（按顺序）：

1. `DllGetClassObject called` 有没有？——没有 = 没走到实例化，查 1.1~1.5。
   **只有一条、之后永远没有 `ClassFactory::CreateInstance`** = 注册表缺
   HKCU `Enable` 键（查 1.5；explorer/TextInputHost 的探测调用会留下这一条，
   容易误判成“DLL 已加载”）。
2. `activate: AdviseKeyEventSink hr=0x0` 有没有？——没有 = 激活失败。
3. `keydown vk=0x.. act=..` 有没有？——按键没到 TIP。
4. `convert 'nihao' -> N candidates`——引擎/词典问题。
5. `composition: InsertTextAtSelection hr=..` / `cw.show ...`——组字/候选窗问题。

## 6. 参考

- 微软文档：`ITfInputProcessorProfileMgr::RegisterProfile`、
  `ITfKeyEventSink`、`Text Services Framework`（learn.microsoft.com/windows/win32/tsf）
- **Rime Weasel** `WeaselTSF/Register.cpp`：只手写 CLSID 一处、profile 全走
  RegisterProfile 的完整参考。**但它那 16 个 category 不要照抄**——见 1.3，
  其中 8 个是它自己实现的能力，我们一项都没有。
- **Google Mozc** `src/win32/tip/`：工业级 TIP 全模块（按键/编辑会话/UI/语言栏）
- **青简** `D:\dev\qingjian\apps\windows\tsf\src\com\registry\mod.rs`：
  Rust TSF 的 `Register` + `AddLanguageProfile`，**8 个 category 的活参照**
- 本机诊断工具（都是只读，不改任何状态）：
  - `tools/dump_ctf_tip.py <名字...>` — 递归转储并 diff 多个 TIP 的注册形状
    （内置 `marin` / `qj` / `pinyin` 三个名字，覆盖 64 位、Wow6432Node、
    HKCU、CLSID 四个视图）
  - `tools/who_registers_cat.py` — 全机 22 个 TIP 里每个 TFCAT GUID 谁注册
  - `tools/ctf_user_state.py` — 每用户 CTF profile 的 Enable + 输入法列表排序
  - `tools/diag_who_loads_what.py` — 每个进程实际加载了哪个 IME DLL
  - `tools/probe_host_e2e.py <exe> [args] [presses]` — 端到端探针
- 本机微软拼音 profile 直接读注册表对比：
  `HKLM\SOFTWARE\Microsoft\CTF\TIP\{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}\LanguageProfile\0x00000804\...`
