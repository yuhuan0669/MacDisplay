# MacDisplay 项目交接文档

**最后更新**：2026-11-30  
**GitHub 仓库**：`git@github.com:yuhuan0669/MacDisplay.git`（当前代码基线 `f399791`）  
**本地工程目录**：`/Users/ben/MacDisplay`  
**Google Drive 同步目录**：`/Users/ben/aiws/gcloud/antigravity/daily/MacDisplay/`

---

## 1. 项目概述与硬件环境

MacDisplay 是一个基于 macOS 原生多媒体与网络框架（`CGVirtualDisplay` + `CGDisplayStream` + `VideoToolbox` + `Network.framework` + `AVFoundation`）的局域网无线副屏系统，将 27 寸 5K iMac 变成 MacBook 的 60 FPS 扩展副屏。

| 角色 | 设备 | 局域网 IP / 端口 | 源码 / 应用路径 |
| :--- | :--- | :--- | :--- |
| **Sender（发送端）** | MacBook（Apple Silicon） | `10.140.2.206:7892`（监听 + Bonjour `_macdisplay._tcp`） | `/Users/ben/MacDisplay` / `/Applications/MacDisplay Sender.app` |
| **Receiver（接收端）** | 2017 iMac 5K（Intel / AMD 核显/独显） | `10.140.2.50`（SSH: `it@10.140.2.50`） | `/Users/it/antigravity/MacDisplay` / `/Applications/MacDisplay Receiver.app` |

**物理显示器与布局**：
- MacBook 内建屏幕：`Display 1`，系统逻辑边界 `(0, 0, 1512, 982)`。
- 虚拟扩展屏：`CGVirtualDisplay`，分辨率 `2560×1440 @ 60Hz`（非 HiDPI，27寸 16:9 物理尺寸 `597×336 mm`），建议排布在 MacBook 右上方以匹配物理桌面摆放。
- iMac 侧以全屏窗口承载 `AVSampleBufferDisplayLayer`（当前窗口 `DisplaySize: 4096×2304` 缩放显示）。

---

## 2. 核心架构与模块说明

```
MacDisplay/
├── Package.swift                                      # SwiftPM 配置 (Swift 5.9, macOS 13+)
├── README.md                                          # 项目说明与快捷键文档
├── HANDOVER.md                                        # 本交接文档
├── scripts/
│   └── package_apps.sh                                # Release 编译、生成 .app、稳定 bundle-id 签名（保留 TCC 权限）
└── Sources/
    ├── Shared/
    │   └── Transport.swift                            # 协议常量、TCP 低延迟参数、CursorMessage、FramedConnection 封包/拆包
    ├── VirtualDisplayBridge/
    │   ├── include/VirtualDisplayBridge.h             # 虚拟显示器桥接头文件
    │   └── VirtualDisplayBridge.m                     # 动态加载私有 CGVirtualDisplay* 类并管理生命周期
    ├── Sender/
    │   └── main.swift                                 # CGDisplayStream 捕获、HEVC 硬编码 (26Mbps ZeroDelay)、菜单栏与控制浮窗
    └── Receiver/
        └── main.swift                                 # 直连+Bonjour 客户端、HEVC FormatDesc 解析、60Hz PTS 步进与渲染窗口
```

### 传输协议（`Sources/Shared/Transport.swift`）
每条消息格式：`[4 字节小端 payload 长度][1 字节消息类型][payload]`
- `MSG_CONFIG (0x01)`：`width(UInt32) + height(UInt32) + fps(UInt32)`（12 字节）
- `MSG_VIDEO (0x02)`：`sentTimeMs(UInt64 LE 毫秒时间戳) + AVCC/HVCC 格式 HEVC 帧数据`
- `MSG_FORMAT (0x03)`：`count(UInt8) + [len(UInt16 LE) + paramSetBytes]...`（HEVC VPS/SPS/PPS 参数集，在连接就绪及每个关键帧时广播）
- `MSG_CURSOR (0x04)` & `CursorMessage`：**协议已预留，当前未启用**（目前光标通过 `kCGDisplayStreamShowCursor` 直接嵌入视频帧）。
- `MSG_PING (0xFF)`：预留心跳类型。

---

## 3. 历史关键问题与已完成的修复

| 提交 / 阶段 | 问题现象 | 根本原因 | 解决方案 |
| :--- | :--- | :--- | :--- |
| `385ceb6` / `b9e1c4a` | 帧率低、采集有缓冲 | `CGDisplayStream` 默认队列深度 3 且帧间隔受限 | 设置 `kCGDisplayStreamQueueDepth: 1`、`kCGDisplayStreamMinimumFrameTime: 0.0`、HEVC 26Mbps ZeroDelay |
| `a26467e` | 鼠标严重瞬移、75% 帧被驱逐 | `DisplayImmediately=true` + `.invalid` PTS 导致 `FIQCA` 丢弃同 VSYNC 槽帧 | 移除 `DisplayImmediately`，改为未来 PTS 调度 |
| `2875774` / `77b919f` | 掉帧级联或突发全丢 | `nextPTS` 回退及 `maxLead=3` 直接 `return` 丢包破坏 P 帧链 | 取消暴力 `return` 丢包；由 `Receiver` 对接 `HostTimeClock` `controlTimebase` |
| `cfa829b` | Receiver 重连黑屏/收不到流 | 新连接建立时未收到 VPS/SPS/PPS | `NWConnection` 进入 `.ready` 及每个关键帧时主动重发 `MSG_FORMAT` |
| **`f399791`（当前）** | **71%~78% 丢帧、单帧滞留 416ms** | `hostClock + 20ms`（仅 `1ms` 单调保护）导致 burst 帧获得相同或过近 PTS，被 `FIQCA` 当重复帧丢弃 | 改为 **60Hz 对齐 PTS 步进**：`max(hostNow + 20ms, lastPTS + 1/60s)`，`dropped` 降至 **0~1 / 6s**，画面连续性恢复 60 FPS |

---

## 4. 当前已知问题与性能瓶颈（基于 2026-11-30 实测日志）

### 4.1 鼠标操作仍有明显延迟（核心待优化项）
虽然当前已做到 `dropped: 0`、`evicted: 0`、`>16ms late: 0` 且每帧稳定上屏 `16.669 ms`，但鼠标仍有明显滞后感。通过 2026-11-30 实测系统日志与链路指标定位到完整耗时分布：

1. **硬件与网络底座本身极快（总计仅 ~15ms）**：
   - Wi-Fi 连接：802.11ax 5GHz（Ch 149, 40MHz），Tx Rate `573 Mbps`，Signal/Noise `-50 / -97 dBm`。
   - 局域网 `ping 10.140.2.50`：RTT 均值 `9.2 ms`（最小 `6.6 ms`，最大 `18.2 ms`），单程网络传输约 `3~9 ms`。
   - iMac 硬件解码（`VMC`）：`mean 0.005 s`（5ms），`max 0.007~0.008 s`，`frames decoded: ~360/6s, dropped: 0`。

2. **真正导致 150ms~542ms 延迟的元凶：Receiver 端队列“棘轮漂移积压”**
   iMac `FigVideoQueue` 与 `FIQCA` 日志显示内部长期堆积 **4~26 帧**：
   - 轻载恢复期（`16:30:56`）：`iq unconsumed: 4`，`layer time: 693555.500` vs `max PTS: 693555.566` → **66 ms 队列滞后**。
   - 常规操作期（`16:29:56` ~ `16:30:02`）：`iq unconsumed: 11~13`，`sbuf queue: 9~13 frames`，`max PTS` 超前 `hostNow` **187~271 ms**。
   - 突发峰值期（`16:28:12`）：`sbuf queue contains 26 frames (0.433 sec)`，`max PTS: 693391.849` vs `Timebase: 693391.307` → 高达 **542 ms 队列滞后**，且 `VMC cfq empty: 0 times` 持续超过 30 秒无法排空。

   **根本触发链路**：
   - Wi-Fi / TCP 存在周期性 60~120ms 聚合突发现象（日志中反复可见 `enqueued at` 在 `5~6 ms` 内连续到达 4 帧，如 `.340/.341/.343/.345`）。
   - Sender 捕获帧率经常短时超过 iMac 的 `59.99 Hz` 物理刷新率（如 `16:28:06` 达 `373 帧 / 6s` = `62.2 FPS`）。
   - 当前 Receiver 的 `nextStep = lastPTS + 1/60s` 只要 `nextStep >= hostNow + 20ms` 就会一直往未来顺延，**有进无出（棘轮效应）**：一旦被 burst 推向未来 +200ms，只要 Sender 保持 ~60 FPS 推流，`lastPTS` 就永远无法回落到 `hostNow + 20ms`。

### 4.2 其它功能/体验限制
- **跨屏拖拽 Firefox 窗口失败**：macOS 15 环境下，手工将 Firefox 等个别应用窗口直接拖入 `CGVirtualDisplay` 时，鼠标可过屏但窗口卡在边缘过不去；通过 AppleScript 修改窗口位置可成功跨屏。推测与 macOS Spaces / 虚拟屏边缘判定有关，需进一步排查。
- **未使用的基础设施**：
  - `FramedConnection.isBusySending`（`Sources/Shared/Transport.swift`）已声明但 Sender 尚未接入背压控制。
  - `MSG_CURSOR`（`0x04`）协议已定义但尚未实现独立低延迟光标通道。
  - `Sender/main.swift` 硬编码捕获与控制逻辑，`Receiver/main.swift` 内直连目标 IP 硬编码为 `10.140.2.206:7892`（同时保留 Bonjour 兜底）。

---

## 5. 下一阶段优化路线图（按收益排序）

### P0（收益最大，预计将端到端延迟从 150~540ms 降至 ~20~30ms）
**重构 Receiver 解码渲染管线：`AVSampleBufferDisplayLayer` → `VTDecompressionSession` + `CVDisplayLink` + `CALayer (IOSurface)`**
- **做法**：
  1. 收到每一帧 `MSG_VIDEO` **全部送入 `VTDecompressionSession` 硬解**（保持 H.265 P 帧参考链完整，绝对不花屏、不触发 `FigVideoQueue` 异常）。
  2. 解码输出放入极浅槽位（仅保留最新 1 帧，或最多 2 帧），由 `CVDisplayLink` 在每次 iMac 60Hz VSYNC 时直接将最新的 `IOSurface` 零拷贝赋给 `CALayer.contents` 上屏。
  3. 当 Wi-Fi 突发到达 4~6 帧时，后端顺序解码完所有帧，**解码后自动覆盖丢弃过时的旧像素帧**，队列积压永久锁死在 `≤ 1 帧（≤ 16.6ms）`。

### P1（降低 20~60ms Wi-Fi 排队抖动）
**Sender 端接入 TCP 背压与关键帧平滑**
- 在 `FramedConnection` 统计 `pendingSends`（未触发 `.contentProcessed` 的在途帧数）；当 `pendingSends >= 2` 时，在 `CGDisplayStream` 回调入口（编码前）直接跳过捕获帧，避免在内核 TCP 缓冲区堆积过时画面。
- 将 `kVTCompressionPropertyKey_MaxKeyFrameInterval` 从 `60`（每秒 1 个大 I 帧脉冲）放宽至 `300`（局域网 TCP 无丢包），仅在重连/需要时强制关键帧，消除每秒一次的带宽尖峰。
- 评估将 `kCGDisplayStreamMinimumFrameTime` 从 `0.0` 调整为 `1.0 / 60.0`（或 Sender 侧做 60Hz 上限节流），避免 62 FPS 超发推高接收端堆积。

### P2（光标手感终极优化：将光标感知延迟降至 ~5ms）
**启用 `MSG_CURSOR (0x04)` 独立硬件光标通道**
- Sender 关闭 `kCGDisplayStreamShowCursor`，监听光标位置与样式并通过低延迟通道发送 10 字节 `CursorMessage`；Receiver 使用置顶透明 `CALayer` 瞬时渲染光标，绕开视频编解码与 VSYNC 队列。

### P3（体验修复与工程完善）
- 排查并修复 Firefox 等窗口无法手工拖拽跨入 `CGVirtualDisplay` 的问题（对比 Spaces 设置 `workspaces-auto-swoosh` 与虚拟屏坐标原点/重叠区域配置）。
- 移除硬编码 IP `10.140.2.206`（改为优先读取配置/最近连接记录 + Bonjour 自动发现）。

---

## 6. 日常开发、编译、部署与排障命令

### 本地（MacBook）编译打包与同步
```bash
cd /Users/ben/MacDisplay

# 仅编译测试
swift build

# 打包并签名（保留屏幕录制 TCC 权限）
./scripts/package_apps.sh

# 安装 Sender 到 /Applications 与桌面
./scripts/package_apps.sh --install-sender

# 同步工作区副本到 Google Drive（排除 .git 和 .build）
rsync -av --exclude '.git' --exclude '.build' /Users/ben/MacDisplay/ /Users/ben/aiws/gcloud/antigravity/daily/MacDisplay/
```

### 远程部署到 iMac（`10.140.2.50`）
> 注意：SSH 命令必须直接以 `ssh it@10.140.2.50` 开头。

```bash
# 拉取最新代码、编译打包并重启 Receiver
ssh it@10.140.2.50 "cd /Users/it/antigravity/MacDisplay && git pull && ./scripts/package_apps.sh && cp -R dist/'MacDisplay Receiver.app' /Applications/ && killall -9 'MacDisplay Receiver' 2>/dev/null; sleep 1 && open '/Applications/MacDisplay Receiver.app'"
```

### 实时性能诊断（检查是否掉帧 / 是否积压）
```bash
# 查看 iMac CoreMedia 解码与队列统计
ssh it@10.140.2.50 "/usr/bin/log show --predicate 'process == \"MacDisplay Receiver\"' --last 30s --style compact 2>/dev/null | grep -E 'piqca_gmstats_dump|FigVideoQueueGMStats|vmc2GMFigLogDumpStats'"
```
重点关注字段：
- `dropped` / `evicted` / `>16ms late`：正常应为 `0`。
- `sbuf queue contains X frames` / `iq unconsumed: X`：当前痛点所在，目前在 `4~26` 帧（`66ms~542ms`）波动，重构后目标为 `≤ 1` 帧。
- `decode: mean 0.005 s`：硬件解码耗时。
