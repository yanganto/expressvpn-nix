{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  makeWrapper,
  writeShellScript,
  bash,
  brotli,
  dbus,
  fontconfig,
  freetype,
  glib,
  libcap_ng,
  libdrm,
  libglvnd,
  libice,
  libnl,
  libredirect,
  libsm,
  libx11,
  libxau,
  libxdmcp,
  libxkbcommon,
  wayland,
  xdg-utils,
  xrdb,
  zlib,

  # Let the GUI use its own Wayland backend when a compositor is there, instead
  # of always going through XWayland. See docs/architecture.md.
  waylandSupport ? false,
}:

let
  source = lib.importJSON ./source.json;

  # The installer carries one payload per architecture.
  payloadDir =
    {
      x86_64-linux = "x64";
      aarch64-linux = "arm64";
    }
    .${stdenv.hostPlatform.system}
      or (throw "expressvpn: unsupported system ${stdenv.hostPlatform.system}");

  # The app expects to live in /opt/expressvpn. The vendor layout is kept
  # under $out/opt/expressvpn, and the NixOS module links it into place next
  # to the writable etc and var directories.
  prefix = "/opt/expressvpn";

  redirectLib = "${libredirect}/lib/libredirect.so";

  # Stand-in for an absolute tool path compiled into the GUI. It drops the
  # redirect library from the environment first, so that nothing the GUI
  # launches (a browser, for one) inherits it.
  shim =
    name: command:
    writeShellScript "expressvpn-${name}" ''
      preload=${redirectLib}
      LD_PRELOAD=''${LD_PRELOAD//"$preload"/}
      LD_PRELOAD=''${LD_PRELOAD#:}
      if [ -z "$LD_PRELOAD" ]; then unset LD_PRELOAD; fi
      unset NIX_REDIRECTS
      ${command}
    '';

  # Absolute paths the GUI expects, and what stands in for each on NixOS.
  redirects = {
    "/usr/bin/xdg-open" = shim "xdg-open" ''exec ${xdg-utils}/bin/xdg-open "$@"'';
    "/usr/bin/xrdb" = shim "xrdb" ''exec ${lib.getExe xrdb} "$@"'';
    "/usr/bin/gsettings" = shim "gsettings" ''exec ${lib.getBin glib}/bin/gsettings "$@"'';
    # The GUI restarts the daemon with "pkexec /bin/systemctl restart ...".
    "/usr/bin/pkexec" = shim "pkexec" ''
      if [ "$1" = /bin/systemctl ]; then
        shift
        set -- /run/current-system/sw/bin/systemctl "$@"
      fi
      exec /run/wrappers/bin/pkexec "$@"
    '';
    "/bin/bash" = lib.getExe bash;
    "/usr/share/pixmaps/" = "${placeholder "out"}/share/pixmaps/";
    "/usr/share/applications/expressvpn.desktop" =
      "${placeholder "out"}/share/applications/expressvpn.desktop";
  };

  # The GUI forces itself onto X11: main() opens with two unconditional calls,
  # qputenv("XDG_SESSION_TYPE", "X11") and qputenv("QT_QPA_PLATFORM", "xcb"),
  # before Qt starts. The vendor's "env XDG_SESSION_TYPE=X11" in the desktop
  # entry only repeats what the binary already does, and exporting
  # QT_QPA_PLATFORM from the wrapper is overwritten. Qt's -platform argument
  # outranks the variable, and the app logs options it does not know and
  # carries on, so the argument list is the only way to choose a backend.
  #
  # "wayland-egl", not "wayland": the payload has no
  # plugins/wayland-graphics-integration-client, so the generic plugin can only
  # draw through shared memory, and the UI is Qt Quick on OpenGL. ";xcb" falls
  # back to XWayland if the compositor will not talk.
  #
  # EXPRESSVPN_QT_PLATFORM picks the backend for one launch; set it empty to
  # leave the app on the xcb it chooses for itself.
  selectPlatform = ''
    if [ -n "''${EXPRESSVPN_QT_PLATFORM-}" ]; then
      set -- -platform "$EXPRESSVPN_QT_PLATFORM" "$@"
    elif [ -n "''${WAYLAND_DISPLAY-}" ]; then
      set -- -platform "wayland-egl;xcb" "$@"
    fi
  '';

  waylandArgs = lib.optionalString waylandSupport "--run ${lib.escapeShellArg selectPlatform}";

  # The backend is the vendor's own Qt plugins, so fail the build rather than
  # quietly falling back to XWayland if a release stops shipping them.
  checkWaylandPlugins = lib.optionalString waylandSupport ''
    for f in plugins/platforms/libqwayland-egl.so \
             plugins/wayland-shell-integration/libxdg-shell.so \
             lib/libQt6WaylandClient.so.6 \
             lib/libQt6WaylandEglClientHwIntegration.so.6; do
      if [ ! -e "$app/$f" ]; then
        echo "$f is missing; this release has no Wayland backend" >&2
        exit 1
      fi
    done
  '';
in
stdenv.mkDerivation {
  pname = "expressvpn";
  inherit (source) version;

  src = fetchurl {
    inherit (source) url hash;
  };

  nativeBuildInputs = [
    autoPatchelfHook
    makeWrapper
  ];

  buildInputs = [
    bash
    brotli
    dbus
    fontconfig
    freetype
    glib
    libcap_ng
    libdrm
    libglvnd
    libice
    libnl
    libsm
    libxau
    libxdmcp
    libxkbcommon
    stdenv.cc.cc.lib
    wayland
    zlib
  ];

  # The payload is a Makeself archive: a shell header, then a gzipped tarball.
  # Extract it directly instead of running the vendor's header script.
  unpackPhase = ''
    runHook preUnpack
    skip=$(head -n 100 "$src" | sed -n 's/^skip="\([0-9]\+\)"$/\1/p')
    if [ -z "$skip" ]; then
      echo "could not find the Makeself payload offset in $src" >&2
      exit 1
    fi
    tail -n "+$((skip + 1))" "$src" | tar -xz
    runHook postUnpack
  '';

  sourceRoot = ".";

  # The vendor ships QML and platform plugins for Qt modules it does not bundle
  # (virtual keyboard, eglfs, test helpers and similar). They are never loaded,
  # so their missing Qt libraries are not an error.
  autoPatchelfIgnoreMissingDeps = [ "libQt6*.so.6" ];

  # Libraries loaded by name at runtime: the daemon opens libnl, and Qt opens
  # the bundled OpenSSL from its TLS plugin.
  appendRunpaths = [
    "${placeholder "out"}${prefix}/lib"
    (lib.makeLibraryPath [ libnl ])
  ];

  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall

    app=$out${prefix}
    payload=${payloadDir}

    # Refuse to package a payload whose version differs from source.json.
    payloadVersion=$(head -n 1 "$payload/package.txt" | tr '+' '.')
    if [ "$payloadVersion" != "$version" ]; then
      echo "payload is version $payloadVersion, expected $version" >&2
      exit 1
    fi

    mkdir -p "$app"
    cp -r "$payload/expressvpnfiles/." "$app/"

    ${checkWaylandPlugins}

    # qt.conf sends Qt to ${prefix} for its plugins and QML modules, so the GUI
    # only starts when that directory already points at this very build. Run it
    # straight from the store, or while ${prefix} still links an older package,
    # and Qt finds no platform plugin at all: "This application failed to start
    # because no Qt platform plugin could be initialized". Relative paths in
    # qt.conf are taken from Prefix, and a relative Prefix from the directory
    # holding qt.conf, so point all three at this package's own files.
    substituteInPlace "$app/bin/qt.conf" \
      --replace-fail "[Paths]" $'[Paths]\nPrefix=..' \
      --replace-fail "Plugins=${prefix}/plugins" "Plugins=plugins" \
      --replace-fail "Libraries=${prefix}/lib" "Libraries=lib" \
      --replace-fail "Qml2Imports=${prefix}/qml" "Qml2Imports=qml"

    # OpenVPN runs this script with an empty environment, and the script uses
    # external commands before it sets PATH from its arguments. Elsewhere bash
    # falls back to a built-in PATH; bash from nixpkgs has none, so add the
    # directories the daemon's service provides.
    updown=$app/bin/openvpn-updown.sh
    if ! head -n 1 "$updown" | grep -q '^#!/bin/bash'; then
      echo "$updown is no longer a bash script; review the PATH fix" >&2
      exit 1
    fi
    sed -i '1a PATH="''${PATH:+$PATH:}/usr/bin:/bin"' "$updown"

    # The installer's helper scripts: keep the OpenGL error dialog, drop the
    # updater and uninstaller, which only make sense on a mutable system.
    install -m755 "$payload/installfiles/error-notice.sh" "$app/bin/error-notice.sh"
    substituteInPlace "$app/bin/error-notice.sh" \
      --replace-fail $'PATH="/usr/bin:/usr/sbin:/bin:/sbin"\n' ""

    install -Dm644 "$payload/installfiles/app-icon.png" \
      "$out/share/icons/hicolor/256x256/apps/expressvpn.png"
    install -Dm644 "$payload/installfiles/app-icon.png" \
      "$out/share/pixmaps/expressvpn.png"
    install -Dm644 "$app/share/LICENSE.txt" \
      "$out/share/licenses/expressvpn/LICENSE.txt"

    # Launch by name: the app copies this file into ~/.config/autostart, where
    # a store path would go stale after the next update.
    install -Dm644 "$payload/installfiles/expressvpn.desktop" \
      "$out/share/applications/expressvpn.desktop"
    substituteInPlace "$out/share/applications/expressvpn.desktop" \
      --replace-fail "${prefix}/bin/expressvpn-client" "expressvpn-client" \
      --replace-fail $'Path=${prefix}/bin/\n' ""

    # Browser extension helper manifests, in the directories browsers search.
    helper=$app/share/browser_helper_wrapper.sh
    for dir in etc/chromium/native-messaging-hosts etc/opt/chrome/native-messaging-hosts; do
      install -Dm644 "$app/share/chrome.com.expressvpn.helper.json" \
        "$out/$dir/com.expressvpn.helper.json"
      substituteInPlace "$out/$dir/com.expressvpn.helper.json" \
        --replace-fail REPLACE_PATH "$helper"
    done
    install -Dm644 "$app/share/firefox.com.expressvpn.helper.json" \
      "$out/lib/mozilla/native-messaging-hosts/com.expressvpn.helper.json"
    substituteInPlace "$out/lib/mozilla/native-messaging-hosts/com.expressvpn.helper.json" \
      --replace-fail REPLACE_PATH "$helper"

    mkdir -p "$out/bin" "$out/libexec/expressvpn"
    ln -s "$app/bin/expressvpnctl" "$out/bin/expressvpnctl"

    # The GUI opens links with whichever xdg-open is first on PATH, so the
    # stand-in goes there as well.
    ln -s ${redirects."/usr/bin/xdg-open"} "$out/libexec/expressvpn/xdg-open"
    makeWrapper "$app/bin/expressvpn-client" "$out/bin/expressvpn-client" \
      --prefix PATH : "$out/libexec/expressvpn" \
      --prefix LD_PRELOAD : "${redirectLib}" \
      --set NIX_REDIRECTS "${
        lib.concatStringsSep ":" (lib.mapAttrsToList (from: to: "${from}=${to}") redirects)
      }" \
      --set-default XLOCALEDIR "${libx11}/share/X11/locale" ${waylandArgs}

    runHook postInstall
  '';

  meta = {
    description = "ExpressVPN desktop app (GUI, CLI and daemon)";
    longDescription = ''
      The official ExpressVPN app for Linux: the graphical client, the
      `expressvpnctl` command-line tool and the background daemon.

      The app expects to be installed at /opt/expressvpn and needs its root
      daemon, so this package is only useful together with the NixOS module
      from the same repository.
    '';
    homepage = "https://www.expressvpn.com";
    downloadPage = "https://www.expressvpn.com/latest#linux";
    changelog = "https://www.expressvpn.com/support/release-notes/";
    license = lib.licenses.unfree;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "expressvpn-client";
  };
}
