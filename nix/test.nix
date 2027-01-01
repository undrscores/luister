# A virtual machine with NixOS, uwc, oblong and luister, which somebody logs in to.
#     nix build .#checks.x86_64-linux.session -L
{
  testers,
  runCommand,
  ffmpeg-headless,
  modules,
}:
let
  music = runCommand "luister-music" { nativeBuildInputs = [ ffmpeg-headless ]; } ''
    mkdir $out
    song() {
      ffmpeg -v error -f lavfi -i "sine=f=$2:d=600:r=44100" -ac 2 -metadata title="$3" -metadata artist="$4" "$out/$1"
    }
    song "1 one.flac" 440 "First Song" Somebody
    song "2 two.mp3" 550 "Second Song" Another
    song "10 ten.ogg" 660 "Third Song" Somebody
    song "3 plain.wav" 770 "" ""
  '';
in
testers.runNixOSTest {
  name = "luister";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = modules;
      programs.uwc.enable = true;
      programs.oblong.enable = true;
      programs.oblong.config = ''bar { left "tags"; right "media"; }'';
      programs.oblong.recorder = null; # (Not for this: less to fetch.)
      programs.oblong.textReader = null;
      programs.luister.enable = true;
      services.pipewire = {
        enable = true;
        pulse.enable = true;
      };
      users.users.alice = {
        isNormalUser = true;
        password = "secret";
      };
      services.displayManager = {
        defaultSession = "uwc";
        autoLogin = {
          enable = true;
          user = "alice";
        };
        sddm = {
          enable = true;
          wayland.enable = true;
        };
      };
      # (oblong's list of the keys shows by itself the first time, and takes the keyboard.)
      systemd.tmpfiles.settings.keys-shown =
        let
          mine = {
            user = "alice";
            group = "users";
          };
        in
        {
          "/home/alice/.local".d = mine;
          "/home/alice/.local/state".d = mine;
          "/home/alice/.local/state/oblong".d = mine;
          "/home/alice/.local/state/oblong/keys-shown".f = mine;
        };
      environment.systemPackages = [
        pkgs.jq
        pkgs.playerctl
        pkgs.pulseaudio # pactl
        pkgs.xdg-utils
      ];
      virtualisation = {
        memorySize = 2048;
        qemu.options = [ "-vga none -device virtio-gpu-pci" ];
      };
    };

  testScript = ''
    session = "XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus WAYLAND_DISPLAY=wayland-1"

    def alice(command):
        return f"su - alice -c '{session} {command}'"

    # What the bar of oblong says.
    def bar(text):
        said = alice("oblong state") + """ | jq -r '.panels[] | select(.panel == "bar") | .contents[].text' """
        machine.wait_until_succeeds(f"{said} | grep -Fx -- '{text}'", timeout=120)

    def status(text):
        machine.wait_until_succeeds(alice("playerctl -p luister status") + f" | grep -x {text}", timeout=60)

    def press(key):
        machine.sleep(1)
        machine.send_key(key)

    machine.wait_for_file("/run/user/1000/uwc-wayland-1.sock")
    machine.wait_until_succeeds(alice("uwc msg state") + " | jq -e '.config_error == null'", timeout=120)
    machine.wait_until_succeeds(alice("oblong state") + " | jq -e '.config_error == null'", timeout=120)
    machine.wait_until_succeeds(alice("pactl info"), timeout=120)

    # It is what opens music.
    for kind in ["audio/flac", "audio/mpeg", "audio/x-wav", "audio/ogg"]:
        machine.succeed(alice(f"xdg-mime query default {kind}") + " | grep -x luister.desktop")
    machine.succeed("cp -r ${music} /home/alice/music && chown -R alice /home/alice/music")
    machine.succeed(alice("systemd-run --user --collect xdg-open \"/home/alice/music/1 one.flac\""))

    # In a terminal, with sound, and the bar says what plays.
    status("Playing")
    bar("Somebody - First Song")
    windows = alice("uwc msg state") + """ | jq -e '[.. | objects | select(.app_id? == "foot")] | length == """
    machine.wait_until_succeeds(windows + "1'", timeout=60)
    machine.wait_until_succeeds(alice("pactl list sink-inputs") + " | grep -q 44100Hz", timeout=60)

    # The bar gives orders, and so do keys.
    machine.succeed(alice("oblong media toggle"))
    status("Paused")
    machine.succeed(alice("oblong media play"))
    status("Playing")
    machine.succeed(alice("oblong media next"))
    bar("Another - Second Song")
    press("j")
    bar("3 plain")
    press("j")
    bar("Somebody - Third Song")
    # And it goes on: an .ogg once stopped at its begin, now and then.
    for _ in range(4):
        machine.sleep(4)
        status("Playing")
        press("k")
        bar("3 plain")
        press("j")
        bar("Somebody - Third Song")
    machine.sleep(4)
    status("Playing")
    machine.screenshot("playing")
    press("spc")
    status("Paused")

    press("q")
    machine.wait_until_fails("pgrep -x luister", timeout=60)
    machine.wait_until_succeeds(windows + "0'", timeout=60)
    machine.wait_until_fails(alice("playerctl -p luister status"), timeout=60)
  '';
}
