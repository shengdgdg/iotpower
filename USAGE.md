# IOTPower macOS 使用指南

IOTPower for macOS 用于读取 IoT Power 仪表的电压和电流，计算功率并保存记录。0.72.0 提供适用于 macOS 13 及以上的 Apple Silicon 和 Intel 通用包。该发布包已在 Apple Silicon 上使用 CC 1.3.2 验证 USB 直连采集及 CSV 导出。各型号的验收进度见 [功能对齐清单](MACOS_PARITY_CHECKLIST.md#实机验证记录)。

## 安装

1. 下载并解压 [IOTPower-macOS.zip](https://raw.githubusercontent.com/shengdgdg/iotpower/v0.72.0/dist/IOTPower-macOS.zip)，将 `IOTPower.app` 拖入「应用程序」。图形界面和终端命令使用同一个应用包。
2. 如需校验下载，在 ZIP 所在目录放入 [SHA-256 校验文件](https://raw.githubusercontent.com/shengdgdg/iotpower/v0.72.0/dist/IOTPower-macOS.zip.sha256)，运行 `shasum -a 256 -c IOTPower-macOS.zip.sha256`。
3. 该安装包使用本地签名，尚未做 Apple 公证。如果 macOS 阻止首次打开，确认下载来源与文件后可在「系统设置 → 隐私与安全性」为这个 App 选择「仍要打开」。如果本机策略不允许，可以按文末从源码构建。[Apple 打开未公证 App 的说明](https://support.apple.com/zh-cn/102445)

## 图形界面

1. 用支持数据传输的线，将仪表的 **PC 口**连接到 Mac。要测被测设备的功耗，将被测设备的供电回路接入仪表的测量端。[IoT Power CC 接线说明](https://wiki.luatos.org/iotpower/cc/parts.html)
2. 打开 IOTPower，选择 **连接 → USB 设备…**，选中仪表后点 **开始采集**。V1 选择 **V1 串口…**，已有 TCP 采样源时选择 **TCP 设备…** 并输入地址和端口。
3. 波形显示电流、电压或功率。点 **暂停画面** 可回看，同时继续接收采样。拖选区间后点 **区间统计…** 查看均值、峰值和能量。点 **停止采集** 结束本次读取。
4. 从 **导出** 菜单保存 `.iotpl`、逐点 CSV、波形 PNG 或 PDF。磁盘缓存自动保存的记录可从 **历史** 打开。手头没有仪表时，可从 **帮助 → 快速入门** 打开演示记录。

只测功耗时可以直接开始采集。需要改变 CC 的供电条件时，在相连的充电器支持 PPS 且仪表已启用 PPS 的情况下，用 **仪表状态 → 输出设定** 调整电压、限流或输出开关。按设备和负载的规格选择设定值。[IoT Power CC 官方说明](https://wiki.luatos.org/iotpower/cc/index.html)

## 终端命令

将下列命令中的 `IOTPower.app` 路径改成实际安装位置。采集通过 USB 初始化后持续读数据，也支持兼容串口和 TCP 采样源。命令只采样和查询固件，不改变仪表输出设定。

```bash
iotpower="/Applications/IOTPower.app/Contents/MacOS/IOTPower"

"$iotpower" --cli list
"$iotpower" --cli capture
"$iotpower" --cli capture --seconds 5 --csv ./capture.csv
"$iotpower" --cli --help
```

- `list` 输出 USB 和串口仪表的 JSON 列表，包含 `id`、`name` 和 `transport`。USB ID 可能在重新接线后改变。
- `capture` 在只发现一台仪表时自动选择。如果发现多台，把 `list` 的实际 ID 传给 `--device`，例如 `--device usb:1:2`。TCP 使用 `--tcp 127.0.0.1:23365`，把地址和端口换成实际采样源。
- `--seconds` 从首次收到数据起计时，默认 3 秒，支持正的小数，最长 999 秒。返回的 `spanSeconds` 是首尾样本在采样时间轴上的间隔。
- `--csv` 保存带时间、电压、电流和功率的逐点记录，请指定一个新文件名。可以把生成的 CSV 拖入 App 查看波形。
- 采集摘要包含 `samples`、`droppedFrames`、`meanVoltageV`、`meanCurrentMA` 和 `meanPowerMW`。仪表返回版本时会附带 `firmware`。发生错误时命令返回非零退出码，有效采样仍会形成摘要，已请求的 CSV 也会保存。

同一台 USB 或串口仪表使用终端前，先在图形界面点 **停止采集**，释放设备连接。如果 `list` 返回 `[]`，先确认用数据线连接的是仪表的 PC 口，并在 Mac 的「系统信息 → USB」查看设备是否出现。

如果能列出设备，但采集报 `LIBUSB_ERROR_IO`，确认没有其他程序正在采集，重新连接仪表的 PC 口后再试。重新连接后先运行 `list`，再用当前的设备 ID 采集。

## 从源码构建

在装有 Xcode 和 macOS SDK 的 Mac 上构建。构建脚本下载并校验所需依赖。测试可直接从公开仓库运行。

```bash
git clone https://github.com/shengdgdg/iotpower.git
cd iotpower
./macOS/build.sh
./macOS/test.sh
./macOS/package.sh
```

本地构建产物位于 `dist/IOTPower.app`。打包命令在 `dist` 生成 `IOTPower-macOS.zip` 和配套 SHA-256 校验文件。更多功能见 [README](README.md)。
