.DEFAULT_GOAL := app

GUEST_DIR ?=
BUILD_MODE ?= dev
export GUEST_DIR BUILD_MODE SIGN_IDENTITY

.PHONY: app host-only vendor check-mode

ifeq ($(BUILD_MODE),dev)
bundle_flags := -d
host_app := target/underlay-dev-host.app
else
host_app := target/Underlay-host.app
endif

app: check-mode
	@guest_dir=$$(dist/build-guest.sh "$$GUEST_DIR") && \
		vendor/build.sh && \
		dist/dev-build.sh "$$BUILD_MODE" && \
		dist/bundle.sh $(bundle_flags) -k "$$guest_dir/Image" -b "$$guest_dir/builder.img" \
			-u "$$guest_dir/unlock.img" -p "$$guest_dir/pkgs"

host-only: check-mode
	vendor/build.sh
	dist/dev-build.sh "$$BUILD_MODE"
	dist/bundle.sh $(bundle_flags) -o $(host_app)

vendor:
	vendor/build.sh

check-mode:
	@case "$$BUILD_MODE" in \
		dev) if [ -z "$$SIGN_IDENTITY" ] || [ "$$SIGN_IDENTITY" = - ]; then \
			echo "Set SIGN_IDENTITY to a persistent local signing identity; see docs/building.md." >&2; exit 1; fi ;; \
		release) ;; \
		*) echo "BUILD_MODE must be dev or release" >&2; exit 1 ;; esac
