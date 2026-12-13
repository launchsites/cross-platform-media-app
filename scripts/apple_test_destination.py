#!/usr/bin/env python3
"""Choose an installed compatible iPad simulator from documented simctl JSON."""
import json
import os
import re
import sys
import uuid


def select(value, requested=None):
    if not isinstance(value, dict) or not isinstance(value.get('devices'), dict):
        raise ValueError('Invalid simulator inventory.')
    if requested:
        requested = str(uuid.UUID(requested)).upper()
    candidates = []
    for runtime, devices in value['devices'].items():
        match = re.fullmatch(r'com\.apple\.CoreSimulator\.SimRuntime\.iOS-(\d+)-(\d+)(?:-(\d+))?', runtime)
        if not match or not isinstance(devices, list):
            continue
        version = tuple(int(part or 0) for part in match.groups())
        if version < (17, 0, 0):
            continue
        for device in devices:
            if not isinstance(device, dict) or device.get('isAvailable') is not True:
                continue
            kind = device.get('deviceTypeIdentifier', '')
            name = device.get('name', '')
            is_ipad = (isinstance(kind, str) and kind.startswith('com.apple.CoreSimulator.SimDeviceType.iPad-')
                       if kind else isinstance(name, str) and name.startswith('iPad'))
            if not is_ipad:
                continue
            try:
                identifier = str(uuid.UUID(device['udid'])).upper()
            except (ValueError, KeyError, TypeError, AttributeError):
                continue
            if requested and identifier != requested:
                continue
            candidates.append((version, device.get('state') == 'Booted', identifier))
    if not candidates:
        raise ValueError('Install an iOS 17+ iPad Simulator runtime/device in Xcode. A requested UDID must identify an available compatible iPad.')
    return max(candidates)[2]


if __name__ == '__main__':
    try:
        print(select(json.load(sys.stdin), os.environ.get('STUDIO_TEST_SIMULATOR_UDID')))
    except (ValueError, TypeError):
        sys.exit('Install/select an available iOS 17+ iPad Simulator in Xcode to run native tests.')
