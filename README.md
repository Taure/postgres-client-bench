# postgres-client-bench

An honest benchmark of PostgreSQL client libraries, across languages.

Most client benchmarks compare a number from one README against a number from
another, measured on different machines against different servers with different
decoding. This one runs every client on one machine against one server in one
sitting, and refuses to print a number for a client that did not first decode
the same values as everybody else.

## What it does

1. **Correctness gate.** Every client runs a corpus of `SELECT` statements
   covering the types people actually store, and its rows are reduced to a
   language-independent form. A client whose answers differ is reported, with
   the statements it differed on, before any timing is shown. Speed bought by
   decoding less is not speed.
2. **Interleaved trials.** Clients are not run one after another; each trial
   runs every client, and the whole set of trials is repeated. A machine that
   gets slower halfway through penalises everybody equally instead of
   penalising whoever went last.
3. **Median and IQR.** Reported as `median (iqr)` in microseconds per
   operation, after a warmup that is discarded. A median with no spread beside
   it hides whether the number is stable.

## What it measures

| Workload | What it isolates |
| --- | --- |
| `simple` | one round trip, simple query protocol, no parameters |
| `unnamed` | extended protocol, parsed per call, one parameter |
| `cached` | extended protocol, statement prepared once and reused |
| `rows_1000`, `rows_5000` | decode throughput, where per-row cost dominates |
| `wide_row` | one row of many columns of mixed types |
| `insert` | a write, so reads are not the only story |
| `concurrent` | eight callers against a pool of eight |

## Running it

```
docker compose up -d
node orchestrator/run.mjs
```

`BENCH_TRIALS=5 node orchestrator/run.mjs` for more trials. Results land in
`results/latest.json` with every sample, not just the summary.

## Clients

| Client | Language | Notes |
| --- | --- | --- |
| [minato](https://github.com/Taure/minato) | Erlang | |
| [pgo](https://github.com/erleans/pgo) | Erlang | always prepares, so it has no `simple` or `unnamed` number |
| [epgsql](https://github.com/epgsql/epgsql) | Erlang | |
| [node-postgres](https://github.com/brianc/node-postgres) | JavaScript | |
| [postgres.js](https://github.com/porsager/postgres) | JavaScript | |

A client that cannot do a workload is reported as `-` rather than approximated
with something it does not do. `pgo` prepares every statement and offers no way
to ask for anything else, so giving it a `simple` number would be measuring a
path it does not have.

## Differences the gate found

These are recorded, not fixed. A client is entitled to its own decoding; the
point is that you know which one you are buying.

- **pgo decodes `numeric` to a float.** `'123.4500'::numeric` comes back as
  `123.45`. The other four keep the exact value the server sent, as a string or
  a decimal. Floats cannot represent every `numeric` PostgreSQL will store, so
  this is lossy for money.
- **`int8` beyond 2^53** is canonicalised to a string by every runner, because
  the runner protocol is JSON and JSON numbers cannot carry it. That is the
  harness being honest about its own limit, not a client difference.

## Adding a client

Write a runner that reads one JSON request on standard input and writes one JSON
answer on standard output, then add it to `spec/clients.json`. The orchestrator
knows nothing else about it, so a runner can be in any language. `runners/node`
is the short one to copy.

The two things a runner must get right: reduce rows to the canonical form
(`base64:` for bytes, `date:YYYY-MM-DD` for dates, exact digits as a string for
`numeric`), and prepare statements in the mode the workload asks for rather than
in whichever mode is fastest.

## What this is not

A benchmark of PostgreSQL. Every number here includes a real round trip to a
real server over a loopback socket, which on most workloads is most of the time.
The differences between clients are the differences that remain after that, and
on a network with real latency they will matter less than they do here.
