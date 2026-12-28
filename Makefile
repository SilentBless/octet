BLOOD ?= blood

.PHONY: check
check:
	$(BLOOD) check
	$(BLOOD) lint
	$(BLOOD) test --release
	$(BLOOD) test --release --seeds 513 -k "gRPC preserves"
