# LANBOT 实现与约束

LANBOT 读取已有视图并合成正常移动和射击输入，主机继续决定伤害、拾取、传送和道具效果。命令与支持范围见[使用说明](https://github.com/BMingSY/isaac-lan/blob/main/docs/lanbot.md)。

## 模块与数据流

```mermaid
flowchart LR
    C[命令与生命周期] --> P[路线与目标]
    O[本机只读观察] --> P
    O --> B[战斗与避险]
    P --> B
    B --> I[合成输入]
    I --> N[既有预测和 LAN 输入链路]
```

| 模块 | 职责 |
| --- | --- |
| [lanbot.lua](https://github.com/BMingSY/isaac-lan/blob/main/src/bridge/lanbot.lua) | 命令、状态、调度、蓄力与输入清理 |
| [observe.lua](https://github.com/BMingSY/isaac-lan/blob/main/src/bridge/lanbot/observe.lua) | 本机角色、房间、敌人、地形和武器观察 |
| [planner.lua](https://github.com/BMingSY/isaac-lan/blob/main/src/bridge/lanbot/planner.lua)、[navigation.lua](https://github.com/BMingSY/isaac-lan/blob/main/src/bridge/lanbot/navigation.lua) | 连通图、目标、预算与有界 A* |
| [terrain.lua](https://github.com/BMingSY/isaac-lan/blob/main/src/bridge/lanbot/terrain.lua)、[hazards.lua](https://github.com/BMingSY/isaac-lan/blob/main/src/bridge/lanbot/hazards.lua) | 地形、周期机关和连续碰撞预测 |
| [combat.lua](https://github.com/BMingSY/isaac-lan/blob/main/src/bridge/lanbot/combat.lua) | 站位、短时轨迹评分、射击与受阻恢复 |
| [greed.lua](https://github.com/BMingSY/isaac-lan/blob/main/src/bridge/lanbot/greed.lua)、[items.lua](https://github.com/BMingSY/isaac-lan/blob/main/src/bridge/lanbot/items.lua) | 贪婪阶段、购物预算与道具分配 |
| [automation_input.h](https://github.com/BMingSY/isaac-lan/blob/main/src/core/automation_input.h) 与版本输入后端 | 输入来源、边沿、过期释放和预测共用 |

组件通过嵌入清单装配，使用既有输入协议，不依赖测试夹具或实验目录。

[托管输入](https://github.com/BMingSY/isaac-lan/blob/main/src/bridge/lanbot/takeover.lua) 在房主端为每个机器人和被托管的离线玩家分别建立观察器和决策状态，使用各自的房间视图。大厅添加的机器人使用 `follow`，普通对局的断线托管使用 `hold`。关闭断线托管或玩家归队后，对应的离线席位停止托管。会话结束时清理全部状态。

房主将两类托管输入合入同一模拟帧。帧同步客机重放确认帧中的输入。网络在线名单只包含真人。玩法可见的队伍包含大厅机器人，投票、连接和个人通关奖励按真人席位处理。

每个模拟帧按席位顺序为大厅机器人选择目标。同房内已选的敌人和射击位置会影响后续席位的评分，逼近的近身威胁仍有优先权。队友位置只影响候选动作的分值。记录随该帧的托管调用结束而释放，断线托管与个人自动输入不共享这些记录。

## 状态与观察

托管状态为 `off`／`running`／`paused`，目标模式与战斗风格独立。切换模式取消旧任务，退出、断线或整局身份变化重置状态。观察与缓存绑定整局、楼层、房间、维度和角色身份，换房或身体替换后重新建立。

客机以已接受快照中的权威坐标判断出口接触，避免显示预测被误认为真实到达。观察超过 250 ms、对象失效或决策异常时释放输入并等待或暂停，不使用失效原生指针。

## 规划与决策

| 阶段 | 策略与边界 |
| --- | --- |
| 探索 | 连通图来自访问记录、可见地图与门；大型房间入口归并，不读取未知房间内容 |
| 路线 | `run` 完成可达分支再选出口，`explore` 完成后等待，`hold` 不离房。失败边冷却不等于探索完成 |
| 跟随 | `follow` 清房后沿开放门图寻找队友。同房时用不同的追赶、停止距离避免频繁起停。多个大厅机器人在追赶或挤在一起时，按同房存活机器人的席位顺序分散到跟随目标周围。预定位置被挡时退回普通跟随 |
| 目标 | 房间／楼层变化确认到达；进门先离开门口。正前方受阻时检查两侧可通行的离门路线。资源、连接或对象变化使计划失效 |
| 可通行性 | 按角色半径、飞行、坑洞、网格和实体障碍检查完整轨迹；周期机关须有足够通过窗口 |
| 战斗 | 先排除不可通行轨迹，再按受伤风险、退路、射程、视线和目标进度评分；保留短期方向稳定性 |
| 避险 | 使用连续相对轨迹与惯性、观察年龄、输入延迟、减速尾段预测，覆盖已识别的敌人、弹幕、激光和爆炸 |
| 受阻恢复 | 重规划、切换输出位置或冷却目标；全部候选无效时报告等待，不直接改坐标或碰撞 |
| 贪婪 | 每层按 `fight → supply → loot → gather → leave` 推进，补给预算与完成状态保留到换层 |
| 道具分配 | 按收益、预算和已有数量选择可接收队友；稳定身份用于平分，目标消失、过期或世界重建清理预留 |

出口、商品和危险机关分别有接近权限；未选中的目标不会因路径经过而自动允许触碰。武器和危险模型是近似值，未知组合不保证最优走位。

战斗在进门避让后检查短期碰撞风险。危险临近时暂时中断寻路，保留射击并沿安全轨迹闪避。面对成群的接触伤害敌人时，按预测落点周围一格内的可通行方向数量评估退路，降低进入死角的倾向。生命较低时只考虑附近、路径安全、免费且可用的心。大厅机器人给基座、饰品和留给队友的心设置路径避让区域。免费回复心按同房角色的拾取能力、血量、真人优先级、距离和席位顺序分配。贪婪购物与道具分配跳过不主动领取道具的大厅机器人。敌人逼近、能否一击击杀和射线是否畅通都会影响目标优先级。持续无伤害时暂时降低原目标优先级，重新寻找射击位置。清房后按目标距离是否缩短识别原地往返，周期机关等待单独计时。

## 输入与执行预算

每个渲染帧最多决策一次，仅替换移动／射击动作，UI 与人工道具操作保留。网络采集和本机预测复用同一份合成输入，持有值与按下边沿分别管理。暂停、关闭或世界失效时释放输入；超过三帧未更新的输出归零，已经发出的输入不能撤回。

观察扫描、寻路展开、候选轨迹和预测长度均有上限。规划按事件或低频更新，实时避险不等待外部服务。测试方法与按需验收范围见[开发与测试](https://github.com/BMingSY/isaac-lan/blob/main/docs/development-and-testing.md)。
