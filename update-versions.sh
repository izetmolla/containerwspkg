#!/usr/bin/env bash
# Fetch latest upstream versions, pin them in this catalog, commit, and push.
#
# Usage:
#   ./update-versions.sh
#   ./update-versions.sh --dry-run
#   ./update-versions.sh --no-push
#   ./update-versions.sh --no-commit
#
# Default: update files, commit if anything changed, push origin HEAD.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOFTWARES="${ROOT}/softwares"

DRY_RUN=false
DO_COMMIT=true
DO_PUSH=true

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Fetch latest versions for catalog software, write them into softwares/,
commit the changes, and push to GitHub.

Options:
  --dry-run     Fetch and print planned pin updates; do not write files
  --no-commit   Write files, skip git commit
  --no-push     Commit locally, skip git push
  -h, --help    Show this help

Examples:
  $(basename "$0")
  $(basename "$0") --dry-run
  $(basename "$0") --no-push
EOF
}

log() { printf '[update-versions] %s\n' "$*"; }
die() { printf '[update-versions] error: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    --no-commit) DO_COMMIT=false; DO_PUSH=false; shift ;;
    --no-push) DO_PUSH=false; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

command -v python3 >/dev/null 2>&1 || die "python3 is required"
command -v git >/dev/null 2>&1 || die "git is required"
[[ -d "${SOFTWARES}" ]] || die "softwares directory not found: ${SOFTWARES}"

export ROOT DRY_RUN
python3 - <<'PY'
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(os.environ["ROOT"])
SOFTWARES = ROOT / "softwares"
DRY_RUN = os.environ.get("DRY_RUN", "false").lower() == "true"
UA = "containerwspkg-update-versions/1.0"

def log(msg: str) -> None:
    print(f"[update-versions] {msg}", flush=True)

def die(msg: str) -> None:
    print(f"[update-versions] error: {msg}", file=sys.stderr, flush=True)
    raise SystemExit(1)

def request_headers(url: str) -> dict:
    headers = {"User-Agent": UA, "Accept": "*/*"}
    if "api.github.com" in url:
        headers["Accept"] = "application/vnd.github+json"
        token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
        if token:
            headers["Authorization"] = f"Bearer {token}"
    return headers

def fetch(url: str, timeout: int = 90) -> bytes:
    req = urllib.request.Request(url, headers=request_headers(url))
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read()
    except Exception as exc:
        die(f"fetch failed for {url}: {exc}")

def fetch_text(url: str, timeout: int = 90) -> str:
    return fetch(url, timeout=timeout).decode("utf-8", "replace")

def github_latest(repo: str) -> str:
    data = json.loads(fetch_text(f"https://api.github.com/repos/{repo}/releases/latest"))
    tag = str(data.get("tag_name") or "").strip()
    if not tag:
        die(f"no tag_name in GitHub latest release for {repo}")
    return tag

def read_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))

def default_install(pkg: str) -> Path:
    path = SOFTWARES / pkg / "default" / "install.json"
    if not path.is_file():
        die(f"missing {path.relative_to(ROOT)}")
    return path

def current_version(pkg: str) -> str:
    ver = str(read_json(default_install(pkg)).get("version") or "").strip()
    if not ver:
        die(f"{pkg} default install.json has no version")
    return ver

def script_blob(pkg: str) -> str:
    data = read_json(default_install(pkg))
    return "\n".join(
        str(data.get(k) or "")
        for k in ("install_script", "upgrade_script", "custom_script", "uninstall_script")
    )

def latest_go() -> str:
    first = fetch_text("https://go.dev/VERSION?m=text").splitlines()[0].strip()
    if first.startswith("go"):
        first = first[2:]
    if not re.fullmatch(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?", first):
        die(f"unexpected Go version: {first!r}")
    return first

def latest_bun() -> str:
    tag = github_latest("oven-sh/bun")
    tag = tag.removeprefix("bun-").removeprefix("v")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", tag):
        die(f"unexpected Bun version: {tag!r}")
    return tag

def latest_nvm() -> str:
    tag = github_latest("nvm-sh/nvm")
    if not tag.startswith("v"):
        tag = "v" + tag
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        die(f"unexpected NVM version: {tag!r}")
    return tag

def latest_docker() -> str:
    html = fetch_text("https://download.docker.com/linux/static/stable/x86_64/")
    vers = re.findall(r"docker-([0-9]+\.[0-9]+\.[0-9]+)\.tgz", html)
    if not vers:
        die("could not parse Docker static release versions")
    return max(set(vers), key=lambda v: tuple(int(x) for x in v.split(".")))

def latest_compose() -> str:
    tag = github_latest("docker/compose")
    if not tag.startswith("v"):
        tag = "v" + tag
    return tag

def latest_buildx() -> str:
    tag = github_latest("docker/buildx")
    if not tag.startswith("v"):
        tag = "v" + tag
    return tag

def latest_rustdesk() -> str:
    tag = github_latest("rustdesk/rustdesk").lstrip("v")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", tag):
        die(f"unexpected RustDesk version: {tag!r}")
    return tag

def latest_warp() -> str:
    text = fetch_text("https://pkg.cloudflareclient.com/dists/bookworm/main/binary-amd64/Packages")
    blocks = text.split("\n\n")
    for block in blocks:
        if re.search(r"^Package:\s*cloudflare-warp\s*$", block, re.M):
            m = re.search(r"^Version:\s*(\S+)\s*$", block, re.M)
            if m:
                return m.group(1)
    die("could not parse cloudflare-warp version from Cloudflare apt Packages")

def latest_minio() -> str:
    dest = Path(tempfile.gettempdir()) / "containerwspkg-mc-latest"
    data = fetch("https://dl.min.io/aistor/mc/release/linux-amd64/mc", timeout=180)
    dest.write_bytes(data)
    dest.chmod(dest.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    try:
        out = subprocess.check_output([str(dest), "--version"], text=True, stderr=subprocess.STDOUT)
    except Exception as exc:
        die(f"mc --version failed: {exc}")
    m = re.search(r"(RELEASE\.[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z)", out)
    if not m:
        die(f"could not parse MinIO mc version from: {out!r}")
    return m.group(1)

def latest_react_native() -> str:
    data = json.loads(fetch_text("https://registry.npmjs.org/react-native/latest"))
    ver = str(data.get("version") or "").strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", ver):
        die(f"unexpected react-native version: {ver!r}")
    return ver

def latest_android_cmdline() -> str:
    xml = fetch_text("https://dl.google.com/android/repository/repository2-3.xml", timeout=120)
    ids = [int(x) for x in re.findall(r"commandlinetools-linux-([0-9]+)_latest\.zip", xml)]
    if not ids:
        die("could not parse Android command-line tools ids")
    return str(max(ids))

def latest_laravel() -> str:
    text = fetch_text("https://laravel.com/install.sh")
    m = re.search(r'APP_VERSION="([^"]+)"', text)
    if not m:
        die("could not parse Laravel CLI APP_VERSION from install.sh")
    return m.group(1)

def apt_packages_latest(url: str, package: str) -> str:
    text = fetch_text(url)
    versions = []
    blocks = text.split("\n\n")
    for block in blocks:
        if re.search(rf"^Package:\s*{re.escape(package)}\s*$", block, re.M):
            m = re.search(r"^Version:\s*(\S+)\s*$", block, re.M)
            if m:
                versions.append(m.group(1))
    if not versions:
        die(f"could not parse {package} version from {url}")
    def key(ver: str):
        parts = []
        for piece in re.split(r"[^0-9]+", ver):
            if piece:
                parts.append(int(piece))
        return parts
    return max(versions, key=key)

def latest_claude_desktop() -> str:
    ver = apt_packages_latest(
        "https://downloads.claude.ai/claude-desktop/apt/stable/dists/stable/main/binary-amd64/Packages",
        "claude-desktop",
    )
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)+", ver):
        die(f"unexpected Claude desktop version: {ver!r}")
    return ver

def latest_claude_cli() -> str:
    data = json.loads(fetch_text("https://registry.npmjs.org/@anthropic-ai/claude-code/latest"))
    ver = str(data.get("version") or "").strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", ver):
        die(f"unexpected Claude CLI version: {ver!r}")
    return ver

def latest_codex_desktop() -> str:
    ver = apt_packages_latest(
        "https://persistent.oaistatic.com/codex-app-prod/linux/deb/dists/stable/main/binary-amd64/Packages",
        "chatgpt",
    )
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)+", ver):
        die(f"unexpected Codex desktop version: {ver!r}")
    return ver

def latest_codex_cli() -> str:
    tag = github_latest("openai/codex")
    tag = tag.removeprefix("rust-v").removeprefix("v")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", tag):
        die(f"unexpected Codex CLI version: {tag!r}")
    return tag

def current_from_script(pkg: str, pattern: str, fallback: str = "") -> str:
    blob = script_blob(pkg)
    m = re.search(pattern, blob)
    if m:
        return m.group(1)
    return fallback

log("fetching latest upstream versions")
latest = {
    "go": latest_go(),
    "bun": latest_bun(),
    "nvm": latest_nvm(),
    "docker": latest_docker(),
    "compose": latest_compose(),
    "buildx": latest_buildx(),
    "rustdesk": latest_rustdesk(),
    "warp": latest_warp(),
    "minio": latest_minio(),
    "react_native": latest_react_native(),
    "android_cmdline": latest_android_cmdline(),
    "laravel": latest_laravel(),
    "claude_desktop": latest_claude_desktop(),
    "claude_cli": latest_claude_cli(),
    "codex_desktop": latest_codex_desktop(),
    "codex_cli": latest_codex_cli(),
}

current = {
    "go": current_version("go"),
    "bun": current_version("bun"),
    "nvm": current_version("nvm"),
    "docker": current_version("docker-engine"),
    "compose": current_from_script("docker-engine", r"DOCKER_COMPOSE_VERSION:-([^}\"]+)", ""),
    "buildx": current_from_script("docker-engine", r"BUILDX_VERSION:-([^}\"]+)", ""),
    "rustdesk": current_version("rustdesk"),
    "warp": current_version("cloudflare-one-client"),
    "minio": current_version("minio-cli"),
    "react_native": current_version("react-native-linux").replace("-linux-android", ""),
    "android_cmdline": current_from_script("react-native-linux", r"commandlinetools-linux-([0-9]+)_latest", ""),
    "laravel": current_version("laravel") if (SOFTWARES / "laravel" / "default" / "install.json").is_file() else "",
    "claude_desktop": current_version("claude") if (SOFTWARES / "claude" / "default" / "install.json").is_file() else "",
    "claude_cli": current_version("claude-ai-cli") if (SOFTWARES / "claude-ai-cli" / "default" / "install.json").is_file() else "",
    "codex_desktop": current_version("codex") if (SOFTWARES / "codex" / "default" / "install.json").is_file() else "",
    "codex_cli": current_version("codex-cli") if (SOFTWARES / "codex-cli" / "default" / "install.json").is_file() else "",
}

print()
print(f"{'component':<18} {'current':<32} {'latest':<32} status")
print("-" * 96)
changes = []
for key in [
    "go", "bun", "nvm", "docker", "compose", "buildx", "rustdesk",
    "warp", "minio", "react_native", "android_cmdline", "laravel",
    "claude_desktop", "claude_cli", "codex_desktop", "codex_cli",
]:
    cur = current.get(key) or "-"
    lat = latest[key]
    status = "update" if cur != lat else "current"
    print(f"{key:<18} {cur:<32} {lat:<32} {status}")
    if cur != lat:
        changes.append(key)
print()

if not changes:
    log("catalog pins already match latest upstream versions")
    raise SystemExit(0)

# Package-scoped replacements: (relative path prefix, old, new)
replacements = []

def add(prefix: str, old: str, new: str) -> None:
    if old and new and old != new:
        replacements.append((prefix, old, new))

add("softwares/go/", current["go"], latest["go"])
add("softwares/bun/", current["bun"], latest["bun"])
add("softwares/nvm/", current["nvm"], latest["nvm"])
add("softwares/node.js/", current["nvm"], latest["nvm"])
add("softwares/node.js/", f"nvm-{current['nvm']}-lts", f"nvm-{latest['nvm']}-lts")
add("softwares/deepseek-harness/", current["nvm"], latest["nvm"])
add("softwares/react-native-linux/", current["nvm"], latest["nvm"])
add("softwares/docker-engine/", current["docker"], latest["docker"])
add("softwares/docker-client/", current["docker"], latest["docker"])
add("softwares/docker-engine/", current["compose"], latest["compose"])
add("softwares/docker-client/", current["compose"], latest["compose"])
add("softwares/docker-engine/", current["buildx"], latest["buildx"])
add("softwares/docker-client/", current["buildx"], latest["buildx"])
add("softwares/rustdesk/", current["rustdesk"], latest["rustdesk"])
add("softwares/cloudflare-one-client/", current["warp"], latest["warp"])
add("softwares/minio-cli/", current["minio"], latest["minio"])
add("softwares/react-native-linux/", f"{current['react_native']}-linux-android", f"{latest['react_native']}-linux-android")
add("softwares/react-native-linux/", current["android_cmdline"], latest["android_cmdline"])
if current["laravel"]:
    add("softwares/laravel/", current["laravel"], latest["laravel"])
if current["claude_desktop"]:
    add("softwares/claude/", current["claude_desktop"], latest["claude_desktop"])
if current["claude_cli"]:
    add("softwares/claude-ai-cli/", current["claude_cli"], latest["claude_cli"])
if current["codex_desktop"]:
    add("softwares/codex/", current["codex_desktop"], latest["codex_desktop"])
if current["codex_cli"]:
    add("softwares/codex-cli/", current["codex_cli"], latest["codex_cli"])

# Catalog copy that mentions pinned defaults.
add("softwares/index.json", f"default {current['go']}", f"default {latest['go']}")
add("softwares/index.json", f"NVM ({current['nvm']})", f"NVM ({latest['nvm']})")
add("softwares/index.json", f"default {current['bun']}", f"default {latest['bun']}")

if DRY_RUN:
    log("dry-run: planned replacements")
    for prefix, old, new in replacements:
        print(f"  {prefix}: {old} -> {new}")
    raise SystemExit(0)

updated_files = []
for path in sorted(SOFTWARES.rglob("*")):
    if not path.is_file():
        continue
    rel = str(path.relative_to(ROOT))
    text = path.read_text(encoding="utf-8")
    new_text = text
    for prefix, old, new in replacements:
        if rel == prefix.rstrip("/") or rel.startswith(prefix):
            new_text = new_text.replace(old, new)
    if new_text != text:
        path.write_text(new_text, encoding="utf-8")
        if path.suffix == ".json":
            try:
                json.loads(path.read_text(encoding="utf-8"))
            except Exception as exc:
                die(f"invalid JSON after update: {rel}: {exc}")
        updated_files.append(rel)

log(f"updated {len(updated_files)} file(s)")
for rel in updated_files:
    print(f"  {rel}")
PY

if [[ "${DRY_RUN}" == true ]]; then
  log "dry-run complete"
  exit 0
fi

cd "${ROOT}"

if git diff --quiet && git diff --cached --quiet && [[ -z "$(git ls-files --others --exclude-standard)" ]]; then
  log "no file changes to commit"
else
  if [[ "${DO_COMMIT}" == true ]]; then
    if ! git config user.name >/dev/null 2>&1 || ! git config user.email >/dev/null 2>&1; then
      git config user.name "github-actions[bot]"
      git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
    fi
    git add -A
    git status --short
    git commit -m "$(cat <<'EOF'
Update catalog software versions from upstream.

EOF
)"
    log "committed $(git rev-parse --short HEAD)"
  else
    log "skipping commit (--no-commit)"
  fi
fi

if [[ "${DO_PUSH}" == true ]]; then
  BRANCH="$(git rev-parse --abbrev-ref HEAD)"
  log "pushing ${BRANCH} to origin"
  git push origin "HEAD:${BRANCH}"
  log "pushed ${BRANCH}"
else
  log "skipping push"
fi

git status -sb
