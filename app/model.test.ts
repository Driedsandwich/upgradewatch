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

test('Python and the TypeScript reviewer agree on V1–V3 and synthetic inputs', () => {
  const original = [1, 2, 3].map(fixture);
  const deployedShape = original.map((code) => code.replaceAll(
    /7f0{64}/g, `7f${'0'.repeat(24)}${'ff'.repeat(20)}`,
  ));
  const cases = [...original, ...deployedShape, '0x60ff60006000f15000', '0x63f2fde38b', '0x6000ff', '0xf4', '0x00'];
  const outcomes = cases.map((code) => {
    const python = JSON.parse(execFileSync('python3', ['model/model.py', code], { encoding: 'utf8' }));
    const result = evaluate(code);
    assert.deepEqual(result, python);
    return result;
  });
  assert.deepEqual(outcomes.slice(0, 6).map(({ safe }) => safe), [true, true, false, true, true, false]);
  assert.deepEqual(outcomes.slice(0, 3).map(({ score }) => score), outcomes.slice(3, 6).map(({ score }) => score));
  assert.equal(outcomes[2].threshold, threshold);
  assert.ok(outcomes[2].influentialFeatures.some(
    ({ feature, impactBps }) => feature === 'selector.sweepDemoCredits()' && impactBps < 0,
  ));
  assert.deepEqual(outcomes.slice(7, 10).map(({ safe }) => safe), [false, false, false]);
});
