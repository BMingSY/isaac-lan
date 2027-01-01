# 开发与测试

BUG 修复、需求新增和日常重构按影响范围执行离线回归与必要的局部实机验证。小版本发版只做基本验收与全路线验收，大版本额外覆盖全部原版 Boss，不重复开发专项。离线通过不代表实机通过；任务要求不启动游戏时，实机项记为未执行。协作约定见 [AGENTS.md](https://github.com/BMingSY/isaac-lan/blob/main/AGENTS.md)，完整发布流程见仓库 skill [isaac-lan-release](https://github.com/BMingSY/isaac-lan/blob/main/.agents/skills/isaac-lan-release/SKILL.md)。

## 构建与产物

构建命令见[项目 README](https://github.com/BMingSY/isaac-lan/blob/main/README.md#源码构建)：C++20、Windows x86 工具链，以及指定版本的 Dear ImGui／MinHook 源码。CMake 默认启用 `BUILD_TESTING`，只构建产物可设为 `OFF`。

原生后端在配置时通过 `-DISAAC_LAN_BACKEND=repentance_plus`（默认，忏悔＋）或 `-DISAAC_LAN_BACKEND=repentance`（忏悔）选择；未知标识和仅有元数据的未完成后端立即失败。两个版本使用独立构建目录，两端使用同一游戏版本和扩展构建，不能混联。原版的能力、资源与调用边界见 [忏悔参考](https://github.com/BMingSY/isaac-lan/blob/main/docs/native-backend-repentance.md)。

后端自己的 `sources.cmake` 登记版本适配，通用实现由 [common/sources.cmake](https://github.com/BMingSY/isaac-lan/blob/main/src/engine/versions/common/sources.cmake) 统一登记。可移植后端检查位于 [common/tests-portable.cmake](https://github.com/BMingSY/isaac-lan/blob/main/src/engine/versions/common/tests-portable.cmake)；Windows 同时构建 [忏悔＋专项夹具](https://github.com/BMingSY/isaac-lan/blob/main/src/engine/versions/repentance_plus/tests-native.cmake)和 [NativeBackendTests.cmake](https://github.com/BMingSY/isaac-lan/blob/main/cmake/NativeBackendTests.cmake) 中的双版本组件夹具。夹具使用私有映像，不加载游戏程序；组件可独立检查，不以生成完整 DLL 代替原生行为验收。`common` 不能作为游戏版本选择。

实机工具通过所选构建的 `game-profile.json` 核对资料目录、Lua 模块及存档格式。忏悔的原生存档有 638 个成就和 496 个计数器，忏悔＋有 642 个成就和 523 个计数器。路线夹具在隔离存档中写入各自的校验值，选择存档后再通过游戏内进度接口核对。无需预置解锁的场景可直接运行 [run_network_engine.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_network_engine.py)。

多人实机夹具在 `--host` 和 `--client` 之后为每个额外实例传一次 `--extra-client`，每端使用独立的隔离目录。`--native-record-view` 按启动顺序选择实例，房主编号为 0。前端夹具可用 `peerIndex` 标识进程，用会话的 `slot` 判断玩家归属。`--check-local-stats` 根据各端实际在线名单核对原生面板。

| 定向检查 | 离线范围 |
| --- | --- |
| `native.save-repentance_plus`／`native.save-repentance` | 调用约定、原始编码字节、重复解码、流失败、大小限制及文件名／流字段恢复 |
| `native.character-catalog`／`native.character-catalog-repentance` | 目录、解锁、里角色与 Mod 角色 |
| `native.progress-layouts` | 两版进度数组边界和网络字段补零 |
| `native.session-repentance_plus`／`native.session-repentance` | Hook 失败回滚、回调拦截、开局传值 ABI、继续／重开、进度持久化及控制台捕获清理 |
| `native.input-queries-repentance` | 查询参数、x87 模拟量返回、物理旁路、Hook 冲突后的清理与重试 |
| `native.input-devices-repentance_plus`／`native.input-devices-repentance` | 设备布局、重复分配／恢复、断开清理、安装失败，以及扫描、轮询和更新之间的互斥与重入 |
| `native.mouse-repentance` | 内联边界的寄存器／栈、SSE／x87 保持、物理旁路与嵌套、像素／世界坐标换算及安装回滚 |
| `native.pause-backend-repentance_plus`／`native.pause-backend-repentance` | 原生调用与选项保存顺序、版本选项编号、借用名单和无效条目边界 |
| `native.pause-menu` | 忏悔＋暂停菜单与输入路由的集成行为 |

配置阶段需要 Python 3.10+。[版本生成器](https://github.com/BMingSY/isaac-lan/blob/main/tools/generate_game_profile.py) 将后端的版本描述、入口和签名生成 C++ 描述符及构建目录内的 `game-profile.json`。打包使用构建快照。通用包要求两个后端的完整构建号和版本标记地址与共享加载器的 `loader-versions.json` 一致。安装包的游戏版本、后端标识、检查器和描述文件必须对应同一个构建。

| 产物 | 用途 |
| --- | --- |
| `winmm.dll` | 自动加载与系统导出转发 |
| `isaac_lan_probe.dll` | 原生后端、网络与嵌入 Lua |
| `isaac_lan_check.exe` | 安装时校验游戏 PE、版本及布局 |
| `isaac_lan_net_test.exe` | 无需游戏的真实 Winsock 测试 |
| `isaac_lan_lab.exe` | 隔离实例启动与验收 |

[`tools/build_package.py`](https://github.com/BMingSY/isaac-lan/blob/main/tools/build_package.py) 打包前三项、安装脚本、README、FAQ 和许可证；本地测试包保留原始二进制。[`tools/build_release.py`](https://github.com/BMingSY/isaac-lan/blob/main/tools/build_release.py) 通过两次 `--build` 接收忏悔和忏悔＋的构建目录，将共享加载器放在 ZIP 根目录，并将各自的主体 DLL、检查器和游戏配置分别放入 `backends/repentance/` 和 `backends/repentance_plus/`。Windows 与 Proton 安装器都校验所选游戏程序并同时安装两套主体，启动时由共享加载器匹配游戏版本。打包时从各构建目录的 `CMakeCache.txt` 读取 `CMAKE_STRIP`，只剥离发布副本的调试信息和符号表，再生成文件哈希与 ZIP。运行代码、数据、导入／导出与重定位不裁剪；原始构建保留在构建目录，并由 CI 作为 `windows-x86-symbols` 附件保存 7 天供排障。CI 使用 `check_release.py --require-stripped` 检查发布包，工坊更新直接复用包中的主体 DLL。

游戏文件、存档、测试产物与构建目录不提交。加载器在扩展初始化后恢复游戏入口，游戏对象和 Lua 在主线程处理，网络收发由独立线程负责。原生改动须核对调用约定、布局、签名和所有权，见[分层约定](https://github.com/BMingSY/isaac-lan/blob/main/docs/layers-and-compatibility.md)。

### 发布包扫描与来源验证

[Build and release](https://github.com/BMingSY/isaac-lan/blob/main/.github/workflows/release.yml) 在 Windows 上按构建时校验过的 SHA-256 核对 ZIP，再由 [`scan_release.py`](https://github.com/BMingSY/isaac-lan/blob/main/tools/scan_release.py) 更新 Defender 安全智能，分别扫描 ZIP 和临时解压目录。自定义扫描忽略文件排除项，保留命令输出，不修改防护策略。检出威胁、更新或扫描失败、文件缺失或变化都会阻止发布。运行附件 `release-defender-<轮次>` 保留 30 天，包含扫描时的引擎和安全智能版本、哈希、各次扫描结果或失败原因。扫描结论仅适用于当时的文件和检测环境。

修改发布工作流、Windows 构建工作流或扫描工具的 PR，以及手动选择分支运行该工作流时，只构建、测试和扫描。只有版本标签通过扫描后才生成 ZIP 的 GitHub 构建来源证明，发布前再次比对 ZIP 与 `.sha256` 附件。来源证明用于核验仓库、工作流和标签，不提供 Windows 发布者签名。

下载正式 ZIP 后，在下载目录中用 [GitHub CLI](https://cli.github.com/manual/gh_attestation_verify) 核对目标标签，将 `vX.Y.Z` 换成实际版本。

```sh
tag=vX.Y.Z
gh attestation verify "Isaac-LAN-$tag-windows-x86.zip" --repo BMingSY/isaac-lan \
    --signer-workflow BMingSY/isaac-lan/.github/workflows/release.yml --source-ref "refs/tags/$tag"
```

### 帧同步

两个游戏后端的常规构建都支持状态同步和[帧同步](https://github.com/BMingSY/isaac-lan/blob/main/docs/lockstep.md)。标准安装包同时包含两种模式。自动化场景由房主通过 `--lockstep` 选择帧同步，客机保留默认配置。

离线用例 `net.lockstep` 检查模式协商、输入顺序、不同往返延迟下的队列上限和单端分歧隔离，`net.lockstep-recovery` 检查缺帧处理、三人局持续推进、身份和 Mod 校验、原席追帧及共同读档，`bridge.lockstep-digest` 检查摘要字段、实体顺序和弹幕随机序列隔离。双端定向检查使用 [run_lockstep.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_lockstep.py)，指定 `--build`、两个隔离目录 `--host` 与 `--client`、独立的 `--port` 和新建的 `--output`。`--latency-ms` 可为中继的每个方向添加指定毫秒数的延迟。仅房主配置帧同步，客机使用默认配置。默认夹具选择全部自动传送房型，验证输入驱动的移动和射击、两个座位分别发起全队换房、跨层推进及世界状态回调隔离，并在换层后先保留客机模拟重连，再让客机回到菜单重新加入。核对两端帧摘要、重新接管时间、席位、楼层、金币、钥匙和恢复后的输入。`--drop-link` 让中继在首次重连前丢弃双向流量，客机检测到断线后恢复网络，验证自动重连。`--stall-link` 则只中断 1.5 秒，验证连接仍在时自动追帧。使用 `--replay-mismatch` 在重新加入后的第 30 帧改动客机金币，检查房主清房后共同读档，恢复后核对两端的资源和摘要。

使用 `--takeover` 检查普通局从设置启用断线托管、两次重连和临时托管席的双向队友爆炸保护。伤害检查通过原生炸弹来源触发伤害回调。

使用 `--challenges` 在同一对隔离实例中运行[内置挑战场景](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_lockstep_challenges.lua)。《忏悔》覆盖七项，《忏悔＋》还覆盖「幺幺幺九」和「圣诞快乐」。检查开局规则、「运气游戏」的拾取与换层转移、「吃鸡」的两轮结算、「你的准星」的客机重连、「挑战45」的错误道具拾取、「幺幺幺九」的客机拾枪射击，以及「圣诞快乐」的雪球、客机抱礼物换房、送回圣诞树与大教堂送礼。夹具跳至目标楼层并加速击杀，核对两端的帧摘要、目标达成、结束事件及返回大厅。该检查不覆盖逐层通关。

用 [run_network_engine.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_network_engine.py) 运行[第三方挑战场景](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_challenge_modes.lua)，指定 `--frontend --menu-start --automatic --heap-check` 和 `--completion "LAN_NETWORK PASS challenge sync modes"`。默认检查状态同步，房主加 `--lockstep` 检查帧同步。两端用不同顺序注册挑战，核对大厅筛选、房间准入、玩法回调、结算与清理，帧同步还检查原席追帧。

使用 `--explore` 运行[分房场景](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_lockstep_rooms.lua)，核对同房队友伤害、走门、分房射击、同时换房、清房充能、汇合、换层、分房重连、道具掷骰、指定房型集合、个人回退点与单人 Boss 演出。

使用 `--goodtrip <原版 GoodTrip 目录>` 在两个隔离副本启用该 Mod。附加 `--goodtrip-bot` 可让第三席由大厅机器人控制，验证动作协商。第二次重连后进入[同帧动作检查](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_lockstep_actions.lua)，分别由主客机发送请求，核对道具归属、移除、实体生成、同房与跨房传送、GoodTrip 双向传送、发起者回退、换层及过期命令取消。夹具清除目标房间的敌人，以满足 GoodTrip 的清房条件。

长局检查可追加 `--soak-frames 36000 --latency-ms 75 --drop-link --heap-check --record`。第二次重连后，两端持续移动和射击，每 450 帧轮换发起换房并检查到达位置。`LOCKSTEP_INPUT` 记录转向输入从本地采样到同编号逻辑帧开始执行的等待时间，不含屏幕显示延迟。用多个 `--mod` 指定两端共用的 Mod 目录。另加 `--check-common-mods` 时，需要同时提供 EID、Mod Config Menu 和 Planetarium Chance，检查每次开局和读档后的本地玩家视角与 Mod 初始化。

[六结局](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_endings.py)、[专项路线](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py)及 [Boss 分组](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_bosses.py)可加 `--lockstep`。六结局使用 `--first-floor`，专项选择 `greed`、`greedier`、`knife` 和 `hornfel`。两端分别检查原生玩法。每次开局或重连都核对同步模式、逻辑帧号和摘要。用 [check_boss_coverage.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/check_boss_coverage.py) 分游戏版本汇总同一同步模式的报告。

## 离线测试

需要 Python 3.10+、CMake、C++ 编译器和 **Lua 5.3**；Lua 版本不符时检查失败。Linux 原生编解码对照另需 Lua 5.3 开发库（Ubuntu 的 `liblua5.3-dev`；非标准安装可设置 CMake 的 `LUA_INCLUDE_DIR`／`LUA_LIBRARY`）。安装 Python 依赖，并将 [StyLua 2.0.2](https://github.com/JohnnyMorganz/StyLua/releases/tag/v2.0.2) 放入 `PATH`：

```sh
python3 -m venv .deps/checks
.deps/checks/bin/pip install -r tools/requirements-ci.txt
.deps/checks/bin/python tools/test.py
```

统一入口执行格式、语法、`offline` 标签的 CTest 和 pytest，复用 `build-offline`，不会导入游戏启动器或读取游戏存档。

| 选项 | 用途 |
| --- | --- |
| 默认 `--profile fast` | 日常和 PR；属性测试生成预算 25 例、状态机最多 20 步 |
| `--profile full` | 扩展检查；预算 200 例、状态机最多 60 步 |
| `--list` | 只列 Python 用例 |
| `--list-engine` | 按文件名发现实机入口和 Lua 场景；不执行场景 |
| `--sanitizers` | 为可移植 C／C++ 构建启用 ASan／LSan／UBSan；CI 使用此选项 |
| `--jobs N` | 构建、CTest 和 pytest 的并行数；默认最多 4，`--jobs 1` 顺序执行 |

CI 的 Linux 离线检查与 Windows 交叉编译同时运行；Windows 测试依赖编译产物。构建使用 ccache，缓存按工具链和构建配置隔离；工具依赖按固定版本缓存。pytest 使用独立进程调度用例，失败回放按 worker 分目录保存。

Windows 测试清单以 CMake 的 `add_test` 注册为唯一来源。[bundle_ctest.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/bundle_ctest.py) 打包原生可执行文件、参数、标签、超时和调度属性，生成可搬移的 CTest 目录；Lua 用例由 Linux 检查运行。Windows runner 用 CTest 并行执行该清单，各用例使用独立工作目录，保留 JUnit 和失败日志。网络加载超时、结局与过场保活仍检查真实时间，独立用例的等待可重叠；UDP 丢包和大包恢复同样包含在注册清单中。

Hypothesis 还会运行缓存失败样例和缩减步骤，上述预算不是精确执行次数。按改动选择局部检查：

```sh
.deps/checks/bin/python -m pytest -m state -q
.deps/checks/bin/python -m pytest -m behavior -q
.deps/checks/bin/python -m pytest tests/offline/test_behavior.py -k saved_stall -q
.deps/checks/bin/python tools/check_scripts.py
```

[LANBot 战斗基准](https://github.com/BMingSY/isaac-lan/blob/main/tools/benchmark_lanbot.py) 默认使用普通泪弹对付横向移动靶（`strafe`）、冲刺敌人（`dash`）和三向弹幕（`barrage`）。组合种子 1、7、19 与单向延迟 0、75 ms，共 18 局。可另选两种合成 Boss 战。`boss-charge` 模拟大体型敌人反复瞄准冲锋，撞墙停下。`boss-slam` 模拟起跳无敌、锁定落点、落地恢复碰撞并发射环形弹幕。两者仅用于比较决策，未覆盖原生 Boss 行为和武器特效。

用相同夹具和参数对照两版输出。离线房间按 60 Hz 移动、30 Hz 观测，观测与输入的延迟分别向上取整到移动帧。每局最多 12 秒，只有泪弹实际击中可受伤的目标才计入命中，存活并击败目标才算清房。

```sh
python3 tools/benchmark_lanbot.py
python3 tools/benchmark_lanbot.py --scenario boss-charge --scenario boss-slam
python3 tools/benchmark_lanbot.py --scenario strafe --latency-ms 75 --seed 1 --seed 7 --timing
```

JSON 按场景和延迟分组。先比较清房数、死亡数和受伤量，再比较命中率及成功清房的平均帧数。逐局记录首次命中帧、移动受阻帧和方向切换次数。Boss 战另记冲锋或落地次数（`boss_attacks`）及本体碰撞伤害（`contact_damage`），弹幕与本体同时命中只计一次本体伤害。可选的 `--timing` 统计 Lua 决策与夹具观测的 CPU 时间，逐局为总微秒数，分组为每次决策的平均微秒数。此数值受机器和运行环境影响。

安装器的定向回归为 `tests/test_linux_installer.py`、`tests/test_windows_installer.py` 和 `tests/test_tools.py`。Windows 脚本测试使用 Windows 临时目录、检查器替身与真实 Windows PowerShell，覆盖安装／补回缺失 DLL／卸载、文件占用、损坏清单和失败恢复，不启动游戏；它在 Windows CI 中运行，在有 `powershell.exe` 的 WSL 中也可随 pytest 执行，其他 Linux 环境跳过。WSL 同样将占用／替换用例放在 Windows 文件系统上，另以 Linux 临时目录覆盖 UNC 路径。仅需 Python 标准库的 Windows 入口为 `python tests/test_windows_installer.py`。原生游戏版本校验仍由原生测试和 [check_installer.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/check_installer.py) 覆盖。

自动更新的直接回归为可移植的 `runtime.extension-update-*`、Windows 的 `app.extension-loader`，以及 `tests/test_workshop_release.py`、`tests/test_extension_package.py` 和 `tests/test_ctest_bundle.py`。覆盖数字版本排序、完整复制、重复启动、离线缓存、损坏与不兼容载荷回退、手动安装基线、归属与隔离边界、真实 SHA-256、版本目录动态加载和实际模块路径；Windows 用例只加载合成 DLL，不启动游戏。启动集成的实机检查需在隔离安装中核对首次迁移、工坊源新版而 `mods` 副本旧版时采用更新、下次启动和缓存启动，确认 `startup_extension` 与双方构建指纹；该检查不替代基础联机验收。更新来源及失败契约见[原生扩展更新](https://github.com/BMingSY/isaac-lan/blob/main/docs/extension-updates.md)。

启动更新提示的定向检查为 `runtime.extension-update-pending`、`runtime.update-notice`、`presentation.update-notice` 和 `bridge.challenge_menu`，覆盖实际运行版本比较、未完成／不兼容载荷、后台检查与重试、选择“继续”后的进程级抑制、过期结果、默认退出、按键释放和鼠标操作。实机使用有归属标记的隔离实例，将 [state_update_notice.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_update_notice.lua) 作为 `frontend-scenario.lua`：选完存档后检查原版风格弹窗、键盘／手柄／鼠标选择与底层菜单不穿透，选择“继续”后等待 `LAN_UPDATE_NOTICE CONTINUE_PASS`；另一次必要启动检查“退出游戏”正常关闭。夹具只向同一运行组件提供待更新版本，不代表实际工坊下载或 Steam Deck／Proton 已验收。

只运行可移植 C++／Lua 检查，无需 Windows 工具链或游戏依赖：

```sh
cmake -S . -B build-core -G Ninja \
  -DISAAC_LAN_BUILD_ENGINE=OFF -DCMAKE_BUILD_TYPE=Debug
cmake --build build-core
ctest --test-dir build-core --output-on-failure
```

| 层次 | 覆盖 | 边界 |
| --- | --- | --- |
| C++／Lua 组件 | 编码、协议、存档、作用域、生命周期、库存、实体与 API | 不验证原生 ABI、物理和画面 |
| pytest／Hypothesis | 工具、生成动作序列、持续移动与固定失败回放 | 模型给出独立预期；不等同游戏引擎 |
| Windows 传输 | IPv4／IPv6 UDP、双栈域名与回退、输入事件、积压、重连、事务顺序及 UDP 丢包／乱序 | 不启动游戏 |
| 隔离实机／正常操作 | 原生机制、入口与连续画面 | 结果限定于所用版本、夹具和采样范围 |

版本资源的离线检查为 `presentation.fonts`、`presentation.chat-render`、`presentation.chat-repentance`、`bridge.challenge_menu` 和 `bridge.menu-repentance`，覆盖字体选择和宽度、菜单操作和各版本的入口与返回路径。`native.frontend-menu-repentance` 检查原生确认分派、循环边界、转场坐标、鼠标命中和绘制后图层复原。实机核对中英文主菜单、切页期间文字与纸张的相对位置，以及键盘、鼠标进入与返回局域网的操作。

沙漏原生适配的离线检查为 `native.rewind-home-repentance_plus`、`native.rewind-home-repentance`，由[同一夹具](https://github.com/BMingSY/isaac-lan/blob/main/tests/rewind_home_test.cpp) 分别链接两版绑定，覆盖检查点字节、原生计数边界、Home／普通转场、各版贪婪选择、客机结果回放、跨房来源、重复请求、清理与 Hook 冲突。两版的 `native.rooms-bindings` [夹具](https://github.com/BMingSY/isaac-lan/blob/main/tests/rooms_bindings_test.cpp)还检查跟班归属过滤、去重和借用结束时的清理。夹具只执行扩展和合成原生入口；真实 GameState 副作用、完整房间恢复及画面仍属于实机范围。[沙漏实机用例](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_hourglass.lua)在两人分房时分别用无底坑吸收不同道具，核对主客机回退及跨层回退前后的蝗虫数量、子类型与归属。

NPC 命中适配使用 `native.combat-feedback-repentance_plus`、`native.combat-feedback-repentance` 和 `presentation.hit-events`：原生夹具覆盖 Hook 调用栈、颜色来源、队列结算、嵌套命中、来源移除、身份替换、房间观看者、固定编码与临时颜色恢复，Lua 检查消费和本机演出顺序。原生夹具不运行游戏伤害逻辑或绘制资源，实机画面与真实回调另行验证。

挑战目标 HUD 的离线检查为 `native.challenge-hud-repentance_plus`、`native.challenge-hud-repentance`，配合 `core.challenge-rules`、`bridge.challenges` 和 `bridge.challenge_menu`。原生夹具执行实际边界 thunk 和 MinHook 跳板，检查各版字段、普通／联机目标切换、原生对象不变、短分支搬移、寄存器与浮点状态，以及冲突清理和重试；游戏资源和实际绘制画面仍需实机验证。

百宝袋 HUD 使用 `native.crafting-hud-repentance_plus`、`native.crafting-hud-repentance`，同一夹具分别链接两版后端和共享绘制组件。检查真实 Hook 跳板、2–4 人栏位顺序、各主动槽、幽灵及目标缺失、普通会话、分辨率／HUD 偏移、忏悔镜像与伴生身体对齐、透明度、所有 SSE 寄存器、栈参数和对象不变性，以及安装冲突清理。材料纹理、配方预览和实际屏幕位置仍属于实机画面验收。

`presentation.player-hud` 可在 Linux 和 Windows 离线运行，覆盖两版的 HUD 可见性、身份、边界及无效视口；忏悔＋使用模拟原生布局／位置调用，忏悔使用原版心形坐标的固定预期。`bridge.ping_hud`、`bridge.battle-royale-hud` 检查坐标消费者。测试不验证真实 HUD 绘制和字体位置。

胜利圈提示使用 `native.victory-prompt-repentance_plus`、`native.victory-prompt-repentance`，配合 `bridge.special-menu`、`bridge.challenges`。原生夹具执行实际 Hook，检查主客机权限、普通提示透传、已消费输入、Idle／隐藏阶段、挑战拒绝、两版字段与相邻对象不变、Game 替换、thiscall 栈及寄存器，以及安装冲突清理。实际动画和胜利圈换层需要另行实机验证。

入场与视图适配使用 `native.presentation-repentance_plus`、`native.presentation-repentance`、`core.intro-barrier` 和 `bridge.presentation`。原生夹具检查 Hook 冲突、普通／主客机入口、后台房间、终局集合、控制恢复的房间与结束边界、嵌套推进／暂停／异常清理、固定事件字节与去重、过期和断线、实体引用登记、HUD 桥接及小夜灯调用者隔离。夹具模拟原生方法，不验证实际 versus 美术、角色移除过程或房间调度；这些随受影响实机场景集中检查。

Home 原生更新门控使用 `native.scene-update-repentance_plus`、`native.scene-update-repentance`。夹具执行实际 Hook，检查普通／客机／结束状态的重复切换、thiscall receiver、内联块继续位置、原生对象不变、栈平衡、GPR／标志／SSE／x87／控制字及 Hook 冲突清理；忏悔夹具包含真实边界的字段读取指令。实际路线标记与 Home 结局仍属于实机范围。

道具演出使用 `native.item-presentation-repentance_plus`、`native.item-presentation-repentance`，配合 `core.compatibility-targets`、`core.localized-text` 和 `bridge.presentation`。同一夹具检查实际 Hook 的调用栈和寄存器、原生构造／析构顺序、配置失败、Mega Mush 动画所有权、文字显示标志与本地化、忏悔规则提示索引边界、整批事件校验、固定编码与去重、屏幕嵌套／异常／重置、Game 失效、Home 集合与借用 Sprite。夹具不加载游戏美术，不执行真实治疗、路线推进或实体引用释放；这些仍属于对应实机场景。

精灵状态使用 `native.sprite-state-repentance_plus`、`native.sprite-state-repentance`，配合 `core.animation-pose`、`bridge.entity-codec`、`presentation.attachments`、`presentation.actor-walking` 和 `bridge.presentation`。两版夹具检查固定编码、借用／自有包装、图层步长与资源边界、重复姿态、逐字节截断和非法值的写入前拒绝、图层／挂点重排、缺失游标、贴图请求及原生 Reset 的 ABI 和数组释放边界。夹具不执行真实纹理加载、动画资源析构或画面绘制。

角色姿态与阴影使用 `native.entity-pose-repentance_plus`、`native.entity-pose-repentance`，配合 `core.occurrence-mapping`、`bridge.actor-costumes`、`bridge.actor-forms`、`presentation.actor-walking`、`presentation.attacks` 和 `bridge.entity-codec`。夹具检查两版固定编码、五槽武器与 x87 返回、缺失／类型不符槽、重复服装与基础层回退、逐字节截断和非法值的写入前拒绝、玩家替换及资源相邻字段；不执行原生武器 AI、服装加载或实际阴影绘制。

网格与轨道使用 `native.grid-state-repentance_plus`、`native.grid-state-repentance`、`native.rails-repentance_plus`、`native.rails-repentance`，配合 `bridge.grids`、`bridge.room-capture` 和 `presentation.doors`。夹具检查 448 字节轨道、值域与所属房间、跨房／空状态、附加 Sprite 借用包装、门槽登记与重复恢复、立即删除后替换、失败目标回滚、版本字段和 thiscall 栈／寄存器。夹具不验证真实网格构造／析构、特殊门玩法或轨道美术。

实体引用使用两版 `native.references-*`、`native.entity-links-*` 与 `native.held-bombs-*`，配合 `bridge.hornfel` 和 `bridge.entity_links`。Lua 入口夹具和容器夹具检查权限、包装大小、原生 fastcall 赋值、thiscall resize、重复／替换／清空、目标移除通知、环绕块索引、空快照初始化及非法末项的写入前拒绝。实际矿车玩法、原生实体析构和 Boss 动作仍需实机检查。

跟班视图使用 `native.entity-visuals-repentance_plus`、`native.entity-visuals-repentance`，配合 `bridge.special-visuals`、`presentation.tethers` 和 `bridge.entity-codec`。检查身体图层固定字节、五个借用 Sprite、非法末项的写入前拒绝、绳索 deque 环绕与空状态、坐标有限性、重复绘制、组件替换／移除、原生调用 ABI、异常指针恢复及 Needle 权限。夹具不加载纹理、不执行真实原生渲染或 NPC AI；游戏画面仍需另行验收。

原生入口的只读检查使用 [inspect_engine.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/inspect_engine.py)，传入游戏程序、明确选择的参考源码和新报告路径：

```sh
python tools/inspect_engine.py "$ISAAC_GAME_EXE" \
  --reference "$ISAAC_NATIVE_REFERENCE" --output "$ISAAC_AUDIT_REPORT"
```

工具仅读取文件，报告 PE 布局、版本标记、导入和特征码候选，不启动游戏、安装 Hook 或生成可用后端。所有重叠匹配、重载及全局引用目标均保留；同名函数或唯一匹配不等于调用约定、布局和所有权已核验。报告路径必须不存在，避免覆盖旧证据。[native_image.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/native_image.py) 提供 RVA／文件偏移转换与按 PE 重定位屏蔽的 16 字节签名采样，结果仍需人工审核。

菜单选角的定向检查为 `presentation.menu-characters`、`bridge.challenge_menu`、`native.character-catalog`、`native.frontend-menu` 和 `net.deferred-choice`，覆盖表／里分组、原版与 Mod 配对、个人可选范围、准备后仍未知的随机选择、延迟确认、候选集合编解码和边界校验、挑战锁定和返回大厅。实机夹具 [state_character_menu.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_character_menu.lua) 在同一对隔离进程内操作两组随机项并开局，核对双端准备后仍显示问号、开局角色分别落在已选表／里范围、双端名单与原生角色一致；需要至少一对已解锁角色，可加载 [registered_characters](https://github.com/BMingSY/isaac-lan/tree/main/tests/fixtures/registered_characters)。通过 `run_network_engine.py` 的 `--frontend --menu-start` 执行，使用受保护的隔离资料、独立端口及 `--heap-check --native-record-both`。该夹具注入菜单按键事件，物理键盘与手柄仍需单独核对。

离线场景通过 [`tests/offline/lua_worker.lua`](https://github.com/BMingSY/isaac-lan/blob/main/tests/offline/lua_worker.lua) 执行生产 Lua，[离线夹具](https://github.com/BMingSY/isaac-lan/tree/main/tests/fixtures) 提供有限接口和虚拟时间。新问题优先补能复现它的离线用例，再决定原生验收范围。

两版均可组合运行 `--case boss-reward-pickup --case void-boss-reward --case abyss-boss-reward --case dismantle-boss-reward --case deal-boss-reward`，分别检查普通拾取、虚空吸收、无底坑吸收、里该隐分解和撒但圣经交易。交易场景检查虚空不能吸收未购买的第一件，买家付心后第二件免费，客机看到的价格和实际扣费一致。确认第二件 Boss 奖励稳定保留后，夹具将其固定为弹簧锁钥匙，核对客机拾取、幸运与魂心、两把钥匙、暂停及跨房保留效果，并检查没有多发奖励。

两版的 `--case revive-command` 检查合作幽灵在同房与分房时通过 `/rebirth` 重生。两版的 `--case devil-combat` 在已打开的恶魔房出口旁触发战斗，由客机实际尝试出门，并在清房后沿原路离开。

实体尺寸恢复的定向检查为 `bridge.entity-codec` 和 Windows `native.entity-size`，覆盖无 XML 配置的实体、重复尺寸、实际尺寸变化、原有碰撞形状与非法输入拒绝。实机使用 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `--case entity-size --case entity-fields --mod <Mod目录> --heap-check --record`，在同一对进程验证换层后的复活机、分房重聚、检查点重连及常规字段读写对照；用 Allstars 的旧实体表可覆盖配置缺失路径。Mod 文件只复制到隔离目录，不修改原安装；未订阅的创意工坊副本应准备为无 Workshop ID 的本地测试元数据，避免游戏自动移除它，保留 Lua 和资源文件原样。

NPC 类型识别的定向检查为 Windows `native.entity-classification`、`native.combat-feedback` 和 Lua `bridge.entity-codec`，覆盖自定义类型编号、真实 MSVC RTTI 转换、重复分类恢复、命中反馈、非 NPC 与失效对象拒绝。实机使用 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `--case mod-npcs --case mod-npcs-tainted --mod <Samael目录> --heap-check --record`，在同一对进程验证表／里角色、NPC scratch 与 Boss 分类、分房重聚、换层及检查点重连；表角色用例先在隔离副本中调用 Mod 自带的里角色解锁接口，随后运行里角色用例。Mod 只复制到隔离目录，Lua 和资源文件保持原样。

视图采集与演出缓存的离线检查为 `native.room-metadata`、`presentation.hit-candidates`、`presentation.hit-events`、`presentation.tethers`、`bridge.actor-costumes` 和 `bridge.inventory-catalog`，覆盖相同字节复用、同长度内容变化、非法数据拒绝、扫掠接触对照、绳索退场、装扮替换和实时库存读取。实机通过 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 组合 `--case view-costs --case hit-prediction --case guest-visuals --case dice-floor --case rewind`，使用独立端口和 `--latency-ms 40 --heap-check --performance --record`，在同一对隔离进程验证反复应用、跟班增删、命中预测、外观、地图和换层回退。这里的诊断计数用于行为断言；开启录像的运行不用于帧耗时对比。

Lua 夹具的输入编解码统一使用 [`tests/support/input.lua`](https://github.com/BMingSY/isaac-lan/blob/main/tests/support/input.lua)：`neutral` 提供空输入，`buttons` 构造按键掩码，`encode`／`decode` 读写 `values`、`triggered` 和 `pointer`。动作索引与 `ButtonAction` 一致，玩家槽位从 0 开始；场景不自行拼接字段或计算字节偏移。实机启动器将该模块注入为 `_IsaacLanTestInput`，与场景一起冻结到测试脚本；离线测试通过同一模块注入依赖。`bridge.input-wire` 对照生产 C++ 编码，检查字段、默认值和多玩家布局，协议调整集中修改该模块并通过契约校验。

Linux 的 `bridge.native-codec` 在真实 Lua 5.3 中加载生产 C++ 绑定，执行原生与 Lua 参考编码的逐字节对照、共享片段、边界／非法输入、分配失败及恢复检查；它通过统一离线入口运行，sanitizer 同时检查绑定和缓冲区的释放。性能比较使用 Release 构建，方法见[诊断参考](https://github.com/BMingSY/isaac-lan/blob/main/docs/diagnostics-and-resource-testing.md#编解码基准)。

聊天改动的直接回归为 CTest `presentation.chat-input`、`presentation.chat-render`、`bridge.chat`、`bridge.chat-dice`、`diagnostics.*`、`bridge.resume`，以及 Windows `presentation.chat-native-input`（输入法组合状态下开关、按键重复与焦点释放）、`presentation.chat-background`、`net.communication`／`net.integrations`：覆盖 UTF-8 编辑、输入释放、背景配置与 PNG 加载／回退、HUD 避让、拖动与尺寸变化、输出可见性、混合骰与奖惩骰、掷骰去重、同房／同维度筛选、原版命令分发和过期上下文。掷骰与房间共享使用 [state_chat_dice.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_chat_dice.lua)，在同一连接中核对普通／混合／奖惩骰、同房接收、分房隔离和汇合后的接收；保留两端画面并对照完整结果。原生执行与画面使用 [state_chat.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_chat.lua)，由隔离双端 runner 加载并保留双端画面；夹具开启属性栏、物品栏和最大 HUD 偏移，并通过原版轮盘选择 D6。输出 `CHAT KEYBOARD_READY` 后，对各自所属窗口依次输入 `~`、A、Enter、`~`；随后聚焦主机，打开输入并将记录区域向右上拖动，再关闭输入。960×540 客户区可使用 [lab_window.ps1](https://github.com/BMingSY/isaac-lan/blob/main/tools/lab_window.ps1) 的 `-Action Drag -Value '220,350:300,320'`，其他尺寸按客户区像素换算。完成键盘与拖动操作后，在两端隔离游戏目录的 `isaac-lan/chat-interaction.done` 写入完成标记；夹具等待该标记后检查结果，避免窗口操作耗时造成提前断言。完成标记为 `LAN_NETWORK PASS chat console`。背景检查可在一端配置自定义 PNG、另一端保留默认值，对照默认纯色、自定义图片和透明度。实机需核对遮挡、光标、D6 滚动与结果画面及双端相同结果；系统输入法候选仍需单独核对，脚本通过不能代表 IME 或画面通过。

个人通关进度的离线检查使用 `core.progression`、`core.room-options-marks`、`core.archive-*`、`net.ending-events` 和两个版本的 `native.session-*`。实机在隔离存档中预置房主已有羔羊困难标、对应解锁和对照成就 640，客机从普通未完成开始。默认双方使用以撒，客机正常通关应获得普通标和成就 149。配置 `difficulty=1`、`guestMark=1` 可检查从普通升为困难。配置 `mixedParty=true` 使用房主阿撒泻勒和客机里游魂，预置房主的计数 104 和成就 47，分别检查两端只保留或获得本人角色的标，里游魂的羔羊标为计数 321。两种配置均应核对双端原生胜利、返回大厅、个人落盘数值和原隔离资料恢复。困难标在忏悔存档中为 2，在忏悔＋中为 3。[双端羔羊夹具](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_guest_progress.lua)

[state_guest_console.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_guest_console.lua) 通过实际聊天请求检查客机移除被动道具、主动道具和饰品，以及分房后的移除；使用主机同 ID 道具作为归属对照。这两个夹具提供统一场景契约，可通过 [testing/lua.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/testing/lua.py) 组合在同一对进程中执行。进度夹具读取原生计数使用共享的 [support/progress.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/support/progress.lua)，不把进度载荷最后四字节当作原生计数。

`/tp` 的离线定向回归为 `bridge.teleport`、`bridge.chat`、`bridge.resume`、`bridge.party-startup` 与 `bridge.layers`；覆盖实际聊天请求链路、坐标方向、大房间与缺角、维度隔离、已生成特殊房间、重复请求、队友落点及跨层／退出清理。原生迁移与画面使用 [state_teleport.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_teleport.lua)，由 [run_teleport.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_teleport.py) 在一组受保护的主客机进程中验证，指定 `--host`、`--client`、`--build`、`--output`、独立 `--port`，使用 `--heap-check --record` 保留异常与画面证据。

[state_feedback_regressions.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_feedback_regressions.lua) 使用同一组进程检查地下室集合落点、原生梯子返回、再次传送进入、持有血田时分房／重聚及远端角色失去飞行的属性重算、生命逆转阴影恢复／翻转／清理和换层。运行 `run_teleport.py --feedback-regressions`，隔离目录、构建、端口和证据参数与上述入口相同；分别检查双端断言和阴影画面。

玩家轮廓的 Windows 离线检查为 `native.player-outlines`（忏悔＋）和 `native.player-outlines-repentance`，覆盖三条原生分支的寄存器／栈保护、四槽位配色、名单重排、全息分身／非主绘制限制、断开与嵌套／异常清理。忏悔另查颜色栈临时值边界、幽灵四方向绘制、已有颜色及原生扩容保留、屏幕坐标恢复、x87／MXCSR／SSE 保存及逐 Hook 冲突回滚。实机使用 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `--case player-outlines --case guest-visuals`，在同一组受保护主客机进程中检查装扮／缩放、重叠、染色、受击闪烁、双角色、幽灵、分房与换层；使用独立端口以及 `--heap-check --record`，对照双端画面。夹具断言与画面审阅分别记录，不能仅凭脚本完成判定描边可见。

Boss 出场共享的定向检查为 `core.intro-barrier`、`native.intro-completion` 与 `run_special_routes.py --case shared-intro`；实机在同一连接中交换先进入 Boss 房间的玩家，错开 40 tick 入场，检查后来进入者的画面、首位观看者结束后截断剩余动画、画面期间的 Boss 位置与攻击、战斗恢复及异房隔离。可与 `--case input-response` 合并，配合 `--latency-ms 40 --heap-check --record` 核对副机纠偏速度和输入响应；移动离线检查为 `bridge.prediction`，覆盖不同绘制频率、重复确认、碰撞和传送。

后悔药分岔选路的离线检查为 `native.rewind-home` 的 `route-checkpoint`，覆盖检查点路线位、实时换层标记、重复采集及失败清理。实机使用 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `--case hourglass-routes --case rewind --case floor-sources`，指定隔离双端、独立端口及 `--heap-check --record`，复用进程验证主客机触发原生光柱／地洞、跨层回退后改选路线、重复回退与普通房间回退。

命令补全的定向回归为 `presentation.chat-completion`、`presentation.chat-render`、`presentation.chat-native-input` 和 `bridge.chat`，覆盖前缀／别名、参数用法、Tab 轮换、点击、输入历史、输入法组词、选区及字节上限。实机夹具 [state_chat_completion.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_chat_completion.lua) 通过隔离启动器注入的 `_IsaacLanTest` 获取主客机身份，在普通 Lua 沙箱中运行；复用一对进程检查草稿变化与未提交状态，并录制候选、用法、输入法及选区画面。夹具注入补全／编辑状态，真实 Windows 按键边界由原生输入回归覆盖。

## 失败记录与回放

启动错误的定向离线检查为 `core.startup-error-contract`、`core.startup-error-messages`、Windows 的 `log.path-and-records` 和 `app.extension-loader`。覆盖稳定编号、未知编号、中文长路径、日志目录失败与文件占用、失败后的原日志保留、DLL 缺失／导出缺失，以及新旧主体的诊断回退。加载器用合成镜像和 DLL 验证普通启动遇到未知或歧义构建时跳过扩展、主体兼容性校验失败后卸载，以及隔离实例和其他启动错误仍中止。这些检查无需启动游戏。

统一运行按当轮归档保存阶段日志、耗时、`summary.json`、`ctest.xml`、`pytest.xml` 和失败请求。回放命令：

```sh
.deps/checks/bin/python tools/replay_offline.py "$ISAAC_FAILURE_RECORD"
```

旧输出只作诊断。确认失败条件后，将请求加入 [`tests/offline/replays/`](https://github.com/BMingSY/isaac-lan/tree/main/tests/offline/replays) 并写明确预期，不能把已知错误固化为正确答案。

## 格式与 CI

代码采用四空格缩进，Actions YAML 为两空格；规则见 `.editorconfig` 和各格式配置。

```sh
PATH="$PWD/.deps/checks/bin:$PATH" python tools/format.py
PATH="$PWD/.deps/checks/bin:$PATH" python tools/format.py --check
```

Windows PowerShell 检查使用 PSScriptAnalyzer 1.24.0：

```powershell
Install-Module PSScriptAnalyzer -RequiredVersion 1.24.0 -Scope CurrentUser -Force
./tools/format_powershell.ps1 -Check
```

[`ci.yml`](https://github.com/BMingSY/isaac-lan/blob/main/.github/workflows/ci.yml) 在 Linux 检查格式、语法、离线场景和 ASan／LSan／UBSan，在 Windows 构建 x86 产物、校验安装包并执行真实传输测试。PR 默认 `fast`，手动 CI 可选 `full`；报告及失败请求作为产物保存。Windows 流程由 [`build-windows.yml`](https://github.com/BMingSY/isaac-lan/blob/main/.github/workflows/build-windows.yml) 复用，均不需要游戏文件。

Windows 构建后，在能运行 Windows EXE 的环境执行：

```sh
ctest --test-dir build-win32 --output-on-failure
./build-win32/isaac_lan_net_test.exe floor-rejoin
```

测试程序不带用例名时运行全部传输测试，通过标记为 `ALL STATE TRANSPORT TESTS PASSED`。

Steam 房间的离线用例是 `net.steam-rooms`、`net.account-transport` 和 `bridge.steam-menu`。单账号实测时，在隔离目录中放入 `isaac_lan_steam_test.exe`、待验证游戏自带的 `steam_api.dll` 和内容为 `250900` 的 `steam_appid.txt`，登录 Steam。运行 `isaac_lan_steam_test.exe relay-access` 可单独检查 Steam 中继网络就绪状态及本机到节点的实测延迟。该检查不创建房间，不能代替双账号转发测试。房间检查运行 `isaac_lan_steam_test.exe single-account`。该用例创建私人房间，验证公开列表、开局后的好友连接信息、原账号重建 P2P 连接和离开后的清理。双账号实测时，在进行中的对局短暂断开客机网络，房主换房后恢复网络，核对客机自动回到原席位、保留独立道具并进入房主当前房间。再分别验证客机离开大厅和关闭游戏后通过 Steam 好友邀请回到原局。跨网验证使用两账号，在同一对网络上分别关闭、开启加速器，按 `steam_route`、`pop`、`rtt_ms`、`max_jitter_us` 和 `delivery_quality` 比较实际路径和质量。负值表示 Steam 尚无该项读数。

版本准入的定向检查为可移植的 `net.compatibility-codec`，Windows 的 `net.handshake`、`net.compatibility-versions`、`net.compatibility-rejoin`、`net.compatibility-wire`，以及菜单的 `bridge.challenge_menu`。覆盖完整版本号和 DLL 指纹、不同协议的前置交换、旧版／缺失／畸形报文、拒绝后的席位清理、原身份重连，以及双方版本与长版本号的错误显示。网络检查使用真实 ENet 回环连接，不启动游戏。

IPv6 的定向检查为 `net.ipv6-addresses`、`net.ipv6-inputs`、`net.ipv6-rejoin`、`net.dual-stack`、`net.host-fallback` 和 `net.host-names`，覆盖完整地址／接口编号、系统域名解析、双栈混合玩家、输入／分片视图、重连及 IPv6 不可达后的 IPv4 回退。菜单与地址保存同时检查 `bridge.endpoint`、`bridge.challenge_menu`、`presentation.connection-settings` 和 `presentation.chat-native-input`。网络用例使用本机回环地址及 `localhost`，不代表跨公网路由或防火墙已经验证。

队友伤害的定向离线检查为 `bridge.friendly-fire`、`bridge.pvp-items`、`bridge.party-startup`、`bridge.resume` 与 `bridge.layers`，覆盖等输出配置、余数、散射、持续接触、爆发保护、原版防御、道具索敌与毒伤、回调失败与状态清理。实机使用 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 组合 `--case room-rules-off --case room-rules --case room-rules-resume`，指定隔离双端、独立端口与输出目录，配合 `--latency-ms 40 --heap-check --record`。同一组进程检查友伤开关、普通／成型／等输出配置的实际扣血时间、散射上限、环境与道具保护、减伤、激光／刀、原生爆炸、分房、死亡、续玩与双端生命一致性。道具专项使用 `--case room-rules-items --case room-rules-items-off`，检查已接入主动的实际使用、自身代价、范围、毒性休克进房／重复进房／分房与道具无敌；可与基础组在同一对进程中执行。测试时间以指定配置和连续命中为条件，不作为所有武器、道具或防御组合的保证。

## 最终实机验收

1003「吃鸡」的离线定向回归为 `bridge.battle-royale`、`bridge.battle-royale-resources`、`bridge.battle-royale-rewards`、`bridge.battle-royale-hud`、`presentation.minimap`、`bridge.personal-map`、`bridge.challenges`、`bridge.friendly-fire`、`bridge.layers`、`bridge.capture_generation` 和 `bridge.replica_pipeline`，覆盖随机嵌套缩圈及可用终点、资源配额与出生路径、模板失败重试、免钥匙入口、混沌奖励与异常清理、原生地图投影与裁剪、提前自动进入 Boss、胜场、正常复活等待、同时淘汰、Boss 失败、重复清场、胜者跳过奖励、个人探索与状态恢复。

[run_battle_royale.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_battle_royale.py) 使用一组受保护的主客机进程验证大厅规则锁定及修改拒绝、首轮第一层与后续随机层、红房间展开、分散出生、个人地图、Boss 入口限制、三次实际计时缩圈、普通 Boss、清场不复活、假换层、妈腿与奖杯结束。资源夹具同时检查首圈配额、出生点三步内可达宝箱房、双端特殊房间内容、零钥匙实际走门、商店不足金币不可购买及正常扣费，并通过原生道具池抽样检查跨池奖励。抽样阶段不消耗道具池权重，正常 Boss 结算仍使用完整生产流程。

指定 `--host`、`--client`、`--build`、`--output` 和独立 `--port`，以 `--heap-check --record` 保留异常与双端画面。默认 `--case full` 按生产时钟执行缩圈；`--case flow` 提前淘汰一名玩家，不修改生产计时。两者均验证正常额外生命、保留迷宫诅咒时的普通 Boss／妈腿定点入口、跨轮复活机清理且保留其他机器，以及妈腿失败续局，并交替展开／收起原生地图供双端画面检查。`--winner client` 验证客机胜者的奖励与结算权限。

### 测试产物盘点与归档

[`manage_test_runs.py`](https://github.com/BMingSY/isaac-lan/blob/main/tools/manage_test_runs.py) 默认只读扫描 `test-runs`。按类型、UTC 月份和结果汇总，列出最大目录、归档候选和保留副本。`--json` 输出完整目录明细、文件逻辑大小、可获取时的磁盘占用和保护原因。嵌套套件单独统计，每个文件只计一次。

```sh
python tools/manage_test_runs.py
python tools/manage_test_runs.py --json > /tmp/isaac-runs.json
```

只考虑至少 7 天前完成的成功实机记录，可用 `--min-age-days` 调整。脚本对 `tested-probe.dll` 和 `tested-loader.dll` 比较 SHA-256。录像按场景脚本、游戏和构建、Mod、席位与网络设置分组，忽略启动端口，按席位保留同组最新的一份。旧录像只包含已有 MKV 或帧表与表内编号 PNG，独立截图和日志留在原处。失败、结果不完整、有转储、链接或运行标记的记录不进入候选。路径或命令中带版本号、发布验收、性能对照、手测或反馈标识的目录受保护。自定义命名的重要验收或对照目录可放置 `.keep` 保护整棵子树。

核对预览后，保持根目录和年龄参数一致，指定尚不存在的归档目录和预览返回的确认值。优先选择其他磁盘，同盘移动不能释放磁盘空间。工具重新盘点，逐文件复制并校验，写出包含相对路径和哈希的 `archive.json`，再次核对清单后才移除已归档的源文件。清单变更须重新预览。归档目录保持原有相对路径，恢复时按清单复制回原位置。

```sh
python tools/manage_test_runs.py --archive-to "$ARCHIVE_DIR" --confirm "$PREVIEW_DIGEST"
```

### 用例与执行工具

[`engine_test.py`](https://github.com/BMingSY/isaac-lan/blob/main/tools/engine_test.py) 提供统一发现、计划和执行入口；套件保留各自的参数与验收条件：

```sh
python tools/engine_test.py list
python tools/engine_test.py plan special-routes -- --case motion --case floor-items
python tools/engine_test.py run special-routes -- \
  --host "$ISAAC_HOST_LAB" --client "$ISAAC_CLIENT_LAB" \
  --build build-win32 --output "$ISAAC_RUN_OUTPUT" \
  --case motion --case floor-items --heap-check
```

`list` 和 `--list-engine` 通过 [`discovery.py`](https://github.com/BMingSY/isaac-lan/blob/main/tools/testing/discovery.py) 自动扫描 `tools/run_*.py` 和 `tests/state_*.lua`；排除底层后端 `run_network_engine.py`，并兼容 `manual_gameplay.py`、`validate_replica.py` 两个旧入口。新增、删除或重命名文件后，下次发现立即生效，无需登记清单。套件名由文件名去掉 `run_` 前缀、将下划线换为短横线得到，例如 `run_release_acceptance.py` 对应 `release-acceptance`。

发现过程不导入执行器或执行 Lua。`plan` 只显示选中入口和命令；`run` 才调用该入口，路径、参数和准备条件由入口校验。文件被发现不代表它能与其他场景组合，也不代表已执行或通过。场景选择、顺序与完成条件在所属执行器／构建器中维护；进程复用与焦点安排见下方验证约定。

[隔离目录准备工具](https://github.com/BMingSY/isaac-lan/blob/main/tools/prepare_lab.py) 将构建的 `game-profile.json` 写入所属实验目录；日志、配置和启动检查通过 [game_profiles.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/game_profiles.py) 读取资料目录和启动条件。双端执行前核对实验目录与构建版本。已有且没有描述文件的旧实验目录按忏悔＋解释；显式存在但无效的描述文件直接失败。进度夹具按版本资格选择，未提供适配时拒绝写入，不能用忏悔＋的存档偏移处理另一版本。

公共实现位于 [`tools/testing/`](https://github.com/BMingSY/isaac-lan/tree/main/tools/testing)：启动命令和子进程收尾由 `engine.py` 管理，原生资料准备函数放在 `profiles.py`，报告由 `results.py` 写入。输入响应、过门移动、连续运动、镜头和性能统计分别由 `input_response.py`、`movement.py`、`state_motion.py`、`camera.py` 和 `performance.py` 负责。命令行检查和实机套件共用相同的分析与通过条件。需要动态调整网络或存档条件的套件通过 `monitor_engine` 轮询，回调异常时先等待后端退出。具体入口保留场景选择、必要准备与效果断言，调用公共模块，不从其他执行入口导入共享实现。原有 `run_*.py` 命令可直接使用。

组合 Lua 场景返回 `{ done = function, cleanup = function }`：`done` 返回布尔值，只有实际断言完成才能返回 `true`；`cleanup` 可省略，负责所属文件、外部 Mod 包装和输入适配的释放。共享的 [`scenario.lua`](https://github.com/BMingSY/isaac-lan/blob/main/tests/support/scenario.lua) 隔离场景参数、跟踪场景注册的回调并保证清理只执行一次；准备或执行失败也清理已注册回调。场景参数通过数据传入，组合器不替换场景源码，也不依赖内部完成变量名或 PASS 日志判断结束。

连续玩法组合器在同一局内切换兼容场景，保持绝对网络 tick，仅为夹具转换相对时间；路线组合器在同一组进程中等待原生退出与菜单恢复后再切换。独立启动配置、真实键盘焦点和性能隔离要求仍属于套件执行边界，不能将任意套件直接合并。

[`ProtectedLabs`](https://github.com/BMingSY/isaac-lan/blob/main/tools/lab_profile.py) 从备份前到恢复完成持续持有每个隔离目录的占用锁；另一轮测试不得在原生进程退出后、资料尚未恢复时复用目录。恢复先确认所属进程已结束及备份完整，再逐文件核对哈希。异常中断后的恢复也须重新取得同一目录锁。

[工坊预检](https://github.com/BMingSY/isaac-lan/blob/main/tools/testing/workshop.py) 在启动游戏前检查隔离目录中的工坊副本，包括已禁用的 Mod。检测到对应条目正在下载，或本地 Steam 缓存的 `metadata.xml` 较新且内容不同，会指明实例和条目并中止启动。仅远端清单号变化时给出警告。预检只读本地文件，不更新订阅或改写 Mod。

可通过 `ISAAC_LAN_WORKSHOP_MANIFEST` 指定 `steamapps/workshop/appworkshop_250900.acf`。新实验目录记录来源库的清单位置。旧目录在同盘常见 Steam 库中查找唯一匹配项；无法定位清单时保留原有运行期检查。预检无法识别尚无工坊 ID 的占位目录，也无法预测启动后才到达的更新。

验证依赖 REPENTOGON 的 Mod 时，`--mod` 只负责加载 Mod 副本。主客机都要核对本次进程实际加载的模块和适配状态。《忏悔》搭配 REPENTOGON 1.0.12e 时，确认加载的是隔离游戏目录下的 `dsound.dll` 和 `zhlREPENTOGON.dll`，两端的 `probe.log` 都记录 `game_lua=5.4`。大地巡旅还要在两端的 `log.txt` 中确认 `isaac-mods.terra state=active`。出现 `requires_repentogon` 时先检查启动方式和模块路径，普通联机通过不能计为该组合通过。

原生后端在启动及场景轮询时检查游戏日志；发现 Mod 自动更新或 Lua 重载就将本轮判为运行环境变化，保留日志并执行正常收尾，不自动重试。冻结脚本被重新加载后，先前的完成标记不能作为连续执行证据；该判定也不等于已解释同时发生的原生崩溃。

换层 Lua 调用边界的 Windows 离线检查为 `native.stage-transition-binding`，覆盖栈与保存寄存器、原闭包目标、可空玩家参数、重复调用和卸载恢复。实机使用 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 组合 `--case attack-mirror --case floor-sources --case rewind --heap-check --record`，在同一对隔离进程检查镜面换层、主客机分房选路、回退，以及省略玩家、显式 `nil` 和指定玩家三种 Lua 调用形式。

换层离场动作的离线检查为 `presentation.actor-walking`、`bridge.layers`、`net.stage-events`、`net.stage-during-rejoin`、`net.reliable-receive` 和 `native.actor-animation`，覆盖动作选择、代次去重、可靠交付及原生动作名的只读复制与边界。`--case floor-sources` 移除混乱诅咒后，在同一组进程检查地下室进入／梯子返回，以及主客机分别从同房／分房状态触发光柱、从分房状态触发地洞；核对可靠动作名、客机实际姿态、两端目的地与录帧。

角色复活的名单借用检查为 `core.room-team-roster` 与 `core.room-scope-ownership`，覆盖原生名单扩容、嵌套查询、跨房借用及异常清理；`bridge.actor-forms` 检查长子权身体的死亡挂起、重复幽灵状态及复活重新入列，`bridge.replica_pipeline` 检查形态解析与库存恢复顺序、重复状态和失败边界。实机使用 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `--case character-revival --heap-check --record`，默认检查客机里骸骨的 Boss 复活、死亡前后拾取、资源保留、身体配对、闪烁状态和跨房／跨层；夹具 [state_character_revival.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_character_revival.lua) 接受 `revivalOwner`（0／1）及 `revivalKind`（`tainted-forgotten`、`forgotten`、`lazarus`、`lazarus-birthright`、`twins`），可通过现有套件工厂组合，复用同一对进程对照主客机和其他多身体角色。

`special-routes` 的 `--case red-key` 以原版显示的可用墙面为参照，检查客机携带红钥匙碎片或红钥匙进入已有玩家的房间、离开、再次进入时的轮廓。两端均检查使用后的门位、目标房间与资源消耗，并覆盖零充能和另有持有者留在房内的情况。加 `--lockstep` 可检查帧同步下两端的房间状态是否一致。

`special-routes` 的 `--case feedback-items` 检查主客机使用骸骨魂石后的资源、客机里以撒的实际切换及拾取替换、蓝钥匙上锁入口与对侧出口、丢弃后的重访，以及里骸骨分房抱起／投掷／带入其他房间。夹具见 [state_feedback_items.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_feedback_items.lua)；离线契约检查为 `bridge.inventory-order`、`native.inventory-order`、`bridge.blue-key` 和 `bridge.capture_generation`。图标刷新还需对照双端录帧。

`special-routes` 可组合 `local-hud` 和 `guest-visuals` 检查跨房、换层与角色外观；`--record-relay` 配合正数 `--latency-ms` 保存原始传输；`datagrams.bin` 按大端 `double 时间戳 + u8 方向 + u16 长度 + 原始报文` 记录。`item-audit` 与 `special-routes` 默认验证自动加载；若测试宿主的 DLL 搜索策略阻止本地代理加载，可显式选择 `--injected`，只向刚创建的有归属隔离进程注入。该模式不计为自动加载验收，启动参数保留在报告中。

`entity-fields` 使用泪弹、跟班和效果实体，对照游戏 Lua 属性、原生数组与数值块的读写结果，检查完整动画往返、错误输入不写入及外层编解码；它不作性能验收，可与其他功能场景共用进程。`lazarus` 在启动前仅为隔离客机准备所需角色解锁，并在进入联机前核对菜单可选项；存档仍由套件备份和恢复。

`action-prediction` 用正常客机输入和实际拾取覆盖主动、卡牌、正负药丸、道具／饰品／卡牌／药丸拾取及举起类主动，核对房主使用回调、拾取结果、两端动作姿态和客机连续帧移动。`--latency-ms 75` 为两个方向各增加 75 ms；延迟中继本身增加约 150 ms RTT。它检查动作期间及结束后的移动连续性，不预测道具效果或提前确认拾取。

`input-response` 以测试手柄实际注入的方向和时间为基准，逐帧比较客机本地预览、发往房主的输入和角色位移。用 `run_special_routes.py --case input-response --client-input-hz 30` 验证 30 Hz 发送。默认 60 Hz，报告按启动时指定的输入频率检查。报告记录注入到预览的 P95 与最大耗时、急转后首次反向位移的耗时和反向前沿原方向的最大滑行距离。注入到首次沿新方向移动的延迟与未发生移动的次数单列。松键和急转分别统计首帧纠偏距离和 100 ms 内的累计纠偏距离，遇到下一次输入变化时提前结束。重算偏差和实际显示的纠偏距离分开统计，松键还检查惯性以外的位移。60 Hz 和 30 Hz 发送均要求预览在首个观测帧生效，每次急转都须在下次方向变化前出现反向位移。纠偏速度与惯性按预测步骤实际采用的 `correction_dt` 核算。旧采样用相邻渲染时间估算，缺少 `correction_step` 的记录无法验证纠偏上限。相关离线检查为 `bridge.prediction` 和 `tests/test_input_response_analysis.py`；前者还覆盖持续断流后的移动制动与新确认后的恢复。`presentation.entity-visuals` 检查动画／高度的外推边界、后续确认与实体替换；录帧用于外观审阅，开启录帧时的耗时不能作为独立性能基准。

`motion` 在固定房间检查连续移动、障碍物接触及拆除后的通行；夹具临时关闭并锁住出口，核对两端始终位于起始房间和维度，结束时恢复门状态。意外换房直接报告房间前提失效，不继续使用原房间的障碍物断言。

`item-charge-bars` 让客机同时持有虚空之喉、启示、蒙特祖马的复仇和硫磺火。检查同房蓄力、蓄满和松手，随后客机单独移至宝箱房，在双方都关闭蓄力条后仅由客机重新打开。用 `--record --heap-check` 对照两端原生图标及客机独立显示设置。

`attached-motion` 用正常客机移动、点按、蓄力和松键覆盖骸骨、妈刀、圣剑、硫磺火、科技、科技 X 与虚空之喉。它检查武器相对预测身体的位置、激光世界路径／终点及命中特效，并确认独立激光不被绑定到身体。推荐与 `--latency-ms 75 --record-client --heap-check` 配合；场景逐项核对两端实际生成的攻击，不以仅完成会话视为通过。

`attack-response` 测量普通泪弹、硫磺火、妈刀、科技 X、三眼、20/20、四眼蜘蛛、豆浆与圣剑的按键至朝向、初次泪弹、蓄力和松键显示时间，核对预测弹接管及真实实体归属；三眼、20/20、四眼蜘蛛在首次开火前开始持续走射，必须观察到移动中的多发预览；`attack-mirror` 在水层镜面房间复用普通泪弹检查。使用 `--latency-ms 40 --performance --record-client --heap-check`，中继每方向延迟 40 ms，合计约 80 ms RTT。可与 `motion`、`mirror-camera`、`attached-motion` 在同一对进程运行；画面需对照镜像位置与接管前后弹幕。离线检查为 `presentation.attack-prediction`、`presentation.attacks` 及 Windows `native.pause-menu`，覆盖冷却、重复确认、缺失早期发射与抖动后的匹配、固定多发、取消、换武器、超时、视图清理和输入作用域恢复。

`tear-trajectory` 用正常射击输入覆盖静止、横向往返、0.6／1.6 弹速、尿一／妈妈的高跟鞋改变射程及快速点射。每组停止射击后等待确认完成，要求产生的预览全部接管，并分别核对超时、碰墙和落地计数。与 `attack-mirror` 复用进程检查镜面；沿用每方向 40 ms 的中继。离线 `presentation.tear-motion` 对照 [tear_motion.csv](https://github.com/BMingSY/isaac-lan/blob/main/tests/fixtures/tear_motion.csv) 中的原生轨迹，验证弹速、惯性和纵向运动；`presentation.attack-prediction` 对照原生小数冷却的发射时刻。

[带宽测量](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_bandwidth.py) 在一组隔离进程内依次测量静止、移动射击和约 96 枚移动弹幕下的移动射击。每次启动选择一个模式。用相同的游戏后端、人数、延迟和负载对照，分别指定新的输出目录。追加 `--extra-client` 可增加客机。每个 `--step` 依次指定场景（`idle`、`action` 或 `stress`）、按 30 Hz 计算的模拟秒数、房主上行上限和全体客机合计上行上限。单位为十进制 kbps，0 表示不限速。默认进入游戏后开始限速，传入 `--limit-from-start` 可从连接时就采用首段限速。最后一个阶段结束后解除限制并保存退出。状态同步可用 `--client-input-hz 30` 测量低频输入，默认值为 60。

同房状态同步用 `--measure-delivery` 对普通连接记录分阶段的状态到达、应用和显示数据。`--mixed` 自动启用此测量，并将受限客机与直连客机分开报告。两者均可配合 `--loaded` 增加被动道具和跟班。默认直接提供测试输入字节。测量移动预测时，选用含移动阶段的同房场景并加 `--physical-input`，使各客机的本地预览和联网采样共用隔离虚拟手柄。报告要求每名客机实际采到方向和射击。对照时固定游戏版本、阶段长度、人数、输入方式与频率、中继参数和负载。完整状态更新率只统计完整视图。`presentation` 以实际绘制采用的最新完整视图或运动样本为准，同一次绘制不重复计数。其中 `arrival_age_ms` 从房主记录同一 tick 到客机绘制回调计时，`view_age_ms` 按此后至下一次更新的显示时长加权，包含等待期间不断增加的时间。跨阶段不补间隔，缺少任意来源 tick 时不报告该阶段的加权值。模拟断流的全程间隔与排除断流的间隔分别比较，连续丢包恢复从实际下行丢包结束计时。

```sh
python3 tools/run_bandwidth.py --host "$HOST" --client "$CLIENT" --build "$BUILD" --port "$PORT" --output "$STATE_OUTPUT" --latency-ms 40 --step action 20 0 0 --step stress 20 0 0 --step stress 20 256 128
python3 tools/run_bandwidth.py --host "$HOST" --client "$CLIENT" --build "$BUILD" --port "$PORT" --output "$LOCKSTEP_OUTPUT" --latency-ms 40 --lockstep --step action 20 0 0 --step stress 20 0 0 --step stress 20 256 128
```

`report.json` 分阶段列出[限速前流量](https://github.com/BMingSY/isaac-lan/blob/main/docs/diagnostics-and-resource-testing.md#带宽测量)和各端的逻辑帧推进速度、实际更新次数、跳过帧数、最长更新间隔、Ping 和弹幕数量。流量统计跳过开头两秒和结尾半秒，仅取完整秒。状态同步可能跳过中间视图，判断限速是否足够时需核对客机实际更新次数及停顿。报告通过仅代表场景和证据完整，不能代替流畅度判定。

状态同步分房压力测试使用 `--split-party`，通过 2–6 个 `--extra-client` 凑齐 4–8 名玩家。默认阶段为 `--step stress 16 0 0`，自定义阶段也只接受 `stress`。玩家分成两组进入不同房间后，每名玩家携带三个跟班，每个房间维持约 96 枚弹幕。报告核对各端所在房间、分组人数、弹幕与跟班数量。`host_capture` 统计房主每次采集客机视图的耗时。一个逻辑帧可能采集多份视图，比较相同人数的两次测量时还要核对采集次数和各端的更新频率。

`--case room-recovery` 在同一局中让携带多件道具的客机分房并返回。客机分别注入一次实体字段写入失效和一次门格创建失败，检查失败帧未提交、更新视图恢复、门槽与库存一致，且席位和连接保持不变。这个用例模拟错误路径，不验证具体第三方 Mod 的兼容性。

`weak-network` 用正常客机输入核对八次主动道具使用不丢失、不重复，以及状态／库存恢复和停止后的预测收敛。固定战斗阶段保留两个 Horf 和两个 Attack Fly 的原生 AI 与弹幕，客机必须取得足够的战斗状态样本；结束后清理夹具实体和弹幕。使用 `--latency-ms 45 --relay-control tests/fixtures/udp_weak_network.json --case weak-network --case motion` 在同一对进程检查碰墙／松键。[UDP 中继](https://github.com/BMingSY/isaac-lan/blob/main/tools/datagram_relay.py)实际丢弃完整报文、复制报文并按抖动后的时间重排；停传窗口表示突发丢包，排队超过 500 ms 或容量上限也会丢弃。[配置](https://github.com/BMingSY/isaac-lan/blob/main/tests/fixtures/udp_weak_network.json)包含基础 RTT 90 ms、每方向 ±20 ms 抖动、双向限速、5% 丢包和 2% 重复。现场 Ping 还包含调度开销；无损对照移除丢包、抖动与限速。离线 `net.udp-loss` 通过真实套接字覆盖缺片、重排、重复、可靠按键计数、压缩基线恢复和换层。`net.udp-large-recovery` 使用约 88 KiB 的变化区，在 180 tick 测量窗口后另行停传 30 tick，确认视图已滞后，再恢复中继并要求 8 秒内收到停传之后的新状态；测量窗口中的吞吐与已收到视图间隔仍单独检查，恢复期间继续丢包／复制并逐字节核对内容。它不将低频恢复判定为可游玩的刷新率。

在同一组隔离进程中用 `--case motion --case input-response --case hit-prediction --case door-prediction` 依次检查行走、输入响应、命中和连续过门。过门用例检查首次进入与返回驻留房间，以及遮罩期间的移动限制和到达后的速度。

同机主客机使用 Windows 单调时钟记录采集与应用完成时刻。混合链路与双人周期停传测试在执行前后各校准一次 Windows 和中继时钟。报告保留两次校准和经过时间之差。差值超过一个 Windows 计时粒度与两次校准的半程耗时之和时，本轮无法可靠判断间隔是否与停传重叠，保留原始记录并另开一轮。弱网报告同时记录到达时的状态年龄、相邻应用间隔和按时间加权的视图年龄，并使用[场景阈值](https://github.com/BMingSY/isaac-lan/blob/main/tests/fixtures/weak_network_limits.json)判定整体结果；超过阈值时，即使动作和恢复成功也不算通过。该阈值面向上述标准弱网配置，其他条件通过 `--delivery-limits` 指定预算并随报告保留。离线 `net.world-pacing` 验证有界突发、恢复流量计费、拥塞退让、稳定 RTT 抬升后的恢复及应用卡顿隔离；`net.world-emission` 检查过期分片替换和替代视图的完成保障；`net.incoming-queue` 检查并发交接、可靠顺序与代次清理，真实 UDP 的 `net.receive-isolation` 检查慢消费者不会阻塞同一监听端点的其他连接；`net.world-shards-overhead` 核对小视图冗余及包数预算；`presentation.motion-recovery` 验证断流后的逐帧追赶上限、持续确认、停止和视图清理。时间加权的视图年龄计入等待下一份状态期间持续变旧的时间，避免降低发送频率后仅靠到达样本得出改善结论。报告单列更新间隔超过 250 毫秒的次数。中继配置周期停传时，报告保留本轮时钟校准样本，单列与停传及其时钟误差范围不重叠的更新间隔和长停顿次数。恢复耗时从停传结束算到客机应用第一份确认在恢复后采集的状态，排队的旧状态不计入。没有完整的恢复观察窗口时该项为空。单独运行 `--case weak-network --performance` 时，按样本数汇总发送等待、传输回执往返、客机应用等待和应用耗时。回执往返时间不能当作单向传输时间。不同机器之间比较时间戳需另行校准。对照须使用相同场景和中继配置，分别冻结构建及夹具，保留每轮失败和恢复记录。

受保护的实机入口在 `finally` 中等待所属后端收尾，再恢复资料并核对哈希，统一输出 `report.json`、`restored.json` 和 `junit.xml`。报告的 `schema_version` 为 `1`，`status` 区分 `passed`、`failed` 和 `error`，保留各套件原有双端证据和详细结果。JUnit 表示整次套件结果；道具效果、路线与 Boss 覆盖仍读取详细报告。未完成的子项、原生异常或恢复失败不能由一个完成标记覆盖。

### 验证安排

1. 完成代码、离线检查和构建，列出行为、预期与准备条件；日常 PR 只跑相关场景，发布执行下表默认范围，并列明必要专项。
2. 主客机各启动一次，共用兼容场景；用例之间清理夹具、恢复状态。只有启动／退出检查或进程无法恢复时才重启，并记录原因。
3. 分别记录通过、失败、阻塞、未执行及证据。冻结 DLL、脚本和哈希，使用新的输出目录；保留双端日志、状态、连续帧和退出结果。

### 默认发版范围

两种规模均先执行 `python tools/test.py --profile full`、Windows x86 构建、网络／原生 ABI 测试与安装包校验，冻结候选及产物哈希。用户指定的分类优先，否则补丁号变化为小版本，次版本或主版本变化为大版本。小版本实机检查基础联机、全部结局和正常路线机制；大版本另加全部原版 Boss：

| 范围 | 入口与通过条件 |
| --- | --- |
| 基础联机 | [run_release_acceptance.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_release_acceptance.py)：安装／自动加载、战斗／拾取、分房／换层、五类沙漏、暂停及单人／联机存档隔离 |
| 全部结局 | [run_endings.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_endings.py)：羔羊（`--first-floor`）、???、Delirium、Mega Satan、Mother、上行至 Beast；双端实际完成路线、原生结局、清理和进度恢复，Mother 经过完整支线楼层 |
| 全部 Boss（仅大版本） | [run_bosses.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_bosses.py)：完整 [boss_catalog.json](https://github.com/BMingSY/isaac-lan/blob/main/tests/fixtures/boss_catalog.json)，包含原生阶段机制；用 [check_boss_coverage.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/check_boss_coverage.py) 合并 Boss、结局与贪婪结果，主客机均无缺项 |
| 正常路线机制 | [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 选 `greed`、`greedier`、`knife`、`hornfel`：两种贪婪全程、矿车／逃亡、持有炸弹、跨层与重连 |

Boss 整组时限按用例数量预留加载与转场时间，单项进度断言独立生效。整组因人工停止或总时限结束且双端正常退出、资料恢复成功时，覆盖工具可通过 `--partial-arena` 读取原始双端日志，只保留已完成且无重复的单项断言；缺少一端、断言失败和异常退出不计入。原整组报告保持失败，剩余用例用 `--case` 补跑，再汇总全部覆盖。

大版本由执行者根据相对上次发布的实际变更，自行选定并执行必要的安装／配置升级与工坊重启更新、异常断线／退出及续玩、协议版本／弱网、道具／角色／第三方 Mod、输入／镜头或性能压力专项，说明与变更的关系，无需等待用户逐项选择。影响范围不明时扩大相关回归；用户明确限定的范围优先。

错误技、达摩剑、创世纪、小夜灯，EID／举袋／水流／切窗口暂停，道具与弹幕压力，输入响应／镜头，不属于每次发版固定必跑范围；小版本不因此重复追加，大版本按影响选择必要专项，不机械执行全道具／卡牌／药丸／角色／Mod 遍历。适用于本次候选的开发回归结果可以引用，旧验收记录和未决问题保持原结论。完整规则见 [AGENTS.md](https://github.com/BMingSY/isaac-lan/blob/main/AGENTS.md#发布前验收范围)。

## 开发专项入口

- [专项场景](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `--case lanbot` 检查离门、障碍、按键、闪避、移动目标射击、跨房跟队和付费商品旁的跟随，还验证硫磺火、科技 X 和妈妈的刀的蓄力攻击，以及普通泪弹能否在实战中命中 Monstro。客机还要在 Stoney 旁命中可受伤的敌人，清房后绕过 Stonehead 拾取魂心。`--case lobby-challenge` 检查「运气游戏」拒绝单席开局，添加一名大厅机器人后可开始。`--case lobby-companion` 在续玩后检查幽灵房主指派带队和复活。`--case lobby-teamwork` 用两名真人和两个 LANBot 检查重叠起点的分散跟随、保存退出和恢复阵容。`--case lanbot-spiders` 屏蔽射击，记录九只蜘蛛追击下的存活时间和受击次数。`--case revive-command` 检查幽灵指定观战、恢复自动跟随和复活后的权限。
- `--case lanbot-resources` 在两名真人和一名大厅机器人同房时检查黏币投弹、队友避让、无伤回收、用最后一把钥匙开箱和用最后五分钱买钥匙。断线席位消费权限、商店估值和不安全退路由离线用例覆盖。
- 同一工具的 `--case lanbot-run` 必须放在最后。默认主客机各托管一名以撒，从普通难度第一层按种子 `YV039KQF` 开始。可用 `--lanbot-seed N024KHNP` 指定种子，用 `--lanbot-characters magdalene isaac` 依次指定主客机已解锁的角色。开局核对游戏实际种子和角色，不发额外道具、不传送、不提高伤害。20 分钟到时结束，连续 90 秒未进入新房间、清理新的战斗房或降低房内剩余敌人总血量的最低记录时判定停滞。`report.json` 的 `lanbot_run` 记录楼层、探索和清理的房间数、每人的泪弹发射数、生命值降低次数及双端输入计数。另记每层耗时、最长无进展时间、持续至少 30 秒的无进展段数、分房模拟时间、最长连续分房时间、观察到的阵亡次数及各席金币、钥匙、炸弹减少次数。资源减少按席位记录房间、时刻和前后数量，共享资源可能在多席同时变化，需结合场景判断是否误购或误开门。只有 `cleared=true` 表示原生通关。死亡、超时和停滞可作为完整的尝试记录，决策报错或任一端缺失结果会使检查失败。
- 状态同步的 `--case reconnect-motion` 检查重连后双方看到的实际移动范围。`--case reconnect-takeover` 还会检查初始托管设置、离线期间的输入归属，以及重连首帧只交还一次控制且不保留机器人按键。`--case reconnect-shop` 在贪婪商店检查托管角色与付费魂心的距离和金币余额，交还后通过原生碰撞验证商品可购买。
- [帧同步重连](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_lockstep.py) 的 `--takeover` 在普通对局通过联机聊天和菜单键调整建房偏好、队友不透明度与断线托管，检查当前模式不变，并检查离线时角色仍在模拟中。
- [带宽测试](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_bandwidth.py) 使用 `--mixed` 和至少一个 `--extra-client` 时，默认第一位客机经过[弱网配置](https://github.com/BMingSY/isaac-lan/blob/main/tests/fixtures/udp_weak_network.json)，其余客机在同机直连。仅用于状态同步，阶段上下行限速参数均填 0。`--weak-guests N` 为前 N 位客机分别限速并错开断流时间，至少留一位直连客机。报告的 `weak_links` 和各阶段的 `links` 按客机记录中继参数和流量。`--loaded` 为每位玩家配置四种被动道具各八份和三个跟班，各端核对道具数量和跟班总数。默认使用自动加载，`--injected` 可改用隔离注入。
- `--mixed --impairment weak` 沿用默认的周期停传场景。`--impairment jitter` 使用单程 45 ± 35 ms 持续抖动和 5% 随机丢包，`--impairment burst` 使用单程 45 ± 20 ms 抖动，每个方向在未丢包时以 2% 概率开始连续丢 3 个包。两者沿用原有限速和重复率，不主动停传，报告中的恢复时间为空，所有长间隔都计入统计。
- 断流分析按主机采集时间识别恢复后产生的新帧。`first_fresh_view_ms` 和 `second_fresh_view_ms` 从停发结束计时，`follow_up_gap_ms` 统计前两次新帧应用的间隔，`follow_up_over_100ms` 记录其中超过 100 ms 的次数。缺少第二帧的窗口只计入首帧统计。混合网络按阶段将客机新确认帧与主机同一帧配对，`arrival_age_ms` 统计两端观察到该帧的时间差，包含切入弹幕压力时的首批状态。阶段内的 `view_age_ms` 按相邻两次应用之间的持续时间加权，只取两端都在该阶段的完整间隔。阶段内存在未配对的帧或没有有效间隔时此项为空。无法配对或计时倒置的帧单列在 `unmatched_ticks`。同机的 `pipeline.host_ticks` 统计完整阶段内主机记录的不同帧数，`pipeline.unobserved_host_ticks` 统计其中客机未观察到的帧，包含切换负载时的首尾帧。该差值也可能来自主动合帧，不能直接换算为丢包率。同机性能测试的 `pipeline` 用微秒时间戳配对，分别统计主机开始采集至客机解码完毕、等待应用、实际应用及其总耗时。首段包含主机采集、排队、编码、传输和解码，不能单独解释为网络延迟。未记录或顺序无效的时间戳单独计数。`measured_profile` 记录阶段内生效的弱网参数，停发窗口按此配置计算。分房压测按更新间隔 P99 标出最慢客机。性能日志中的 `world.send_wait` 为房主发布到开始压缩的等待时间，`world.receipt_rtt` 为最后一个数据片发出到收到解码回执的往返时间，`world.apply_wait` 为客机解码后至成功应用开始前的等待时间，`apply` 为应用耗时。匹配时用同机 Windows 计时器校准中继时钟，跳过计时误差窗口内的旧帧。弱网客机另报 `outside_stall_gap_ms` 和最长间隔的起止帧 `longest_outside_stall`，排除与中继停发时段及其两侧计时误差重叠的间隔。其余样本仍包含随机丢包、限速和积压影响。

捕风捉影使用 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `--case chasing-shadows --record`。双端在地下室和积水房间核对两名玩家、普通敌人、Boss 的本体和地面阴影，并用金币核对拾取物。夹具跳过普通房间，验证妈腿和妈心的原生地洞、撒旦宝箱进入暗室，以及羔羊的奖杯。全队领奖后，用相同种子的普通局对照画面。离线用例 `bridge.chasing-shadows` 覆盖重复更新、恢复和退出时的效果清理。

挑战45使用 [run_delete_this.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_delete_this.py)，指定 `--host`、`--client`、`--build`、`--output` 与独立 `--port`，可加 `--heap-check --record`。`--progress-template` 可提供只读原生进度基线；工具在启动前只解锁所选角色，验证挑战及路线不依赖普通解锁，结束后恢复原资料。默认角色为以撒与抹大拉；`--characters 7 7` 可选双阿撒泻勒，`--style` 设置托管策略；`--mode route --then-natural` 复用主客机进程，先做路线检查，再以双阿撒泻勒跑无辅助场景。默认 `--mode natural` 使用 LANBOT 的正常移动、射击、拾取及主动按钮；`--mode route` 将玩家维持在已生成的 Boss 房、补充魂心和弯勺、提高泪弹伤害，并通过 LANBOT 的 `next` 命令选择原生出口，报告中明确列出辅助条件，不能当作无辅助通关。两种模式均从第一层开始，检查各层推进、??? 实际出现、错误道具拾取、客机定义／库存／属性／房间一致性、双端完成事件及个人进度恢复。离线对应 `bridge.delete-this`、`bridge.challenges`、`bridge.challenge_menu`、`bridge.lanbot`、`core.challenge-rules` 与 Windows `native.generated-challenge`、`native.generated-items`。

错误道具底座使用 `run_special_routes.py --case tmtrainer-pedestals --case delete-this-shop` 检查。普通局只给主机玩家错误技，两端核对商店和宝箱房的道具图像、价格、D6 重掷结果，以及移除错误技后再次进房和客机拾取的结果。挑战 45 检查首层商店首次进入和返回后的商品。两项均使用种子 `RDQV 7PSH`。

超大层与射击轮换使用 [run_large_floor_aim.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_large_floor_aim.py)，指定 `--host`、`--client`、`--build`、`--output` 与独立 `--port`；可用 `--extra-client` 增加第三、四端，使用 `--heap-check --record` 保留异常与画面证据。所有用例复用同一组进程，按两人超大层、两人至指定人数的射击轮换依次开局；`--challenge 1004` 或 `--challenge 1005` 可只复测对应挑战。覆盖普通路线各层生成、妈心／妈腿奖杯、独立移动、跨房射击、鼠标、蓄力松手、幽灵与断线重连。隔离存档在启动前准备资格，结束后恢复并核对。离线对应 `core.aim-rotation`、`core.challenge-rules`、`bridge.challenges`、`bridge.challenge_menu`、`presentation.attacks` 和 Windows `native.floor-generation`、`native.challenge-hud`、`native.mouse-input`。

房间共享效果使用 [run_room_rules.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_room_rules.py)，指定 `--host`、`--client`、`--build`、`--output` 和独立 `--port`，可加 `--heap-check --record`。工具固定模拟 80 ms RTT，在同一对进程中验证清房充能、分房、主动槽位、充能修正、沙漏回退、普通掷骰与运气挑战，然后仅为启动时读取本机偏好重启一次；两个端口分别用于主机与延迟代理。全部结束后恢复隔离资料，任一阶段失败不计通过。离线对应 `bridge.clear-charge`、`bridge.luck_game`、`presentation.connection-settings`、`core.room-options-marks`。

自动传送使用 [run_teleport.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_teleport.py) 的 `--gather selected` 模式，指定隔离目录、构建、产物与独立端口，可加 `--heap-check --record`。同一组主客机与连接先验证 7 类菜单、实际 `RoomType` 分组契约、多选、全选／清空、准备状态、客机只读和本机偏好隔离，再验证 Boss／隐藏房入房集合、同组红隐与一秘均触发、未选普通房／商店／宝物房不集合、离开与重入及换层后继续生效。`--gather special` 勾选普通房间组以外的 6 类，`--gather all` 全选 7 类；两者覆盖走门、Joker、`/tp`、地图外房间、同时进房、在途卡牌和换层，全选还覆盖普通红房、原生地下室进入和梯子返回。离线 `bridge.room-gather` 覆盖各组全部成员（含并入普通组的支线入口和卧室）、未使用类型排除、单选／多选、重复状态、维度、断线、超时、未完成集合换目标及生命周期清理；菜单、网络、偏好和存档分别覆盖选择传播与高位类型保存。

运气游戏使用 [run_luck_game.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_luck_game.py)，指定 `--host`、`--client`、`--build`、`--output` 与独立 `--port`，可加 `--heap-check --record`。同一组主客机覆盖挑战开局、开局吞下禁令、非主动底座拾取、购买代价与二选一、主动拾取跳过掷骰、主动转移充能、幸运上升药丸、换层赠送、分房发放、重连和妈腿奖杯退出；工具保护并恢复隔离资料。离线对应 `bridge.luck_game`、`bridge.challenges`、`bridge.challenge_menu`、`bridge.chat`、`core.challenge-rules` 与 Windows `native.item-effects`。

以下入口用于开发修复时的定向回归，不属于每次发版固定必跑范围；大版本可按变更影响从中选定必要专项。只选择受改动影响、需要排查或用户明确要求的场景，记录具体用例，不自动运行整个专项目录。

玩家不透明度的离线检查为 `presentation.player-opacity`、`bridge.chat`、`bridge.resume`、`diagnostics.defaults`／`validation`／`preservation` 及 Windows `native.player-opacity`／`native.player-opacity-repentance`／`native.player-outlines`。实机使用 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `--case player-opacity --heap-check --record`，复用一组隔离主客机检查指定槽位、其他玩家、0% 与重置、装扮、受击染色、双子、遗骸、幽灵、分房及换层。配置默认值和非法值回退由离线配置测试覆盖；实机收尾恢复资料并核对哈希，同时核对双端画面中的身体、描边、泪弹、科技激光、硫磺火、科技 X 环及激光地面层，并以敌方弹幕作为不受影响的对照，不能只凭命令回执判定画面通过。夹具检查角色精灵颜色在绘制期间仍保持游戏值、泪弹颜色在原版绘制后恢复，并要求双端均观察到各类攻击。

| 领域 | 入口与范围 |
| --- | --- |
| 菜单输入与怪物显示 | [state_npc_motion.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_npc_motion.lua) 配合 `run_network_engine.py --frontend --menu-start --exercise-menu --exercise-lobby-chat --virtual-input --latency-ms 40 --native-record-both --heap-check`，使用独立端口并由 `ProtectedLabs` 保护资料。菜单驱动依赖 LuaDebug 的隔离输入文件，不能搭配 `--no-luadebug`；同一对进程验证地址中 M/F 不改音量／全屏、端口校验、种子编辑，以及房主用 F8、客机用默认键互发大厅消息，再采集蜘蛛、冲锋怪、攻击蝇的权威目标和双端轨迹。完成标记为 `LAN_NETWORK NPC_PROBE PASS native pursuit and display capture`；对照轨迹与画面，不以采集完成代替误差结论。离线 `presentation.npc-motion` 使用 [npc_motion.csv](https://github.com/BMingSY/isaac-lan/blob/main/tests/fixtures/npc_motion.csv) 回放原生轨迹，检查制动误差、跳包、重复状态与轨迹清理 |
| 输入与镜头 | [run_response_acceptance.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_response_acceptance.py)：直连／约 20 ms RTT、输入预览、移动／过门、暂停、主动、蓄力和大房间／镜面；需要画面时用 `--record-view`。用 `--weak-network --cases input-response motion local-movement` 先测直连，再切换到单程 45 ms、±20 ms 抖动、5% 丢包和 2% 重复，检查转向、松键、碰墙与过门。单跑移动用例时从连接起应用该条件。响应测试不启用停传与带宽上限，报告保留实际中继配置和丢包／重复计数。[run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `input-response-speeds` 在同一局测试 0.6、1.3、2 三档移速的加速、松键与转向；离线 `bridge.prediction` 对照原版运动采样。多身体预测用 [state_multi_actor_prediction.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_multi_actor_prediction.lua) 检查双子、骸骨切换及魂石身体的生成／退场 |
| 移动预测与障碍碰撞 | [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `--case motion --latency-ms 40 --record-client --heap-check` 在同一组进程检查陶罐、坑洞、岩石变体、大便、机关及实体障碍的正面接触、绕行和退离，也检查打碎陶罐、填坑和获得飞行后的通行。加 `--no-client-movement-prediction` 可验证关闭预测后客机逐帧显示已确认位置。离线 `bridge.motion-intervals` 和 `bridge.prediction` 覆盖不同身体半径、滑动方向、连续确认和过门 |
| 鼠标与地址记忆 | [run_mouse_input.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_mouse_input.py)：指定 `--host`、`--client`、`--build`、`--output` 和独立 `--port`；真实鼠标步骤独占焦点。主客机分别点击并反向瞄准，检查原版四向泪弹、输入归属与松键；重启一对进程验证地址文件回填，第二轮同时用 Analog Stick 检查自由瞄准。两轮均保留双端画面和堆异常证据，结束恢复并核对隔离资料。离线对应 `presentation.connection-settings`、`bridge.challenge_menu`、`core.pointer-input`、`native.mouse-input`、UDP `net.render-inputs` 与 `net.floor-rejoin` |
| 五至八人联机 | [state_large_party.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_large_party.lua) 配合 [run_network_engine.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_network_engine.py)，每个额外客机指定一次 `--extra-client`。检查全部席位的移动和射击、主动道具归属、分房、换层、归队后的个人库存和 HUD。 |
| 客机重连 | [state_client_recovery.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_client_recovery.lua) 通过 `run_network_engine.py --frontend --menu-start` 复用一组进程，检查虚拟控制器延迟就绪、新局角色归属、客机单独传送进恶魔房后的主动重连、恢复失败后的手动重试、意外掉线恢复、菜单提示与离开；恢复后再验证投票重开及通关返回大厅的共同退出边界，不代替 Boss／结局路线验收。可在脚本前设置 `_IsaacLanRecoveryFixture = { roomFailure = true }` 注入连续三份房间视图恢复失败并检查手动重连。再设 `rejectLaunch = true` 可在重试时叠加一次开局失败。原生退出不重启进程。执行前用 `ProtectedLabs` 保护隔离资料，收尾后恢复并核对哈希 |
| 过门输入与预测 | [state_door_prediction.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_door_prediction.lua) 配合 `run_network_engine.py --frontend --menu-start --no-luadebug --virtual-input --latency-ms 40 --completion "PASS feedback observation complete" --native-record-both --heap-check`，指定隔离双端、输出目录与独立端口，由 `ProtectedLabs` 保护并恢复资料。同一组进程检查客机进入新房、返回驻留房间及主机单独过门；记录双端位置和客机权威目标，断言客机画面可见前没有隐形位移、恢复行走没有补跑积压输入。离线覆盖到达／取消淡入、延迟确认，以及原生半帧换房边界 |
| 过门等待计时 | [run_room_handoff.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_room_handoff.py)：指定 `--host`、`--client`、`--build`、`--output`、独立 `--port` 和单向 `--latency-ms`，可加 `--heap-check`。默认验证自动装载，单独计时可用 `--injected` 显式加载隔离测试构建。同一对受保护进程和连接中完成客机六次、主机两次普通走门，覆盖新加载房间与队友驻留房间，检查隐形位移与恢复速度；同时记录按下方向键到恢复移动和门口预览开始到恢复移动的耗时，分列等待权威状态、原生加载、状态应用、首帧等待、遮罩纯黑、完整淡入及恢复输入的时间。比较构建时保持夹具、种子和延迟一致；`--record` 用于单独核对双端画面，其计时不作为性能对比 |
| 特殊移动与幽灵落点 | [state_special_motion.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_special_motion.lua) 配合 `run_network_engine.py --frontend --menu-start --completion "LAN_NETWORK SPECIAL PASS movement and ghost arrival"`，使用独立端口、`--latency-ms 75 --heap-check --native-record-both`；同一组进程检查里骸骨静止／抱起／投掷、飞行越障、地下室，以及普通角色和死亡幽灵经 LTL 房间右侧入口的重复到达与换层清理。夹具使用固定种子并清除楼层诅咒；不代表全门位或诅咒路线覆盖。执行前后用 `ProtectedLabs` 保护并恢复资料 |
| 混乱诅咒走门 | [state_maze_routing.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_maze_routing.lua) 配合 `run_network_engine.py --frontend --menu-start --completion "LAN_NETWORK MAZE PASS"`，使用独立端口、`--latency-ms 75 --heap-check --native-record-both`。固定种子保留未清理的普通房间作为原生候选，终局房间的全队汇合按路线另行验收；以正常方向输入重复走门，检查原生随机落点、大房间子格归属、双端一致性、进入队友房间后的实体保留、幽灵随队及换层清理；不替换原生随机数或目的地选择。执行前后用 `ProtectedLabs` 保护并恢复资料 |
| EID、举袋与水流 | [run_client_scenes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_client_scenes.py)，需要完整举放检查时加 `--include-bag-transitions --record-view` |
| 道具与角色 | [run_item_issues.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_item_issues.py) 或 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的相关场景；按实际改动选择持有者、房间和生命周期条件。`--tm-triggers-only` 用固定错误道具检查随机事件的权威执行、重复库存与快照、同房／分房、移除、换层和保存／续玩 |
| TNT 与吞饰品 | `run_special_routes.py --case tnt-smelter --latency-ms 40 --heap-check --record`：同一组进程检查 TNT 爆炸及分房／双方离房后返回的渲染姿态，熔炉重复吞普通／金饰品、手持槽独立、玩家隔离及楼层重建。离线检查为 `bridge.smelted-trinkets`、`bridge.state-layers` 和 Windows `native.smelted-trinkets-repentance_plus`／`native.smelted-trinkets-repentance`，覆盖反复恢复、回退、幽灵及非法状态的原子拒绝 |
| 道具状态与 EID | [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `feedback-eid`、`feedback-puppy`、`feedback-flies`、`feedback-esau` 可复用同一组进程，分别检查分房道具说明与隐藏道具、喂养后的两种狂暴血狗跨房及换层、别西卜友方目标与后方敌人的命中表现、同一个小红罐的转交与库存切回。EID 用例必须通过 `--mod` 加载未修改的 EID；使用 `--heap-check --record --frame-ms 33` 保留双端短暂演出证据 |
| 反馈上传 | [run_feedback.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_feedback.py)：指定 `--host`、`--client`、`--output`，默认使用状态同步，加 `--lockstep` 使用帧同步。两种模式都可以加 `--heap-check`。主客机经聊天各提交一次反馈，由内置本地接收端核对请求头、zip 与清单、上一次启动日志、主客机身份、实际同步模式和协议号，并确认 `/c feedback` 不上传、连续提交受限。夹具通过 `run_network_engine.py --feedback-endpoint` 写入隔离配置，不连接正式服务器；离线对应 `core.feedback-*`、`diagnostics.crash-feedback`、`bridge.feedback` 与 `bridge.chat` |
| 楼层自动存档 | [state_floor_autosave.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_floor_autosave.lua) 使用同一对受保护隔离目录和原队伍。由空联机存档栏开局，双端出现 `FLOOR_CAPTURE_READY` 后中止所属房主，保留其楼层文件。重启双端并用同一夹具从大厅续玩，核对第二层、全队库存和检查点之后的道具，再检查同层换房及沙漏回退前后的楼层存档哈希。文件替换、写入中断和清理使用 `runtime.session-store` 离线验证。 |
| 客机房间与演出 | [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 可连续选择 `room-ambience`（水房、火堆的分房起停与灭火）、`split-render`（五胞胎、圣剑、命运之矛的分房归属及换层）、`mirror-route`（白火、原生镜子门、镜像方向、气泡及死神名册奖励）、`ambush-audio`（挑战战斗、结束与后来进入）、`mother-controls`／`mother-guest`／`mother-together`（三种入场方式、两阶段横穿房间、关闭聊天及控制冷却恢复）、`reconnect-motion`（重连后普通输入横穿房间）、`dice-floor`（原生踩踏、变暗与震动、再次入房不重播）、`room-followers`（跟班重复进入已有房间）、`chain-traps`（真实陵墓刺球锚点及锁链画面）、`secret-exit-doors`（正常走水层入口、汇合与返回门方向）。同一组进程复用连接；第三方组合通过 `--mod`、`--host-mod`、`--client-mod` 指定，资料由工具保护并恢复。`mirror-camera` 和 `room-entry` 分别检查大房间／镜面移动与已加载房间的返回入口；`client-room-entry` 检查客机通过 `StartRoomTransition`／`ChangeRoom` 返回常驻房间的入口，并跨层重复 |
| 联机挑战 | [run_lan_challenges.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_lan_challenges.py)：`--suite access`／`gameplay`／`hud` 分别检查资格、规则、2–4 人显示与普通会话恢复 |
| 幺幺幺九 | 忏悔＋使用 `run_network_engine.py --frontend --automatic --menu-start --virtual-input`，以 [state_vice_basement.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_vice_basement.lua) 为 `--script`，完成标记为 `LAN_NETWORK PASS crime mode lobby seeds`。同一大厅核对随机与指定种子、出生房手枪、分房后的持枪实体、换枪、弹药增减与通缉状态、跨层携带、宝箱层 ??? 的奖杯结算，以及回大厅后开启普通局。 死亡回归使用 [state_crime_coop_death.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_crime_coop_death.lua)，完成标记为 `LAN_NETWORK PASS crime coop deaths`。启用 `--native-record-both`，对照两端日志和画面，在同房客机阵亡、分房房主阵亡后确认幸存者保持正常，最后一人阵亡后确认全灭结算。 |
| 全队死亡结算 | [run_game_over.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_game_over.py)：指定 `--host`、`--client`、`--output`，可加 `--record --heap-check`；同一双端进程检查参孙魂石、狂怒与里参孙的最后存活者死亡、普通死亡对照、额外生命、结算停留和原版退出。离线对应 `net.ending-events` 与 `net.ending-liveness` |
| 动画跳过 | [run_animation_skip.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_animation_skip.py)：指定 `--host`、`--client`、`--build`、`--output`，可加 `--record --heap-check`；同一组主客机检查单独观看 Boss、多人同意、键盘 Space／Enter、手柄确认、换层目的地及控制恢复。离线对应 `bridge.animation-skip`、`bridge.lifecycle-messages`、`presentation.vote-progress`、`bridge.restart`、`core.intro-barrier` 和 `native.intro-completion` |
| 全队重开投票 | [run_restart.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_restart.py)：指定 `--host`、`--client`、`--output`，可加 `--record --heap-check`；同一双端进程连续检查结算确认、手柄组合键、键盘长按 R，交替由主客机发起，核对未全票不重开、连接／选角保留和旧背包清除。键盘检查独占前台焦点；离线对应 `bridge.restart` 与 `net.restart` |
| 通关返回选人 | [run_network_engine.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_network_engine.py) 配合 `--script tests/state_return_lobby.lua --completion "LAN_NETWORK RETURN_LOBBY PASS two endings" --frontend --menu-start --virtual-input`，指定隔离双端、输出目录和独立端口，可加 `--heap-check --native-record-both`；同一房间连续播放两次原生结局，检查自动显示选人页、重新准备、换角色和三次开局。此夹具直接请求结局，不计为 Boss／路线验收；离线对应 `net.return-lobby` 与 `bridge.challenge_menu` |
| 受伤移动与药丸归属 | [state_hurt_and_pills.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_hurt_and_pills.lua) 配合 `run_network_engine.py --frontend --menu-start --no-luadebug --virtual-input --latency-ms 40 --completion "PASS hurt movement and pill ownership" --native-record-both --heap-check`，指定隔离双端、输出目录与独立端口，由 `ProtectedLabs` 保护和恢复资料。复用同一组进程验证攻击蝇接触伤害、直接受伤期间的本机移动预测，以及重复速度下降、Bad Trip、I Found Pills、复古视野、麻痹、主机速度提升和分房大颗药丸；断言控制锁定、角色动作、提示文字和屏幕效果的归属，核对双端画面。离线对应 `bridge.motion-intervals` |
| 第三方 Mod | [state_mod_ui.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_mod_ui.lua)、[state_mod_integrations.lua](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_mod_integrations.lua)；`special-routes --case mod-integrations --case mod-integrations-dual` 复用同一对进程验证普通／双角色视图、GoodTrip 去重到达和 API 2 选定身体回执；用 `--mod`／`--client-mod`／`--host-mod` 选择实际安装组合 |
| 性能与资源 | [诊断参考](https://github.com/BMingSY/isaac-lan/blob/main/docs/diagnostics-and-resource-testing.md)：与其他实机分组分开运行，区分实际负载、采集／应用、传输与原生开销 |

## 道具效果专项

使用 [run_special_routes.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_special_routes.py) 的 `item-scope` 检查分房后的长子名分筛选与移除、清房二选一的生效房间，以及主客机看到的底座轮换。可与 `item-generation`、`flip-split`、`boss-reward-pickup` 共用一次启动，分别核对道具池与卡牌、另一面道具、合作 Boss 奖励。两版分别执行。

[`run_item_audit.py`](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_item_audit.py) 使用隔离主客机，逐项重新开局清除效果，复用组内进程。默认条件为主机同房、客机分房；药丸另覆盖普通和大颗形态。角色能力、概率生成、跨房／跨层／跨局奖励需要对应触发证据，不能仅凭成功获得道具或进程未崩溃判定兼容。

| 模式 | 检查范围 |
| --- | --- |
| `--mode effects` | 逐项效果、资源变化、真实输入与碰撞、持有者归属和双端同步；缺少断言或证据不能通过 |
| `--mode sweep` | 全清单获得／使用的基础流程；不能作为单独效果通过的证据 |
| `--mode mega` | 超级蘑菇使用、换房和结束恢复，覆盖四种持有者／房间条件 |
| `--mode stress` | 大量道具与弹幕压力，须单独执行且明确要求此范围 |

必填参数为 `--host`、`--client`、`--build`、`--output`；`--case` 选单项，`--context` 选持有者／房间条件，`--record` 留存画面，`--continue-after-failure` 在异常清理和资料恢复后另起进程继续。`--injected-bootstrap` 仅验收注入启动的玩法行为，不覆盖代理 DLL 自动加载和安装流程。

效果验收可按 `--shards N --shard 0` 至 `--shard N-1` 并行分片，各片使用相同选项和候选构建、独立主客机目录、`--port` 与输出目录。一个执行者统一调度，每片复用一对进程；根据 CPU 和 Windows 已提交内存余量控制并发数，不能只看空闲物理内存。真实键盘／焦点检查和压力测试仍独占执行。

逐帧证据保存在 `host-events.log` 与 `client-events.log`，游戏日志只记录用例边界和问题；报告按单个用例读取证据，保存结论与原始日志哈希，避免长批次汇总占用整批日志的内存。画面采集默认间隔 1000 ms；闪光等短暂效果可使用 `--record --frame-ms 33`，结合实际帧时间人工复核。

每轮冻结 DLL、生成夹具、配方和判定器；复测使用新输出目录。修正判定器后重审已有原始记录，应保留原判定、变更原因、前后哈希及新的审阅报告。触发前提不成立、夹具错误、缺少一端或退出未完成均保留为未通过，不直接归因于道具不兼容。更新 [`item_audit_findings.json`](https://github.com/BMingSY/isaac-lan/blob/main/tests/fixtures/item_audit_findings.json) 后用 `python tools/render_item_compatibility.py` 生成清单，`--check` 检查一致性；专项结果默认留在本地测试产物，用户明确要求入库时才写入 `docs/history/` 或 PR。

## 隔离执行与记录

高层工具使用 WSL 驱动 Windows 进程，主客机分别使用独立的隔离副本。示例中的 `ISAAC_GAME_DIRECTORY`、`ISAAC_HOST_LAB`、`ISAAC_CLIENT_LAB`、`ISAAC_RUN_OUTPUT` 和 `ISAAC_FFMPEG` 由运行者设置为游戏位置、两端副本、当轮输出和录像工具；每轮输出须使用新位置。首次创建两个副本：

```sh
python3 tools/prepare_lab.py --game "$ISAAC_GAME_DIRECTORY" \
  --build build-win32 --lab "$ISAAC_HOST_LAB"
python3 tools/prepare_lab.py --game "$ISAAC_GAME_DIRECTORY" \
  --build build-win32 --lab "$ISAAC_CLIENT_LAB"
```

准备工具不启动游戏，拒绝已有目标目录，写入 `.isaac-lan-lab` 标记并重定向存档。之后按清单运行：

```sh
python3 tools/validate_replica.py --cases gameplay normal \
  --output "$ISAAC_RUN_OUTPUT" --latency-ms 75 --ffmpeg "$ISAAC_FFMPEG"
```

示例的 `gameplay` 串联兼容的输入、复活、蓄力、沙漏与镜头场景，`normal` 使用菜单和正常手柄输入。它们是局部检查入口，不能替代按版本规模选定的基础、路线或 Boss 覆盖。

现有工具并未自动合并所有分组，执行前仍需安排进程复用。`--latency-ms 75` 为两个方向各附加 75 ms，不能等同所有公网／frp 情况；`--goodtrip` 可传入原样 Mod 目录。

独立分组须使用独立目录、存档、进程、端口和输出；延迟中继还占用相邻端口，例如两组选 30220／30230。前台键盘步骤顺序执行。

画面由隔离进程渲染缓冲区采集，遮挡窗口也可记录。按本轮范围对照双端的战斗、过门、Boss 阶段和换层画面；显示专项另检查镜头、身体／蓄力和演出归属。采样间隙和黑帧候选不能证明没有短暂闪屏。操作与录像归档见 [`tools/NORMAL_GAMEPLAY.md`](https://github.com/BMingSY/isaac-lan/blob/main/tools/NORMAL_GAMEPLAY.md)，性能和堆检查见[诊断参考](https://github.com/BMingSY/isaac-lan/blob/main/docs/diagnostics-and-resource-testing.md)。

[鲁多维科泪弹与激光环夹具](https://github.com/BMingSY/isaac-lan/blob/main/tests/state_ludovico_rooms.lua)使用 `run_special_routes.py --case ludovico-rooms --case room-followers --heap-check --record` 做定向回归。复用同一组主客机，让主机持有普通可控泪弹、客机持有硫磺火激光环，检查分房、双向汇合、重复进入、异房发起换层及移除两端道具后的清理。核对主客机各自房内的实体数量、归属和画面。

## 双开手动测试

在 WSL 中使用 [run_manual_dual.py](https://github.com/BMingSY/isaac-lan/blob/main/tools/run_manual_dual.py)。常用参数只有主客机角色与额外往返延迟：

```sh
python3 tools/run_manual_dual.py --characters 以撒 阿撒泻勒 --latency-ms 80
python3 tools/run_manual_dual.py --launch-only
python3 tools/run_manual_dual.py --status
python3 tools/run_manual_dual.py --stop
```

角色顺序为主机、客机，可用中文名、英文枚举名或数字 PlayerType；`--list-characters` 列出名称，实际可选角色以各端隔离存档为准。选择阿撒泻勒时，工具在备份后临时解锁该角色，收尾时恢复原隔离存档。默认双以撒、0 ms。此工具的 `--latency-ms 80` 表示两方向各增加 40 ms，与自动验收入口的单程参数不同；实际 Ping 还包括本机调度开销。

默认复用已有手动目录 `host-001`／`client-001`，启动前增量构建 `build-win32`、备份配置与存档，临时关闭自动验收夹具。其他位置用 `--host`、`--client`、`--build` 指定。工具只接受带 `.isaac-lan-lab` 标记且未运行的独立副本；首次准备见上节。已有第三方 Mod 的启用状态保留。

双端窗口左右排列，启用音乐并把零音量恢复为 20%；通过正常菜单按键进入第一存档，再自动联机、按所选角色开始随机种子的普通模式，确认实际角色后撤掉启动钩子，将控制交给用户。后台保留延迟中继，不产生移动或战斗输入。关闭两窗口后保存日志并恢复启动前的隔离资料，本次手测进度不覆盖原隔离存档。`--stop` 仅关闭本工具记录且身份匹配的进程，后台异常退出后也可用它尝试恢复。

只需启动两个窗口时使用 `--launch-only`：等待双端菜单出现后交回操作，不选择存档、解锁角色或自动联机开局，也不启用延迟中继；此模式的 `--latency-ms` 必须为 0。窗口排列、资料备份和关闭后的恢复与默认模式相同。

运行记录默认保存在 `test-runs/manual-dual/`；`--status`／`--stop` 默认选择最近一次成功启动，也可通过 `--session` 指定目录。仓库 skill 位于 [isaac-dual-test/SKILL.md](https://github.com/BMingSY/isaac-lan/blob/main/.agents/skills/isaac-dual-test/SKILL.md)。离线用例为 [test_manual_dual.py](https://github.com/BMingSY/isaac-lan/blob/main/tests/test_manual_dual.py)，覆盖角色解析、双端交接、重复启动、失败清理和资料恢复。

## 修改后的契约检查

| 改动 | 必须核对 |
| --- | --- |
| 输入 | 持有值与边沿、本机 UI 归属、过期输入释放 |
| 状态字段 | 采集／应用、原生值转换、类型界限、schema 与协议／指纹 |
| 房间／角色 | 上下文恢复、所有权、替换身份、后台房间表现 |
| 会话／楼层 | 准备屏障、事件先于新视图、重连位置、回退清理 |
| 表现 | 本机归属、原版多人栏位、连续转场画面 |

实机 runner 共用 [`lab_profile.py`](https://github.com/BMingSY/isaac-lan/blob/main/tools/lab_profile.py) 备份和恢复带归属标记的资料。恢复前确认进程已退出且备份哈希完整，恢复后逐文件核对；失败结果和原始证据保留在本轮测试产物中。发布验收摘要默认保存在本地测试产物，不随版本准备提交，也不单独提 PR 或合并；用户明确要求入库时才保存到 `docs/history/`。摘要记录候选及哈希、实际范围、逐项结果、未决问题、重启和恢复，不把过程或成绩追加进设计文档。
