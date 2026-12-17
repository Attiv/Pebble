#!/usr/bin/env python3
"""Create a reproducible, source-only relay build kit. No env, data, logs or signing files."""
from pathlib import Path
import gzip, hashlib, io, subprocess, sys, tarfile
base="d04ba8e66e98b1e37319b6d1efdb835c3ee2c3c1"
here=Path(__file__).resolve().parent; repo=here.parents[2]
if len(sys.argv)!=2: raise SystemExit("usage: prepare-gmail-relay-source.py NEW-OUTPUT.tar.gz")
git=lambda *args:subprocess.check_output(["git","-C",str(repo),*args])
files={}
paths=[part for crate in ("core","crypto","store","mail") for part in ("crates/pebble-"+crate+"/Cargo.toml","crates/pebble-"+crate+"/src")]
with tarfile.open(fileobj=io.BytesIO(git("archive","--format=tar",base,"--",*paths))) as snap:
    for member in snap:
        if member.isdir(): continue
        assert member.isfile() and member.name.endswith((".rs",".toml",".sql")),member.name
        files[member.name]=snap.extractfile(member).read()
assert all(p in files for p in paths if p.endswith(".toml"))
def add(out,p):
    assert p.is_file() and not p.is_symlink(),p
    files[out]=p.read_bytes()
for name in ["config","db","dispatch","gmail_beta","gmail_beta_store","gmail_google","gmail_relay","gmail_relay_tests","gmail_store","http","imap_arrivals","jwt","main","watchers"]:
    f="apps/push-server/src/"+name+".rs";add(f,repo/f)
for out,path in [("Cargo.lock",here/"relay.Cargo.lock"),("Cargo.toml",here/"relay-workspace.toml"),("apps/push-server/Cargo.toml",here.parent/"Cargo.toml"),("BUILD.md",here/"GMAIL-RELAY.md")]:add(out,path)
files["SHA256SUMS"]=("".join(hashlib.sha256(data).hexdigest()+"  "+name+"\n" for name,data in sorted(files.items()))).encode()
with Path(sys.argv[1]).open("xb") as out, gzip.GzipFile(filename="",mode="wb",mtime=0,fileobj=out) as zipped,tarfile.open(fileobj=zipped,mode="w",format=tarfile.USTAR_FORMAT) as tar:
    for name,data in sorted(files.items()):
        info=tarfile.TarInfo("pebble-gmail-relay/"+name);info.mode=0o644;info.size=len(data);tar.addfile(info,io.BytesIO(data))
print("Source-only build kit:",len(files),"files")
