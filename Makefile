# Latensia
#
#   make        generate Latensia.xcodeproj from project.yml (same as `make gen`)
#   make open   generate, then open the project in Xcode
#   make debug  generate, then build the Debug app
#   make trace  record what macOS, the GPU and the display do while Latensia runs; stop with Ctrl+C
#   make rtsp-test  receive the camera's stream without the app and print when its frames arrive
#   make read-test  read the frame numbers from a recorded video and measure the speed
#   make dmg    Developer ID signed, notarized and stapled dist/Latensia-<version>-<build>.dmg
#
# Needs DEVELOPMENT_TEAM and PROJECT_IDENTIFIER in the environment (.envrc via direnv — see
# .envrc-template). `make dmg` also needs NOTARY_PROFILE and the "Developer ID Application" certificate
# in the keychain.

.PHONY: gen open debug trace rtsp-test read-test dmg check-env

# on: the app writes a log file.
export LATENSIA_LOG ?= off

gen: check-env
	mise exec -- xcodegen generate --spec project.yml

open: gen
	open Latensia.xcodeproj

debug: gen
	xcodebuild -project Latensia.xcodeproj -scheme Latensia \
		-configuration Debug -destination 'platform=macOS' build

# Start it after pressing Start in the app. When the generator stops on a late frame, press Ctrl+C
# within 20 seconds: only the last 20 seconds are kept. All processes are recorded, because the
# frame is late outside the app. Ends by itself after 10 minutes.
trace:
	@mkdir -p traces
	xcrun xctrace record --template 'Metal System Trace' --all-processes \
		--window 20s --time-limit 10m --output "traces/latensia-$$(date +%Y%m%d-%H%M%S).trace"

# make rtsp-test URL='rtsp://user:password@host/path' ARGS="--seconds 30 --save build/video.h265"
# The video comes over UDP; add --tcp to ARGS for TCP.
rtsp-test:
	@mkdir -p build
	xcrun swiftc -O -swift-version 6 -parse-as-library -target arm64-apple-macos14.0 \
		src/Receiver/RT*.swift src/Receiver/H265Depacketizer.swift tools/rtsp-test/RTSPTest.swift -o build/rtsp-test
	@./build/rtsp-test '$(URL)' $(ARGS)

# make read-test FILE=build/video.h265
FILE ?= build/video.h265
read-test:
	@mkdir -p build
	xcrun swiftc -O -swift-version 6 -parse-as-library -target arm64-apple-macos14.0 \
		src/Receiver/VideoDecoder.swift src/Receiver/CodeReader.swift src/Receiver/H265Depacketizer.swift \
		src/Receiver/RTSPAddress.swift src/Generator/FrameCode.swift src/Generator/FrameLayout.swift \
		tools/read-test/*.swift -o build/read-test
	@./build/read-test '$(FILE)'

dmg: gen
	dmg="$$(./Distribution/build-dmg.sh)" && \
	./Distribution/notarize.sh "$$dmg" && \
	./Distribution/set-file-icon.sh "$$dmg"

check-env:
	@test -n "$$DEVELOPMENT_TEAM" || { echo "error: DEVELOPMENT_TEAM is not set (copy .envrc-template to .envrc, then: direnv allow)" >&2; exit 1; }
	@test -n "$$PROJECT_IDENTIFIER" || { echo "error: PROJECT_IDENTIFIER is not set (copy .envrc-template to .envrc, then: direnv allow)" >&2; exit 1; }
