#!/usr/bin/env python3
"""Build from the committed tree. Only --publish makes a public release."""
import argparse
import base64
from email.utils import formatdate
import hashlib
from html import escape
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
REPO = "kerwin021/YaoChuang"
ACCOUNT = "app.yaochuang.desktop.releases"
URL = f"https://github.com/{REPO}/releases"
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def read(*args):
    return subprocess.check_output(args, text=True).strip()


def api(path, method="GET", **params):
    args = ["gh", "api", "--method", method, f"repos/{REPO}/{path}"]
    if params:
        args += ["--input", "-"]
    return json.loads(subprocess.check_output(args, input=json.dumps(params).encode() if params else None))


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def sign_release(tree, notes):
    app = tree / "dist/遥窗.app"
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require(info == plistlib.loads((tree / "Resources/Info.plist").read_bytes()), "Unexpected plist")
    require(info["SUFeedURL"] == URL + "/latest/download/appcast.xml", "Unexpected update URL")
    require(info["SURequireSignedFeed"] and info["SURequireFeedBundleIdentifier"]
            and info["SUVerifyUpdateBeforeExtraction"], "Required verification disabled")
    for file in app.rglob("*"):
        if file.is_file():
            data = file.read_bytes()
            require(os.fsencode(Path.home()) not in data, f"Home path in {file.name}")
            if "Sparkle.framework" not in file.parts:
                require(b"/Users/" not in data, f"Local build path in {file.name}")

    version = info["CFBundleShortVersionString"]
    out = tree / "dist/releases" / version
    tools, = (tree / ".build/artifacts").glob("*/Sparkle/bin")
    require(read(tools / "generate_keys", "--account", ACCOUNT, "-p") == info["SUPublicEDKey"],
            "The local Sparkle key does not match the application's public key")
    signer = [tools / "sign_update", "--account", ACCOUNT]
    archive = out / f"YaoChuang-{version}-macOS.zip"
    dmg = archive.with_suffix(".dmg")
    for file in (dmg, archive):
        signature = read(*signer, "-p", file)
        subprocess.run([*signer, "--verify", file, signature], check=True)
        if file == dmg:
            (out / "dmg.edSignature").write_text(signature + "\n")
        else:
            zip_signature = signature

    ET.register_namespace("sparkle", NS)
    sparkle = "{" + NS + "}"
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "遥窗"
    ET.SubElement(channel, sparkle + "bundleIdentifier").text = info["CFBundleIdentifier"]
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = "遥窗 " + version
    ET.SubElement(item, "pubDate").text = formatdate(usegmt=True)
    ET.SubElement(item, sparkle + "version").text = info["CFBundleVersion"]
    ET.SubElement(item, sparkle + "shortVersionString").text = version
    ET.SubElement(item, sparkle + "minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    ET.SubElement(item, "link").text = f"{URL}/tag/v{version}"
    bullets = [escape(line[2:]) for line in notes.splitlines() if line.startswith("- ")]
    require(bullets, "Add at least one release note bullet")
    ET.SubElement(item, "description").text = "<ul>" + "".join(f"<li>{s}</li>" for s in bullets) + "</ul>"
    ET.SubElement(item, "enclosure", {
        "url": f"{URL}/download/v{version}/{archive.name}", "length": str(archive.stat().st_size),
        "type": "application/octet-stream", sparkle + "edSignature": zip_signature,
    })
    feed = out / "appcast.xml"
    ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
    subprocess.run([*signer, feed], check=True)
    subprocess.run([*signer, "--verify", feed], check=True)
    return [archive, dmg, out / "dmg.edSignature", feed, out / "SHA256SUMS"]


def check_remote(commit, version, info):
    require(api("commits/main")["sha"] == commit, "Push the reviewed commit to main first")
    previous = api("releases/latest")["tag_name"]
    require(tuple(map(int, version.split("."))) > tuple(map(int, previous[1:].split("."))),
            "Version must be newer than the current release")
    old = api(f"contents/Resources/Info.plist?ref={previous}")
    old_info = plistlib.loads(base64.b64decode(old["content"]))
    require(int(info["CFBundleVersion"]) > int(old_info["CFBundleVersion"]), "Increment CFBundleVersion")
    if "SUPublicEDKey" in old_info:
        require(info["SUPublicEDKey"] == old_info["SUPublicEDKey"], "Unexpected signing key change")
    require(not api(f"git/matching-refs/tags/v{version}"), "Tag already exists")


def publish(commit, version, info, notes, assets):
    check_remote(commit, version, info)
    tag = "v" + version
    draft = api("releases", "POST", tag_name=tag, target_commitish=commit,
                name="遥窗 " + version, body=notes, draft=True, prerelease=False)
    print("Draft", draft["html_url"], flush=True)
    subprocess.run(["gh", "release", "upload", tag, "--repo", REPO, *assets], check=True)
    url = "releases/" + str(draft["id"])
    expected = {p.name: "sha256:" + hashlib.sha256(p.read_bytes()).hexdigest() for p in assets}
    uploaded = {a["name"]: a["digest"] for a in api(url)["assets"] if a["state"] == "uploaded"}
    require(expected == uploaded, "Upload verification failed. Release remains a draft.")
    published = api(url, "PATCH", draft=False, make_latest="true")
    print(published["html_url"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--publish", action="store_true", help="Publish the signed build to GitHub")
    args = parser.parse_args()
    os.chdir(ROOT)
    require(not read("git", "status", "--porcelain"), "Commit local changes first")
    commit = read("git", "rev-parse", "HEAD")
    info = plistlib.loads(Path("Resources/Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version), "Expected x.y.z")
    notes = (Path("Releases") / (version + ".md")).read_text()
    if args.publish:
        check_remote(commit, version, info)
    with tempfile.TemporaryDirectory(prefix="yaochuang.", dir="/private/tmp") as folder:
        tree = Path(folder)
        subprocess.run(["git", "archive", "--output", tree / "source.tar", commit], check=True)
        subprocess.run(["tar", "-xf", "source.tar"], cwd=tree, check=True)
        (tree / ".rdp").mkdir()
        for name in ("openssl.tar.gz", "freerdp.tar.gz"):
            cached = ROOT / ".rdp" / name
            if cached.is_file():  # build-rdp.sh checks both hashes before extracting.
                shutil.copyfile(cached, tree / ".rdp" / name)
        subprocess.run(["./Scripts/package.sh"], cwd=tree, check=True)
        assets = sign_release(tree, notes)
        dest = ROOT / "dist/releases" / version
        dest.mkdir(parents=True, exist_ok=True)
        for asset in assets:
            shutil.copyfile(asset, dest / asset.name)
        print("Signed and verified", dest, flush=True)
        if args.publish:
            publish(commit, version, info, notes, assets)


if __name__ == "__main__":
    main()
