.PHONY: build test bundle release-archive sign-identities doctor setup permissions windows clean

build:
	swift build -c release

test:
	swift test

bundle:
	chmod +x scripts/bundle-app.sh
	./scripts/bundle-app.sh

release-archive:
	chmod +x scripts/bundle-app.sh
	ARCH=universal ARCHIVE=1 ./scripts/bundle-app.sh

sign-identities:
	security find-identity -v -p codesigning

doctor: build
	.build/release/riptide-macos-driver doctor

setup: build
	.build/release/riptide-macos-driver setup

permissions: build
	.build/release/riptide-macos-driver permissions

windows: build
	.build/release/riptide-macos-driver windows

clean:
	rm -rf .build dist
