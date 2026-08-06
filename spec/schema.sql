-- Applied once, when the container is created. The data directory is tmpfs, so
-- `docker compose up` always starts from this and never from a previous run's
-- leftovers.

-- What the insert workload writes to. It grows for as long as a run lasts,
-- which is fine, because nothing reads it.
CREATE TABLE bench_rows (
    id bigserial PRIMARY KEY,
    n integer NOT NULL,
    name text NOT NULL
);

-- What the row-reading workloads read. Materialised on purpose: the same rows
-- from generate_series cost the server around two milliseconds to produce,
-- which is the same order as the whole measurement, so a client that decodes
-- twice as fast barely moves the number. Read from here and the server does a
-- sequential scan, which is small and, more importantly, the same for everyone.
CREATE TABLE bench_read (
    id integer NOT NULL,
    payload text NOT NULL
);

INSERT INTO bench_read (id, payload)
SELECT i, repeat('x', 32) FROM generate_series(1, 5000) i;

ANALYZE bench_read;
