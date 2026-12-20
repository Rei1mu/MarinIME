# MarinIME — Zig 编写的 Windows 输入法

纯 Zig 实现的 Windows 输入法：TSF 键盘 TIP（`marin_tsf.dll`）+ 独立进程模式（`marin.exe --ime`）。支持中文拼音、日文罗马字、英文前缀补全。

工程约定、构建命令、排障顺序见 [`AGENTS.md`](AGENTS.md)。

## 当前状态

| 模块 | 内容 | 状态 |
|------|------|------|
| 转换内核 | 三语统一 `Converter` 接口（state + vtable） | 完成 |
| 中文 | 拼音词库 + Viterbi 路径搜索 + 前缀补全 | 完成 |
| 日文 | 罗马字 / 直假名双模式 + 假名→汉字 | 完成 |
| 英文 | 9,894 词内嵌词库 + 前缀补全 + 用户学习 | 完成 |
| 候选窗 | GDI 绘制，按光标定位，置顶不抢焦点 | 完成（已截屏实证） |
| TSF 集成 | 真实 TSF ABI：`ITfTextInputProcessor` + `ITfKeyEventSink` + 编辑会话组字 | 待真机验证 |
| 注册 | `DllRegisterServer` 写 CLSID + profile + keyboard category | 完成 |

## 构建

```powershell
.\scripts\build.ps1        # zig build + zig build test
```

工具链在 `.toolchain/`，不在 PATH 上；脚本会自己导出。产物在 `zig-out\bin\`。

## 安装（管理员）

```powershell
.\scripts\register.ps1     # regsvr32 /s + 重启 ctfmon
.\scripts\reload.ps1       # 重新编译后重载
.\scripts\unregister.ps1   # 注销
```

注册后 `Win+Space` 选择 “MarinIME”。

## 运行模式

```powershell
zig-out\bin\marin.exe --demo            # 非交互：英文补全演示
zig-out\bin\marin.exe                   # TUI 测试器（/lang en|zh|ja，/quit）
zig-out\bin\marin.exe --window          # TUI + 原生候选窗
zig-out\bin\marin.exe --ime --lang=zh   # 独立进程输入法（Ctrl+Shift+Esc 退出）
zig-out\bin\marin.exe --probe-window    # 自检：把候选窗停 8 秒供截屏
```

`--ime` 的按键：字母累积拼音；空格 / 回车 / Tab 上屏；`1`~`9` 选第几个；
上下键切换；Esc 取消；`Ctrl+Shift+Esc` 退出。没有候选时窗口会显示原始输入
（`1.nihao`），所以敲键期间屏幕一直有反馈。

## 文件清单

| 文件 | 作用 |
|------|------|
| `src/tsf.zig` | TSF 服务：COM 对象、键事件、组字与上屏 |
| `src/tsf_dll.zig` | COM DLL 入口 + 注册/注销 |
| `src/candidate_window.zig` | 候选窗（纯逻辑 + GDI 外壳） |
| `src/ime.zig` | 独立进程模式（键盘钩子 + SendInput） |
| `src/win32.zig` | Win32 / GDI / 注册表绑定 |
| `src/converter.zig` | 统一转换器接口 |
| `src/language/` | en / zh / ja 三个转换器 |
| `src/root.zig` | 可执行入口（TUI / demo / ime / window） |

## 关键 API

```zig
// 转换核心
var converter = converter.Converter.init(allocator);
const cands = try converter.convert(allocator, "nihao");

// TSF 服务
const svc = try tsf.TextService.init(allocator);   // 由 ClassFactory 创建
// CTF 调用 Activate -> AdviseKeyEventSink -> OnKeyDown -> 编辑会话组字
```

## 许可

待定。
