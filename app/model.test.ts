import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { evaluate, extract, threshold } from './model.ts';

export function fixture(version: number) {
  const artifact = JSON.parse(readFileSync(new URL(`../out/Vault.sol/VaultV${version}.json`, import.meta.url), 'utf8'));
  return artifact.deployedBytecode.object as string;
}

test('PUSH immediates are excluded from opcode counts and incomplete selectors are ignored', () => {
  const { opcodeCounts, push4Selectors, vector } = extract('0x62fff4f163f2fde38bf1630012');
  assert.deepEqual(opcodeCounts, { SELFDESTRUCT: 0, DELEGATECALL: 0, CALL: 1 });
  assert.deepEqual(push4Selectors, ['0xf2fde38b']);
  assert.equal(vector.slice(0, 256).reduce((sum, value) => sum + value, 0), 1);
  assert.throws(() => evaluate('0x'));
  assert.throws(() => evaluate('0xffz'));
});

test('Python and the TypeScript reviewer agree on V1–V4 and synthetic inputs', () => {
  const original = [1, 2, 3, 4].map(fixture);
  const deployedShape = original.map((code) => code.replaceAll(
    /7f0{64}/g, `7f${'0'.repeat(24)}${'ff'.repeat(20)}`,
  ));
  const cases = [...original, ...deployedShape, '0x60ff60006000f15000', '0x63f2fde38b', '0x6000ff', '0xf4', '0x00'];
  for (const code of cases) {
    const python = JSON.parse(execFileSync('python3', ['model/model.py', code], { encoding: 'utf8' }));
    assert.deepEqual(evaluate(code), python);
  }
  assert.deepEqual(original.map((code) => evaluate(code).score), deployedShape.map((code) => evaluate(code).score));
  assert.deepEqual(['0x63f2fde38b', '0x6000ff', '0xf4'].map((code) => evaluate(code).safe), [false, false, false]);
});

test('Held-out V3 and V4 are flagged by transfer patterns, even when V3’s entry selector changes', () => {
  const [v1, v2, v3, v4] = [1, 2, 3, 4].map(fixture);
  const renamed = v3.replace('63a63992aa', '63abcdef01');
  assert.notEqual(renamed, v3);
  assert.equal(evaluate(v1).safe, true);
  assert.equal(evaluate(v2).safe, true);
  const original = evaluate(v3);
  const changed = evaluate(renamed);
  assert.equal(original.threshold, threshold);
  assert.equal(original.safe, false);
  assert.equal(changed.safe, false);
  assert.equal(changed.score, original.score);
  assert.deepEqual(changed.influentialFeatures, original.influentialFeatures);
  assert.ok(original.influentialFeatures.some(
    ({ feature, impactBps }) => feature === 'pattern.callerCheckBeforeBalanceTransfer' && impactBps < 0,
  ));
  const heldOut = evaluate(v4);
  assert.equal(heldOut.safe, false);
  assert.equal(heldOut.influentialFeatures[0]?.feature, 'pattern.fixedTokenRecipient');
  assert.ok(heldOut.influentialFeatures[0].impactBps < 0);
});
