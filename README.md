# Ambitone

A free, open-source, system-wide equalizer for macOS, built for sound quality first.

Ambitone sits in the menu bar and processes everything your Mac plays: music, video, games, calls. It covers features that other Mac equalizers keep behind a paywall (parametric "expert" EQ, a 31-band graphic EQ, a per-app volume mixer, spatial audio with head tracking, headphone crossfeed, a spectrum analyzer, and software volume for HDMI/DisplayPort outputs). It runs a 64-bit floating-point signal path at whatever sample rate your hardware supports.

It installs **no audio driver**. Ambitone uses Core Audio process taps to pick up what apps play to your output device, processes it, and sends it to the real device. Quitting Ambitone restores normal playback right away.

## Features

### Equalizer
- **Four modes:** Basic (bass / mids / treble), 10-band graphic, 31-band ISO graphic, and Parametric.
- **Parametric EQ** with up to 64 bands. Filter types: bell, low/high shelf, low/high-pass, band-pass, notch and all-pass. Each band can target L+R, left only or right only.
- **Low/high-pass slopes** from 6 to 48 dB/oct (orders 1–8, Butterworth).
- **Graphic EQs that do what the sliders say.** Neighbouring bell filters normally add up and overshoot. Ambitone solves the band gains by least squares against the real filter responses (Välimäki & Liski's "accurate graphic EQ"), so the measured curve lands on the slider positions.
- **Interactive response graph:** drag a band to set frequency and gain. Scroll or ⌥-drag changes Q, and ⇧ gives fine control. A live spectrum analyzer (input, output or both) draws behind the curve.
- **Auto pre-amp** pulls the level down by exactly the curve's largest boost, so boosts never clip.
- **Presets:** 18 built-in curves, unlimited user presets, and a separate EQ remembered for each output device.
- **Headphone correction:** a built-in browser for the [AutoEQ](https://github.com/jaakkopasanen/AutoEq) database (thousands of measured headphones and IEMs) applies a correction in one click.
- **Equalizer APO import/export:** reads the `ParametricEQ.txt` / `GraphicEQ.txt` files that AutoEQ, Squiglink and REW export, by file or pasted text. Exports your current curve in the same format.

### Spatial audio
- **3D audio for any headphones.** Your music plays from two virtual speakers in a simulated room around you instead of inside your head. Each speaker-to-ear path uses the Brown & Duda structural model of a spherical head: interaural time difference (Woodworth), a head-shadow filter and five pinna echoes that carry height cues.
- **Room simulation:** six first-order wall reflections per speaker from a shoebox room (image-source method) plus a diffuse 8-line feedback-delay-network reverb with frequency-dependent decay. Set the room size, how much of it you hear and how soft its walls are.
- **Place the speakers** by angle (0–90°), distance (0.3–20 m) and height, with sliders or by dragging them in a live 3D view of the room that shows the direct sound and every reflection path.
- **Head tracking** keeps the speakers fixed in space when you turn your head. Recenter at any time; auto-recenter follows you when you turn your chair and removes sensor drift. Supported headphones:
  - **Apple and Beats:** AirPods Pro, AirPods Max, AirPods (3rd generation and later) and Beats headphones with motion sensors.
  - **Sony:** WH-1000XM5, WH-1000XM6, WF-1000XM5, WF-1000XM6, ULT WEAR (WH-ULT900N) and LinkBuds S (WF-LS900N). LinkBuds Open, LinkBuds Fit and the original LinkBuds may work too. The WH-1000XM4 has no head tracker Ambitone can read. Update the headphones' firmware with Sony's Sound Connect app first.
  - Any other headset that implements Android's standard head-tracker sensor over Bluetooth.
- **Speakers mode** adds just the room (reflections and reverb) to real speakers, without binaural processing.
- Presets: Studio, Living Room, Cinema, Concert Hall, Cathedral and Dry. Delays glide sample by sample, so moving the speakers or your head never clicks.

### Stereo and channels
- **Crossfeed** for headphones (Bauer-style, after BS2B) with Default, Chu Moy, Jan Meier and Subtle presets, or your own cutoff and feed level. Spatial audio replaces it, so turning one on turns the other off.
- Stereo **width** (0 = mono, 1 = normal, 2 = extra wide), **balance**, **mono**, **swap left/right**, and per-channel **polarity invert**.

### Output
- **Boost** up to +24 dB, with a transparent look-ahead **brickwall limiter** (adjustable ceiling and release) so boosted audio never clips.
- **Software volume**, which gives HDMI, DisplayPort and other outputs without hardware volume a working volume control.
- **Bypass (⌘B)** for instant A/B comparison. It crossfades to the untouched signal, and once settled the output is bit-identical to the input.

### App mixer
- **Per-app volume** from 0–200%, plus per-app mute, for every app that's playing sound. Helper processes (browser tabs, Electron helpers) are grouped under their parent app.

### Safe device switching
- **Nothing blasts unexpectedly.** When headphones, a DAC or a Bluetooth device connects, Ambitone asks before sound moves there. If macOS has already switched, every app is paused until you answer.
- The prompt also sets the **starting volume**, which is never louder than the device's current level or your safe level (35% by default).
- **Unplugging is safe too.** If the device you're playing on disconnects, audio pauses instead of falling back to the laptop speakers at full volume. Reconnect it and playback resumes there; or choose *Play on …* or *Stay Silent*.
- Mark devices you trust to switch without asking, or switch automatically at a safe volume, or leave it all to macOS (Audio Device → Device Switching).
- Every change of output device is click-free: apps are held silent while the engine moves, then the new device fades in over 300 ms.

### Device
- Pick any output device (it becomes the macOS output, so every app follows) or follow the system default.
- Set the device **sample rate** (up to whatever it supports, e.g. 192 kHz or 384 kHz) and **bit depth / physical format**, or jump straight to the highest rate.
- Choose the I/O buffer size and see the processing latency and DSP load.

## Sound quality

- **64-bit (double precision) processing** from end to end. Biquads run in transposed direct form II.
- **Analog-matched filter design** (after Vicanek, *Matched Second Order Digital Filters*, 2016) by default. Ordinary bilinear (RBJ cookbook) filters "cramp" near Nyquist, so a treble bell or shelf at 10–16 kHz comes out narrower and lower than designed. Matched filters keep the shape of the analog prototype all the way up. Bilinear filters are still available in Settings, for curves tuned in Equalizer APO.
- **Works at any sample rate.** Filters are redesigned for the device's actual rate, and nothing is resampled inside Ambitone.
- **No zipper noise or clicks:** parameter changes are smoothed every 32 samples. Changes to the filter structure (adding or removing bands, changing types) crossfade between two filter chains over 30 ms.
- **Bit-exact when flat or bypassed:** a flat curve passes audio through unchanged. The tests check this sample for sample.
- **Limiter** with 1.5 ms look-ahead and a sliding-minimum gain computer. Its latency is constant, and peaks never exceed the ceiling (also tested).
- **Real-time safe audio thread:** no locks, allocations or Objective-C/Swift runtime calls in the callback. Parameters arrive through a lock-free triple buffer, and denormals are flushed to zero.

## Requirements

- macOS 26 or later (Apple silicon or Intel). The interface uses Liquid Glass.
- Xcode 26 or later (or the matching Command Line Tools) to build

## Build and run

```bash
git clone <this repository> Ambitone
```

```bash
cd Ambitone
```

```bash
scripts/build-app.sh
```

```bash
open build/Ambitone.app
```

`UNIVERSAL=1 scripts/build-app.sh` builds a universal (arm64 + x86_64) app. Copy `build/Ambitone.app` to `/Applications` to keep it.

The script signs the app ad hoc by default. To sign with your own certificate, set `SIGN_IDENTITY="Developer ID Application: …"`.

> If you have a non-Xcode Swift toolchain on your `PATH` (e.g. swiftly), use `xcrun swift …` for manual builds. The build script already does this.

### Permission

The first time Ambitone starts, macOS asks to allow **System Audio Recording** for it. Ambitone needs this to read what apps play. Audio is processed on your Mac and never stored or sent anywhere. If you declined, turn it on in **System Settings → Privacy & Security → Screen & System Audio Recording** (the in-app banner links there).

Head tracking asks once for **Motion & Fitness** access, the first time you use Spatial Audio with head tracking on. Motion data stays on your Mac.

Sony headphones send head motion as a Bluetooth input device, which macOS guards with **Input Monitoring**. Ambitone asks for it the first time it finds Sony headphones with head tracking on. Despite the name, Ambitone only reads the headphones' motion sensor, never your keyboard. After allowing it in **System Settings → Privacy & Security → Input Monitoring**, quit and reopen Ambitone.

### Using it alongside other audio tools

Ambitone processes audio on its way to the output device you pick. If another equalizer with a virtual audio driver (eqMac, Boom, SoundSource…) is also active, the two stack. For a clean signal path, quit the other tool and set your Mac's output back to the real device.

## Usage tips

- **Menu bar icon:** a quick panel with power, bypass, presets, mode, effects, output device and levels. Open the full window from there. The icon changes to a crossed-out speaker while audio is paused for a device decision.
- **⌘⇧E** turns Ambitone on or off. **⌘B** toggles bypass.
- **Spatial Audio view:** drag a speaker to move both (they stay symmetric), drag empty space to look around, and double-click to reset the view.
- **Parametric graph:** double-click empty space to add a band, drag a handle to move it, scroll over it (or ⌥-drag) to change Q, double-click a handle to reset its gain, and right-click for type, channel, enable and delete. Double-clicking any slider resets it.
- **Diagnostics:** `open build/Ambitone.app --args --diagnostics` logs levels, DSP load, status and the output guard state once a second. Watch them with:

```bash
log stream --predicate 'subsystem == "io.github.Ambitone.Ambitone"'
```

## Architecture

```
Sources/
  AmbitoneCore/     C11 DSP engine. Real-time safe, no dependencies.
    oeq_filters.c   Matched + bilinear biquad design, Butterworth cascades, response evaluation
    oeq_engine.c    Processing chain, parameter smoothing, crossfades, crossfeed, limiter,
                    meters, analyzer ring, Core Audio IOProc
    oeq_spatial.c   3D audio: spherical-head binaural paths, image-source reflections, FDN reverb
  AmbitoneKit/      Swift library: Core Audio (devices, process taps, private aggregate device,
                  permission), models, graphic-EQ solver, Equalizer APO / AutoEQ, spectrum analyzer
  Ambitone/         SwiftUI app (Liquid Glass): menu bar extra, main window, device-switch prompt,
                  app state, output guard, head tracking (Core Motion, Sony HID) and persistence
Tests/            DSP accuracy, bit-exactness, limiter, click-free changes, spatial cues,
                  parsers, solver
```

**Signal path.** Ambitone creates a process tap on the selected output device's stream. The tap includes every process except Ambitone itself and the apps you've given individual mixer volumes. It is set to *muted when tapped*, so the original sound doesn't also reach the speakers. Each app with its own mixer volume gets a separate tap. Ambitone then builds a private aggregate device: the output device is its clock and main sub-device, and the taps are its inputs. A single C IOProc mixes the taps, runs the chain, and writes straight to the device's output channels. On multichannel devices it processes the system's preferred stereo pair and passes the other channels through.

**Responsiveness.** Building and tearing down taps and aggregate devices takes Core Audio up to a second, so it never runs on the main thread. Start/restart requests go to a serial engine queue, are coalesced, and stale results are dropped. Meters and the analyzer live in their own observable object, so their 30 Hz updates only redraw the meters, not the controls you're clicking.

**Output guard.** To pause audio, Ambitone adds a second, global process tap with `muteBehavior = .muted` that covers every app except itself, and holds its own output silent with a ramped gain in the C engine. The tap belongs to the Ambitone process, so if Ambitone quits or crashes, the pause ends with it, and it can never leave your Mac permanently silent. A transition timeout guarantees the same if a device switch fails.

**Head tracking.** Apple and Beats headphones report motion through Core Motion. Sony headphones expose Android's head-tracker sensor as a Bluetooth HID device, so Ambitone reads them directly with IOKit: it finds the sensor by its `#AndroidHeadTracker#` description (not by model name), switches it to full power and all events at a 10–20 ms interval through feature reports, and decodes the rotation vector, angular velocity and reset counter from each input report. Either way, motion arrives on a background thread and goes straight to the engine through atomics, never through the main thread. The renderer counter-rotates the scene by the head's yaw, pitch and roll, and glides every delay and gain to its new value, so head movement stays smooth even though the sensors report only about 25 times a second.

**Processing chain:** input meters/analyzer → pre-amp + stereo matrix (balance, width, mono, swap, polarity) → spatial audio or crossfeed → EQ → output gain/boost/volume → limiter → bypass crossfade → output meters/analyzer. The EQ comes after spatial audio, so a headphone correction still applies to exactly what reaches your ears.

Run the tests with:

```bash
xcrun swift test
```

## Not (yet) included

- Hosting third-party Audio Unit plug-ins
- Equalizing microphone or other input devices
- Multichannel (surround) EQ. Channels beyond the stereo pair pass through unprocessed.

Contributions are welcome.

## Credits

- Martin Vicanek, *Matched Second Order Digital Filters* (2016), for the analog-matched biquad designs
- Robert Bristow-Johnson, *Audio EQ Cookbook*, for the bilinear designs
- Vesa Välimäki and Juho Liski, *Accurate Cascade Graphic Equalizer* (IEEE SPL, 2017)
- Boris Mikhaylov, bs2b, for the crossfeed design
- C. Phillip Brown and Richard O. Duda, *A Structural Model for Binaural Sound Synthesis* (IEEE Trans. Speech and Audio Processing, 1998), for the head and pinna model
- Jont Allen and David Berkley, *Image Method for Efficiently Simulating Small-Room Acoustics* (JASA, 1979), and Jean-Marc Jot, feedback delay networks, for the room model
- Nicholas Slattery and contributors, [sony-head-tracker](https://github.com/NicholasSlattery/sony-head-tracker) (MIT), for the Sony head-tracker protocol handling, which Ambitone reimplements in Swift
- Jaakko Pasanen and contributors, [AutoEQ](https://github.com/jaakkopasanen/AutoEq), for headphone measurements and corrections
- Jonas Thedering, Equalizer APO, for the de-facto standard EQ text format

## License

MIT. See [LICENSE](LICENSE).
