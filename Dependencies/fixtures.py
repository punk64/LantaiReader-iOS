import binascii
import lzma
import struct
import zlib
from pathlib import Path

root = Path("libarchive-3.8.9/libarchive/test")
out = Path("fixtures")
out.mkdir(exist_ok=True)


def unpack(name, suffix):
    path = root / f"test_read_format_{name}.{suffix}.uu"
    lines = path.read_bytes().splitlines()
    start = next(i for i, line in enumerate(lines) if line.startswith(b"begin "))
    payload = b"".join(binascii.a2b_uu(line) for line in lines[start + 1:lines.index(b"end")])
    (out / name).write_bytes(payload)


for name in ("rar rar_compress_normal rar_compress_best rar5_stored rar5_compressed "
             "rar5_multiple_files_solid rar_multivolume.part0001 rar5_multiarchive_solid.part01 "
             "rar4_encrypted rar5_encrypted rar4_solid_encrypted rar5_encrypted_filenames").split():
    unpack(name, "rar")
for method in ("copy lzma1 lzma2 bzip2 deflate ppmd encryption encryption_header "
               "encryption_partially solid_zstd").split():
    unpack("7zip_" + method, "7z")


def crc(data):
    return struct.pack("<I", zlib.crc32(data))


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + crc(kind + data)[::-1]


def png(value):
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes([0, value]))) + chunk(b"IEND", b""))


# One LZMA2 folder, two substreams with independent CRCs.
first, second = png(0), png(255)
(out / "expected").write_bytes(second)
raw = first + second
packed = lzma.compress(raw, format=lzma.FORMAT_RAW,
                       filters=[dict(id=lzma.FILTER_LZMA2, dict_size=4096)])
assert len(packed) < 128 and 128 <= len(raw) < 256
names = b"\0" + "01.png\0page.png\0".encode("utf-16le")
header = (bytes.fromhex("01 04 06 00 01 09") + bytes([len(packed)]) +
          bytes.fromhex("00 07 0b 01 00 01 21 21 01 00 0c 80") + bytes([len(raw)]) +
          bytes.fromhex("00 08 0d 02 09") + bytes([len(first), 10, 1]) + crc(first) + crc(second) +
          bytes([0, 0, 5, 2, 17, len(names)]) + names + bytes([0, 0]))
start = struct.pack("<QQ", len(packed), len(header)) + crc(header)
archive = b"7z\xbc\xaf\x27\x1c\x00\x04" + crc(start) + start + packed + header
(out / "solid.cb7").write_bytes(archive)
(out / "split.001").write_bytes(archive[:len(archive) // 2])
(out / "bad").write_bytes(archive[:40] + bytes([archive[40] ^ 1]) + archive[41:])


# Legacy RAR stored pages, differing only in solid flags and header CRCs.
def block(kind, flags, body):
    header = struct.pack("<BHH", kind, flags, 7 + len(body)) + body
    return crc(header)[:2] + header


for solid in (False, True):
    book = b"Rar!\x1a\x07\x00" + block(0x73, 8 if solid else 0, bytes(6))
    for index, page in enumerate([first, second]):
        name = f"{index}.png".encode()
        fields = struct.pack("<IIBIIBBHI", len(page), len(page), 3, zlib.crc32(page),
                             0x58210000, 29, 0x30, len(name), 0o100644)
        flags = 0x8010 if solid and index else 0x8000
        book += block(0x74, flags, fields + name) + page
    book += block(0x7b, 0, b"")
    (out / ("legacy-solid.cbr" if solid else "legacy.cbr")).write_bytes(book)
