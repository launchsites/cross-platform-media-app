import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location(
    'prepare_account_config', Path(__file__).resolve().parents[1] / 'prepare_account_config.py')
accounts = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(accounts)


class InputLocationTests(unittest.TestCase):
    def test_private_registration_input_is_external_but_empty_examples_are_allowed(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            checkout = root / 'source'
            checkout.mkdir()
            inside, outside = checkout / 'accounts.json', root / 'private-accounts.json'
            configured = json.dumps({'TWITCH_CLIENT_ID': 'registered-fixture'})
            inside.write_text(configured)
            outside.write_text(configured)
            with self.assertRaises(ValueError): accounts.validate_input_location(inside, checkout)
            accounts.validate_input_location(outside, checkout)
            inside.write_text('{}')
            accounts.validate_input_location(inside, checkout)

    def test_external_link_cannot_hide_a_checked_in_registration_input(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            checkout = root / 'source'
            checkout.mkdir()
            inside, link = checkout / 'accounts.json', root / 'linked-accounts.json'
            inside.write_text(json.dumps({'TWITCH_CLIENT_ID': 'registered-fixture'}))
            link.symlink_to(inside)
            with self.assertRaises(ValueError): accounts.validate_input_location(link, checkout)


if __name__ == '__main__':
    unittest.main()
