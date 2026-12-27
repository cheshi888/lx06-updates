#!/usr/bin/env python3
"""LX06 v8.0 packer (2026-12-26: bake 7.8.1 Bluetooth dual-role fix:
btcast flock -w->flock -n polling (external/dual output switching),
Web pairing mode discoverable+pairable+agent, scan/pair no longer
pairable off, bluetooth_aplay START=88 + aplay watchdog in
bt_volume_sync. On top of v7.8. Version trio 7.9.

Baked FRP preset WITH OIDC auth (600), /usr/bin/frpc, maintain
daemon, SSH default ON opt-out. 8821cs-ONLY, do not flash
8977/8987. Permission tree from system_v81.sqfs, overlay
rootfs-v6 (== rootfs-v62), mksquashfs xz -b 262144 -Xbcj arm,
splice into v80 layout system0=system1, VERIFY sha1+CRC,
other partitions byte-identical.
"""
import hashlib, os, shutil, stat, struct, subprocess, sys, zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# Snapshot = exact 6.7 state (source trees have moved on to 6.7.1 btcast)
SRC = os.environ.get('LX06_SRC', os.path.join(ROOT, 'rootfs-v6'))
BASE_SQFS = os.path.join(ROOT, 'system_v81.sqfs')
BASE_IMG = os.path.join(ROOT, 'lx06_1.94.14_patched_v81.img')
OUT_SQFS = os.path.join(ROOT, 'system_v83.sqfs')
OUT_IMG = os.path.join(ROOT, 'lx06_1.94.14_patched_v83.img')
WORK = os.path.join(ROOT, '.pack_work_v83')  # /tmp tmpfs is small/shared
TREE = os.path.join(WORK, 'squashfs-root')
SLOT = 40919040
BLOCK = int(os.environ.get('LX06_BLOCK','524288'))
# Deleted from BOTH source trees and pruned from the base sqfs tree
# (overlay alone cannot delete). 8821cs-only: see etc/lx06_variant.
PRUNE = [
    # Marvell 8977 stack
    'lib/firmware/mrvl/mfg_p146_sdio8977_SDIO_SDIO_combo.bin',
    'lib/firmware/mrvl/sd8977_bt_v2.bin',
    'lib/firmware/mrvl/sdsd8977_combo_v2.bin',
    'lib/modules/4.9.61/sd8xxx.ko',
    'lib/modules/4.9.61/mlan.ko',
    # NXP 8987 stack
    'lib/firmware/nxp/WlanCalData_ext_8987.conf',
    'lib/firmware/nxp/ed_mac_ctrl_V3_8987.conf',
    'lib/firmware/nxp/sd8987_wlan.bin',
    'lib/firmware/nxp/sduart8987_combo.bin',
    'lib/firmware/nxp/txpwrlimit_cfg_8987.bin',
    'lib/firmware/nxp/uart8987_bt.bin',
    'lib/modules/4.9.61/sd8987.ko',
    'lib/modules/4.9.61/mlan_8987.ko',
    'lib/modules/4.9.61/hci_uart_8987.ko',
    # non-RTL mesh (mibt_mesh_rtl is the 8821cs one, kept)
    'usr/bin/mibt_mesh',
    'usr/share/ir/ir_db.tsv.gz',  # 8.3: raw tsv baked (xz beats gz, -163KB)
    # Debug tools (strace/btmon/...) are KEPT: BCJ headroom pays
    # for them, and strace is a maintenance rescue tool.
]
MODE_FORCE = {
    'usr/libexec/webui/frp_preset.conf': 0o600,  # baked OIDC secret
    'usr/bin/frpc': 0o755,
    'usr/bin/frpc_run': 0o755,
    'etc/rc.local': 0o755,
    'etc/lx06_clock_floor': 0o644,
    'etc/lx06_variant': 0o644,
    'usr/bin/squeezelite': 0o755,
    'usr/libexec/webui/lx06_services_install.sh': 0o755,
    'usr/bin/qjs': 0o755,
    'usr/libexec/webui/lx_source_lib.sh': 0o755,
    'usr/libexec/webui/lx_runner.js': 0o644,
    'usr/libexec/webui/music_sources/feichangdao.js': 0o644,
    'usr/libexec/webui/vol_apply_bg.sh': 0o755,
    'usr/libexec/webui/music_bt_watch.sh': 0o755,
    'usr/share/ir/ir_db.tsv': 0o644,
    'usr/lib/ladspa/lx06delay.so': 0o755,
}

def main():
    if os.path.exists(WORK):
        shutil.rmtree(WORK)
    os.makedirs(WORK)
    # unsquashfs cannot mknod dev/console in this container (no CAP_MKNOD);
    # it still extracts everything else. The node is re-added at pack time
    # via a mksquashfs pseudo-file definition below.
    subprocess.run(['unsquashfs', '-d', TREE, BASE_SQFS],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    assert os.path.isfile(os.path.join(TREE, 'bin/busybox')), 'extract failed'
    # overlay source tree
    new_files, changed = [], []
    for dirpath, dirnames, filenames in os.walk(SRC):
        rel = os.path.relpath(dirpath, SRC)
        dst_dir = TREE if rel == '.' else os.path.join(TREE, rel)
        # symlinks to dirs appear in dirnames; handle below via os.listdir
        for name in list(dirnames):
            sp = os.path.join(dirpath, name)
            if os.path.islink(sp):
                dp = os.path.join(dst_dir, name)
                target = os.readlink(sp)
                if os.path.islink(dp) and os.readlink(dp) == target:
                    dirnames.remove(name); continue
                if os.path.lexists(dp):
                    if os.path.isdir(dp) and not os.path.islink(dp):
                        shutil.rmtree(dp)
                    else:
                        os.unlink(dp)
                os.symlink(target, dp)
                changed.append(os.path.join(rel, name))
                dirnames.remove(name)
            else:
                dp = os.path.join(dst_dir, name)
                if not os.path.isdir(dp):
                    os.makedirs(dp, exist_ok=True)
                    os.chmod(dp, 0o755)
                    new_files.append(os.path.join(rel, name) + '/')
        for name in filenames:
            sp = os.path.join(dirpath, name)
            dp = os.path.join(dst_dir, name)
            relp = os.path.normpath(os.path.join(rel, name))
            if os.path.islink(sp):
                target = os.readlink(sp)
                if os.path.islink(dp) and os.readlink(dp) == target:
                    continue
                if os.path.lexists(dp):
                    os.unlink(dp)
                os.symlink(target, dp)
                changed.append(relp)
                continue
            data = open(sp, 'rb').read()
            if os.path.isfile(dp) and not os.path.islink(dp):
                if open(dp, 'rb').read() == data:
                    continue
                mode = stat.S_IMODE(os.stat(dp).st_mode)
                changed.append(relp)
            else:
                if os.path.lexists(dp):
                    os.unlink(dp)
                # new file: scripts/binaries 755, data 644
                mode = 0o755 if (name.endswith('.sh') or '/init.d/' in '/' + relp
                                 or '/rc.d/' in '/' + relp
                                 or relp.startswith('usr/bin/')
                                 or relp.startswith('usr/sbin/')
                                 or relp.startswith('bin/')
                                 or relp.startswith('sbin/')
                                 or relp.endswith('.so')) else 0o644
                new_files.append(relp)
            with open(dp, 'wb') as f:
                f.write(data)
            os.chmod(dp, mode)
    print('new:', new_files)
    print('changed:', changed)
    pruned = []
    for relp in PRUNE:
        dp = os.path.join(TREE, relp)
        if os.path.lexists(dp):
            os.unlink(dp); pruned.append(relp)
        assert not os.path.exists(os.path.join(SRC, relp)), \
            'pruned file still in source tree: ' + relp
    print('pruned:', pruned)
    for relp, mode in MODE_FORCE.items():
        dp = os.path.join(TREE, relp)
        assert os.path.isfile(dp), 'mode-force file missing: ' + relp
        os.chmod(dp, mode)
    # sanity: console node + init exec
    console = os.path.join(TREE, 'dev/console')
    if os.path.lexists(console) and not stat.S_ISCHR(os.lstat(console).st_mode):
        os.unlink(console)  # pseudo-file adds the real node
    for p in ('init', 'sbin/init', 'bin/busybox',
              'usr/share/webui/cgi-bin/api',
              'usr/libexec/webui/tools_lib.sh',
              'usr/libexec/webui/features2_lib.sh',
              'etc/init.d/features2',
              'usr/libexec/webui/features3_lib.sh',
              'usr/libexec/webui/features4_lib.sh',
              'usr/libexec/webui/hotupdate_lib.sh',
              'etc/init.d/features3', 'etc/init.d/features4',
              'etc/init.d/hotupdate', 'usr/bin/led_guard',
              'usr/bin/clouddecode', 'usr/lib/ladspa/lx06delay.so',
              'etc/init.d/frpc', 'etc/init.d/bluetooth', 'usr/bin/frpc',
              'usr/bin/frpc_run', 'etc/init.d/hotupdate',
              'usr/bin/audio_bridge', 'usr/bin/tas_eq', 'usr/bin/squeezelite',
              'usr/bin/tas_limiter', 'usr/bin/audio_arbiter',
              'usr/libexec/webui/music_lib.sh'):
        assert os.access(os.path.join(TREE, p), os.X_OK), p + ' not exec'
    exec_n = 0
    for dirpath, _, filenames in os.walk(TREE):
        for name in filenames:
            fp = os.path.join(dirpath, name)
            if not os.path.islink(fp) and os.stat(fp).st_mode & 0o111:
                exec_n += 1
    print('executables in tree:', exec_n)

    if os.path.exists(OUT_SQFS):
        os.unlink(OUT_SQFS)
    mk = ['mksquashfs', TREE, OUT_SQFS,
          '-comp', 'xz', '-b', str(BLOCK),
          '-always-use-fragments', '-no-exports', '-no-xattrs',
          '-all-root', '-noappend', '-quiet',
          '-p', 'dev/console c 600 0 0 5 1']
    bcj = os.environ.get('LX06_BCJ', 'arm')
    if bcj and bcj != 'none':
        mk += ['-Xbcj', bcj]
        print('BCJ filter:', bcj)
    subprocess.run(mk, check=True)
    sq = open(OUT_SQFS, 'rb').read()
    print('sqfs size:', len(sq), 'slot:', SLOT, 'spare:', SLOT - len(sq))
    if len(sq) > SLOT:
        print('ERROR: sqfs exceeds system slot by', len(sq) - SLOT)
        return 2

    img = bytearray(open(BASE_IMG, 'rb').read())
    part = sq + b'\0' * (SLOT - len(sq))
    sha = hashlib.sha1(part).hexdigest()
    # partition table from header (same layout as regression script)
    items = {}
    for i in range(17):
        off = 0x40 + i * 0x240
        _id, _unk, offset, size = struct.unpack('<QQQQ', img[off:off+32])
        typ = img[off+0x20:off+0x120].split(b'\0')[0].decode()
        name = img[off+0x120:off+0x220].split(b'\0')[0].decode()
        items[(typ, name)] = (offset, size)
    for name in ('system0', 'system1'):
        o, s = items[('PARTITION', name)]
        assert s == SLOT
        img[o:o+s] = part
        vo, vs = items[('VERIFY', name)]
        verify = ('sha1sum ' + sha).encode()
        assert len(verify) == vs, (len(verify), vs)
        img[vo:vo+vs] = verify
    crc = (zlib.crc32(bytes(img[4:])) ^ 0xffffffff) & 0xffffffff
    img[0:4] = struct.pack('<I', crc)
    with open(OUT_IMG, 'wb') as f:
        f.write(img)
    print('image:', OUT_IMG, len(img))
    print('MD5', hashlib.md5(bytes(img)).hexdigest())
    print('system sha1', sha)
    return 0

if __name__ == '__main__':
    sys.exit(main())
