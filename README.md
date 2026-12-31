# fan

Fan control for your Mac, from the terminal. See temperatures, save presets, and run the fans at a set speed for a while before macOS takes over again.

> **Experimental.** Changing fan speeds works only on Macs with an **M1 Pro**, and has been tested on one 16-inch MacBook Pro running macOS 27. On other Macs, `fan` refuses to change the fans; `status` and `sensors` may still work.

## Install

Build it yourself, with macOS 13 or later and Apple's developer tools:

```sh
git clone https://github.com/delowardev/mac-fan-control.git
cd mac-fan-control
swift build -c release
sudo install -m 755 .build/release/fan /usr/local/bin/fan
```

A Homebrew install is planned.

## Use

Run `fan` on its own for a live screen with fan speeds, temperatures and your presets:

```text
Mode   Manual · balanced

Fan 1  ██████████░░░░░░░░░░  50%   2898 RPM  (1499–4296)
Fan 2  ██████████░░░░░░░░░░  50%   3122 RPM  (1499–4744)

CPU 74°   GPU 62°   SSD 33°   Battery 34°

    Auto      macOS controls the fans
    quiet      25%
› ● balanced   50%
    cool       75%
    max       100%

Timer  ‹ 30m ›  then back to auto
```

`●` marks what the fans are doing now. Enter applies the chosen line with the timer shown, ←/→ changes the timer, and `?` lists the other shortcuts. You don't need `sudo` to open it; it asks for your password when you change the fans.

Or use the commands directly:

```sh
fan status                       # fan speeds and key temperatures
fan sensors                      # temperatures by group; --all for every sensor

fan preset list                  # starts with quiet, balanced, cool and max
fan preset add game 60%          # create or change a preset
fan preset delete game

sudo fan use cool --for 30m      # run a preset, then go back to auto
sudo fan set 60% --for 1h        # one-off speed
sudo fan set 3500 --fan 1        # one fan, exact RPM
sudo fan auto                    # give control back to macOS
```

`status` and `sensors` take `--watch` to keep updating. Set `NO_COLOR=1` to turn color off.

Percentages cover each fan's own range, so 0% is its minimum speed, not off. On auto, macOS may turn the fans off completely when the Mac is cool.

## Before you use it

macOS has no public way to control fans. `fan` uses undocumented controls that any macOS update could change. Use it at your own risk.

- **Keep the terminal open during a timed run.** The fans go back to auto when time is up or you press Ctrl-C.
- **Timed runs switch to full speed if the CPU stays at 95° or more** for about 10 seconds. They stay there until time is up, then go back to auto.
- **Without `--for`, there is no overheating check.** The speed stays until you run `sudo fan auto`.
- **If `fan` crashes or is force-quit, the fans can stay at a fixed speed.** Run `sudo fan auto` to fix that.
- **Quit other fan control apps first**, or they may override each other.
- **Sensor groups are a best guess**, because Apple doesn't document sensor names.
- **Changing the fans needs `sudo`.** Keep `fan` in a folder that only an administrator can change, such as `/usr/local/bin` with the commands above. Otherwise another program could replace it before you run it with `sudo`.

Presets are stored in `~/.config/fan/presets.json`.

## License

[MIT](LICENSE)
