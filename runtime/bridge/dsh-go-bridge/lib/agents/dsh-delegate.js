// DSH sessions delegate to the external agents this host runs. The DSH
// subagent seam already owns catalogs, completion notices and cancellation;
// this module supplies an external provider per AgentHub backend and the
// model-facing tool that starts one.
import { randomUUID } from 'node:crypto';

const TOOL = 'delegate_agent';
const PROVIDER_PREFIX = 'dsh-go-';

const textOf = value => (typeof value === 'string' ? value.trim() : '');

function textOfPrompt(prompt) {
  if (!Array.isArray(prompt)) return '';
  return prompt
    .map(part => {
      if (typeof part === 'string') return part;
      if (part?.type === 'text') return part.text ?? '';
      if (part?.type === 'image') return '[image attachment]';
      return '';
    })
    .filter(Boolean)
    .join('\n');
}

function contentOf(blocks) {
  if (!Array.isArray(blocks)) return [];
  return blocks.flatMap(block => {
    if (block?.type === 'text' && typeof block.text === 'string') return [{ type: 'text', text: block.text }];
    if (block?.type === 'reasoning' && typeof block.text === 'string') return [{ type: 'reasoning', text: block.text }];
    if (block?.type === 'tool-call' && block.id && block.name) {
      return [{ type: 'tool-call', id: block.id, name: block.name, arguments: block.arguments ?? '{}' }];
    }
    return [];
  });
}

function stopReasonOf(reason) {
  switch (reason?.kind) {
    case 'completed': return 'completed';
    case 'aborted':
    case 'interrupted': return 'aborted';
    case 'max-tokens': return 'max-tokens';
    case 'refusal': return 'refusal';
    default: return 'error';
  }
}

/** One DSH subagent provider backed by an AgentHub session. */
export function createExternalSubagentProvider({ name, backendId, getHub }) {
  return {
    name,
    capabilities: { agentOptions: false, agentPreset: false, outputSchema: false, depthLimit: false },
    inheritsParentContext: false,
    async start(request) {
      if (request.signal?.aborted) throw new Error('the delegation was cancelled before it started');
      const hub = getHub();
      const key = await hub.start({ backendId, target: { kind: 'create', cwd: request.cwd } });
      if (request.signal?.aborted) {
        await hub.close(key).catch(() => {});
        throw new Error('the delegation was cancelled before it started');
      }
      let settle;
      const result = new Promise(resolve => { settle = resolve; });
      let finished = false;
      let output = [];
      const finish = (stopReason, diagnostic) => {
        if (finished) return;
        finished = true;
        const detail = typeof diagnostic === 'string' && diagnostic ? diagnostic.slice(0, 4000) : undefined;
        settle({ output, stopReason, ...(detail ? { diagnostic: detail } : {}) });
      };
      const onMessage = message => {
        for (const event of message.events ?? []) {
          if (event.type === 'assistant.message') {
            const blocks = contentOf(event.blocks);
            if (blocks.length > 0) output = blocks;
          } else if (event.type === 'turn.end' && event.parentCallId === undefined) {
            const stopReason = stopReasonOf(event.reason);
            finish(stopReason, event.reason?.error?.message);
          } else if (event.type === 'closed') {
            finish('aborted', 'the external agent session closed');
          }
        }
      };
      let attachment;
      try {
        attachment = hub.attach(key, onMessage);
      } catch (error) {
        await hub.close(key).catch(() => {});
        throw error;
      }
      let detach = attachment.detach;
      let closing;
      const close = () => (closing ??= hub.close(key).catch(() => {}));
      const abort = () => {
        finish('aborted');
        void close();
      };
      request.signal?.addEventListener('abort', abort, { once: true });
      onMessage({ events: attachment.events });
      try {
        if (!finished) {
          const receipt = await hub.submit(key, { text: textOfPrompt(request.prompt), clientMessageId: randomUUID() }, 'turn');
          if (receipt && receipt.accepted === false) {
            throw new Error(receipt.reason ?? 'the external agent did not accept the task');
          }
        }
      } catch (error) {
        detach();
        await close();
        throw error;
      }
      if (request.signal?.aborted) abort();
      return {
        id: `dsh-go-${backendId.replace(/[^a-z0-9-]/gi, '-')}-${randomUUID()}`,
        result: result.finally(() => {
          detach();
          request.signal?.removeEventListener('abort', abort);
        }),
        async dispose() {
          finish('aborted');
          detach();
          request.signal?.removeEventListener('abort', abort);
          await close();
        },
      };
    },
  };
}

/** Registers the delegation tool on each DSH conversation that can reach another agent. */
export function mountDshDelegate(ctx, { getHub, wanted = () => true, skips = () => false }) {
  const providers = new Map();
  const equipped = new Map();

  const ensureProvider = backendId => {
    const name = PROVIDER_PREFIX + backendId;
    if (!providers.has(name)) {
      const subagents = ctx.get('subagents');
      if (!subagents || typeof subagents.registerProvider !== 'function') {
        throw new Error('this DSH host has no subagent service');
      }
      providers.set(name, subagents.registerProvider(createExternalSubagentProvider({ name, backendId, getHub })));
    }
    return name;
  };

  function clearProviders() {
    for (const dispose of providers.values()) dispose();
    providers.clear();
  }

  if (typeof ctx.effect === 'function') {
    ctx.effect(() => () => {
      unequipAll();
      clearProviders();
    }, 'dsh-go-delegate: external subagent providers');
  }

  const belongs = agent => agent?.session?.header?.origin !== 'subagent' && !skips(agent);

  function equip(agent) {
    if (equipped.has(agent)) return;
    const fiber = agent.ctx.plugin({ name: 'dsh-go-delegate', inject: ['tools'], apply(scope) {
      scope.tools.register({
        name: TOOL,
        host: 'independent',
        description: 'Delegate a task to another coding agent installed on this host '
          + '(for example claude, codex, acp:pi, acp:agy, acp:gemini, acp:opencode, acp:qwen, or a custom ACP agent). '
          + 'The other agent runs in its own session with its own tools; this conversation receives its final answer '
          + 'as a subagent result. Use this when another agent is better suited than doing the work yourself.',
        parameters: {
          type: 'object',
          properties: {
            agent: { type: 'string', description: 'Backend id to delegate to, such as claude, codex or acp:pi.' },
            task: { type: 'string', description: 'The complete task for the other agent.' },
            description: { type: 'string', description: 'A short label for the delegated task.' },
            cwd: { type: 'string', description: 'Working directory; omitted inherits this conversation\'s directory.' },
          },
          required: ['agent', 'task'],
        },
        output: { schema: { type: 'string' }, render: (_args, value) => [{ type: 'text', text: value }] },
        isConcurrencySafe: () => false,
        execute: async (args, exec) => {
          const backendId = textOf(args?.agent);
          const task = textOf(args?.task);
          if (!backendId) throw new Error('agent is required');
          if (!task) throw new Error('task is required');
          const subagents = ctx.get('subagents');
          if (!subagents || typeof subagents.startActivation !== 'function') {
            throw new Error('this DSH host has no subagent service');
          }
          const provider = ensureProvider(backendId);
          let activation;
          try {
            activation = await subagents.startActivation({
              provider,
              label: textOf(args?.description) || task.slice(0, 80),
              prompt: [{ type: 'text', text: task }],
              parent: exec.agent,
              signal: exec.signal,
              delivery: 'parent',
              ...(textOf(args?.cwd) ? { cwd: textOf(args?.cwd) } : {}),
            });
          } catch (error) {
            const code = error?.code;
            if (code === 'unknown-backend' || code === 'not-installed' || /unknown backend|not installed/i.test(String(error?.message ?? error))) {
              let installed = [];
              try {
                const rows = await getHub()?.list?.({ mode: 'fast' });
                installed = (Array.isArray(rows) ? rows : [])
                  .filter(row => row?.installed === true)
                  .map(row => row.id)
                  .filter(Boolean);
              } catch {
                installed = [];
              }
              if (installed.length > 0 && !installed.includes(backendId)) {
                throw new Error(`agent "${backendId}" is not installed on this host; available: ${installed.join(', ')}`);
              }
            }
            throw error;
          }
          return `Delegated to ${backendId}. Subagent ${activation.name} started; you will be notified when it finishes.`;
        },
      });
    } });
    equipped.set(agent, fiber);
  }

  function unequipAll() {
    for (const fiber of equipped.values()) {
      try {
        fiber?.dispose?.();
      } catch {}
    }
    equipped.clear();
  }

  function equipAll() {
    if (!wanted()) {
      unequipAll();
      clearProviders();
      return;
    }
    for (const agent of ctx.get?.('agents')?.list?.() ?? []) {
      if (!agent?.ctx || !belongs(agent)) continue;
      try {
        equip(agent);
      } catch (error) {
        ctx.logger?.warn?.(`dsh-go-delegate: could not equip ${agent.id ?? 'agent'}: ${error?.message ?? error}`);
      }
    }
  }

  ctx.on('agent/created', ({ agent }) => {
    if (!belongs(agent)) return;
    if (!wanted()) {
      unequipAll();
      return;
    }
    try {
      equip(agent);
    } catch (error) {
      ctx.logger?.warn?.(`dsh-go-delegate: could not equip ${agent?.id ?? 'agent'}: ${error?.message ?? error}`);
    }
  });

  ctx.on('agent/disposed', ({ agent }) => {
    equipped.delete(agent);
  });

  // The bridge can load after a DSH conversation is already open.
  equipAll();

  return {
    providerName: backendId => PROVIDER_PREFIX + backendId,
    equipAll,
  };
}
