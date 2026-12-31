# make: builds pitayaOS Installer into build/. make open: builds it and opens it. make clean: removes build/
.PHONY: app open clean
app:
	@/bin/bash Tools/make_app.sh
open:
	@/bin/bash Tools/make_app.sh open
clean:
	@rm -rf build
