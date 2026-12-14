#!/usr/bin/env python3
"""Publish JuniorIPAS.ipa to the GitHub `alpha` release and update both sources.

Runs in Codemagic after the IPA is built. Requires GH_TOKEN (or GITHUB_TOKEN)
with Contents read/write on junior-ipas and nexus-strike. The token is read
from the environment only and never printed.

Order matters: sources are checked for downgrade before the release asset is
replaced, and the source size/date come from the uploaded asset itself.
Source commits carry [skip ci] so they do not trigger another build.
"""
import base64
import json
import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

OWNER = "juniorconstantino720-dotcom"
BUNDLE_ID = "com.junioripas.app"
DOWNLOAD_URL = f"https://github.com/{OWNER}/junior-ipas/releases/download/alpha/JuniorIPAS.ipa"
SOURCES = [
    ("junior-ipas", "staging", "docs/source.json"),
    ("nexus-strike", "agents/main", "docs/source.json"),
]
ROOT = Path(__file__).resolve().parents[2]
TOKEN = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""


def api(method, url, body=None, raw=None, content_type="application/json"):
    data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", f"Bearer {TOKEN}")
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("X-GitHub-Api-Version", "2022-11-28")
    if data is not None:
        req.add_header("Content-Type", content_type)
    try:
        with urllib.request.urlopen(req) as resp:
            payload = resp.read()
            return resp.status, json.loads(payload) if payload else {}
    except urllib.error.HTTPError as e:
        payload = e.read().decode(errors="replace")
        if e.code == 404 and method == "GET":
            return 404, {}
        raise SystemExit(f"GitHub API {method} {url} -> {e.code}: {payload[:300]}")


def read_versions():
    text = (ROOT / "Build.xcconfig").read_text()
    marketing = re.search(r"^MARKETING_VERSION\s*=\s*(\S+)", text, re.M).group(1)
    build = re.search(r"^CURRENT_PROJECT_VERSION\s*=\s*(\S+)", text, re.M).group(1)
    return marketing, build


def fetch_source(repo, branch, path):
    status, data = api("GET", f"https://api.github.com/repos/{OWNER}/{repo}/contents/{path}?ref={branch}")
    if status == 404:
        raise SystemExit(f"source missing: {repo} {path}@{branch}")
    content = base64.b64decode(data["content"]).decode()
    return data["sha"], json.loads(content)


def junior_entry(source):
    for app in source.get("apps", []):
        if app.get("bundleIdentifier") == BUNDLE_ID:
            return app
    raise SystemExit(f"{BUNDLE_ID} not found in source")


def build_int(value):
    try:
        return int(str(value).strip())
    except (TypeError, ValueError):
        return 0


def update_entry(app, marketing, build, size, date):
    app["version"] = marketing
    app["versionDate"] = date
    app["downloadURL"] = DOWNLOAD_URL
    app["size"] = size
    versions = app.setdefault("versions", [])
    entry = {
        "version": marketing,
        "buildVersion": build,
        "date": date,
        "localizedDescription": "Atualizacao do Junior IPAS",
        "downloadURL": DOWNLOAD_URL,
        "size": size,
        "minOSVersion": "15.0",
    }
    versions[:] = [v for v in versions if build_int(v.get("buildVersion")) != build_int(build)]
    versions.insert(0, entry)
    del versions[5:]


def put_source(repo, branch, path, marketing, build, size, date):
    for attempt in range(3):
        sha, source = fetch_source(repo, branch, path)
        update_entry(junior_entry(source), marketing, build, size, date)
        content = json.dumps(source, indent=2, ensure_ascii=False) + "\n"
        try:
            api("PUT", f"https://api.github.com/repos/{OWNER}/{repo}/contents/{path}", {
                "message": f"source: Junior IPAS {marketing} ({build}) [skip ci]",
                "content": base64.b64encode(content.encode()).decode(),
                "sha": sha,
                "branch": branch,
            })
            break
        except SystemExit:
            if attempt == 2:
                raise
    # Read back and validate against the published artifact.
    _, source = fetch_source(repo, branch, path)
    app = junior_entry(source)
    newest = app["versions"][0]
    assert app["size"] == size and newest["size"] == size, f"{repo} source size mismatch"
    assert app["versionDate"] == date and newest["date"] == date, f"{repo} source date mismatch"
    assert build_int(newest["buildVersion"]) == build_int(build), f"{repo} source build mismatch"
    assert newest["downloadURL"] == DOWNLOAD_URL, f"{repo} source URL mismatch"
    print(f"source ok: {repo}@{branch} {marketing} build {build} size {size} date {date}")


def main():
    if not TOKEN:
        raise SystemExit("GH_TOKEN/GITHUB_TOKEN missing: cannot publish to GitHub")
    ipa = ROOT / "JuniorIPAS.ipa"
    if not ipa.exists() or ipa.stat().st_size == 0:
        raise SystemExit("JuniorIPAS.ipa missing or empty")
    marketing, build = read_versions()

    # Downgrade guard before touching the release.
    for repo, branch, path in SOURCES:
        _, source = fetch_source(repo, branch, path)
        existing = junior_entry(source).get("versions", [{}])[0]
        if build_int(existing.get("buildVersion")) > build_int(build):
            raise SystemExit(
                f"downgrade refused: {repo} source build {existing.get('buildVersion')} > {build}")

    # Release alpha: create if needed, replace the IPA asset.
    status, release = api("GET", f"https://api.github.com/repos/{OWNER}/junior-ipas/releases/tags/alpha")
    if status == 404:
        _, release = api("POST", f"https://api.github.com/repos/{OWNER}/junior-ipas/releases", {
            "tag_name": "alpha", "name": "Alpha", "prerelease": True,
            "body": "Junior IPAS - build automatica do Codemagic.",
        })
    for asset in release.get("assets", []):
        if asset["name"] == "JuniorIPAS.ipa":
            api("DELETE", f"https://api.github.com/repos/{OWNER}/junior-ipas/releases/assets/{asset['id']}")
    upload_url = release["upload_url"].split("{")[0] + "?name=JuniorIPAS.ipa"
    _, asset = api("POST", upload_url, raw=ipa.read_bytes(), content_type="application/octet-stream")
    size, date = asset["size"], asset["updated_at"]
    if size != ipa.stat().st_size:
        raise SystemExit(f"uploaded size {size} != local {ipa.stat().st_size}")
    print(f"release alpha ok: JuniorIPAS.ipa size {size} date {date}")

    for repo, branch, path in SOURCES:
        put_source(repo, branch, path, marketing, build, size, date)
    print(f"published: {DOWNLOAD_URL}")


if __name__ == "__main__":
    main()
