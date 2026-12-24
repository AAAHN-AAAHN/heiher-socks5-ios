#!/usr/bin/env python3
"""Run the audio, execution-time and location code against a simulated platform.

The product files are compiled unchanged except for their imports: AVFAudio, UIKit, CoreLocation
and SwiftUI are replaced by the doubles in this folder. Every case runs in its own process, on
the iOS 27 session API and on the older one where that matters. A last build lacks one important
protection at a time, which the named case must notice. Nothing here proves what a device does.
"""
import argparse
import concurrent.futures
import os
from pathlib import Path
import re
import subprocess
import sys

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1] / 'Socks5'
AUDIO = APP / 'BackgroundKeepAlive'
PRODUCT = ('BackgroundKeepAlive', 'LoopAudioService', 'PlaybackProgressMonitor', 'RecoveryExecutionLease')
TESTS = ('AudioEndpointBoundaryTests', 'AudioEndpointMocks', 'AudioTestSupport', 'FacadeBoundaryTests',
         'FacadePlatformMocks', 'LeaseLifecycleTests', 'LoopAudioServiceTests', 'PlaybackProgressTests')
CASE_LIMIT = 120  # Seconds. Every case has shorter limits of its own.
# On Linux one build also reports data races, which the compiler cannot see in the unchecked types.
BUILDS = (('-Onone', '-sanitize=thread') if sys.platform == 'linux' else ('-Onone',), ('-O',))
# That build would otherwise wait a second at the end of every process.
ENVIRONMENT = {**os.environ, 'TSAN_OPTIONS': 'atexit_sleep_ms=0'}

# The case and marker that notice a missing protection, its file, its code and the code without it.
PROTECTIONS = (
    ('service/pending-off-on', 'RELEASE_BARRIER_LOST', 'LoopAudioService',
     'next.stop != current.stop', 'next.stop != current.stop && !WITHOUT'),
    ('service/pending-off-on', 'ON_DOES_NOT_SHOW_THAT_IT_WAITS', 'LoopAudioService',
     '!job.ticket.on || job.ticket.stop != current.stop', '!WITHOUT && (!job.ticket.on || job.ticket.stop != current.stop)'),
    ('service/pending-reset', 'RESULT_FROM_LOST_RESOURCES_ACCEPTED', 'LoopAudioService',
     'current.epoch != job.ticket.epoch', 'current.epoch != job.ticket.epoch && !WITHOUT'),
    ('service/flapping-player', 'RESTARTS_WITHOUT_PACING', 'LoopAudioService',
     'row.count <= policy.burst', 'row.count <= policy.burst || WITHOUT'),
    ('service/repeated-failure-notice', 'REPEATED_NOTICE_PULLED_THE_RETRY', 'LoopAudioService',
     '(playing || work != nil)', '(playing || work != nil || WITHOUT)'),
    ('service/late-publication', 'PLAYING_OF_AN_OLDER_CHOICE_SHOWN', 'LoopAudioService',
     'let stale = stop != ticket.stop', 'let stale = stop != ticket.stop && !WITHOUT'),
    ('service/asset', 'BAD_FILE_IS_READ_AGAIN_AND_AGAIN', 'LoopAudioService',
     'reply.invalidAsset && !restart', 'reply.invalidAsset && !restart && !WITHOUT'),
    ('service/finite-failure', 'EPISODE_CLAIM_NOT_ENDED_BY_PLAYBACK', 'LoopAudioService',
     'if lease == nil {', 'if lease == nil || WITHOUT {'),
    ('endpoint/off-at-play', 'AUDIO_WORK_AFTER_OFF', 'LoopAudioService',
     'ticket.on && ticket.stop == input.stop', 'WITHOUT || ticket.on && ticket.stop == input.stop'),
    ('endpoint/media-reset', 'RESET_SESSION_NOT_CONFIGURED_AGAIN', 'LoopAudioService',
     'configuredEpoch != context.epoch', 'configuredEpoch != context.epoch && !WITHOUT'),
    ('lease/orders', 'EXPIRATION_BEFORE_THE_REQUEST_RETURNED', 'RecoveryExecutionLease',
     'let late = ended', 'let late = ended && !WITHOUT'),
    ('lease/orders', 'END_THEN_EXPIRATION', 'RecoveryExecutionLease',
     'let end = giveBack\n        giveBack = nil', 'let end = giveBack\n        if !WITHOUT { giveBack = nil }'),
    ('facade/process-extension', 'WRONG_PROTECTION_FOR_THE_PROCESS', 'RecoveryExecutionLease',
     'image.contains(".appex/")', 'image.contains(".appex/") && !WITHOUT'),
    ('facade/process-extension-of-hidden-host', 'WRONG_PROTECTION_FOR_THE_PROCESS', 'RecoveryExecutionLease',
     'getenv("LP_HOME_PATH") != nil', 'getenv("LP_HOME_PATH") != nil && !WITHOUT'),
    ('facade/process-guest', 'PREFERENCES_OF_ANOTHER_APP_CHANGED', 'LoopAudioService',
     'ProcessKind.current != .guest', 'ProcessKind.current != .guest || WITHOUT'),
    ('facade/process-guest', 'WRONG_PROMISE_ON_THE_SCREEN', 'BackgroundKeepAlive',
     'ProcessKind.current == .guest', 'ProcessKind.current == .guest && !WITHOUT'),
    ('facade/process-guest-of-hidden-host', 'PREFERENCES_OF_ANOTHER_APP_CHANGED', 'RecoveryExecutionLease',
     'getenv("LC_HOME_PATH") == nil', 'getenv("LC_HOME_PATH") == nil || WITHOUT'),
    ('facade/process-app-with-inserted-library', 'PREFERENCES_NOT_SET', 'RecoveryExecutionLease',
     'header?.pointee.filetype == UInt32(MH_EXECUTE)', 'header?.pointee.filetype == UInt32(MH_EXECUTE) || WITHOUT'),
    ('facade/process-app-through-link', 'PREFERENCES_NOT_SET', 'RecoveryExecutionLease',
     'resolved(Bundle.main.bundlePath)', '(WITHOUT ? Bundle.main.bundlePath : resolved(Bundle.main.bundlePath))'),
    ('progress/undecidable', 'UNDECIDABLE_POSITION_WAS_JUDGED', 'PlaybackProgressMonitor',
     'explained() ? 0', 'explained() && !WITHOUT ? 0'),
    ('progress/rebuild-budget', 'MORE_THAN_ONE_REBUILD_PER_EPISODE', 'PlaybackProgressMonitor',
     '&& !rebuilt && now - rebuiltAt >= Self.rebuildSpacing', '&& (WITHOUT || !rebuilt && now - rebuiltAt >= Self.rebuildSpacing)'),
    ('facade/nested-off', 'OLDER_ON_OVERWROTE_NESTED_OFF', 'BackgroundKeepAlive',
     'if changed || stopping { objectWillChange.send() }',
     'if changed || stopping { objectWillChange.send() }\n        if WITHOUT { audioEnabled = enabled }'),
    ('facade/own-release-reported-late', 'OWN_RELEASE_STOPPED_NEWER_PLAYBACK', 'BackgroundKeepAlive',
     'context?.source == .app ? .hint', 'context?.source == .app && !WITHOUT ? .hint'),
    ('facade/location', 'OLD_LOCATION_CALLBACK_WAS_USED', 'BackgroundKeepAlive',
     'locationEnabled && manager === locationManager\n', 'WITHOUT || locationEnabled && manager === locationManager\n'),
)

# Lets the tests reach the actual adapter, whose type is private to its file.
ACCESS = '''
extension LoopAudioService {
    static func tested(policy: Policy = Policy(),
                       leaseProvider: @escaping RecoveryExecutionLease.Provider = { _ in nil }) -> LoopAudioService {
        LoopAudioService(policy: policy, leaseProvider: leaseProvider) { queue, event in
            queue.setSpecific(key: AudioSim.queueKey, value: true)
            return AudioEndpoint(queue: queue, event: event)
        }
    }
    var testQueueQualities: [DispatchQoS] { queueOwner.testQueueQualities }
}
extension LoopAudioQueueOwner {
    var testQueueQualities: [DispatchQoS] { [control.qos, io.qos] }
}
'''


def product_source(name, weakened):
    """The product file with the platform frameworks replaced by the doubles."""
    text = (AUDIO / (name + '.swift')).read_text()
    for number, (_, _, file, code, weak) in enumerate(PROTECTIONS if weakened else ()):
        if file == name:
            if text.count(code) != 1:
                raise SystemExit('FAIL: PROTECTIONS does not match ' + name + ': ' + code)
            text = text.replace(code, weak.replace('WITHOUT', '(AudioSim.without == ' + str(number) + ')'))
    text = re.sub(r'^(?:@preconcurrency )?import (?:AVFAudio|CoreLocation|MachO|SwiftUI|UIKit)$', 'import Foundation',
                  text, flags=re.M)
    text = re.sub(r'^ *#if canImport\((?:AVFAudio|UIKit)\).*$', '#if true', text, flags=re.M)
    text = text.replace('#available(iOS 27.0, *)', 'AudioSim.modern')
    return text + ACCESS if name == 'LoopAudioService' else text


def root_view():
    """The source of the root view, or nothing if it leaves the stored choice to another owner."""
    text = (APP / 'AppRoot.swift').read_text()
    return text if '@AppStorage("background.silentAudio")' in text else ''


def test_source(name, _):
    """The test file; the facade cases use the audio switch of the root view."""
    text = (HERE / (name + '.swift')).read_text()
    if name == 'FacadeBoundaryTests' and root_view():
        setters = re.findall(r'audioEnabled: Binding\(get: \{ audioEnabled \}, set: \{ value in\n(.*?)\n\s*\}\)\)', root_view(), re.S)
        marker = '        // check_audio.py puts the setter from AppRoot.swift here.\n'
        if len(setters) != 1 or text.count(marker) != 1:
            raise SystemExit('FAIL: the audio switch was not found in AppRoot.swift')
        text = text.replace(marker, setters[0] + '\n')
    return text


def build(folder, flags, weakened=False):
    """Compile product and tests into one executable."""
    folder.mkdir(parents=True, exist_ok=True)
    paths = []
    for names, source in ((PRODUCT, product_source), (TESTS, test_source)):
        for name in names:
            path = folder / (name + '.swift')
            path.write_text(source(name, weakened))
            paths.append(path)
    executable = folder / 'audio-tests'
    command = ['swiftc', '-swift-version', '5', '-strict-concurrency=complete', '-warnings-as-errors',
               '-parse-as-library', *flags, *paths, '-o', executable]
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode:
        raise SystemExit('FAIL: compile ' + ' '.join(flags) + '\n' + result.stdout + result.stderr)
    return executable


def run_case(executable, case):
    """Return the problem of one case, or None."""
    name, *options = case.split()
    try:
        result = subprocess.run([executable, name, AUDIO / 'Silence.wav', *options],
                                env=ENVIRONMENT, capture_output=True, text=True, timeout=CASE_LIMIT)
    except subprocess.TimeoutExpired:
        return 'no end within ' + str(CASE_LIMIT) + ' s'
    if result.returncode == 0 and result.stdout == 'PASS ' + name + '\n':
        return None
    return (result.stderr or result.stdout).strip() or 'exit status ' + str(result.returncode)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--out', type=Path, required=True, help='folder for the compiled tests')
    parser.add_argument('--only', action='append', metavar='REGEX', help='run only the matching cases')
    parser.add_argument('--repeat', type=int, default=1, help='runs of each case')
    parser.add_argument('--jobs', type=int, default=2, help='cases that run at the same time')
    options = parser.parse_args()
    failures = runs = 0
    with concurrent.futures.ThreadPoolExecutor(options.jobs) as pool:
        for flags in BUILDS:
            executable = build(options.out / flags[0].strip('-'), flags)
            cases = subprocess.run([executable], capture_output=True, text=True, check=True).stdout.splitlines()
            if not root_view():
                cases = [case for case in cases if not case.startswith('facade/root-')]
                print('Not run: facade/root-*. The owner of the settings tests how it stores the choice.')
            cases = [case for case in cases if not options.only or any(re.search(only, case) for only in options.only)]
            if not cases:
                raise SystemExit('FAIL: no such case')
            for case, problem in zip(cases * options.repeat,
                                     pool.map(lambda case: run_case(executable, case), cases * options.repeat)):
                runs += 1
                if problem:
                    failures += 1
                    print('FAIL:', *flags, case, '-', problem, flush=True)
            print(*flags, len(cases), 'cases,', options.repeat, 'runs each', flush=True)
        if not options.only:
            executable = build(options.out / 'weakened', ('-Onone',), weakened=True)
            tests = [case + ' ' + str(number) for number, (case, *_) in enumerate(PROTECTIONS)]
            for problem, (case, marker, _, code, _) in zip(pool.map(lambda case: run_case(executable, case), tests), PROTECTIONS):
                runs += 1
                if (problem or '').split()[:2] != ['FAIL', marker]:
                    failures += 1
                    print('FAIL:', case, 'does not notice the missing protection', repr(code), '-', problem, flush=True)
            print(len(PROTECTIONS), 'missing protections', flush=True)
    print(('FAIL' if failures else 'PASS') + ': audio and location host tests,', runs, 'runs,', failures, 'failed')
    return failures > 0


if __name__ == '__main__':
    sys.exit(main())
