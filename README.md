# fan

Fan control for your Mac, from the terminal. Smart speeds the fans up sooner than macOS as your Mac heats up, and Max runs them at full speed. When you stop, macOS takes over again.

![The fan screen: Smart is switched on, both fans climb from about 10% to 99%, and the CPU cools from 87° to 75°](assets/fan-demo.gif)

<sub>Demo with simulated readings, sped up about 2×. Also as a [video](assets/fan-demo.mp4).</sub>

> **Experimental.** Changing fan speeds works only on Macs with an **M1 Pro**, and has been tested on one 16-inch MacBook Pro running macOS 27. On other Macs, `fan` refuses to change the fans; `status` and `sensors` may still work.

## Install

With [Homebrew](https://brew.sh), on an Apple silicon Mac with macOS 13 or later:

```sh
brew install delowardev/tap/fan
```

It builds on your Mac, so you need Apple's developer tools (`xcode-select --install`).

Homebrew may ask whether you trust `fan`, because it isn't in Homebrew's own catalog.

To update later:

```sh
brew update
brew upgrade fan
```

Or build it yourself:

```sh
git clone https://github.com/delowardev/mac-fan-control.git
cd mac-fan-control
swift build -c release
sudo install -m 755 .build/release/fan /usr/local/bin/fan
```

## Uninstall

Give control back to macOS first. Removing `fan` doesn't do that for you:

```sh
sudo fan auto
brew uninstall fan
rm -r ~/.config/fan    # optional: deletes your settings
```

## Use

Run `fan` on its own for a live screen with fan speeds, temperatures and three modes:

```text
Mode   Manual · Smart

Fan 1  ██████████████░░░░░░  70%   3457 RPM  (1499–4296)
Fan 2  ██████████████░░░░░░  70%   3771 RPM  (1499–4744)

CPU 74°   GPU 62°   SSD 33°   Battery 34°

    Auto   macOS controls the fans
› ● Smart  now at 70%
    Max    full speed

Timer  59:12  then back to auto
```

- **Auto** leaves everything to macOS.
- **Smart** follows the CPU or GPU, whichever is hotter. It starts at 60° with 30%, rises to 60% at 70° and 85% at 80°, and reaches full speed at 85°. It speeds up within seconds. Once things cool down it holds its speed for 2 minutes, then slows down over about a minute. Below 60° macOS keeps the fans. It runs for 1 hour unless you change the timer.
- **Max** is full speed, for 30 minutes unless you change the timer.

`●` marks what the fans are doing now. Enter applies the chosen mode, ←/→ changes its timer, and `?` lists the other shortcuts. `q` cancels a run. A text fan spins beside the readings, faster as your fans speed up; `f` hides it. You don't need `sudo` to open it; it asks for your password when you change the fans.

Or use the commands directly:

```sh
fan status                       # fan speeds and key temperatures
fan sensors                      # temperatures by group; --all for every sensor

sudo fan smart                   # follow the temperature for 1 hour
sudo fan smart --for none        # until you press Ctrl-C
sudo fan max --for 15m           # full speed, then back to auto
sudo fan set 60% --for 1h        # one-off speed
sudo fan set 3500 --fan 1        # one fan, exact RPM
sudo fan auto                    # give control back to macOS
```

`status` and `sensors` take `--watch` to keep updating. Set `NO_COLOR=1` to turn color off.

Percentages cover each fan's own range, so 0% is its minimum speed, not off. On auto, macOS may turn the fans off completely when the Mac is cool.

## Before you use it

macOS has no public way to control fans. `fan` uses undocumented controls that any macOS update could change. Use it at your own risk.

- **Keep the terminal open during a run.** The fans go back to auto when time is up, you press Ctrl-C (or `q` on the live screen), or you close the window.
- **A fixed speed with a timer switches to full speed if the CPU stays at 95° or more** for about 10 seconds. The fans stay there until time is up, then go back to auto. This has been tested in simulation only.
- **A fixed speed without a timer has no overheating check.** It stays until you run `sudo fan auto`. This applies to `fan set` without `--for`, and to `fan max --for none`.
- **Smart's temperatures are a starting point.** While it holds a speed, macOS can't raise it, although Smart itself reaches full speed at 85°.
- **If `fan` crashes or is force-quit, the fans can stay at a fixed speed.** Run `sudo fan auto` to fix that.
- **Quit other fan control apps first**, or they may override each other.
- **Sensor groups are a best guess**, because Apple doesn't document sensor names.
- **Changing the fans needs `sudo`.** Keep `fan` in a folder that only an administrator can change, such as `/usr/local/bin` when you build it yourself. Homebrew's folder can usually be changed without a password, so another program running as you could replace `fan` before you run it with `sudo`.

## License

[MIT](LICENSE)
