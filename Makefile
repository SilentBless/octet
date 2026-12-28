BLOOD ?= blood

.PHONY: check
check:
	$(BLOOD) check
	$(BLOOD) lint
	$(BLOOD) test --release
