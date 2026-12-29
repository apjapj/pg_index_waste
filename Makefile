EXTENSION = pg_index_waste
DATA      = pg_index_waste--0.2.0.sql pg_index_waste--0.1.0--0.2.0.sql previous/pg_index_waste--0.1.0.sql
PGFILEDESC = "pg_index_waste - which indexes cost more than they give"

PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

TESTDB ?= postgres
PG ?= 18

prove:
	pg_prove --dbname $(TESTDB) test/*.sql

lint:
	./scripts/lint.sh
	./scripts/check-docs.sh
	./scripts/check-ci-contract.sh

check-contract:
	./scripts/check-contract.sh

defects:
	./scripts/check-defects.sh $(PG)

bench-overhead:
	./scripts/bench-overhead.sh --force $(if $(N),--rows=$(N),)

check-uninstall:
	./scripts/check-uninstall.sh --local

check-upgrade:
	./scripts/check-upgrade.sh --local

.PHONY: prove lint check-contract defects bench-overhead check-uninstall check-upgrade
