#!/usr/bin/env python3
"""Fail if an image contains a license outside ci/allowed-licenses.txt.

usage: licenses.py <trivy-license-report.json> [allowed-licenses.txt]
The report comes from `trivy image --scanners license --format json`.
SPDX expressions are split into identifiers; every identifier must be allowed.
"""
import json
import re
import sys


def allowed_set(path):
    out = set()
    for line in open(path):
        name = line.split("#", 1)[0].strip()
        if name:
            out.add(name.lower())
    return out


def main(report, allowed_path="ci/allowed-licenses.txt"):
    allowed = allowed_set(allowed_path)
    data = json.load(open(report))
    bad = {}
    total = 0
    for result in data.get("Results", []) or []:
        for lic in result.get("Licenses", []) or []:
            total += 1
            for ident in re.split(r"\s+(?:AND|OR|WITH)\s+|[()]", lic["Name"]):
                ident = ident.strip()
                if ident and ident.lower() not in allowed:
                    where = lic.get("PkgName") or lic.get("FilePath") or result.get("Target", "?")
                    bad.setdefault(ident, set()).add(where)
    if bad:
        for ident, where in sorted(bad.items()):
            print(f"::error::license not allowed: {ident} ({', '.join(sorted(where))[:300]})")
        sys.exit(1)
    print(f"licenses ok: {total} findings, all allowed")


if __name__ == "__main__":
    main(*sys.argv[1:])
