#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_PATH="${1:-$ROOT_DIR/dist/install.sh}"
VERSION="${TV_SETUP_VERSION:-}"
if [[ -z "$VERSION" ]]; then
    VERSION_TAG="$(git -C "$ROOT_DIR" describe --tags --abbrev=0 2>/dev/null || true)"
    VERSION="${VERSION_TAG#v}"
fi
VERSION="${VERSION:-0.0.0-dev}"
REPOSITORY="${TV_SETUP_GITHUB_REPOSITORY:-}"

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
    printf 'Invalid VERSION: %s\n' "$VERSION" >&2
    exit 1
fi

if [[ -z "$REPOSITORY" ]]; then
    REMOTE="$(git -C "$ROOT_DIR" remote get-url origin 2>/dev/null || true)"
    REMOTE="${REMOTE%.git}"
    if [[ "$REMOTE" =~ github\.com[:/]([^/]+/[^/]+)$ ]]; then
        REPOSITORY="${BASH_REMATCH[1]}"
    fi
fi
if [[ -n "$REPOSITORY" && ! "$REPOSITORY" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    printf 'Invalid TV_SETUP_GITHUB_REPOSITORY: %s\n' "$REPOSITORY" >&2
    exit 1
fi

python3 - "$ROOT_DIR" "$OUTPUT_PATH" "$VERSION" "$REPOSITORY" <<'PY'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
output = Path(sys.argv[2])
version, repository = sys.argv[3:]
source = (root / "installer.sh").read_text()
pattern = re.compile(r'^source "\$MODULE_DIR/([^" ]+)"\s*$', re.MULTILINE)


def inline_module(match):
    module = root / "modules" / match.group(1)
    if not module.is_file():
        raise SystemExit(f"Missing installer module: {module}")
    return module.read_text().rstrip("\n")

bundled, count = pattern.subn(inline_module, source)
if count == 0:
    raise SystemExit("No module include statements found in installer.sh")
if re.search(r'^source "\$MODULE_DIR/', bundled, re.MULTILINE):
    raise SystemExit("Not all installer modules were bundled")
newline = chr(10)
version_start_marker = "# BEGIN BUILT VERSION" + newline
version_end_marker = "# END BUILT VERSION" + newline
if bundled.count(version_start_marker) != 1 or bundled.count(version_end_marker) != 1:
    raise SystemExit("Expected exactly one built-version block in installer.sh")
version_start = bundled.index(version_start_marker)
version_end = bundled.index(version_end_marker, version_start) + len(version_end_marker)
bundled = bundled[:version_start] + f'INSTALLER_VERSION="{version}"{newline}' + bundled[version_end:]
bundled = bundled.replace('GITHUB_REPOSITORY="${TV_SETUP_GITHUB_REPOSITORY:-}"', f'GITHUB_REPOSITORY="${{TV_SETUP_GITHUB_REPOSITORY:-{repository}}}"')
output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(bundled)
output.chmod(0o755)
PY

bash -n "$OUTPUT_PATH"
printf 'Built %s (version %s, repository %s)\n' "$OUTPUT_PATH" "$VERSION" "$REPOSITORY"
