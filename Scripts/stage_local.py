"""Put the signed Release build in build/BarSpace.app with verification and rollback."""
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ARTIFACTS = ROOT / "build"
SOURCE = ROOT / ".build/Xcode/Build/Products/Release/BarSpace.app"
DESTINATION = ARTIFACTS / "BarSpace.app"
CACHE = ROOT / ".build/Xcode/Build/Products"
REGISTER = Path("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
MARKER = b"app.barspace.mac\n"


def entitlements(path: Path):
    encoded = subprocess.check_output(
        ["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(path)],
        stderr=subprocess.DEVNULL)
    return plistlib.loads(encoded) if encoded else {}


RUNNER_PROGRAM = "Contents/MacOS/BarSpacePluginRunner"
AGENT_PROGRAM = "Contents/MacOS/栏间网络统计"
PREVIOUS_PROGRAM = "Contents/MacOS/BarSpaceUsage"
AGENT_PATHS = (AGENT_PROGRAM, PREVIOUS_PROGRAM)


def check_runner(bundle: Path, previous=False):
    runner = bundle / RUNNER_PROGRAM
    if previous and not os.path.lexists(runner):
        return
    if runner.is_symlink() or not runner.is_file() or not os.access(runner, os.X_OK):
        raise ValueError("插件执行器缺失或无效")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R",
                    '=identifier "app.barspace.mac.pluginrunner"', str(runner)], check=True)
    rights = entitlements(runner)
    if rights != {"com.apple.security.app-sandbox": True}:
        raise ValueError("插件执行器必须只有沙盒权限")


def check_bundle(bundle: Path, *, signed=False, previous=False):
    if bundle.is_symlink() or not bundle.is_dir():
        raise ValueError("目标不是有效的栏间应用包")
    check_runner(bundle, previous)
    agent = bundle / AGENT_PROGRAM
    config = bundle / "Contents/Library/LaunchAgents/app.barspace.mac.usage.plist"
    if not previous or any(os.path.lexists(bundle / n) for n in AGENT_PATHS) or os.path.lexists(config):
        if config.is_symlink() or not config.is_file():
            raise ValueError("后台配置异常")
        with config.open("rb") as f, (ROOT / "Config" / config.name).open("rb") as source:
            actual, expected = plistlib.load(f), plistlib.load(source)
        if previous and actual.get("BundleProgram") == PREVIOUS_PROGRAM:
            expected["BundleProgram"] = PREVIOUS_PROGRAM
            agent = bundle / PREVIOUS_PROGRAM
        if actual != expected or actual.get("BundleProgram") != str(agent.relative_to(bundle)):
            raise ValueError("后台服务与配置不符")
        if not agent.is_file() or not os.access(agent, os.X_OK) or agent.is_symlink():
            raise ValueError("后台程序异常")
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(agent)], check=True)
        if signed:
            selected = subprocess.check_output(["/usr/bin/python3", "-B", str(ROOT / "Scripts/local_identity.py")],
                                               text=True).split()
            if len(selected) != 2 or not re.fullmatch(r"[A-F0-9]{40}", selected[1]):
                raise ValueError("无法核实后台服务证书")
            result = subprocess.run(["/usr/bin/codesign", "--verify", "-R", f'=certificate leaf = H"{selected[1]}"',
                                     str(agent)], capture_output=True)
            if result.returncode:
                raise ValueError("后台服务未使用本机指定签名")
            if not previous or (bundle / RUNNER_PROGRAM).exists():
                subprocess.run(["/usr/bin/codesign", "--verify", "-R", f'=certificate leaf = H"{selected[1]}"',
                                str(bundle / RUNNER_PROGRAM)], check=True)
    group = None
    for folder, identifier in [(bundle, "app.barspace.mac"),
                               (bundle / "Contents/PlugIns/BarSpaceShare.appex", "app.barspace.mac.share")]:
        with (folder / "Contents/Info.plist").open("rb") as handle:
            info = plistlib.load(handle)
        if info["CFBundleIdentifier"] != identifier:
            raise ValueError("检测到其他应用，已保留原件")
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", str(folder)], check=True)
        rights = entitlements(folder)
        declared = info.get("BarSpaceGroup", "")
        if folder == bundle:
            group = declared
            if info.get("LSUIElement") is not True:
                raise ValueError("宿主缺少菜单栏应用标记")
            if not (folder / "Contents/Resources/BarSpace.icns").is_file():
                raise ValueError("缺少应用图标")
            if len(list((folder / "Contents/PlugIns").glob("*.appex"))) != 1:
                raise ValueError("分享扩展数量不符合预期")
        else:
            extension = info.get("NSExtension", {})
            if not (info.get("CFBundleDisplayName") == "复制聊天压缩包"
                    and extension.get("NSExtensionPointIdentifier") == "com.apple.share-services"
                    and extension.get("NSExtensionPrincipalClass") == "BarSpaceShareController"):
                raise ValueError("共享入口声明不匹配")
            if rights.get("com.apple.security.app-sandbox") is not True:
                raise ValueError("分享扩展缺少 App Sandbox")
        if group != declared or (signed and not group):
            raise ValueError("宿主和扩展的共享组不匹配")
        if group:
            details = subprocess.run(["/usr/bin/codesign", "--display", "--verbose=2", str(folder)],
                                     text=True, capture_output=True, check=True)
            if ("TeamIdentifier=" + group.split(".")[0]) not in details.stderr.splitlines():
                raise ValueError("开发团队与共享组前缀不匹配")
        if group and not re.fullmatch(r"[A-Z0-9]{10}\.app\.barspace\.shared", group):
            raise ValueError("共享组格式异常")
        actual = rights.get("com.apple.security.application-groups", [])
        if actual != ([declared] if declared else []):
            raise ValueError("签名权限与声明的共享组不匹配")
        if any(rights.get("com.apple.security.network." + direction) for direction in ("client", "server")):
            raise ValueError("发现预期之外的网络权限声明")


def background_registered():
    target = f"gui/{os.getuid()}/app.barspace.mac.usage"
    status = subprocess.run(["/bin/launchctl", "print", target], capture_output=True)
    if status.returncode not in (0, 113):
        raise ValueError("无法核实后台服务，已保留原版")
    consent = Path.home() / "Library/Application Support/BarSpace/BackgroundUsage.enabled"
    return status.returncode == 0 or os.path.lexists(consent)


def in_use(bundle: Path):
    commands = {str(bundle / "Contents/MacOS/BarSpace"), str(bundle / RUNNER_PROGRAM),
                *(str(bundle / program) for program in AGENT_PATHS),
                str(bundle / "Contents/PlugIns/BarSpaceShare.appex/Contents/MacOS/BarSpaceShare")}
    listing = subprocess.check_output(["/bin/ps", "-axww", "-o", "comm="], text=True, errors="replace")
    paths = {line.strip() for line in listing.splitlines()}
    if not commands.isdisjoint(paths):
        return True
    # SMAppService may expose only BundleProgram in ps. Identify the actual
    # mapped executable before deciding which copy is active.
    for program in AGENT_PATHS:
        agent = bundle / program
        if program not in paths or not agent.is_file():
            continue
        opened = subprocess.run(["/usr/sbin/lsof", "-nP", "-t", str(agent)], capture_output=True)
        if opened.returncode != 1 or opened.stderr:
            return True
    return False


def preflight():
    """Verify before building, and once again immediately before replacing the app."""
    if ARTIFACTS.is_symlink():
        raise ValueError("试用目录是链接，未替换应用")
    marker = ARTIFACTS / ".barspace-local"
    if os.path.lexists(marker):
        if marker.is_symlink() or not marker.is_file() or marker.stat().st_size != len(MARKER) or marker.read_bytes() != MARKER:
            raise ValueError("本地构建标记异常，已保留原文件")
    if os.path.lexists(DESTINATION):
        if not marker.is_file():
            raise ValueError("目标缺少本地构建标记，已保留现有文件")
        check_bundle(DESTINATION, previous=True)
        if in_use(DESTINATION) or (any((DESTINATION / n).exists() for n in AGENT_PATHS) and background_registered()):
            raise ValueError("请先关闭网络后台统计、结束分享并退出栏间后再换版")
    if os.path.lexists(ARTIFACTS / ".BarSpace.rollback"):
        raise ValueError("发现未完成的试用版恢复点，请先核实 build/.BarSpace.rollback")


def registered_copies():
    result = subprocess.check_output(["/usr/bin/pluginkit", "-m", "-A", "-D", "-v", "-i",
                                      "app.barspace.mac.share"], text=True, errors="replace")
    return [line.rstrip() for line in result.splitlines()]


def registered(bundle: Path, records):
    path = str(bundle / "Contents/PlugIns/BarSpaceShare.appex")
    return any(line.endswith(path) and (line == path or line[-len(path)-1].isspace()) for line in records)


def retire_build_copies():
    """Xcode registers its generated .app. Remove only inactive, validated cache entries.
    Never enable/disable a system extension or touch another checkout's registration.
    """
    if not REGISTER.is_file():
        print("未找到 Launch Services 登记工具，请核对共享扩展位置。", file=sys.stderr)
        return
    records = registered_copies()
    for config in ("Debug", "Release"):
        product = CACHE / config / "BarSpace.app"
        if not registered(product, records):
            continue
        if product.resolve() != product or not product.is_dir() or in_use(product):
            print("已保留正在使用或无法核实的 " + config + " 缓存登记。", file=sys.stderr)
            continue
        check_bundle(product)
        subprocess.run([str(REGISTER), "-u", str(product)], check=True, capture_output=True)
        if registered(product, registered_copies()):
            print(config + " 仍有临时登记，请核对共享扩展位置。", file=sys.stderr)
        else:
            print("已清除本项目 " + config + " 的临时应用登记。")


def stage():
    require_group = "--standalone" not in sys.argv[1:]
    check_bundle(SOURCE, signed=require_group)
    preflight()
    ARTIFACTS.mkdir(exist_ok=True)
    # Store the previous build outside the temporary context until replacement is verified.
    recovery = ARTIFACTS / ".BarSpace.rollback"
    with tempfile.TemporaryDirectory(dir=ARTIFACTS, prefix=".stage-") as scratch:
        fresh = Path(scratch) / "BarSpace.app"
        previous = recovery
        subprocess.run(["/usr/bin/ditto", str(SOURCE), str(fresh)], check=True)
        check_bundle(fresh, signed=require_group)
        preflight()
        if DESTINATION.exists():
            DESTINATION.rename(previous)
        try:
            fresh.rename(DESTINATION)
            check_bundle(DESTINATION, signed=require_group)
            marker = ARTIFACTS / ".barspace-local"
            if not marker.exists():
                with marker.open("xb") as handle:
                    handle.write(MARKER)
        except BaseException:
            if DESTINATION.exists():
                DESTINATION.rename(fresh)
            if previous.exists():
                previous.rename(DESTINATION)
            raise
        if previous.exists():
            previous.rename(Path(scratch) / "previous.app")
    print("本机试用版", DESTINATION)


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["--preflight"]:
            preflight()
        elif sys.argv[1:] == ["--check"]:
            check_bundle(DESTINATION, signed=True)
            print("已核验试用版签名、应用组和嵌入的分享扩展。")
        elif all(arg in {"--development", "--standalone", "--release"} for arg in sys.argv[1:]):
            stage()
            try:
                retire_build_copies()
            except (OSError, ValueError, subprocess.CalledProcessError) as exc:
                print("试用版已就绪，未能核实临时登记。", type(exc).__name__, file=sys.stderr)
        else:
            raise ValueError("无法识别试用版构建参数")
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
