#!/usr/bin/env python3
"""Keeps one issue per vulnerability of the released image.

    vuln-issues.py <findings.json> <release>

findings.json comes from vuln-report.py --findings, <release> is a text such
as "v3.8.1 (go1.27.4)" for the issue body.

- A finding without an issue gets one, with the label "vulnerability" and
  assigned to the owner of the repository, so that GitHub sends a mail.
- A finding that already has an issue, open or closed, gets nothing: closing
  an issue by hand silences the finding.
- An open issue whose vulnerability is no longer found is closed.

An issue belongs to a vulnerability through a marker in its body, so titles
can be edited. Uses the gh CLI: GH_TOKEN and GITHUB_REPOSITORY must be set.
"""
import json
import os
import re
import subprocess
import sys

LABEL = "vulnerability"
MARKER = re.compile(r"<!-- vulnerability: (\S+) -->")


def gh(*args, check=True):
    result = subprocess.run(["gh", *args], capture_output=True, text=True, check=False)
    if check and result.returncode != 0:
        sys.exit(f"gh {' '.join(args[:3])} failed: {result.stderr.strip()}")
    return result


def main():
    findings_path, release = sys.argv[1], sys.argv[2]
    with open(findings_path, encoding="utf-8") as fh:
        findings = json.load(fh)
    owner = os.environ["GITHUB_REPOSITORY"].split("/")[0]

    gh("label", "create", LABEL, "--color", "B60205", "--force",
       "--description", "Vulnerability in the released image, opened by the nightly scan")
    issues = json.loads(gh("issue", "list", "--label", LABEL, "--state", "all", "--limit", "1000",
                           "--json", "number,state,body").stdout)
    known = {}
    for issue in issues:
        match = MARKER.search(issue.get("body") or "")
        if match:
            known.setdefault(match.group(1), []).append(issue)

    current = set()
    opened = 0
    for finding in findings:
        ids = set(finding["ids"]) | {finding["key"]}
        current |= ids
        if ids & set(known):
            continue
        title = f"{finding['key']}: {finding['package']}, fixed in {finding['fixed']}"
        body = "\n".join([
            f"<!-- vulnerability: {finding['key']} -->",
            f"The nightly scan found a vulnerability with an available fix in the released image, Traefik {release}.",
            "",
            "| | |",
            "|---|---|",
            f"| Vulnerability | {', '.join(finding['ids'])} |",
            f"| Summary | {finding['title'] or '-'} |",
            f"| Package | {finding['package']} {finding['installed']} |",
            f"| Fixed in | {finding['fixed']} |",
            f"| Severity | {finding['severity'] or '-'} |",
            f"| Found by | {', '.join(finding['sources'])} |",
            f"| Details | {finding['url'] or '-'} |",
            "",
            "The fix arrives with a Traefik release that is built with the fixed version; Renovate opens a pull request for it.",
            "This issue is closed automatically when the released image no longer has the vulnerability.",
            "Closing it by hand silences the finding: no new issue is opened for it.",
        ])
        created = gh("issue", "create", "--title", title, "--body", body, "--label", LABEL, "--assignee", owner, check=False)
        if created.returncode != 0:
            # The owner is an organization: no assignee.
            created = gh("issue", "create", "--title", title, "--body", body, "--label", LABEL)
        print(f"opened {created.stdout.strip()} for {finding['key']}")
        opened += 1

    closed = 0
    for key, key_issues in known.items():
        if key in current:
            continue
        for issue in key_issues:
            if issue["state"] != "OPEN":
                continue
            gh("issue", "close", str(issue["number"]), "--comment",
               f"No longer found in the released image, Traefik {release}.")
            print(f"closed #{issue['number']} for {key}")
            closed += 1
    print(f"{len(findings)} findings, {opened} issues opened, {closed} closed")


if __name__ == "__main__":
    main()
