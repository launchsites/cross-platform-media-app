import importlib.util
from pathlib import Path
import unittest

SPEC = importlib.util.spec_from_file_location(
    'apple_test_destination', Path(__file__).resolve().parents[1] / 'apple_test_destination.py')
destination = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(destination)


def device(index, name='iPad (fixture)', available=True, **extra):
    return dict(udid=f'00000000-0000-0000-0000-{index:012d}', name=name,
                isAvailable=available, state='Shutdown', **extra)


class DestinationTests(unittest.TestCase):
    def test_chooses_compatible_ipad_and_latest_runtime(self):
        inventory = {'devices': {
            'com.apple.CoreSimulator.SimRuntime.iOS-16-4': [device(1)],
            'com.apple.CoreSimulator.SimRuntime.iOS-17-0': [device(2)],
            'com.apple.CoreSimulator.SimRuntime.iOS-26-2': [
                device(3, name='iPhone (fixture)'), device(4), device(5, available=False)],
            'com.apple.CoreSimulator.SimRuntime.tvOS-26-2': [device(6)]}}
        self.assertEqual(destination.select(inventory), device(4)['udid'])
        self.assertEqual(destination.select(inventory, device(2)['udid']), device(2)['udid'])

    def test_requested_incompatible_unavailable_or_missing_device_is_refused(self):
        inventory = {'devices': {'com.apple.CoreSimulator.SimRuntime.iOS-26-2': [
            device(1), device(2, name='iPhone (fixture)'), device(3, available=False)]}}
        for identifier in [device(2)['udid'], device(3)['udid'], device(4)['udid'], 'invalid']:
            with self.subTest(identifier=identifier), self.assertRaises(ValueError):
                destination.select(inventory, identifier)

    def test_renamed_ipad_uses_documented_device_type(self):
        inventory = {'devices': {'com.apple.CoreSimulator.SimRuntime.iOS-26-2': [
            device(1, name='My simulator', deviceTypeIdentifier='com.apple.CoreSimulator.SimDeviceType.iPad-A16')]}}
        self.assertEqual(destination.select(inventory), device(1)['udid'])

    def test_renamed_iphone_cannot_override_its_documented_type(self):
        inventory = {'devices': {'com.apple.CoreSimulator.SimRuntime.iOS-26-2': [
            device(1, name='iPad test', deviceTypeIdentifier='com.apple.CoreSimulator.SimDeviceType.iPhone-17')]}}
        with self.assertRaises(ValueError): destination.select(inventory)

    def test_does_not_silently_skip_missing_native_test_destination(self):
        for inventory in [{}, {'devices': {}}, {'devices': {
            'com.apple.CoreSimulator.SimRuntime.iOS-16-4': [device(1)]}}]:
            with self.subTest(inventory=inventory), self.assertRaises(ValueError):
                destination.select(inventory)


if __name__ == '__main__':
    unittest.main()
