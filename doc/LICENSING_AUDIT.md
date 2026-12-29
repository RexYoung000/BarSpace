# 上游版本与许可说明

## 0.1.4 (2) 每日版

镜像工具在构建时使用 [ds_store 1.3.4](https://github.com/dmgbuild/ds_store)（Copyright (c) 2014 Alastair Houghton）和 [mac_alias 2.2.4](https://github.com/dmgbuild/mac_alias)（Copyright (c) 2014 Alastair Houghton，Copyright (c) 2022 Russell Keith-Magee）。两者按 MIT 许可提供，均未随源码、应用或镜像分发。[安装背景](../design/Installer/Kitty.tiff)使用本项目的拼图猫。布局字段参考及分发边界见[来源说明](SOURCES_AND_DISTRIBUTION.md)。本次未改变应用内嵌第三方依赖或对应声明。

## 0.1.4 增量

世界时钟示例和插件执行器随本项目提供。执行器使用 macOS 的 JavaScriptCore。未新增第三方包，Sparkle 版本、锁定提交和许可声明沿用原版。

## 0.1.1 的直接依赖

主程序使用 Sparkle 2.11.1。工程依赖锁定到 7653e0fd5fedeac1951de8059ca891396f8b808c，SwiftPM 对照上游清单校验二进制包。框架与依赖的版权和许可原文见[第三方声明](../THIRD_PARTY_NOTICES.md)。下方的首次比对数据仅适用于当时的版本。

以下记录首次源码预览准备时对照的上游版本。数字为对照文本样本数，链接固定到对应的上游提交。核对的是实际用途与所列文件的来源，不能由此推断整套第三方软件可以随栏间分发。

| 项目与固定树 | 读取的引用与提交前缀 | 许可原文与 blob 前缀 | 样本 |
| --- | --- | --- | ---: |
| [Jarvis322/MacWake](https://github.com/Jarvis322/MacWake/tree/8289c54aca2a8641174f0dbba48b56df19abcb73) | `v1.83` · `8289c54aca2a` | [保留所有权利](https://github.com/Jarvis322/MacWake/blob/8289c54aca2a8641174f0dbba48b56df19abcb73/LICENSE) · `ab5fa8c42588` | 39 |
| [qzz0518/Dukou](https://github.com/qzz0518/Dukou/tree/d182d3740df1d1f67eae35ad255aad2011d89cc2) | `main` · `d182d3740df1` | [MIT](https://github.com/qzz0518/Dukou/blob/d182d3740df1d1f67eae35ad255aad2011d89cc2/LICENSE) · `001f913ee681` | 17 |
| [freestylefly/WeChatBridge](https://github.com/freestylefly/WeChatBridge/tree/b41a6f70aa2d38b5bc02948b46d7ba8aaf5944ac) | `main` · `b41a6f70aa2d` | [MIT](https://github.com/freestylefly/WeChatBridge/blob/b41a6f70aa2d38b5bc02948b46d7ba8aaf5944ac/LICENSE) · `001f913ee681` | 10 |
| [yetone/magpie](https://github.com/yetone/magpie/tree/2cf5f35ef09add4d86eb5d5bdf613897b12688be) | `v0.1.6651` · `2cf5f35ef09a` | [MIT](https://github.com/yetone/magpie/blob/2cf5f35ef09add4d86eb5d5bdf613897b12688be/LICENSE) · `f840b8d91494` | 5 |
| [exelban/stats](https://github.com/exelban/stats/tree/15584a028df8278ac7941f8afa215fb946d40d9a) | `master` · `15584a028df8` | [MIT](https://github.com/exelban/stats/blob/15584a028df8278ac7941f8afa215fb946d40d9a/LICENSE) · `8d52fad8031d` | 22 |
| [ldubs9/battery-limit-macos27](https://github.com/ldubs9/battery-limit-macos27/tree/7c413c3e9025c5cc4b4de920dc8834c947903894) | `main` · `7c413c3e9025` | [MIT](https://github.com/ldubs9/battery-limit-macos27/blob/7c413c3e9025c5cc4b4de920dc8834c947903894/LICENSE) · `891a852a0f9b` | 13 |
| [opensource-works/CleanMyScreen](https://github.com/opensource-works/CleanMyScreen/tree/05c9ea185091f51da873e91810efe5009c335780) | `main` · `05c9ea185091` | [MIT](https://github.com/opensource-works/CleanMyScreen/blob/05c9ea185091f51da873e91810efe5009c335780/LICENSE) · `f6cbcc598dfc` | 18 |
| [charlie0129/batt](https://github.com/charlie0129/batt/tree/f92b26475274a0261eab536737a51177041aaf50) | `v0.10.0` · `f92b26475274` | [GPL v2 文本](https://github.com/charlie0129/batt/blob/f92b26475274a0261eab536737a51177041aaf50/LICENSE) · `d511905c1647` | 16 |
| [x74353/Amphetamine](https://github.com/x74353/Amphetamine/tree/5405acc1e66af4d28ea3a54eb33d53260fa5c530) | `main` · `5405acc1e66a` | [GPL v3 文本](https://github.com/x74353/Amphetamine/blob/5405acc1e66af4d28ea3a54eb33d53260fa5c530/LICENSE) · `53d1f3d01864` | 1 |
| [jayden0903/LidOn](https://github.com/jayden0903/LidOn/tree/9059e5f389732bd7984b75a81514728b010f2c46) | `main` · `9059e5f38973` | [MIT](https://github.com/jayden0903/LidOn/blob/9059e5f389732bd7984b75a81514728b010f2c46/LICENSE) · `5e7d89613520` | 31 |
| [Aboudjem/Sleepless](https://github.com/Aboudjem/Sleepless/tree/2a690e50724ffc17440ef58e5e0c9f69c82452fa) | `main` · `2a690e50724f` | [MIT](https://github.com/Aboudjem/Sleepless/blob/2a690e50724ffc17440ef58e5e0c9f69c82452fa/LICENSE) · `c076de09a605` | 2 |

## 网络统计与后台服务

本版核对 11 个固定提交的文件对象，并将 137 份本地源码、配置与测试文件和 174 份上游文本逐行比对。补查 Stats 的 8 份网络模块和 Magpie 的 3 份用量页脚本。新增网络计量与后台服务未发现连续三行以上的实质性共用实现。发现的相同写法包括系统通知注册和常用布局。后台服务随项目编译，不附带其他项目的常驻程序。文本比对不能排除所有改写或未披露来源。

## 适用说明

### 传感器、充电与系统接口

- **Stats，按可能复用的数据表处理。** [上游 M5 表第 550–568 行](https://github.com/exelban/stats/blob/15584a028df8278ac7941f8afa215fb946d40d9a/Modules/Sensors/values.swift#L550-L568)的 18 个 `Tp0` 键，与[栏间读取器](../Modules/Sources/BarSpaceBridge/ReadOnlySensors.m#L42)拼接固定前缀后的键及次序一致。硬件标识的事实属性与表的选取、编排应分别评估。未见整段 Swift 读取器、命名或分组复制。保留 MIT、2019 根版权及 2020 传感器表、2021 SMC 文件头。已在[第三方声明](../THIRD_PARTY_NOTICES.md)保留版权及 MIT 授权正文。上游表还指向 VirtualSMC 的键资料，不能以 Stats 的许可概括该来源。
- 内容相同的两个文件是 [Stats 的 LaunchAtLogin 权限文件](https://github.com/exelban/stats/blob/15584a028df8278ac7941f8afa215fb946d40d9a/LaunchAtLogin/LaunchAtLogin.entitlements)与[无团队扩展权限](../Config/ShareStandalone.entitlements)。仅含标准 plist 外壳及一个 Apple 沙盒布尔开关，未发现启动组件或相应逻辑随之引入。
- **Battery Limit。** [上游](https://github.com/ldubs9/battery-limit-macos27/blob/7c413c3e9025c5cc4b4de920dc8834c947903894/src/PowerUIChargeLimit.m)与[栏间](../Modules/Sources/BarSpaceBridge/NativeCharge.m)使用同一私有类及一组 selector。上游用动态消息分发，栏间通过协议、签名校验、取值验证与回读处理。未见连续实现命中。保留 MIT 声明。商店构建应移除私有接口。
- **batt、Linux 与 SMC 资料。** batt 取充电及 SMC 相关 Go 文件对照，未见该守护程序、命令或写入实现。Linux [电源驱动](https://github.com/torvalds/linux/blob/master/drivers/power/supply/macsmc-power.c)的文件头为 GPL-2.0-only 或 MIT 双选，不能直接按整个 Linux 项目推定。此处只查字段及单位，未见驱动代码。其他字段与系统资料见[来源记录](SOURCES_AND_DISTRIBUTION.md)。无据不能将以上上游直接纳入本项目许可。
- **系统 libarchive。** [ArchiveIO](../Modules/Sources/ArchiveIO/ArchiveIO.c)手写所需 ABI 声明，实际加载系统 `/usr/lib/libarchive.2.dylib`。没有随附 libarchive 源码、开发头或库副本。若未来改为内置，按实际版本逐文件核对 [COPYING](https://github.com/libarchive/libarchive/blob/master/COPYING) 和各编解码依赖。声明与 SDK 允许接口另行核实。

### 分享、插件与输入过滤

- **渡口、微信流。** 对照各自的分享声明、导入、接收与文件剪贴板。两份 MIT 许可字节相同，均保留 qzz0518 署名。命中 plist 键、空预览生命周期和进程管道设置。二者声明最多 32 个文件；[栏间](../Config/Share.plist)为 200 并单列图片、影片与文本。[本地发布路径](../Modules/Sources/BarSpaceTransfer/ShareImport.swift#L206)含仅本机写入及代次复核，配套独立的[暂存与所有权检查](../Modules/Sources/BarSpaceTransfer/TransferStore.swift)。未见其 Sparkle 依赖或分发组件。保留共同许可，避免将两处同源代码误作独立原创证据。
- **Magpie。** 比对插件文档、内置登记代码及用量页的客户端、页面和语言资源。时段筛选参考其使用方式，界面由 SwiftUI 实现。栏间使用[编译期 Swift 清单](../Modules/Sources/BarSpaceCore/Plugins.swift)，无外部运行时。上游子目录另有授权，不随根 MIT 一并取得。
- **CleanMyScreen。** 相同片段主要是枚举标识与标题分派写法。输入过滤还存在共同的系统事件回调条件。[栏间驱动](../Modules/Sources/BarSpaceSystem/WipeDriver.swift)使用独立工作线程及心跳恢复。未发现复制整段事件处理。保留 MIT。
- **MacWake。** 只按公开交互对照，未取得商业或复制授权。39 份 Swift 对照中唯一连续命中是 [JumpRow](../App/Interface/Components.swift#L156) 的闭包声明、视图主体及按钮开头三行。其余长行主要是系统回调、布局和窗口参数，未发现足以据此认定移植的实现。禁止从该项目取用代码、图形、设计稿或二进制；相似交互的整体视觉仍须另行核查。
- **LidOn、Sleepless 与 Amphetamine。** 前两者的长行和启动代码属于常见生命周期、布局或 AppKit 启动流程。未发现移入特权助手。Amphetamine 所查仓库仅有说明、许可及素材等，样本为 README，不能推断其闭源实现或 PowerProtect 的权利。栏间的合盖短测没有纳入应用。

[第三方版权及授权声明](../THIRD_PARTY_NOTICES.md) · [来源与分发](SOURCES_AND_DISTRIBUTION.md)
