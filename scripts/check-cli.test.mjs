import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { releasePackage, verifyPackage } from './check-cli.mjs';

function fixture(t, { version = '0.10.23', source }) {
  const root = mkdtempSync(join(tmpdir(), 'vibe-cli-gate-test-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, 'bin'));
  writeFileSync(join(root, 'package.json'), JSON.stringify({
    name: '@vibe-cafe/vibe-usage', version, type: 'module',
    bin: { 'vibe-usage': 'bin/vibe-usage.js' },
  }));
  writeFileSync(join(root, 'bin/vibe-usage.js'), source);
  return root;
}

const SOURCE_STUB_IDS = [
  'alma', 'cindy', 'claude-code', 'codearts-agent', 'codex', 'cola', 'grok',
  'copilot-cli', 'craft-agent', 'cursor', 'dimagent', 'gemini-cli', 'opencode',
  'openclaw', 'omp', 'pi-coding-agent', 'qoder', 'qoder-cn', 'qwen-code',
  'kiki', 'kilo', 'kimi-code', 'mcode', 'mimocode', 'amp', 'droid', 'dsh',
  'antigravity', 'trae-cli', 'hermes', 'kiro', 'cline', 'roo-code',
  'workbuddy', 'zcode', 'codebuddy', 'devin',
];
const SOURCES = SOURCE_STUB_IDS.map(id => ({
  id, name: id, detected: false, mergedInto: id === 'cindy' ? ['codex', 'pi-coding-agent'] : null,
}));

test('a matching version without the source discover command is rejected', t => {
  const root = fixture(t, { source: `
    if (process.argv[2] === 'config') console.log('{}');
    else { console.error('Unknown command: ' + process.argv[2]); process.exitCode = 1; }
  ` });
  assert.throws(() => verifyPackage(root, '@vibe-cafe/vibe-usage@0.10.23'), /failed/);
});

test('a matching version without the quota command is still rejected', t => {
  const root = fixture(t, { source: `
    const sources = ${JSON.stringify(SOURCES)};
    if (process.argv[2] === 'config') console.log('{}');
    else if (process.argv[2] === 'source') console.log(JSON.stringify({ schemaVersion: 1, sources }));
    else { console.error('Unknown command: quota'); process.exitCode = 1; }
  ` });
  assert.throws(() => verifyPackage(root, '@vibe-cafe/vibe-usage@0.10.23'), /failed/);
});

test('rejects source discovery protocol drift', t => {
  const root = fixture(t, { source: `
    console.log(JSON.stringify(process.argv[2] === 'config'
      ? {} : { schemaVersion: 2, sources: [] }));
  ` });
  assert.throws(() => verifyPackage(root, '@vibe-cafe/vibe-usage@0.10.23'), /source discovery schema/);
});

for (const [name, override, reason] of [
  ['duplicate source ids', { id: 'codex' }, /duplicate usage source id/i],
  ['missing mergedInto', { mergedInto: undefined }, /mergedInto/],
  ['a scalar mergedInto', { mergedInto: 'codex' }, /mergedInto/],
  ['a non-string mergedInto entry', { mergedInto: ['codex', 1] }, /mergedInto/],
]) {
  test(`rejects ${name}`, t => {
    const sources = [{ ...SOURCES[0], ...override }, ...SOURCES.slice(1)];
    const root = fixture(t, { source: `
      console.log(JSON.stringify(process.argv[2] === 'config'
        ? {} : { schemaVersion: 1, sources: ${JSON.stringify(sources)} }));
    ` });
    assert.throws(() => verifyPackage(root), reason);
  });
}

test('rejects protocol drift even when every command exits successfully', t => {
  const root = fixture(t, { source: `
    const sources = ${JSON.stringify(SOURCES)};
    if (process.argv[2] === 'config') console.log('{}');
    else if (process.argv[2] === 'source') console.log(JSON.stringify({ schemaVersion: 1, sources }));
    else console.log(JSON.stringify({ schemaVersion: 2, products: [] }));
  ` });
  assert.throws(() => verifyPackage(root, '@vibe-cafe/vibe-usage@0.10.23'), /discovery schema/);
});

test('discovery alone cannot hide a missing Grok fetch adapter', t => {
  const root = fixture(t, { source: `
    const sources = ${JSON.stringify(SOURCES)};
    const ids = ['kimi-code', 'zcode', 'grok', 'cursor'];
    const result = process.argv[2] === 'config' ? {}
      : process.argv[2] === 'source' ? { schemaVersion: 1, sources }
      : {
        schemaVersion: 1,
        products: process.argv[3] === 'discover'
          ? ids.map(id => ({ id, fetchable: id !== 'cursor' }))
          : ids.slice(0, 2).map(id => ({ id, status: 'missing_credentials', meters: [] })),
      };
    console.log(JSON.stringify(result));
  ` });
  assert.throws(() => verifyPackage(root, '@vibe-cafe/vibe-usage@0.10.23'), assert.AssertionError);
});

test('the release specifier tracks latest and ignores local overrides', () => {
  const previous = process.env.VIBE_USAGE_CLI_PACKAGE;
  try {
    process.env.VIBE_USAGE_CLI_PACKAGE = '/temporary/unpublished-checkout';
    // Policy: normal builds run the published `latest`; compatibility is the
    // protocol check below, never a frozen version (see AGENTS.md).
    assert.equal(releasePackage(), '@vibe-cafe/vibe-usage@latest');
  } finally {
    if (previous === undefined) delete process.env.VIBE_USAGE_CLI_PACKAGE;
    else process.env.VIBE_USAGE_CLI_PACKAGE = previous;
  }
});
