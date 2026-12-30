FROM postgres:17

RUN apt-get update && \
    apt-get install -y --no-install-recommends build-essential postgresql-server-dev-17 && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /usr/src/pg_recyclebin
COPY Makefile pg_recyclebin.control pg_recyclebin--1.0.sql pg_recyclebin.c ./

RUN make && make install

CMD ["postgres", "-c", "shared_preload_libraries=pg_recyclebin"]
