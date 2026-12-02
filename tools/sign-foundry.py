#!/usr/bin/env python3
"""Sign a hosted CI artifact on macOS. Never build, install or change an App ID."""
import argparse
import datetime as dt
import hashlib
import html
import json
import os
import pathlib as pl
import plistlib
import re
import shutil
import subprocess
import tempfile
import urllib.parse
import urllib.request
import zipfile

APP = "com.henge.app"
HELPER = APP + ".JITHelper"
MEM = "com.apple.developer.kernel.increased-memory-limit"
VA = "com.apple.developer.kernel.extended-virtual-addressing"
DEBUG = "get-task-allow"

def cmd(*args):
    try:
        return subprocess.run(args, check=True, capture_output=True, timeout=90).stdout
    except subprocess.CalledProcessError as e:
        print("COMMAND_FAILED", args[0], "exit", e.returncode)
        print(e.stderr.decode(errors="replace"))
        raise

def digest(path, algo="sha256"):
    with path.open("rb") as stream:
        h = hashlib.new(algo)
        for chunk in iter(lambda: stream.read(1024*1024), b""):
            h.update(chunk)
        return h.hexdigest()

def allows(pattern, value):
    return isinstance(pattern, str) and (pattern == value or (
        pattern.endswith("*") and pattern.count("*") == 1 and value.startswith(pattern[:-1])))

def read_profiles(dirs):
    seen = set()
    for directory in dirs:
        for path in sorted(pl.Path(directory).expanduser().glob("*.mobileprovision")):
            raw = cmd("/usr/bin/security", "cms", "-D", "-i", str(path))
            profile = plistlib.loads(raw)
            if profile["UUID"] not in seen:
                seen.add(profile["UUID"])
                yield path, profile

def candidates(profiles, identities, bundle, device, main, shared=False):
    accepted = []
    for path, p in profiles:
        ent = p["Entitlements"]
        expires = p["ExpirationDate"].replace(tzinfo=dt.timezone.utc)
        errors = []
        if expires <= dt.datetime.now(dt.timezone.utc): errors.append("expired")
        if device not in p.get("ProvisionedDevices", []): errors.append("device not authorized")
        if ent.get(DEBUG) is not True: errors.append("get-task-allow not authorized")
        if main:
            for key in (MEM, VA):
                if ent.get(key) is not True: errors.append(key + " not authorized")
        certs = {hashlib.sha1(c).hexdigest().upper() for c in p.get("DeveloperCertificates", [])}
        available = sorted(certs.intersection(identities))
        if not available: errors.append("no profile-authorized usable signing identity")
        prefixes = p.get("ApplicationIdentifierPrefix", [])
        teams = p.get("TeamIdentifier", [])
        team = ent.get("com.apple.developer.team-identifier")
        if team not in teams: errors.append("inconsistent team identifier")
        for prefix in prefixes:
            app_id = prefix + "." + bundle
            e = list(errors)
            signed_id = app_id
            if not allows(ent.get("application-identifier"), app_id):
                profile_id = ent.get("application-identifier")
                if shared and isinstance(profile_id, str) and profile_id.startswith(prefix + ".") and "*" not in profile_id:
                    # User-requested compatibility experiment, based on their installed
                    # shared-profile reference. The original bundle ID is unchanged.
                    # This is NOT evidence that iOS will accept this target or extension.
                    signed_id = profile_id
                else:
                    e.append("App ID " + str(profile_id) + " does not authorize " + app_id)
            if not any(allows(g, app_id) for g in ent.get("keychain-access-groups", [])):
                e.append("default Keychain group not authorized")
            print(json.dumps({"target":bundle,"profile_uuid":p["UUID"],"path":str(path),
                "expires":expires.isoformat(),"certificates":available,"rejections":e}))
            if not e:
                signed = {"application-identifier":signed_id,"com.apple.developer.team-identifier":team,
                          "keychain-access-groups":[app_id],DEBUG:True}
                if main: signed.update({MEM:True,VA:True})
                for cert in available:
                    accepted.append((path,p,cert,prefix,team,signed))
    return accepted

def choose(profiles, identities, device, shared=False):
    main = candidates(profiles, identities, APP, device, True, shared)
    helper = candidates(profiles, identities, HELPER, device, False, shared)
    for m in main:
        for h in helper:
            if m[2:5] == h[2:5]:
                return m,h
    raise SystemExit("PROVISIONING_REFUSED: no compatible app and extension development profiles with a common authorized identity, prefix and team")

def checked_zip(ipa):
    # Refuse traversal, duplicate paths and escaping symlinks before macOS ditto extraction.
    with zipfile.ZipFile(ipa) as z:
        names = set()
        symlinks = set()
        for entry in z.infolist():
            p = pl.PurePosixPath(entry.filename)
            if p.is_absolute() or ".." in p.parts or not p.parts or p.parts[0] != "Payload":
                raise ValueError("Unsafe archive entry: "+entry.filename)
            name = str(p)
            if name in names: raise ValueError("Duplicate archive entry: "+name)
            names.add(name)
            if (entry.external_attr >> 16) & 0o170000 == 0o120000:
                symlinks.add(p)
                target = z.read(entry).decode()
                if pl.PurePosixPath(target).is_absolute() or ".." in pl.PurePosixPath(target).parts:
                    raise ValueError("Unsafe symlink: "+name)
                dest = os.path.normpath(str(p.parent / target))
                if not dest.startswith("Payload/Henge.app/"):
                    raise ValueError("Escaping symlink: "+name)
        for name in names:
            if any(parent in symlinks for parent in pl.PurePosixPath(name).parents):
                raise ValueError("Archive entry descends through symlink: "+name)
        bad = z.testzip()
        if bad: raise ValueError("CRC failure: "+bad)

def bundle_info(bundle, expected):
    info = plistlib.loads((bundle/"Info.plist").read_bytes())
    if info["CFBundleIdentifier"] != expected: raise ValueError("Unexpected bundle ID: "+str(info))
    exe = bundle/info["CFBundleExecutable"]
    if not exe.is_file() or not os.access(exe,os.X_OK): raise ValueError("Missing executable: "+str(exe))
    cmd("/usr/bin/xcrun","lipo",str(exe),"-verify_arch","arm64")
    platform = cmd("/usr/bin/xcrun","vtool","-show-build",str(exe)).decode()
    if not re.search(r"^\s*platform\s+(IOS|2)\s*$",platform,re.MULTILINE):
        raise ValueError("Not an iOS device binary: "+str(exe))
    return info

def targets(app):
    found = list(app.glob("PlugIns/*.appex"))
    if len(found)!=1 or found[0].name!="HengeJITHelper.appex":
        raise ValueError("Unexpected extension inventory: "+str(found))
    bundle_info(app, APP)
    bundle_info(found[0], HELPER)
    return found[0]

def sign_bundle(bundle, selected, directory):
    path, p, cert, _, _, ent = selected
    shutil.copy2(path,bundle/"embedded.mobileprovision")
    entfile = directory/(bundle.name+".entitlements")
    entfile.write_bytes(plistlib.dumps(ent))
    cmd("/usr/bin/codesign","--force","--sign",cert,"--timestamp=none","--entitlements",str(entfile),str(bundle))

def verify_bundle(bundle, selected):
    path,p,cert,_,_,ent = selected
    cmd("/usr/bin/codesign","--verify","--strict","--verbose=4",str(bundle))
    actual = plistlib.loads(cmd("/usr/bin/codesign","-d","--entitlements",":-",str(bundle)))
    if actual != ent: raise ValueError("Signed entitlement mismatch: "+str(bundle))
    if (bundle/"embedded.mobileprovision").read_bytes()!=path.read_bytes():
        raise ValueError("Embedded profile mismatch: "+str(bundle))
    with tempfile.TemporaryDirectory() as temp:
        prefix = str(pl.Path(temp)/"cert")
        cmd("/usr/bin/codesign","-d","--extract-certificates="+prefix,str(bundle))
        if digest(pl.Path(prefix+"0"),"sha1").upper()!=cert: raise ValueError("Signed certificate mismatch")
    details = subprocess.run(["/usr/bin/codesign","-dv",str(bundle)],capture_output=True,check=True,timeout=30)
    identifier = plistlib.loads((bundle/"Info.plist").read_bytes())["CFBundleIdentifier"]
    display = details.stderr.decode(errors="replace") + details.stdout.decode(errors="replace")
    if "Identifier="+identifier not in display.splitlines(): raise ValueError("CodeDirectory identifier mismatch")
    if "TeamIdentifier="+selected[4] not in display.splitlines(): raise ValueError("CodeDirectory team mismatch")
    return {"bundle":bundle.name,"bundle_id":identifier,"profile_uuid":p["UUID"],"certificate":cert,"entitlements":actual}

def publish(ipa, info, report, public, base, lan):
    if urllib.parse.urlparse(base).scheme!="https": raise ValueError("HTTPS OTA base required")
    base=base.rstrip("/")+"/"
    release=ipa.stem
    manifest_name=release+".plist"
    page_name=release+".html"
    filenames=[ipa.name,manifest_name,page_name,ipa.name+".sha256",ipa.name+".verification.json"]
    public.mkdir(parents=True,exist_ok=True)
    if any((public/name).exists() for name in filenames): raise FileExistsError("Immutable release already exists")
    ipa_url=base+urllib.parse.quote(ipa.name)
    manifest_url=base+urllib.parse.quote(manifest_name)
    manifest=plistlib.dumps({"items":[{"assets":[{"kind":"software-package","url":ipa_url}],
        "metadata":{"bundle-identifier":APP,"bundle-version":info["CFBundleVersion"],"kind":"software","title":"Foundry"}}]})
    install="itms-services://?action=download-manifest&url="+urllib.parse.quote(manifest_url,safe="")
    page=('<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">'
          '<title>Foundry</title><h1>Foundry '+html.escape(str(info["CFBundleVersion"]))+'</h1><p>Experimental shared-profile signing; iOS acceptance and JIT are not established.</p><p><a href="'+
          html.escape(install,quote=True)+'">Install Foundry</a></p><p>Physical installation is not yet verified.</p>').encode()
    # Only remove files this invocation created if publication fails; existing releases are immutable.
    created=[]
    def write_new(name, data):
        target=public/name
        with target.open("xb") as out:
            created.append(target)
            out.write(data)
    try:
        with (public/ipa.name).open("xb") as out,ipa.open("rb") as src:
            created.append(public/ipa.name)
            shutil.copyfileobj(src,out)
        write_new(manifest_name, manifest)
        with urllib.request.urlopen(manifest_url,timeout=30) as response:
            if response.status!=200 or response.read()!=manifest: raise ValueError("HTTPS manifest mismatch")
        with urllib.request.urlopen(ipa_url,timeout=90) as response:
            if response.status!=200: raise ValueError("HTTPS IPA download failed")
            h=hashlib.sha256()
            for block in iter(lambda:response.read(1024*1024),b""): h.update(block)
            if h.hexdigest()!=report["sha256"]: raise ValueError("HTTPS IPA checksum mismatch")
        write_new(page_name, page)
        url=lan.rstrip("/")+"/"+urllib.parse.quote(page_name)
        with urllib.request.urlopen(url,timeout=30) as response:
            if response.status!=200 or response.read()!=page: raise ValueError("LAN installer page mismatch")
        report.update({"https_manifest":manifest_url,"https_ipa":ipa_url,"lan_installer":url,"https_checksum_match":True})
        write_new(ipa.name+".sha256",(report["sha256"]+"  "+ipa.name+"\n").encode())
        write_new(ipa.name+".verification.json",json.dumps(report,indent=2).encode())
    except Exception:
        for path in reversed(created): path.unlink()
        raise
    print("SAFARI_INSTALL_URL="+url)

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("--profile-dir",action="append",required=True)
    parser.add_argument("--device-udid",required=True)
    parser.add_argument("--preflight",action="store_true")
    parser.add_argument("--shared-profile-experiment",action="store_true",
        help="Explicitly allow the existing profile's literal application-identifier to differ from the bundle ID; installability is unverified")
    parser.add_argument("--publish-only",action="store_true",help="Revalidate an already signed release and retry OTA without signing again")
    parser.add_argument("--run-id",type=int)
    parser.add_argument("--ipa",type=pl.Path)
    parser.add_argument("--sha256")
    parser.add_argument("--commit")
    parser.add_argument("--output-dir",type=pl.Path)
    parser.add_argument("--publish-dir",type=pl.Path)
    parser.add_argument("--https-base")
    parser.add_argument("--lan-base")
    args=parser.parse_args()
    identities=set(re.findall(r"\b[0-9A-F]{40}\b",cmd("/usr/bin/security","find-identity","-v","-p","codesigning").decode()))
    selected=choose(list(read_profiles(args.profile_dir)),identities,args.device_udid,args.shared_profile_experiment)
    print("SHARED_PROFILE_EXPERIMENT_NOT_DEVICE_VERIFIED" if args.shared_profile_experiment else "PROVISIONING_AUTHORIZED",json.dumps([{"profile":s[1]["UUID"],"certificate":s[2],"target":s[5]["application-identifier"]} for s in selected]))
    if args.preflight:return
    if args.publish_only:
        if not all((args.ipa,args.sha256,args.commit,args.publish_dir,args.https_base,args.lan_base)):
            parser.error("publish-only requires signed IPA, checksum, commit and publication endpoints")
        if digest(args.ipa)!=args.sha256.lower():raise ValueError("Signed IPA checksum mismatch")
        checked_zip(args.ipa)
        with tempfile.TemporaryDirectory() as t:
            cmd("/usr/bin/ditto","-x","-k",str(args.ipa),t)
            app=pl.Path(t)/"Payload/Henge.app"
            helper=targets(app)
            info=bundle_info(app,APP)
            if info.get("HengeBuildCommit")!=args.commit[:12]:raise ValueError("Source commit mismatch")
            cmd("/usr/bin/codesign","--verify","--deep","--strict","--verbose=4",str(app))
            evidence=[verify_bundle(app,selected[0]),verify_bundle(helper,selected[1])]
        report={"commit":args.commit,"run_id":args.run_id,"sha256":digest(args.ipa),"size":args.ipa.stat().st_size,
                "signed_targets":evidence,"archive_crc":"pass","reextracted_signature":"pass",
                "physical_installation":"not tested","shared_profile_experiment":args.shared_profile_experiment,"jit_policy":"iOS 26 debugger attach; dynamic-codesigning not requested"}
        publish(args.ipa,info,report,args.publish_dir,args.https_base,args.lan_base)
        return
    if not all((args.ipa,args.sha256,args.commit,args.output_dir)):
        parser.error("signing requires --ipa --sha256 --commit --output-dir")
    if not re.fullmatch(r"[0-9a-f]{40}",args.commit): parser.error("full lowercase source commit required")
    if digest(args.ipa)!=args.sha256.lower(): raise ValueError("Unsigned IPA checksum mismatch")
    checked_zip(args.ipa)
    args.output_dir.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output_dir) as t:
        root=pl.Path(t)
        cmd("/usr/bin/ditto","-x","-k",str(args.ipa),str(root))
        app=root/"Payload/Henge.app"
        if list((root/"Payload").iterdir())!=[app]: raise ValueError("Unexpected Payload inventory")
        helper=targets(app)
        info=bundle_info(app,APP)
        if info.get("HengeBuildCommit")!=args.commit[:12]: raise ValueError("Source commit mismatch")
        # Sign individual nested libraries/frameworks inside-out, never inherit app entitlements.
        frameworks=sorted(app.rglob("*.framework"),key=lambda x:len(x.parts),reverse=True)
        libs=sorted((x for x in app.rglob("*.dylib") if not x.is_symlink()),key=lambda x:len(x.parts),reverse=True)
        for code in libs+frameworks:
            cmd("/usr/bin/codesign","--force","--sign",selected[0][2],"--timestamp=none",str(code))
        sign_bundle(helper,selected[1],root)
        sign_bundle(app,selected[0],root)
        cmd("/usr/bin/codesign","--verify","--deep","--strict","--verbose=4",str(app))
        for code in libs+frameworks:
            cmd("/usr/bin/codesign","--verify","--strict","--verbose=4",str(code))
        verify_bundle(helper,selected[1]);verify_bundle(app,selected[0])
        packed=root/"signed.ipa"
        cmd("/usr/bin/ditto","-c","-k","--norsrc","--keepParent",str(root/"Payload"),str(packed))
        checked_zip(packed)
        verify=root/"reextracted"
        cmd("/usr/bin/ditto","-x","-k",str(packed),str(verify))
        check=verify/"Payload/Henge.app"
        nested=targets(check)
        cmd("/usr/bin/codesign","--verify","--deep","--strict","--verbose=4",str(check))
        evidence=[verify_bundle(check,selected[0]),verify_bundle(nested,selected[1])]
        final=args.output_dir/("Foundry-"+args.commit+"-"+str(info["CFBundleVersion"])+".ipa")
        if final.exists():raise FileExistsError(str(final))
        os.link(packed,final)
    report={"commit":args.commit,"run_id":args.run_id,"unsigned_sha256":args.sha256,"sha256":digest(final),
            "size":final.stat().st_size,"signed_targets":evidence,"archive_crc":"pass",
            "reextracted_signature":"pass","physical_installation":"not tested","shared_profile_experiment":args.shared_profile_experiment,
            "jit_policy":"iOS 26 debugger attach; dynamic-codesigning not requested"}
    with pl.Path(str(final)+".sha256").open("x") as out:out.write(report["sha256"]+"  "+final.name+"\n")
    with pl.Path(str(final)+".verification.json").open("x") as out:json.dump(report,out,indent=2)
    print(json.dumps(report,indent=2))
    if args.publish_dir:
        if not args.https_base or not args.lan_base:parser.error("publication requires HTTPS and LAN bases")
        publish(final,info,report,args.publish_dir,args.https_base,args.lan_base)

if __name__=="__main__":
    main()
