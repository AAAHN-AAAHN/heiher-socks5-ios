#!/usr/bin/env python3
"""macOS: the archived app contains the icon for iPhone and iPad, and its images show the source artwork."""
import json
from pathlib import Path
import plistlib
import subprocess
import sys

from check_icon import CATALOG, require


def output(*command):
    return subprocess.check_output(list(map(str, command)), text=True, timeout=60)


def bitmap(image, size, out):
    """The image as an uncompressed bitmap of this size, without its header."""
    target = out / f'{image.stem}-{size}.bmp'
    output('sips', '-s', 'format', 'bmp', '-z', size, size, image, '--out', target)
    data = target.read_bytes()
    return data[int.from_bytes(data[10:14], 'little'):]


def main(app, out):
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    for key, suffix, size in (('CFBundleIcons', '', 120), ('CFBundleIcons~ipad', '~ipad', 152)):
        icon = info[key]['CFBundlePrimaryIcon']
        require(icon['CFBundleIconName'] == 'AppIcon' and 'CFBundleAlternateIcons' not in info[key], 'Icon entry ' + key)
        image = app / f'{icon["CFBundleIconFiles"][-1]}@2x{suffix}.png'
        properties = output('sips', '-g', 'pixelWidth', '-g', 'pixelHeight', '-g', 'hasAlpha', image).split()
        require(properties[-5::2] == [str(size), str(size), 'no'], f'{image.name}: {properties}')
        actual, wanted = bitmap(image, size, out), bitmap(CATALOG / 'AppIcon.png', size, out)
        difference = sum(abs(a - b) for a, b in zip(actual, wanted, strict=True)) / len(wanted)
        require(difference < 4, f'{image.name} does not show the source artwork: mean difference {difference:.1f}')
        print(f'{image.name}: mean difference {difference:.2f} of 255')
    entries = json.loads(output('xcrun', 'assetutil', '--info', app / 'Assets.car'))
    icons = [item for item in entries if item.get('Name') == 'AppIcon' and item.get('AssetType') == 'Icon Image']
    require({'phone', 'pad'} <= {item.get('Idiom') for item in icons}, 'Assets.car lacks an iPhone or iPad icon')
    require(all(item['PixelWidth'] == item['PixelHeight'] == 1024 and item['Opaque'] for item in icons), f'Icon images: {icons}')
    print('PASS: packaged icon')


if __name__ == '__main__':
    main(*map(Path, sys.argv[1:]))
