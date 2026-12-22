"""Read builder-specific settings from the ignored local.env (KEY=value lines).

The process environment wins over local.env; both win over the defaults. Keep
signing teams, device identifiers and bundle identifiers out of committed files.
"""
import os
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULTS = {'TOLKARA_BUNDLE_ID': 'local.tolkara.app', 'TOLKARA_KEYCHAIN_GROUP': 'local.tolkara.authorization'}


def load():
    values = dict(DEFAULTS)
    path = ROOT / 'local.env'
    if path.is_file():
        for line in path.read_text().splitlines():
            line = line.strip()
            if not line or line.startswith('#') or '=' not in line: continue
            key, value = line.split('=', 1)
            values[key.strip().removeprefix('export ').strip()] = value.strip().strip('"\'')
    values.update({k: v for k, v in os.environ.items() if k in values or k in ('DEVICE', 'SIMULATOR', 'DEVELOPMENT_TEAM')})
    return values


def bundle_id():
    return load()['TOLKARA_BUNDLE_ID']


def given_path(value):
    """A path from the command line, as its user meant it: a relative one starts
    where the script was run. An argparse type; the installers change to the
    checkout before they use their arguments, so the path is fixed while parsing."""
    return Path(value).expanduser().resolve()
