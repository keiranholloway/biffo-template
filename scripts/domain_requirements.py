#!/usr/bin/env python3
"""Validate the Python dependencies an instance's product domains declare (#891).

ADR-0022 gave an instance's product-domain code a user-owned home at
``services/api/src/api/domains/<name>/``. It did not give that code a way to
declare its own Python dependencies: ``services/api/pyproject.toml`` is
template-owned, so a domain needing anything the template does not already ship
had to fork the template-owned manifest — which is what tabsii-platform does for
``geoalchemy2``/``shapely``. Taking those upstream is the wrong answer (#890):
every instance would pay the import cost for one instance's geometry columns
(#724 measured cold start as a real problem).

## The mechanism: a second, constrained layer — never a merged resolution

A domain declares its dependencies in a **fully pinned** requirements file at
``services/api/src/api/domains/<name>/requirements.txt``. That file lives inside
the user-owned carve-out, so the instance owns it outright: no template-owned
manifest is forked, and nothing has to be added to ``core-manifest.json`` for it
to work in an instance that already has ADR-0022.

``scripts/sync-domain-deps.sh`` installs those files **after** the core's own
``uv export --frozen`` set, with that exported set passed as a ``--constraint``.
Core resolves first and wins; domain dependencies are layered on top of a
resolution they cannot participate in. That is the whole supply-chain argument:

* A domain **cannot silently shadow or downgrade a core dependency.** Declaring
  a name the workspace lock already carries is rejected outright by this module
  (a legible, early failure in CI), and would in any case be impossible to
  install at a different version because the core export constrains it — uv
  fails the deploy rather than overwriting core's copy in the package directory.
  The one exception is a name the lock only installs off Linux (``colorama``,
  for Windows): core does not ship it, so a domain may declare it, at the lock's
  version.
* The export marks such an entry ``; sys_platform == 'win32'``, which would hold
  nothing on Linux, so ``sync-domain-deps.sh`` drops the marker from every name
  the export lists at one version (``--unmark-constraints``).
* A domain **cannot silently pull a core dependency's transitives to a different
  version** either. Those are covered by the same constraint file, so a domain
  whose transitive closure disagrees with core's lock is a hard, loud
  resolution error, not a package directory that quietly changed underneath the
  core API.
* A domain **cannot redirect the index** it installs from. Option lines
  (``--index-url``, ``--extra-index-url``, ``--find-links``, ``-e``, nested
  ``-r``/``-c`` includes) are rejected: a requirements file is data here, not a
  program, and index substitution is the cheapest supply-chain attack there is.
* A domain **cannot float.** Every requirement must be pinned with ``==``, so the
  file is its own lockfile. The workspace ``uv.lock`` stays exactly what the
  template shipped; ``--frozen`` (#410) keeps its meaning; and what a domain
  installs is as reviewable, and as reproducible, as what core installs. Generate
  it with ``uv pip compile``.
* That includes the **transitive closure**. A distribution the domain layer needs
  that is neither in ``uv.lock`` nor pinned in a domain file would be resolved
  afresh on every CI run and deploy, so ``sync-domain-deps.sh`` resolves the
  closure and fails on it before installing anything (``--check-closure``).
  Reading the files alone cannot see this, so ``--check`` does not.

## Where this runs

Both places, from this one implementation, so the two can never disagree:

* ``ci.yml`` installs domain dependencies into the venv right after ``uv sync``,
  which is what makes a domain's own tests, ``pyright`` and ``pip-audit``
  actually see them. (That last one matters: an unaudited dependency set is the
  fail-open shape ``scripts/py-dependency-audit.sh`` already exists to fight.)
* ``deploy-app.yml`` installs them into ``package/`` before the zip, which is
  what makes them reach the deployed Lambda — a resolution that stops at the
  developer's machine is not a mechanism.

Usage::

    python scripts/domain_requirements.py --check   # validate; exit 1 on any error
    python scripts/domain_requirements.py --list    # print each file, one per line
    python scripts/domain_requirements.py --unmark-constraints EXPORT
        # rewrite the `uv export` constraint file so single-version pins apply
        # on every platform
    python scripts/domain_requirements.py --check-closure RESOLVED
        # RESOLVED is `uv pip compile` output for those files; exit 1 if it needs
        # anything neither uv.lock nor a domain file pins
"""

from __future__ import annotations

import argparse
import re
import sys
import tomllib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DOMAINS_DIR = REPO_ROOT / "services" / "api" / "src" / "api" / "domains"
REQUIREMENTS_NAME = "requirements.txt"
WORKSPACE_LOCK = REPO_ROOT / "uv.lock"

# `name[extra,extra]==version`, the ONLY accepted requirement shape. No ranges
# (the file is a lockfile), no URLs/VCS/local paths (unreviewable provenance),
# no bare names (would float).
_PINNED_RE = re.compile(
    r"^(?P<name>[A-Za-z0-9][A-Za-z0-9._-]*)"
    r"(?:\[[A-Za-z0-9,._-]+\])?"
    r"==(?P<version>[A-Za-z0-9][A-Za-z0-9._+!-]*)$"
)


def normalize(name: str) -> str:
    """PEP 503 normalized distribution name, so `Geo_Alchemy.2` and
    `geo-alchemy-2` cannot be used to sneak a second copy of the same
    distribution past the shadowing check."""
    return re.sub(r"[-_.]+", "-", name).lower()


def _lock_packages(lock_path: Path | None = None) -> list[dict]:
    path = lock_path if lock_path is not None else WORKSPACE_LOCK
    return tomllib.loads(path.read_text(encoding="utf-8")).get("package", [])


def locked_distributions(lock_path: Path | None = None) -> set[str]:
    """Every distribution name in the workspace lock, normalized.

    This is deliberately the WHOLE lock, not just `biffo-api`'s runtime subtree:
    anything already resolved for this workspace is core's to pin, and a domain
    restating it — at any version, in any group — is the shadowing case. Being
    over-broad here costs a domain nothing (the package is already installed and
    importable); being under-broad would let a dev-group name through and back
    into the package directory at a version nobody reviewed. `check()` excepts
    only what `off_linux_distributions` names, which is not installed at all.
    """
    return {normalize(str(p["name"])) for p in _lock_packages(lock_path) if "name" in p}


def locked_versions(lock_path: Path | None = None) -> dict[str, set[str]]:
    """The version(s) the lock holds for each name, as `_version_key`s."""
    versions: dict[str, set[str]] = {}
    for package in _lock_packages(lock_path):
        if "name" in package:
            held = versions.setdefault(normalize(str(package["name"])), set())
            if "version" in package:
                held.add(_version_key(str(package["version"])))
    return versions


# Marker terms that are false wherever the domain layer installs (CI, Lambda).
_FALSE_ON_LINUX = {
    "sys_platform == 'win32'",
    "sys_platform == 'darwin'",
    "sys_platform == 'emscripten'",
    "platform_system == 'Windows'",
    "platform_system == 'Darwin'",
    "os_name == 'nt'",
    "implementation_name == 'PyPy'",
    "platform_python_implementation == 'PyPy'",
}


def _false_on_linux(marker: str) -> bool:
    """Only what can be told without a marker evaluator: a conjunction with a
    false term. Anything else counts as installed, which keeps it core's."""
    if " or " in marker:
        return False
    return any(term.strip() in _FALSE_ON_LINUX for term in marker.split(" and "))


def off_linux_distributions(lock_path: Path | None = None) -> set[str]:
    """Locked names that core never installs on Linux: every dependency on them
    is marked for another platform, or comes from such a package."""
    incoming: dict[str, list[tuple[str, str]]] = {}
    for package in _lock_packages(lock_path):
        edges = list(package.get("dependencies", []))
        for table in ("optional-dependencies", "dev-dependencies"):
            for group in package.get(table, {}).values():
                edges.extend(group)
        for edge in edges:
            incoming.setdefault(normalize(str(edge["name"])), []).append(
                (normalize(str(package["name"])), str(edge.get("marker", "")))
            )

    excluded: set[str] = set()
    while True:
        found = {
            name
            for name, edges in incoming.items()
            if all(parent in excluded or _false_on_linux(marker) for parent, marker in edges)
        }
        if found == excluded:
            return excluded
        excluded = found


def unmark_constraints(path: Path) -> None:
    """Drop the environment marker from every constraint whose name the export
    lists at one version, so that version holds on this platform too: `colorama
    ==0.4.6 ; sys_platform == 'win32'` constrains nothing on Linux, and a domain
    dependency needing colorama would float. A name listed at several versions
    keeps its markers, which are what tells them apart.
    """
    lines = path.read_text(encoding="utf-8").splitlines()
    pins: dict[int, tuple[str, str]] = {}
    versions: dict[str, set[str]] = {}
    for index, line in enumerate(lines):
        parsed = _parse_line(_strip_comment(line))
        if not isinstance(parsed, str):
            pins[index] = parsed
            versions.setdefault(normalize(parsed[0]), set()).add(_version_key(parsed[1]))
    for index, (name, version) in pins.items():
        if len(versions[normalize(name)]) == 1:
            lines[index] = f"{name}=={version}"
    path.write_text("".join(f"{line}\n" for line in lines), encoding="utf-8")


def requirement_files(domains_dir: Path | None = None) -> list[Path]:
    """Every domain requirements file, sorted. Empty for the base template,
    which ships no product domain."""
    root = domains_dir if domains_dir is not None else DOMAINS_DIR
    if not root.is_dir():
        return []
    return sorted(
        child / REQUIREMENTS_NAME
        for child in root.iterdir()
        if child.is_dir()
        and not child.name.startswith("_")
        and (child / REQUIREMENTS_NAME).is_file()
    )


def _strip_comment(line: str) -> str:
    return line.split("#", 1)[0].strip()


def _parse_line(raw: str) -> tuple[str, str] | str:
    """`(name, version)` for a valid pinned requirement, or an error string."""
    text = raw
    # Environment markers are legitimate and change nothing about provenance.
    if ";" in text:
        text = text.split(";", 1)[0].strip()
    if text.startswith("-"):
        return (
            f"option line {raw!r} is not allowed. A domain requirements file is data, "
            "not a program: index redirection (--index-url/--extra-index-url/"
            "--find-links), editable installs and nested -r/-c includes are all "
            "refused, because they move where the bytes come from without moving "
            "anything reviewable."
        )
    match = _PINNED_RE.match(text)
    if match is None:
        return (
            f"{raw!r} is not an exactly-pinned requirement. Write `name==version` "
            "(extras and environment markers are fine). Ranges, URLs, VCS refs and "
            "local paths are refused: this file IS the domain's lockfile, so it has "
            "to say precisely what ships. Generate it with `uv pip compile`."
        )
    return match.group("name"), match.group("version")


def check(
    domains_dir: Path | None = None,
    lock_path: Path | None = None,
) -> list[str]:
    """Every problem with the declared domain dependencies. Empty means valid."""
    errors: list[str] = []
    files = requirement_files(domains_dir)
    if not files:
        return errors

    locked = locked_versions(lock_path)
    off_linux = off_linux_distributions(lock_path)
    # normalized name -> (version, domain) of the first domain to claim it
    claimed: dict[str, tuple[str, str]] = {}

    for path in files:
        domain = path.parent.name
        for lineno, raw_line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            line = _strip_comment(raw_line)
            if not line:
                continue
            where = f"{domain}/{REQUIREMENTS_NAME}:{lineno}"
            parsed = _parse_line(line)
            if isinstance(parsed, str):
                errors.append(f"{where}: {parsed}")
                continue
            name, version = parsed
            key = normalize(name)

            if key in off_linux and key in locked:
                if _version_key(version) not in locked[key]:
                    errors.append(
                        f"{where}: {name}=={version} disagrees with uv.lock, which holds "
                        f"{name} at {', '.join(sorted(locked[key]))} for another platform. "
                        "Pin that version."
                    )
                    continue
            elif key in locked:
                errors.append(
                    f"{where}: {name!r} is already resolved in uv.lock, so it is a CORE "
                    "dependency and not a domain's to pin. Import it — it is already "
                    "installed. If the domain needs a different version, that is a "
                    "change to the core manifest, made deliberately and upstream, not "
                    "a package quietly replaced underneath the core API at deploy time."
                )
                continue

            previous = claimed.get(key)
            if previous is not None and _version_key(previous[0]) != _version_key(version):
                errors.append(
                    f"{where}: {name}=={version} conflicts with {name}=={previous[0]} "
                    f"declared by domain {previous[1]!r}. Two domains sharing a "
                    "dependency must agree on its version — only one copy reaches the "
                    "Lambda, and letting install order decide which is exactly the "
                    "silent substitution this check exists to prevent."
                )
                continue
            if previous is None:
                claimed[key] = (version, domain)

    return errors


# PEP 440's own permissive pattern, so every spelling it equates compares equal.
_VERSION_RE = re.compile(
    r"^v?(?:(?P<epoch>\d+)!)?(?P<release>\d+(?:\.\d+)*)"
    r"(?:[-_.]?(?P<pre>alpha|a|beta|b|preview|pre|c|rc)[-_.]?(?P<pre_n>\d+)?)?"
    r"(?:-(?P<post_bare>\d+)|[-_.]?(?P<post>post|rev|r)[-_.]?(?P<post_n>\d+)?)?"
    r"(?:[-_.]?(?P<dev>dev)[-_.]?(?P<dev_n>\d+)?)?"
    r"(?:\+(?P<local>[a-z0-9]+(?:[-_.][a-z0-9]+)*))?$"
)
_PRE_SPELLINGS = {"alpha": "a", "beta": "b", "c": "rc", "pre": "rc", "preview": "rc"}


def _version_key(version: str) -> str:
    """One spelling per PEP 440 version: `2024.01` is `2024.1`, `1.0.0-rc1` is
    `1rc1`. Text that is not a PEP 440 version is only lower-cased."""
    match = _VERSION_RE.match(version.strip().lower())
    if match is None:
        return version.strip().lower()
    release = [int(part) for part in match["release"].split(".")]
    while len(release) > 1 and release[-1] == 0:
        release.pop()
    key = ".".join(map(str, release))
    if int(match["epoch"] or 0):
        key = f"{int(match['epoch'])}!{key}"
    if match["pre"]:
        key += f"{_PRE_SPELLINGS.get(match['pre'], match['pre'])}{int(match['pre_n'] or 0)}"
    if match["post"] or match["post_bare"]:
        key += f".post{int(match['post_bare'] or match['post_n'] or 0)}"
    if match["dev"]:
        key += f".dev{int(match['dev_n'] or 0)}"
    if match["local"]:
        parts = re.split(r"[-_.]", match["local"])
        key += "+" + ".".join(str(int(p)) if p.isdigit() else p for p in parts)
    return key


def check_closure(
    resolved: Path,
    domains_dir: Path | None = None,
    lock_path: Path | None = None,
) -> list[str]:
    """Every distribution in `resolved` (the `uv pip compile` output for the
    domain files, constrained by the core export) that nothing pins.

    A version `uv.lock` holds is held by the constraint file. Anything else must
    be pinned in a domain file at the version that resolved. Comparing the
    version, not only the name, covers a lock entry or a pin whose environment
    marker excludes this platform: it does not hold the version here, so drift
    from it fails.
    """
    locked = locked_versions(lock_path)
    pinned: set[tuple[str, str]] = set()
    for path in requirement_files(domains_dir):
        for raw_line in path.read_text(encoding="utf-8").splitlines():
            parsed = _parse_line(_strip_comment(raw_line))
            if not isinstance(parsed, str):
                pinned.add((normalize(parsed[0]), _version_key(parsed[1])))

    errors: list[str] = []
    for raw_line in resolved.read_text(encoding="utf-8").splitlines():
        line = _strip_comment(raw_line)
        if not line:
            continue
        parsed = _parse_line(line)
        if isinstance(parsed, str):
            errors.append(f"resolved dependency: {parsed}")
            continue
        name, version = parsed
        key = normalize(name)
        held = locked.get(key)
        # A locked entry with no version (a dynamic workspace member) is core's.
        if held is not None and (not held or _version_key(version) in held):
            continue
        if (key, _version_key(version)) in pinned:
            continue
        if held:
            errors.append(
                f"{name}=={version} is needed by the domain layer, but uv.lock holds "
                f"{name} at {', '.join(sorted(held))} and that constraint did not apply "
                "on this platform, so its version could change without any commit. "
                "The core lock has to cover this platform."
            )
        else:
            errors.append(
                f"{name}=={version} is needed by the domain layer but is neither in "
                "uv.lock nor pinned in a domain requirements.txt, so its version could "
                f"change without any commit. Add `{name}=={version}` to the "
                f"{REQUIREMENTS_NAME} of the domain that needs it."
            )
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--check", action="store_true", help="validate; exit 1 on any error")
    group.add_argument("--list", action="store_true", help="print each requirements file")
    group.add_argument(
        "--unmark-constraints",
        type=Path,
        metavar="EXPORT",
        help="make single-version constraints apply on every platform",
    )
    group.add_argument(
        "--check-closure",
        type=Path,
        metavar="RESOLVED",
        help="exit 1 if the resolved closure holds anything unpinned",
    )
    args = parser.parse_args(argv)

    if args.list:
        for path in requirement_files():
            print(path)
        return 0
    if args.unmark_constraints:
        unmark_constraints(args.unmark_constraints)
        return 0

    errors = check() if args.check else check_closure(args.check_closure)
    if errors:
        print(
            "Product-domain dependency declarations are invalid (ADR-0022, #891):",
            file=sys.stderr,
        )
        for error in errors:
            print(f"  - {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(main())
