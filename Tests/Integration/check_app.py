#!/usr/bin/env python3
"""The complete app with the built engine on this computer, real clients and a receiver on UDP port 7.

SwiftUI, audio and location are stand-ins: this proves how the features work together, not what iOS does.
The engine needs IPv6 and the receiver needs the right to use port 7.
"""
import argparse
from decimal import Decimal, ROUND_HALF_UP
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import time

TESTS = Path(__file__).resolve().parents[1]
APP = TESTS.parent / 'Socks5'
sys.path[:0] = [str(TESTS / name) for name in ('Settings', 'ServerControl', 'Background')]
from native_checks import saved_settings
from run_checks import home
from host import LINUX, Host, connect, libraries, login, negotiate, reach, receive, settings
from udp_echo_receiver import Receiver

FRAMEWORKS = ('AVFAudio', 'Combine', 'CoreLocation', 'MachO', 'SwiftUI', 'UIKit', 'UniformTypeIdentifiers')
STAND_INS = ('ServerControl/UIHost', 'Settings/HostProvider', 'Settings/SettingsUIHost', 'Background/AudioEndpointMocks',
             'Background/FacadePlatformMocks', 'Integration/AppUIHost')
AUDIO, LOCATION, ECHO = 'Loop silent WAV', 'Continuous location', 'Periodic UDP Echo'
SENDING, WAITING = 'Sending UDP Echo', 'Waiting for SOCKS5 server'


def build(core, out, name, *tests):
    """Compile the app's own sources with a test. Apple's modules are empty here; the stand-ins supply their types."""
    modules, copies = out / 'modules', out / 'sources'
    compiler = ['swiftc', '-swift-version', '5', '-module-cache-path', out / 'cache']
    if not modules.exists():
        modules.mkdir(parents=True)
        copies.mkdir()
        (out / 'empty.swift').write_text('@_exported import Foundation\n')
        for framework in FRAMEWORKS:
            subprocess.run([*compiler, '-emit-module', '-module-name', framework, '-emit-module-path',
                            modules / (framework + '.swiftmodule'), out / 'empty.swift'], check=True)
        shutil.copy(core / 'src/hev-main.h', modules)
        (modules / 'module.modulemap').write_text('module HevSocks5Server { header "hev-main.h" export * }\n')
        for path in APP.rglob('*.swift'):
            (copies / path.name).write_text(path.read_text().replace('@main\n', '').partition('#Preview')[0])
        shutil.copy(APP / 'BackgroundKeepAlive/Silence.wav', out)
    sources = [*sorted(copies.iterdir()), *(TESTS / (test + '.swift') for test in (*STAND_INS, *tests))]
    subprocess.run([*compiler, '-strict-concurrency=complete', '-warnings-as-errors', '-I', modules, *sources,
                    *libraries(core), '-Xlinker', '-lpthread', '-o', out / name], check=True)
    return out / name


def inherited_root_tests(core, out):
    """The tests of saved settings that need a root run here with the one of the complete app."""
    # The engine double replaces the calls that start and stop the server.
    program = build(core, out, 'root', 'ServerControl/ServerMocks', 'Settings/StorageTestSupport', 'Settings/SettingsRootTests')
    folder = out / 'root-files'
    folder.mkdir()
    subprocess.run([program], check=True, timeout=120, env=home(folder))
    program = build(core, out, 'settings-host', 'Settings/SettingsHost')
    for workers in ('1', '4'):
        saved_settings(program, out, workers)


class App(Host):
    """One launch of the app. Its files stay in the folder for the next one."""

    def __init__(self, program, folder, log, active=True):
        self.folder, self.file = folder, folder / 'Socks5/settings.json'
        folder.mkdir(exist_ok=True)
        os.environ.update(home(folder))
        super().__init__(program, log)
        if active:
            self.turn(dict(window='active'))

    def until(self, state, condition):
        reach(state, lambda: condition(self.turn()))
        return self.turn()

    def show(self, tab):
        return self.turn(dict(press=tab))

    def switch(self, name, on):
        return self.turn(dict(press='Background'), dict(toggle=name, on=on))

    def serve(self, on):
        """Press Start or Stop and wait for the server and Echo."""
        self.turn(dict(press='Server'), dict(press='Start' if on else 'Stop'))
        self.until('Running' if on else 'Stopped', lambda now: ('Running' if on else 'Stopped') in now['texts'])
        self.show('Background')

    def echoes(self, state):
        return self.until(state, lambda now: now['values']['background.udpEcho.state'] == state)

    def load(self, document):
        path = self.folder / 'chosen.json'
        path.write_text(json.dumps(document))
        self.turn(dict(press='Settings'), dict(press='Import JSON'), dict(file=str(path)))
        # The import opens the Background tab. A tab pressed here would hand everything to the services again.
        return self.until('the finished import', lambda now: 'background.udpEcho.state' in now['values'])

    def saved(self):
        return json.loads(self.file.read_text())


def document(server, running=True, audio=False, location=False, echo=False, destinations='127.0.0.1', tab='background'):
    return dict(version=1, server=server, serverRunning=running, selectedTab=tab, background=dict(
        silentAudio=audio, continuousLocation=location,
        periodicUDPEcho=dict(enabled=echo, destinations=destinations, period='50')))


def sent(now):
    return int(now['values']['background.udpEcho.sentCount'].split()[-1])


def reasons(now, failed):
    """How often the screen tells why the settings could not be loaded or saved."""
    return sum(text.startswith('Settings could not be ' + failed) for text in now['texts'])


def rising(receiver, family):
    """More datagrams arrive now than before."""
    before = receiver.ask()['counts'][family]
    reach('more datagrams of IPv' + family, lambda: receiver.ask()['counts'][family] >= before + 3)


def silent(receiver, *families):
    time.sleep(.1)
    before = receiver.ask()['counts']
    time.sleep(.4)
    after = receiver.ask()['counts']
    assert all(after[family] == before[family] for family in families), (families, before, after)


def independent_services(open_app, receiver):
    """Server, audio, location and Echo each follow their own switch."""
    with open_app('services') as app:
        app.load(document(settings(), running=False))
        for name, key in ((AUDIO, 'audio'), (LOCATION, 'location')):
            app.switch(name, True)
            app.until(name, lambda now: now[key])
        app.turn(dict(window='located'))
        shown = ' '.join(app.turn()['texts'])
        assert 'Continuous location active Reads 1 Last read hour:minute:second' in shown, shown
        app.switch(ECHO, True)
        app.echoes(WAITING)
        app.serve(True)
        app.echoes(SENDING)
        rising(receiver, '4')
        app.switch(AUDIO, False)
        now = app.until('audio off', lambda now: not now['audio'])
        assert now['location'] and now['values']['background.udpEcho.state'] == SENDING
        app.switch(AUDIO, True)
        app.serve(False)
        now = app.echoes(WAITING)
        assert now['audio'] and now['location'], now
        silent(receiver, '4')
        app.serve(True)
        app.echoes(SENDING)
        app.switch(ECHO, False)
        app.switch(LOCATION, False)
        now = app.until('location off', lambda now: not now['location'])
        silent(receiver, '4')
        assert now['audio'] and login(app.saved()['server']), 'Off of one service ended another'
    print('PASS: server, audio, location and Echo start and stop independently')


def counted_echo(open_app, receiver):
    """The table shows both ends of the app's own connection and the destination, in this run only."""
    with open_app('counted') as app:
        for user, password, control in (('', '', 25), ('user', 'secret', 40)):
            app.load(document(settings(authUsername=user, authPassword=password), destinations='127.0.0.2'))
            for _ in range(6):
                before = receiver.ask()['counts']['4']

                def counted(now):
                    count = sent(now)
                    own = control + 22 * count
                    return count >= 3 and receiver.ask()['counts']['4'] - before == count and now['peers'] == {
                        '127.0.0.1': [own, own], '127.0.0.2': [count, count], 'Unattributed': [0, 0]}

                app.switch(ECHO, True)
                # The numbers agree between two datagrams. Off can cut the last exchange short.
                app.until('every byte at both ends', counted)
                app.switch(ECHO, False)
                app.show('Statistics')
                reach('both peers in the table', lambda: '127.0.0.2' in app.turn()['texts'])
                texts = app.turn()['texts']
                assert texts.index('Total') < texts.index('127.0.0.1') < texts.index('127.0.0.2'), texts
                assert not app.show('Background')['sampling'], 'A hidden table is read'
                app.serve(False)
                app.serve(True)
    print('PASS: Statistics counts every byte of Echo once at both ends, from zero in each server run')


def table_columns(open_app, _):
    """Each cell shows its own direction. Statistics reads only in front, and every visit starts with the speed 0."""
    def cells(now, address, row):
        table = next((name for name, text in now['values'].items() if text == address), None)
        return [now['values'].get(f'{table}-{row}-{column}') for column in ('in', 'out', 'sum')]

    def volumes(received, sent):
        return [f"{(Decimal(count) / 1000).quantize(Decimal('0.01'), ROUND_HALF_UP)} KB"
                for count in (received, sent, received + sent)]

    options = settings()
    with open_app('columns') as app, socket.create_server(('127.0.0.3', 0)) as service:
        app.load(document(options))
        reach('the server', lambda: login(options))
        app.show('Statistics')
        with connect(options) as client:
            assert negotiate(client, '', '')
            client.sendall(bytes([5, 1, 0, 1, 127, 0, 0, 3]) + service.getsockname()[1].to_bytes(2, 'big'))
            assert receive(client, 10)[1] == 0
            with service.accept()[0] as destination:
                def one_way():
                    client.sendall(bytes(1000))
                    receive(destination, 1000)
                    now = app.turn()
                    toward, back, both = cells(now, '127.0.0.3', 'speed')
                    return toward == both != back == '0.00 Kbps' and cells(now, '127.0.0.1', 'speed') == [back, toward, both]
                reach('speeds of one direction', one_way)

                assert not app.turn(dict(window='background'))['sampling'], 'The table is read behind another app'
                client.sendall(bytes(100000))
                receive(destination, 100000)
                time.sleep(.55 - time.time() % .5)      # Long before the second reading of the next visit.
                app.turn(dict(window='active'))
                now = app.until('the bytes that came meanwhile', lambda now: cells(now, '127.0.0.3', 'usage')
                                == volumes(*now['peers']['127.0.0.3']))
                assert cells(now, '127.0.0.3', 'speed') == ['0.00 Kbps'] * 3, 'The time away counts as a speed'
        app.until('the volumes that the engine counted', lambda now: all(
            cells(now, address, 'usage') == volumes(*now['peers'][address]) for address in ('127.0.0.1', '127.0.0.3')))
    print('PASS: every cell of a table shows its own direction, only the front is read, and a visit starts with the speed 0')


def udp_address_family(open_app, receiver):
    """Echo connects with the address family of the UDP address that the running server has."""
    with open_app('family') as app:
        for address in ('127.0.0.1', '::1'):
            app.load(document(settings(listenAddress='::', udpListenAddress=address), echo=True, destinations='127.0.0.2'))
            app.echoes(SENDING)
            rising(receiver, '4')
            assert set(app.turn()['peers']) == {address, '127.0.0.2', 'Unattributed'}, app.turn()['peers']
    print('PASS: Echo reaches a server with a UDP address of either family')


def imported_together(open_app, receiver):
    """An import that replaces the server and the destinations leaves nothing going to the old ones."""
    with open_app('imports') as app:
        first = document(settings(), echo=True, destinations='127.0.0.1')
        second = document(settings(authUsername='user', authPassword='secret'), echo=True, destinations='::1')
        for turn in range(20):
            chosen, family, other = (first, '4', '6') if turn % 2 == 0 else (second, '6', '4')
            app.load(chosen)
            app.echoes(SENDING)
            rising(receiver, family)
            silent(receiver, other)
            assert app.saved() == chosen, app.saved()
        app.load(document(settings(), running=False, audio=True, location=True))
        now = app.until('the imported choices', lambda now: now['audio'] and now['location'])
        assert now['values']['background.udpEcho.state'] == 'Off' and login(second['server']) is None
        silent(receiver, '4', '6')
    print('PASS: an import replaces server, destinations and switches together')


def replaced_window(open_app, receiver):
    """iOS can discard the window. The services go on, and the next window controls them."""
    with open_app('window') as app:
        options = settings()
        app.load(document(options, audio=True, location=True, echo=True))
        count = sent(app.echoes(SENDING))
        app.turn(dict(window='background'), dict(window='discard'))
        rising(receiver, '4')
        now = app.turn()
        assert now['audio'] and now['location'] and login(options), now
        app.turn(dict(window='open'), dict(window='active'))
        now = app.until('the continued count', lambda now: sent(now) > count)
        assert now['values']['background.udpEcho.state'] == SENDING, now
        app.serve(False)
        assert login(options) is None, 'The new window did not stop the server'
        now = app.echoes(WAITING)
        assert now['audio'] and now['location']

        with socket.create_server(('127.0.0.1', int(options['listenPort']))):
            app.turn(dict(press='Server'), dict(press='Start'))
            failed = app.until('the failed start', lambda now: any(text.startswith('Server exited') for text in now['texts']))
        for window in ('active', 'open', 'active'):
            app.turn(*([dict(window='discard')] if window == 'open' else []), dict(window=window))
            time.sleep(.2)
            assert login(options) is None and app.turn()['texts'] == failed['texts'], 'A window repeated a failed start'
    print('PASS: services outlive their window, and a new window starts nothing')


def next_launch(open_app, receiver):
    """A new process continues with everything that was on, and with nothing that was off."""
    options = settings(authUsername='user', authPassword='secret')
    with open_app('launch') as app:
        app.load(document(options, audio=True, location=True, echo=True))
        app.echoes(SENDING)
    silent(receiver, '4')
    assert login(options) is None
    with open_app('launch', active=False) as app:
        now = app.until('the restored tab', lambda now: 'background.udpEcho.state' in now['values'])
        assert not now['location'], 'Location has started before the app is in front'
        app.turn(dict(window='active'))
        app.echoes(SENDING)
        rising(receiver, '4')
        app.until('audio and location', lambda now: now['audio'] and now['location'])
        assert login(options)
        app.serve(False)
        for name in (AUDIO, LOCATION, ECHO):
            app.switch(name, False)
        app.show('Statistics')
        reach('the saved choices', lambda: app.saved() == document(options, running=False, tab='statistics'))
    with open_app('launch') as app:
        app.until('the restored tab', lambda now: 'Total' in now['texts'])
        time.sleep(.3)
        now = app.show('Background')
        assert not now['audio'] and not now['location'] and now['values']['background.udpEcho.state'] == 'Off'
        assert login(options) is None
        silent(receiver, '4')
        assert not list(app.folder.rglob('periodic-udp-echo.json')), 'Echo keeps a file of its own'
    print('PASS: the next launch restores the tab, the server and every background service')


def failed_save(open_app, _):
    """A choice on the Background tab applies although it cannot be saved, and the tab tells why."""
    options = settings()
    with open_app('failed') as app:
        app.load(document(options, running=False, audio=True))
        app.until('audio', lambda now: now['audio'])
        app.file.unlink()
        app.file.mkdir()
        app.switch(AUDIO, False)
        now = app.until('silence and the reason', lambda now: not now['audio'] and reasons(now, 'saved'))
        assert reasons(now, 'saved') == 1, now
        app.file.rmdir()
        app.switch(LOCATION, True)
        both = document(options, running=False, location=True)
        app.until('both choices in the file', lambda now: not reasons(now, 'saved') and app.saved() == both)
    print('PASS: the Background tab tells why a choice is not saved, until a later save contains it')


def unread_settings(open_app, receiver):
    """While the saved file cannot be read, switches work, and nothing else can replace it."""
    options = settings()
    stored = document(options, location=True, echo=True)
    with open_app('unread') as app:
        app.load(stored)
    app.file.write_text('not JSON')
    with open_app('unread') as app:
        now = app.until('the reason on the first screen', lambda now: reasons(now, 'loaded'))
        assert reasons(now, 'loaded') == 1 and 'Total' in now['texts'], now
        now = app.show('Background')
        assert reasons(now, 'loaded') == 1 and AUDIO in now['usable'] and ECHO not in now['usable'] and now['fields'] == 0, now
        app.switch(AUDIO, True)
        app.until('audio', lambda now: now['audio'])
        assert 'Start' not in app.show('Server')['usable'] and login(options) is None
        assert app.file.read_text() == 'not JSON', 'The app replaced a file that it could not read'
        silent(receiver, '4')
        app.file.write_text(json.dumps(stored))
        app.turn(dict(press='Background'), dict(window='background'), dict(window='active'))
        now = app.echoes(SENDING)
        assert now['audio'] and ECHO in now['usable'] and now['fields'] == 2, now
        app.until('location', lambda now: now['location'])
        assert login(options)
        stored['background']['silentAudio'] = True
        reach('the early choice in the file', lambda: app.saved() == stored)
    print('PASS: an unread file locks its values, keeps the switches usable and is applied once it can be read')


def main():
    tests = {test.__name__: test for test in (independent_services, counted_echo, table_columns, udp_address_family,
                                              imported_together, replaced_window, next_launch, failed_save,
                                              unread_settings)}
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--core', type=Path, required=True, help='engine sources with the built libraries')
    parser.add_argument('--out', type=Path, required=True, help='folder for the program, its files and logs')
    parser.add_argument('names', nargs='*', help='run only these tests of the services together')
    arguments = parser.parse_args()
    if set(arguments.names) - tests.keys():
        parser.error('the tests are ' + ', '.join(tests))
    if not LINUX:
        print('NOT RUN: the complete app runs on a stand-in for SwiftUI, which exists for Linux only')
        return
    core, out = arguments.core.resolve(), arguments.out.resolve()
    if not arguments.names:
        inherited_root_tests(core, out)
    program = build(core, out, 'app', 'Integration/AppHost')
    with (out / 'engine.log').open('ab') as log, Receiver('127.0.0.1', '127.0.0.2', '::1') as receiver:
        for test in arguments.names or tests:
            tests[test](lambda name, **state: App(program, out / name, log, **state), receiver)


if __name__ == '__main__':
    main()
