.PHONY: build test bundle permissions windows clean

build:
	swift build -c release

test:
	swift test

bundle:
	chmod +x scripts/bundle-app.sh
	./scripts/bundle-app.sh

permissions: build
	.build/release/riptide-macos-driver permissions

windows: build
	.build/release/riptide-macos-driver windows

clean:
	rm -rf .build dist
