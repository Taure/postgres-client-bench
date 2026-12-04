// Runs every client against every workload, interleaved, and reports what it
// can defend. See README.md for why it is shaped like this.
import { spawn } from 'node:child_process';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { argv, env } from 'node:process';

const SPEC = JSON.parse(readFileSync(new URL('../spec/workloads.json', import.meta.url)));
const CLIENTS = JSON.parse(readFileSync(new URL('../spec/clients.json', import.meta.url)));
const TRIALS = Number(env.BENCH_TRIALS ?? 3);
const ONLY = argv.slice(2);

const connection = {
  host: env.PGHOST ?? '127.0.0.1',
  port: Number(env.PGPORT ?? 55440),
  database: env.PGDATABASE ?? 'bench',
  user: env.PGUSER ?? 'bench',
  password: env.PGPASSWORD ?? 'bench',
};

function ask(client, request) {
  return new Promise((resolve, reject) => {
    const child = spawn(client.command[0], client.command.slice(1), {
      cwd: new URL(client.cwd, import.meta.url).pathname,
      stdio: ['pipe', 'pipe', 'inherit'],
    });
    let out = '';
    child.stdout.on('data', (chunk) => (out += chunk));
    child.on('error', reject);
    child.on('close', (code) => {
      const lines = out.trim().split('\n').filter((l) => l.startsWith('{'));
      if (!lines.length) return reject(new Error(`${client.name}: no answer (exit ${code})`));
      try {
        resolve(JSON.parse(lines[lines.length - 1]));
      } catch (error) {
        reject(new Error(`${client.name}: ${error.message}: ${lines.at(-1)?.slice(0, 200)}`));
      }
    });
    child.stdin.end(JSON.stringify({ ...request, connection }));
  });
}

const stats = (samples) => {
  const sorted = [...samples].sort((a, b) => a - b);
  const at = (p) => sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * p))];
  return { median: at(0.5), p99: at(0.99), iqr: at(0.75) - at(0.25), n: sorted.length };
};

const clients = CLIENTS.filter((c) => !ONLY.length || ONLY.includes(c.name));

console.log(`\nversions: which build of each client answered\n`);
const versions = {};
for (const client of clients) {
  const answer = await ask(client, { command: 'version' });
  versions[client.name] = answer.version ?? 'unknown';
  console.log(`  ${client.name.padEnd(16)} ${versions[client.name]}`);
}

console.log(`\ncorrectness gate: every client must decode the corpus the same way\n`);
const gate = {};
for (const client of clients) {
  const answer = await ask(client, { command: 'corpus', corpus: SPEC.corpus });
  gate[client.name] = answer;
  const bad = (answer.results ?? []).filter((r) => !r.ok);
  console.log(
    `  ${client.name.padEnd(16)} ${bad.length ? `${bad.length} differ` : 'matches'}` +
      (bad.length ? `  (${bad.map((b) => b.sql).join('; ')})` : ''),
  );
}

const measurements = {};
const workloads = SPEC.workloads;
console.log(`\ntimings: ${TRIALS} trials, clients interleaved within each trial\n`);
for (let trial = 1; trial <= TRIALS; trial++) {
  for (const workload of workloads) {
    for (const client of clients) {
      const key = `${workload.name}/${client.name}`;
      const answer = await ask(client, { command: 'bench', workload });
      if (answer.skipped) {
        measurements[key] = { skipped: answer.skipped };
        continue;
      }
      const held = measurements[key]?.samples ?? [];
      measurements[key] = { samples: held.concat(answer.samples) };
    }
  }
  console.log(`  trial ${trial} done`);
}

console.log(`\nmicroseconds per operation, median (iqr), ${TRIALS} interleaved trials\n`);
const width = Math.max(...clients.map((c) => c.name.length)) + 2;
console.log('workload'.padEnd(12) + clients.map((c) => c.name.padStart(width)).join(''));
console.log('-'.repeat(12 + width * clients.length));
for (const workload of workloads) {
  const cells = clients.map((client) => {
    const held = measurements[`${workload.name}/${client.name}`];
    if (!held || held.skipped) return '-'.padStart(width);
    const { median, iqr } = stats(held.samples);
    return `${Math.round(median)} (${Math.round(iqr)})`.padStart(width);
  });
  console.log(workload.name.padEnd(12) + cells.join(''));
}

mkdirSync(new URL('../results', import.meta.url), { recursive: true });
writeFileSync(
  new URL('../results/latest.json', import.meta.url),
  JSON.stringify(
    {
      run: { at: new Date().toISOString(), trials: TRIALS },
      versions,
      connection: { ...connection, password: undefined },
      gate,
      measurements,
    },
    null,
    2,
  ),
);
console.log(`\nwritten to results/latest.json\n`);
