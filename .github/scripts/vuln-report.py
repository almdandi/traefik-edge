#!/usr/bin/env python3
"""Turns the output of scan.sh into a summary, a list of findings and a verdict.

    vuln-report.py --govulncheck new.json [--govulncheck-base old.json]
                   --trivy trivy.json [--summary FILE] [--findings FILE]
                   [--fail-on trivy] [--fail-on govulncheck-new]

A finding is
  - from Trivy: every vulnerability in its report (scan.sh asks only for HIGH
    and CRITICAL with a fix, minus .trivyignore),
  - from govulncheck: a vulnerability with a fixed version whose vulnerable
    function is in the binary. Vulnerabilities that only match a module or a
    package of the binary are listed as "not reachable" and are no findings.

--fail-on trivy            exit 1 if Trivy has a finding
--fail-on govulncheck-new  exit 1 if govulncheck has a finding that the base
                           binary (--govulncheck-base) does not have

--findings writes the findings as JSON, one entry per vulnerability. The same
vulnerability reported by both tools is one entry; its key is the CVE number
if there is one.
"""
import argparse
import json
import sys


def read_stream(path):
    """govulncheck -format json: JSON objects one after the other."""
    decoder = json.JSONDecoder()
    with open(path, encoding="utf-8") as fh:
        text = fh.read()
    pos = 0
    while True:
        while pos < len(text) and text[pos].isspace():
            pos += 1
        if pos >= len(text):
            return
        message, pos = decoder.raw_decode(text, pos)
        yield message


def read_govulncheck(path):
    """Returns ({id: entry} for reachable vulnerabilities with a fix, other ids)."""
    osv, reachable, fixed, where = {}, set(), {}, {}
    seen = set()
    for message in read_stream(path):
        if "osv" in message:
            osv[message["osv"]["id"]] = message["osv"]
        elif "finding" in message:
            finding = message["finding"]
            vuln_id = finding["osv"]
            seen.add(vuln_id)
            frame = (finding.get("trace") or [{}])[0]
            if finding.get("fixed_version"):
                fixed[vuln_id] = finding["fixed_version"]
            if frame.get("function"):
                reachable.add(vuln_id)
                package = frame.get("package") or frame.get("module") or ""
                where[vuln_id] = (package, frame.get("version") or "")
            else:
                where.setdefault(vuln_id, (frame.get("module") or "", frame.get("version") or ""))
    findings = {}
    for vuln_id in sorted(reachable):
        if vuln_id not in fixed:
            continue
        entry = osv.get(vuln_id, {})
        aliases = entry.get("aliases") or []
        cves = sorted(a for a in aliases if a.startswith("CVE-"))
        findings[vuln_id] = {
            "key": cves[0] if cves else vuln_id,
            "ids": sorted({vuln_id, *aliases}),
            "package": where[vuln_id][0],
            "installed": where[vuln_id][1],
            "fixed": fixed[vuln_id],
            "severity": "",
            "title": entry.get("summary") or "",
            "url": f"https://pkg.go.dev/vuln/{vuln_id}",
            "sources": ["govulncheck"],
        }
    return findings, sorted(seen - set(findings))


def read_trivy(path):
    with open(path, encoding="utf-8") as fh:
        report = json.load(fh)
    findings = {}
    for result in report.get("Results") or []:
        for vuln in result.get("Vulnerabilities") or []:
            vuln_id = vuln["VulnerabilityID"]
            findings[vuln_id] = {
                "key": vuln_id,
                "ids": [vuln_id],
                "package": vuln.get("PkgName") or "",
                "installed": vuln.get("InstalledVersion") or "",
                "fixed": vuln.get("FixedVersion") or "",
                "severity": vuln.get("Severity") or "",
                "title": vuln.get("Title") or "",
                "url": vuln.get("PrimaryURL") or "",
                "sources": ["trivy"],
            }
    return findings


def merge(go_findings, trivy_findings):
    """One entry per vulnerability, keyed by CVE where known."""
    merged = {}
    for finding in list(go_findings.values()) + list(trivy_findings.values()):
        match = next((m for m in merged.values() if set(m["ids"]) & set(finding["ids"])), None)
        if match is None:
            merged[finding["key"]] = dict(finding)
            continue
        match["ids"] = sorted(set(match["ids"]) | set(finding["ids"]))
        match["sources"] = sorted(set(match["sources"]) | set(finding["sources"]))
        for field in ("severity", "title", "fixed", "package", "installed", "url"):
            match[field] = match[field] or finding[field]
    return [merged[key] for key in sorted(merged)]


def cell(text):
    return str(text).replace("|", "\\|").replace("\n", " ")


def table(findings):
    lines = ["| Vulnerability | Package | Installed | Fixed in | Severity | Found by |", "|---|---|---|---|---|---|"]
    for f in findings:
        name = f"[{f['key']}]({f['url']})" if f["url"] else f["key"]
        lines.append(
            f"| {name} {cell(f['title'])} | {cell(f['package'])} | {cell(f['installed'])} "
            f"| {cell(f['fixed'])} | {cell(f['severity']) or '-'} | {', '.join(f['sources'])} |"
        )
    return lines


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--govulncheck", required=True)
    parser.add_argument("--govulncheck-base")
    parser.add_argument("--trivy", required=True)
    parser.add_argument("--summary")
    parser.add_argument("--findings")
    parser.add_argument("--fail-on", action="append", default=[], choices=["trivy", "govulncheck-new"])
    args = parser.parse_args()

    go_findings, go_other = read_govulncheck(args.govulncheck)
    trivy_findings = read_trivy(args.trivy)
    findings = merge(go_findings, trivy_findings)

    new_ids = None
    if args.govulncheck_base:
        base_findings, _ = read_govulncheck(args.govulncheck_base)
        new_ids = sorted(set(go_findings) - set(base_findings))

    reasons = []
    if "trivy" in args.fail_on and trivy_findings:
        reasons.append(f"Trivy: {len(trivy_findings)} HIGH/CRITICAL vulnerabilities with a fix: " + ", ".join(sorted(trivy_findings)))
    if "govulncheck-new" in args.fail_on and new_ids:
        reasons.append("govulncheck: not in the image of the base branch: " + ", ".join(new_ids))

    out = ["### Vulnerabilities", ""]
    if findings:
        out += [f"{len(findings)} with a fix available:", ""] + table(findings) + [""]
    else:
        out += ["None with a fix available.", ""]
    if new_ids is not None:
        out += [
            "Compared with the base branch, govulncheck reports "
            + (f"new: {', '.join(new_ids)}." if new_ids else "nothing new."),
            "",
        ]
    if go_other:
        out += [
            f"govulncheck also matched {len(go_other)} vulnerabilities whose vulnerable function is not in "
            "the binary or that have no fix yet: " + ", ".join(go_other) + ".",
            "",
        ]
    if reasons:
        out += ["**Failed:**", ""] + [f"- {r}" for r in reasons] + [""]
    text = "\n".join(out)

    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as fh:
            fh.write(text + "\n")
    else:
        print(text)
    if args.findings:
        with open(args.findings, "w", encoding="utf-8") as fh:
            json.dump(findings, fh, indent=2)
    for reason in reasons:
        print(f"::error::{reason}")
    return 1 if reasons else 0


if __name__ == "__main__":
    sys.exit(main())
