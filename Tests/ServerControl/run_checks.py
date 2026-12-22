#!/usr/bin/env python3
"""Server settings, controller and app root on the host, with the production sources."""
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).parent


def host_source(name, folder):
    """Copy one product source; the tests supply the engine and, on Linux, the UI types."""
    code = (ROOT / 'Socks5' / name).read_text().replace('import HevSocks5Server\n', '')
    if sys.platform != 'darwin':
        code = code.replace('import SwiftUI\n', 'import Foundation\n').replace('@main\n', '').partition('#Preview')[0]
    copy = folder / Path(name).name
    copy.write_text(code)
    return copy


def run(folder, program, *sources):
    executable = folder / program
    subprocess.run(['swiftc', '-swift-version', '5', '-strict-concurrency=complete', '-warnings-as-errors',
                    *map(str, sources), '-o', str(executable)], check=True, timeout=240)
    subprocess.run([str(executable)], check=True, timeout=60)


def main():
    with tempfile.TemporaryDirectory() as name:
        folder = Path(name)
        settings = host_source('Server/ServerSettings.swift', folder)
        control = [settings, host_source('Server/ServerController.swift', folder)]
        if sys.platform != 'darwin':
            control.append(HERE / 'UIHost.swift')
        run(folder, 'configuration', settings, HERE / 'ConfigurationTests.swift')
        run(folder, 'controller', *control, HERE / 'ServerMocks.swift', HERE / 'ServerTests.swift')
        run(folder, 'transitions', *control, HERE / 'TransitionBoundary.swift', HERE / 'TransitionMatrix.swift')
        if sys.platform == 'darwin':
            print('NOT RUN: the app root needs UIHost, which stands in for SwiftUI on Linux only')
        else:
            root = [host_source(source, folder) for source in ('Socks5App.swift', 'AppRoot.swift', 'ContentView.swift')]
            run(folder, 'root', *control, *root, HERE / 'ServerMocks.swift', HERE / 'RootTests.swift')


if __name__ == '__main__':
    main()
