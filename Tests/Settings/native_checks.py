#!/usr/bin/env python3
"""The app with its saved file and the built engine across several launches, with real clients on the loopback interface.

This proves nothing about an iPhone or its document picker. The engine needs IPv6.
"""
import argparse
import json
import os
from pathlib import Path

from run_checks import APP, HERE, LINUX, ROOT, SUPPORT, home, swift
from host import Host, login, refused, reach, settings


def saved_settings(program, out, workers):
    folder = out / f'launches-{workers}'
    file = folder / 'Socks5/settings.json'
    folder.mkdir()
    os.environ.update(home(folder))

    def saved():
        return json.loads(file.read_text())

    def choose(host, document):
        path = folder / 'chosen.json'
        path.write_text(json.dumps(document))
        host.turn(dict(press='Settings'), dict(press='Import JSON'), dict(file=str(path)))

    options = settings(workers=workers, authUsername='user', authPassword='\u00e9')
    document = dict(version=1, server=options, serverRunning=True, selectedTab='background',
                    background=dict(continuousLocation=False, silentAudio=True))
    with (out / 'engine.log').open('ab') as log:
        with Host(program, log) as host:
            choose(host, document)
            reach('the imported server', lambda: login(options))
            document['background']['periodicUDPEcho'] = dict(enabled=False, destinations='1.1.1.1', period='1000')
            assert saved() == document, saved()
            edited = options | dict(authPassword='e\u0301')
            host.turn(dict(press='Server'), dict(field='Auth Password', text=edited['authPassword']))
            reach('the edited password', lambda: login(edited))
            assert login(options) is False, 'The former password is still valid'
            reach('the saved password', lambda: saved()['server'] == edited)
        assert refused(edited), 'The app has not ended'

        with Host(program, log) as host:
            reach('the restored server', lambda: login(edited))
            assert login(options) is False and saved()['serverRunning']
            options = edited | dict(authUsername='\u1100\u1161', authPassword='p' * 255)
            choose(host, document | dict(server=options))
            reach('the imported replacement', lambda: login(options))
            assert login(options, authUsername='\uac00') is False and login(edited) is False
            choose(host, document | dict(version=99))
            reach('the refusal', lambda: 'The file was not imported. Unsupported settings version.' in host.turn())
            host.turn(dict(press='OK'))
            assert saved()['server'] == options and login(options), 'A refused import changed something'

            parked = file.rename(folder / 'parked')
            file.mkdir()
            host.turn(dict(press='Server'), dict(press='Stop'))
            reach('Stopped', lambda: 'Stopped' in host.turn())
            assert refused(options), 'The port is still open after Stop'
            reach('the failed save', lambda: any(text.startswith('Settings could not be saved') for text in host.turn()))
            file.rmdir()
            parked.rename(file)
            host.turn(dict(press='Settings'))
            reach('the save of Stop with the next choice', lambda: not saved()['serverRunning'])

        with Host(program, log) as host:
            reach('the loaded settings', lambda: 'Loading saved settings...' not in host.turn(dict(press='Server')))
            assert 'Stopped' in host.turn() and refused(options), 'A saved Stop was not restored'
            host.turn(dict(press='Start'))
            reach('the server with the saved values', lambda: login(options))
    print(f'PASS: {workers} workers: an import, an edit, Start and Stop reach the engine and the next launch exactly')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--core', type=Path, required=True, help='engine sources with the built libraries')
    parser.add_argument('--out', type=Path, required=True, help='folder for programs and logs')
    arguments = parser.parse_args()
    if (ROOT / 'Socks5/BackgroundKeepAlive').exists():
        print('NOT RUN: the app root with background services has tests of its own')
        return
    if not LINUX:
        print('NOT RUN: the app root needs UIHost, which stands in for SwiftUI on Linux only')
        return
    core, out = arguments.core.resolve(), arguments.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    program = swift(out, 'settings-host', APP, [HERE / name for name in (*SUPPORT, 'SettingsUIHost.swift',
                                                                       'SettingsHost.swift')], core)
    for workers in ('1', '4'):
        saved_settings(program, out, workers)


if __name__ == '__main__':
    main()
