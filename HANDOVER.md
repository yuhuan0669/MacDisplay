# MacDisplay 项目交接文档

**最后更新**：2026-12-01  
**GitHub 仓库**：`git@github.com:yuhuan0669/MacDisplay.git`（已部署代理绕过 + 3.5s 断流自愈 + `P0 + P1 + P2`）  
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
        └── main.swift                                 # 直连+Bonjour 客户端、VTDecompressionSession 零积压硬解与 CALayer(IOSurface) 直出渲染
```

### 传输协议（`Sources/Shared/Transport.swift`）
每条消息格式：`[4 字节小端 payload 长度][1 字节消息类型][payload]`
- `MSG_CONFIG (0x01)`：`width(UInt32) + height(UInt32) + fps(UInt32)`（12 字节）
- `MSG_VIDEO (0x02)`：`sentTimeMs(UInt64 LE 毫秒时间戳) + AVCC/HVCC 格式 HEVC 帧数据`
- `MSG_FORMAT (0x03)`：`count(UInt8) + [len(UInt16 LE) + paramSetBytes]...`（HEVC VPS/SPS/PPS 参数集，在连接就绪及每个关键帧时广播）
- `MSG_CURSOR (0x04)`：`seq(UInt32) + visible(UInt8) + x(Float32) + y(Float32) + cursorId(UInt32)`（17 字节），通过独立 **UDP `7893`** 端口 125Hz+ 高频推送（避免视频帧队头阻塞），显示/隐藏状态切换同步经 TCP 兜底。
- `MSG_CURSOR_IMAGE (0x05)`：`cursorId(UInt32) + logicalSize(2×Float32) + hotSpot(2×Float32) + PNG`，仅当光标形状首次出现时通过 TCP 推送一次并缓存在两端。
- `MSG_PING (0xFF)`：Receiver UDP 端口注册与保活心跳（每 4 秒一次）。

---

## 3. 历史关键问题与已完成的修复

| 提交 / 阶段 | 问题现象 | 根本原因 | 解决方案 |
| :--- | :--- | :--- | :--- |
| `385ceb6` / `b9e1c4a` | 帧率低、采集有缓冲 | `CGDisplayStream` 默认队列深度 3 且帧间隔受限 | 设置 `kCGDisplayStreamQueueDepth: 1`、`kCGDisplayStreamMinimumFrameTime: 0.0`、HEVC 26Mbps ZeroDelay |
| `a26467e` | 鼠标严重瞬移、75% 帧被驱逐 | `DisplayImmediately=true` + `.invalid` PTS 导致 `FIQCA` 丢弃同 VSYNC 槽帧 | 移除 `DisplayImmediately`，改为未来 PTS 调度 |
| `2875774` / `77b919f` | 掉帧级联或突发全丢 | `nextPTS` 回退及 `maxLead=3` 直接 `return` 丢包破坏 P 帧链 | 取消暴力 `return` 丢包；由 `Receiver` 对接 `HostTimeClock` `controlTimebase` |
| `cfa829b` | Receiver 重连黑屏/收不到流 | 新连接建立时未收到 VPS/SPS/PPS | `NWConnection` 进入 `.ready` 及每个关键帧时主动重发 `MSG_FORMAT` |
| `f399791` | 71%~78% 丢帧、单帧滞留 416ms | `hostClock + 20ms` 导致 burst 帧 PTS 碰撞 | 改为 60Hz 对齐 PTS 步进，解决了丢帧但引入了队列棘轮积压 |
| **`d0ac810`** | 鼠标有明显拖尾延迟（`FigVideoQueue` 积压 4~26 帧 / 66~542ms） | `AVSampleBufferDisplayLayer` 未来 PTS 步进遇到 Wi-Fi 突发只进不退；Sender 无背压且每秒发大 I 帧 | **P0+P1 重构**：Receiver 改用 `VTDecompressionSession` 硬解 (`32BGRA IOSurface`) + `CALayer` 零积压直出；Sender 接入 `pendingVideoSends >= 2` 预编码背压与 `MaxKeyFrameInterval=300` |
| **`ebca0f0`** | 视频内嵌光标仍有 ~20–35ms 捕/编/解链路延迟 | 光标需等待屏幕合成、HEVC 编码、Wi-Fi 大帧队列与解码 | **P2 独立硬件光标通道**：新增 UDP `7893` 独立低延迟 `MSG_CURSOR` 通道（125Hz 采样+事件触发）与 `MSG_CURSOR_IMAGE` 系统指针形态/热点 PNG 缓存，Receiver 用置顶 `CALayer` 瞬时渲染，并在 Sender 菜单栏/面板提供一键开关 |
| **`8d465da`（当前）** | 重启/休眠后 iMac 投屏假死卡住 1~2 分钟 | iMac 系统代理（`127.0.0.1:7897` SOCKS5）未豁免 `10.0.0.0/8` 劫持了局域网 TCP；TFO 引发 `channel-flow` 2 秒超时；缺少断流看门狗 | 改用 `nw_connection_t` + `nw_parameters_set_prefer_no_proxy(true)` 并禁用 TFO 强制直连；Sender 每秒空闲心跳 + Receiver `3.5s` 看门狗自愈 + 同 IP UDP 句柄去重 |

---

## 4. 最新实测性能与已知限制（2026-11-30 部署验证）

### 4.1 实测性能指标（`ebca0f0` 上线后实测）
- **Sender 端**：稳定锁定 `59.8 ~ 60.3 FPS`，UDP `7893` 光标通道与背压跳过正常生效。
- **Receiver 端（`[Receiver Stats]`）**：
  - 视频通道：`10.140.2.206:7892` 稳定 **`60.0 FPS`**，硬件解码+转 BGRA 耗时 **`decodeMean = 3.29 ~ 3.55 ms`**，传输抖动 `transitJitter = ~1 ~ 3 ms`。
  - 光标通道：`UDP cursor channel ready -> 10.140.2.206:7893` 正常工作，跳过视频编码与解码，纯指针响应接近单程网络 + VSYNC 物理下限。

### 4.2 已知功能限制
- **拖窗口轻微超前（独立光标固有特性）**：开启独立硬件光标后，快速拖动窗口时指针会比窗口画面超前约 10~15ms；可在 Sender 菜单栏或控制面板取消勾选 `独立硬件光标` 一键切回视频内嵌光标。
- **跨屏拖拽 Firefox 窗口失败**：macOS 15 环境下，手工将 Firefox 等个别应用窗口直接拖入 `CGVirtualDisplay` 时，鼠标可过屏但窗口卡在边缘过不去；通过 AppleScript 修改窗口位置可成功跨屏。推测与 macOS Spaces / 虚拟屏边缘判定有关，需进一步排查。
- **硬编码直连地址**：`Receiver/main.swift` 内直连目标 IP 硬编码为 `10.140.2.206`（同时保留 Bonjour 兜底）。

---

## 5. 下一阶段可选优化路线

- **P3（体验修复与工程完善）**：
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

### 实时性能诊断（检查解码耗时、帧率与网络抖动）
```bash
# 查看 MacBook Sender 帧率与背压跳过情况
/usr/bin/log show --predicate 'process == "MacDisplay Sender"' --last 30s --style compact 2>/dev/null | grep "Sender FPS"

# 查看 iMac Receiver 解码与渲染直出统计
ssh it@10.140.2.50 "/usr/bin/log show --predicate 'process == \"MacDisplay Receiver\"' --last 30s --style compact 2>/dev/null | grep 'Receiver Stats'"
```
重点关注字段：
- `fps`：稳定应接近 `60.0`。
- `decodeMean` / `decodeMax`：iMac 硬解+转 BGRA IOSurface 耗时，实测正常在 `3.3ms / ~5ms`。
- `overwritten`：Wi-Fi 突发导致被最新帧直接覆盖的旧帧数（不再积压进队列）。
- `transitJitter`：相对动态基线的单帧传输抖动（正常 `0~5ms`）。
