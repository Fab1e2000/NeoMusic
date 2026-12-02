import importlib.util
from pathlib import Path
import plistlib
from subprocess import CompletedProcess
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import call, patch


spec = importlib.util.spec_from_file_location(
    'benchmark', Path(__file__).resolve().parents[1] / 'performance-benchmark.py'
)
benchmark = importlib.util.module_from_spec(spec)
spec.loader.exec_module(benchmark)


class PerformanceFixtureAppTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory(prefix='neomusic-performance-test-')
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.xctestrun = self.directory / 'NeoMusic.xctestrun'
        self.app = self.directory / 'Debug-iphonesimulator' / 'NeoMusic.app'
        self.app.mkdir(parents=True)
        self.info = self.app / 'Info.plist'
        self.info.write_bytes(plistlib.dumps({'CFBundleIdentifier': benchmark.BUNDLE}))
        self.target = {'BlueprintName': benchmark.UI_TARGET,
                       'UITargetAppPath': '__TESTROOT__/Debug-iphonesimulator/NeoMusic.app'}
        self.container = ('xcrun', 'simctl', 'get_app_container', 'fixture-sim', benchmark.BUNDLE, 'data')

    def test_installs_the_ui_target_from_v1_and_v2_plans_when_the_container_is_missing(self):
        other = {'BlueprintName': 'OtherUITests', 'UITargetAppPath': '/other.app'}
        disabled = {**self.target, 'UITargetAppPath': '/disabled.app'}
        plans = [{benchmark.UI_TARGET: self.target, 'OtherUITests': other}, {'TestConfigurations': [
            {'IsEnabled': False, 'TestTargets': [disabled]},
            {'TestTargets': [other, self.target]},
        ]}]
        for version, plan in enumerate(plans, start=1):
            with self.subTest(version=version):
                plan['__xctestrun_metadata__'] = {'FormatVersion': version}
                self.xctestrun.write_bytes(plistlib.dumps(plan))
                with patch.object(benchmark, 'run', side_effect=[CompletedProcess([], status) for status in [1, 0, 0]]) as run:
                    benchmark.ensure_fixture_app('fixture-sim', self.xctestrun)
                self.assertEqual(run.call_args_list, [
                    call(*self.container, check=False),
                    call('xcrun', 'simctl', 'install', 'fixture-sim', str(self.app)),
                    call(*self.container),
                ])

    def test_existing_container_needs_no_install(self):
        with patch.object(benchmark, 'run', return_value=CompletedProcess([], 0)) as run:
            benchmark.ensure_fixture_app('fixture-sim', self.xctestrun)
        run.assert_called_once_with(*self.container, check=False)

    def test_rejects_a_bundle_that_cannot_supply_the_fixture_container(self):
        self.xctestrun.write_bytes(plistlib.dumps({benchmark.UI_TARGET: self.target}))
        self.info.write_bytes(plistlib.dumps({'CFBundleIdentifier': 'example.other'}))
        with patch.object(benchmark, 'run', return_value=CompletedProcess([], 1)) as run:
            with self.assertRaisesRegex(SystemExit, 'must have bundle identifier'):
                benchmark.ensure_fixture_app('fixture-sim', self.xctestrun)
        run.assert_called_once_with(*self.container, check=False)

    def test_player_preview_bypasses_app_preparation(self):
        self.xctestrun.touch()
        args = SimpleNamespace(simulator='fixture-sim', xctestrun=self.xctestrun, output=self.directory / 'result',
                               player_preview=True, test=[], lyrics=False)
        with (patch.object(benchmark, 'validate_fixture_simulator') as validate,
              patch.object(benchmark, 'ensure_fixture_app') as prepare,
              patch.object(benchmark.subprocess, 'run', return_value=CompletedProcess([], 0)) as run,
              patch('builtins.print')):
            self.assertEqual(benchmark.run_ui(args), 0)
        validate.assert_called_once_with('fixture-sim')
        prepare.assert_not_called()
        run.assert_called_once()
