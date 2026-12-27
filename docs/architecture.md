# Architecture

How the ExpressVPN app is put together, and what this repository does to make it run on NixOS. Read this before changing the package or the module: most lines in them exist because of something recorded here.

## The app

ExpressVPN ships one installer for all distros, `expressvpn-linux-universal-<version>_release.run`. It is a Makeself archive (a shell script followed by a gzipped tarball) with one payload per architecture:

```
x64/ or arm64/
  package.txt          version and build name
  install.sh           the installer
  installfiles/        service units, desktop entry, icon, helper scripts
  expressvpnfiles/     the app itself
    bin/               daemon, GUI, CLI and VPN helper binaries
    lib/               bundled Qt 6, OpenSSL, xcb and the app's own libraries
    plugins/  qml/     bundled Qt plugins and QML modules
    share/             license, browser helper manifests, translations
```

The app is built from the same code base as Private Internet Access (both belong to Kape), which shows in library names such as `kapps_core` and in its behaviour.

| Program | Role |
|---|---|
| `expressvpn-daemon` | Runs as root. Owns the tunnel, firewall rules, routing and DNS. Listens on `/opt/expressvpn/var/daemon.sock` |
| `expressvpn-client` | The Qt GUI. Talks to the daemon over that socket |
| `expressvpnctl` | The command-line client, over the same socket |
| `expressvpn-lightway`, `expressvpn-lightway-rs`, `expressvpn-openvpn`, `expressvpn-amneziawg-go` | One helper per VPN protocol, started by the daemon |
| `expressvpn-unbound`, `expressvpn-ss-local`, `browser_helper`, `expressvpn-support-tool`, `expressvpn-mcp` | Local resolver, Shadowsocks proxy, browser extension bridge, diagnostics UI, MCP server |

### Where it expects to live

- **`/opt/expressvpn` is compiled in.** The daemon keeps settings in `/opt/expressvpn/etc` and logs, the socket and scratch files in `/opt/expressvpn/var`. `qt.conf` and the support tool launcher refer to `/opt/expressvpn/{bin,lib,plugins,qml}`.
- **Its own programs are found relative to the running binary,** not through `/opt`. The daemon started from the Nix store runs its helpers from the Nix store.
- **System tools are found through `/bin/bash` and PATH.** The daemon runs nearly everything (`iptables`, `ip`, `mount`, `realpath`, `awk`, ...) as `/bin/bash -c "<command>"`. Some commands run with the daemon's PATH, others with PATH fixed to `/usr/bin:/bin:/usr/local/bin:/usr/sbin:/sbin`.

### What the vendor installer does

`install.sh` is the specification the NixOS module replaces. It:

1. installs distro packages (`iptables`, `iproute2`, `psmisc`, `libnl`, `libxkbcommon`, ...);
2. creates the `expressvpn` and `expressvpnhnsd` groups;
3. copies the app to `/opt/expressvpn` and gives `expressvpn-unbound` the `cap_net_bind_service` capability;
4. installs the icon, the desktop entry and a `/usr/local/bin/expressvpnctl` link;
5. tells NetworkManager not to manage `wgexpressvpn*` interfaces;
6. installs and starts `expressvpn-service.service`;
7. writes browser native-messaging manifests into the user's home.

## The package

`pkgs/expressvpn/package.nix` turns the installer into a store path that keeps the vendor layout under `$out/opt/expressvpn`.

- **Source:** `source.json` holds the version, URL and hash, so the update script can rewrite it without touching Nix code.
- **Unpacking:** reads the payload offset from the Makeself header and extracts the tarball directly. The vendor's header script is never run.
- **Libraries:** `autoPatchelfHook` points every binary at the bundled libraries and at nixpkgs for the rest (glibc, libstdc++, fontconfig, dbus, libglvnd, wayland, ...). `appendRunpaths` covers libraries opened by name at runtime: `libnl` by the daemon, the bundled OpenSSL by Qt's TLS plugin.
- **Unused Qt plugins:** the vendor ships plugins for Qt modules it does not bundle (virtual keyboard, eglfs, test helpers). Their missing libraries are ignored, as they would be on any other distro.
- **Qt's paths:** `bin/qt.conf` is rewritten to paths inside the package, so the GUI loads the plugins and QML modules of its own build instead of whatever `/opt/expressvpn` currently links to.
- **Scripts:** `patchShebangs` rewrites `#!/bin/bash`. The updater and uninstaller scripts are left out.

### Qt's plugin and QML paths

The vendor's `bin/qt.conf` reads:

```
[Paths]
Plugins=/opt/expressvpn/plugins
Libraries=/opt/expressvpn/lib
Qml2Imports=/opt/expressvpn/qml
```

Those are links the module makes, so Qt only found its plugins when `/opt/expressvpn` already pointed at the very build being started. Running `expressvpn-client` straight from the store, or running a fresh build while `/opt` still linked an older package whose store path had been collected, ended in:

```
Could not find the Qt platform plugin "wayland-egl" in ""
Could not find the Qt platform plugin "xcb" in ""
This application failed to start because no Qt platform plugin could be initialized.
```

On X11 as much as on Wayland: no backend was found, not just the Wayland one. The empty `""` is only `QT_QPA_PLATFORM_PLUGIN_PATH`, which nothing sets; it says nothing about where Qt looked. Pointing that variable at the package got the GUI past the platform plugin, and straight into the same problem one level up, from the dangling `qml` link: `module "QtQml.WorkerScript" is not installed`, then `Failed to load QML resource`.

The package therefore rewrites the file to:

```
[Paths]
Prefix=..
Plugins=plugins
Libraries=lib
Qml2Imports=qml
```

Qt resolves a relative `Prefix` against the directory holding `qt.conf` (`$out/opt/expressvpn/bin`) and the other paths against `Prefix`, so each binary finds the plugins, libraries and QML modules shipped beside it, whatever `/opt/expressvpn` happens to be. The three `--replace-fail` calls break the build if a release changes the file, and `nixos/tests/basic.nix` starts the GUI with `/opt/expressvpn` hidden behind a tmpfs to check that nothing else goes through it.

### The up/down script's PATH

OpenVPN runs `openvpn-updown.sh` with an empty environment, and the script calls `tr` before it sets PATH from its arguments. On other distros bash falls back to a built-in default PATH. Bash from nixpkgs is built without one, so the script failed with "command not found", which OpenVPN reports as "could not execute external program". The package inserts a fallback `PATH` line at the top of the script.

### The GUI's hardcoded paths

The GUI refers to a few absolute paths that do not exist on NixOS:

| Path | Used for |
|---|---|
| `/usr/share/applications/expressvpn.desktop` | Copied to `~/.config/autostart` for "Launch on Startup" |
| `/usr/share/pixmaps/expressvpn.png` | Window and notification icon |
| `/usr/bin/xrdb`, `/usr/bin/gsettings` | Reading the display scale |
| `/usr/bin/pkexec` with `/bin/systemctl` | The "restart the service" action |
| `/usr/bin/xdg-open`, `/bin/bash` | Opening links and running commands |

`$out/bin/expressvpn-client` is a wrapper that preloads nixpkgs' `libredirect` with a `NIX_REDIRECTS` list mapping each of these to a store path. A GUI process cannot get a private filesystem view without a sandbox, and a sandbox would also wrap everything the GUI launches, so redirecting the handful of paths is the lighter option.

The tools among them are small shim scripts rather than the real binaries. A shim removes `libredirect` from `LD_PRELOAD` and unsets `NIX_REDIRECTS` before running the real tool, so that a browser opened from the app does not inherit them. The same `xdg-open` shim is put first on the GUI's PATH, because the app normally finds `xdg-open` there.

The desktop entry launches `expressvpn-client` by name instead of by store path. The app copies that file into `~/.config/autostart`, where a store path would go stale at the next update.

### The GUI's window backend

`main()` in `expressvpn-client` opens with two unconditional calls, before Qt is initialised:

```c
qputenv("XDG_SESSION_TYPE", "X11");
qputenv("QT_QPA_PLATFORM", "xcb");
```

The app puts itself on X11 whatever the session is. The `env XDG_SESSION_TYPE=X11` in the vendor's desktop entry only repeats what the binary already does, and a `QT_QPA_PLATFORM` exported before starting the app is overwritten by the second call. Changing either is pointless.

Qt's `-platform` argument outranks the variable, and the app parses its own options before it builds `QApplication`, logging the ones it does not know and carrying on. The argument list is therefore the one place a backend can be chosen. With `waylandSupport = true` the wrapper prepends `-platform "wayland-egl;xcb"` when `WAYLAND_DISPLAY` is set. Qt takes the list in order and uses the first plugin that starts, so a compositor that will not talk still ends up on XWayland, and an X11 session gets no extra argument at all. `EXPRESSVPN_QT_PLATFORM` picks the backend for one launch; set it empty to leave the app on its own `xcb`.

The name is `wayland-egl`, not `wayland`. The vendor ships both platform plugins, but `libqwayland-generic.so` (the `wayland` key) takes its OpenGL from a client buffer integration in `plugins/wayland-graphics-integration-client/`, and that directory is not in the payload; it links neither `libEGL` nor `libwayland-egl`. `libqwayland-egl.so` links `libQt6WaylandEglClientHwIntegration.so.6`, `libEGL.so.1` and `libwayland-egl.so.1` directly. The UI is Qt Quick on OpenGL, so the generic plugin would give a window that never renders.

What the vendor ships and what works: `libQt6WaylandClient.so.6`, the EGL hardware integration, and the `xdg-shell` integration, which carries `zxdg_decoration_manager_v1`. Fractional scaling works too (`wp_fractional_scale_v1` and `wp_viewporter`). `expressvpn-client` imports no X11 symbols of its own, so `libX11` is only an incidental `DT_NEEDED`, and the tray goes through `org.kde.StatusNotifierWatcher` on both backends.

Two things the forced variables still cause, even on Wayland: the app reports `XDG_SESSION_TYPE=X11` in its own log, and it hands `QT_QPA_PLATFORM=xcb` to anything it starts, so a Qt browser opened from the app lands on XWayland. Launched without a URL, the app also logs `Unknown option: -platform` and takes the platform name as a URL resource; both are ignored and the UI loads normally.

## The module

`nixos/module.nix` does what `install.sh` does, declaratively.

### `/opt/expressvpn`

`systemd-tmpfiles` creates:

```
/opt/expressvpn/
  bin lib plugins qml share   -> links into the package
  etc/                           settings, account data, cached server list
  var/                           daemon.sock, daemon.log, DNS backup, generated VPN configs
```

The links are refreshed on every activation. `etc` and `var` are plain directories that survive updates.

### The daemon's filesystem view

The service runs with a private mount namespace in which `/bin` and `/usr/bin` are replaced by one directory of tools (`daemonTools` in the module): bash, coreutils, findutils, gawk, grep, sed, iproute2, iptables, kmod, procps, psmisc, util-linux, e2fsprogs, which, systemd's tools and resolvconf when the system uses it. That satisfies `/bin/bash`, the fixed FHS PATH and `/usr/bin/resolvectl` in the up/down script, without touching the host.

Everything else is the host's filesystem. Mounts the daemon makes (the `net_cls` cgroup for split tunneling, at `/opt/expressvpn/etc/cgroup/net_cls`) stay inside its namespace.

### The daemon's PATH

The service sets `PATH=/usr/bin:/bin` instead of the usual NixOS service PATH.

The daemon passes its PATH to `openvpn-updown.sh` on the command line, split into `--path` chunks. OpenVPN keeps only the first 16 words of a script command. The normal NixOS service PATH is several hundred characters of store paths, which became eight chunks and pushed the script's `--dns` argument and its `--` terminator off the end. The script then treated OpenVPN's own arguments as options and exited with an error. With the two-directory PATH the command is six words long.

### Firewall

`networking.firewall.checkReversePath` defaults to `"loose"` when the module is enabled.

The daemon marks its own packets and uses policy routing: unmarked traffic follows a table whose default route is the tunnel. Replies from the VPN server arrive unmarked on the physical interface. NixOS's strict reverse-path filter looks up the route back to the server, gets the tunnel, and drops the packet. The symptom is a connection that reports "Connected" but passes no traffic, with the drop counter of the `nixos-fw-rpfilter` chain climbing. Loose mode only requires that some route to the source exists.

### DNS

The daemon decides how to set DNS by looking at `/etc/resolv.conf`:

| System | What the daemon does |
|---|---|
| systemd-resolved (`resolv.conf` resolves to a path containing `systemd`) | `resolvectl` sets the VPN's DNS server on the tunnel link. Nothing is overwritten |
| Debian-style resolvconf (`resolv.conf` is a link to `/run/resolvconf/resolv.conf`) | `resolvconf -a` |
| Anything else, including NixOS's default openresolv | Saves `/etc/resolv.conf` to `/opt/expressvpn/var/expressvpn.resolv.conf`, overwrites it with the VPN's DNS server, and restores it on disconnect |

Both NixOS cases are covered by the end-to-end test. The overwrite path is the same one the vendor uses on Arch. systemd-resolved is the tidier of the two, because the VPN's DNS server is attached to the tunnel link rather than written over a file that NetworkManager also manages.

### Updates

The app's updater downloads the installer and runs it in a terminal, which cannot work on NixOS. A small oneshot unit, `expressvpn-settings.service`, runs after each daemon start and applies two settings through `expressvpnctl --unstable applysettings`: an empty update channel (unless `checkForUpdates` is set) and `enableAutoUpdate = false`. It is a separate unit so that the daemon's own startup is not held up while the settings are applied.

### The rest

- **Groups:** `expressvpn` and `expressvpnhnsd`.
- **Kernel module:** `tun` is loaded at boot.
- **NetworkManager:** `wgexpressvpn*` interfaces are unmanaged.
- **Browser helper:** manifests under `/etc/chromium` and `/etc/opt/chrome`, and through `programs.firefox.nativeMessagingHosts`.
- **Legacy client:** an assertion stops the module being enabled together with nixpkgs' `services.expressvpn` (the 3.x client).

## Not handled

- **`expressvpn-unbound` has no `cap_net_bind_service`.** Store paths cannot carry file capabilities. Nothing in the tested paths needed it.
- **Routing table names.** The daemon appends its four table names to `/etc/iproute2/rt_tables` itself, creating the file if needed. The module leaves that to the daemon, as the vendor does.
- **Window decorations on Wayland under GNOME.** The payload has no `plugins/wayland-decoration-client/`, so Qt logs "No decoration plugins available. Running with no decorations." Compositors that decorate windows themselves (Hyprland, sway, KDE) draw a frame; GNOME refuses `xdg-decoration` and expects the client to draw its own, so there the window has no titlebar. nixpkgs' `libbradient.so` cannot stand in, as it is built against a much newer Qt than the bundled 6.5.9. This is why `programs.expressvpn.wayland.enable` is off by default.
- **Start order at login.** The app looks for a system tray (`org.kde.StatusNotifierWatcher` on the session bus) once, at startup. Started before the tray exists, it has no tray icon until restarted. Desktop environments run autostart entries after their shell is up, so it does not happen there. On a bare compositor the user's own startup command has to wait for the tray; see [installation.md](installation.md#hyprland). The package does not try to solve this, because the wrapper cannot know whether a tray is coming at all.
