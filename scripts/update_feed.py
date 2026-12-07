#!/usr/bin/env python3
"""Reconcile the public static software-update index on the `updates` branch.

`reconcile --dry-run` only reads sources and prints the difference; `reconcile`
additionally writes blob/tree/commit and updates `refs/heads/updates` with
`force: false`. Writing is allowed only in GitHub-hosted Actions. The contract
is docs/build-release.md, section "软件更新静态索引（v1）".
"""
import argparse
import base64
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import urllib.error
import urllib.parse

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release_bundle  # noqa: E402  (sibling script, same fixed release rules)


REPOSITORY = "SakuraLoveSmile/KaneoPilot"
BRANCH = "updates"
FILE_PATH = "channels.json"
RAW_URL = "https://raw.githubusercontent.com/%s/%s/%s" % (REPOSITORY, BRANCH, FILE_PATH)
SCHEMA_VERSION = 1
MAX_INDEX = 512 * 1024
MAX_MANIFEST = 2 * 1024 * 1024
MAX_PACKAGE = 1024 * 1024 * 1024
MAX_BODY = 16384
MAX_NUMBER = 2 ** 63 - 1
PAGE = 100
HEX40 = re.compile(r"[0-9a-f]{40}")
HEX64 = re.compile(r"[0-9a-f]{64}")
GENERATED_AT = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")

PREFIX = "/repos/" + REPOSITORY
BRANCH_GET = PREFIX + "/git/ref/heads/" + BRANCH
BRANCH_WRITE = PREFIX + "/git/refs/heads/" + BRANCH


class FeedError(ValueError):
    """A contract violation: fail without writing the ref."""


class RefConflict(RuntimeError):
    """The branch moved between reading it and updating it."""


def utc_now(moment=None):
    """RFC3339 UTC seconds; `moment` exists so tests never wait on a clock."""
    moment = moment if moment is not None else datetime.datetime.now(datetime.timezone.utc)
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=datetime.timezone.utc)
    return moment.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _require(condition, message):
    if not condition:
        raise FeedError(message)


def _text(value, what):
    _require(isinstance(value, str), what + " 必须是字符串")
    return value


def _positive(value, what, limit=MAX_NUMBER):
    _require(isinstance(value, int) and not isinstance(value, bool), what + " 必须是整数")
    _require(0 < value <= limit, what + " 必须是正整数且不溢出")
    return value


def page_url(tag):
    return "https://github.com/%s/releases/tag/%s" % (REPOSITORY, tag)


def asset_url(tag, name):
    return "https://github.com/%s/releases/download/%s/%s" % (REPOSITORY, tag, name)


def asset_names(tag):
    """The four fixed names every release asset set derives from its tag."""
    version = tag[1:]
    return ("KaneoPilot-%s-android.apk" % version,
            "KaneoPilot-%s-macos-arm64.dmg" % version,
            "manifest.json", "SHA256SUMS")


def validate_entry(entry, channel):
    _require(isinstance(entry, dict), channel + " 通道条目必须是对象")
    source = entry.get("source_sha")
    _require(isinstance(source, str) and HEX40.fullmatch(source), channel + " 的 source_sha 必须是 40 位小写十六进制")
    _positive(entry.get("build_number"), channel + " 的 build_number")
    manifest_sha = entry.get("manifest_sha256")
    _require(isinstance(manifest_sha, str) and HEX64.fullmatch(manifest_sha),
             channel + " 的 manifest_sha256 必须是 64 位小写十六进制")
    release = entry.get("release")
    _require(isinstance(release, dict), channel + " 的 release 必须是对象")
    tag = release.get("tag_name")
    pattern = release_bundle.STABLE_TAG if channel == "stable" else release_bundle.DEV_TAG
    _require(isinstance(tag, str) and pattern.fullmatch(tag), channel + " 通道的标签不合规")
    _require(release.get("html_url") == page_url(tag), channel + " 的发布页 URL 不符合固定规则")
    _require(release.get("draft") is False, channel + " 的 release 不能是 draft")
    _require(release.get("prerelease") is (channel == "dev"), channel + " 的预发布标志与通道不一致")
    body = release.get("body")
    _require(isinstance(body, str), channel + " 的 release.body 必须是字符串")
    _require(len(body.encode("utf-8")) <= MAX_BODY, channel + " 的 release.body 超过 16384 UTF-8 字节")
    assets = release.get("assets")
    _require(isinstance(assets, list) and len(assets) == 4, channel + " 必须恰含四个资产")
    names = []
    for item in assets:
        _require(isinstance(item, dict), channel + " 的资产必须是对象")
        name = _text(item.get("name"), channel + " 的资产名")
        names.append(name)
        _require(item.get("browser_download_url") == asset_url(tag, name),
                 channel + " 的资产 URL 必须由标签按固定规则推导")
        _positive(item.get("size"), channel + " 的资产大小 " + name)
    _require(sorted(names) == sorted(asset_names(tag)), channel + " 的资产集合必须是固定四个名称且不重复")
    return entry


def validate_feed(document):
    """The v1 index contract. Unknown fields are ignored; an unknown schema is not."""
    _require(isinstance(document, dict), "更新索引必须是 JSON 对象")
    version = document.get("schema_version")
    # A JSON 1.0 parses as float; == 1 would accept it. Require a real non-bool integer.
    if not isinstance(version, int) or isinstance(version, bool) or version != SCHEMA_VERSION:
        raise FeedError("不支持的更新索引格式: schema_version=%r" % (version,))
    _require(document.get("repository") == REPOSITORY, "更新索引的 repository 必须是 " + REPOSITORY)
    generated = document.get("generated_at")
    _require(isinstance(generated, str) and GENERATED_AT.fullmatch(generated),
             "generated_at 必须是 UTC RFC3339 时间")
    try:
        datetime.datetime.strptime(generated, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        raise FeedError("generated_at 必须是有效的 UTC RFC3339 时间") from None
    channels = document.get("channels")
    _require(isinstance(channels, dict) and set(channels) == {"stable", "dev"},
             "channels 必须恰含 stable 与 dev")
    usable = False
    for channel in ("stable", "dev"):
        entry = channels[channel]
        if entry is not None:
            validate_entry(entry, channel)
            usable = True
    _require(usable, "stable 与 dev 不能同时为 null")
    return document


def _clip_body(text):
    _require(isinstance(text, str), "release.body 必须是字符串")
    encoded = text.encode("utf-8")
    if len(encoded) <= MAX_BODY:
        return text
    return encoded[:MAX_BODY].decode("utf-8", "ignore")


def _assert_bytes(raw, size, label):
    _require(isinstance(raw, (bytes, bytearray)), label + " 内容无效")
    _require(len(raw) == size, label + " 实际大小与声明不符")
    return bytes(raw)


def _asset(api, path, label, limit):
    raw = api.request("GET", path, binary=True)
    _require(isinstance(raw, (bytes, bytearray)), label + " 缺失")
    if len(raw) > limit:
        raise FeedError(label + " 超过大小限制")
    return bytes(raw)


def _release_assets(api, release):
    """Every page of one release's assets, by unique name."""
    release_id = release.get("id")
    _require(isinstance(release_id, int) and not isinstance(release_id, bool),
             "Release 缺少可用的数字 id")
    path = PREFIX + "/releases/" + str(release_id) + "/assets?per_page=100&page="
    items = []
    page = 1
    while True:
        chunk = api.request("GET", path + str(page))
        _require(isinstance(chunk, list), "资产列表响应无效")
        items.extend(chunk)
        if len(chunk) < PAGE:
            break
        page += 1
    by_name = {}
    for asset in items:
        _require(isinstance(asset, dict), "资产条目无效")
        name = _text(asset.get("name"), "资产名称")
        _require(name not in by_name, "资产名称重复: " + name)
        by_name[name] = asset
    return by_name


def _manifest(api, assets, tag, channel):
    manifest = assets.get("manifest.json")
    _require(manifest is not None, tag + " 缺少 manifest.json 资产")
    size = _positive(manifest.get("size"), tag + " 的 manifest.json 大小")
    _require(size <= MAX_MANIFEST, tag + " 的 manifest.json 超过 2 MiB")
    asset_id = manifest.get("id")
    _require(isinstance(asset_id, int) and not isinstance(asset_id, bool), tag + " 的 manifest.json 缺少 id")
    raw = _asset(api, PREFIX + "/releases/assets/" + str(asset_id), tag + " 的 manifest.json", MAX_MANIFEST)
    _assert_bytes(raw, size, tag + " 的 manifest.json")
    try:
        document = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        raise FeedError(tag + " 的 manifest.json 不是有效 UTF-8 JSON") from None
    _require(isinstance(document, dict), tag + " 的 manifest.json 必须是对象")
    version = tag[1:]
    _require(document.get("version") == version and document.get("tag") == tag,
             tag + " 的 manifest 版本与标签不一致")
    source = document.get("source_sha")
    _require(isinstance(source, str) and HEX40.fullmatch(source),
             tag + " 的 manifest source_sha 必须是 40 位小写十六进制")
    build = _positive(document.get("build_number"), tag + " 的 manifest build_number")
    if channel == "dev":
        match = release_bundle.DEV_TAG.fullmatch(tag)
        _require(int(match.group(4)) == build, tag + " 的构建号必须等于标签中的 B")
        _require(document.get("channel") == "dev", tag + " 的清单必须 channel=dev")
        _require(document.get("branch") == "dev", tag + " 的清单必须 branch=dev")
        _require(document.get("base_version") == version.split("-", 1)[0], tag + " 的清单 base_version 不符")
    else:
        # Stable manifests keep their exact historical shape: no `channel` key.
        _require("channel" not in document, tag + " 的正式版清单不应携带 channel")
    artifacts = document.get("artifacts")
    _require(isinstance(artifacts, list), tag + " 的清单缺少 artifacts")
    packages = {}
    platforms = []
    for artifact in artifacts:
        _require(isinstance(artifact, dict), tag + " 的清单条目无效")
        platform = artifact.get("platform")
        _require(platform in ("android", "macos") and platform not in platforms,
                 tag + " 的清单平台必须唯一且为 android/macos")
        platforms.append(platform)
        suffix = "android.apk" if platform == "android" else "macos-arm64.dmg"
        name = "KaneoPilot-%s-%s" % (version, suffix)
        _require(artifact.get("name") == name, tag + " 的清单资产名必须由标签推导")
        _require(artifact.get("version") == version, tag + " 的清单资产版本不符")
        _require(artifact.get("source_sha") == source, tag + " 的清单资产源码不符")
        _require(artifact.get("build_number") == build, tag + " 的清单资产构建号不符")
        size = _positive(artifact.get("size"), tag + " 的包大小 " + name, MAX_PACKAGE)
        sha = artifact.get("sha256")
        _require(isinstance(sha, str) and HEX64.fullmatch(sha), tag + " 的包 sha256 不合规")
        signature = artifact.get("signature_sha256")
        _require(isinstance(signature, str) and HEX64.fullmatch(signature), tag + " 的签名指纹不合规")
        expected_type = "certificate-sha256" if platform == "android" else "codedirectory-sha256"
        _require(artifact.get("signature_type") == expected_type, tag + " 的签名类型不符")
        architectures = artifact.get("architectures")
        _require(isinstance(architectures, list) and architectures
                 and all(isinstance(item, str) and item for item in architectures),
                 tag + " 的架构列表无效")
        if platform == "macos":
            _require(architectures == release_bundle.MACOS_ARCHITECTURES,
                     tag + " 的 macOS 架构必须恰为 arm64")
        packages[name] = {"sha256": sha, "size": size}
    _require(sorted(platforms) == ["android", "macos"], tag + " 的清单必须恰含两个平台")
    return {"source_sha": source, "build_number": build, "packages": packages}, raw


def _checksums(api, assets, tag):
    sums = assets.get("SHA256SUMS")
    _require(sums is not None, tag + " 缺少 SHA256SUMS 资产")
    size = _positive(sums.get("size"), tag + " 的 SHA256SUMS 大小")
    _require(size <= MAX_MANIFEST, tag + " 的 SHA256SUMS 超过 2 MiB")
    asset_id = sums.get("id")
    _require(isinstance(asset_id, int) and not isinstance(asset_id, bool), tag + " 的 SHA256SUMS 缺少 id")
    raw = _asset(api, PREFIX + "/releases/assets/" + str(asset_id), tag + " 的 SHA256SUMS", MAX_MANIFEST)
    _assert_bytes(raw, size, tag + " 的 SHA256SUMS")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise FeedError(tag + " 的 SHA256SUMS 不是 UTF-8") from None
    entries = {}
    for line in text.splitlines():
        if not line:
            continue
        match = re.fullmatch(r"([0-9a-f]{64})  (.+)", line)
        _require(match is not None, tag + " 的 SHA256SUMS 行格式无效")
        name = match.group(2)
        _require(name not in entries, tag + " 的 SHA256SUMS 条目重复: " + name)
        entries[name] = match.group(1)
    apk, dmg, _, _ = asset_names(tag)
    _require(sorted(entries) == sorted([apk, dmg, "manifest.json"]),
             tag + " 的 SHA256SUMS 必须恰含两个安装包与 manifest.json")
    return entries


def _verify_package(api, assets, name, artifact):
    asset = assets.get(name)
    _require(asset is not None, "缺少安装包资产: " + name)
    _require(asset.get("size") == artifact["size"], name + " 的资产大小与清单不一致")
    digest = asset.get("digest")
    if digest is not None:
        _require(isinstance(digest, str) and digest.startswith("sha256:"),
                 name + " 的 GitHub digest 不是 sha256")
        _require(digest == "sha256:" + artifact["sha256"], name + " 的 GitHub digest 与清单不一致")
        return "digest"
    asset_id = asset.get("id")
    _require(isinstance(asset_id, int) and not isinstance(asset_id, bool), name + " 缺少 id")
    total = hashlib.sha256()
    seen = 0
    with api.stream(PREFIX + "/releases/assets/" + str(asset_id)) as response:
        while True:
            block = response.read(1024 * 1024)
            if not block:
                break
            seen += len(block)
            _require(seen <= artifact["size"], name + " 的实际内容超过声明大小")
            total.update(block)
    _require(seen == artifact["size"], name + " 的实际内容少于声明大小")
    _require(total.hexdigest() == artifact["sha256"], name + " 的流式 SHA256 与清单不一致")
    return "stream"


def inspect_release(api, release, tag, channel):
    """Verify one published release end to end and return its index entry."""
    _require(release.get("draft") is False, tag + " 候选仍是 draft")
    _require(release.get("prerelease") is (channel == "dev"), tag + " 的预发布标志与通道不一致")
    reference = api.request("GET", PREFIX + "/git/ref/tags/" + urllib.parse.quote(tag, safe=""))
    _require(reference is not None, tag + " 缺少远端注释标签")
    assets = _release_assets(api, release)
    expected = asset_names(tag)
    missing = sorted(set(expected) - set(assets))
    extra = sorted(set(assets) - set(expected))
    _require(not missing and not extra,
             tag + " 的资产集合不符合固定四个名称" + ("（缺 %s）" % ", ".join(missing) if missing else ""))
    manifest, manifest_bytes = _manifest(api, assets, tag, channel)
    # Reuse the annotated-tag identity rule: the tag must directly name the manifest's source commit.
    release_bundle.verify_remote_tag(api, PREFIX, reference, tag, manifest["source_sha"])
    sums = _checksums(api, assets, tag)
    manifest_sha = hashlib.sha256(manifest_bytes).hexdigest()
    _require(sums["manifest.json"] == manifest_sha, tag + " 的 SHA256SUMS 与 manifest.json 不符")
    for name, artifact in manifest["packages"].items():
        _require(sums.get(name) == artifact["sha256"], name + " 的 SHA256SUMS 与清单不一致")
        _verify_package(api, assets, name, artifact)
    return {
        "source_sha": manifest["source_sha"],
        "build_number": manifest["build_number"],
        "manifest_sha256": manifest_sha,
        "release": {
            "tag_name": tag,
            "html_url": page_url(tag),
            "draft": False,
            "prerelease": channel == "dev",
            "body": _clip_body(release.get("body") if release.get("body") is not None else ""),
            "assets": [{"name": name,
                        "browser_download_url": asset_url(tag, name),
                        "size": assets[name]["size"]} for name in sorted(expected)],
        },
    }


def read_sources(api):
    """The stable entry from `/releases/latest` and the highest published dev entry."""
    stable = api.request("GET", PREFIX + "/releases/latest")
    stable_entry = None
    if stable is not None:
        tag = stable.get("tag_name")
        _require(isinstance(tag, str) and release_bundle.STABLE_TAG.fullmatch(tag),
                 "当前 latest 不是可识别的正式版")
        _require(stable.get("draft") is False and stable.get("prerelease") is False,
                 "当前 latest 不是公开正式版")
        stable_entry = inspect_release(api, stable, tag, "stable")
    best = None
    page = 1
    while True:
        chunk = api.request("GET", PREFIX + "/releases?per_page=100&page=" + str(page))
        _require(isinstance(chunk, list), "公开 Release 列表响应无效")
        for item in chunk:
            _require(isinstance(item, dict), "公开 Release 列表条目无效")
            tag = item.get("tag_name")
            if item.get("draft") is not False or item.get("prerelease") is not True:
                continue
            if not isinstance(tag, str) or not release_bundle.DEV_TAG.fullmatch(tag):
                continue
            key = release_bundle.version_key(tag[1:])
            if best is None or key > best[0]:
                best = (key, item)
        if len(chunk) < PAGE:
            break
        page += 1
    dev_entry = None
    if best is not None:
        dev_entry = inspect_release(api, best[1], best[1]["tag_name"], "dev")
    _require(stable_entry is not None or dev_entry is not None,
             "stable 与 dev 都没有可确认的公开版本，不能生成有效索引")
    return {"stable": stable_entry, "dev": dev_entry}


def compose(sources, moment=None):
    return {
        "schema_version": SCHEMA_VERSION,
        "repository": REPOSITORY,
        "generated_at": utc_now(moment),
        "channels": {"stable": sources["stable"], "dev": sources["dev"]},
    }


def _identity(entry):
    release = entry["release"]
    return {
        "source_sha": entry["source_sha"],
        "build_number": entry["build_number"],
        "manifest_sha256": entry["manifest_sha256"],
        "release": {
            "tag_name": release["tag_name"],
            "html_url": release["html_url"],
            "draft": release["draft"],
            "prerelease": release["prerelease"],
            # Asset identity is immutable for a tag; the body is display-only.
            "assets": sorted((item["name"], item["browser_download_url"], item["size"])
                             for item in release["assets"]),
        },
    }


def merge(existing, fresh):
    """Refuse downgrades, vanished channels and changed identities of the same tag."""
    if existing is None:
        return fresh
    for channel in ("stable", "dev"):
        old = existing["channels"][channel]
        new = fresh["channels"][channel]
        if old is None:
            continue
        _require(new is not None,
                 "已有 %s 通道不得静默消失；如已撤回请先明确决定，本脚本不自动改写历史" % channel)
        old_tag = old["release"]["tag_name"]
        new_tag = new["release"]["tag_name"]
        old_key = release_bundle.version_key(old_tag[1:])
        new_key = release_bundle.version_key(new_tag[1:])
        _require(new_key >= old_key, "%s 通道版本不得倒退（%s -> %s）" % (channel, old_tag, new_tag))
        if new_key == old_key:
            _require(_identity(old) == _identity(new),
                     "同一标签的源码、构建号、清单哈希或资产身份发生变化: " + old_tag)
    return fresh


def _decode(blob, label):
    _require(isinstance(blob, dict) and isinstance(blob.get("content"), str),
             label + " blob 内容无效")
    _require(blob.get("encoding") == "base64", label + " blob 不是 base64")
    try:
        return base64.b64decode(blob["content"])
    except (ValueError, TypeError):
        raise FeedError(label + " 无法按 base64 解码") from None


def read_branch(api):
    """Current head/tree and the validated `channels.json`, or empty state for a first run."""
    state = {"head": None, "tree": None, "document": None, "bytes": None}
    reference = api.request("GET", BRANCH_GET)
    if reference is None:
        return state
    _require(isinstance(reference, dict) and isinstance(reference.get("object"), dict)
             and reference["object"].get("type") == "commit", "updates ref 无效")
    head = reference["object"].get("sha")
    _require(isinstance(head, str) and HEX40.fullmatch(head), "updates ref 指向未知提交")
    commit = api.request("GET", PREFIX + "/git/commits/" + head)
    _require(isinstance(commit, dict) and isinstance(commit.get("tree"), dict)
             and isinstance(commit["tree"].get("sha"), str), "updates 提交无效")
    tree_sha = commit["tree"]["sha"]
    listing = api.request("GET", PREFIX + "/git/trees/" + tree_sha)
    _require(isinstance(listing, dict) and isinstance(listing.get("tree"), list), "updates tree 无效")
    _require(listing.get("truncated") is not True, "updates tree 列表被截断，停止刷新")
    state.update(head=head, tree=tree_sha)
    entry = next((item for item in listing["tree"] if item.get("path") == FILE_PATH), None)
    if entry is None:
        return state  # Existing branch without the file: add it, keep everything else.
    _require(isinstance(entry, dict) and entry.get("type") == "blob"
             and entry.get("mode") in ("100644", "100755"), "channels.json 不是普通文件")
    blob = api.request("GET", PREFIX + "/git/blobs/" + str(entry.get("sha")))
    raw = _decode(blob, FILE_PATH)
    _require(len(raw) <= MAX_INDEX, "已有 channels.json 超过 512 KiB")
    try:
        document = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        raise FeedError("已有 channels.json 不是有效 UTF-8 JSON；停止刷新，不覆盖") from None
    try:
        validate_feed(document)
    except FeedError as error:
        raise FeedError("已有更新索引不合规（%s）；停止刷新，不覆盖" % error) from None
    state.update(document=document, bytes=raw)
    return state


def serialize(document):
    return (json.dumps(document, ensure_ascii=False, sort_keys=True, indent=2) + "\n").encode("utf-8")


def _is_conflict(message):
    return "(409)" in message or "(422)" in message


def write_branch(api, state, payload):
    """Blob -> tree (preserving other files) -> commit -> force:false ref update."""
    blob = api.request("POST", PREFIX + "/git/blobs", {
        "content": base64.b64encode(payload).decode("ascii"), "encoding": "base64"})
    _require(isinstance(blob, dict) and isinstance(blob.get("sha"), str), "创建 blob 失败")
    tree_request = {"tree": [{"path": FILE_PATH, "mode": "100644", "type": "blob", "sha": blob["sha"]}]}
    if state["head"] is not None:
        tree_request["base_tree"] = state["tree"]
    tree = api.request("POST", PREFIX + "/git/trees", tree_request)
    _require(isinstance(tree, dict) and isinstance(tree.get("sha"), str), "创建 tree 失败")
    commit = api.request("POST", PREFIX + "/git/commits", {
        "message": "更新软件更新索引 " + FILE_PATH,
        "tree": tree["sha"],
        "parents": [state["head"]] if state["head"] is not None else []})
    _require(isinstance(commit, dict) and isinstance(commit.get("sha"), str), "创建 commit 失败")
    try:
        if state["head"] is None:
            api.request("POST", PREFIX + "/git/refs",
                        {"ref": "refs/heads/" + BRANCH, "sha": commit["sha"]})
        else:
            api.request("PATCH", BRANCH_WRITE, {"sha": commit["sha"], "force": False})
    except RuntimeError as error:
        if _is_conflict(str(error)):
            raise RefConflict(str(error)) from None
        raise
    return commit["sha"]


def verify_written(api, commit_sha, payload):
    """Read `channels.json` back through the new commit and compare the exact bytes."""
    commit = api.request("GET", PREFIX + "/git/commits/" + commit_sha)
    _require(isinstance(commit, dict) and isinstance(commit.get("tree"), dict)
             and isinstance(commit["tree"].get("sha"), str), "写后读回提交失败")
    listing = api.request("GET", PREFIX + "/git/trees/" + commit["tree"]["sha"])
    _require(isinstance(listing, dict) and isinstance(listing.get("tree"), list), "写后读回 tree 失败")
    entry = next((item for item in listing["tree"] if item.get("path") == FILE_PATH), None)
    _require(entry is not None, "写后读回缺少 " + FILE_PATH)
    blob = api.request("GET", PREFIX + "/git/blobs/" + str(entry.get("sha")))
    raw = _decode(blob, FILE_PATH)
    _require(hashlib.sha256(raw).hexdigest() == hashlib.sha256(payload).hexdigest(),
             "写后读回的 channels.json 字节哈希不符")
    reference = api.request("GET", BRANCH_GET)
    _require(isinstance(reference, dict) and isinstance(reference.get("object"), dict)
             and reference["object"].get("sha") == commit_sha, "updates ref 未指向新提交")


def _summary(existing, fresh):
    parts = []
    for channel in ("stable", "dev"):
        old = existing["channels"][channel] if existing else None
        new = fresh["channels"][channel]
        old_tag = old["release"]["tag_name"] if old else "null"
        new_tag = new["release"]["tag_name"] if new else "null"
        if old_tag == new_tag and old == new:
            parts.append("%s: 不变（%s）" % (channel, new_tag))
        elif old_tag == new_tag:
            parts.append("%s: %s（公开说明更新）" % (channel, new_tag))
        else:
            parts.append("%s: %s -> %s" % (channel, old_tag, new_tag))
    return "；".join(parts)


def reconcile(api, dry_run=False, moment=None, log=print):
    """Generate, compare and (unless dry_run) atomically publish the v1 index."""
    attempts = 0
    while True:
        try:
            sources = read_sources(api)
        except FeedError:
            raise
        except (ValueError, RuntimeError, urllib.error.URLError) as error:
            # Keep the CLI message readable instead of a traceback; the original text is preserved.
            # URLError covers HTTPError (a 404 for a streaming asset) and ordinary network failures.
            raise FeedError("生成更新索引失败: %s" % error) from None
        fresh = compose(sources, moment)
        validate_feed(fresh)
        state = read_branch(api)
        existing = state["document"]
        merged = merge(existing, fresh)
        payload = serialize(merged)
        _require(len(payload) <= MAX_INDEX, "生成的更新索引超过 512 KiB")
        summary = _summary(existing, merged)
        if existing is not None and existing["channels"] == merged["channels"]:
            log("更新索引无需变化: " + summary)
            return {"status": "unchanged", "commit": state["head"], "summary": summary}
        if dry_run:
            log("dry-run（未写入）: " + summary)
            return {"status": "dry-run", "commit": state["head"], "summary": summary}
        try:
            commit_sha = write_branch(api, state, payload)
        except RefConflict as error:
            if attempts >= 1:
                raise FeedError("updates 分支持续并发冲突，未写入（不强推）: " + str(error)) from None
            attempts += 1
            log("updates 分支并发冲突；重读来源与分支后重试一次")
            continue
        except FeedError:
            raise
        except (ValueError, RuntimeError, urllib.error.URLError) as error:
            raise FeedError("写入更新索引失败: %s" % error) from None
        try:
            verify_written(api, commit_sha, payload)
        except FeedError:
            raise
        except (ValueError, RuntimeError, urllib.error.URLError) as error:
            raise FeedError("读回更新索引失败: %s" % error) from None
        log("已更新索引: ref=refs/heads/%s commit=%s；%s" % (BRANCH, commit_sha, summary))
        log("索引 ref 已更新；Raw/CDN 公开入口的可见性需另行核验，本次未确认")
        return {"status": "updated", "commit": commit_sha, "summary": summary}


def require_actions():
    """Refuse real writes outside GitHub-hosted Actions (same guard as the build scripts)."""
    script = Path(__file__).resolve().parent / "require_actions.sh"
    result = subprocess.run(["sh", str(script)], capture_output=True, text=True)
    if result.returncode != 0:
        message = (result.stderr or result.stdout).strip() or "Writing the update index is only supported in GitHub-hosted Actions"
        raise SystemExit(message)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    subs = parser.add_subparsers(dest="command", required=True)
    reconcile_parser = subs.add_parser("reconcile", help="generate and publish the static update index")
    reconcile_parser.add_argument("--dry-run", action="store_true",
                                  help="read-only: print the difference and never write")
    args = parser.parse_args(argv)
    if not args.dry_run:
        require_actions()
    token = os.environ.get("GITHUB_TOKEN", "")
    if not token:
        raise SystemExit("GITHUB_TOKEN is required")
    repository = os.environ.get("GITHUB_REPOSITORY", REPOSITORY)
    if repository != REPOSITORY:
        raise SystemExit("Only %s may publish this update index" % REPOSITORY)
    api = release_bundle.GitHub(repository, token)
    try:
        reconcile(api, dry_run=args.dry_run)
    except (ValueError, RuntimeError, urllib.error.URLError) as error:
        raise SystemExit("更新索引失败: " + str(error)) from None
    return 0


if __name__ == "__main__":
    sys.exit(main())