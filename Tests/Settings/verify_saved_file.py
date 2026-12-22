#!/usr/bin/env python3
"""The state in which every test of SettingsPersistenceUITests.swift ends, read from the data folder of the app."""
import json
from pathlib import Path
import sys

folder = Path(sys.argv[1]) / 'Library/Application Support/Socks5'
saved = json.loads((folder / 'settings.json').read_bytes())
found = {'workers': saved['server']['workers'], 'listenPort': saved['server']['listenPort'],
         'serverRunning': saved['serverRunning'], 'selectedTab': saved['selectedTab']}
wanted = {'workers': '2', 'listenPort': '1080', 'serverRunning': False, 'selectedTab': 'settings'}
if found != wanted:
    raise SystemExit(f'FAIL: the app has saved {found}, not {wanted}')
remaining = sorted(path.name for path in folder.iterdir() if path.name.startswith('.'))
if remaining:
    raise SystemExit(f'FAIL: temporary files remain: {remaining}')
print('PASS: the saved file holds what the test has entered, and no temporary file remains')
