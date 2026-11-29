import { readFileSync } from 'node:fs';

type Weights = {
  schema: number;
  threshold: number;
  w1: number[][];
  b1: number[];
  w2: number[];
  b2: number;
};

const modelFiles = new URL('../model/', import.meta.url);
const signatures: Record<string, string> = JSON.parse(readFileSync(new URL('selectors.json', modelFiles), 'utf8'));
const weights: Weights = JSON.parse(readFileSync(new URL('weights.json', modelFiles), 'utf8'));
const riskOpcodes = { SELFDESTRUCT: 0xff, DELEGATECALL: 0xf4, CALL: 0xf1 } as const;
const outflowFeatures = ['pattern.fixedTokenRecipient', 'pattern.callerCheckBeforeBalanceTransfer'];
const selectors = Object.keys(signatures);
const features = [
  ...Array.from({ length: 256 }, (_, n) => `opcode.0x${n.toString(16).padStart(2, '0')}.frequency`),
  ...Object.keys(riskOpcodes).map((name) => `count.${name}`),
  ...Object.values(signatures).map((signature) => `selector.${signature}`),
  ...outflowFeatures,
];

export const threshold = 8_000;
if (weights.schema !== 2 || weights.threshold !== threshold || weights.w1.length !== features.length
    || weights.b1.length !== weights.w2.length || weights.w1.some((row) => row.length !== weights.b1.length)) {
  throw new Error('Unsupported model weights.');
}

type Instruction = { op: number; operand: string };

function outflowPatterns(instructions: Instruction[]) {
  let fixedRecipient = false;
  let callerCheckedBalanceTransfer = false;
  for (const [i, instruction] of instructions.entries()) {
    // Look for ERC-20 transfer(address,uint256) calldata setup and a nearby CALL.
    if (instruction.op !== 0x63 || instruction.operand !== 'a9059cbb') continue;
    const after = instructions.slice(i + 1, i + 25);
    const call = after.findIndex(({ op }) => op === 0xf1);
    if (call < 0) continue;
    for (let j = 0; j < call - 5; j++) {
      const recipient = after[j + 1].operand;
      fixedRecipient ||= after[j].op === 0x52 && recipient.length >= 2 && recipient.length <= 40
        && /[1-9a-f]/.test(recipient) && after[j + 2].op === 0x60 && after[j + 2].operand === '04'
        && after[j + 3].op >= 0x80 && after[j + 3].op <= 0x8f
        && after[j + 4].op === 0x01 && after[j + 5].op === 0x52;
    }
    const before = instructions.slice(Math.max(0, i - 128), i);
    const ops = before.map(({ op }) => op);
    for (const [j, item] of before.entries()) {
      if (item.op !== 0x63 || item.operand !== '70a08231' || !ops.slice(j + 1, j + 41).includes(0xfa)) continue;
      callerCheckedBalanceTransfer ||= ops.slice(0, j).some((op, k) => op === 0x33
        && (ops[k + 1] === 0x03 || ops[k + 1] === 0x14) && ops.slice(k + 2, k + 6).includes(0x57)
        && ops.slice(Math.max(0, k - 32), k).includes(0xfa));
    }
  }
  return [Number(fixedRecipient), Number(callerCheckedBalanceTransfer)];
}

export function extract(bytecode: string) {
  if (!/^0x(?:[a-fA-F0-9]{2})+$/.test(bytecode)) throw new Error('Expected nonempty 0x-prefixed runtime bytecode.');
  const code = Buffer.from(bytecode.slice(2), 'hex');
  const counts = Array<number>(256).fill(0);
  const push4 = new Set<string>();
  const instructions: Instruction[] = [];
  let total = 0;
  for (let i = 0; i < code.length;) {
    const op = code[i];
    counts[op]++;
    total++;
    const end = i + 1 + (op >= 0x60 && op <= 0x7f ? op - 0x5f : 0);
    const operand = end <= code.length ? code.subarray(i + 1, end).toString('hex') : '';
    instructions.push({ op, operand });
    if (op === 0x63 && operand) push4.add(`0x${operand}`);
    i = end;
  }
  const opcodeCounts = {
    SELFDESTRUCT: counts[riskOpcodes.SELFDESTRUCT],
    DELEGATECALL: counts[riskOpcodes.DELEGATECALL],
    CALL: counts[riskOpcodes.CALL],
  };
  const vector = [
    ...counts.map((count) => count / total),
    ...Object.values(opcodeCounts).map((count) => Math.min(count, 8) / 8),
    ...selectors.map((value) => Number(push4.has(value))),
    ...outflowPatterns(instructions),
  ];
  return { vector, opcodeCounts, push4Selectors: [...push4].sort() };
}

function probability(hidden: number[]) {
  const logit = hidden.reduce((sum, value, i) => sum + Math.max(0, value) * weights.w2[i], 0) + weights.b2;
  return 1 / (1 + Math.exp(-Math.min(40, Math.max(-40, logit))));
}

export function evaluate(bytecode: string) {
  const { vector, opcodeCounts, push4Selectors } = extract(bytecode);
  const hidden = weights.b1.map(
    (bias, j) => vector.reduce((sum, value, i) => sum + value * weights.w1[i][j], 0) + bias,
  );
  const full = probability(hidden);
  const score = Math.floor(10_000 * full + 0.5);
  const influentialFeatures = vector.flatMap((value, i) => {
    if (!value) return [];
    const without = probability(hidden.map((activation, j) => activation - value * weights.w1[i][j]));
    const impactBps = Math.floor(10_000 * (full - without) + 0.5);
    return impactBps ? [{ feature: features[i], impactBps }] : [];
  }).sort((a, b) => Math.abs(b.impactBps) - Math.abs(a.impactBps)
    || (a.feature < b.feature ? -1 : Number(a.feature > b.feature))).slice(0, 6);

  return { safe: score >= threshold, score, threshold, opcodeCounts, push4Selectors, influentialFeatures };
}
