# Santa Tap

Double-tap the notch on your MacBook and it starts snowing over whatever is on screen. A few seconds later Santa flies in from the top right, does a loop, and leaves through the bottom left.

There is no extra hardware. MacBooks have a gyroscope that Apple doesn't document, and a tap on the lid shows up in it clearly enough to detect.

I got the idea from a demo of a project called Sentient OS, which used the same sensors to turn the notch into a button.

## Requirements

- A MacBook with a notch and Apple silicon
- macOS 14 or later
- Xcode command line tools (`xcode-select --install`)

I have only run this on a MacBook Pro with an M5 Pro on macOS 26. Other models may have the sensor in a different place or not at all, so expect to recalibrate (see below) and don't be surprised if it does nothing.

## Setup

```sh
git clone https://github.com/Sujar-Henry/santa-tap.git
cd santa-tap
make
make run
```

The first time it runs, a small setup window opens. It checks that the motion sensor is there, gives you a place to practise the tap with two dots that light up as each tap registers, and ends on the settings.

After that it lives in the menu bar as a Santa icon. Double-tap the top edge of the lid, near the notch, with a fingertip. Two taps about a quarter of a second apart works well.

To see the animation without tapping anything:

```sh
make demo
```

### Running it as an app

```sh
make app
open "build/Santa Tap.app"
```

This builds a small app with no Dock icon. Move it to Applications, and turn on "Open Santa Tap when I log in" in its settings if you want it running all December.

The app is signed ad hoc, not notarized. If you build it yourself it opens normally. If you download a copy someone else built, macOS will block it until you allow it in Privacy & Security.

## Using it

A single tap draws one small gold ring from the notch, which is just there so you can tell the tap registered. A double tap draws three rings and starts the show: 20 seconds of snowfall, with Santa passing through 3 seconds in.

The overlay ignores the mouse and keyboard, so you can keep working underneath it. It is set up to show over full-screen apps too, though I haven't tested that much.

The menu bar icon has "Let it snow now", "Setup and Settings…" and Quit. Settings has two options: whether one tap or two starts the show, and whether the app opens at login. The login option only works in the app built with `make app`.

Options when running the binary directly:

| Flag | What it does |
| --- | --- |
| `--single` | Start the show on one tap |
| `--demo` | Play the show once and exit |
| `--replay file.csv` | Run a recording through the detector and print how many taps it finds in each step |

When run from a terminal it prints one line for every jolt it considered, which is useful when it misfires.

## How the tap detection works

The gyroscope reports about 800 samples a second. Only one axis matters here: rotation around the hinge line.

Tapping the notch pushes the lid backwards. The whole machine tips slightly one way, then the lid springs back and tips it the other way by at least as much. Pressing the trackpad, clicking, typing, or knocking on the desk pushes the base down instead, so the first movement goes in the opposite direction.

The detector waits for a quiet moment followed by a jolt, and looks at the first 25 milliseconds:

1. The first movement has to be negative and at least 1.0 in size.
2. The spring-back has to reach at least 70% of that.

Anything else is ignored. In the recording I calibrated on, that rule picked up 10 of 10 notch taps and none of the 32 jolts from trackpad taps, clicks, scrolling and typing.

As a second check, a jolt that lands within 0.35 seconds of a click or key press is thrown away, because a hand was clearly on the trackpad or keyboard. This uses `CGEventSource.secondsSinceLastEventType`, which doesn't need Accessibility or Input Monitoring permission.

Double taps are two accepted taps between 0.12 and 0.75 seconds apart.

## Calibrating for your Mac

The thresholds and even the sign of the first jolt may differ on another model. The repo includes the two tools I used to find them.

Record a labelled sample. This puts prompts on screen for about a minute and asks you to tap the notch, tap and click the trackpad, move the cursor, and type:

```sh
mkdir -p recordings
build/tap-recorder recordings/mine.csv
```

Then look at what each step produced:

```sh
python3 tools/analyze.py recordings/mine.csv
```

You want the notch step to look different from every other step. On my machine every notch tap starts negative with a first jolt around -3 and a spring-back around +4, and trackpad taps all start positive. If yours come out the other way round or at a different size, change the constants at the top of `TapDetector` in `src/santa-tap.swift`, rebuild, and check the result:

```sh
make
build/santa-tap --replay recordings/mine.csv
```

## Limitations

- The sensor interface is private. It needs no special permission today, but an OS update could remove access without notice, and an app using it can't go on the App Store.
- Light taps get missed. Replaying an early recording of six single taps, the current rule catches four.
- The trackpad comparison rests on a small sample. I'd expect the occasional false trigger that the recordings didn't cover.
- The show only appears on the built-in display.
- I haven't measured the battery cost of reading the gyroscope continuously.

## Layout

```
src/santa-tap.swift       the app: detector, snow, Santa
src/Info.plist            used by `make app`
tools/tap-recorder.swift  guided sensor recording
tools/analyze.py          per-step summary of a recording
```

Recordings and build output are ignored by git.

## License

MIT. See [LICENSE](LICENSE).
