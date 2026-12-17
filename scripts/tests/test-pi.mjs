// Node.js 22.18+ 原生加载 TypeScript；仅使用隔离临时状态和模拟 Pi 事件。
import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import registerBridge from '../../Resources/pi-status-bridge.ts';

const sessionID = '12345678-1234-4abc-8def-1234567890ab';
const dispatchID = 'ctx_a1b2';
const taskID = 'task_a1b2';
const runID = 'run_a1b2';
const workerPreamble = `You are working inside Orca, a multi-agent IDE. You are a dispatched worker.
Your task ID is: ${taskID}
Your Orca session ID is: orca_session_id:${sessionID}
=== CLI COMMANDS ===
orca orchestration send --task-id ${taskID} --dispatch-id ${dispatchID}
=== TASK ===
`;
const workerPrompt = workerPreamble + '检查任务正文\n补充验收条件';
const coordinatorMail = `──── From: COORDINATOR (orca_session_id:${sessionID}) (status) ────
Subject: Continue
不要用这条协调消息替换任务标题。`;

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function waitFor(check) {
    const deadline = Date.now() + 3_000;
    while (!check()) {
        assert.ok(Date.now() < deadline, '隔离 CLI 查询未在预期时间内结束');
        await sleep(10);
    }
}

async function withBridge(run, cli) {
    const directory = mkdtempSync(path.join(tmpdir(), 'panel-pi-bridge-'));
    const previous = Object.fromEntries(['CODEX_STATUS_PANEL_PI_STATE_DIR', 'ORCA_CLI_COMMAND']
        .map((key) => [key, process.env[key]]));
    process.env.CODEX_STATUS_PANEL_PI_STATE_DIR = directory;
    delete process.env.ORCA_CLI_COMMAND;
    const callsPath = path.join(directory, 'calls.jsonl');
    const completedPath = path.join(directory, 'completed.jsonl');
    const lines = (file) => existsSync(file)
        ? readFileSync(file, 'utf8').trim().split('\n').filter(Boolean).map((line) => JSON.parse(line)) : [];
    if (cli) {
        const executable = path.join(directory, 'mock-orca');
        const fixture = {
            dispatch: { ok: true, result: { dispatch: {
                id: dispatchID, task_id: taskID, run_id: runID, assignee_orca_session_id: sessionID,
            } } },
            tasks: { ok: true, result: { runId: runID, tasks: [
                { id: taskID, title: '结构化任务标题', dispatchId: dispatchID },
            ] } },
            ...cli,
        };
        writeFileSync(executable, `#!${process.execPath}
const fs = require('node:fs');
const fixture = ${JSON.stringify(fixture)};
const args = process.argv.slice(2);
fs.appendFileSync(${JSON.stringify(callsPath)}, JSON.stringify(args) + '\\n');
process.on('exit', () => fs.appendFileSync(${JSON.stringify(completedPath)}, JSON.stringify(args) + '\\n'));
const key = args[1] === 'dispatch-show' ? 'dispatch' : 'tasks';
setTimeout(() => {
    if (fixture.exitCode) process.exit(fixture.exitCode);
    process.stdout.write(fixture.large ? 'x'.repeat(300000) : fixture.malformed ? '{broken' : JSON.stringify(fixture[key]));
}, fixture[key + 'Delay'] || 0);
`, { mode: 0o700 });
        process.env.ORCA_CLI_COMMAND = executable;
    }
    const handlers = new Map();
    let name = 'Home';
    const ctx = {
        mode: 'rpc',
        cwd: directory,
        sessionManager: {
            getSessionId: () => sessionID,
            getSessionFile: () => path.join(directory, 'session.jsonl'),
        },
    };
    const emit = (event, data = {}) => handlers.get(event)?.(data, ctx);
    const state = () => JSON.parse(readFileSync(path.join(directory, `${process.pid}.json`), 'utf8'));
    try {
        registerBridge({ getSessionName: () => name, on: (event, handler) => handlers.set(event, handler) });
        emit('session_start');
        await run({
            emit, state,
            rename: (value) => { name = value; emit('session_info_changed', { name }); },
            calls: () => lines(callsPath),
            completed: () => lines(completedPath),
            waitForTitle: async (title) => waitFor(() => state().title === title),
            settleLookup: async (count = 2) => {
                await waitFor(() => lines(completedPath).length >= count);
                await sleep(50);
            },
        });
    } finally {
        emit('session_shutdown');
        for (const [key, value] of Object.entries(previous)) {
            if (value === undefined) delete process.env[key];
            else process.env[key] = value;
        }
        rmSync(directory, { recursive: true, force: true });
    }
}

const titleCases = [
    ['Home 不覆盖用户请求', '那就继续测试库表连接能力', '那就继续测试库表连接能力'],
    ['多行请求', '\n  排查连接问题  \n补充信息', '排查连接问题'],
    ['Orca 管理消息', '[Orca: your live work now, from your Items]\n\n', 'Pi 会话'],
    ['多行管理消息', '[Orca: first line\nsecond line]\n', 'Pi 会话'],
    ['带数组标记的管理消息', '[Orca: inspect [items] before acting.]\n', 'Pi 会话'],
    ['不完整的管理块', '[Orca: internal context\nDo not expose as title', 'Pi 会话'],
    ['管理消息后有请求', '[Orca: internal context]\n\n测试数据库连接', '测试数据库连接'],
    ['多个管理块', '[Orca: context]\n[Orca: more]\n真实请求', '真实请求'],
    ['初始化消息', 'Orca: you were just created. Start your first-run setup.', 'Pi 会话'],
    ['上下文块', '# AGENTS.md instructions\n<INSTRUCTIONS>规则</INSTRUCTIONS>\n<environment_context>环境</environment_context>\n真实请求', '真实请求'],
    ['系统提醒', '<system-reminder>内部提醒</system-reminder>', 'Pi 会话'],
    ['图片标记', '[Image #1] 帮我排查标题\n<image name="example">图像信息</image>', '帮我排查标题'],
    ['仅图片', '<image name="example"/>', 'Pi 会话'],
    ['工具结果', '[From the result of view_image (tool call example):]', 'Pi 会话'],
    ['Markdown 标题', '## 排查标题', '排查标题'],
    ['用户提及 Orca 不被过滤', '帮我检查 Orca 的 Bot 标题', '帮我检查 Orca 的 Bot 标题'],
    ['空请求', ' \n ', 'Pi 会话'],
    ['Unicode 截断', '🙂'.repeat(81), '🙂'.repeat(80)],
    ['普通英文请求', 'Investigate task title parsing', 'Investigate task title parsing'],
    ['普通 From 请求', 'From: investigate the parser\n保留英文请求', 'From: investigate the parser'],
    ['绝对路径请求', '/tmp/example.swift 中的标题解析', '/tmp/example.swift 中的标题解析'],
    ['普通 TASK 标记不拆正文', '解释 === TASK === 的含义', '解释 === TASK === 的含义'],
    ['派发无元数据时取正文', workerPrompt, '检查任务正文'],
    ['派发 CRLF', workerPrompt.replaceAll('\n', '\r\n'), '检查任务正文'],
    ['派发英文正文', workerPreamble + 'Inspect /tmp/example.swift', 'Inspect /tmp/example.swift'],
    ['派发空正文', workerPreamble + '\n ', 'Pi 会话'],
    ['派发缺 TASK 标记', workerPreamble.replace('=== TASK ===\n', ''), 'Pi 会话'],
    ['截断派发', 'You are working inside Orca,', 'Pi 会话'],
    ['截断 TASK 标记', workerPreamble.replace('=== TASK ===\n', '=== TAS'), 'Pi 会话'],
    ['协调信封无任务不泄漏', coordinatorMail, 'Pi 会话'],
    ['Run 协调信封', '──── From: RUN (run:run_a1b2) (reply) ────\n协调回复', 'Pi 会话'],
];
for (const [label, prompt, expected] of titleCases) {
    test(label, () => withBridge(({ emit, state }) => {
        emit('before_agent_start', { prompt });
        assert.equal(state().title, expected);
        assert.equal(state().status, 'running');
    }));
}

test('自定义会话名仅作为兜底，真实请求优先', () => withBridge(({ emit, state, rename }) => {
    rename('TAPD小助手');
    emit('before_agent_start', { prompt: '[Orca: context]' });
    assert.equal(state().title, 'TAPD小助手');
    emit('before_agent_start', { prompt: '检查需求状态' });
    assert.equal(state().title, '检查需求状态');
}));

test('管理轮次和重命名不污染上一真实任务；新请求更新标题', () => withBridge(({ emit, state, rename }) => {
    emit('before_agent_start', { prompt: '检查 MCP 连接' });
    rename('Home');
    assert.equal(state().title, '检查 MCP 连接');
    rename('新的会话名');
    assert.equal(state().title, '检查 MCP 连接');
    emit('agent_settled');
    emit('before_agent_start', { prompt: '[Orca: your live work now]' });
    assert.equal(state().title, '检查 MCP 连接');
    emit('before_agent_start', { prompt: '检查库表连接' });
    emit('ui_prompt_start', { title: '允许执行？' });
    assert.equal(state().title, '检查库表连接');
    assert.equal(state().status, 'waitingForInput');
    emit('ui_prompt_end');
    emit('agent_settled');
    assert.equal(state().title, '检查库表连接');
    assert.equal(state().status, 'completed');
}));

test('会话重置后不沿用旧任务标题', () => withBridge(({ emit, state, rename }) => {
    emit('before_agent_start', { prompt: '旧任务' });
    rename('Home');
    emit('session_start');
    assert.equal(state().title, 'Pi 会话');
    emit('before_agent_start', { prompt: '[Orca: context]' });
    assert.equal(state().title, 'Pi 会话');
}));

test('主聊天和空会话名不会作为任务标题', () => withBridge(({ state, rename }) => {
    for (const name of ['Home', ' home ', '主聊天', '']) {
        rename(name);
        assert.equal(state().title, 'Pi 会话');
    }
}));

test('派发优先结构化 title，严格使用固定参数与本地路由，重复派发不重查', () => withBridge(async ({ emit, state, calls, waitForTitle }) => {
    emit('before_agent_start', { prompt: workerPrompt });
    assert.equal(state().title, '检查任务正文');
    await waitForTitle('结构化任务标题');
    assert.deepEqual(calls(), [
        ['orchestration', 'dispatch-show', '--task', taskID, '--environment', 'local', '--json'],
        ['orchestration', 'task-list', '--run', runID, '--environment', 'local', '--json'],
    ]);
    emit('before_agent_start', { prompt: workerPrompt });
    assert.equal(state().title, '结构化任务标题');
    emit('before_agent_start', { prompt: coordinatorMail });
    assert.equal(state().title, '结构化任务标题');
    emit('before_agent_start', { prompt: 'Follow up on /tmp/example.swift' });
    assert.equal(state().title, 'Follow up on /tmp/example.swift');
    assert.equal(calls().length, 2);
}, {}));

test('完成任务缺省 dispatchId 时仍可按派发关联取标题，并按 Unicode 限长', () => withBridge(async ({ emit, waitForTitle }) => {
    emit('before_agent_start', { prompt: workerPrompt });
    await waitForTitle('🙂'.repeat(80));
}, { tasks: { ok: true, result: { runId: runID, tasks: [
    { id: taskID, title: '🙂'.repeat(81) },
] } } }));

const invalidMetadata = [
    ['错误派发 ID', { dispatch: { ok: true, result: { dispatch: {
        id: 'ctx_bad', task_id: taskID, run_id: runID, assignee_orca_session_id: sessionID,
    } } } }, 1],
    ['错误任务 ID', { dispatch: { ok: true, result: { dispatch: {
        id: dispatchID, task_id: 'task_bad', run_id: runID, assignee_orca_session_id: sessionID,
    } } } }, 1],
    ['错误会话 ID', { dispatch: { ok: true, result: { dispatch: {
        id: dispatchID, task_id: taskID, run_id: runID,
        assignee_orca_session_id: '87654321-4321-4cba-8fed-ba0987654321',
    } } } }, 1],
    ['损坏会话字段', { dispatch: { ok: true, result: { dispatch: {
        id: dispatchID, task_id: taskID, run_id: runID, assignee_orca_session_id: 42,
    } } } }, 1],
    ['非法 Run 参数', { dispatch: { ok: true, result: { dispatch: {
        id: dispatchID, task_id: taskID, run_id: '--environment remote', assignee_orca_session_id: sessionID,
    } } } }, 1],
    ['不同 Run 响应', { tasks: { ok: true, result: { runId: 'run_bad', tasks: [
        { id: taskID, title: '不可展示' },
    ] } } }, 2],
    ['没有目标任务', { tasks: { ok: true, result: { runId: runID, tasks: [
        { id: 'task_bad', title: '不可展示' },
    ] } } }, 2],
    ['重复任务记录', { tasks: { ok: true, result: { runId: runID, tasks: [
        { id: taskID, title: '不可展示一' }, { id: taskID, title: '不可展示二' },
    ] } } }, 2],
    ['任务关联另一派发', { tasks: { ok: true, result: { runId: runID, tasks: [
        { id: taskID, dispatchId: 'ctx_bad', title: '不可展示' },
    ] } } }, 2],
    ['空 title', { tasks: { ok: true, result: { runId: runID, tasks: [
        { id: taskID, title: '  ' },
    ] } } }, 2],
    ['前言污染 title', { tasks: { ok: true, result: { runId: runID, tasks: [
        { id: taskID, title: 'You are working inside Orca, a multi-agent IDE.' },
    ] } } }, 2],
    ['损坏 JSON', { malformed: true }, 1],
    ['超大输出', { large: true }, 1],
    ['CLI 失败', { exitCode: 1 }, 1],
];
for (const [label, fixture, count] of invalidMetadata) {
    test(`元数据回退：${label}`, () => withBridge(async ({ emit, state, calls, settleLookup }) => {
        emit('before_agent_start', { prompt: workerPrompt });
        // 超限子进程被 SIGKILL，不能等待它写正常退出标记。
        if (fixture.large) await sleep(1_800);
        else await settleLookup(count);
        assert.equal(state().title, '检查任务正文');
        assert.equal(calls().length, count);
        emit('before_agent_start', { prompt: workerPrompt });
        emit('before_agent_start', { prompt: coordinatorMail });
        assert.equal(state().title, '检查任务正文');
        assert.equal(calls().length, count);
    }, fixture));
}

test('晚到元数据不覆盖普通新请求或重置后的会话', () => withBridge(async ({ emit, state, settleLookup }) => {
    emit('before_agent_start', { prompt: workerPrompt });
    emit('before_agent_start', { prompt: '新请求：检查 /tmp/new.swift' });
    await settleLookup();
    assert.equal(state().title, '新请求：检查 /tmp/new.swift');
    emit('session_start');
    emit('before_agent_start', { prompt: workerPrompt });
    emit('session_start');
    await settleLookup(4);
    assert.equal(state().title, 'Pi 会话');
}, { tasksDelay: 100 }));

test('独立 UI 新任务不被旧派发的晚到元数据覆盖', () => withBridge(async ({ emit, state, settleLookup }) => {
    emit('before_agent_start', { prompt: workerPrompt });
    emit('agent_settled');
    emit('ui_prompt_start', { title: '新操作确认' });
    assert.equal(state().title, '新操作确认');
    assert.equal(state().status, 'waitingForInput');
    await settleLookup();
    assert.equal(state().title, '新操作确认');
    assert.equal(state().status, 'waitingForInput');
    emit('ui_prompt_end');
    assert.equal(state().status, 'idle');
    assert.equal(state().title, '新操作确认');
}, { tasksDelay: 100 }));

test('活动 agent 内嵌套 UI 提示不取消结构化标题查询', () => withBridge(async ({ emit, state, settleLookup }) => {
    emit('before_agent_start', { prompt: workerPrompt });
    emit('ui_prompt_start', { title: '外层确认' });
    emit('ui_prompt_start', { title: '内层确认' });
    await settleLookup();
    assert.equal(state().title, '结构化任务标题');
    assert.equal(state().status, 'waitingForInput');
    emit('ui_prompt_end');
    assert.equal(state().status, 'waitingForInput');
    assert.equal(state().title, '结构化任务标题');
    emit('ui_prompt_end');
    assert.equal(state().status, 'running');
    assert.equal(state().title, '结构化任务标题');
}, { tasksDelay: 100 }));

test('协调消息和查询中的重复派发不会取消结构化标题', () => withBridge(async ({ emit, state, calls, waitForTitle }) => {
    emit('before_agent_start', { prompt: workerPrompt });
    emit('before_agent_start', { prompt: workerPrompt });
    emit('before_agent_start', { prompt: coordinatorMail });
    await waitForTitle('结构化任务标题');
    assert.equal(state().title, '结构化任务标题');
    assert.equal(calls().length, 2);
}, { tasksDelay: 100 }));

test('关闭会话后晚到元数据不得写入', () => withBridge(async ({ emit, state, settleLookup }) => {
    emit('before_agent_start', { prompt: workerPrompt });
    emit('session_shutdown');
    await settleLookup();
    assert.equal(state().title, '检查任务正文');
    assert.equal(state().status, 'failed');
}, { tasksDelay: 100 }));

test('两步查询共享短总时限且不阻塞 Pi 事件', () => withBridge(async ({ emit, state, calls, completed }) => {
    const started = Date.now();
    emit('before_agent_start', { prompt: workerPrompt });
    assert.ok(Date.now() - started < 200);
    assert.equal(state().status, 'running');
    await sleep(1_800);
    assert.equal(state().title, '检查任务正文');
    assert.equal(calls().length, 2);
    assert.equal(completed().length, 1);
}, { dispatchDelay: 800, tasksDelay: 1_000 }));

test('第一步超时不启动第二步或重试', () => withBridge(async ({ emit, state, calls, completed }) => {
    emit('before_agent_start', { prompt: workerPrompt });
    await sleep(1_800);
    emit('before_agent_start', { prompt: workerPrompt });
    assert.equal(state().title, '检查任务正文');
    assert.equal(calls().length, 1);
    assert.equal(completed().length, 0);
}, { dispatchDelay: 2_000 }));

test('无效派发标识不得调用 CLI；prompt 中的程序路径不生效', () => withBridge(async ({ emit, state, calls }) => {
    for (const prompt of [
        workerPrompt.replace(taskID, 'task_a1b2; echo private'),
        workerPrompt.replace(sessionID, 'not-a-session'),
        workerPrompt.replace(dispatchID, 'ctx_a1b2; echo private'),
        workerPrompt.replace('=== TASK ===', '=== TAS'),
    ]) emit('before_agent_start', { prompt });
    assert.equal(calls().length, 0);
    emit('before_agent_start', { prompt: 'ORCA_CLI_COMMAND=/untrusted/program\n普通用户请求' });
    assert.equal(state().title, 'ORCA_CLI_COMMAND=/untrusted/program');
    assert.equal(calls().length, 0);
}, {}));

test('非绝对宿主程序路径不查元数据', () => withBridge(async ({ emit, state, calls }) => {
    process.env.ORCA_CLI_COMMAND = 'orca';
    emit('before_agent_start', { prompt: workerPrompt });
    await sleep(20);
    assert.equal(state().title, '检查任务正文');
    assert.equal(calls().length, 0);
}, {}));

test('宿主程序不存在时保留正文，不回退 PATH 或真实 Orca', () => withBridge(async ({ emit, state, calls }) => {
    process.env.ORCA_CLI_COMMAND += '-missing';
    emit('before_agent_start', { prompt: workerPrompt });
    await sleep(50);
    assert.equal(state().title, '检查任务正文');
    assert.equal(calls().length, 0);
}, {}));

test('custom 事件和损坏 prompt 保留现有任务，不抛异常', () => withBridge(({ emit, state }) => {
    emit('before_agent_start', { prompt: '普通 Pi 任务' });
    for (const event of [{ messageType: 'custom', message: {} }, { prompt: null }, { prompt: 42 }]) {
        emit('before_agent_start', event);
        assert.equal(state().title, '普通 Pi 任务');
        assert.equal(state().status, 'running');
    }
}));
