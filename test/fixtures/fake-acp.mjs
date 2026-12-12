// A fake ACP agent for tests: answers initialize/session/new/set_model/prompt over stdio.
import readline from 'node:readline';
const send = (m) => process.stdout.write(JSON.stringify({ jsonrpc: '2.0', ...m }) + '\n');
let next = 1000;
const waiting = new Map();
const ask = (method, params) => new Promise((r) => { const id = next++; waiting.set(id, r); send({ id, method, params }); });
const update = (sessionId, u) => send({ method: 'session/update', params: { sessionId, update: u } });
let model = 'agy-fast';
readline.createInterface({ input: process.stdin }).on('line', async (line) => {
  const m = JSON.parse(line);
  if (m.id !== undefined && !m.method) return waiting.get(m.id)?.(m.result);
  const p = m.params ?? {};
  switch (m.method) {
    case 'initialize':
      return send({ id: m.id, result: { protocolVersion: 1, agentCapabilities: {}, authMethods: [] } });
    case 'session/new':
      return send({ id: m.id, result: { sessionId: 's1', models: { currentModelId: model, availableModels: [{ modelId: 'agy-fast' }, { modelId: 'agy-pro' }] } } });
    case 'session/set_model':
      if (p.modelId === 'nope') return send({ id: m.id, error: { code: -32602, message: 'unknown model' } });
      model = p.modelId;
      return send({ id: m.id, result: {} });
    case 'session/prompt': {
      const text = p.prompt[0].text;
      update('s1', { sessionUpdate: 'agent_thought_chunk', content: { type: 'text', text: 'thinking…' } });
      update('s1', { sessionUpdate: 'tool_call', toolCallId: 't1', title: 'Edit a.txt', kind: 'edit', status: 'pending' });
      const r = await ask('session/request_permission', {
        sessionId: 's1',
        toolCall: { toolCallId: 't1', title: 'Edit a.txt', kind: 'edit' },
        options: [{ optionId: 'yes', name: 'Allow', kind: 'allow_once' }, { optionId: 'no', name: 'Reject', kind: 'reject_once' }],
      });
      const ok = r?.outcome?.optionId === 'yes';
      update('s1', { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: `model=${model} ` } });
      update('s1', { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: `${ok ? 'edited' : 'denied'} ${/TASK:\n(.*)/.exec(text)?.[1] ?? text.slice(-20)}` } });
      return send({ id: m.id, result: { stopReason: 'end_turn' } });
    }
    default:
      if (m.id !== undefined) send({ id: m.id, error: { code: -32601, message: 'nope' } });
  }
});
