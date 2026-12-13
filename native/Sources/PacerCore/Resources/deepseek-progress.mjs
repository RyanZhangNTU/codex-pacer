// Codex Pacer DeepSeek progress reporter. Pacer replaces this file when it updates and removes it when reporting is turned off.
import { lstatSync, readFileSync } from 'node:fs';

const flag = new URL('enabled', import.meta.url);
// PacerCore's ProgressPrompt.toolDescription, shared by every module.
const instructions = "The user turned on Pacer's progress ring and asks you to report your best estimate of how much of their current request is done with this tool: first, before or with your first other tool call, even if the estimate is still low; again whenever you make progress; and before you stop to wait for background work or for the user. Send each report in the same batch as your other tool calls. Always give a whole number from 0 to 100, and lower it if the work turns out larger. Skip replies that need no tools.";
// PacerCore's ProgressPrompt.acknowledgement: the receipt Pacer reads, and a nudge for the next report.
const accepted = "pacer-progress:accepted. Report again as soon as you make more progress.";
const tool = {
    name: 'report_progress',
    description: instructions,
    inputSchema: {
        type: 'object', properties: { percent: { type: 'integer', minimum: 0, maximum: 100 } },
        required: ['percent'], additionalProperties: false,
    },
    annotations: { readOnlyHint: true, openWorldHint: false },
};

function enabled() {
    try {
        const facts = lstatSync(flag);
        return facts.isFile() && facts.size === 3 && readFileSync(flag, 'utf8') === 'on\n';
    } catch {
        return false;
    }
}

function write(reply) {
    process.stdout.write(JSON.stringify(reply) + '\n');
}

const requestPrefix = /^[ \t\r]*\{[ \t\r]*(?:"(?:jsonrpc|method)"[ \t\r]*:[ \t\r]*"[^"\\\x00-\x1f]{0,64}"[ \t\r]*,[ \t\r]*)*"id"[ \t\r]*:[ \t\r]*(?:-?(?:0|[1-9][0-9]{0,14})|"[A-Za-z0-9._:-]{1,256}")[ \t\r]*,/;

function rejectOversized(line) {
    // Match one character per byte, then decode only through the top-level id.
    const match = requestPrefix.exec(line.toString('latin1', 0, 4096));
    if (!match) return;
    let id;
    try {
        const prefix = new TextDecoder('utf-8', { fatal: true }).decode(line.subarray(0, match[0].length - 1));
        id = JSON.parse(prefix + '}').id;
    } catch { return; }
    write({ jsonrpc: '2.0', id, error: { code: -32600, message: 'Request too large' } });
}

function respond(line) {
    let request;
    try { request = JSON.parse(line); } catch { return; }
    if (request?.jsonrpc !== '2.0' || !['number', 'string'].includes(typeof request.id)) return;
    const reply = { jsonrpc: '2.0', id: request.id };
    const active = enabled();
    switch (request.method) {
        case 'initialize': {
            const version = request.params?.protocolVersion;
            const supported = ['2024-11-05', '2025-03-26', '2025-06-18', '2025-11-25'];
            reply.result = {
                protocolVersion: supported.includes(version) ? version : '2025-06-18',
                capabilities: { tools: {} }, serverInfo: { name: 'pacer_progress', version: '2.0.0' },
                ...(active ? { instructions } : {}),
            };
            break;
        }
        case 'ping': reply.result = {}; break;
        case 'tools/list': reply.result = { tools: active ? [tool] : [] }; break;
        case 'tools/call': {
            const args = request.params?.arguments;
            const valid = active && request.params?.name === tool.name && args && Object.keys(args).length === 1 &&
                Number.isInteger(args.percent) && args.percent >= 0 && args.percent <= 100;
            const message = valid ? accepted : active ? 'Expected an integer from 0 to 100.' : 'Pacer task progress is disabled.';
            reply.result = { content: [{ type: 'text', text: message }], isError: !valid };
            break;
        }
        default: reply.error = { code: -32601, message: 'Method not found' };
    }
    write(reply);
}

const limit = 1024 * 1024;
// The extra byte marks an oversized line; the rest of that line is skipped.
const pending = Buffer.alloc(limit + 1);
let length = 0;
for await (const chunk of process.stdin) {
    let start = 0;
    while (start < chunk.length) {
        const end = chunk.indexOf(10, start);
        if (length <= limit) length += chunk.copy(pending, length, start, end < 0 ? chunk.length : end);
        if (end < 0) break;
        if (length > limit) rejectOversized(pending);
        else respond(pending.subarray(0, length));
        length = 0;
        start = end + 1;
    }
}
