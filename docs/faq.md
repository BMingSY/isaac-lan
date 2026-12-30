# 常见问题（FAQ）

## 安装包里的脚本分别做什么？

完整解压安装包后，Windows 玩家可以按需要双击根目录的 `.cmd` 文件。Linux 和 Steam Deck 玩家在终端运行 `install.py`。

| 玩家运行的脚本 | 用途 |
| --- | --- |
| `Install.cmd` | 在 Windows 上安装或修复 Isaac LAN。按提示选择实际启动的 `isaac-ng.exe`。 |
| `Uninstall.cmd` | 从所选游戏目录卸载 Isaac LAN，保留会话数据和日志。 |
| `Diagnose-Startup.cmd` | 游戏中缺少局域网入口时，检查当前进程或录制下一次启动，自动打开带处理办法的中文报告。 |
| `Analyze-Startup-Trace.cmd` | 重读已保存的启动录制。双击分析本机最近一次录制，把指定的 `startup.pml` 拖到脚本上可分析那一份。 |
| `Collect-Steam-Logs.cmd` | Steam 邀请、建房、加入或连接异常时，收集本机联机日志，在 Windows「下载」目录生成可反馈的 ZIP。 |
| `install.py` | 在 Linux／Steam Deck 上为 Proton 版安装、卸载或查询状态。用 `--game-directory` 指定游戏目录，`--mode` 可选 `Install`、`Uninstall` 或 `Status`。 |

下列 PowerShell 脚本由上述 Windows 入口自动调用。

| 自动调用的脚本 | 用途 |
| --- | --- |
| `install.ps1` | 执行 Windows 安装和卸载，核对游戏目录、安装记录及文件归属。 |
| `collect_steam_logs.ps1` | 读取近期启动及联机日志，整理 Steam 连接事件与线路采样并生成反馈 ZIP。 |
| `startup-diagnostics/Capture.ps1` | 调度当前进程检查、启动录制或已有录制回放，保存并打开报告。 |
| `startup-diagnostics/Report.ps1` | 汇总游戏进程、模块路径、Windows 事件和启动日志，生成中文报告。 |
| `startup-diagnostics/Findings.ps1` | 核对安装文件、游戏与 Steam 的兼容性设置、进程策略、DLL 访问顺序和菜单错误，给出处理办法。 |
| `startup-diagnostics/ReplayFacts.ps1` | 随录制保存进程快照，回放时核对录制标记、游戏路径、PID 和启动时间。 |

## Q：安装或卸载报错怎么办？

A：脚本会输出 `Isaac LAN [错误类别]`、具体原因和 `Next step` 处理建议。按错误类别处理：

| 错误类别 | 处理方法 |
| --- | --- |
| `GAME_PATH` | Windows 下安装和卸载都选择 `isaac-ng.exe`。检测到 Steam 中的以撒后，脚本会打开对应目录并预填文件名。也可以手动浏览。若游戏程序已移走，卸载时可在原目录直接点「打开」。 |
| `PACKAGE_INVALID` | 将完整发布 ZIP 重新解压到一个新目录，不混用不同版本的文件。缺文件时检查安全软件的隔离记录。 |
| `GAME_INCOMPATIBLE` | 核对 Windows 游戏版本为忏悔 `1.7.9b.J835` 或忏悔＋ `1.9.7.22.J527`。必要时通过 Steam 验证游戏文件。Linux／Steam Deck 使用 Proton 版。 |
| `CHECKER_FAILED` | 游戏检查程序未正常运行。确认安装包已完整解压，检查安全软件的拦截记录；仍失败时保留完整报错。 |
| `GAME_RUNNING`、`FILE_IN_USE` | 退出游戏以及占用报错文件的程序，等待进程退出后重试。 |
| `FILE_EXISTS` | Windows 在替换被占用的文件时也可能返回「文件已存在」。先关闭占用程序后重试；仍失败时保留完整报错，不要手动删除目标文件来绕过检查。 |
| `PERMISSION_DENIED` | 先关闭占用报错文件的程序，再检查目录写入权限和安全软件拦截。Windows 仅在目录权限确有要求时以管理员身份重试；Linux 使用 Steam 游戏库所属账户。 |
| `DISK_FULL`、`IO_ERROR` | 检查报错路径、游戏所在磁盘的剩余空间及读写状态，再重试。 |
| `FILE_CONFLICT` | 检查报错路径。若另一扩展占用共享的 `winmm.dll`，先用该扩展自己的方式处理，再安装 Isaac LAN。 |
| `INSTALLATION_INVALID` | 检查报错路径是否为普通文件或目录。如果标记和记录都已损坏，从同一安装备份恢复其中一份有效记录后重试。 |
| `ROLLBACK_FAILED` | 暂勿启动游戏。保留报错指向的 `.isaac-lan-transaction-*` 恢复目录，按其中 `recovery.json` 的 `path` 与 `backup` 对照恢复旧文件；`backup` 为 `null` 表示操作前该文件不存在。不能确认时保留目录并提供完整报错。 |

重新运行安装可以认领与包内完全相同的手动安装、补回缺失的 DLL，也能用有效标记或记录修复另一项。已是当前版本可直接退出。有改动的 Isaac LAN 专用文件在修复前备份到输出所列的 `.isaac-lan-transaction-*` 目录。

卸载优先按游戏目录的安装记录清理。记录缺失时，用包内的 SHA-256 清单识别手动复制的 DLL。即使缺少安装包里的 DLL 和检查程序，或已从游戏目录移走 `isaac-ng.exe`，也能卸载。卸载会跳过已删除的文件，列出并保留无法确认归属的文件，保留会话数据和日志。重复运行可正常结束。安装或卸载写入失败时会逐个恢复旧文件，恢复失败时保留全部备份。

## ARM64 设备使用 Proton 时，装好 Mod 后启动黑屏怎么办？

在安卓 **DroidDeck** 上，如果游戏停在 Steam 标志或退回游戏库，打开 DroidDeck 中《以撒的结合》的启动设置，选择「组件 → FEX 预设 → 稳定性（Stability）」。使用「性能 + TSO」预设时，即使在 Steam 启动项中设置了 `STEAM_FEX_MULTIBLOCK=0`，多基本块翻译仍会开启。[DroidDeck 的 FEX 预设](https://github.com/Droid-Deck/DroidDeck/blob/ed763ecb9b1c3f1c7183acb1c6594eb1c429b84c/app/src/main/java/com/droiddeck/launcher/core/FexPreset.kt#L14-L18)

选好「稳定性」后，在 Steam 库中打开本游戏的「属性 → 通用 → 启动选项」，填入下面这行以加载 Isaac LAN。

```text
WINEDLLOVERRIDES="winmm=n,b" %command%
```

在其他使用 FEX 的 ARM64 Proton 环境中，用下面这行启动游戏，同时关闭多基本块翻译并加载 Isaac LAN。

```text
STEAM_FEX_MULTIBLOCK=0 WINEDLLOVERRIDES="winmm=n,b" %command%
```

## 如何邀请 Steam 好友，遇到问题怎么收集日志？

双方安装相同构建的 Isaac LAN 并从 Steam 启动游戏。房主选好存档，进入「联机模式 → Steam 联机 → 创建私人房间」，在大厅「Steam 房间 → 邀请 Steam 好友」选择好友。房主也可以在这里把可见性改为公开，让客机从「公开房间」加入。列表在人数右侧显示 Steam 对你到房主的估算延迟，按延迟从低到高排列。暂时没有估算的房间显示 `--ms`，排在最后。

能进入联机大厅时，可以在聊天中输入 `/feedback 问题描述`。如果进不了大厅，或需要比对双方的连接，房主和客机可分别双击解压目录里的 `Collect-Steam-Logs.cmd`，从各自的 Windows「下载」目录取出 `Isaac-LAN-Steam-Logs-*.zip`。把两份 ZIP 发给作者时，注明谁是房主、问题发生的大致时间和卡在哪一步。使用加速器时也注明哪一端开启了加速。

## Q：Windows 上装好了 Isaac LAN，游戏里却找不到局域网联机入口怎么办？

A：先让游戏停在缺少入口的菜单，双击解压目录里的 **`Diagnose-Startup.cmd`**。查看中文报告开头的「结果」和「处理」。这一步不会修改兼容性设置，也不需要录制。

**报告建议检查兼容性时**，注意看列出的程序路径。Steam 和游戏可以分别设置兼容性。

1. 退出游戏，在 Steam 左上角选择「Steam → 退出」，等客户端完全关闭。
2. 右键报告列出的 `steam.exe` 或 `isaac-ng.exe`，打开「属性 → 兼容性」。标为所有用户的选项在「更改所有用户的设置」里。
3. 按报告取消勾选「以兼容模式运行这个程序」（如 Windows 8）或「禁用全屏优化」，保存后重新打开 Steam。
4. 从 Steam 库启动游戏，选择存档后打开「联机模式（Online）→ 局域网联机」。忏悔在 Steam 联机不可用时会直接显示「创建房间」和「加入房间」。

**报告提示缺少安装文件时**，退出游戏，在 Steam 库中右键《以撒的结合》，选择「管理 → 浏览本地文件」。重新运行安装包里的 `Install.cmd`，选择该目录的 `isaac-ng.exe`。

**仍找不到入口时**，停在菜单再次运行诊断。正常加载时，报告会同时列出游戏目录和系统目录的 `winmm.dll`，以及联机主体 `isaac_lan_probe.dll`。需要反馈时可发送新的 `诊断报告.txt`。

如需录制启动过程，先退出游戏再双击 `Diagnose-Startup.cmd`，按窗口提示允许微软 Process Monitor 录制，然后从 Steam 启动游戏并停在缺少入口的菜单。首次录制需要联网下载微软工具，录制约 90 秒。双击 `Analyze-Startup-Trace.cmd` 可重读本机上次录制，也可把已有的 `startup.pml` 拖到这个入口上。重读时只使用录制时保存的兼容性信息。

## Q：切换忏悔和忏悔＋需要重装吗？

A：通用安装包一次装好两版。在 Steam 启用或禁用忏悔＋，等下载完成后重启游戏，加载器会根据当前游戏自动选择对应的联机扩展。

如果 Steam 更新游戏后启动时提示 `code 13`，请核对该游戏补丁是否已有联机适配。已通过完整安装包启用跨补丁更新的玩家，等待 Steam 下载本 Mod 的适配更新后重启游戏即可。使用旧加载器或通过安装包手动接收更新的玩家，可在关闭游戏后用对应的新版完整安装包覆盖安装。

## Q：主客机进度不一致，能一起玩吗？

A：可以。局内路线和道具解锁以房主为准，选角和挑战资格按各自存档判断。

## Q：联机能解锁成就吗？

A：能保留本局新增的游戏内解锁，房主开局前已有的不会补给客机。扩展不主动补发 Steam 成就。

## Q：会覆盖个人进度或单人存档吗？

A：原有解锁会保留，计数只合并本局变化。游戏主菜单的单人 Continue 与联机存档分开管理。

同一存档栏的联机对局共用一份当前进度。新开可保存的联机对局前，扩展会将上一份有效进度备份到游戏目录的 `isaac-lan/session-1.previous.bin`、`session-2.previous.bin` 或 `session-3.previous.bin`。大厅的「继续上次联机」只读取当前进度。

## Q：联机挑战会给原版挑战奖励吗？

A：不会。

## Q：能保存续玩吗？

A：可以。全员更新到同一版 Isaac LAN 后也能续玩。原房主使用原存档栏，全员用原来的联机方式回到大厅。准备后由房主选择「继续上次联机」，自动恢复存档中的同步模式、房间规则和 LANBot 队友。忏悔和忏悔＋的联机存档各自使用对应的游戏版本。有玩家身份记录的存档允许队友按任意顺序加入，各自取回原角色、道具和进度。Steam 使用原账号，局域网使用各端原来的 `isaac-lan/player-id.txt`。没有身份记录的旧存档仍需按原顺序加入。临时挑战不能续玩。

## Q：客机掉线能重连吗？

房主仍在原对局时，意外掉线的客机会自动尝试重连，成功后恢复原角色。普通对局中，房主可在「设置」中开启[断线托管](https://github.com/BMingSY/isaac-lan/blob/main/docs/lanbot.md#断线托管)，默认关闭。

- **Steam 联机**　掉线后会在最多 90 秒内重试连接原房主。从暂停菜单退出对局后，可以在「Steam 联机」页选「重连游戏」。如果已离开房间或关掉游戏，房主可以在原对局中按 `Shift+Tab` 打开 Steam 好友列表，找到这名队友并选择「邀请加入游戏」。队友用原 Steam 账号接受邀请即可重连。如果游戏因此启动，先选择存档栏。进行中的对局只接受原玩家。房主保存退出后，原队伍也可以重新建房并选择「继续上次联机」。
- **局域网联机**　使用状态同步时，如果在自动重连或加载过程中再次断网，客机会最多再试两次。手动重连时使用原房主的地址和端口，并保留原来的 `isaac-lan/player-id.txt`。

## Q：能中途加新人或更换房主吗？

A：暂不支持。

## Q：能分开探索吗？

A：可以同层分房探索，换层时全队一起走。

## Q：Mod 必须一样吗？

A：帧同步要求所有玩家启用相同的 Mod。状态同步时，内容 Mod 需各端一致，部分已适配的界面 Mod 可各自安装，见[兼容清单](https://github.com/BMingSY/isaac-lan/blob/main/docs/mod-compatibility.md)。

## Q：连不上怎么办？

A：全员确认游戏版本和 Isaac LAN 构建一致，更新后重启游戏。使用「Steam 联机」时，确认双方都已登录 Steam，再接受邀请或刷新公开房间列表。使用「局域网联机」时，核对房主地址、端口（默认 UDP 29506）和防火墙。通过公网 IPv4 直连时，如果房主在路由器后，还需检查该 UDP 端口的转发设置。
