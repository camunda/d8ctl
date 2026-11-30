#!/usr/bin/env python3
"""Reject a Linux d8ctl that is not a PIE or needs glibc newer than 2.31.

Reads the ELF version-need table, not free-floating GLIBC_ strings, so a
comment cannot fail or pass the check.
"""
import struct
import sys

MAX_GLIBC = (2, 31)
PT_LOAD = 1
PT_DYNAMIC = 2
PT_GNU_STACK = 0x6474E551
SHT_GNU_VERNEED = 0x6FFFFFFE
DT_NEEDED = 1
DT_STRTAB = 5
NEED = ("libc.so.6", "libcurl.so.4", "libz.so.1")


def die(msg):
    print(f"check-linux-binary: {msg}", file=sys.stderr)
    sys.exit(1)


def cstr(data, off):
    end = data.index(b"\0", off)
    return data[off:end].decode()


def main(path):
    data = open(path, "rb").read()
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        die(f"{path} is not a little-endian ELF64")
    e_type = struct.unpack_from("<H", data, 16)[0]
    if e_type != 3:
        die(f"{path} is not a PIE (e_type={e_type}, want ET_DYN=3)")
    e_phoff = struct.unpack_from("<Q", data, 32)[0]
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
    e_shentsize, e_shnum, _e_shstrndx = struct.unpack_from("<HHH", data, 58)

    def phdr(i):
        off = e_phoff + i * e_phentsize
        return struct.unpack_from("<IIQQQQQQ", data, off)

    def shdr(i):
        off = e_shoff + i * e_shentsize
        return struct.unpack_from("<IIQQQQIIQQ", data, off)

    loads = []
    dyn = None
    stack = False
    for i in range(e_phnum):
        p_type, p_flags, p_offset, p_vaddr, _p, p_filesz, _m, _a = phdr(i)
        if p_type == PT_LOAD:
            loads.append((p_vaddr, p_filesz, p_offset))
        elif p_type == PT_DYNAMIC:
            dyn = data[p_offset:p_offset + p_filesz]
        elif p_type == PT_GNU_STACK:
            stack = True
            if p_flags & 1:
                die(f"{path} has an executable stack")
    if not stack:
        die(f"{path} has no GNU_STACK")
    if dyn is None:
        die(f"{path} has no PT_DYNAMIC")

    def v2off(vaddr):
        for base, filesz, offset in loads:
            if base <= vaddr < base + filesz:
                return offset + (vaddr - base)
        die(f"no PT_LOAD covers vaddr {vaddr:#x}")

    strtab = None
    entries = []
    for i in range(0, len(dyn), 16):
        tag, val = struct.unpack_from("<qQ", dyn, i)
        if tag == 0:
            break
        entries.append((tag, val))
        if tag == DT_STRTAB:
            strtab = val
    if strtab is None:
        die(f"{path} has no DT_STRTAB")
    str_off = v2off(strtab)
    needed = [cstr(data, str_off + val) for tag, val in entries if tag == DT_NEEDED]
    for lib in NEED:
        if lib not in needed:
            die(f"{path} does not NEEDED {lib} (has {needed})")

    glibc = []
    for i in range(e_shnum):
        _name, sh_type, _flags, _addr, sh_offset, sh_size, sh_link, _info, _align, _entsize = shdr(i)
        if sh_type != SHT_GNU_VERNEED:
            continue
        _n, _t, _f, _a, link_off, _s, _l, _i, _al, _e = shdr(sh_link)
        pos = sh_offset
        end = sh_offset + sh_size
        while pos < end:
            _ver, vn_cnt, vn_file, vn_aux, vn_next = struct.unpack_from("<HHIII", data, pos)
            filename = cstr(data, link_off + vn_file)
            aux = pos + vn_aux
            for _ in range(vn_cnt):
                _h, _fl, _o, vna_name, vna_next = struct.unpack_from("<IHHII", data, aux)
                name = cstr(data, link_off + vna_name)
                if filename.startswith("libc.so") and name.startswith("GLIBC_"):
                    glibc.append(tuple(int(x) for x in name[6:].split(".")))
                if vna_next == 0:
                    break
                aux += vna_next
            if vn_next == 0:
                break
            pos += vn_next
    if not glibc:
        die(f"{path} records no GLIBC_ requirement against libc.so")
    highest = max(glibc)
    if highest > MAX_GLIBC:
        got = ".".join(str(x) for x in highest)
        die(f"{path} needs GLIBC_{got}; the floor is 2.31")
    top = ".".join(str(x) for x in highest)
    print(f"ok {path}: PIE, NEEDED {', '.join(needed)}, highest GLIBC_{top}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        die("usage: check-linux-binary.py <binary>")
    main(sys.argv[1])
