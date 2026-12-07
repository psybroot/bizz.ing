#!/usr/bin/env python3
"""Extract directories from an ISO9660 image using Rock Ridge names (stdlib only).
Usage: iso_extract.py ISO OUTDIR DIR [DIR ...]   e.g. EFI boot/grub .disk"""
import os, struct, sys

SECTOR = 2048

def rr_name(su):
    """Return the Rock Ridge NM name from a System Use area, or None."""
    name, i = b"", 0
    while i + 4 <= len(su):
        sig, ln = su[i:i+2], su[i+2]
        if ln < 4:
            break
        if sig == b"NM":
            flags = su[i+4]
            if not flags & 0x06:            # not CURRENT/PARENT
                name += su[i+5:i+ln]
        i += ln
    return name.decode("utf-8", "replace") if name else None

def entries(f, lba, size):
    data = b""
    f.seek(lba * SECTOR); data = f.read(size)
    pos = 0
    while pos < len(data):
        ln = data[pos]
        if ln == 0:                          # padding to next sector
            pos = (pos // SECTOR + 1) * SECTOR
            continue
        rec = data[pos:pos+ln]
        ext = struct.unpack_from("<I", rec, 2)[0]
        dlen = struct.unpack_from("<I", rec, 10)[0]
        flags = rec[25]
        nlen = rec[32]
        ident = rec[33:33+nlen]
        su_start = 33 + nlen + (0 if nlen % 2 else 1)
        pos += ln
        if ident in (b"\x00", b"\x01"):
            continue
        name = rr_name(rec[su_start:]) or ident.decode("ascii", "replace").split(";")[0].rstrip(".").lower()
        yield name, ext, dlen, bool(flags & 0x02)

def find(f, root, path):
    lba, size = root
    for part in [p for p in path.split("/") if p]:
        for name, ext, dlen, isdir in entries(f, lba, size):
            if name == part:
                lba, size = ext, dlen
                break
        else:
            raise SystemExit("not in ISO: " + path)
    return lba, size

def extract(f, lba, size, out, count):
    os.makedirs(out, exist_ok=True)
    for name, ext, dlen, isdir in entries(f, lba, size):
        dest = os.path.join(out, name)
        if isdir:
            extract(f, ext, dlen, dest, count)
        else:
            f.seek(ext * SECTOR)
            with open(dest, "wb") as o:
                left = dlen
                while left:
                    chunk = f.read(min(left, 1 << 20)); o.write(chunk); left -= len(chunk)
            count[0] += 1

def main():
    iso, out, dirs = sys.argv[1], sys.argv[2], sys.argv[3:]
    with open(iso, "rb") as f:
        f.seek(16 * SECTOR); pvd = f.read(SECTOR)
        assert pvd[1:6] == b"CD001", "not an ISO9660 image"
        rootrec = pvd[156:190]
        root = (struct.unpack_from("<I", rootrec, 2)[0], struct.unpack_from("<I", rootrec, 10)[0])
        n = [0]
        for d in dirs:
            lba, size = find(f, root, d)
            extract(f, lba, size, os.path.join(out, d), n)
        print("extracted %d files" % n[0])

main()
