# HostGPU

从 Mac 查看多台 Windows 或 Linux 主机的 GPU 状态，也可以通过 SSH 向 Windows 提交 PowerShell 命令或 Python 脚本，查看实时日志、退出码，并停止所选任务。

**[下载 HostGPU for Mac（Apple Silicon）](https://github.com/ReHi-zxc-520/HostGPU/releases/latest/download/HostGPU-macOS-arm64.zip)** · [版本与校验值](https://github.com/ReHi-zxc-520/HostGPU/releases/latest)

## 安装

1. 在 Apple Silicon Mac 上下载 ZIP，系统要求为 macOS 14 或更高版本。
2. 解压，将 `HostGPU.app` 拖入“应用程序”并打开。发布包使用 ad-hoc 签名，尚未经过 Apple Developer ID 公证，macOS 可能会提示无法验证开发者。
3. 首次打开会创建本机面板并自动登录。主机列表初始为空，可按下方步骤添加自己的设备。

面板只监听本机 `127.0.0.1:8090`。能够访问这个本机地址的进程也能使用面板的自动登录。数据保存在当前用户的 `~/Library/Application Support/HostGPU/`。

## 接入监控

在主机总览点 **添加系统**，填写目标机的可达 IP 或域名和采集端口（默认 45876）。按面板提示，在对应设备安装 Beszel Agent 并配置自己的配对信息。点开设备即可查看可用的 GPU、显存、温度等指标；具体指标由目标机、驱动和采集端决定。[采集端安装说明](https://beszel.dev/guide/agent-installation) · [Windows x64 采集端 v0.21.2](https://github.com/henrygd/beszel/releases/download/v0.21.2/beszel-agent_windows_amd64.zip)

## 在 Windows GPU 上运行任务

1. 在目标机启用 Windows OpenSSH Server 和密钥登录，确认 Mac 能通过该账户连接。跨局域网可填写已有 VPN 上的可达地址。
2. 在 HostGPU 点 **远程任务 → 新增主机**，填写地址、Windows 用户名和 SSH 端口（默认 22），选择私钥并保存。点 **验证主机指纹**，与目标机的 ED25519 指纹核对，随后点 **检测 SSH / GPU**。
3. 要试算一次，选择 **CUDA 快速验证（仅需驱动）→ 运行任务**。它在 64 位 Windows 的 NVIDIA GPU 上计算 0 到 15 的平方，并在日志中显示显卡型号和校验结果。
4. 要运行自己的项目，填写远端工作目录和命令，或点 **附加本地 .py** 提交单个脚本（最多 5 MB）。Python、项目依赖和数据需提前准备在目标机上。命令以所选 SSH 账户的权限执行。

任务执行期间请保持 Mac 上的 App 和 SSH 连接。关闭任务窗口后可以继续运行；退出 App 或网络中断可能中止远端计算。重新连接后可选中原任务并刷新状态。完整日志在 Windows 的 `%LOCALAPPDATA%\HostGPU\jobs\<任务 ID>\`。

## 从源码构建

在 Apple Silicon Mac 上准备 Xcode Command Line Tools 和 Python 3，然后在仓库根目录运行：

```sh
python3 macos-app/build.py
```

产物位于 `dist/HostGPU.app`。构建脚本会获取并校验官方 Beszel v0.21.2。离线构建可用 `HOSTGPU_BESZEL_ARCHIVE` 指向已下载的 `beszel_darwin_arm64.tar.gz`；需要指定兼容的 macOS SDK 时可设置 `HOSTGPU_SDK`。

HostGPU 的监控后端使用 Beszel v0.21.2，界面主题和 Windows 任务窗口随 App 提供。[Beszel 项目](https://github.com/henrygd/beszel) · [Beszel 的 MIT 许可证](third_party/Beszel-LICENSE.txt)
