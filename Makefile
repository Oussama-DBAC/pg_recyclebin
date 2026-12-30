EXTENSION = pg_recyclebin
MODULE_big = pg_recyclebin
OBJS = pg_recyclebin.o
DATA = pg_recyclebin--1.0.sql

PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
