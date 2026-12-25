.DEFAULT_GOAL := app

GUEST_DIR ?=
BUILD_MODE ?= dev

.PHONY: app host-only vendor check-mode

app: check-mode
	@guest_dir=$$(dist/build-guest.sh "$(GUEST_DIR)") && \
		vendor/build.sh && \
		dist/dev-build.sh "$(BUILD_MODE)" && \
		dist/bundle.sh -k "$$guest_dir/Image" -b "$$guest_dir/builder.img" \
			-u "$$guest_dir/unlock.img" -p "$$guest_dir/pkgs"

host-only: check-mode
	vendor/build.sh
	dist/dev-build.sh "$(BUILD_MODE)"
	dist/bundle.sh -o target/Underlay-host.app

vendor:
	vendor/build.sh

check-mode:
	@case "$(BUILD_MODE)" in dev|release) ;; \
		*) echo "BUILD_MODE must be dev or release" >&2; exit 1 ;; esac
