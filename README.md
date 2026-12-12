<p align="center">
  <img src="assets/AppIcon.png" width="96" alt="OnCall Light icon">
</p>

# oncall-light

oncall-light turns a Philips Hue light red while an app on your Mac uses the microphone. When the call ends, it puts the light back to its previous color, brightness, and on/off state.

## How it works

The tool asks CoreAudio every 2 seconds which processes capture microphone input. It never opens the microphone, so macOS does not ask for microphone permission. Audio that only plays through a headset does not count as a call.

The tool controls the light through the Hue CLIP v2 API on your local network. CLIP v2 is the second version of the bridge's local HTTPS API.

## Requirements

- macOS 14 or later.
- Xcode Command Line Tools. To install them, run `xcode-select --install`.
- A Philips Hue bridge that supports the CLIP v2 API. The round first-generation bridge does not.
- A Mac and a bridge on the same network.

## Set up the Hue bridge

You need three values: the bridge IP address, an application key, and the light ID.

1. Open https://discovery.meethue.com in a browser. The `internalipaddress` field is the bridge IP address. If that returns `[]`, check the bridge IP in the Hue app (*Settings → My Hue System*) or your router's device list.
2. Press the link button on top of the bridge.
3. In the next 30 seconds, run this command with your bridge IP address:

   ```sh
   curl -sk -X POST https://192.168.1.20/api \
     -d '{"devicetype":"oncall-light#mac","generateclientkey":true}'
   ```

4. Copy the `username` value from the reply. This value is your application key.
5. Run this command to list the lights with their IDs and names:

   ```sh
   HUE_BRIDGE=192.168.1.20 HUE_KEY=<key>
   curl -sk -H "hue-application-key: $HUE_KEY" "https://$HUE_BRIDGE/clip/v2/resource/light" \
     | python3 -c 'import json,sys; [print(l["id"], l["metadata"]["name"]) for l in json.load(sys.stdin)["data"]]'
   ```

6. Copy the ID of the light that you want to use.

### Keep the bridge IP address the same

Your router can give the bridge a new IP address, for example after the router restarts. If the address changes, oncall-light cannot reach the bridge, and the light does not turn red during calls.

To prevent this, set up a DHCP reservation for the bridge on your router. A DHCP reservation gives one device the same IP address every time. Use the reserved address as your `HUE_BRIDGE` value. If you already installed oncall-light, run `install.sh` again with the new address.

We highly recommend a Firewalla device for this. Firewalla can reserve an IP address for each device on your network. For more information, read [Device Management](https://help.firewalla.com/hc/en-us/articles/115004304054-Device-Management) in the Firewalla help center.

## Test the microphone detection

You can test the detection before you install anything. This mode needs no Hue values.

```sh
swiftc -O oncall-light.swift -o oncall-light
./oncall-light --mic
```

Start a call. The tool prints the bundle ID of each app that uses the microphone. You can use these bundle IDs in `MIC_APPS`. Press Ctrl-C to stop.

## Install

Run `install.sh` from the project folder with your three values:

```sh
HUE_BRIDGE=192.168.1.20 HUE_KEY=<key> HUE_LIGHT=<light-uuid> ./install.sh
```

The script does these steps:

1. It builds the binary into `~/Applications/OnCall Light.app` (with an "ON AIR" app icon and embedded LaunchAgent) and links `~/.local/bin/oncall-light` to it.
2. It makes sure that it can read the light from the bridge. If it cannot, it prints a warning and continues.
3. It registers and starts the background agent with macOS (`SMAppService`), so it appears as **OnCall Light** with its icon under **System Settings → General → Login Items & Extensions**.

The background agent starts at login. If the process stops, launchd starts it again. On macOS 15+, macOS asks for Local Network permission the first time OnCall Light connects to your Hue bridge — click **Allow**. The log is at `~/Library/Logs/oncall-light.log`.

To change a value, run `install.sh` again with the new values. The script replaces the old LaunchAgent.

## Configuration

oncall-light reads its configuration from environment variables.

| Variable | Default | Meaning |
| --- | --- | --- |
| `HUE_BRIDGE` | required | The IP address of the bridge. |
| `HUE_KEY` | required | The Hue application key. |
| `HUE_LIGHT` | required | The light ID (a UUID). |
| `MIC_APPS` | any app | Comma-separated bundle ID prefixes that count as a call, for example `com.microsoft.teams`. |
| `RED_BRIGHTNESS` | `100` | The brightness of the red light, from 0 to 100. |
| `POLL_SECONDS` | `2` | The time between two microphone checks. |
| `ON_AFTER` | `4` | The seconds of microphone use before the light turns red. |
| `OFF_AFTER` | `10` | The seconds without microphone use before the light goes back. |

`install.sh` writes only the first five variables into the LaunchAgent. In the LaunchAgent, the last three variables keep their default values.

## Behavior

- If the light was off before the call, the tool restores the old color and then turns the light off. You can see a short flash.
- If the bridge is not reachable, the tool tries again at the next poll. It logs each different error one time. This keeps the log short while you are away from home.
- When the tool stops, it restores the light if the light is red.

## Security

The embedded LaunchAgent plist (`~/Applications/OnCall Light.app/Contents/Library/LaunchAgents/local.oncall-light.plist`) contains your Hue application key. `install.sh` sets its file mode to `600`, so only your user can read it.

The bridge uses a self-signed certificate. The tool accepts any certificate from the `HUE_BRIDGE` host. For all other hosts, it uses the normal macOS certificate checks.

## Uninstall

Run these commands:

```sh
~/.local/bin/oncall-light --unregister
rm -rf ~/Applications/"OnCall Light.app" ~/.local/bin/oncall-light ~/Library/LaunchAgents/local.oncall-light.plist
```

To also remove the log, run `rm ~/Library/Logs/oncall-light.log`.

## Development

Run the full check suite (Swift format, lint, strict build, shell/asset checks, unit tests, and CLI smoke tests):

```sh
./scripts/ci.sh
```

To auto-format Swift files before checking, run `./scripts/ci.sh --fix`.

## License

MIT. See [LICENSE](LICENSE).
