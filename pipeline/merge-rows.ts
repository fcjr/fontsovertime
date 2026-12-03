// Merges a crawl branch's copy of a snapshot file into main's copy, in place.
// Usage: merge-rows.ts <base> <main> <branch>. Rows the branch added or changed since <base>
// replace main's; the rest of main's rows stay. <base> may be missing if the branch created the file.
import { existsSync } from 'node:fs';
import { readJsonl, rowKey, writeRows } from './snapshots.ts';

const [base, main, branch] = process.argv.slice(2);
const before = new Map(existsSync(base) ? readJsonl(base).map((r) => [rowKey(r), JSON.stringify(r)]) : []);
const merged = new Map(readJsonl(main).map((r) => [rowKey(r), r]));
for (const r of readJsonl(branch)) if (before.get(rowKey(r)) !== JSON.stringify(r)) merged.set(rowKey(r), r);
writeRows(main, [...merged.values()]);
