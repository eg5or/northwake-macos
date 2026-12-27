<p align="center"><img src=".github/assets/logo.png" width="116" alt="Northwake"></p>
<h1 align="center">Northwake for Mac</h1>
<p align="center"><a href="README.ru.md">Русский</a> · <a href="https://github.com/eg5or/northwake-macos/releases">Mac builds</a> · <a href="https://github.com/eg5or/northwake-ios">iPhone and iPad</a> · <a href="https://github.com/eg5or/northwake-android">Android and TV</a></p>

**0.1.4 developer preview** · macOS 14+ · SwiftUI · Rust · [AGPL-3.0](LICENSE)

Northwake is a native VPN client for people who move between networks and leave a Mac asleep overnight. Bring your own provider. Import a whole subscription, choose an exit and decide whether the app should verify internet access after sleep. The repository and downloads contain no VPN service or provider credentials.

## Get started

1. Choose the [preview](https://github.com/eg5or/northwake-macos/releases/tag/v0.1.4) matching your Mac. Builds are ad hoc signed, without Apple notarization. If macOS blocks a downloaded build, build from the published source in Xcode.
2. Open Northwake. Use **Add** to paste your provider's subscription URL. Never share a subscription URL in an issue. Select a server. Profiles can include VLESS, WebSocket, Reality and XHTTP, subject to engine and provider support.
3. Disconnect other full-tunnel clients before connecting. **TUN** uses a privileged helper for system-wide routing and needs administrator approval. **System Proxy** applies to applications that respect macOS proxy settings. Do not rely on either mode as a kill switch.
4. Under **Settings → Northwake**, choose whether to pin the selected server, start in the menu bar, pause live traffic counters or verify network access after wake. Enable login separately in General. With an unavailable pinned ID, the app leaves auto-connect paused.

Northwake stores its profiles separately from Veil. It does not import your credentials automatically. It uses its own Keychain service, widget, URI scheme, helper and local control socket. Default local ports are 11808 (SOCKS) and 11809 (HTTP). It accepts pasted Veil subscription links and registers only the Northwake URL scheme.

## Switching servers

Use the arrow keys to browse without changing the saved server. Press Return to connect. When disconnected, clicking a row still selects it for later. During a live switch the app waits for the local routing core to confirm the new server. If you click several rows in quick succession, the last request takes priority. A pin for login stays independent of that choice.

Try switching from A to B and back to A quickly. Check both the active server and the route to a test service you control. The local confirmation cannot verify the public exit or provider availability. If a change requires a full restart, traffic may be interrupted and you may need to reconnect manually.

## When a provider redirects an update

Use a direct HTTPS subscription URL whenever possible. A subscription link may be a bearer credential. Northwake still accepts an explicitly supplied HTTP URL, which sends the first request without TLS. In that case Northwake uses a generic User-Agent and omits the HWID and device headers. Anyone able to read the HTTP request can still see the link.

- A redirect to a new HTTPS host or port pauses the import or update. Check the destination with your provider. Approve only a destination you trust to receive the subscription key in the URL. Northwake starts with no saved approvals on upgrade.
- Each approval applies to one subscription and one exact HTTPS origin, including its port. It persists across updates until revoked. Northwake drops the device headers, HWID, cookies, authorization and custom User-Agent when leaving the original origin. A panel that depends on those headers may require a direct link.
- The previous list stays available while a redirect is paused. Click the warning on the subscription or open **Sources** to review and retry. Revoke saved destinations in the same view. An HTTPS-to-HTTP downgrade, an invalid destination or more than five redirects stops the request.
- In **Settings → Subscriptions**, enable **Wait for Northwake TUN before automatic updates** to defer background subscription requests until the local tunnel and network are ready. The option defaults to off. Manual refreshes still work. Split routing applies and the option cannot recall requests already sent or guarantee the actual egress path.

The Copy buttons for logs and diagnostics mask common addresses, links and credential fields. Review the result before you share it. A provider can put private data in unexpected formats.

## A quieter window

In [four 15-second runs per version](PERFORMANCE.md) on an M3 Pro, the open window used a median of **33.59%** of one core in 0.1.0 and **1.87%** in 0.1.4. The test used 196 synthetic servers and excluded the VPN engine and WindowServer. Live speed labels still refresh. To test latency automatically, enable **Test servers when the list opens** under **Settings → Northwake**. You can also run a test manually.

At login Northwake waits up to two minutes for a network path. A manual connection, disconnect or change of target cancels the pending attempt. You can also cancel the wait from the menu bar or widget. If the startup server is missing, choose a new one in settings.

If a refresh removes an explicit routing destination or a manual group selection, the next switch or reconnect pauses. Check the warning, select an available server or disable that rule. A running configuration stays in place when the replacement fails validation. An empty automatic group still follows its existing match policy. The Mac engine cannot select a separate server or group per DNS resolver. Reset that custom route in the DNS editor.

## What happens after sleep

After wake the tunnel can report a network path before Wi-Fi is ready. Northwake waits for the physical interface, checking again after 1, 2, 4 and 8 seconds if needed. If it is still missing, the app waits for the next network event. It also notices a new address on the same interface. Repeated notifications share one route and DNS refresh. A failed local refresh gets one retry on the same network before automatic reconnect can restart the engine.

An additional **opt-in** check in TUN mode asks Apple and Cloudflare for known HTTPS responses, without shared cookies, redirects or account credentials. Requests use the active system routing rules. A valid reply from either service is enough. An unexpected HTTP reply can indicate a login portal, so it does not trigger a restart. If both services are unreachable in two rounds, Northwake requests one reconnect on the same server. Switching servers or disconnecting cancels a pending check. If the path changes during the check, Northwake discards the old result and can check the new path once.

This tests reachability, not the location or privacy of your exit. Both services may see your network address. Live counters can be paused independently. Automatic update checks default to off. Manual checks go to this fork on GitHub.

## Build and verify

Use Xcode 26 and the macOS 26 SDK. Keep the upstream project and scheme names in build commands.

```sh
git clone https://github.com/eg5or/northwake-macos.git
cd northwake-macos
Scripts/fetch-veil-core.sh
python3 -I Scripts/check-test-target.py
swift test --jobs 3
python3 -I Scripts/benchmark-window/run.py --build-only
Scripts/test-main-window.sh
Scripts/package-app.sh
```

For Intel cross-compilation on Apple Silicon use `TARGET_ARCH=x86_64 Scripts/fetch-veil-core.sh` followed by `Scripts/package-app.sh 0.1.4 x86_64`. Fetch your native core again before running local tests. The helper is pinned to the ad hoc build and may require reinstallation after updates.

The test target check compares the files compiled by Xcode with the SwiftPM test directory. Tests cover subscription parsing, mocked wake events and network loss, cancellation, local engine configuration, selector switching and privacy regressions. Real sleep, carrier behavior, provider compatibility and energy use require testing on the target hardware. This preview has no independent security audit.

## Publishing a preview

Follow the [release steps](CONTRIBUTING.md#releasing) and merge the version and changelog into `main`. Start the [Release workflow](.github/workflows/release.yml) with `Scripts/release.sh X.Y.Z --draft --prerelease`. The workflow creates the tag and uploads the two app archives. A pre-existing tag blocks the run.

Before publishing, separately attach the matching Veil Core source archive (`veil-core-0.2.7-source.tar.gz` for this preview) and `SHA256SUMS-macos.txt`. Verify that the checksums cover both app archives and the source archive.

## Source and credits

Modified December 2026 from [Veil for macOS](https://github.com/The-Veil-Foundation/veil-macos/tree/7828193ea6dc9766ad2b0971e74c0ee4b53c0fc1). Original authors retain their copyrights. See [Northwake changes](CHANGELOG.md). The application is distributed under [GNU AGPL v3](LICENSE). The separate, unmodified [Veil Core 0.2.7](https://github.com/The-Veil-Foundation/veil-core/tree/v0.2.7) is distributed under [GPL-3.0-or-later](https://github.com/The-Veil-Foundation/veil-core/blob/v0.2.7/LICENSE). [Corresponding engine source](https://github.com/The-Veil-Foundation/veil-core/archive/refs/tags/v0.2.7.tar.gz) and [build instructions](Scripts/build-veil-core.sh) are available publicly.
