import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { test } from 'node:test';
import { promisify } from 'node:util';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { encodeAbiParameters, encodeEventTopics, getAddress, keccak256, parseAbiItem, toFunctionSelector } from 'viem';
import type { Hex } from 'viem';
import { exited, reentered, upgraded, verdictEvent } from './chain.ts';
import { evaluate } from './model.ts';

const run = promisify(execFile);

test('CLI, MCP tools and reviewer dry run read the same upgrade from a loopback RPC', async (t) => {
  const code = JSON.parse(readFileSync('out/Vault.sol/VaultV2.json', 'utf8')).deployedBytecode.object as Hex;
  const codeHash = keccak256(code);
  const expected = evaluate(code);
  const [vault, registry, manager, implementation, credits, reviewer, reactive] = ['ab', 'bc', 'cd', 'de', 'ef', 'af', 'ed']
    .map((pair) => getAddress(`0x${pair.repeat(20)}`));
  const stages = Array.from({ length: 4 }, (_, index) => ({
    blockHash: `0x${(index + 17).toString(16).repeat(32)}` as Hex,
    transactionHash: `0x${(index + 34).toString(16).repeat(32)}` as Hex,
    blockNumber: `0x${(100 + index).toString(16)}`,
    timestamp: `0x${(291 + index).toString(16)}`,
  }));
  const transactionHash = stages[0].transactionHash;
  const events = [
    {
      address: vault,
      data: '0x',
      topics: encodeEventTopics({ abi: [upgraded], eventName: 'Upgraded', args: { implementation } }),
    },
    {
      address: manager,
      data: encodeAbiParameters([{ type: 'uint256' }, { type: 'uint256' }], [100n, 292n]),
      topics: encodeEventTopics({ abi: [exited], eventName: 'Exited', args: { implementation, upgradeBlock: 100n } }),
    },
    {
      address: registry,
      data: encodeAbiParameters([{ type: 'bool' }, { type: 'uint16' }], [expected.safe, expected.score]),
      topics: encodeEventTopics({ abi: [verdictEvent], eventName: 'Verdict', args: { implementation } }),
    },
    {
      address: manager,
      data: encodeAbiParameters([{ type: 'uint256' }, { type: 'uint256' }], [100n, 294n]),
      topics: encodeEventTopics({
        abi: [reentered], eventName: 'Reentered', args: { implementation, upgradeBlock: 100n },
      }),
    },
  ].map(({ address, ...event }, index) => ({
    address: address.toLowerCase(), ...event, ...stages[index],
    transactionIndex: '0x0', logIndex: '0x0', removed: false,
  }));
  const lasnaStages = [
    { blockHash: `0x${'ab'.repeat(32)}`, transactionHash: `0x${'bc'.repeat(32)}`, blockNumber: '0xc8', timestamp: '0x124' },
    { blockHash: `0x${'cd'.repeat(32)}`, transactionHash: `0x${'de'.repeat(32)}`, blockNumber: '0xca', timestamp: '0x126' },
  ];
  const reviewRequested = parseAbiItem(
    'event reviewRequested(address indexed implementation, uint256 indexed upgradeBlock, bytes32 indexed originTxHash)',
  );
  const reentryRequested = parseAbiItem(
    'event ReentryRequested(address indexed implementation, uint256 indexed upgradeBlock, bytes32 indexed verdictTxHash, uint256 verdictBlock)',
  );
  const lasnaEvents = [
    {
      data: '0x',
      topics: encodeEventTopics({ abi: [reviewRequested], eventName: 'reviewRequested',
        args: { implementation, upgradeBlock: 100n, originTxHash: transactionHash } }),
    },
    {
      data: encodeAbiParameters([{ type: 'uint256' }], [102n]),
      topics: encodeEventTopics({ abi: [reentryRequested], eventName: 'ReentryRequested',
        args: { implementation, upgradeBlock: 100n, verdictTxHash: stages[2].transactionHash } }),
    },
  ].map((event, index) => ({
    ...event, ...lasnaStages[index], address: reactive.toLowerCase(), transactionIndex: '0x0', logIndex: '0x0', removed: false,
  }));
  const responses = new Map([
    ['vault()', encodeAbiParameters([{ type: 'address' }], [vault])],
    ['registry()', encodeAbiParameters([{ type: 'address' }], [registry])],
    ['credits()', encodeAbiParameters([{ type: 'address' }], [credits])],
    ['reviewer()', encodeAbiParameters([{ type: 'address' }], [reviewer])],
    ['implementation()', encodeAbiParameters([{ type: 'address' }], [implementation])],
    ['lastUpgradeBlock()', encodeAbiParameters([{ type: 'uint256' }], [100n])],
    ['exitedUpgradeBlock()', encodeAbiParameters([{ type: 'uint256' }], [100n])],
    ['reenteredUpgradeBlock()', encodeAbiParameters([{ type: 'uint256' }], [100n])],
    ['depositedCredits()', encodeAbiParameters([{ type: 'uint256' }], [100n])],
    ['destination()', encodeAbiParameters([{ type: 'address' }], [manager])],
    ['balanceOf(address)', encodeAbiParameters([{ type: 'uint256' }], [0n])],
    ['isPinned(address)', encodeAbiParameters([{ type: 'bool' }], [true])],
    ['reviews(uint256)', encodeAbiParameters(
      [{ type: 'address' }, { type: 'bool' }, { type: 'uint16' }, { type: 'bytes32' }, { type: 'uint256' }],
      [implementation, expected.safe, expected.score, codeHash, 102n],
    )],
  ].map(([signature, result]) => [toFunctionSelector(signature), result]));

  const methods = new Set<string>();
  const server = createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const { id, method, params } = JSON.parse(Buffer.concat(chunks).toString());
    methods.add(method);
    const isLasna = request.url === '/lasna';
    const chainStages = isLasna ? lasnaStages : stages;
    const chainEvents = isLasna ? lasnaEvents : events;
    let result;
    switch (method) {
      case 'eth_chainId': result = isLasna ? `0x${(5318007).toString(16)}` : '0x14a34'; break;
      case 'eth_blockNumber': result = isLasna ? '0xcb' : '0x68'; break;
      case 'eth_call': result = responses.get(params[0].data.slice(0, 10)); break;
      case 'eth_getCode': result = code; break;
      case 'eth_getBlockByNumber':
      case 'eth_getBlockByHash': {
        const stage = chainStages.find(({ blockHash, blockNumber }) => [blockHash, blockNumber].includes(params[0]));
        if (stage) result = { hash: stage.blockHash, number: stage.blockNumber, timestamp: stage.timestamp };
        break;
      }
      case 'eth_getTransactionReceipt': {
        const event = chainEvents.find((candidate) => candidate.transactionHash === params[0]);
        if (event) {
          result = { ...event, logs: [event], gasUsed: '0xbeef', cumulativeGasUsed: '0xbeef', status: '0x1' };
        }
        break;
      }
      case 'eth_getLogs': {
        const filter = params[0];
        result = chainEvents.filter((event) => event.address === filter.address.toLowerCase()
          && BigInt(filter.fromBlock) <= BigInt(event.blockNumber) && BigInt(event.blockNumber) <= BigInt(filter.toBlock)
          && filter.topics.every((topic: string | null, index: number) => !topic || topic === event.topics[index]));
        break;
      }
    }
    const body = result === undefined ? { error: { code: -32601, message: 'Unsupported fixture request' } } : { result };
    response.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ jsonrpc: '2.0', id, ...body }));
  });
  await new Promise<void>((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  t.after(() => server.close());
  const listener = server.address();
  assert.ok(listener && typeof listener !== 'string');
  const env = {
    PATH: process.env.PATH ?? '',
    BASE_SEPOLIA_RPC_URL: `http://127.0.0.1:${listener.port}`,
    VAULT_ADDRESS: vault,
    VERDICT_REGISTRY_ADDRESS: registry,
    DEPOSIT_MANAGER_ADDRESS: manager,
  };

  const cli = JSON.parse((await run(process.execPath, ['bin/upgradewatch', 'status'], { env })).stdout);
  assert.equal(cli.vault, vault);
  assert.equal(cli.lastUpgrade.transactionHash, transactionHash);
  assert.equal(cli.lastUpgrade.timestamp, '291');
  assert.equal(cli.verdict.score, expected.score);
  assert.equal(cli.position, '100');
  assert.equal(cli.explanationMatchesVerdict, true);

  const report = JSON.parse((await run(process.execPath, ['bin/upgradewatch', 'measure', transactionHash], { env })).stdout);
  assert.equal(report.exit.transactionHash, stages[1].transactionHash);
  assert.equal(report.verdict.transactionHash, stages[2].transactionHash);
  assert.equal(report.reentry.transactionHash, stages[3].transactionHash);
  assert.equal(report.upgradeToExitSeconds, '1');
  assert.equal(report.upgradeToReentrySeconds, '3');
  assert.equal(report.exit.gasUsed, '48879');
  assert.equal(report.exitReaction, null);
  assert.equal(report.exitReactionError, null);

  const fallback = JSON.parse((await run(process.execPath, ['bin/upgradewatch', 'measure', transactionHash], {
    env: { ...env, EXIT_REACT_TX_HASH: transactionHash, LASNA_RPC_URL: env.BASE_SEPOLIA_RPC_URL },
  })).stdout);
  assert.equal(fallback.exitReaction, null);
  assert.match(fallback.exitReactionError, /5318007/);
  assert.deepEqual(fallback.exit, report.exit);
  assert.deepEqual(fallback.reentry, report.reentry);

  const omni = { ...env, LASNA_RPC_URL: `${env.BASE_SEPOLIA_RPC_URL}/lasna`, REACTIVE_ADDRESS: reactive };
  const measured = JSON.parse((await run(process.execPath, ['bin/upgradewatch', 'measure', transactionHash], {
    env: { ...omni, REACTIVE_DEPLOYMENT_BLOCK: '198' },
  })).stdout);
  assert.equal(measured.exitReaction.transactionHash, lasnaStages[0].transactionHash);
  assert.equal(measured.exitReaction.chainId, 5318007);
  assert.equal(measured.exitReaction.eventEmitter.toLowerCase(), reactive.toLowerCase());
  assert.equal(measured.exitReaction.timestamp, '292');
  assert.equal(measured.exitReaction.gasUsed, '48879');
  assert.equal(measured.reentryReaction.transactionHash, lasnaStages[1].transactionHash);
  assert.equal(measured.reentryReactionError, null);

  const hinted = JSON.parse((await run(process.execPath, ['bin/upgradewatch', 'measure', transactionHash], {
    env: { ...omni, EXIT_REACT_TX_HASH: lasnaStages[0].transactionHash, REENTER_REACT_TX_HASH: lasnaStages[0].transactionHash },
  })).stdout);
  assert.deepEqual(hinted.exitReaction, measured.exitReaction);
  assert.equal(hinted.reentryReaction, null);
  assert.match(hinted.reentryReactionError, /no matching Omni callback request/);
  assert.deepEqual(hinted.reentry, report.reentry);

  const dry = JSON.parse((await run(process.execPath, ['app/reviewer.ts', '--dry-run'], { env })).stdout);
  assert.deepEqual(dry.explanation, cli.explanation);

  const client = new Client({ name: 'upgradewatch-test', version: '1.0.0' });
  await client.connect(new StdioClientTransport({ command: process.execPath, args: ['app/mcp.ts'], env }));
  try {
    const { tools } = await client.listTools();
    assert.deepEqual(tools.map(({ name }) => name), ['last_upgrade', 'verdict', 'explain']);
    assert.ok(tools.every((tool) => tool.annotations?.readOnlyHint));
    for (const [name, value] of [['last_upgrade', cli.lastUpgrade], ['verdict', cli.verdict], ['explain', cli.explanation]]) {
      const response = await client.callTool({ name });
      assert.ok(!response.isError && Array.isArray(response.content));
      assert.deepEqual(JSON.parse(response.content[0].text), value);
    }
  } finally {
    await client.close();
  }
  assert.ok([...methods].every((method) => !method.startsWith('eth_send')));
});
