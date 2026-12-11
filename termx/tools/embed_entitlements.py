#!/usr/bin/env python3
# Embed an entitlements blob in an ad-hoc Mach-O code signature.
#
# ld64.lld's -adhoc_codesign writes a superblob holding only a
# CodeDirectory, with no entitlements. The installer (SideStore)
# reads the entitlements from the signature to decide which
# capabilities to provision, so an app that needs Extended Virtual
# Addressing must carry the blob before it is re-signed. This script
# rebuilds the superblob with a CSMAGIC_ENTITLEMENTS blob beside the
# CodeDirectory and points the CodeDirectory's entitlements special
# slot (5) at its SHA-256, growing the signature region at the end
# of the file when the new superblob needs more room. The code
# pages and their hashes are untouched: the signature starts where
# it did, so codeLimit and every page hash still hold.
#
# Usage: embed_entitlements.py <binary> <entitlements.plist>
#        embed_entitlements.py --check <binary> <key> [...]
# The check form exits non-zero unless the binary's entitlements
# blob parses and holds every named key set true.
import hashlib
import plistlib
import struct
import sys

CSMAGIC_SUPERBLOB = 0xFADE0CC0
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CSMAGIC_ENTITLEMENTS = 0xFADE7171
CSSLOT_CODEDIRECTORY = 0
CSSLOT_ENTITLEMENTS = 5
LC_SEGMENT_64 = 0x19
LC_CODE_SIGNATURE = 0x1D


def u32be(data, off):
    return struct.unpack_from(">I", data, off)[0]


def parse_superblob(data, sig_off, sig_size):
    magic, length, count = struct.unpack_from(">III", data, sig_off)
    if magic != CSMAGIC_SUPERBLOB:
        raise ValueError("no superblob at the code signature")
    blobs = {}
    for i in range(count):
        typ, off = struct.unpack_from(">II", data, sig_off + 12 + i * 8)
        bmagic, blen = struct.unpack_from(">II", data, sig_off + off)
        blobs[typ] = (bmagic, data[sig_off + off:sig_off + off + blen])
    return blobs


def find_signature(data):
    ncmds = struct.unpack_from("<I", data, 16)[0]
    off = 32
    sig = None
    linkedit = None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, off)
        if cmd == LC_CODE_SIGNATURE:
            sig = (off, struct.unpack_from("<II", data, off + 8))
        elif cmd == LC_SEGMENT_64:
            name = data[off + 8:off + 24].split(b"\0")[0]
            if name == b"__LINKEDIT":
                linkedit = off
        off += size
    if sig is None:
        raise ValueError("no LC_CODE_SIGNATURE")
    return sig, linkedit


def rebuild_code_directory(cd, entitlements_blob):
    magic, length, version, flags, hash_off, ident_off, n_special, n_code = \
        struct.unpack_from(">IIIIIIII", cd, 0)
    if magic != CSMAGIC_CODEDIRECTORY:
        raise ValueError("not a CodeDirectory")
    code_limit = u32be(cd, 32)
    hash_size, hash_type = cd[36], cd[37]
    if hash_type != 2 or hash_size != 32:
        raise ValueError("expected a SHA-256 CodeDirectory")
    # The header runs to hash_off minus the special hashes and the
    # identifier string between them; keep every byte before the
    # hashes except the fields rewritten below.
    ident_end = cd.index(b"\0", ident_off) + 1
    header = bytearray(cd[:ident_end])
    code_hashes = cd[hash_off:hash_off + n_code * hash_size]
    if len(code_hashes) != n_code * hash_size:
        raise ValueError("truncated code hashes")
    ent_hash = hashlib.sha256(entitlements_blob).digest()
    n_special_new = max(n_special, CSSLOT_ENTITLEMENTS)
    hash_off_new = len(header) + n_special_new * hash_size
    specials = bytearray()
    for slot in range(n_special_new, 0, -1):
        if slot == CSSLOT_ENTITLEMENTS:
            specials += ent_hash
        elif slot <= n_special:
            specials += cd[hash_off - slot * hash_size:
                           hash_off - (slot - 1) * hash_size]
        else:
            specials += bytes(hash_size)
    new_cd = bytearray(header + specials + code_hashes)
    struct.pack_into(">I", new_cd, 4, len(new_cd))        # length
    struct.pack_into(">I", new_cd, 16, hash_off_new)      # hashOffset
    struct.pack_into(">I", new_cd, 24, n_special_new)     # nSpecialSlots
    return bytes(new_cd), hash_off_new, n_code, code_limit, 1 << cd[39]


def embed(binary_path, entitlements_path):
    with open(entitlements_path, "rb") as f:
        entitlements_xml = f.read()
    plistlib.loads(entitlements_xml)  # must parse before it is embedded
    ent_blob = struct.pack(">II", CSMAGIC_ENTITLEMENTS,
                           8 + len(entitlements_xml)) + entitlements_xml

    data = bytearray(open(binary_path, "rb").read())
    (sig_cmd_off, (sig_off, sig_size)), linkedit_off = find_signature(data)
    blobs = parse_superblob(data, sig_off, sig_size)
    if CSSLOT_CODEDIRECTORY not in blobs:
        raise ValueError("signature holds no CodeDirectory")
    new_cd, hash_off_new, n_code, code_limit, page_size = \
        rebuild_code_directory(blobs[CSSLOT_CODEDIRECTORY][1], ent_blob)

    count = 2
    cd_off = 12 + count * 8
    ent_off = cd_off + len(new_cd)
    total = ent_off + len(ent_blob)
    superblob = bytearray()
    superblob += struct.pack(">III", CSMAGIC_SUPERBLOB, total, count)
    superblob += struct.pack(">II", CSSLOT_CODEDIRECTORY, cd_off)
    superblob += struct.pack(">II", CSSLOT_ENTITLEMENTS, ent_off)
    superblob += new_cd
    superblob += ent_blob

    if sig_off + sig_size != len(data):
        raise ValueError("signature is not at the end of the file")
    data[sig_off:] = superblob
    struct.pack_into("<I", data, sig_cmd_off + 12, total)  # datasize
    if linkedit_off is not None:
        fileoff, filesize = struct.unpack_from("<QQ", data, linkedit_off + 40)
        vmsize = struct.unpack_from("<Q", data, linkedit_off + 32)[0]
        new_filesize = (sig_off - fileoff) + total
        struct.pack_into("<Q", data, linkedit_off + 48, new_filesize)
        page = 16384
        struct.pack_into("<Q", data, linkedit_off + 32,
                         max(vmsize, (new_filesize + page - 1) & ~(page - 1)))
    # The load-command fields patched above sit in hashed code
    # pages, so the page hashes are recomputed over the final
    # bytes. The CodeDirectory itself is past codeLimit, so
    # writing the hashes changes nothing they cover.
    hashes_at = sig_off + cd_off + hash_off_new
    for p in range(n_code):
        begin = p * page_size
        end = min(begin + page_size, code_limit)
        digest = hashlib.sha256(bytes(data[begin:end])).digest()
        data[hashes_at + p * 32:hashes_at + (p + 1) * 32] = digest
    with open(binary_path, "wb") as f:
        f.write(data)


def check(binary_path, keys):
    data = open(binary_path, "rb").read()
    (_, (sig_off, sig_size)), _ = find_signature(data)
    blobs = parse_superblob(data, sig_off, sig_size)
    if CSSLOT_ENTITLEMENTS not in blobs:
        print("no entitlements blob in the signature", file=sys.stderr)
        return 1
    magic, blob = blobs[CSSLOT_ENTITLEMENTS]
    if magic != CSMAGIC_ENTITLEMENTS:
        print("entitlements blob has the wrong magic", file=sys.stderr)
        return 1
    cd = blobs[CSSLOT_CODEDIRECTORY][1]
    hash_off = u32be(cd, 16)
    n_special = u32be(cd, 24)
    if n_special < CSSLOT_ENTITLEMENTS:
        print("CodeDirectory has no entitlements slot", file=sys.stderr)
        return 1
    slot = cd[hash_off - CSSLOT_ENTITLEMENTS * 32:
              hash_off - (CSSLOT_ENTITLEMENTS - 1) * 32]
    if slot != hashlib.sha256(blob).digest():
        print("entitlements slot hash does not match the blob",
              file=sys.stderr)
        return 1
    n_code = u32be(cd, 28)
    code_limit = u32be(cd, 32)
    page_size = 1 << cd[39]
    for p in range(n_code):
        begin = p * page_size
        end = min(begin + page_size, code_limit)
        want = cd[hash_off + p * 32:hash_off + (p + 1) * 32]
        if hashlib.sha256(data[begin:end]).digest() != want:
            print("code page %d hash does not match" % p, file=sys.stderr)
            return 1
    entitlements = plistlib.loads(blob[8:])
    for key in keys:
        value = entitlements.get(key)
        # Boolean keys must be true; array keys (the IOKit
        # user-client class list) must be present and non-empty.
        if value is not True and not (isinstance(value, list) and value):
            print("entitlement %s is not set" % key, file=sys.stderr)
            return 1
    return 0


def main(argv):
    if len(argv) >= 3 and argv[1] == "--check":
        return check(argv[2], argv[3:])
    if len(argv) != 3:
        print(__doc__.split("Usage:")[1].strip(), file=sys.stderr)
        return 2
    embed(argv[1], argv[2])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
