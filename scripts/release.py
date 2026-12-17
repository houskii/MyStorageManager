#!/usr/bin/env python3
"""Build a signed local GitHub Release asset set. No network publication or key provisioning."""
import argparse
import base64
from datetime import datetime, timezone
from email.utils import format_datetime
import hashlib
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / ".build/artifacts/sparkle/Sparkle/bin"
REPO = "https://github.com/houskii/MyStorageManager"
FEED = REPO + "/releases/latest/download/appcast.xml"
BUNDLE = "app.mystoragemanager.MyStorageManager"
ACCOUNT = BUNDLE + ".updates"
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SP = "{" + NS + "}"
ET.register_namespace("sparkle", NS)


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def check_key():
    key = (ROOT / "Config/UpdatePublicKey.txt").read_text().strip()
    # -p is lookup only, never invoke the generation or import modes.
    existing = output(TOOLS / "generate_keys", "--account", ACCOUNT, "-p")
    if len(base64.b64decode(key, validate=True)) != 32 or existing != key:
        raise ValueError("Sparkle 公钥与发布账户不匹配")
    return key


def check_version(version, build, previous=None):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or build < 1:
        raise ValueError("需要三段数字版本和正整数构建号")
    if previous is None:
        return
    enclosures = ET.fromstring(previous).findall("./channel/item/enclosure")
    if not enclosures:
        raise ValueError("上次发布的更新索引缺少安装包")
    for item in enclosures:
        if build <= int(item.attrib[SP + "version"]):
            raise ValueError("构建号必须递增")
        old = item.attrib[SP + "shortVersionString"]
        if tuple(map(int, version.split("."))) <= tuple(map(int, old.split("."))):
            raise ValueError("版本号必须递增，不能复用发布标签")


def inspect_app(app, version, build, key):
    contents = app / "Contents"
    cli = contents / "Resources/bin/msm"
    framework = contents / "Frameworks/Sparkle.framework"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    expected = dict(CFBundleIdentifier=BUNDLE, CFBundleVersion=str(build),
                    CFBundleShortVersionString=version, LSMinimumSystemVersion="14.0",
                    SUFeedURL=FEED, SUPublicEDKey=key, SURequireSignedFeed=True,
                    SUVerifyUpdateBeforeExtraction=True, SUAllowsAutomaticUpdates=False,
                    SUEnableAutomaticChecks=True, SUScheduledCheckInterval=86400)
    for name, value in expected.items():
        if info.get(name) != value:
            raise ValueError(f"应用配置不匹配：{name}")
    if (contents / "Resources/SKILL.md").read_bytes() != (ROOT / "skills/msm/SKILL.md").read_bytes():
        raise ValueError("Skill 与源码不一致")
    run("codesign", "--verify", "--deep", "--strict", app)
    run("codesign", "--verify", "--strict", cli)
    for binary in [contents / "MacOS/MyStorageManager", cli]:
        run("lipo", binary, "-verify_arch", "arm64")
    for target in (app, cli, framework):
        details = subprocess.check_output(["codesign", "-dvv", target], stderr=subprocess.STDOUT, text=True)
        if "Authority=" not in details or "adhoc" in details:
            raise ValueError(f"发布需要证书签名：{target.name}")
    return info


def bundle_files(app):
    # Frameworks expose the same files under several symlinks. Compare the
    # links themselves, and read each regular file exactly once.
    result = {}
    for path in app.rglob("*"):
        name = path.relative_to(app)
        if path.is_symlink():
            result[name] = os.readlink(path)
        elif path.is_file():
            result[name] = hashlib.sha256(path.read_bytes()).digest()
    return result


def package_dmg(app, dmg, work):
    stage = work / "stage"
    stage.mkdir()
    run("ditto", app, stage / app.name)
    (stage / "Applications").symlink_to("/Applications")
    # Disk arbitration can briefly keep an image busy after creation.
    for attempt in range(3):
        try:
            run("hdiutil", "create", "-ov", "-fs", "HFS+", "-volname", "MyStorageManager",
                "-srcfolder", stage, "-format", "UDZO", dmg)
            run("hdiutil", "verify", dmg)
            break
        except subprocess.CalledProcessError:
            if attempt == 2:
                raise
            time.sleep(2 ** attempt)
    mount = work / "volume"
    mount.mkdir()
    run("hdiutil", "attach", "-readonly", "-quiet", "-nobrowse", "-noautoopen", "-mountpoint", mount, dmg)
    try:
        packaged = mount / app.name
        run("codesign", "--verify", "--deep", "--strict", packaged)
        run("codesign", "--verify", "--strict", packaged / "Contents/Resources/bin/msm")
        if bundle_files(app) != bundle_files(packaged):
            raise ValueError("DMG 内应用与构建产物不一致")
    finally:
        run("hdiutil", "detach", "-quiet", mount)


def appcast(info, notes, dmg, signature):
    if len(base64.b64decode(signature, validate=True)) != 64:
        raise ValueError("安装包签名无效")
    version = info["CFBundleShortVersionString"]
    root = ET.Element("rss", version="2.0")
    channel = ET.SubElement(root, "channel")
    ET.SubElement(channel, "title").text = "MyStorageManager"
    ET.SubElement(channel, "link").text = REPO + "/releases"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"MyStorageManager {version}"
    ET.SubElement(item, "link").text = f"{REPO}/releases/tag/v{version}"
    ET.SubElement(item, "pubDate").text = format_datetime(datetime.now(timezone.utc))
    ET.SubElement(item, "description", {SP + "format": "plain-text"}).text = notes
    ET.SubElement(item, SP + "minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    ET.SubElement(item, "enclosure", {
        "url": f"{REPO}/releases/download/v{version}/{dmg.name}",
        "length": str(dmg.stat().st_size), "type": "application/octet-stream",
        SP + "version": info["CFBundleVersion"], SP + "shortVersionString": version,
        SP + "edSignature": signature, SP + "os": "macos",
    })
    ET.indent(root)
    xml = ET.tostring(root, encoding="utf-8", xml_declaration=True)
    ET.fromstring(xml)
    return xml


def make_installer(version, dmg):
    digest = hashlib.sha256(dmg.read_bytes()).hexdigest()
    script = dmg.parent / "install.sh"
    template = (ROOT / "scripts/install.sh").read_text()
    script.write_text(template.replace("@VERSION@", version).replace("@SHA256@", digest))
    script.chmod(0o755)
    run("/bin/bash", "-n", script)
    return script


def prepare(args):
    check_version(args.version, args.build)
    notes = args.notes.read_text().strip()
    if not notes:
        raise ValueError("需要非空更新说明")
    dest = ROOT / "dist" / f"v{args.version}"
    if dest.exists():
        raise ValueError(f"请先移走已有产物：{dest}")
    if not (TOOLS / "generate_keys").exists():
        run("swift", "package", "resolve", cwd=ROOT)
    key = check_key()
    signer = [TOOLS / "sign_update", "--account", ACCOUNT]
    if args.previous:
        run(*signer, "--verify", args.previous)
        check_version(args.version, args.build, args.previous.read_bytes())
    dest.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        work = Path(tmp)
        env = dict(os.environ, MSM_HOME=str(work / "test-home"), MSM_DIST_DIR=tmp,
                   MSM_BUILD_CONFIGURATION="release", MSM_VERSION=args.version,
                   MSM_BUILD_NUMBER=str(args.build), MSM_RELEASE="1")
        run(ROOT / "scripts/build_app.sh", env=env)
        app = work / "MyStorageManager.app"
        info = inspect_app(app, args.version, args.build, key)
        assets = work / "assets"
        assets.mkdir()
        dmg = assets / f"MyStorageManager-{args.version}-arm64.dmg"
        package_dmg(app, dmg, work)
        signature = output(*signer, "-p", dmg)
        run(*signer, "--verify", dmg, signature)
        feed = assets / "appcast.xml"
        feed.write_bytes(appcast(info, notes, dmg, signature))
        run(*signer, feed)
        run(*signer, "--verify", feed)
        installer = make_installer(args.version, dmg)
        (assets / "SHA256SUMS").write_text("".join(
            f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in (dmg, feed, installer)))
        run("shasum", "-a", "256", "-c", "SHA256SUMS", cwd=assets)
        assets.rename(dest)
    print(f"请将 {dest} 下的四个文件原样上传至 {REPO} 的最新正式版 v{args.version}。")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("build", type=int)
    parser.add_argument("--notes", type=Path, required=True, help="UTF-8 plain text")
    baseline = parser.add_mutually_exclusive_group(required=True)
    baseline.add_argument("--first", action="store_true", help="First public release only")
    baseline.add_argument("--previous", type=Path, help="Previous release's signed appcast.xml")
    try:
        prepare(parser.parse_args())
    except (OSError, ValueError, KeyError, ET.ParseError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"未生成发布包：{error}\n")
