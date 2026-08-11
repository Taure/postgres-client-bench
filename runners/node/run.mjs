// A runner speaks one protocol: a JSON request on stdin, a JSON answer on
// stdout. Everything language-specific lives behind that.
import pg from 'pg';
import postgres from 'postgres';
import { readFileSync } from 'node:fs';
import { argv, stdin, stdout } from 'node:process';

const which = argv[2];
const request = JSON.parse(await new Promise((r) => {
  let s = ''; stdin.on('data', (c) => (s += c)); stdin.on('end', () => r(s));
}));
const { connection } = request;

if (request.command === 'version') {
  // Read from disk rather than import: `postgres` does not export ./package.json.
  const manifest = new URL(`./node_modules/${which}/package.json`, import.meta.url);
  const { version } = JSON.parse(readFileSync(manifest));
  stdout.write(JSON.stringify({ client: which, version }) + '\n');
  process.exit(0);
}

const canonical = (value) => {
  if (value === null || value === undefined) return null;
  if (Buffer.isBuffer(value)) return `base64:${value.toString('base64')}`;
  if (value instanceof Date) {
    const pad = (n) => String(n).padStart(2, '0');
    return `date:${value.getFullYear()}-${pad(value.getMonth() + 1)}-${pad(value.getDate())}`;
  }
  if (Array.isArray(value)) return value.map(canonical);
  if (typeof value === 'bigint') return String(value);
  if (typeof value === 'number' && Math.abs(value) > Number.MAX_SAFE_INTEGER) return String(value);
  return value;
};
const rowsOf = (result) =>
  (result.rows ?? result).map((row) => Object.values(row).map(canonical));

const clients = {
  async pg() {
    const client = new pg.Client(connection);
    await client.connect();
    const pool = new pg.Pool({ ...connection, max: 8 });
    return {
      simple: (w) => client.query(w.sql),
      unnamed: (w) => client.query(w.sql, w.params),
      prepared: (w) => client.query({ name: w.name, text: w.sql, values: w.params }),
      concurrent: (w, n) => Promise.all(Array.from({ length: n }, () => pool.query(w.sql, w.params))),
      query: (sql) => client.query(sql).then(rowsOf),
      end: async () => { await client.end(); await pool.end(); },
    };
  },
  async postgres() {
    const sql = postgres({ ...connection, max: 1 });
    const pool = postgres({ ...connection, max: 8 });
    return {
      simple: (w) => sql.unsafe(w.sql),
      unnamed: (w) => sql.unsafe(w.sql, w.params, { prepare: false }),
      prepared: (w) => sql.unsafe(w.sql, w.params, { prepare: true }),
      concurrent: (w, n) => Promise.all(Array.from({ length: n }, () => pool.unsafe(w.sql, w.params, { prepare: true }))),
      query: (q) => sql.unsafe(q).then((rows) => rows.map((row) => Object.values(row).map(canonical))),
      end: async () => { await sql.end(); await pool.end(); },
    };
  },
};

const client = await clients[which]();
const answer = { client: which };

if (request.command === 'corpus') {
  answer.results = [];
  for (const item of request.corpus) {
    let got;
    try { got = await client.query(item.sql); } catch (error) { got = { error: error.message }; }
    answer.results.push({ sql: item.sql, got, ok: JSON.stringify(got) === JSON.stringify(item.expect) });
  }
} else {
  const w = request.workload;
  const run = client[w.mode];
  if (!run) {
    answer.skipped = `${which} has no ${w.mode} path`;
  } else {
    const once = () => (w.mode === 'concurrent' ? run(w, w.workers) : run(w));
    for (let i = 0; i < 200; i++) await once();
    answer.samples = [];
    for (let i = 0; i < w.iterations; i++) {
      const t0 = process.hrtime.bigint();
      await once();
      answer.samples.push(Number(process.hrtime.bigint() - t0) / 1000);
    }
  }
}
await client.end();
stdout.write(JSON.stringify(answer) + '\n');
