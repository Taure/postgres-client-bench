import { readFileSync } from 'node:fs';

const results = JSON.parse(readFileSync(new URL('../results/latest.json', import.meta.url)));
const clients = Object.keys(results.versions);
const workloads = [...new Set(Object.keys(results.measurements).map((key) => key.split('/')[0]))];

const stats = (samples) => {
  const sorted = [...samples].sort((a, b) => a - b);
  const at = (q) => sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))];
  return { median: at(0.5), iqr: at(0.75) - at(0.25) };
};

const cell = (workload, client) => {
  const held = results.measurements[`${workload}/${client}`];
  if (!held || held.skipped) return '-';
  const { median, iqr } = stats(held.samples);
  return `${Math.round(median)} (${Math.round(iqr)})`;
};

console.log(`| workload | ${clients.join(' | ')} |`);
console.log(`| --- |${' --- |'.repeat(clients.length)}`);
for (const workload of workloads) {
  console.log(`| \`${workload}\` | ${clients.map((c) => cell(workload, c)).join(' | ')} |`);
}
console.log();
console.log(`Versions: ${clients.map((c) => `${c} ${results.versions[c]}`).join(', ')}.`);
console.log(`${results.run.trials} trials, ${results.run.at}.`);
