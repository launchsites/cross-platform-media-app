#!/usr/bin/env python3
"""Prepare distributor-owned service configuration without printing credentials.

The input lives outside source control. Native public clients have no OAuth
client secret. Personal tokens and Telegram sessions never enter this file.
"""
import argparse
import json
import os
from pathlib import Path
import re
import tempfile

ROOT = Path(__file__).resolve().parents[1]
KEYS = {'TELEGRAM_API_ID', 'TELEGRAM_API_HASH', 'TWITCH_CLIENT_ID',
        'GOOGLE_CLIENT_ID_WINDOWS', 'GOOGLE_CLIENT_ID_IOS'}


def validate(value):
    if not isinstance(value, dict) or set(value) - KEYS:
        raise ValueError('Use only the documented application configuration keys.')
    result = {}
    for key, item in value.items():
        if key == 'TELEGRAM_API_ID' and isinstance(item, int) and not isinstance(item, bool):
            item = str(item)
        if not isinstance(item, str) or len(item) > 256 or item != item.strip():
            raise ValueError('Application configuration contains an invalid value.')
        if item:
            result[key] = item
    if bool(result.get('TELEGRAM_API_ID')) != bool(result.get('TELEGRAM_API_HASH')):
        raise ValueError('Telegram requires both the application API ID and API hash.')
    if 'TELEGRAM_API_ID' in result:
        if (not re.fullmatch(r'[1-9][0-9]{0,9}', result['TELEGRAM_API_ID'])
                or int(result['TELEGRAM_API_ID']) > 2147483647
                or not re.fullmatch(r'[a-fA-F0-9]{32}', result['TELEGRAM_API_HASH'])):
            raise ValueError('The Telegram application configuration is invalid.')
    for key in KEYS - {'TELEGRAM_API_ID', 'TELEGRAM_API_HASH'}:
        if key in result and not re.fullmatch(r'[A-Za-z0-9_.-]+', result[key]):
            raise ValueError('A registered native application client ID is invalid.')
    ios = result.get('GOOGLE_CLIENT_ID_IOS')
    if ios and not ios.endswith('.apps.googleusercontent.com'):
        raise ValueError('Use the registered Google iOS client ID.')
    return result


def atomic_write(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', prefix='.account-config-',
                                     dir=path.parent, delete=False) as temp:
        name = temp.name
        os.chmod(name, 0o600)
        temp.write(content)
        temp.flush()
        os.fsync(temp.fileno())
    try:
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def prepare(input_file, dart_output, apple_output):
    config = validate(json.loads(input_file.read_text(encoding='utf-8-sig')))
    atomic_write(dart_output, json.dumps(config, indent=2) + '\n')
    ios = config.get('GOOGLE_CLIENT_ID_IOS')
    scheme = ('com.googleusercontent.apps.' + ios[:-len('.apps.googleusercontent.com')]
              if ios else 'com.mediaworkspace.google.unconfigured')
    atomic_write(apple_output, '// Generated public callback setting; no account credentials.\n'
                 + 'GOOGLE_REVERSED_CLIENT_ID = ' + scheme + '\n')
    return sorted(key for key in config if key != 'TELEGRAM_API_HASH')


def validate_input_location(input_file, checkout=ROOT):
    # Source archives include ordinary project JSON files. An ignored generated
    # output is safe, but distributor registration input must stay external.
    # Empty examples/temporary inputs remain valid for offline builds.
    actual = input_file.resolve(strict=True)
    if actual.is_relative_to(checkout.resolve()) and validate(
            json.loads(actual.read_text(encoding='utf-8-sig'))):
        raise ValueError('Keep registered application configuration outside the checkout.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input', required=True, type=Path)
    parser.add_argument('--dart-output', type=Path, default=ROOT / '.dart_tool/account-defines.json')
    args = parser.parse_args()
    try:
        validate_input_location(args.input)
        configured = prepare(args.input, args.dart_output,
                             ROOT / 'apps/studio/ios/Flutter/Accounts.xcconfig')
    except (ValueError, OSError, json.JSONDecodeError):
        parser.exit(1, 'Account build configuration is invalid or unavailable. No values were logged.\n')
    print('Prepared registered application configuration: ' + ', '.join(configured))
