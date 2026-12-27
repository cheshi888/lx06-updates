#!/usr/bin/env python3
"""LX06 hotupdate superset builder.

Rule (2026-12-24, after overwrite audit):
- Baseline = current online overlay file set + md5 (hotupdate_baseline.json).
- A package may only be built from rootfs-v6, and rootfs-v62 must be
  byte-identical for every baseline file (drift = build abort).
- Every baseline file NOT in the package must still match baseline md5
  in the source tree (proves no silent revert of historical fixes).
- Historical fix markers must all be present (regression gate).
- Manifest records baseline_version + superset=true + full baseline
  file list, so any package can be audited against what it preserves.
Usage: hotupdate_build.py <version> <file> [<file>...] [--update-baseline]
"""
import hashlib, json, pathlib, shutil, sys, tarfile

ROOT = pathlib.Path.home() / "workspace/lx06-v5u"
BASELINE = ROOT / "tools/hotupdate_baseline.json"
MARKERS = {
    "etc/init.d/frpc": ["clock_ready", "dns_ready"],
    "etc/init.d/hotupdate": ["clock_saved", "power_save off", "wifi_guard", "log_trim", "maintain"],
    "etc/init.d/bluetooth": ["a2dp-source", "a2dp-sink"],
    "usr/bin/audio_bridge": ["btcast", "dual"],
    "usr/libexec/webui/auth.sh": ["lx06_token"],
    "usr/libexec/webui/tools_lib.sh": ["cloud_music"],
    "usr/libexec/webui/music_lib.sh": ["cloudmusic", "cloud_test_connection", "clouddecode"],
    "usr/libexec/webui/features_lib.sh": ["feat_ir_steps_norm", "feat_name_enc"],
    "usr/libexec/webui/hotupdate_lib.sh": ["baseline_version", "HU_ALLOW_SKIP"],
    "usr/share/webui/cgi-bin/api": ["Set-Cookie", "/ai/models", "api.agnes-ai.cn",
                                    "/ir/scene", "btcast", "cloud/test", "raw_reports"],
    "usr/share/webui/index.html": ["btnFetchModels", "Agnes AI", "lx06_agent_draft", "PAGE_VER"],
}
# Same whitelist as the device lib; rescue channels are refused.
WHITELIST = ("usr/libexec/webui/", "usr/share/webui/", "etc/init.d/", "usr/bin/")
DENY = {"etc/init.d/dropbear", "etc/init.d/adbd"}
import re
def path_ok(rel):
    if rel in DENY or rel in ("bin/simple_dhcp.sh","lib/modules/4.9.61/8821cs.ko","usr/share/ir/ir_db.tsv.gz"):
        return rel != "etc/init.d/dropbear" and rel != "etc/init.d/adbd"
    if not re.fullmatch(r"[A-Za-z0-9._/-]+", rel):
        return False
    if rel.startswith("/") or "//" in rel or ".." in rel.split("/"):
        return False
    return rel.startswith(WHITELIST)

def md5(p): return hashlib.md5(p.read_bytes()).hexdigest()

def main():
    version = sys.argv[1]; files=[]; pending=[]; restart=["webui"]; min_base=None
    baseline_version=None; allow_older=False
    for a in sys.argv[2:]:
        if a.startswith("--pending="): pending=a.split("=",1)[1].split(",")
        elif a.startswith("--restart="): restart=a.split("=",1)[1].split(",")
        elif a.startswith("--min-base="): min_base=a.split("=",1)[1]
        elif a.startswith("--baseline-version="): baseline_version=a.split("=",1)[1]
        elif a == "--allow-older-version": allow_older=True
        elif not a.startswith("--"): files.append(a)
    update = "--update-baseline" in sys.argv
    base = json.loads(BASELINE.read_text())
    errors = []
    if not re.fullmatch(r"[A-Za-z0-9._-]+", version):
        errors.append(f"bad version: {version}")
    if len(files) != len(set(files)):
        errors.append("duplicate files in package list")
    if not files:
        errors.append("no files given")
    for rel in files + pending:
        if not path_ok(rel):
            errors.append(f"path not allowed (whitelist/rescue): {rel}")
    for svc in restart:
        if not re.fullmatch(r"[a-z0-9_-]+", svc):
            errors.append(f"bad restart service: {svc}")
        elif not (ROOT/"rootfs-v6/etc/init.d"/svc).exists():
            errors.append(f"restart service not in firmware: {svc}")
    # Packaged files must be dual-tree identical even when they are not
    # (yet) in the baseline file list.
    for rel in files:
        v6, v62 = ROOT/"rootfs-v6"/rel, ROOT/"rootfs-v62"/rel
        if not v6.exists():
            errors.append(f"missing source {rel}")
        elif not v62.exists() or md5(v6) != md5(v62):
            errors.append(f"tree drift (packaged) {rel}")
    if min_base is None:
        # firmware base = major.minor of the baseline version
        min_base = ".".join(base["version"].split(".")[:2])
    if not re.fullmatch(r"[A-Za-z0-9._-]+", min_base):
        errors.append(f"bad min_base: {min_base}")
    # 1) dual-tree identity + baseline preservation
    for rel, want in base["files"].items():
        v6, v62 = ROOT/"rootfs-v6"/rel, ROOT/"rootfs-v62"/rel
        if not v6.exists() or not v62.exists():
            errors.append(f"missing {rel}"); continue
        if md5(v6) != md5(v62):
            errors.append(f"tree drift {rel}: v6={md5(v6)[:8]} v62={md5(v62)[:8]}")
        if rel not in files and rel not in pending and md5(v6) != want:
            errors.append(f"baseline revert {rel}: source={md5(v6)[:8]} baseline={want[:8]} (not in package, would silently diverge)")
    # 1b) version namespace: a package must be NEWER than the baseline
    # it claims, else the device gate refuses it on its target device
    # (6.9.2/6.9.3 built on baseline 7.0, audit D 2026-12-25). Rescue
    # packages for older firmware must say so explicitly:
    #   --allow-older-version --baseline-version=<device baseline>
    #   --min-base=<device firmware>
    def vkey(v):
        return tuple(int(x) if x.isdigit() else 0 for x in v.replace("-",".").split("."))
    eff_baseline = baseline_version or base["version"]
    if not re.fullmatch(r"[A-Za-z0-9._-]+", eff_baseline):
        errors.append(f"bad baseline-version: {eff_baseline}")
    if vkey(version) <= vkey(eff_baseline) and not allow_older:
        errors.append(f"package version {version} <= baseline {eff_baseline}: "
                      "device gate will refuse it; bump version or use "
                      "--allow-older-version --baseline-version=<device baseline>")
    if allow_older and baseline_version is None:
        errors.append("--allow-older-version requires --baseline-version=<device baseline>")
    # 2) historical markers
    for rel, marks in MARKERS.items():
        text = (ROOT/"rootfs-v6"/rel).read_text(errors="replace")
        for m in marks:
            if m not in text: errors.append(f"marker lost {rel}: {m}")
    if errors:
        print("BUILD ABORTED:\n" + "\n".join(errors)); return 1
    # 3) package
    stage = pathlib.Path(f"/tmp/hu_build_{version}")
    shutil.rmtree(stage, ignore_errors=True)
    man = {"version": version, "min_base_version": min_base, "restart_services": restart,
           "superset": True, "baseline_version": eff_baseline,
           "baseline_files": base["files"], "pending_files": pending, "files": []}
    for rel in files:
        src = ROOT/"rootfs-v6"/rel; dst = stage/"files"/rel
        dst.parent.mkdir(parents=True, exist_ok=True); shutil.copy2(src, dst)
        # Exec bits are correctness (init.d without +x is skipped at
        # restart); normalise instead of trusting source-tree modes.
        if rel.endswith(".sh") or "/cgi-bin/" in rel or rel.startswith(("etc/init.d/", "usr/bin/")):
            dst.chmod(0o755)
        man["files"].append({"path": rel, "md5": md5(src), "size": src.stat().st_size})
    stage.mkdir(parents=True, exist_ok=True)
    (stage/"manifest.json").write_text(json.dumps(man, indent=2))
    out = pathlib.Path.home()/f"workspace/your_files/lx06_hotupdate_{version}.tar.gz"
    with tarfile.open(out, "w:gz") as tf:
        tf.add(stage/"manifest.json", arcname="manifest.json")
        tf.add(stage/"files", arcname="files")
    print(out, md5(out), out.stat().st_size)
    if update and allow_older:
        print("BASELINE NOT UPDATED: rescue package (--allow-older-version)")
    elif update:
        # Baseline may only advance when it will exactly describe the
        # source tree afterwards: no pending divergence, and every
        # baseline file either packaged now or already matching.
        diverged = [rel for rel, want in base["files"].items()
                    if rel not in files and md5(ROOT/"rootfs-v6"/rel) != want]
        if pending or diverged:
            print(f"BASELINE NOT UPDATED: pending={pending} diverged={diverged} "
                  f"(package built, but baseline stays {base['version']})")
            return 0
        for rel in files: base["files"][rel] = md5(ROOT/"rootfs-v6"/rel)
        base["version"] = version
        BASELINE.write_text(json.dumps(base, indent=2))
        print("baseline updated to", version)
    return 0

if __name__ == "__main__":
    sys.exit(main())
