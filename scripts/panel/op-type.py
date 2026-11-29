#!/usr/bin/env python3
"""op-type.py <vault-id> <item-id> <password|username|totp>

Types one 1Password field into the focused text field on the panel (adb `input text`), for app
sign-ins on a panel with no keyboard at hand. The value is read from a 1Password Connect server and
never printed or written to disk; the script prints only the field name and its length.

Environment: OP_CONNECT_HOST (e.g. http://connect.local:8080), OP_CONNECT_TOKEN_FILE (default
~/.op-connect-token), ADB (default ~/Android/Sdk/platform-tools/adb), PANEL (<ip>:5555).
Focus the field on the panel first; the text goes wherever focus is.
"""
import base64, hashlib, hmac, json, os, struct, subprocess, sys, time, urllib.parse, urllib.request

if len(sys.argv) != 4:
    sys.exit(__doc__)
vault, item, what = sys.argv[1:4]
host = os.environ.get('OP_CONNECT_HOST') or sys.exit('set OP_CONNECT_HOST')
panel = os.environ.get('PANEL') or sys.exit('set PANEL=<ip>:5555')
tok = open(os.path.expanduser(os.environ.get('OP_CONNECT_TOKEN_FILE', '~/.op-connect-token'))).read().strip()
req = urllib.request.Request(f'{host}/v1/vaults/{vault}/items/{item}', headers={'Authorization': 'Bearer ' + tok})
d = json.load(urllib.request.urlopen(req, timeout=20))


def totp(secret):
    s = secret.replace(' ', '').upper()
    key = base64.b32decode(s + '=' * (-len(s) % 8))
    h = hmac.new(key, struct.pack('>Q', int(time.time()) // 30), hashlib.sha1).digest()
    o = h[-1] & 15
    return '%06d' % ((struct.unpack('>I', h[o:o + 4])[0] & 0x7fffffff) % 1000000)


val = None
for f in d.get('fields', []):
    if what == 'totp' and f.get('type') in ('OTP', 'TOTP'):
        val = f.get('totp') or f.get('value')
        if val and val.startswith('otpauth://'):
            val = urllib.parse.parse_qs(urllib.parse.urlparse(val).query)['secret'][0]
        if val and not val.isdigit():
            val = totp(val)
        break
    if f.get('purpose') == what.upper():
        val = f.get('value')
        break
if not val:
    sys.exit(f'no value for {what}')
adb = os.environ.get('ADB', os.path.expanduser('~/Android/Sdk/platform-tools/adb'))
esc = ''.join('\\' + c if c in ' \'"\\`$&|;<>()*?![]{}#~%' else c for c in val)  # device-shell escaping
p = subprocess.run([adb, '-s', panel, 'shell', 'input', 'text', esc], capture_output=True)
print('typed', what, 'ok' if p.returncode == 0 else f'FAILED rc={p.returncode}', f'({len(val)} chars)')
