#!/usr/bin/env python3
"""Sign the API price table and commit it to the pricing branch, which installed apps check once a day.

The table comes from a commit (origin/develop by default), so only reviewed prices go out. The update key
signs it through sparkle_key.py, the signature is checked against the app's SUPublicEDKey the way the app
checks it, and the result is committed to the local pricing branch without touching the working tree.
--push publishes that branch.
"""
import argparse
import base64
import json
import plistlib
import re
import subprocess
import sys
import tempfile
from datetime import date, datetime
from pathlib import Path
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
import sparkle_key  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
TABLE = "native/Sources/PacerCore/Resources/history-pricing-v1.json"
NAME = "history-pricing-v1.signed"
MARKER = "pacer-pricing-ed25519:"
BRANCH = "pricing"
VERIFY = Path(__file__).with_name("sparkle-public-key.swift")
README = """# API price table

Codex Pacer checks `history-pricing-v1.signed` on this branch once a day while automatic update checks are on.
Its first line is an Ed25519 signature, by the update key, of the price table that follows.
`scripts/release/publish-pricing.py` on `develop` writes every commit here.
"""


def git(*arguments, data=None, text=True):
    return subprocess.run(["git", *arguments], cwd=ROOT, input=data, stdout=subprocess.PIPE, check=True,
                          text=text).stdout


def succeeds(*arguments):
    return subprocess.run(["git", *arguments], cwd=ROOT, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL).returncode == 0


def models(table):
    return {f"{entry['provider']}/{model}" for entry in table["models"] for model in entry["ids"]}


def validate_speeds(table):
    """Keep the optional speed fields readable by the schema 1 loader."""
    def factor(value):
        return type(value) in (int, float) and 1 <= value <= 100

    def validate_source(source, host):
        url = urlsplit(source.get("url", ""))
        checked = date.fromisoformat(source["checked"])
        if (url.scheme != "https" or url.hostname != host or url.username is not None
                or not url.path or checked.isoformat() != source["checked"] or source["checked"] > table["revision"]):
            raise SystemExit("Invalid included usage speed source.")

    credits = table.get("fastCreditsOnly")
    if credits is not None:
        if (not isinstance(credits, dict) or credits.get("provider") != "claude"
                or not any(source["provider"] == "claude" for source in table["sources"])):
            raise SystemExit("Invalid provider for Fast usage credits.")
        validate_source(credits, "code.claude.com")

    for model in table["models"]:
        fast = model.get("fastMultiplier")
        plan = model.get("planSpeed")
        if fast is not None and not factor(fast):
            raise SystemExit("Invalid Fast multiplier.")
        if plan is not None:
            if (model["provider"] != "codex" or fast is None or not isinstance(plan, dict)
                    or not factor(plan.get("fast")) or plan.get("ultrafast") is not None and not factor(plan["ultrafast"])):
                raise SystemExit("Invalid included usage speed factors.")
            validate_source(plan, "learn.chatgpt.com")
        if (model.get("longPrompt") or {}).get("ultrafastMultiplier") is not None:
            raise SystemExit("Long rates share the model's speed factors.")
        has_ultra = (plan or {}).get("ultrafast") is not None
        previous = None
        for rates in [model, *(model.get("changes") or [])]:
            ultra = rates.get("ultrafastMultiplier")
            if (ultra is not None) != has_ultra or has_ultra and not factor(ultra):
                raise SystemExit("Invalid or unmatched Ultrafast multiplier.")
            if rates is not model:
                start = datetime.fromisoformat(rates["from"].replace("Z", "+00:00"))
                if start.tzinfo is None or previous is not None and start <= previous:
                    raise SystemExit("Price changes must be in time order.")
                previous = start


def published(commit):
    line, _, body = git("show", f"{commit}:{NAME}", text=False).partition(b"\n")
    if not line.startswith(MARKER.encode()):
        raise SystemExit(f"The {BRANCH} branch holds an unsigned table.")
    return json.loads(body)


def sign(tools, body, public):
    with tempfile.TemporaryDirectory(prefix="pacer-pricing-") as folder:
        # sign_update treats a .xml file as an appcast; this one is plain bytes.
        path = Path(folder) / "table.json"
        path.write_bytes(body)
        output = sparkle_key.run(Path(tools) / "sign_update", path, capture=True)
        match = re.fullmatch(r'\s*sparkle:edSignature="([A-Za-z0-9+/]+=*)" length="(\d+)"\s*', output)
        if not match or int(match.group(2)) != len(body) or len(base64.b64decode(match.group(1), validate=True)) != 64:
            raise SystemExit("sign_update returned an unexpected signature.")
        subprocess.run(["xcrun", "swift", str(VERIFY), "--verify", public, match.group(1), str(path)], check=True)
        return match.group(1)


def commit(signed, parent, revision):
    entries = []
    for name, data in ((NAME, signed), ("README.md", README.encode()), (".gitattributes", b"* -text\n")):
        blob = git("hash-object", "-w", "--stdin", data=data, text=False).decode().strip()
        entries.append(f"100644 blob {blob}\t{name}\n")
    tree = git("mktree", data="".join(entries)).strip()
    return git("commit-tree", tree, *(["-p", parent] if parent else []),
               "-m", f"Publish the API price table of {revision}").strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tools", type=Path, required=True, help="Sparkle tools directory with sign_update")
    parser.add_argument("--ref", default="origin/develop", help="commit with the reviewed table (default: origin/develop)")
    parser.add_argument("--push", action="store_true", help=f"push the {BRANCH} branch to origin")
    options = parser.parse_args()

    git("fetch", "--quiet", "origin")
    feed = git("show", f"{options.ref}:native/Sources/PacerCore/HistoryPricingFeed.swift")
    if f'marker = "{MARKER}"' not in feed or f'fileName = "{NAME}"' not in feed or f"/{BRANCH}/{NAME}" not in feed:
        raise SystemExit("HistoryPricingFeed.swift reads a different file; update this script with it.")
    body = git("show", f"{options.ref}:{TABLE}", text=False)
    table = json.loads(body)
    revision = table.get("revision", "")
    if table.get("schema") != 1 or not re.fullmatch(r"\d{4}-\d\d-\d\d", revision):
        raise SystemExit("The table needs schema 1 and a YYYY-MM-DD revision.")

    try:
        validate_speeds(table)
    except (AttributeError, KeyError, TypeError, ValueError) as error:
        raise SystemExit(f"Invalid speed or dated price data: {error}") from error

    local, remote = f"refs/heads/{BRANCH}", f"refs/remotes/origin/{BRANCH}"
    has_local, has_remote = succeeds("rev-parse", "--verify", local), succeeds("rev-parse", "--verify", remote)
    if has_local and has_remote and not succeeds("merge-base", "--is-ancestor", remote, local):
        raise SystemExit(f"The local {BRANCH} branch does not contain origin/{BRANCH}; reconcile them first.")
    parent = git("rev-parse", local if has_local else remote).strip() if has_local or has_remote else None
    if parent:
        previous = published(parent)
        # Apps only take a newer revision, and a table without a published model would unprice records.
        if revision <= previous["revision"]:
            raise SystemExit(f"Revision {revision} is not newer than the published {previous['revision']}.")
        if dropped := models(previous) - models(table):
            raise SystemExit("The table drops published models: " + ", ".join(sorted(dropped)))
    if succeeds("cat-file", "-e", f"origin/main:{TABLE}"):
        # Released apps also refuse a table without every model they ship with.
        if dropped := models(json.loads(git("show", f"origin/main:{TABLE}", text=False))) - models(table):
            raise SystemExit("The table drops released models: " + ", ".join(sorted(dropped)))

    public = plistlib.loads(git("show", f"{options.ref}:native/Info.plist", text=False))["SUPublicEDKey"]
    signature = sign(options.tools, body, public)
    new = commit(f"{MARKER}{signature}\n".encode() + body, parent, revision)
    git("update-ref", local, new, parent if has_local else "")
    print(f"Committed the price table of {revision} to the local {BRANCH} branch ({new[:12]}).")
    if options.push:
        git("push", "origin", f"{local}:{local}")
        print("Pushed; installed apps pick it up within a day.")
    else:
        print(f"Publish it with: git push origin {BRANCH}")


if __name__ == "__main__":
    main()
