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
    mkdir $out/more
    song "more/four.opus" 880 "Fourth Song" Opera
    song "more/five.m4a" 990 "Fifth Song" Apple
    ffmpeg -v error -f lavfi -i color=c=red:s=300x300 -frames:v 1 $out/more/cover.png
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
      programs.luister.colors.accent = "#00ff00";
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
    import json
    from typing import Any

    session = "XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus WAYLAND_DISPLAY=wayland-1"

    def alice(command):
        return f"su - alice -c '{session} {command}'"

    # What the bar of oblong says.
    def bar(text):
        said = alice("oblong state") + """ | jq -r '.panels[] | select(.panel == "bar") | .contents[].text' """
        machine.wait_until_succeeds(f"{said} | grep -Fx -- '{text}'", timeout=120)

    def status(text):
        machine.wait_until_succeeds(alice("playerctl -p luister status") + f" | grep -x {text}", timeout=60)

    def windows(app, n):
        count = f""" | jq -e '[.windows[] | select(.app_id == "{app}")] | length == {n}'"""
        machine.wait_until_succeeds(alice("uwc msg state") + count, timeout=60)

    def uwc():
        return json.loads(machine.succeed(alice("uwc msg state")))

    # Clicks at a place in the window of luister. (The mouse of the machine is one that knows places: 0 to 32767.)
    def click(x, y):
        state = uwc()
        box = next(w for w in state["windows"] if w["app_id"] == "luister")
        screen = state["monitors"][0]
        view = screen["viewport"]
        to = {axis: (box[axis] + place - view[axis]) * view["zoom"] for axis, place in [("x", x), ("y", y)]}
        events: Any = [
            {"type": "abs", "data": {"axis": axis, "value": round(to[axis] / screen[size] * 32767)}}
            for axis, size in [("x", "width"), ("y", "height")]
        ]
        assert machine.qmp_client is not None
        machine.qmp_client.send("input-send-event", {"events": events})
        for _ in range(30):
            cursor = uwc()["cursor"]
            if all(abs(cursor[axis] - to[axis]) < 3 for axis in "xy"):
                break
            machine.sleep(1)
        else:
            raise Exception(f"the mouse is not at {to}")
        machine.send_monitor_command("mouse_button 1")
        machine.send_monitor_command("mouse_button 0")

    def press(key):
        machine.sleep(1)
        machine.send_key(key)

    machine.wait_for_file("/run/user/1000/uwc-wayland-1.sock")
    machine.wait_until_succeeds(alice("uwc msg state") + " | jq -e '.config_error == null'", timeout=120)
    machine.wait_until_succeeds(alice("oblong state") + " | jq -e '.config_error == null'", timeout=120)
    machine.wait_until_succeeds(alice("pactl info"), timeout=120)

    # It is what opens music.
    for kind in ["audio/flac", "audio/mpeg", "audio/x-wav", "audio/ogg", "audio/mp4", "audio/x-m4b", "audio/x-opus+ogg"]:
        machine.succeed(alice(f"xdg-mime query default {kind}") + " | grep -x luister.desktop")
    machine.succeed("cp -r ${music} /home/alice/music && chown -R alice /home/alice/music")
    machine.succeed(alice("systemd-run --user --collect xdg-open \"/home/alice/music/1 one.flac\""))

    # In a window, with sound, and the bar says what plays.
    status("Playing")
    bar("Somebody - First Song")
    windows("luister", 1)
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

    # The mouse: the button that plays, and the first song.
    click(70, 122)
    status("Playing")
    click(200, 168)
    bar("Somebody - First Song")
    machine.screenshot("window")

    # Another song opens in the same window, with its cover.
    machine.succeed(alice("systemd-run --user --collect xdg-open /home/alice/music/more/four.opus"))
    bar("Opera - Fourth Song")
    windows("luister", 1)
    machine.succeed(alice("playerctl -p luister metadata mpris:artUrl") + " | grep -x file:///home/alice/music/more/cover.png")
    press("slash")
    for key in "fif":
        press(key)
    machine.sleep(1)
    machine.screenshot("search")
    press("ret")
    bar("Apple - Fifth Song")
    status("Playing")
    press("q")
    machine.wait_until_fails("pgrep -x luister", timeout=60)
    windows("luister", 0)
    machine.wait_until_fails(alice("playerctl -p luister status"), timeout=60)

    # It remembers.
    machine.succeed(alice("systemd-run --user --collect luister --window"))
    status("Paused")
    machine.succeed(alice("playerctl -p luister metadata title") + " | grep -x \"Fifth Song\"")
    press("q")
    windows("luister", 0)

    # And in a terminal.
    machine.succeed(alice("systemd-run --user --collect foot luister \"/home/alice/music/2 two.mp3\""))
    status("Playing")
    bar("Another - Second Song")
    windows("foot", 1)
    press("j")
    bar("3 plain")
    machine.sleep(3)
    machine.screenshot("terminal")
    press("q")
    windows("foot", 0)
  '';
}
