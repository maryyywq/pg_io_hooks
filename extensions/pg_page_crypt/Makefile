# extensions/pg_page_crypt/Makefile

MODULES = pg_page_crypt
PROGRAM = pg_page_crypt_convert
OBJS = pg_page_crypt_convert.o

PGFILEDESC = "pg_page_crypt - transparent encryption of relation files through smgr hooks"

SHLIB_LINK = -lcrypto
PG_LIBS = -lcrypto

TAP_TESTS = 1

PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

# The module and the tool must agree on the format, so rebuild both when the
# shared header changes.
pg_page_crypt.o pg_page_crypt_convert.o: page_cipher.h

# Fail early with a clear message if the OpenSSL headers are missing, instead
# of a compiler error in the middle of the build.  Not for "make clean".
ifeq ($(filter clean distclean,$(MAKECMDGOALS)),)
hash := \#
ifneq ($(shell echo '$(hash)include <openssl/evp.h>' | $(CC) $(CPPFLAGS) -E - > /dev/null 2>&1 && echo yes),yes)
$(error pg_page_crypt needs the OpenSSL development files (openssl/evp.h, libcrypto); install libssl-dev on Debian or Ubuntu, openssl-devel on Fedora or RHEL)
endif
endif
