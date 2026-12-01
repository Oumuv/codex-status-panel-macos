import {
    chmodSync,
    mkdirSync,
    readdirSync,
    renameSync,
    statSync,
    unlinkSync,
    writeFileSync,
} from "node:fs";
import { execFile } from "node:child_process";
import { homedir } from "node:os";
import path from "node:path";
import type {
    AgentActivityOutcome,
    ExtensionAPI,
    ExtensionContext,
} from "@earendil-works/pi-coding-agent";

type PanelStatus = "idle" | "running" | "waitingForInput" | "completed" | "failed";

interface PanelState {
    schemaVersion: 1;
    source: "pi";
    pid: number;
    sessionId: string;
    sessionFile?: string;
    mode: string;
    cwd: string;
    title: string;
    status: PanelStatus;
    startedAt: string;
    stateChangedAt: string;
    heartbeatAt: string;
}

const HEARTBEAT_INTERVAL_MS = 5_000;
const STATE_FILE_RETENTION_MS = 10 * 60 * 1_000;
const MAX_TITLE_LENGTH = 80;
const ORCA_LOOKUP_TIMEOUT_MS = 1_500;

function isOrcaWorkerPrompt(prompt: string): boolean {
    return /^You are working (?:inside|in) Orca,/.test(prompt.trimStart());
}

function workerAssignment(prompt: string) {
    if (!isOrcaWorkerPrompt(prompt)) return undefined;
    const boundary = /^=== TASK ===\r?$/m.exec(prompt);
    if (!boundary) return undefined;
    const header = prompt.slice(0, boundary.index);
    const taskID = /^Your task ID is: (task_[a-f0-9]{1,64})\r?$/m.exec(header)?.[1];
    const sessionID = /^Your Orca session ID is: orca_session_id:([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})\r?$/im.exec(header)?.[1].toLowerCase();
    const dispatchID = /--dispatch-id (ctx_[a-f0-9]{1,64})(?=\s|$)/.exec(header)?.[1];
    return taskID && sessionID && dispatchID ? { taskID, sessionID, dispatchID } : undefined;
}

async function orcaTaskTitle(assignment: NonNullable<ReturnType<typeof workerAssignment>>): Promise<string | undefined> {
    // 仅使用宿主提供的本机程序；prompt 只能提供经过格式校验的 ID。
    const executable = process.env.ORCA_CLI_COMMAND;
    if (!executable || !path.isAbsolute(executable)) return undefined;
    const deadline = Date.now() + ORCA_LOOKUP_TIMEOUT_MS;
    async function query(args: string[]) {
        const timeout = deadline - Date.now();
        if (timeout <= 0) return undefined;
        return new Promise<any>((resolve) => {
            execFile(executable!, ["orchestration", ...args, "--environment", "local", "--json"], {
                timeout,
                maxBuffer: 256 * 1_024,
                killSignal: "SIGKILL",
                windowsHide: true,
            }, (error, stdout) => {
                if (error) return resolve(undefined);
                try { resolve(JSON.parse(stdout)); } catch { resolve(undefined); }
            });
        });
    }
    const dispatch = await query(["dispatch-show", "--task", assignment.taskID]);
    const record = dispatch?.result?.dispatch;
    if (dispatch?.ok !== true || record?.id !== assignment.dispatchID
        || record.task_id !== assignment.taskID
        || typeof record.assignee_orca_session_id !== "string"
        || record.assignee_orca_session_id.toLowerCase() !== assignment.sessionID
        || typeof record.run_id !== "string" || !/^run_[a-f0-9]{1,64}$/.test(record.run_id)) return undefined;
    const response = await query(["task-list", "--run", record.run_id]);
    if (response?.ok !== true || response.result?.runId !== record.run_id
        || !Array.isArray(response.result.tasks)) return undefined;
    const tasks = response.result.tasks.filter((task: any) => task?.id === assignment.taskID);
    const task = tasks.length === 1 ? tasks[0] : undefined;
    if (!task || (task.dispatchId !== undefined && task.dispatchId !== assignment.dispatchID)
        || typeof task.title !== "string" || isOrcaWorkerPrompt(task.title)) return undefined;
    return compactTitle(task.title);
}

function stateDirectory(): string {
    const override = process.env.CODEX_STATUS_PANEL_PI_STATE_DIR?.trim();
    if (override) return override;
    return path.join(
        homedir(),
        "Library",
        "Application Support",
        "io.github.mayday-materials.codex-status-panel",
        "pi-sessions",
    );
}

function compactTitle(value: string): string | undefined {
    const title = value.replace(/\s+/g, " ").trim();
    return title ? Array.from(title).slice(0, MAX_TITLE_LENGTH).join("") : undefined;
}

function sessionTitle(name: string | undefined): string {
    const title = name && compactTitle(name);
    // Orca Bot 的主聊天常用 Home；这是容器名，不是任务内容。
    return title && !/^(home|主聊天)$/i.test(title) ? title : "Pi 会话";
}

function titleFromPrompt(prompt: string): string | undefined {
    // Orca 信封整条都是控制消息；普通英文 From: 请求不受影响。
    if (/^──── From: [^\r\n]+ \((?:orca_session_id:[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}|run:run_[a-f0-9]+)\) \((?:status|question|reply|handoff|escalation|worker_done)\) ────(?:\r?\n|$)/i.test(prompt.trimStart())) return undefined;
    if (isOrcaWorkerPrompt(prompt)) {
        const boundary = /^=== TASK ===\r?$/m.exec(prompt);
        if (!boundary) return undefined;
        prompt = prompt.slice(boundary.index + boundary[0].length);
    }
    // 只去除明确的宿主上下文块，保留同一 prompt 中后续的真实用户请求。
    const text = prompt
        .replace(/^\s*\[Orca:[\s\S]*?\](?=\s*(?:\r?\n|$))/gim, "")
        .replace(/<(environment_context|system-reminder|INSTRUCTIONS)\b[^>]*>[\s\S]*?<\/\1>/gi, "")
        .replace(/<image\b[^>]*>[\s\S]*?<\/image>/gi, "")
        .replace(/<image\b[^>]*\/?>/gi, "");
    // 不完整的宿主块宁可不提取，也不能把后续内部说明误当用户请求。
    if (/^\s*\[Orca:/i.test(text)) return undefined;
    const line = text
        .split(/\r?\n/)
        .map((value) => value.trim())
        .filter((value) => !/^#\s*(AGENTS\.md instructions|Files mentioned by the user)|^##\s*My request for Codex:|^\[From the result of |^Orca:|^\[Orca:/i.test(value))
        .map((value) => value.replace(/^(?:\[Image #\d+\]\s*)+/i, "").replace(/^#{1,6}\s+/, ""))
        .find((value) => value.length > 0);
    return line ? compactTitle(line) : undefined;
}

export default function (pi: ExtensionAPI) {
    const directory = stateDirectory();
    const outputPath = path.join(directory, `${process.pid}.json`);
    const temporaryPath = `${outputPath}.tmp`;
    let state: PanelState | undefined;
    let heartbeat: ReturnType<typeof setInterval> | undefined;
    let agentActive = false;
    let promptDepth = 0;
    let outcome: AgentActivityOutcome = "completed";
    let userTaskTitle: string | undefined;
    let titleRevision = 0;
    let currentDispatchID: string | undefined;
    const queriedDispatches = new Set<string>();

    function reportWriteFailure(error: unknown): void {
        const detail = error instanceof Error ? error.message : String(error);
        process.stderr.write(`pi-status-bridge: 无法写入 ${outputPath}：${detail}\n`);
    }

    function prepareStateDirectory(): void {
        mkdirSync(directory, { recursive: true, mode: 0o700 });
        chmodSync(directory, 0o700);
        const cutoff = Date.now() - STATE_FILE_RETENTION_MS;
        for (const entry of readdirSync(directory, { withFileTypes: true })) {
            if (!entry.isFile() || !/^\d+\.json(?:\.tmp)?$/.test(entry.name)) continue;
            const candidate = path.join(directory, entry.name);
            try {
                if (statSync(candidate).mtimeMs < cutoff) unlinkSync(candidate);
            } catch (error) {
                if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
            }
        }
    }

    function writeState(): void {
        if (!state) return;
        try {
            prepareStateDirectory();
            writeFileSync(temporaryPath, `${JSON.stringify(state)}\n`, {
                encoding: "utf8",
                mode: 0o600,
            });
            chmodSync(temporaryPath, 0o600);
            renameSync(temporaryPath, outputPath);
        } catch (error) {
            reportWriteFailure(error);
        }
    }

    function ensureState(ctx: ExtensionContext): PanelState {
        const now = new Date().toISOString();
        if (!state) {
            state = {
                schemaVersion: 1,
                source: "pi",
                pid: process.pid,
                sessionId: ctx.sessionManager.getSessionId(),
                sessionFile: ctx.sessionManager.getSessionFile(),
                mode: ctx.mode,
                cwd: ctx.cwd,
                title: sessionTitle(pi.getSessionName()),
                status: "idle",
                startedAt: now,
                stateChangedAt: now,
                heartbeatAt: now,
            };
        } else {
            state.sessionId = ctx.sessionManager.getSessionId();
            state.sessionFile = ctx.sessionManager.getSessionFile();
            state.mode = ctx.mode;
            state.cwd = ctx.cwd;
        }
        return state;
    }

    function updateStatus(
        ctx: ExtensionContext,
        status: PanelStatus,
        options: { title?: string; startsTask?: boolean } = {},
    ): void {
        const current = ensureState(ctx);
        const now = new Date().toISOString();
        if (options.title) current.title = options.title;
        if (options.startsTask) current.startedAt = now;
        if (current.status !== status || options.startsTask) {
            current.status = status;
            current.stateChangedAt = now;
        }
        current.heartbeatAt = now;
        writeState();
    }

    function startHeartbeat(ctx: ExtensionContext): void {
        if (heartbeat) clearInterval(heartbeat);
        heartbeat = setInterval(() => {
            if (!state || (!agentActive && promptDepth === 0)) return;
            ensureState(ctx).heartbeatAt = new Date().toISOString();
            writeState();
        }, HEARTBEAT_INTERVAL_MS);
    }

    function stopHeartbeat(): void {
        if (!heartbeat) return;
        clearInterval(heartbeat);
        heartbeat = undefined;
    }

    pi.on("session_start", (_event, ctx) => {
        agentActive = false;
        promptDepth = 0;
        outcome = "completed";
        state = undefined;
        userTaskTitle = undefined;
        titleRevision += 1;
        currentDispatchID = undefined;
        queriedDispatches.clear();
        updateStatus(ctx, "idle");
        startHeartbeat(ctx);
    });

    pi.on("session_info_changed", (event, ctx) => {
        // 自动命名/重命名不得把本轮任务重新覆盖为 Home 或会话名。
        if (userTaskTitle) return;
        ensureState(ctx).title = sessionTitle(event.name);
        writeState();
    });

    pi.on("before_agent_start", (event, ctx) => {
        agentActive = true;
        promptDepth = 0;
        outcome = "completed";
        const prompt = "prompt" in event && typeof event.prompt === "string" ? event.prompt : "";
        const title = titleFromPrompt(prompt);
        const assignment = workerAssignment(prompt);
        if (assignment ? assignment.dispatchID !== currentDispatchID : title !== undefined) {
            titleRevision += 1;
            currentDispatchID = assignment?.dispatchID;
            userTaskTitle = title ?? userTaskTitle;
        }
        updateStatus(ctx, "running", {
            title: userTaskTitle ?? sessionTitle(pi.getSessionName()),
            startsTask: true,
        });
        if (assignment && !queriedDispatches.has(assignment.dispatchID)) {
            queriedDispatches.add(assignment.dispatchID);
            const revision = titleRevision;
            void orcaTaskTitle(assignment).then((resolved) => {
                if (!resolved || revision !== titleRevision || !state) return;
                userTaskTitle = resolved;
                state.title = resolved;
                writeState();
            }).catch(() => {
                process.stderr.write("pi-status-bridge: Orca 标题查询失败，保留任务正文\n");
            });
        }
    });

    pi.on("agent_start", (_event, ctx) => {
        agentActive = true;
        updateStatus(ctx, promptDepth > 0 ? "waitingForInput" : "running");
    });

    pi.on("ui_prompt_start", (event, ctx) => {
        promptDepth += 1;
        if (!agentActive && promptDepth === 1) titleRevision += 1;
        const title = agentActive
            ? undefined
            : event.title?.trim().slice(0, MAX_TITLE_LENGTH);
        updateStatus(ctx, "waitingForInput", {
            title,
            startsTask: !agentActive && promptDepth === 1,
        });
    });

    pi.on("ui_prompt_end", (_event, ctx) => {
        promptDepth = Math.max(0, promptDepth - 1);
        if (promptDepth > 0) {
            updateStatus(ctx, "waitingForInput");
        } else if (agentActive) {
            updateStatus(ctx, "running");
        } else {
            updateStatus(ctx, "idle");
        }
    });

    pi.on("turn_end", (event) => {
        outcome = event.outcome;
    });

    pi.on("agent_before_settle", (event) => {
        outcome = event.outcome;
    });

    pi.on("agent_settled", (_event, ctx) => {
        agentActive = false;
        promptDepth = 0;
        updateStatus(ctx, outcome === "completed" ? "completed" : "failed");
    });

    pi.on("session_shutdown", (_event, ctx) => {
        stopHeartbeat();
        titleRevision += 1;
        if (agentActive || promptDepth > 0) {
            updateStatus(ctx, "failed");
        } else if (state) {
            ensureState(ctx).heartbeatAt = new Date().toISOString();
            writeState();
        }
        agentActive = false;
        promptDepth = 0;
    });
}
