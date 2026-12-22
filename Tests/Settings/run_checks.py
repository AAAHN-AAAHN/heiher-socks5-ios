#!/usr/bin/env python3
"""The settings document, its store and the app root on the host, with the app's own sources and real files."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).parent
sys.path.insert(0, str(HERE.parent / 'ServerControl'))
from host import LINUX, ROOT, swift

STORE = ['Server/ServerSettings.swift', 'Settings/AppSettings.swift', 'Settings/SettingsStore.swift']
APP = STORE + ['Server/ServerController.swift', 'Settings/SettingsView.swift', 'Socks5App.swift', 'AppRoot.swift',
               'ContentView.swift']
SUPPORT = ['HostProvider.swift', 'StorageTestSupport.swift']


def home(folder):
    """An environment that keeps the settings, preferences and temporary files of a program in this folder."""
    return dict(os.environ, HOME=str(folder), XDG_DATA_HOME=str(folder), XDG_CONFIG_HOME=str(folder), TMPDIR=str(folder))


def run(folder, program, app, *tests):
    executable = swift(folder, program, app, [HERE / test for test in tests])
    subprocess.run([executable], check=True, timeout=120, env=home(folder))


def main():
    with tempfile.TemporaryDirectory() as name:
        folder = Path(name)
        run(folder, 'document', STORE, *SUPPORT, 'SettingsTests.swift')
        run(folder, 'storage', STORE, *SUPPORT, 'StorageTests.swift')
        if (ROOT / 'Socks5/BackgroundKeepAlive').exists():
            print('NOT RUN: the app root with background services has tests of its own')
        elif LINUX:
            run(folder, 'root', APP, *SUPPORT, 'SettingsUIHost.swift', '../ServerControl/ServerMocks.swift',
                'SettingsRootTests.swift')
        else:
            print('NOT RUN: the app root needs UIHost, which stands in for SwiftUI on Linux only')


if __name__ == '__main__':
    main()
