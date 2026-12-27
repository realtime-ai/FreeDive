.PHONY: check check-all test-harness test-macos test-ios test-interop test-esp32 test-mqtt test-server-probes build-macos-release test-voice

check:
	./scripts/check-all.sh

check-all:
	./scripts/check-all.sh --release

test-harness:
	swift test --package-path packages/LiveHarness

test-macos:
	swift test --package-path apps/macos

test-ios:
	./apps/ios/scripts/check-all.sh

test-interop:
	swift test --package-path tests/apple-interop

test-esp32:
	./firmware/esp32-stopwatch/scripts/test_host.sh

test-mqtt:
	cd server/sky-mqtt && go test -race -v ./...

test-server-probes:
	python3 server/sky-server/probes/recovery-probe.py

build-macos-release:
	swift build -c release --package-path apps/macos

test-voice:
	./apps/macos/scripts/check-voice.sh
