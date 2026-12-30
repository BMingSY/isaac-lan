# Isaac LAN

简体中文 · [English](https://github.com/BMingSY/isaac-lan/blob/main/docs/i18n/README.en.md)

《以撒的结合》联机扩展，支持 Steam 好友邀请、公开房间和局域网直连。一次安装即可在 Windows 版 **忏悔 v1.7.9b.J835** 和 **忏悔＋ v1.9.7.22.J527** 中使用。[下载 Isaac LAN](https://github.com/BMingSY/isaac-lan/releases/latest)

## 功能

- 玩家可以在同一楼层分头探索和战斗，通过小地图找到队友并汇合。
- 联机时可以加载其他 Mod，使用原版多人界面。
- 显示网络延迟，支持断线重连。
- 变成幽灵后，在联机聊天输入 `/watch 2p` 可观战 2P，输入 `/watch off` 恢复自动跟随。

## 安装与更新

关闭游戏，解压安装包。

### Windows

运行 `Install.cmd`，选择游戏目录中的 `isaac-ng.exe`。

### Linux／Steam Deck（Proton）

使用 Proton 11.0-2 或更高版本。在解压后的安装包目录中运行以下命令，将路径换成游戏安装目录。

```sh
python3 install.py --game-directory "/path/to/The Binding of Isaac Rebirth"
```

在 Steam 的游戏属性中填写启动选项。

```text
WINEDLLOVERRIDES="winmm=n,b" %command%
```

## 创建与加入

所有玩家需使用相同的游戏版本和 Isaac LAN 构建。从 Steam 启动游戏，选择存档栏，打开主菜单第三项「联机模式（Online）」。忏悔＋的扩展菜单使用中文，其中「官方联机」通往游戏自带的多人模式。

### Steam 联机

- **邀请好友**　房主选择「Steam 联机 → 创建私人房间」，在大厅打开「Steam 房间 → 邀请 Steam 好友」。
- **公开房间**　房主在「Steam 房间」把可见性切换为「公开」。队友进入「Steam 联机 → 公开房间」，可按延迟上限、房间人数、同步模式和房间类型筛选。

### 局域网联机

打开「局域网联机」。房主确认端口（默认 UDP 29506），选择「创建房间」，把地址和端口发给队友。队友输入房主的 IPv4 地址、IPv6 地址或域名及端口，选择「加入房间」。忏悔在 Steam 联机不可用时会直接打开局域网页面。

### 开局与续玩

- **开始游戏**　房主可选择大厅中显示同步模式和规则的一行，打开[房间规则](https://github.com/BMingSY/isaac-lan/blob/main/docs/room-rules.md)并选择「规则预设」或逐项调整。全员选好角色并准备后，房主选择「开始游戏」。
- **继续上次联机**　原房主使用原存档栏和相同的联机方式建房。原队员到齐并准备后，房主选择「继续上次联机」，自动恢复上次的同步模式和房间规则。

新开可保存的联机对局前，扩展会备份当前存档栏上一份有效的联机进度。游戏主菜单的单人存档独立保留。[存档与重连常见问题](https://github.com/BMingSY/isaac-lan/blob/main/docs/faq.md)

## 卸载

关闭游戏后运行卸载命令。配置、联机存档和日志会保留。

- **Windows**　运行 `Uninstall.cmd`，选择游戏目录中的 `isaac-ng.exe`。
- **Linux／Steam Deck**　在安装命令末尾加上 `--mode Uninstall` 并运行，再移除上文为扩展设置的 Steam 启动选项。

## 配置与日志

在局域网或 Steam 建房页打开「设置 → 建房同步模式」，可为下次建房选择状态同步或帧同步。客机自动跟随房主。建房页和选角大厅的「设置」也可调整队友不透明度、移动预测、聊天和日志选项。

首次启动时，扩展会在游戏目录生成 `isaac-lan/config.ini`。已有配置会自动补齐缺项，保留原有设置。手动修改文件后请重启游戏。

```ini
; Isaac LAN：修改后重启游戏生效。
[network]
; 建房同步模式：state 状态同步，lockstep 帧同步。
sync_mode = state
; 客机输入发送频率：30 / 60，默认 60；各端可以不同。
; 30 减少输入流量，但可能多等一个渲染帧；主机模拟和本机显示频率不变。
input_hz = 60

[players]
; 其他玩家默认不透明度：0–100；0 完全透明，100 保留原本外观，仅影响本机画面。
others_opacity = 100
; 客机自己的移动预测：true 开启，false 只显示房主确认的位置。
movement_prediction = true

[logging]
; 日志与原版 log.txt 位于同一游戏数据目录，按启动和局次分目录保存。
; startup.log 记录启动和退出，runtime.log 记录局内事件。
; 历史日志可手动清理。
; 日志等级：DEBUG / INFO / WARN / ERROR，默认 INFO。
level = INFO

[diagnostics]
; 性能统计：true / false，默认 false；排查卡顿时可开启。
; 开启后在同一日志目录生成 performance.jsonl。
performance = false
; 性能统计采样间隔（毫秒）：100–60000，默认 1000。
sample_interval_ms = 1000

[chat]
; 联机控制台默认键码 192 对应美式键盘数字 1 左侧的波浪号（~）键。
; 改键请填十进制 Windows 虚拟键码，推荐 119（F8），也可用 118（F7）或 120（F9）。
toggle_key = 192
; 聊天背景不透明度：0–100，0 完全透明，100 不透明。
background_opacity = 70
; 自定义背景支持 PNG、JPG/JPEG 和 BMP。可使用绝对路径或相对 config.ini 的路径。
; 例如 backgrounds/chat.png。留空使用纯色。图片按框大小缩放并保留透明区域。
background_image =
; 纯色背景、边框／分隔线与通用界面文字颜色：六位 RGB 十六进制，不加 #。
background_color = 231B18
border_color = 79604C
text_color = E8DFCB
```

## 技术文档

[架构与开发文档](https://github.com/BMingSY/isaac-lan/tree/main/docs)

[第三方 API](https://github.com/BMingSY/isaac-lan/blob/main/docs/third-party-mod-integration.md)

## 源码构建

需要 CMake、Ninja、32 位 MinGW-w64，以及 Dear ImGui v1.92.6、MinHook v1.3.4 的源码。将 `ISAAC_IMGUI_SOURCE` 和 `ISAAC_MINHOOK_SOURCE` 设为对应依赖源码位置后，在仓库根目录执行以下命令。

```sh
for backend in repentance repentance_plus
do
  cmake -S . -B "build-$backend" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE=cmake/mingw-x86.cmake \
    -DCMAKE_BUILD_TYPE=Release -DISAAC_LAN_BACKEND="$backend" \
    -DIMGUI_SOURCE_DIR="$ISAAC_IMGUI_SOURCE" \
    -DMINHOOK_SOURCE_DIR="$ISAAC_MINHOOK_SOURCE"
  cmake --build "build-$backend" --target isaac_lan_probe isaac_lan_check
done
cmake --build build-repentance_plus --target isaac_lan_loader
python3 tools/build_package.py --build build-repentance --build build-repentance_plus --output dist/Isaac-LAN
```

## 问题与建议

在联机大厅或对局的聊天中输入 `/feedback 问题描述`。闪退后可重新启动游戏，进入联机大厅提交。提交成功后，游戏会显示反馈编号。上传失败时，游戏会显示本地反馈包的位置。

反馈包包含游戏和扩展版本、最近两次启动的联机日志、游戏的 `log.txt` 和扩展的 `config.ini`。有匹配的崩溃记录时，还会附上崩溃文本或异常摘要。日志上传到作者服务器，仅作者可见。路径中的 Windows 用户名会隐去。[反馈收集范围](https://github.com/BMingSY/isaac-lan/blob/main/docs/feedback.md)

在 GitHub 报告问题时，请写明游戏和扩展版本、你是房主还是客机、复现步骤和使用的 Mod，并附上已有的反馈编号或相关日志。[提交 Issue](https://github.com/BMingSY/isaac-lan/issues/new/choose)

## 贡献与许可

参与开发请参阅[贡献指南](https://github.com/BMingSY/isaac-lan/blob/main/CONTRIBUTING.md)。

禁止售卖本 Mod 或其修改版。详见[使用许可](https://github.com/BMingSY/isaac-lan/blob/main/LICENSE)。
