#!/usr/bin/env python3
"""Build matrix from versions.yml.

Prints a JSON list of branches to build (for GitHub Actions `fromJson`).
Fails on malformed entries or base images missing on Docker Hub; skips
branches past their last build day with a warning (::warning:: annotation).

usage: matrix.py [versions.yml] [--date YYYY-MM-DD] [--offline]
"""
import datetime
import json
import sys
import urllib.error
import urllib.request

import yaml

REQUIRED = ("php", "version", "alpine", "status", "security_eol", "alpine_eol")
EXT = ("composer", "redis", "mongodb", "xdebug")


def warn(msg):
    print(f"::warning::{msg}", file=sys.stderr)


def error(msg):
    print(f"::error::{msg}", file=sys.stderr)
    sys.exit(1)


def as_date(value, field, branch):
    if isinstance(value, datetime.date):
        return value
    try:
        return datetime.date.fromisoformat(str(value))
    except ValueError:
        error(f"{branch}: {field} is not a date: {value!r}")


def plus_years(d, years):
    try:
        return d.replace(year=d.year + years)
    except ValueError:  # Feb 29
        return d.replace(year=d.year + years, day=28)


def tag_exists(tag):
    url = f"https://hub.docker.com/v2/repositories/library/php/tags/{tag}"
    req = urllib.request.Request(url, headers={"User-Agent": "fpmstack-ci"})
    try:
        with urllib.request.urlopen(req, timeout=30):
            return True
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return False
        raise


def newest_patch(branch, alpine):
    """Highest php:<branch>.N-fpm-alpine<alpine> tag on Docker Hub, as a version string."""
    # New patch releases are the most recently updated tags: two pages sorted by
    # last_updated are enough (deep pagination gets 403 from Docker Hub).
    url = ("https://hub.docker.com/v2/repositories/library/php/tags"
           f"?page_size=100&ordering=last_updated&name={branch}.")
    suffix = f"-fpm-alpine{alpine}"
    best = None
    pages = 0
    while url and pages < 2:
        pages += 1
        req = urllib.request.Request(url, headers={"User-Agent": "fpmstack-ci"})
        with urllib.request.urlopen(req, timeout=30) as r:
            page = json.load(r)
        for t in page["results"]:
            name = t["name"]
            if not name.endswith(suffix):
                continue
            ver = name[: -len(suffix)]
            parts = ver.split(".")
            if len(parts) == 3 and all(p.isdigit() for p in parts) and ver.startswith(f"{branch}."):
                key = [int(p) for p in parts]
                if best is None or key > best[0]:
                    best = (key, ver)
        url = page.get("next")
    return best[1] if best else None


def main(argv):
    path, today, offline = "versions.yml", datetime.date.today(), False
    args = iter(argv)
    for a in args:
        if a == "--date":
            today = datetime.date.fromisoformat(next(args))
        elif a == "--offline":
            offline = True
        else:
            path = a

    with open(path) as f:
        data = yaml.safe_load(f)
    defaults = data.get("defaults", {})
    out, seen = [], set()

    for b in data["branches"]:
        name = b.get("php", "?")
        for k in REQUIRED:
            if k not in b:
                error(f"{name}: missing {k}")
        if name in seen:
            error(f"{name}: duplicate branch")
        seen.add(name)
        if b["status"] not in ("supported", "frozen"):
            error(f"{name}: unknown status {b['status']!r}")
        if not str(b["version"]).startswith(f"{name}."):
            error(f"{name}: version {b['version']} is not in branch {name}")

        sec = as_date(b["security_eol"], "security_eol", name)
        alp = as_date(b["alpine_eol"], "alpine_eol", name)
        php_until = plus_years(sec, 2) if b["status"] == "frozen" else sec
        until = min(php_until, alp)

        if b["status"] == "supported" and sec < today:
            warn(f"PHP {name}: security support ended {sec}, mark it frozen")
        if until < today:
            warn(f"PHP {name}: past its last build day {until}, skipped")
            continue
        if (until - today).days <= 60:
            why = "Alpine branch ends" if alp <= php_until else "support window ends"
            warn(f"PHP {name}: last build day {until} ({why})")

        base = f"{b['version']}-fpm-alpine{b['alpine']}"
        if not offline:
            if not tag_exists(base):
                error(f"PHP {name}: php:{base} not found on Docker Hub")
            newest = newest_patch(name, b["alpine"])
            if newest and [int(p) for p in newest.split(".")] > [int(p) for p in str(b["version"]).split(".")]:
                warn(f"PHP {name}: {newest} is available on Alpine {b['alpine']}, versions.yml has {b['version']}")

        entry = {
            "php": name,
            "version": str(b["version"]),
            "alpine": str(b["alpine"]),
            "status": b["status"],
            "until": until.isoformat(),
        }
        for k in EXT:
            entry[k] = str(b.get(k, defaults.get(k, "")))
        out.append(entry)

    supported = [e for e in out if e["status"] == "supported"]
    newest = max(supported, key=lambda e: [int(x) for x in e["php"].split(".")], default=None)
    for e in out:
        e["latest"] = e is newest
    print(json.dumps(out))


if __name__ == "__main__":
    main(sys.argv[1:])
