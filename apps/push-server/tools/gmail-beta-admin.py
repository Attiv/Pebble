#!/usr/bin/env python3
"""Prepare owner-only Pebble Gmail trial credentials locally. Never prints secrets."""
from pathlib import Path
import argparse
import base64
import getpass
import hashlib
import json
import os
import re
import secrets
import stat
import sys
import time

CALLBACK = "https://pebble-gmail-beta.vitta.eu.org/v1/gmail/oauth/callback"
SHA = re.compile(r"[a-f0-9]{64}")
EMAIL = re.compile(r"[a-z0-9][a-z0-9.]{0,62}@gmail\.com")
CLIENT = re.compile(r"[0-9]+-[a-z0-9_-]+\.apps\.googleusercontent\.com")
SECRET = re.compile(r"[a-zA-Z0-9_.-]{24,128}")


def sha(value):
    if isinstance(value, str):
        value = value.encode("utf-8")
    return hashlib.sha256(value).hexdigest()


def private_dir(path):
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or (info.st_mode & 0o077):
        raise ValueError("use a real private directory (0700)")
    return path


def read_private(path, limit=4096):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        info = os.fstat(f.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or (info.st_mode & 0o077) or info.st_size > limit:
            raise ValueError("use an owner-only regular input file (0600)")
        data = f.read(limit+1)
        if len(data) > limit:
            raise ValueError("input too large")
        return data


def write_new(path, value):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(value.encode() if isinstance(value, str) else value)
        f.flush()
        os.fsync(f.fileno())


def import_oauth(filename, output, expected_client):
    obj = json.loads(read_private(filename, 8192))
    if set(obj) != {"web"} or not isinstance(obj["web"],dict):
        raise ValueError("not a Google Web client export")
    web = obj["web"]
    client = web.get("client_id")
    secret = web.get("client_secret")
    if (
        not isinstance(client,str) or not CLIENT.fullmatch(client)
        or client != expected_client
        or web.get("project_id") != "pebble-gmail-invite-beta"
        or web.get("redirect_uris") != [CALLBACK]
        or web.get("javascript_origins",[]) != []
        or not isinstance(secret,str) or not SECRET.fullmatch(secret)
    ):
        raise ValueError("incorrect beta project/client/redirect; nothing written")
    dest = private_dir(output)
    write_new(dest / "oauth-client-id", client+"\n")
    write_new(dest / "oauth-client-secret", secret+"\n")


def invites(hashes, invitations, output, now=None):
    allowed = set(bytes(hashes).decode().splitlines())
    if not 1 <= len(allowed) <= 3 or not all(SHA.fullmatch(x) for x in allowed):
        raise ValueError("expected one to three approved Gmail identity digests")
    if not 1 <= len(invitations) <= 3:
        raise ValueError("expected one to three approved test invitations")
    current = int(time.time()) if now is None else now
    dest=private_dir(output)
    rows = []
    codes= []
    used_mails=set()
    identities=set()
    for member in invitations:
        if set(member) != {"email","pair"}:
            raise ValueError("expected exact email and device pair")
        email=member["email"].strip().lower()
        match=re.fullmatch(r"pb1\.([a-f0-9]{64})\.([a-f0-9]{64})",member["pair"].strip())
        if not match or not EMAIL.fullmatch(email) or sha(email) not in allowed or email in used_mails or match.groups() in identities:
            raise ValueError("unapproved or duplicate mailbox/device; nothing written")
        key,account=match.groups()
        identities.add(match.groups())
        used_mails.add(email)
        code=secrets.token_bytes(32)
        binding=sha(f"pebble-invite-v2\0{key}\0{account}\0{email}")
        rows.append({"device":key,"account":account,"binding":binding,
          "invite_hash":sha(code),"expires":current+3600})
        codes.append(base64.urlsafe_b64encode(code).decode().rstrip("="))
    write_new(dest / "gmail-bindings", "".join(row["binding"]+"\n" for row in rows))
    write_new(dest / "gmail-enrollment.json", json.dumps(rows, separators=(",", ":"))+"\n")
    for i,code in enumerate(codes,1):
        write_new(dest / f"invitation-{i}.txt", code+"\n")


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    sub=parser.add_subparsers(dest="command", required=True)
    oauth=sub.add_parser("oauth")
    oauth.add_argument("--export",required=True,type=Path)
    oauth.add_argument("--expected-public-id",required=True)
    oauth.add_argument("--private-output",required=True,type=Path)
    invite=sub.add_parser("invite")
    invite.add_argument("--approved-digests",required=True,type=Path)
    invite.add_argument("--pairs",type=Path)
    invite.add_argument("--private-output",required=True,type=Path)
    args=parser.parse_args()
    if args.command=="oauth":
        import_oauth(args.export,args.private_output,args.expected_public_id)
        print("Scoped beta Web OAuth files prepared. No credential printed.")
    else:
        if args.pairs is not None:
            pairs=json.loads(read_private(args.pairs))
        else:
            pairs=[{"email":getpass.getpass("Approved Gmail address: "), "pair":input("Gathered device pairing identifier: ")}]
        invites(read_private(args.approved_digests),pairs,args.private_output)
        print("Scoped one-time invitation files prepared. No code printed.")


if __name__ == "__main__":
    try:
        main()
    except (ValueError,TypeError,OSError,KeyError,AttributeError):
        # A path/JSON error can contain private data. Print neither the path nor the repr.
        print("Secure setup refused: verify the exact trial client/approved inputs and permissions; do not share these files.",file=sys.stderr)
        sys.exit(2)

