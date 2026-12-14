# 腕上控制 iOS（WatchControliOS）

飞利浦会议手表（D10，Fw# 协议）的 iOS 蓝牙控制应用，功能移植自安卓版 [WatchControl](../WatchControl)（vssBLE 腕上控制 2.9）。使用原生 SwiftUI 和 CoreBluetooth，不依赖第三方库。

## 当前版本包含

- 设备：扫描、连接、协议握手、心跳、断线后退避重连（2/5/10/20/40 秒）、记住手表。
- 控制：电量、设备信息与数量上限、同步手机时间、查找手表、表盘列表与切换、手表应用列表、存储卡容量。
- 录音：按日期浏览手表上的 `/sdcard/records`，同步单段或全部到手机，播放 WAV，删除手表或本机上的录音。
- 本机录音库位于应用的「文稿/Recordings」目录，离线可用。

尚未移植：按日期合并录音、实时麦克风、AI 转写与翻译、通知转发、遥控拍照、手表 HTTP 代理、联系人、提醒与偏好设置、表盘和应用的安装卸载。

## 平台差异

- iOS 没有安卓的前台常驻服务。应用在前台时保持连接，退到后台会断开，回到前台后自动重连。
- Opus 原件可以同步保留，但本版不能直接播放；同名的 WAV 可以播放。
- 首次打开会请求蓝牙权限，拒绝后需要在系统设置中开启。

## 构建

工程结构与 LifeReminder 相同，由 GitHub Actions 在 macOS 上构建。

1. 推送到仓库的 `main` 分支（或手动触发工作流）。
2. 工作流先在 iOS 模拟器上运行协议单元测试，再用 Release 配置编译，产出未签名的 `WatchControliOS.ipa`，发布到 Releases。
3. 用 TrollStore 安装。

本地脚本（令牌放在 `tools/.gh_token`，不要提交）：

```powershell
python tools/publish.py <owner/repo> "提交说明"
python tools/poll.py <owner/repo>
```

这台 Windows 机器没有 Xcode，代码只能通过上述工作流验证。

## 代码结构

| 文件 | 对应安卓版 | 内容 |
| --- | --- | --- |
| `Model/Protocol.swift` | `Protocol.java`、`WatchFiles`/`WatchCommands` 的解析函数 | MCF 帧、CRC16、分片解码、参数编码、返回值解析、CRC32 |
| `Model/Ubjson.swift` | `Ubjson.java` | UBJSON 编解码 |
| `Model/Messages.swift` | `WatchMessages.java` | 手表消息分片重组与状态码 |
| `Model/Commands.swift` | `WatchCommands.java` | 发给手表的调用与消息包 |
| `Model/WatchLink.swift` | `BleWatch.java`、`MobileProxy.java` | CoreBluetooth 连接、握手、心跳、重连、读写队列、手机侧服务 |
| `Model/WatchFiles.swift` | `WatchFiles.java` | 目录、删除、分块下载与校验 |
| `Model/Recordings.swift` | `RecordingMerger.java` 的分组部分、`PhoneRecordings.java` | 录音分组、本机录音库、WAV 时长 |
| `Model/WatchController.swift` | `WatchPanel.java`、`PhilipsLink.java` | 功能入口、消息通道、播放 |
| `WatchControliOSTests/ProtocolTests.swift` | `WatchMessagesTest.java`、`PhilipsWireTest.java` | 协议向量与解析用例 |

## 验证范围

- 单元测试覆盖帧编码、CRC、分片重组、UBJSON、消息分片和返回值解析，向量来自协议文档和安卓版测试。
- 蓝牙连接、手表读写和录音同步还没有在真机上验证。
