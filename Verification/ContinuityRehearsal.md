# Sparkle 接续演练

仅用于单独的测试源码副本。先合入待验的宿主和交接桥代码，再创建实验目录。日版 6 原始宿主会因防休眠和暂存阻止安装，脚本保留此行为。不要用日用包或已发布的 DMG。以下命令均在测试源码根目录执行。

## 准备

沿用原脚本的本机 Developer ID、时间戳、临时 Ed25519 签名和锁定的 Sparkle 包。若副本没有 Config/Local.xcconfig，先在当前 shell 通过 BARSPACE_TEAM 指定已有团队。init 会在新实验目录创建独用的签名密钥，勿外发。无 --continuity 的实验不注入探针。

```sh
lab=$(Scripts/check-updates init --continuity)
Scripts/check-updates build "$lab" && Scripts/check-updates feeds "$lab"
printf '%s\n' bad > "$lab/current"
Scripts/check-updates serve "$lab" > "$lab/requests.log" 2>&1 &
server=$!
```

确认构建、签名及清单验签成功，并确认 requests.log 有 Serving 提示。仅监听 127.0.0.1。bad 使用 9 号稳定版原签名清单，传输 DMG 时只翻转第 0 字节最低位。无损成功演练可直接从 current 为 9 开始。

## 显式启动及人工确认

以下启动命令会在实验版创建真实的「熄屏运行，直到手动停止」断言。只在获准时运行一次。先开启独立测量，再执行命令。不要用应用名或正式标识启动。

```sh
open -n "$lab/Installed/BarSpace Lab.app" --args --continuity-rehearsal
```

仅已安装的 6 号宿主在收到参数并独占创建 started 后进行准备。私有命名板合成文字、PNG 和文件，固定文件并校验副本后删除合成原件。确认 before.json 的 intact 为 true，探针会调用应用「检查更新」的原入口。若准备失败查 error.json。不要清除 started 后重试，应重新建实验。

1. 在 Sparkle 窗口点安装并等待错误提示，关闭错误提示。核对 requests.log 同时有 `bad feed` 和 `bad dmg`。执行下列命令，须看到原 PID、原断言和签名错误核验通过。其他错误不计为签名失败。
2. 切换 current 后在同一个实验窗口的「关于」手动点「检查更新」，按 Sparkle 提示安装并重新启动。不要手开新版。待 9 号宿主生成 after.json 后再核验。

```sh
Scripts/check-updates verify-failure "$lab"
printf '%s\n' 9 > "$lab/current"
# 完成第二次界面操作，确认 requests.log 包含 9 的清单和 DMG
Scripts/check-updates verify-success "$lab"
cat "$lab"/power-*.jsonl
```

## 签名拒绝判据

`verify-failure` 需要同时满足以下三项。更换探针后要重建实验包并重启回环服务。旧实验缺少错误链或实际发送记录时保留原证据，不能用新脚本事后补判。

1. Sparkle 的错误链里有同域 3001，或顶层是 Sparkle 4005 且链中有明确的签名拒绝文案。探针同时检查单个和多个底层错误，逐项匹配描述、失败原因和恢复建议中的 Sparkle 中英文原文。最多检查 32 个不同错误，错误域只区分 Sparkle 与其他。abort.json 只记录错误类别、代码和布尔标记，不写错误正文、路径或 userInfo。仅有 4005、其他域的 3001、取消安装或笼统的验证失败均不够。若只有界面显示签名错误而回调缺少对应证据，自动核验保留失败。
2. 回环服务完整写出污染响应后，以 bad-response.json 保存该次发送起点的单调时钟纳秒和已发送字节的 SHA-256。核验要求起点处于 before 结束和 abort 开始之间。核对 9 号清单的标识、全局号、回环地址及长度，按原件翻转首字节最低位后必须和实发摘要一致。用实验公钥和清单中的 Ed25519 签名经 CryptoKit 独立检查原件通过、同样签名对实发内容无效。核验不用私钥，也不接触钥匙串。
3. 两个快照对应同一宿主 PID、同一断言 ID，状态完整且期间没有原断言的释放记录。安装成功路径另外运行 `verify-success`。

## 数据和电源观察

before.json、abort.json 和 after.json 应有 3 个唯一条目，最近复制依次为文件、文字，固定依次为文件、图片。逐项核对实际拖出内容、原文件缺失、手动系统防休眠及准备状态。新进程只读回，不重建夹具。核对 data/Preferences.json 仍保有 labEnvelope 与 labFuture。

power-进程号.jsonl 由临时副本中的 NativeAwakePower 写出，只读本进程持有的 IOPM token。beginNS 与 endNS 是 DispatchTime 的系统单调时钟纳秒区间。confirm 和 beforeRelease 记录实际查询结果，release 记录调用返回码，0 表示成功。两个 verify 命令只证明相应宿主快照内存在同 PID 的有效 PreventUserIdleSystemSleep。交接桥若复用该类，也有其独立 PID 的记录。若使用其他实现，要用独立测量。不可用行顺序、文件时间或两端快照推断中间无断档。

结束后从实验窗口停止防休眠、正常退出，核对相应 PID 已释放断言、桥已退出。执行 `kill "$server"` 关闭本次回环服务。保留必要证据后按项目约定清理本次隔离标识、临时登记和构建目录。
