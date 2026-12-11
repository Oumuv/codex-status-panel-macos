'use strict';

// Verify the installed Orca transport and the evidence for each fixed operation.
// Fixed identity and navigation operations; no arbitrary RPC or eval.
const { spawnSync } = require('node:child_process');
const { parseSessionID, resolveRuntimeStatus } = require('./identity.cjs');
const { createRuntimeAdapter } = require('./runtime-adapter.cjs');
const { createDesktopAdapter } = require('./desktop-adapter.cjs');
const { readOrcaFrontmost } = require('./frontmost.cjs');
const { navigateProviderTask } = require('./task-flow.cjs');
const { createTaskIdentityReader } = require('./task-identity-reader.cjs');
const { activateOrcaProcess } = require('./activation.cjs');
const { readWindowRoles } = require('./window-metadata.cjs');
const { selectFolderWorkspace } = require('./folder-workspace.cjs');
const { verifyRuntimePin } = require('./compatibility.cjs');
const CLI = '/Applications/Orca.app/Contents/Resources/bin/orca';
const CLIENT = '/Applications/Orca.app/Contents/Resources/app.asar.unpacked/out/cli/runtime/client.js';

function readRuntimeStatus(remaining) {
    const result = spawnSync(CLI, ['status', '--environment', 'local', '--json'], {
        encoding: 'utf8', timeout: remaining(), maxBuffer: 1024 * 1024,
        // No shell, app start, remote fallback or output logging.
    });
    if (result.error) {
        const code = { ENOENT: 'orca_cli_unavailable', ETIMEDOUT: 'deadline_exceeded' }[result.error.code];
        throw Object.assign(new Error(), { code: code ?? 'runtime_status_failed' });
    }
    let response;
    try { response = JSON.parse(result.stdout); }
    catch { throw Object.assign(new Error(), { code: 'runtime_status_failed' }); }
    if (result.status !== 0) {
        const code = response?.error?.code;
        throw Object.assign(new Error(), { code: ['runtime_access_denied', 'runtime_unavailable',
            'runtime_restarting'].includes(code) ? code : 'runtime_status_failed' });
    }
    return response;
}

function createLocalClient() {
    try {
        const { RuntimeClient } = require(CLIENT);
        // Explicit local selection, regardless of the paired-host environment.
        return new RuntimeClient(undefined, 5000, null, null, CLI, []);
    } catch {
        throw Object.assign(new Error(), { code: 'orca_runtime_client_unavailable' });
    }
}

function parseArguments(args) {
    if (args[0] !== 'navigate-task') {
        throw Object.assign(new Error(), { code: 'expected_task_navigation' });
    }
    let threadID, activationSourcePID, authorized = false;
    const seen = new Set();
    for (let i = 1; i < args.length; i++) {
        const flag = args[i];
        if (seen.has(flag)) throw Object.assign(new Error(), { code: 'duplicate_argument' });
        seen.add(flag);
        switch (flag) {
        case '--thread': {
            const value = args[++i];
            if (value?.startsWith('orca_session_id:')) {
                throw Object.assign(new Error(), { code: 'invalid_task_thread_id' });
            }
            threadID = parseSessionID(value);
            break;
        }
        case '--activation-source-pid': {
            const value = args[++i];
            activationSourcePID = Number(value);
            if (!/^\d+$/.test(value ?? '') || !Number.isSafeInteger(activationSourcePID)
                || activationSourcePID <= 0 || activationSourcePID > 2147483647) {
                throw Object.assign(new Error(), { code: 'invalid_activation_source' });
            }
            break;
        }
        case '--authorize-exact-navigation':
            authorized = true;
            break;
        default:
            throw Object.assign(new Error(), { code: 'unknown_argument' });
        }
    }
    if (!authorized) throw Object.assign(new Error(), { code: 'navigation_authorization_required' });
    return { threadID: parseSessionID(threadID), activationSourcePID, authorized };
}

async function main(args) {
    const { threadID, activationSourcePID, authorized } = parseArguments(args);
    const deadline = performance.now() + 15000;
    const remaining = () => {
        const ms = Math.floor(deadline - performance.now());
        if (ms <= 0) throw Object.assign(new Error(), { code: 'deadline_exceeded' });
        return ms;
    };
    const signal = AbortSignal.timeout(remaining());
    let mutationMayHaveBeenSent = false;
    const watchdog = setTimeout(() => {
        console.error(JSON.stringify({ ok: false, code: 'deadline_exceeded',
            mutationMayHaveBeenSent, foregroundVerified: false }));
        process.exit(1);
    }, remaining());
    watchdog.unref();
    let output;
    try {
        const expectedRuntimeID = resolveRuntimeStatus(readRuntimeStatus(remaining));
        const client = createLocalClient();
        await verifyRuntimePin(client, expectedRuntimeID, Math.min(2000, remaining()), signal);
        const onMutation = () => { mutationMayHaveBeenSent = true; };
        const runtime = createRuntimeAdapter({ client, runtimeID: expectedRuntimeID, remaining, signal, onMutation });
        const desktop = createDesktopAdapter({ client, runtimeID: expectedRuntimeID, remaining, signal,
            readWindowRoles: pid => readWindowRoles(pid, remaining),
            activateApp: window => activateOrcaProcess(window, remaining, undefined, undefined, activationSourcePID),
            onMutation });
        output = await navigateProviderTask({ threadID, authorized, runtimeID: expectedRuntimeID,
            ...desktop, runtime, readTaskIdentity: createTaskIdentityReader({ remaining }),
            selectFolderWorkspace: (tab, window) => selectFolderWorkspace(tab, window, {
                client, signal, remaining, onMutation,
            }),
            waitForNextObservation: () => new Promise(resolve => setTimeout(resolve, Math.min(80, remaining()))),
            readFrontmost: async () => readOrcaFrontmost(args => {
                const result = spawnSync('/usr/bin/lsappinfo', args, {
                    encoding: 'utf8', timeout: Math.min(2000, remaining()), maxBuffer: 64 * 1024,
                });
                if (result.error || result.status !== 0) throw Object.assign(new Error(), { code: 'foreground_observation_unavailable' });
                return result.stdout;
            }),
        });
    } catch (error) {
        error.navigationStage ??= 'preflight';
        error.mutationMayHaveBeenSent = mutationMayHaveBeenSent;
        throw error;
    } finally {
        clearTimeout(watchdog);
    }
    console.log(JSON.stringify({ ...output, receiptVersion: 1 }, null, 2));
}

function failureReport(error) {
    // Never dump a response, stack, credentials or message-preview-bearing payload.
    let code = typeof error?.code === 'string' && /^[a-z][a-z0-9_]{0,79}$/.test(error.code)
        ? error.code : 'probe_failed';
    if (code === 'selector_not_found' && error.navigationStage === 'workspace_request') {
        code = 'workspace_selector_not_found';
    } else if (code === 'tab_not_found' && error.navigationStage === 'tab_activation') {
        code = 'chat_tab_not_found';
    } else if (code === 'method_not_found') {
        code = 'orca_navigation_api_unavailable';
    }
    const stages = ['workspace_request', 'tab_activation', 'window_restore'];
    const safeAttempts = Array.isArray(error.attemptedStages) && error.attemptedStages.length <= stages.length
        && error.attemptedStages.every((stage, index) => stage === stages[index]);
    return { ok: false, code,
        mutationMayHaveBeenSent: error.mutationMayHaveBeenSent === true, foregroundVerified: false,
        ...(['preflight', 'task_identity', 'target_tab_lookup', 'window_lookup',
            'workspace_request', 'workspace_recheck', 'tab_activation', 'window_recheck',
            'window_restore', 'foreground_observation'].includes(error.navigationStage)
            ? { navigationStage: error.navigationStage } : {}),
        ...(['git-worktree', 'folder'].includes(error.workspaceKind) ? { workspaceKind: error.workspaceKind } : {}),
        ...(safeAttempts ? { attemptedStages: [...error.attemptedStages] } : {}),
    };
}

function reportFailure(error) {
    console.error(JSON.stringify(failureReport(error)));
    process.exitCode = 1;
}

module.exports = { failureReport, parseArguments };
if (require.main === module) main(process.argv.slice(2)).catch(reportFailure);
