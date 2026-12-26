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
    # The latest choice and what waits for it.
    ('service/pending-off-on', 'RELEASE_BARRIER_LOST', 'LoopAudioService',
     'next.stop != current.stop', 'next.stop != current.stop && !WITHOUT'),
    ('service/pending-off-on', 'ON_DOES_NOT_SHOW_THAT_IT_WAITS', 'LoopAudioService',
     '!job.ticket.on || job.ticket.stop != current.stop', '!WITHOUT && (!job.ticket.on || job.ticket.stop != current.stop)'),
    ('endpoint/off-at-play', 'AUDIO_WORK_AFTER_OFF', 'LoopAudioService',
     'ticket.on && ticket.stop == input.stop', 'WITHOUT || ticket.on && ticket.stop == input.stop'),
    ('service/off-ignores-signals', 'SIGNAL_WORKED_WHILE_OFF', 'LoopAudioService',
     'ticket.on && enqueueLocked()', '(ticket.on || WITHOUT) && enqueueLocked()'),
    ('service/off-ends-the-failure', 'ON_WAITED_FOR_THE_OLD_FAILURE', 'LoopAudioService',
     'retryAt = 0\n', 'if !WITHOUT { retryAt = 0 }\n'),
    ('service/off-ends-the-failure', 'OLD_CLAIM_KEPT_AFTER_OFF', 'LoopAudioService',
     '            endEpisode()\n            if !current.on {', '            if !WITHOUT { endEpisode() }\n            if !current.on {'),
    ('endpoint/release-failure', 'REFUSED_RELEASE_HELD_UP_ON', 'LoopAudioService',
     'releaseBarrier = false //', 'releaseBarrier = WITHOUT && reply.error != nil //'),
    ('service/duplicate-completion', 'DUPLICATE_COMPLETION_STARTED_AGAIN', 'LoopAudioService',
     'timing.id == job.id, timing.resultAvailableAt == nil', 'timing.id == job.id, WITHOUT || timing.resultAvailableAt == nil'),
    ('service/late-publication', 'PLAYING_OF_AN_OLDER_CHOICE_SHOWN', 'LoopAudioService',
     'let stale = stop != ticket.stop', 'let stale = stop != ticket.stop && !WITHOUT'),
    ('service/late-publication-after-off', 'PLAYING_SHOWN_AFTER_OFF', 'LoopAudioService',
     'state.text.hasPrefix("Off") ? state.text', 'WITHOUT || state.text.hasPrefix("Off") ? state.text'),

    # What a signal does, and how often.
    ('service/storm', 'SIGNALS_QUEUED_UP', 'LoopAudioService',
     'guard !drainQueued else', 'guard !drainQueued || WITHOUT else'),
    ('service/repeated-failure-notice', 'REPEATED_NOTICE_PULLED_THE_RETRY', 'LoopAudioService',
     '(playing || work != nil)', '(playing || work != nil || WITHOUT)'),
    ('service/flapping-player', 'RESTARTS_WITHOUT_PACING', 'LoopAudioService',
     'row.count <= policy.burst', 'row.count <= policy.burst || WITHOUT'),
    ('service/burst-returns', 'BURST_DID_NOT_RETURN', 'LoopAudioService',
     '{ row.count = 0 }', '{ if !WITHOUT { row.count = 0 } }'),
    ('service/opportunity-flood', 'OPPORTUNITY_FLOOD_MULTIPLIED_RETRIES', 'LoopAudioService',
     '|| resumed ||', '|| resumed || WITHOUT && signals.resume ||'),
    ('service/opportunity-flood', 'OPPORTUNITY_FLOOD_MULTIPLIED_RETRIES', 'LoopAudioService',
     'usable = signals.available && early(.available)', 'usable = signals.available && (WITHOUT || early(.available))'),
    ('service/stops-in-a-row', 'RESTARTS_WITHOUT_PACING', 'LoopAudioService',
     'signals.resume && early(.resume)', 'signals.resume && (WITHOUT && interrupted || early(.resume))'),
    ('service/stops-in-a-row', 'NEXT_STOP_NOT_CHECKED', 'LoopAudioService',
     'signals.hint || stopped && !interrupted', 'signals.hint || stopped && !interrupted && !WITHOUT'),
    ('service/hint-flood', 'HINT_FLOOD_MULTIPLIED_CHECKS', 'LoopAudioService',
     '&& early(.hint)', '&& (WITHOUT || early(.hint))'),
    ('service/stop-during-check', 'STOP_NOT_SHOWN', 'LoopAudioService',
     'if current.on && !assetBlocked', 'if current.on && !assetBlocked && !WITHOUT'),
    ('service/still-player', 'ROUTE_CHANGE_KEPT_OLD_SAMPLES', 'LoopAudioService',
     'if signals.route', 'if signals.route && !WITHOUT'),

    # The stages of a recovery.
    ('endpoint/interruption', 'INTERRUPTED_PLAYER_WAS_REPLACED', 'LoopAudioService',
     'case .interrupted: inbox.stopped = true', 'case .interrupted: inbox.stopped = true; if WITHOUT { inbox.invalidated = true }'),
    ('service/stop-during-start', 'CLAIM_ENDED_BEFORE_THE_LOOK', 'LoopAudioService',
     'restart = true; check = true', 'restart = true; check = !WITHOUT'),
    ('service/stops-in-a-row', 'STOP_NOT_RECOVERED_AT_ONCE', 'LoopAudioService',
     'check = false\n', 'check = false; if WITHOUT { restart = false }\n'),
    ('service/stops-in-a-row', 'STOP_NOT_RECOVERED_AT_ONCE', 'LoopAudioService',
     '!restart, Self.now < retryAt', 'WITHOUT || !restart, Self.now < retryAt'),
    ('service/stop-during-check', 'STOP_DURING_CHECK_NOT_RECOVERED', 'LoopAudioService',
     'job.command == .inspect && !playing', 'job.command == .inspect && !playing && !WITHOUT'),
    ('service/pending-reset', 'RESULT_FROM_LOST_RESOURCES_ACCEPTED', 'LoopAudioService',
     'releaseBarrier || rebuild ||', 'releaseBarrier || rebuild && !WITHOUT ||'),
    ('service/reset-with-the-result', 'RESULT_FROM_LOST_RESOURCES_ENDED_THE_EPISODE', 'LoopAudioService',
     '        take()\n        work = nil', '        if !WITHOUT { take() }\n        work = nil'),
    ('service/stop-during-check', 'STOP_DURING_CHECK_WAITED_FOR_THE_INTERVAL', 'LoopAudioService',
     'case .mediaLost: inbox.stopped = true', 'case .mediaLost: inbox.stopped = !WITHOUT'),
    ('service/failing-decoder', 'DECODER_ERROR_NOT_RECOVERED', 'LoopAudioService',
     'interrupted || signals.broken ||', 'interrupted || signals.broken && !WITHOUT ||'),
    ('service/stages', 'WRONG_ORDER_OF_THE_STAGES', 'LoopAudioService',
     'reply.knownFailure != .stopped', '(WITHOUT || reply.knownFailure != .stopped)'),
    ('service/stages', 'WRONG_ORDER_OF_THE_STAGES', 'LoopAudioService',
     'if job.command == .start(rebuild: true)', 'if job.command == .start(rebuild: true) || WITHOUT && job.command != .inspect'),
    ('service/stages', 'WRONG_ORDER_OF_THE_STAGES', 'LoopAudioService',
     'tries = max(tries, policy.burst + 1)', 'if !WITHOUT { tries = max(tries, policy.burst + 1) }'),
    ('service/stages', 'WRONG_ORDER_OF_THE_STAGES', 'LoopAudioService',
     'tries = 0; renewAt = 0', 'tries = 0; if !WITHOUT { renewAt = 0 }'),
    ('service/short-playback', 'WRONG_ORDER_OF_THE_STAGES', 'LoopAudioService',
     'rebuild || tries >= policy.burst', 'rebuild || tries >= policy.burst && !WITHOUT'),
    ('service/short-playback', 'WRONG_ORDER_OF_THE_STAGES', 'LoopAudioService',
     'sample.startedAt >= retryAt', 'WITHOUT || sample.startedAt >= retryAt'),
    ('service/short-playback', 'WRONG_ORDER_OF_THE_STAGES', 'LoopAudioService',
     'endClaim(); tries = 0', 'endClaim(); if !WITHOUT { tries = 0 }'),
    ('service/early-look', 'EARLY_LOOK_ENDED_THE_FAILURE', 'LoopAudioService',
     '{ endEpisode() } else { endClaim() }', '{ endEpisode() } else if WITHOUT, job.command == .inspect { endEpisode() } else { endClaim() }'),
    ('service/stages', 'OFF_KEPT_THE_FAILURE', 'LoopAudioService',
     'releaseFailed = reply.error != nil', 'releaseFailed = reply.error != nil; let kept = (tries, renewAt); defer { if WITHOUT { (tries, renewAt) = kept } }'),
    ('service/asset', 'BAD_FILE_SET_UP_THE_SESSION_AGAIN', 'LoopAudioService',
     '            endEpisode()\n            publish(lastState)', '            if WITHOUT { endClaim() } else { endEpisode() }\n            publish(lastState)'),
    ('endpoint/unreported-reset', 'UNREPORTED_RESET_NOT_RECOVERED', 'LoopAudioService',
     'renewAt = now + policy.renewal; invalidate()', 'renewAt = now + policy.renewal; if !WITHOUT { invalidate() }'),
    ('endpoint/unreported-reset-in-a-call', 'RESET_IN_A_CALL_NOT_RECOVERED', 'LoopAudioService',
     'renewAt = now + policy.renewal', 'renewAt = now + (WITHOUT ? .infinity : policy.renewal)'),
    ('endpoint/unreported-reset-in-a-call', 'RESET_IN_A_CALL_NOT_RECOVERED', 'LoopAudioService',
     'if resumed ||', 'if resumed && !WITHOUT ||'),
    ('endpoint/unreported-reset-in-a-call', 'RESET_IN_A_CALL_NOT_RECOVERED', 'LoopAudioService',
     'usable { renewAt', 'usable && !WITHOUT { renewAt'),
    ('endpoint/failure-100', 'RETRY_REPEATED_THE_CONFIGURATION', 'LoopAudioService',
     ', now >= renewAt {', ', now >= renewAt || WITHOUT {'),
    ('endpoint/media-reset', 'RESET_NOT_RECOVERED', 'LoopAudioService',
     'configuredEpoch != context.epoch', 'configuredEpoch != context.epoch && !WITHOUT'),
    ('endpoint/configuration-drift', 'CHANGED_CONFIGURATION_NOT_REPAIRED', 'LoopAudioService',
     'if player != nil { discard(context) }', 'if player != nil && !WITHOUT { discard(context) }'),
    ('endpoint/delegate', 'WRONG_STAGE', 'LoopAudioService',
     'inbox.broken = true', 'inbox.broken = !WITHOUT'),
    ('endpoint/delegate', 'WRONG_STAGE', 'LoopAudioService',
     'decoder: !flag', 'decoder: !flag && !WITHOUT'),
    ('endpoint/delegate', 'CURRENT_REPORT_LOST', 'LoopAudioService',
     'receipt.decoder || (', 'receipt.decoder || !WITHOUT && ('),

    # Execution time.
    ('service/finite-failure', 'EPISODE_CLAIM_NOT_ENDED_BY_PLAYBACK', 'LoopAudioService',
     'if lease == nil {', 'if lease == nil || WITHOUT {'),
    ('service/stop-during-check', 'NO_CLAIM_WHILE_A_CALL_RUNS', 'LoopAudioService',
     '!playing, lease == nil', '!playing, lease == nil, !WITHOUT'),
    ('service/pending-off-on', 'CLAIM_WHILE_ON_WAITS', 'LoopAudioService',
     'if job.command == .inspect, !playing', 'if WITHOUT || job.command == .inspect, !playing'),
    ('service/stop-during-check', 'CLAIM_DURING_HEALTHY_PLAYBACK', 'LoopAudioService',
     '.inspect, !playing,', '.inspect, WITHOUT || !playing,'),
    ('service/blocked-early-claim', 'CONTROL_WAITS_FOR_THE_CLAIM', 'LoopAudioService',
     'DispatchQueue.global(qos: .userInitiated).async { claim.start() }',
     'if WITHOUT { claim.start() } else { DispatchQueue.global(qos: .userInitiated).async { claim.start() } }'),
    ('service/stop-during-start', 'CLAIM_ENDED_BEFORE_THE_LOOK', 'LoopAudioService',
     'if !check {', 'if !check || WITHOUT {'),
    ('endpoint/blocked-activate', 'OFF_KEPT_THE_EXECUTION_TIME', 'LoopAudioService',
     '            endEpisode()\n            if work != nil {', '            if !WITHOUT { endEpisode() }\n            if work != nil {'),
    ('lease/orders', 'REQUESTED_TWICE', 'RecoveryExecutionLease',
     '!ended && !requested', '!ended && (WITHOUT || !requested)'),
    ('lease/orders', 'EXPIRATION_BEFORE_THE_REQUEST_RETURNED', 'RecoveryExecutionLease',
     'let late = ended', 'let late = ended && !WITHOUT'),
    ('lease/orders', 'END_THEN_EXPIRATION', 'RecoveryExecutionLease',
     'let end = giveBack\n        giveBack = nil', 'let end = giveBack\n        if !WITHOUT { giveBack = nil }'),

    # The timer, the progress and what the screen shows.
    ('service/wait-without-signals', 'DELAY_NOT_SHOWN', 'LoopAudioService',
     'if current.on { schedule(', 'if current.on && !WITHOUT { schedule('),
    ('service/still-player', 'POSITION_NOT_PROBED_IN_A_GROUP', 'LoopAudioService',
     'Self.now + result.nextDelay', 'Self.now + (WITHOUT ? 0.5 : result.nextDelay)'),
    ('service/healthy-hints', 'UNCHANGED_STATE_SENT_TO_THE_SCREEN', 'LoopAudioService',
     'guard state != lastState', 'guard WITHOUT || state != lastState'),
    ('service/main-thread-busy', 'STATES_QUEUED_UP_ON_THE_MAIN_THREAD', 'LoopAudioService',
     'let enqueue = !deliveryQueued', 'let enqueue = !deliveryQueued || WITHOUT'),
    ('service/diagnostics', 'ENDLESS_ERROR_TEXT', 'LoopAudioService',
     'message.prefix(384)', 'message.prefix(WITHOUT ? 100_000 : 384)'),
    ('service/diagnostics', 'ENDLESS_ERROR_TEXT', 'LoopAudioService',
     '.prefix(256)', '.prefix(WITHOUT ? 100_000 : 256)'),
    ('progress/undecidable', 'UNDECIDABLE_POSITION_WAS_JUDGED', 'PlaybackProgressMonitor',
     'explained() ? 0', 'explained() && !WITHOUT ? 0'),
    ('progress/undecidable', 'WHOLE_LOOPS_APART_WERE_JUDGED', 'PlaybackProgressMonitor',
     'if elapsed.allSatisfy(returns)', 'if elapsed.allSatisfy(returns) && !WITHOUT'),
    ('progress/unusable-samples', 'UNUSABLE_SAMPLE_WAS_JUDGED', 'PlaybackProgressMonitor',
     'a.rate == b.rate', '(WITHOUT || a.rate == b.rate)'),
    ('progress/windows', 'SAMPLES_PILE_UP', 'PlaybackProgressMonitor',
     'if still.count == 8', 'if still.count == 8 && !WITHOUT'),
    ('progress/rebuild-budget', 'MORE_THAN_ONE_REBUILD_PER_EPISODE', 'PlaybackProgressMonitor',
     '&& !rebuilt && now - rebuiltAt >= Self.rebuildSpacing', '&& (WITHOUT || !rebuilt && now - rebuiltAt >= Self.rebuildSpacing)'),

    # The file, the session and the process.
    ('service/asset', 'BAD_FILE_IS_READ_AGAIN_AND_AGAIN', 'LoopAudioService',
     'reply.invalidAsset && !restart', 'reply.invalidAsset && !restart && !WITHOUT'),
    ('endpoint/asset', 'BAD_FILE_NOT_REPORTED', 'LoopAudioService',
     'bytes.count == 844', '(WITHOUT || bytes.count == 844)'),
    ('endpoint/asset', 'BAD_FILE_NOT_REPORTED', 'LoopAudioService',
     'Array(bytes.prefix(44)) == header', '(WITHOUT || Array(bytes.prefix(44)) == header)'),
    ('endpoint/failure-1', 'PLAYED_WITHOUT_AN_ACTIVE_SESSION', 'LoopAudioService',
     'guard success else', 'guard success || WITHOUT else'),
    ('endpoint/healthy', 'WRONG_ARGUMENT', 'LoopAudioService',
     'setPrefersNoInterruptionsFromSystemAlerts(true)', 'setPrefersNoInterruptionsFromSystemAlerts(!WITHOUT)'),
    ('endpoint/healthy', 'WRONG_ARGUMENT', 'LoopAudioService',
     'setPrefersInterruptionOnRouteDisconnect(false)', 'setPrefersInterruptionOnRouteDisconnect(WITHOUT)'),
    ('endpoint/healthy', 'WRONG_ARGUMENT', 'LoopAudioService',
     'deactivate(options: [.notifyOthersOnDeactivation]', 'deactivate(options: WITHOUT ? [] : [.notifyOthersOnDeactivation]'),
    ('endpoint/healthy legacy', 'WRONG_ARGUMENT', 'LoopAudioService',
     'active ? [] : [.notifyOthersOnDeactivation]', 'active || WITHOUT ? [] : [.notifyOthersOnDeactivation]'),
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
    ('facade/process-guest-with-similar-name', 'PREFERENCES_OF_ANOTHER_APP_CHANGED', 'RecoveryExecutionLease',
     ' + "/")', ' + (WITHOUT ? "" : "/"))'),
    ('facade/process-app-with-inserted-library', 'PREFERENCES_NOT_SET', 'RecoveryExecutionLease',
     'header?.pointee.filetype == UInt32(MH_EXECUTE)', 'header?.pointee.filetype == UInt32(MH_EXECUTE) || WITHOUT'),
    ('facade/process-app-through-link', 'PREFERENCES_NOT_SET', 'RecoveryExecutionLease',
     'resolved(Bundle.main.bundlePath)', '(WITHOUT ? Bundle.main.bundlePath : resolved(Bundle.main.bundlePath))'),

    # The switches.
    ('facade/nested-off', 'OLDER_ON_OVERWROTE_NESTED_OFF', 'BackgroundKeepAlive',
     'if changed || stopping { objectWillChange.send() }',
     'if changed || stopping { objectWillChange.send() }\n        if WITHOUT { audioEnabled = enabled }'),
    ('facade/own-release-reported-late', 'OWN_RELEASE_STOPPED_NEWER_PLAYBACK', 'BackgroundKeepAlive',
     'context?.source == .app ? .hint', 'context?.source == .app && !WITHOUT ? .hint'),
    ('facade/opened-app', 'OPENED_APP_DID_NOT_TRY', 'BackgroundKeepAlive',
     'if audioEnabled { audio.notify', 'if audioEnabled && !WITHOUT { audio.notify'),
    ('facade/notifications', 'OFF_NOT_SHOWN_AT_ONCE', 'BackgroundKeepAlive',
     'let stopping = !enabled', 'let stopping = !WITHOUT && !enabled'),
    ('facade/owner', 'UNCHANGED_STATE_PUBLISHED', 'BackgroundKeepAlive',
     'guard audioState != state.text', 'guard WITHOUT || audioState != state.text'),
    ('facade/location', 'OLD_LOCATION_CALLBACK_WAS_USED', 'BackgroundKeepAlive',
     'locationEnabled && manager === locationManager\n', 'WITHOUT || locationEnabled && manager === locationManager\n'),
    ('facade/location', 'UNCHANGED_LOCATION_PUBLISHED', 'BackgroundKeepAlive',
     'if previous != locationValues', 'if WITHOUT || previous != locationValues'),
    ('facade/location-permission', 'LOCATION_START_AFTER_NEW_PERMISSION', 'BackgroundKeepAlive',
     'UIApplication.shared.applicationState != .active {',
     'UIApplication.shared.applicationState != .active && (!WITHOUT || manager.authorizationStatus == .authorizedWhenInUse) {'),
    ('facade/location-permission', 'NEW_CHOICE_DID_NOT_ASK', 'BackgroundKeepAlive',
     'requestedPermission = false\n            locationState = "Off"', 'requestedPermission = requestedPermission && WITHOUT\n            locationState = "Off"'),
    ('facade/location-permission', 'WITHDRAWN_REFUSAL_DID_NOT_ASK', 'BackgroundKeepAlive',
     'requestedPermission = false\n            locationState = "Location', 'requestedPermission = requestedPermission && WITHOUT\n            locationState = "Location'),
    ('facade/location-permission', 'REFUSED_LOCATION_NOT_STOPPED', 'BackgroundKeepAlive',
     'enable it in iOS Settings"\n            manager.stopUpdatingLocation()',
     'enable it in iOS Settings"\n            if !WITHOUT { manager.stopUpdatingLocation() }'),
    ('facade/location-callback-in-stop', 'OLDER_STOP_UNDID_A_NEWER_CALLBACK', 'BackgroundKeepAlive',
     'guard isCurrentLocationManager(manager), !updating else', 'guard WITHOUT || isCurrentLocationManager(manager) && !updating else'),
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
    var testQueueQualities: [DispatchQoS] { [control.qos, io.qos] }
    /// Asks as a signal does, so it is only meant for a moment when a block already waits.
    var testSignalNeedsBlock: Bool { lock.lock(); defer { lock.unlock() }; return enqueueLocked() }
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
    if options.repeat < 1:
        parser.error('--repeat must be positive')
    failures = runs = 0
    if not root_view():
        print('NOT RUN: facade/root-*, because the owner of the settings tests how it stores the choice')
    with concurrent.futures.ThreadPoolExecutor(options.jobs) as pool:
        for flags in BUILDS:
            executable = build(options.out / flags[0].strip('-'), flags)
            cases = subprocess.run([executable], capture_output=True, text=True, check=True).stdout.splitlines()
            if not root_view():
                cases = [case for case in cases if not case.startswith('facade/root-')]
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
