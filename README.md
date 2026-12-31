# Latensia

A macOS app that measures the latency between a picture on the screen and its arrival in an RTSP stream.

Latensia shows a new numbered frame at every refresh of the screen. Point the source of your RTSP stream at that screen. The app receives the stream, reads the number in every frame and compares the time it arrived with the time it was displayed.

- **Latency** = arrival of the whole frame − display of its number. The result is the average of all measured frames.
- **Not included:** generating the picture, decoding the received frame, showing the received video.
- **Accuracy** of a single frame: one refresh of the screen, 16.7 ms at 60 Hz.

## Requirements

- macOS 14 or later
- An H.265 stream over RTSP
- To build: Xcode 27, mise (https://mise.jdx.dev) and direnv (https://direnv.net)
- For the disk image also: pipx (https://pipx.pypa.io) and a paid Apple Developer account

## Setup

```
cp .envrc-template .envrc     # then fill in the values
direnv allow
mise trust && mise install
```

`.envrc-template` explains each value. `NOTARY_PROFILE` is only needed for the disk image.

## Build

```
make open     # generates the Xcode project and opens it: press Run
make debug    # or builds the app from the command line
make dmg      # signed and notarized disk image in dist/
```

The Xcode project is generated from `project.yml` and not part of the repository. The version is in `Version.xcconfig`.

## Use

1. Put the **Generator** window on the screen that the camera sees. Full screen on a 60 Hz display works best.
2. Point the camera at it. The whole row of squares, with the square targets at both ends, must be visible and sharp.
3. In the **Statistics** window, best on a second display, enter the RTSP URL and choose UDP or TCP. Write special characters in the password as `%XX`, for example `@` as `%40`. The URL is not saved.
4. Press **Start**. **Latency avg** shows the average so far.
5. Press **Stop**. The list shows every frame, and **Save Report** writes it as a CSV file to Downloads.

The **space bar** also starts and stops, for example when the Generator window fills your only screen. Enter the RTSP URL before you go to full screen.

The generator stops by itself when a frame is displayed too late, and the status box shows the reason. Other apps that use the graphics processor can cause this: close them while measuring.

## Log

Off by default. To turn it on, set `LATENSIA_LOG=on` in `.envrc`, run `direnv allow` and `make`, and build the app again. It writes to `~/Library/Logs/Latensia/latensia.log`.

## Command line tools

```
make rtsp-test URL='rtsp://user:password@host/path' ARGS="--seconds 30 --save build/video.h265"
make read-test FILE=build/video.h265
```

`rtsp-test` receives a stream without the app and can record it. It uses UDP; add `--tcp` for TCP. `read-test` reads the frame numbers from such a recording and measures the speed.

## License

MIT, see `LICENSE`.
