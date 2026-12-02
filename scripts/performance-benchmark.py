#!/usr/bin/env python3
"""Prepare isolated local fixtures and capture repeatable native launch traces."""
import argparse
from array import array
import csv
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import math
import os
from pathlib import Path
import plistlib
import shutil
import statistics
import sys
from threading import Thread
import xml.etree.ElementTree as ET
import subprocess
import tempfile
import wave

BUNDLE = 'com.elsterlee.NeoMusic'
UI_TARGET = 'NeoMusicNavigationUITests'


def run(*args, check=True):
    return subprocess.run(args, check=check, text=True, capture_output=True)


def audio_fixtures(directory, count, artwork, sample_rate):
    base = directory / 'fixture-source.wav'
    channels = 1 if sample_rate == 8000 else 2
    if channels == 1:
        second = bytes(sample_rate * 2)
    else:
        frames = array('h')
        for index in range(sample_rate):
            frames.append(round(3500 * math.sin(2 * math.pi * 220 * index / sample_rate)))
            frames.append(round(2800 * math.sin(2 * math.pi * 330 * index / sample_rate)))
        if sys.byteorder != 'little':
            frames.byteswap()
        second = frames.tobytes()
    with wave.open(str(base), 'wb') as audio:
        audio.setnchannels(channels)
        audio.setsampwidth(2)
        audio.setframerate(sample_rate)
        audio.writeframes(second * (60 if channels == 1 else 120))
    if not artwork:
        return [base]
    ffmpeg = shutil.which('ffmpeg')
    if not ffmpeg:
        raise SystemExit('--artwork requires the installed ffmpeg command.')
    assets = Path(__file__).resolve().parents[1] / 'NeoMusic/Resources/HomePreviewAssets.xcassets'
    covers = sorted(assets.glob('AlbumSample*.imageset/cover.jpg'))[:(count + 14) // 15]
    if not covers:
        raise SystemExit('Performance artwork fixtures require the bundled album covers.')
    sources = []
    for index, cover in enumerate(covers):
        target = directory / f'fixture-{index:02d}.mp3'
        run(ffmpeg, '-hide_banner', '-loglevel', 'error', '-y',
            '-i', str(base), '-i', str(cover), '-map', '0:a:0', '-map', '1:v:0',
            '-c:a', 'libmp3lame', '-b:a', '32k' if channels == 1 else '128k',
            '-ar', str(max(sample_rate, 22050)), '-c:v', 'copy',
            '-id3v2_version', '3', '-disposition:v', 'attached_pic',
            '-metadata:s:v', 'title=Album cover', '-metadata:s:v', 'comment=Cover (front)', str(target))
        sources.append(target)
    return sources


def validate_fixture_simulator(simulator):
    devices = json.loads(run('xcrun', 'simctl', 'list', 'devices', '--json').stdout)
    device = next((d for group in devices['devices'].values() for d in group if d['udid'] == simulator), None)
    if not device or not device['name'].startswith('NeoMusic Performance') or device['state'] != 'Booted':
        raise SystemExit('Fixture writes require a booted, dedicated NeoMusic Performance simulator.')


def install_fixture(simulator, count, sources, lyrics):
    container = Path(run('xcrun', 'simctl', 'get_app_container', simulator, BUNDLE, 'data').stdout.strip())
    music = container / 'Documents/音乐'
    store = container / 'Library/Application Support/LocalLibrary'
    music.mkdir(parents=True, exist_ok=True)
    store.mkdir(parents=True, exist_ok=True)
    ids = []
    for extension in ('wav', 'mp3', 'lrc'):
        for existing in music.glob(f'Album [0-9]*/Track [0-9]*.{extension}'):
            existing.unlink()
    installed = {}
    for index in range(1, count + 1):
        album_index = (index - 1) // 15
        album = music / f'Album {album_index + 1:02d}'
        album.mkdir(exist_ok=True)
        source = sources[album_index % len(sources)]
        target = album / f'Track {index:03d}{source.suffix}'
        if source in installed:
            os.link(installed[source], target)
        else:
            shutil.copy2(source, target)
            installed[source] = target
        ids.append(str(target.relative_to(music)))
    if lyrics:
        (music / ids[0]).with_suffix('.lrc').write_text(
            '[00:00.00]Performance lyric one\n[00:04.00]Performance lyric two\n',
            encoding='utf-8')
    playlist = dict(id='performance-playlist', title='Performance Playlist', description='',
                    showsOnProfile=False, isFavorite=False, isPinned=True, isSystem=False,
                    addedOrder=1, lastPlayedOrder=0, updatedOrder=1, songs=ids)
    favorite = dict(playlist, id='favorites', title='喜爱歌曲', isFavorite=True, isSystem=True,
                    songs=[], addedOrder=0)
    (store / 'playlists.json').write_text(json.dumps(dict(playlists=[favorite, playlist], folders=[], placement={}, nextOrder=2)))
    playback = store / 'playback.json'
    playback.with_suffix('.json.progress').unlink(missing_ok=True)
    playback.write_text(json.dumps(dict(ids=ids, index=0, elapsed=0, repeatMode='all', shuffled=False, source='Performance Playlist')))
    return dict(simulator=simulator, songs=len(ids), albums=(count + 14) // 15,
                firstTrack=ids[0], container=str(container))


def seed(simulator, count, artwork, sample_rate, lyrics):
    validate_fixture_simulator(simulator)
    run('xcrun', 'simctl', 'terminate', simulator, BUNDLE, check=False)
    with tempfile.TemporaryDirectory(prefix='neomusic-performance-') as temporary:
        sources = audio_fixtures(Path(temporary), count, artwork, sample_rate)
        fixture = install_fixture(simulator, count, sources, lyrics)
        print(json.dumps(dict(fixture, sampleRate=sample_rate, artwork=artwork, lyrics=lyrics)))


def prepare_output(output):
    try:
        output.mkdir(parents=True)
    except FileExistsError:
        raise SystemExit(f'Use a new output directory for each run: {output}')


def ensure_fixture_app(simulator, xctestrun):
    container_command = ('xcrun', 'simctl', 'get_app_container', simulator, BUNDLE, 'data')
    if run(*container_command, check=False).returncode == 0:
        return

    with xctestrun.open('rb') as file:
        plan = plistlib.load(file)
    if 'TestConfigurations' in plan:
        targets = (target for configuration in plan['TestConfigurations']
                   if configuration.get('IsEnabled', True)
                   for target in configuration['TestTargets']
                   if target.get('BlueprintName') == UI_TARGET)
    else:
        targets = [plan.get(UI_TARGET, {})]
    paths = {Path(path.replace('__TESTROOT__', str(xctestrun.parent)))
             for target in targets if (path := target.get('UITargetAppPath'))}
    if len(paths) != 1:
        raise SystemExit(f'{xctestrun} must reference one UI target app for {UI_TARGET}.')
    app, = paths
    info = app / 'Info.plist'
    if not info.is_file():
        raise SystemExit(f'The UI target app from {xctestrun} is missing: {app}')
    with info.open('rb') as file:
        if plistlib.load(file).get('CFBundleIdentifier') != BUNDLE:
            raise SystemExit(f'The UI target app at {app} must have bundle identifier {BUNDLE}.')

    # The fixture server needs the data container before the first XCTest app.launch().
    run('xcrun', 'simctl', 'install', simulator, str(app))
    run(*container_command)


def run_ui(args):
    validate_fixture_simulator(args.simulator)
    xctestrun = args.xctestrun.resolve(strict=True)
    output = args.output.resolve()
    prepare_output(output)
    suite = 'FullScreenPlayerPerformanceTests' if args.player_preview else 'PerformanceScenarioTests'
    selection = [f'-only-testing:{UI_TARGET}/{suite}/{test}' for test in args.test]
    if not selection:
        selection = [f'-only-testing:{UI_TARGET}/{suite}']
    command = ['xcodebuild', '-xctestrun', str(xctestrun),
               '-destination', f'platform=iOS Simulator,id={args.simulator}',
               '-parallel-testing-enabled', 'NO', '-testLanguage', 'zh-Hans', '-testRegion', 'CN',
               '-resultBundlePath', str(output / 'ui.xcresult'), *selection, 'test-without-building']
    environment = os.environ.copy()
    environment.update(TEST_RUNNER_NEOMUSIC_PLAYER_PERFORMANCE='1' if args.player_preview else '0',
                       TEST_RUNNER_NEOMUSIC_PERFORMANCE_FIXTURE='0' if args.player_preview else '1',
                       TEST_RUNNER_NEOMUSIC_PERFORMANCE_LYRICS='1' if args.lyrics else '0')

    def run_tests():
        with (output / 'ui.log').open('w') as log:
            result = subprocess.run(command, env=environment, stdout=log, stderr=subprocess.STDOUT)
        print(f'XCTest exit {result.returncode}. Log: {output / "ui.log"}', flush=True)
        return result.returncode

    if args.player_preview:
        return run_tests()

    ensure_fixture_app(args.simulator, xctestrun)
    with tempfile.TemporaryDirectory(prefix='neomusic-performance-') as temporary:
        sources = audio_fixtures(Path(temporary), args.count, args.artwork, args.sample_rate)

        class FixtureHandler(BaseHTTPRequestHandler):
            def do_POST(self):
                if self.path != '/fixture':
                    self.send_error(404)
                    return
                try:
                    fixture = install_fixture(args.simulator, args.count, sources, args.lyrics)
                except (OSError, subprocess.CalledProcessError) as error:
                    self.send_error(500, str(error))
                    return
                fixture.pop('container')
                fixture.update(sampleRate=args.sample_rate, artwork=args.artwork, lyrics=args.lyrics)
                (output / 'fixture.json').write_text(json.dumps(fixture, indent=2))
                payload = json.dumps(fixture).encode()
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

        with HTTPServer(('127.0.0.1', 0), FixtureHandler) as server:
            environment['TEST_RUNNER_NEOMUSIC_PERFORMANCE_FIXTURE_URL'] = f'http://127.0.0.1:{server.server_port}/fixture'
            worker = Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                return run_tests()
            finally:
                server.shutdown()
                worker.join()


def launch_traces(simulator, app, output, count):
    prepare_output(output)
    for index in range(1, count + 1):
        run('xcrun', 'simctl', 'terminate', simulator, BUNDLE, check=False)
        trace = output / f'launch-{index}.trace'
        result = run('xcrun', 'xctrace', 'record', '--template', 'App Launch', '--device', simulator,
                     '--time-limit', '5s', '--output', str(trace), '--launch', '--', app, check=False)
        (output / f'launch-{index}.log').write_text(result.stdout + result.stderr)
        if result.returncode:
            raise SystemExit(result.stdout + result.stderr)
        exported = run('xcrun', 'xctrace', 'export', '--input', str(trace), '--toc').stdout
        (output / f'launch-{index}-toc.xml').write_text(exported)
        lifecycle = run('xcrun', 'xctrace', 'export', '--input', str(trace), '--xpath',
                        '/trace-toc/run[@number="1"]/data/table[@schema="life-cycle-period"]').stdout
        (output / f'launch-{index}-lifecycle.xml').write_text(lifecycle)
        print(f'Captured {trace}', flush=True)
    measurements = []
    for file in sorted(output.glob('launch-*-lifecycle.xml')):
        tree = ET.fromstring(file.read_text())
        refs = {e.attrib['id']: e for e in tree.iter() if 'id' in e.attrib}
        stages = []
        for row in tree.findall('.//row'):
            values = [refs.get(e.attrib.get('ref'), e) for e in row]
            stage = {e.tag: e.text for e in values if e.tag in ('start-time', 'duration', 'app-period')}
            if len(stage) == 3: stages.append(stage)
        initial = next((s for s in stages if 'System Interface Initialization' in s['app-period']), None)
        frame = next((s for s in stages if 'Initial Frame Rendering' in s['app-period']), None)
        if frame:
            measurements.append(dict(trace=file.name, initial_frame_ms=int(frame['duration']) / 1e6,
                system_to_frame_ms=(int(frame['start-time']) + int(frame['duration']) - int(initial['start-time'])) / 1e6 if initial else None))
    summary = {'samples': measurements, 'lifecycle_available': bool(measurements)}
    if not measurements:
        summary['note'] = 'The exported lifecycle table contains no Initial Frame Rendering rows.'
    for key in ('initial_frame_ms', 'system_to_frame_ms'):
        values = [m[key] for m in measurements if m[key] is not None]
        if values: summary[key] = dict(median=statistics.median(values), worst=max(values))
    (output / 'launch-summary.json').write_text(json.dumps(summary, indent=2))


def metrics(result, output):
    prepare_output(output)
    run('xcrun', 'xcresulttool', 'export', 'metrics', '--path', result, '--output-path', str(output))
    summary = {}
    for file in sorted(output.glob('*.csv')):
        with file.open() as handle:
            rows = list(csv.reader(handle))
        summary[file.name] = rows
    (output / 'measurements.json').write_text(json.dumps(summary, indent=2))
    measured = {}
    for entry in json.loads((output / 'manifest.json').read_text()):
        file = output / entry['metricsFileName']
        if not file.exists() and file.suffix == '.csv': file = file.with_suffix('')
        with file.open() as handle:
            row = next(csv.DictReader(handle), {})
        values = {}
        for key, text in row.items():
            if key.endswith(' (Iterations)') and text:
                samples = json.loads(text) or []
                if not samples:
                    continue
                values[key.removesuffix(' (Iterations)')] = dict(samples=samples,
                    median=statistics.median(samples), worst=max(samples))
        measured[entry['testIdentifier']] = values
    (output / 'summary.json').write_text(json.dumps(measured, indent=2))
    if not any(measured.values()):
        raise SystemExit(f'No measured iterations were exported from {result}.')
    print(json.dumps(measured, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    fixture = sub.add_parser('seed')
    fixture.add_argument('--simulator', required=True)
    ui = sub.add_parser('ui', help='Run simulator UI tests with a fresh fixture per test.')
    ui.add_argument('--simulator', required=True)
    ui.add_argument('--xctestrun', type=Path, required=True)
    ui.add_argument('--output', type=Path, required=True)
    ui.add_argument('--test', action='append', default=[], help='Test method name, repeat for multiple tests.')
    ui.add_argument('--player-preview', action='store_true', help='Run the isolated player preview suite.')
    for fixture_command, default_rate in ((fixture, 8000), (ui, 44100)):
        fixture_command.add_argument('--count', type=int, default=180, help='Number of fixture tracks (default: 180).')
        fixture_command.add_argument('--artwork', action='store_true', help='Embed bundled covers in MP3 fixtures using ffmpeg.')
        fixture_command.add_argument('--sample-rate', type=int, choices=(8000, 44100, 48000), default=default_rate)
        fixture_command.add_argument('--lyrics', action=argparse.BooleanOptionalAction,
                                     default=fixture_command is ui, help='Seed timed lyrics for the first track.')
    trace = sub.add_parser('launch-traces')
    trace.add_argument('--simulator', required=True)
    trace.add_argument('--app', required=True)
    trace.add_argument('--output', type=Path, required=True)
    trace.add_argument('--count', type=int, default=5)
    export = sub.add_parser('metrics')
    export.add_argument('--result', required=True)
    export.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    if hasattr(args, 'count') and args.count < 1:
        parser.error('--count must be positive')
    if args.command == 'seed':
        seed(args.simulator, args.count, args.artwork, args.sample_rate, args.lyrics)
    elif args.command == 'ui':
        raise SystemExit(run_ui(args))
    elif args.command == 'launch-traces': launch_traces(args.simulator, args.app, args.output, args.count)
    else: metrics(args.result, args.output)


if __name__ == '__main__':
    main()
