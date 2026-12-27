# Troubleshooting

## Where things are

| What                                                     | Where                                           |
|----------------------------------------------------------|-------------------------------------------------|
| Daemon service                                           | `systemctl status expressvpn-service`           |
| Daemon journal                                           | `journalctl -u expressvpn-service`              |
| Daemon log (after `expressvpnctl set debuglogging true`) | `/opt/expressvpn/var/daemon.log`                |
| Daemon settings and account data                         | `/opt/expressvpn/etc/`                          |
| GUI settings                                             | `~/.config/expressvpn/clientsettings.json`      |
| Autostart entry                                          | `~/.config/autostart/expressvpn-client.desktop` |
| Routing table names                                      | `/etc/iproute2/rt_tables`                       |

## The build refuses: "has an unfree license"

Allow the package. See [installation.md](installation.md#allowing-the-unfree-package).

## `expressvpnctl` prints "Timed out"

The daemon is not answering.

- **Just started:** it takes a few seconds to build its firewall rules before it opens its socket. Try again.
- **Not running:** check `systemctl status expressvpn-service` and the journal.
- **`/opt/expressvpn/var/daemon.sock` is missing:** the daemon could not write its state directory. Check that `/opt/expressvpn/etc` and `/opt/expressvpn/var` exist and belong to root.

## The GUI says it cannot reach the service, or shows nothing at all

Same causes as above, but it looks different depending on when the daemon went away.

- **The daemon stopped while the app was running:** the window stays and says it cannot reach the service. It reconnects on its own once the daemon is back.
- **The daemon was never reachable:** the app draws no window at all. It starts, reads its settings, picks up the screens, and then waits, logging about one line a second:

  ```
  "Unknown error code 500: DaemonConnectionError"
  ```

  It is running, but there is nothing to see, and in a session without a system tray there is no icon either. Checked in a VM: with the daemon stopped the GUI creates no window for as long as it is left running, and the window appears a second or two after `systemctl start expressvpn-service`. On Wayland the same thing shows up in `WAYLAND_DEBUG=1` as a client that binds the outputs and then never creates a surface.

  The usual reason is that the module is not enabled on the running system:

  ```bash
  systemctl status expressvpn-service    # "could not be found" means the module is off
  ls -l /opt/expressvpn                  # dangling links mean an old install, never refreshed
  ```

## Connected, but nothing loads

1. Check that the reverse-path filter is in loose mode:

   ```bash
   nixos-option networking.firewall.checkReversePath     # expect "loose"
   ```

   If your configuration sets it to `true`, the VPN server's replies are dropped. See the firewall section of [architecture.md](architecture.md).

2. Check DNS: `cat /etc/resolv.conf`, or `resolvectl dns` with systemd-resolved. While connected, the VPN's DNS server should be listed.

3. Try another protocol: `expressvpnctl set protocol lightwaytcp`, then reconnect.

## DNS stops working some time after connecting

Without systemd-resolved, the daemon overwrites `/etc/resolv.conf` while connected, and NetworkManager or resolvconf can write it back when the network changes. The daemon blocks other DNS servers while connected, so lookups fail instead of leaking.

Reconnecting fixes it. To avoid it altogether, use systemd-resolved, where the VPN's DNS server is attached to the tunnel link and nothing is overwritten:

```nix
services.resolved.enable = true;
```

## No DNS after a crash or power loss

If the machine went down while connected (and you do not use systemd-resolved), `/etc/resolv.conf` may still hold the VPN's DNS server. The daemon keeps the original in `/opt/expressvpn/var/expressvpn.resolv.conf` while connected. Put it back:

```bash
sudo cp /opt/expressvpn/var/expressvpn.resolv.conf /etc/resolv.conf
```

or restart NetworkManager, which regenerates the file.

## Stopping the daemon or shutting down takes 90 seconds

When the machine is offline, the daemon finishes its cleanup (firewall rules and DNS are restored within seconds) but then waits on a network request and never exits. systemd kills it after its default 90 second timeout. Nothing is left behind. Online, the daemon stops in a few seconds.

## The GUI does not start at login

The app writes a standard XDG autostart entry, which bare compositors such as Hyprland and Sway do not run. Add a line to the compositor's configuration instead; [installation.md](installation.md#starting-the-gui-at-login) has the lines for Hyprland.

If you have added one and the app still does not start, check that the entry exists, because the examples start the app only while it does:

```bash
ls ~/.config/autostart/expressvpn-client.desktop
expressvpn-client --enable-launch-on-login     # writes it if it is missing
```

## No tray icon after logging in

The app is running (opening it again from the launcher brings up its window) but there is no icon in the system tray.

The app looks for a system tray once, when it starts. Started at login before the bar or shell that provides the tray, it finds none and never looks again. On the machine where this was found, the app had still not registered an icon three minutes after login; restarted with the tray running, it registered at once.

To confirm, ask the tray what has registered with it:

```bash
busctl --user get-property org.kde.StatusNotifierWatcher /StatusNotifierWatcher \
  org.kde.StatusNotifierWatcher RegisteredStatusNotifierItems
```

To get the icon back now, quit the app and start it again. Quitting the app disconnects the VPN unless background mode is on (`expressvpnctl background enable`).

To fix it for good, make the login command wait for the tray. [installation.md](installation.md#hyprland) has the lines.

If `busctl` reports that `org.kde.StatusNotifierWatcher` does not exist, nothing on the system provides a tray, and the app has nowhere to put an icon. The app says the same thing in its log, once, at startup:

```
QDBusTrayIcon encountered a D-Bus error: QDBusError("org.freedesktop.DBus.Error.ServiceUnknown", "The name is not activatable")
```

That line is about the tray only. Nothing in the app's Qt libraries is missing when it appears, and the window is unaffected.

## The GUI exits with "no Qt platform plugin could be initialized"

```
qt.qpa.plugin: Could not find the Qt platform plugin "xcb" in ""
This application failed to start because no Qt platform plugin could be initialized.
```

The app has not found its own Qt plugins. It used to look for them in `/opt/expressvpn/plugins`, a link the module points at the installed package, so the GUI died this way whenever that link was missing or still pointed at an older build that had since been garbage collected — on X11 as much as on Wayland. The package now takes the plugins from its own store path, so an app that still fails like this is an older build.

If an earlier install left `/opt/expressvpn` behind, check that its links resolve:

```bash
ls -l /opt/expressvpn      # bin, lib, plugins, qml and share must not be dangling
```

With the module enabled they are refreshed on the next activation. Without it, delete the stale links only — `etc` and `var` hold the daemon's settings, account data and logs:

```bash
sudo rm /opt/expressvpn/{bin,lib,plugins,qml,share}
```

## The GUI window is blank or does not appear on Wayland

By default the app uses X11 and needs XWayland. On Hyprland that is `programs.hyprland.xwayland.enable = true` (the default). If the window appears but stays blank, start the app with `expressvpn-client --safe-mode` to use software rendering.

To see which backend is actually in use:

```bash
grep -c libqwayland-egl /proc/$(pgrep -x expressvpn-client)/maps   # 0 means it is on XWayland
```

With `programs.expressvpn.wayland.enable = true`, a `0` there means Qt could not start `wayland-egl` and fell back to `xcb`. Run the app from a terminal and read Qt's warnings; a missing `libEGL` or no dmabuf support in the compositor are the usual reasons.

These two lines in the app's log are normal with the option on and no URL to open, and can be ignored:

```
Unknown option: -platform
Assuming last option as URL resource "wayland-egl;xcb"
```

## The window has no titlebar on Wayland

The app ships no Qt window-decoration plugin, so the compositor has to draw the frame through `xdg-decoration`. GNOME/Mutter refuses that protocol and expects every client to draw its own decorations, so under GNOME the window has none.

Move it with `Super` and drag, or go back to XWayland: turn `programs.expressvpn.wayland.enable` off, or for a single launch

```bash
EXPRESSVPN_QT_PLATFORM=xcb expressvpn-client
```

## "Enable Auto-update" turns itself off

That is the module. The app's updater cannot work on NixOS, so the setting is switched off every time the daemon starts. Update through this repository instead; see [updating.md](updating.md).

## "Uninstall ExpressVPN" in the app does nothing

The vendor's uninstaller is not included. Remove the module from your configuration; see [installation.md](installation.md#removing).

## Split tunneling

The daemon reports whether it can do split tunneling:

```bash
expressvpnctl --unstable dump daemon-state | jq .splitTunnelSupportErrors
```

An empty list means the kernel support it needs (the `net_cls` cgroup controller) is there. Rules are set per program path, and on NixOS a program's real path is in `/nix/store` and changes with every update of that program, so rules need re-adding after updates. Split tunneling in use has not been tested with this packaging.

## Both `programs.expressvpn` and `services.expressvpn` are enabled

`services.expressvpn` is nixpkgs' module for the old 3.x client. The two daemons would fight over the firewall and DNS, so the build stops with an assertion. Enable only one.

## Collecting details for a bug report

```bash
expressvpnctl set debuglogging true
# reproduce the problem
expressvpnctl status
journalctl -u expressvpn-service -b --no-pager | tail -n 100
sudo tail -n 200 /opt/expressvpn/var/daemon.log
```

The daemon log can contain server addresses and account identifiers. Read it before posting it anywhere.
