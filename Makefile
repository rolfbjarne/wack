install:
	@echo "This will install 'wack' into ~/bin/wack. If this is not desired, you have 5 seconds to cancel (Ctrl-C)"
	@sleep 5
	ln -fs $(CURDIR)/wack ~/bin/wack
