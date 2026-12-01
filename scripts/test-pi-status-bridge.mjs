// Node.js 22.18+ 原生加载 TypeScript；仅使用隔离临时状态和模拟 Pi 事件。
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import registerBridge from '../Resources/pi-status-bridge.ts';

function withBridge(run) {
    const directory = mkdtempSync(path.join(tmpdir(), 'panel-pi-bridge-'));
    const previous = process.env.CODEX_STATUS_PANEL_PI_STATE_DIR;
    process.env.CODEX_STATUS_PANEL_PI_STATE_DIR = directory;
    const handlers = new Map();
    let name = 'Home';
    const ctx = {
        mode: 'rpc',
        cwd: directory,
        sessionManager: {
            getSessionId: () => '12345678-1234-4abc-8def-1234567890ab',
            getSessionFile: () => path.join(directory, 'session.jsonl'),
        },
    };
    const emit = (event, data = {}) => handlers.get(event)?.(data, ctx);
    const state = () => JSON.parse(readFileSync(path.join(directory, `${process.pid}.json`), 'utf8'));
    try {
        registerBridge({ getSessionName: () => name, on: (event, handler) => handlers.set(event, handler) });
        emit('session_start');
        run({ emit, state, rename: (value) => { name = value; emit('session_info_changed', { name }); } });
    } finally {
        emit('session_shutdown');
        if (previous === undefined) delete process.env.CODEX_STATUS_PANEL_PI_STATE_DIR;
        else process.env.CODEX_STATUS_PANEL_PI_STATE_DIR = previous;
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
