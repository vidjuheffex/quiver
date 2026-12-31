"""Cut a Quiver release from the committed changelog on main."""

import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PACKAGE = ROOT / "quiver.el"
CHANGELOG = ROOT / "CHANGELOG.md"
VERSION = re.compile(r"^;; Version: (\d+\.\d+\.\d+)$", re.MULTILINE)


def git(*args: str) -> str:
    """Run Git at the repository root and return its output."""
    result = subprocess.run(
        ["git", *args], cwd=ROOT, text=True, stdout=subprocess.PIPE, check=True
    )
    return result.stdout.strip()


def bump_version(version: str, part: str) -> str:
    """Increment the requested component and reset less significant ones."""
    major, minor, patch = map(int, version.split("."))
    if part == "major":
        return f"{major + 1}.0.0"
    if part == "minor":
        return f"{major}.{minor + 1}.0"
    return f"{major}.{minor}.{patch + 1}"


def release(part: str, dry_run: bool, no_push: bool) -> None:
    """Validate release inputs before changing files or Git refs."""
    if git("status", "--porcelain"):
        raise ValueError("Commit or stash pending changes before releasing.")
    if git("branch", "--show-current") != "main":
        raise ValueError("Run the release from main.")

    package = PACKAGE.read_text(encoding="utf-8")
    versions = VERSION.findall(package)
    if len(versions) != 1:
        raise ValueError("Expected one X.Y.Z version header in quiver.el.")
    current = versions[0]
    changelog = CHANGELOG.read_text(encoding="utf-8")
    headings = list(re.finditer(r"^## (.+)$", changelog, re.MULTILINE))
    if len(headings) < 2 or headings[0][1] != "Unreleased":
        raise ValueError("Expected ## Unreleased above the latest release.")
    if headings[1][1] != current:
        raise ValueError(f"Latest changelog heading must match quiver.el ({current}).")
    if not changelog[headings[0].end():headings[1].start()].strip():
        raise ValueError("Add release notes under ## Unreleased in CHANGELOG.md.")

    version = bump_version(current, part)
    tag = f"v{version}"
    if git("tag", "--list", tag):
        raise ValueError(f"Tag {tag} already exists.")
    print(f"Releasing {current} -> {version}", flush=True)
    if dry_run:
        print("Dry run. No files or Git refs changed.")
        return

    PACKAGE.write_text(VERSION.sub(f";; Version: {version}", package), encoding="utf-8")
    offset = headings[0].end()
    updated = changelog[:offset] + f"\n\n## {version}" + changelog[offset:]
    CHANGELOG.write_text(updated, encoding="utf-8")
    git("commit", "-m", version, "--", "quiver.el", "CHANGELOG.md")
    git("tag", tag)
    if not no_push:
        git("push", "--atomic", "origin", "main", f"refs/tags/{tag}")
    print(f"Created {tag} locally." if no_push else f"Pushed main and {tag}.")


def main() -> int:
    """Parse Ocotillo-style release flags and report validation failures."""
    parser = argparse.ArgumentParser(description=__doc__)
    level = parser.add_mutually_exclusive_group(required=True)
    for part in ("major", "minor", "patch"):
        level.add_argument(f"--{part}", action="store_const", const=part, dest="part")
    parser.add_argument("--dry-run", action="store_true", help="Only validate and preview")
    parser.add_argument("--no-push", action="store_true", help="Commit and tag locally")
    args = parser.parse_args()
    try:
        release(args.part, args.dry_run, args.no_push)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print(f"Release failed. {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
