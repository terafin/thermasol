# 12 — Apps, audio control and the UI surface

The port is only half the work. This page is the other half: how audio and volume work, what is
installed, and the adb recipes that make it possible to drive a sealed panel from a terminal.

Everything here was run on the deployed Android 15 panel.

---

## 1. Audio and volume

There is no audio app. Each Sonos player is its own Android audio output, provided by the Sonos
module in the reference AIDL audio service (`scripts/panel/overlay/audio-tree.patch`). Pick an
output and set its volume in Android's own UI: Quick Settings → media card → output chip →
output switcher with a volume slider. The Sonos outputs default to full volume, and the chosen
output is restored after a reboot (`scripts/panel/overlay/framework.patch`).

The earlier helper apps (`ttaudiosource`, `ttvolume`, `ttaudio`, `airvia`, ShowerCast) are
retired; `scripts/panel/remove-apps.sh` removes them.

## 2. Driving the UI from a terminal

```sh
# what is on screen, with bounds
su 0 uiautomator dump /sdcard/ui.xml
su 0 cat /sdcard/ui.xml

# tap the centre of a bounds="[x1,y1][x2,y2]"
input tap $(( (x1+x2)/2 )) $(( (y1+y2)/2 ))

# expand the shade to reach volume / notifications
su 0 cmd statusbar expand-notifications

# set a stream volume directly (stream 3 = music)
cmd media_session volume --stream 3 --set 0
cmd media_session volume --stream 3 --get

# screenshot
adb exec-out screencap -p > panel.png

# navigation
input keyevent 3      # HOME
input keyevent 4      # BACK
input keyevent KEYCODE_WAKEUP
```

**Launch apps by their launcher activity, not with `monkey`.** On this panel `monkey -p <pkg> -c
android.intent.category.LAUNCHER 1` exits normally and starts nothing (no `START u0` in logcat, the
home screen stays in front), which reads as "the app opened" in a script. Resolve the activity and
start it:

```sh
am start -n "$(cmd package resolve-activity --brief -a android.intent.action.MAIN \
  -c android.intent.category.LAUNCHER <pkg> | tail -1)"
dumpsys activity activities | grep -m1 topResumedActivity   # confirm what is actually in front
```

**Anything that can make sound runs inside `scripts/panel/rec-apps.sh`.** The panel's saved output
is a live Sonos amp; an app started outside the harness plays in the house.

`input` is reliable here — see the correction in [03-hardware.md](03-hardware.md).
`uiautomator dump` must run **directly as `su 0`**. Wrapping it in `su 0 sh -c` breaks on
redirect quoting and yields empty dumps.

## 3. Installed apps and entry points

| App | Package / component |
|---|---|
| Termux | `com.termux` (installable; not present after a flash) |
| Termux:Boot | `com.termux.boot` (installable; not present after a flash) |
| 1Password | `com.onepassword.android/.setup.welcome.WelcomeActivity` |
| Plex | `com.plexapp.android/com.plexapp.plex.activities.SplashActivity` |
| Netflix | `com.netflix.mediaclient` |
| Chrome | `com.android.chrome` |
| YouTube | `com.google.android.youtube` (native) |
| Home Assistant | `io.homeassistant.companion.android` |
| Music Assistant | via HA |

```sh
am start -W -n com.plexapp.android/com.plexapp.plex.activities.SplashActivity
am start -W -a android.intent.action.VIEW -d 'https://m.youtube.com/' -p com.android.chrome
```

### Browsers on this panel

| | Status |
|---|---|
| **Cromite** | works |
| **Firefox** | works (YouTube playback verified) |
| **Chrome** | works — see "Making Chrome run" below |

### Making Chrome run

Chrome 155 dies on the stock image with `GLES3 is unsupported and ES version fallback is
disabled`, then `GPU process isn't usable`. The cause is not the GPU: **Chrome requires GLES3
and the Vivante GC7000NanoUltra is an ES 2.0 part with no ES3 fallback.** Chrome must be routed
through ANGLE → Vulkan → SwiftShader instead of the hardware GL driver.

**Two changes, both required.**

**1. Ship a Vulkan ICD, labelled `same_process_hal_file`.** Chrome runs in `untrusted_app`,
which may read `same_process_hal_file` but **not** `vendor_file`:

```
/vendor/lib64/hw/vulkan.imx\.so u:object_r:same_process_hal_file:s0
```

With the wrong label the app fails with
`avc: denied { read } for name="vulkan.imx.so" scontext=u:r:untrusted_app:s0
tcontext=u:object_r:vendor_file:s0`, ANGLE then reports
`Internal Vulkan error (-3)` and the GPU process exits.

**2. Route Chrome at it with a command-line file.**

```sh
adb shell 'echo "_ --use-gl=angle --use-angle=vulkan --enable-features=Vulkan" \
  > /data/local/tmp/chrome-command-line'
adb shell 'chmod 644 /data/local/tmp/chrome-command-line'
```

The leading `_` is required. Confirm Chrome consumed it:

```sh
adb logcat | grep 'COMMAND-LINE FLAGS'
# I cr_CommandLine: COMMAND-LINE FLAGS: [_, --use-gl=angle, --use-angle=vulkan, --enable-features=Vulkan] (from /data/local/tmp/chrome-command-line)
```

**The file survives reboots.** `init.rc` only does `mkdir /data/local/tmp 0771 shell shell` —
idempotent, never clears. The comment there saying the directory "should always be empty" is a
policy statement, not an action. Verified: 539 files in that directory predated the boot.

**Launch timing matters more than the flags.** The first Chrome launch after boot can ANR with
`Input dispatching timed out (waited 5001ms for FocusEvent)` while system load is still high.
Wait for load to fall before launching:

```sh
until awk -v l="$(adb shell cut -d' ' -f1 /proc/loadavg)" 'BEGIN{exit !(l<1.0)}'; do sleep 5; done
adb shell 'am start -n com.android.chrome/com.google.android.apps.chrome.Main -d about:blank'
```

Settle takes **291–334 s** from kernel start across three measured boots. Pending broadcasts go
empty at ~20 s and are not a useful signal — load average is.

**Do not mistake the linker message for a fault.** Chrome logs
`dlopen failed: reserved address space 6148096 smaller than 207474688 bytes needed for
libchrome.so` on every launch, including successful ones. The first number is the *shortfall*,
not the reservation made: 197.9 MB needed, 192.0 MB reserved, short by 5.9 MB. Chrome retries
`relroMode=2 → 0` and loads. It is noise.

**Verifying it actually works:**

```sh
adb shell 'ls -lZ /vendor/lib64/hw/vulkan.imx.so'   # same_process_hal_file:s0
adb shell 'for p in $(pgrep -f com.android.chrome); do
  n=$(grep -c vulkan /proc/$p/maps 2>/dev/null); [ "$n" != 0 ] && echo "$p vulkan=$n"; done'
# the GPU process should show 8 vulkan mappings
```

**WebView versions.** The Android 10 image shipped **Chromium 74**. The A15 image ships
**Trichrome WebView 128**, and **155.0.8059.44** installs as a normal **data update** — signer-
verified, survives reboot, and runs the modern HA frontend (`legacyResources: 0,
modernResources: 109`). Replacing the WebView provider does not need a system flash.

**Never "uninstall updates" for Chrome or WebView on this panel.** Both ship as stubs
(`/product/app/Chrome-Stub`, `WebViewGoogle-Stub`) whose code the package manager decompresses to
`/data/app` with **no installer recorded**. After `pm uninstall-system-updates com.android.chrome`
(done on 2026-11-28 to free space) Chrome fell back to that 128 copy, and Google Play stopped
offering an update: its page shows only Open / Uninstall, and once Play's own updates are removed
it says outright that the app "didn't come from Google Play". These did **not** bring the Update
button back:

- `pm set-installer com.android.chrome com.android.vending`: SecurityException, the caller lacks the
  installer's certificate.
- `pm clear com.android.vending`.
- `pm uninstall --user 0 com.android.chrome`: Play then offers Install, but installing just
  re-enables the system 128 copy.
- `pm uninstall-system-updates com.android.vending` (Play re-updates itself within minutes).
- Play's Uninstall button and Chrome's own "Update Chrome" menu item (both lead back to the same page).

WebView was hit the same way but its Play page still offered **Update**, and that restored it
(139.0.7258.158). Chrome stays at 128 on the panel. Nothing on the panel needs a newer Chrome: the
Home Assistant app renders in WebView. Chrome 128 alone fails some TLS setups
(`ERR_ECH_FALLBACK_CERTIFICATE_INVALID`).

### Home Assistant app: use the address HA actually serves

The companion app treats any page outside its saved server address as an external link and hands
it to the browser. If the saved address **redirects** (say `https://old.example.net` → 301 →
`https://ha.example.com/`), the frontend opens in a Chrome tab instead of the app. That tab does not
carry the app's login, so it shows "Unable to connect to Home Assistant" while the app's token is
fine. Fix: set the server address to the final, post-redirect URL in the app's server settings. With
the app stopped, the same field is `servers.external_url` in
`/data/data/io.homeassistant.companion.android/databases/HomeAssistantDB`; changing only that column
keeps the login. Verify with `curl -sI <address>` (expect 200, not 301/302).

### App sign-ins

Sign-ins live in `/data` and survive reboots, flashes and slot swaps (`flash.sh`, `install.sh` and
`restore.sh` never write userdata); only a factory reset or an uninstall loses them. Apps that
need one, and what to check (open each with the launcher-activity recipe above, inside the harness):

| App | Package | Signed in looks like |
|---|---|---|
| Music Assistant | `io.music_assistant.client` | Finds the MA server by itself; still needs an MA username/password (or a token) under Settings → Authentication, otherwise it stops at that screen |
| Spotify | `com.spotify.music` | Home feed with your playlists |
| YouTube Music | `com.google.android.apps.youtube.music` | Home feed, account avatar |
| YouTube | `com.google.android.youtube` | Home feed, account avatar |
| Audible | `com.audible.application` | Library |
| Sonos | `com.sonos.acr2` | Joined to the household, rooms listed |
| Netflix | `com.netflix.mediaclient` | Profile picker |
| Plex | `com.plexapp.android` | Home with your server's libraries |
| Apple TV | `com.apple.atve.androidtv.appletv` | Watch Now with your account |
| Home Assistant | `io.homeassistant.companion.android` | Dashboard in the app (see above) |
| NPR | `org.npr.android.news` | No sign-in needed |

`scripts/panel/op-type.py` types a password, username or one-time code from 1Password into the
focused field without printing it; credentials are never written in this repo.

## 4. Audio forensics for the hiss work

The probes that actually discriminated "is audio playing" from "is the codec silent":

```sh
cat /sys/kernel/debug/asoc/wm8904-audio/dapm/bias_level
dumpsys media.audio_flinger | sed -n '/Tracks of/,/^$/p' | head -8
dumpsys audio | grep -cE 'state:started'
cat /sys/kernel/debug/regulator/regulator_summary | head -40
cat /sys/kernel/debug/gpio | grep -iE 'amp|spk|speaker|mute|audio|sai|codec|en'
tinymix -D 0 | grep -iE 'hp|line|dac|aif'
```

**Isolation by force-stop** — the test that separates a misbehaving client from the codec:

```sh
am force-stop com.google.android.youtube
dumpsys media.audio_flinger | sed -n '/Tracks of/,/^$/p' | head -8   # must be empty
```

Then listen. If the hiss survives with zero tracks and the codec idle, the client is exonerated.

**The trap that cost the most time:** `dapm/bias_level` reads `Off` and regmap `06`/`0c` read
`0000` **during normal, working playback**. Treating those as a power indicator produced a
completely wrong conclusion that had to be retracted. See [08-lessons.md](08-lessons.md).

## 5. What the app work does not cover

- **Apple TV** sign-in is deferred by the operator.
- **Netflix** works; DRM is fine on this image.
- **HA dashboard** runs but costs ~82% of the SoC. That is a Home Assistant dashboard problem,
  not a panel defect — a lighter dashboard is the fix, not code.
- **Bluetooth audio** is untested: the Bluetooth hardware on this board is currently broken.
