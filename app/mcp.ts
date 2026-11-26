import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { json, message, openReader } from './chain.ts';
import type { Reader } from './chain.ts';

const server = new McpServer({ name: 'upgradewatch', version: '1.0.0' });
const tools = [
  ['last_upgrade', 'Read the latest enrolled vault upgrade on Base Sepolia.'],
  ['verdict', 'Read the signed verdict and score for the active upgrade.'],
  ['explain', 'Score the active implementation locally and report its influential bytecode features.'],
] as const;

let reader: Reader | undefined;
for (const [name, description] of tools) {
  server.registerTool(name, { description, annotations: { readOnlyHint: true, openWorldHint: true } }, async () => {
    try {
      reader ??= await openReader();
      const state = await reader.snapshot();
      const result = name === 'last_upgrade' ? await reader.lastUpgrade(state) : await reader[name](state);
      return { content: [{ type: 'text' as const, text: json(result) }] };
    } catch (error) {
      return { isError: true, content: [{ type: 'text' as const, text: message(error) }] };
    }
  });
}

await server.connect(new StdioServerTransport());
