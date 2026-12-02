# 开鸿 / OpenHarmony 客户端

从开鸿设备查看并控制 Windows 桌面。客户端使用本仓库的 `nn1:` 配对码、NNP2 直连协议和 NNF2/NNF3 画面格式，适配键盘、鼠标与触屏。Windows 主机和中继沿用本仓库的实现。

## 构建

需要 DevEco Studio、OpenHarmony API 24 SDK（ArkTS、Native、Toolchains）、JDK 17 和 CMake/Ninja。工程目标和最低版本为 API 23，包含 `x86_64` 与 `arm64-v8a` 两个 ABI。

在 DevEco Studio 中打开 `ohos/`，选择 `default` 产品并构建 HAP。若已将 DevEco Studio 的 `ohpm`、`hvigorw` 和内置 Node/JDK 放入环境，在 `ohos/` 下也可执行：

```powershell
ohpm install --all
hvigorw --mode module -p product=default -p module=entry@default -p buildMode=debug assembleHap --no-daemon
```

命令行需要 DevEco Studio 能找到 OpenHarmony SDK，例如在本机 `local.properties` 中设置 `sdk.dir`。HAP 输出在 `entry/build/default/outputs/default/`。仓库不附带签名；安装前在 DevEco Studio 选择设备可用的调试签名。

## 连接

1. 运行同一版本仓库中的 Windows 主机。从主机启动终端复制 `nn1:` 配对码；也可在主机本机打开 `http://127.0.0.1:48080/pair`。
2. 在开鸿端粘贴配对码并连接。勾选保存后，配对数据会进入系统资产存储，下次打开可直接连接。可以更换主机、忘记配对，或编辑已保存的中继地址。
3. 画面出现后点击远程画面，将键盘焦点交给远程桌面。可使用鼠标移动、点击、拖动、滚动；需要输入中文时，可以通过「发文字」使用本地输入法。断开或失焦时客户端会尝试释放已按下的键和按钮。

客户端优先尝试 UDP P2P。局域网信令、公网 IPv6 候选和 IPv4 STUN 并行进行；跨网候选通过配对中继交换。客户端的 STUN 查询失败时，仍可尝试主机已公布的公网 IPv4 地址。候选地址回包后先试播，只有解码器输出可用的 H.264 画面才确认线路并启用控制。回包却没有画面时优先试其它有响应的 UDP 线路；直连失败后，依次尝试同一子网的 WebSocket 和配对中继的 WSS，显示 JPEG 全帧和增量补丁。

解码来不及时会等待新关键帧，避免继续处理积压画面。空闲时立即发送鼠标位置；忙时只保留最新位置，键和按钮的按下、释放仍按顺序发送。

跨网部署见 [自建中继](../docs/relay.md)。中继需要与 Windows 主机使用同一个令牌，HTTPS 证书需要受开鸿设备信任并与地址匹配。开鸿端没有内置公共中继；配置了中继却无法打洞时仍可走 WSS。局域网回退和 NNP2 直连继承本项目的传输协议，请在信任的环境使用并保护好配对码。

## 验证与范围

在仓库根目录运行下面两条命令。客户端测试使用模拟的 SDK 和 NNP2/NNF2/NNF3 报文，不需要连接主机，也不会注入本机输入。

```powershell
node --test ohos/tests/client.test.mjs  # Node.js 24+
python -m unittest discover -s tests
```

测试覆盖配对解析、STUN 事务和来源校验、分片乱序、XOR 恢复、NACK、关键帧恢复、IPv6 和 IPv4 候选切换、渲染首帧门控、输入坐标以及断开键鼠释放。验证跨网时，请让 Windows 和开鸿接入不同的互联网网络，观察「UDP P2P · IPv6」「UDP P2P · 跨网」或「HTTPS 中继」的实际线路，并验证画面、拖动、键盘和输入法。代码测试和打包不代表已经测得穿透率、画面延迟或键鼠延迟。

首版方向为 **开鸿端主控 Windows**。开鸿被控端、多显示器选择、音频、文件传输和剪贴板未纳入此版本。
