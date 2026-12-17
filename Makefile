.PHONY: build test app install-cli clean

build:
	arch -arm64 /usr/bin/swift build -c release --arch arm64

test:
	arch -arm64 /usr/bin/swift test --arch arm64

app:
	./scripts/build_app.sh

# 把 msm 链接到 ~/.local/bin（需要该目录在 PATH 中）。
install-cli: app
	mkdir -p $(HOME)/.local/bin
	ln -sf "$(CURDIR)/dist/MyStorageManager.app/Contents/Resources/bin/msm" $(HOME)/.local/bin/msm
	@echo "已链接 ~/.local/bin/msm"

clean:
	arch -arm64 /usr/bin/swift package clean
	rm -rf dist
