ifeq ($(APP_PARAM), )
    APP_PARAM:=../Makefile.param
    include $(APP_PARAM)
endif

export LC_ALL=C
SHELL:=/bin/bash

CURRENT_DIR := $(shell pwd)
PKG_BIN := chipid_test
PKG_INSTALL_DIR := install_out

PKG_CFLAGS := $(RK_APP_OPTS) $(RK_APP_CROSS_CFLAGS) -Os -Wall

all:
	@echo -e "$(C_GREEN)[BUILD] $(PKG_BIN)$(C_NORMAL)"
	@$(RK_APP_CROSS)-gcc $(PKG_CFLAGS) \
		-o $(CURRENT_DIR)/$(PKG_BIN) $(CURRENT_DIR)/$(PKG_BIN).c
	@$(RK_APP_CROSS)-strip -s $(CURRENT_DIR)/$(PKG_BIN)
	@mkdir -p $(CURRENT_DIR)/$(PKG_INSTALL_DIR)/usr/bin
	@cp -fa $(CURRENT_DIR)/$(PKG_BIN) \
		$(CURRENT_DIR)/$(PKG_INSTALL_DIR)/usr/bin/
	$(call MAROC_COPY_PKG_TO_APP_OUTPUT, $(RK_APP_OUTPUT), \
		$(CURRENT_DIR)/$(PKG_INSTALL_DIR))

clean: distclean

distclean:
	@rm -rf $(CURRENT_DIR)/$(PKG_BIN) $(CURRENT_DIR)/$(PKG_INSTALL_DIR)

info:
	@echo "chipid_test: reads per-chip id via AT_CHIPID (fallback /dev/chipid)"
