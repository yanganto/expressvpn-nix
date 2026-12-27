# Boots a machine with the module enabled and checks that the daemon, the CLI
# and the GUI all work. The test VM has no internet access, so it does not log
# in or connect; see docs/testing.md for the end-to-end procedure.
{ pkgs, ... }:

{
  name = "expressvpn-basic";

  nodes.machine =
    { modulesPath, ... }:
    {
      imports = [
        ../module.nix
        (modulesPath + "/../tests/common/x11.nix")
        (modulesPath + "/../tests/common/user-account.nix")
      ];

      test-support.displayManager.auto.user = "alice";

      programs.expressvpn.enable = true;

      # The same network stack as a typical desktop install.
      networking.networkmanager.enable = true;

      # glibc's `out` output has no bin/, so ldd needs asking for.
      environment.systemPackages = [
        pkgs.glibc.bin
        pkgs.jq
      ];

      virtualisation.memorySize = 2048;
    };

  testScript = ''
    import json

    machine.wait_for_unit("expressvpn-service.service")
    machine.wait_for_file("/opt/expressvpn/var/daemon.sock")

    with subtest("the CLI talks to the daemon"):
        machine.wait_until_succeeds("expressvpnctl get connectionstate | grep -x Disconnected")
        status = machine.succeed("expressvpnctl status")
        assert "Not logged in" in status, status

    with subtest("the daemon found the tools it shells out to"):
        # It creates its firewall chains through /bin/bash and iptables.
        machine.wait_until_succeeds("iptables -S | grep -q -- '-N evpn.'")
        machine.wait_until_succeeds("grep -q evpnrt /etc/iproute2/rt_tables")
        machine.succeed("getent group expressvpn expressvpnhnsd")
        # Empty lists mean the daemon found everything its features need.
        machine.succeed(
            "expressvpnctl --unstable dump daemon-state"
            " | jq -e '.vpnSupportErrors == [] and .splitTunnelSupportErrors == []'"
        )

    with subtest("the in-app updater is turned off"):
        machine.wait_for_unit("expressvpn-settings.service")
        machine.succeed(
            "expressvpnctl --unstable dump daemon-settings"
            " | jq -e '.updateChannel == \"\" and .enableAutoUpdate == false'"
        )

    with subtest("settings are written to the state directory"):
        machine.succeed("expressvpnctl set allowlan false")
        machine.wait_until_succeeds("jq -e '.allowLAN == false' /opt/expressvpn/etc/settings.json")

    with subtest("the GUI starts and connects to the daemon"):
        machine.wait_for_x()
        machine.wait_for_file("/home/alice/.Xauthority")
        machine.succeed("xauth merge ~alice/.Xauthority")
        machine.succeed("su - alice -c 'DISPLAY=:0 expressvpn-client >/tmp/client.log 2>&1 &'")
        machine.wait_for_window("ExpressVPN")
        machine.wait_until_succeeds("grep -q 'Client connected, loading UI' /tmp/client.log")
        # wayland.enable is opt-in, so the default build must stay on xcb.
        # pgrep -x cannot match a name longer than 15 characters.
        pid = machine.succeed("pgrep -f /opt/expressvpn/bin/expressvpn-client").strip()
        machine.succeed(f"grep -q libqxcb.so /proc/{pid}/maps")
        machine.sleep(5)
        machine.screenshot("gui")
        # Written by the app on first launch from the packaged desktop entry.
        machine.succeed(
            "grep -x 'Exec=env XDG_SESSION_TYPE=X11 expressvpn-client %u'"
            " /home/alice/.config/autostart/expressvpn-client.desktop"
        )

    # qt.conf points Qt at this package's own plugins and QML, not at
    # /opt/expressvpn, so that the GUI still starts when that directory is
    # missing or still links an older, collected build. Hide it and check.
    with subtest("the GUI finds its Qt plugins without /opt/expressvpn"):
        # The app allows one instance at a time, through a shared-memory key.
        machine.succeed(f"kill {pid}")
        machine.wait_until_fails(f"kill -0 {pid}")
        app = machine.succeed(
            "dirname $(dirname $(readlink -f /opt/expressvpn/bin/expressvpn-client))"
        ).strip()
        machine.succeed(
            "unshare -m sh -c '"
            "mount -t tmpfs none /opt/expressvpn; "
            f"timeout 10 {app}/bin/expressvpn-client -platform offscreen"
            "' >/tmp/offscreen.log 2>&1 || true"
        )
        machine.fail("grep -q 'no Qt platform plugin could be initialized' /tmp/offscreen.log")
        machine.fail("grep -q 'Failed to load QML resource' /tmp/offscreen.log")
        machine.succeed("grep -q 'Updating screens due to notification' /tmp/offscreen.log")

    with subtest("the desktop entry and browser manifests are installed"):
        machine.succeed("grep -x 'Exec=env XDG_SESSION_TYPE=X11 expressvpn-client %u' /run/current-system/sw/share/applications/expressvpn.desktop")
        manifest = json.loads(machine.succeed("cat /etc/chromium/native-messaging-hosts/com.expressvpn.helper.json"))
        machine.succeed(f"test -x {manifest['path']}")

    # programs.expressvpn.wayland.enable only changes the wrapper, so these are
    # the same files in both builds. autoPatchelfIgnoreMissingDeps hides a
    # missing libQt6*.so.6 at build time, so check here that the backend a
    # release ships can actually be loaded. wayland-egl is the plugin the
    # wrapper asks for; see docs/architecture.md.
    with subtest("the bundled Wayland plugins resolve their libraries"):
        for plugin in (
            "plugins/platforms/libqwayland-egl.so",
            "plugins/wayland-shell-integration/libxdg-shell.so",
            "lib/libQt6WaylandClient.so.6",
            "lib/libQt6WaylandEglClientHwIntegration.so.6",
        ):
            machine.fail(f"ldd /opt/expressvpn/{plugin} | grep -q 'not found'")
  '';
}
