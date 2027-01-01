EXTENSION = pg_connection_cause
DATA      = pg_connection_cause--0.2.0.sql pg_connection_cause--0.1.0--0.2.0.sql previous/pg_connection_cause--0.1.0.sql
PGFILEDESC = "pg_connection_cause - who is using all the connections"

PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

# The pgTAP suite creates test-only sibling extensions (pg_limit_runway, pg_lock_tree, pg_bloat_cause)
# from test/fixtures. In CI the install step runs before ci/repo-hooks.sh, and the shared runner runs
# that hook as postgres, which cannot write the root-owned extension directory. Let make install place
# the fixtures there; host-mode ci/job.sh does not run make install, so ci/repo-hooks.sh keeps its
# copy. Gated on CI so a developer's make install never shadows a real sibling.
FIXTURES = $(wildcard test/fixtures/*.control test/fixtures/*.sql)

ifneq ($(CI),)
install: install-fixtures

install-fixtures:
	$(INSTALL_DATA) $(addprefix $(srcdir)/, $(FIXTURES)) '$(DESTDIR)$(datadir)/extension/'

.PHONY: install-fixtures
endif

TESTDB ?= postgres
PG ?= 18

prove:
	pg_prove --dbname $(TESTDB) test/*.sql

defects:
	pg_prove --dbname $(TESTDB) test/02_defects.sql

scenarios:
	./scenarios/run.sh

auth-guard:
	./ci/check-auth-guard.sh

lint:
	./scripts/lint.sh

check-contract:
	./scripts/check-contract.sh

# The read-side overhead benchmark: one connection_cause() and connection_cause_text() call beside a
# hand-written pg_stat_activity count, median of N calls over a stated dblink fixture.
bench-overhead:
	./scripts/bench-overhead.sh --force $(if $(SESSIONS),--sessions=$(SESSIONS),) $(if $(N),--repeat=$(N),)

# The release state: no older installable version, and a clean drop of the Diagnose and Act objects.
check-upgrade:
	./scripts/check-upgrade.sh

check-uninstall:
	./scripts/check-uninstall.sh

check-release:
	./scripts/check-release-tag.sh --pre-tag v0.1.0 --first-release

.PHONY: prove defects scenarios auth-guard lint check-contract bench-overhead check-upgrade check-uninstall check-release
