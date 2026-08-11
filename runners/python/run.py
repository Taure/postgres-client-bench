# A runner speaks one protocol: a JSON request on stdin, a JSON answer on
# stdout. Everything language-specific lives behind that.
import asyncio
import base64
import datetime
import decimal
import json
import re
import sys
from importlib.metadata import version as installed
from time import perf_counter_ns

WARMUP = 200
BIGGEST_JSON_INTEGER = 9007199254740991

which = sys.argv[1]
request = json.loads(sys.stdin.read())

if request["command"] == "version":
    print(json.dumps({"client": which, "version": installed(which)}))
    raise SystemExit(0)

connection = request["connection"]


def canonical(value):
    if value is None:
        return None
    if isinstance(value, bool):
        return value
    if isinstance(value, (bytes, bytearray, memoryview)):
        return "base64:" + base64.b64encode(bytes(value)).decode()
    if isinstance(value, datetime.date) and not isinstance(value, datetime.datetime):
        return f"date:{value.isoformat()}"
    if isinstance(value, decimal.Decimal):
        return str(value)
    if isinstance(value, int) and abs(value) > BIGGEST_JSON_INTEGER:
        return str(value)
    if isinstance(value, (list, tuple)):
        return [canonical(each) for each in value]
    return value


def rows_of(rows):
    return [[canonical(value) for value in row] for row in rows]


def timed(once, iterations):
    for _ in range(WARMUP):
        once()
    samples = []
    for _ in range(iterations):
        started = perf_counter_ns()
        once()
        samples.append((perf_counter_ns() - started) / 1000)
    return samples


# psycopg is synchronous, so its eight concurrent callers are eight threads.
def psycopg_client():
    import psycopg
    from concurrent.futures import ThreadPoolExecutor

    # libpq spells it `dbname`; asyncpg and the runner protocol say `database`.
    options = {**connection, "dbname": connection["database"]}
    del options["database"]

    def connect():
        return psycopg.connect(**options, autocommit=True)

    conn = connect()

    # psycopg spells a placeholder `%s` and numbers it itself on the way out.
    # The spec is written in the server's own `$1`, so it is translated here
    # rather than weakening the spec for one client. Positional and in order,
    # which is all the workloads use.
    def placeholders(sql, params):
        return re.sub(r"\$\d+", "%s", sql) if params else sql

    def run(sql, params, prepare):
        with conn.cursor() as cur:
            cur.execute(placeholders(sql, params), params or None, prepare=prepare)
            if cur.pgresult is not None and cur.description:
                cur.fetchall()

    pool = None
    workers = None

    def concurrent(sql, params, n):
        nonlocal pool, workers
        if pool is None:
            pool = [connect() for _ in range(n)]
            workers = ThreadPoolExecutor(max_workers=n)

        def one(each):
            with each.cursor() as cur:
                cur.execute(placeholders(sql, params), params or None, prepare=True)
                if cur.description:
                    cur.fetchall()

        list(workers.map(one, pool))

    def query(sql):
        with conn.cursor() as cur:
            cur.execute(sql)
            return rows_of(cur.fetchall())

    def close():
        conn.close()
        for each in pool or []:
            each.close()
        if workers:
            workers.shutdown()

    return {
        "simple": lambda sql, params: run(sql, params, False),
        "unnamed": lambda sql, params: run(sql, params, False),
        "prepared": lambda sql, params: run(sql, params, True),
        "concurrent": concurrent,
        "query": query,
        "close": close,
    }


# asyncpg is asynchronous and caches statements by default. `unnamed` is the
# same client with that cache turned off, which is the only way it will parse
# a statement again; `simple` is `execute` with no arguments, which is the one
# path that does not go through the extended protocol at all.
def asyncpg_client(mode):
    import asyncpg

    loop = asyncio.new_event_loop()
    cache = 0 if mode == "unnamed" else 100
    conn = loop.run_until_complete(asyncpg.connect(**connection, statement_cache_size=cache))
    pool = []

    def run(sql, params):
        if mode == "simple":
            loop.run_until_complete(conn.execute(sql))
        else:
            loop.run_until_complete(conn.fetch(sql, *params))

    def concurrent(sql, params, n):
        if not pool:
            for _ in range(n):
                pool.append(loop.run_until_complete(asyncpg.connect(**connection)))

        async def all_of():
            await asyncio.gather(*(each.fetch(sql, *params) for each in pool))

        loop.run_until_complete(all_of())

    def query(sql):
        return rows_of(loop.run_until_complete(conn.fetch(sql)))

    def close():
        loop.run_until_complete(conn.close())
        for each in pool:
            loop.run_until_complete(each.close())
        loop.close()

    return {
        "simple": run,
        "unnamed": run,
        "prepared": run,
        "concurrent": concurrent,
        "query": query,
        "close": close,
    }


workload = request.get("workload", {})
client = psycopg_client() if which == "psycopg" else asyncpg_client(workload.get("mode"))
answer = {"client": which}

if request["command"] == "corpus":
    answer["results"] = []
    for item in request["corpus"]:
        try:
            got = client["query"](item["sql"])
        except Exception as error:
            got = {"error": str(error)}
        answer["results"].append({"sql": item["sql"], "got": got, "ok": got == item["expect"]})
else:
    sql, params = workload["sql"], workload.get("params", [])
    mode = workload["mode"]
    if mode == "concurrent":
        n = workload.get("workers", 8)
        answer["samples"] = timed(lambda: client["concurrent"](sql, params, n), workload["iterations"])
    else:
        answer["samples"] = timed(lambda: client[mode](sql, params), workload["iterations"])

client["close"]()
print(json.dumps(answer))
