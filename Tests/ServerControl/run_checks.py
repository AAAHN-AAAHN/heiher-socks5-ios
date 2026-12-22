#!/usr/bin/env python3
"""Server settings, controller and app root on the host, with the app's own sources and an engine double."""
from pathlib import Path
import subprocess
import tempfile

from host import HERE, LINUX, ROOT, swift

SETTINGS = ['Server/ServerSettings.swift']
CONTROLLER = SETTINGS + ['Server/ServerController.swift']
APP = CONTROLLER + ['Socks5App.swift', 'AppRoot.swift', 'ContentView.swift']


def run(folder, program, app, *tests):
    subprocess.run([swift(folder, program, app, [HERE / test for test in tests])], check=True, timeout=60)


def main():
    with tempfile.TemporaryDirectory() as name:
        folder = Path(name)
        run(folder, 'configuration', SETTINGS, 'ConfigurationTests.swift')
        run(folder, 'controller', CONTROLLER, 'ServerMocks.swift', 'ServerTests.swift')
        run(folder, 'transitions', CONTROLLER, 'TransitionBoundary.swift', 'TransitionMatrix.swift')
        if (ROOT / 'Socks5/Settings').exists():
            print('NOT RUN: the app root with saved settings has tests of its own')
        elif LINUX:
            run(folder, 'root', APP, 'ServerMocks.swift', 'RootTests.swift')
        else:
            print('NOT RUN: the app root needs UIHost, which stands in for SwiftUI on Linux only')


if __name__ == '__main__':
    main()
