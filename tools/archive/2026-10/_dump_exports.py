import struct, sys
dll = r'D:\dev\MarinIME\zig-out\bin\marin_tsf.dll'
b = open(dll,'rb').read()
print('size', len(b))
pe = struct.unpack_from('<I', b, 0x3C)[0]
assert b[pe:pe+2] == b'PE'
coff = pe + 4
num_sec, = struct.unpack_from('<H', b, coff+2)
opt_size, = struct.unpack_from('<H', b, coff+16)
opt = coff + 20
magic, = struct.unpack_from('<H', b, opt)
dd = opt + (96 if magic == 0x10b else 112)
exp_rva, exp_size = struct.unpack_from('<II', b, dd)
sec = opt + opt_size
sections = []
for i in range(num_sec):
    s = sec + i*40
    va, vsize, raw = struct.unpack_from('<III', b, s+12)
    sections.append((va, vsize, raw))
def rva2off(rva):
    for va, vsize, raw in sections:
        if va <= rva < va + max(vsize,1):
            return raw + (rva - va)
    return None
eoff = rva2off(exp_rva)
print('exp dir file offset', hex(eoff))
(base, num_funcs, num_names, addr_func, addr_name, addr_ord) = struct.unpack_from('<IIIIII', b, eoff+0x10)
print('base', base, 'num_funcs', num_funcs, 'num_names', num_names)
namelist_off = rva2off(addr_name)
ordlist_off  = rva2off(addr_ord)
def cstr(off):
    j = off; out = bytearray()
    while b[j] != 0:
        out.append(b[j]); j += 1
    return out.decode('ascii', 'replace')
print('=== exports ===')
for i in range(num_names):
    name_rva, = struct.unpack_from('<I', b, namelist_off + i*4)
    ord16, = struct.unpack_from('<H', b, ordlist_off + i*2)
    name = cstr(rva2off(name_rva))
    print('  ord %3d  %s' % (ord16 + base, name))
