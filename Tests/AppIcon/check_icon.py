#!/usr/bin/env python3
"""The icon source is one opaque 1024 x 1024 image and does not only repeat the pixels of a smaller one."""
import json
from pathlib import Path
import struct
import sys
import zlib

SIZE = 1024
CATALOG = Path(__file__).resolve().parents[2] / 'Socks5/Assets.xcassets/AppIcon.appiconset'
CONTENTS = {'images': [{'filename': 'AppIcon.png', 'idiom': 'universal', 'platform': 'ios', 'size': '1024x1024'}],
            'info': {'author': 'xcode', 'version': 1}}


def require(condition, message):
    if not condition:
        raise SystemExit('FAIL: ' + message)


def pixels(data):
    """Decode a noninterlaced 8-bit RGB PNG into rows and verify every chunk."""
    require(data[:8] == b'\x89PNG\r\n\x1a\n', 'Not a PNG image')
    position, header, packed, kind = 8, None, b'', None
    while position < len(data) and kind != b'IEND':
        length, kind = struct.unpack_from('>I4s', data, position)
        body = data[position + 8:position + 8 + length]
        require(data[position + 8 + length:position + 12 + length] == struct.pack('>I', zlib.crc32(kind + body)),
                'Damaged PNG chunk ' + kind.decode('latin-1'))
        require(kind != b'tRNS', 'The icon has transparency')
        if kind == b'IHDR':
            header = struct.unpack('>IIBBBBB', body)
        elif kind == b'IDAT':
            packed += body
        position += 12 + length
    require(kind == b'IEND' and position == len(data), 'Incomplete PNG image')
    require(header == (SIZE, SIZE, 8, 2, 0, 0, 0), f'Not an opaque {SIZE} x {SIZE} RGB image: {header}')
    raw, stride, previous, rows = zlib.decompress(packed), SIZE * 3, bytes(SIZE * 3), []
    require(len(raw) == (stride + 1) * SIZE, 'Incomplete image data')
    for start in range(0, len(raw), stride + 1):
        method, row = raw[start], bytearray(raw[start + 1:start + 1 + stride])
        for i in range(stride):
            left, above, corner = (row[i - 3], previous[i], previous[i - 3]) if i > 2 else (0, previous[i], 0)
            if method == 4:
                guess = left + above - corner
                predicted = min((left, above, corner), key=lambda value: abs(guess - value))
            else:
                predicted = (0, left, above, (left + above) // 2)[method]
            row[i] = (row[i] + predicted) & 255
        previous = bytes(row)
        rows.append(previous)
    return rows


def enlarged(rows, factor):
    """Every square of this size has one color, as in an image scaled up without smoothing."""
    return all(rows[y] == rows[y - y % factor] for y in range(SIZE)) and all(
        row[x:x + 3] == row[x - x % (3 * factor):][:3] for row in rows[::factor] for x in range(0, SIZE * 3, 3))


def check(folder):
    require({path.name for path in folder.iterdir()} == {'AppIcon.png', 'Contents.json'}, 'Unexpected catalog files')
    require(json.loads((folder / 'Contents.json').read_bytes()) == CONTENTS, 'Unexpected catalog entry')
    rows = pixels((folder / 'AppIcon.png').read_bytes())
    require(not enlarged(rows, 2), 'The icon is an enlarged smaller image')
    print(f'PASS: opaque {SIZE} x {SIZE} icon')


if __name__ == '__main__':
    check(Path(sys.argv[1]) if len(sys.argv) > 1 else CATALOG)
