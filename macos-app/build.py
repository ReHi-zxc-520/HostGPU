"""Build the standalone Apple Silicon HostGPU app using the installed macOS SDK."""
import hashlib
import io
import os
import plistlib
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent
PROJECT = ROOT.parent
APP = PROJECT / "dist" / "HostGPU.app"
BESZEL_ARCHIVE_URL = "https://github.com/henrygd/beszel/releases/download/v0.21.2/beszel_darwin_arm64.tar.gz"
BESZEL_ARCHIVE_SHA256 = "4c715c9f3d58c07f9675a7e6619dbf86ea1214e74e162473672f612064dff632"


def run(*args):
    subprocess.run([str(arg) for arg in args], cwd=ROOT, check=True)


def install_beszel(destination):
    archive_path = os.environ.get("HOSTGPU_BESZEL_ARCHIVE")
    if archive_path:
        content = Path(archive_path).expanduser().read_bytes()
    else:
        with urllib.request.urlopen(BESZEL_ARCHIVE_URL, timeout=60) as response:
            content = response.read()
    if hashlib.sha256(content).hexdigest() != BESZEL_ARCHIVE_SHA256:
        raise ValueError("Beszel archive checksum mismatch; expected the official v0.21.2 darwin_arm64 release.")
    with tarfile.open(fileobj=io.BytesIO(content), mode="r:gz") as archive:
        member = archive.getmember("beszel")
        if not member.isreg():
            raise ValueError("Beszel release is missing the regular executable file.")
        with archive.extractfile(member) as binary, destination.open("wb") as target:
            shutil.copyfileobj(binary, target)
    destination.chmod(0o755)


def build(temp):
    sdk = os.environ.get("HOSTGPU_SDK") or subprocess.check_output(
        ["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    sdk = Path(sdk).expanduser().resolve()
    if not sdk.is_dir():
        raise RuntimeError("Matching SDK not found. Set HOSTGPU_SDK to an installed SDK compatible with swiftc.")
    swift_flags = ["-swift-version", "5", "-sdk", sdk, "-target", "arm64-apple-macos14.0",
                   "-module-cache-path", temp / "module-cache", "-file-prefix-map", f"{ROOT}=."]
    macos = APP / "Contents/MacOS"
    resources = APP / "Contents/Resources"
    macos.mkdir(parents=True, exist_ok=True)
    resources.mkdir(parents=True, exist_ok=True)
    run("xcrun", "swiftc", *swift_flags, "-O", "Sources/MonitorCore.swift", "Sources/MonitorTheme.swift",
        "Sources/RemoteTasks.swift", "Sources/TasksWindow.swift", "Sources/main.swift",
        "-framework", "AppKit", "-framework", "WebKit", "-o", macos / "HostGPU")
    install_beszel(resources / "beszel")
    shutil.copy2(PROJECT / "third_party/Beszel-LICENSE.txt", resources / "Beszel-LICENSE.txt")
    shutil.copy2(ROOT / "Neon.css", resources / "Neon.css")
    shutil.copy2(ROOT / "TaskProtocol.ps1", resources / "TaskProtocol.ps1")
    shutil.copy2(ROOT / "GPUExample.py", resources / "GPUExample.py")
    shutil.copy2(ROOT / "CUDAQuickCheck.ps1", resources / "CUDAQuickCheck.ps1")
    run("xcrun", "swiftc", *swift_flags, "Icon.swift", "-framework", "AppKit", "-o", temp / "make-icon")
    run(temp / "make-icon", temp / "AppIcon.iconset")
    run("iconutil", "-c", "icns", temp / "AppIcon.iconset", "-o", resources / "AppIcon.icns")
    info = {
        "CFBundleExecutable": "HostGPU", "CFBundleIdentifier": "app.hostgpu.monitor",
        "CFBundleName": "HostGPU", "CFBundleDisplayName": "HostGPU 多主机监控",
        "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.2.2", "CFBundleVersion": "9",
        "CFBundleIconFile": "AppIcon", "LSMinimumSystemVersion": "14.0",
        "NSHighResolutionCapable": True, "NSSupportsAutomaticGraphicsSwitching": True,
        "NSLocalNetworkUsageDescription": "连接您添加的主机，读取 GPU 状态，并经 SSH 执行您提交的 Windows 任务。",
        "NSAppTransportSecurity": {"NSAllowsLocalNetworking": True},
        "NSHumanReadableCopyright": "HostGPU; includes Beszel v0.21.2, MIT License.",
    }
    (APP / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    run("codesign", "--force", "--sign", "-", "--identifier", "app.hostgpu.monitor.beszel", "--timestamp=none", resources / "beszel")
    run("codesign", "--force", "--sign", "-", "--timestamp=none", APP)
    run("codesign", "--verify", "--deep", "--strict", APP)
    print("Built and locally signed:", APP)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="hostgpu-build-") as temporary:
        build(Path(temporary))
