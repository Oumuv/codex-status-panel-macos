'use strict';

const { parseSessionID } = require('./identity.cjs');

// Inject the installed client's transport; tests never load or contact Orca.
function createRuntimeAdapter({ client, runtimeID, remaining, signal, onMutation = () => {}, beforeMutation = async () => {} }) {
    let attemptedMutation = false;
    const requireValue = (condition, code) => {
        if (!condition) throw Object.assign(new Error(code), { code });
    };
    requireValue(typeof runtimeID === 'string' && runtimeID.length > 0, 'runtime_id_missing');
    const worktree = id => {
        requireValue(typeof id === 'string' && id.length > 0, 'worktree_missing');
        return `id:${id}`;
    };
    const call = (method, params, expectedRuntimeID, mutation = false) => {
        requireValue(expectedRuntimeID === runtimeID, 'runtime_changed');
        const budget = remaining();
        requireValue(Number.isFinite(budget) && budget > 0, 'deadline_exceeded');
        if (mutation) {
            requireValue(!attemptedMutation, 'mutation_already_attempted');
            attemptedMutation = true;
            return Promise.resolve().then(beforeMutation).then(() => {
                const currentBudget = remaining();
                requireValue(Number.isFinite(currentBudget) && currentBudget > 0, 'deadline_exceeded');
                onMutation();
                return client.call(method, params, {
                    timeoutMs: Math.min(5000, currentBudget), signal, preflightRuntimeId: runtimeID,
                });
            });
        }
        return client.call(method, params, {
            timeoutMs: Math.min(5000, budget), signal, preflightRuntimeId: runtimeID,
        });
    };
    return Object.freeze({
        readTabs: (worktreeID, expectedRuntimeID = runtimeID) => call(
            'session.tabs.list', { worktree: worktree(worktreeID) }, expectedRuntimeID),
        activateTab: tab => {
            parseSessionID(tab.sessionID);
            requireValue(typeof tab.tabID === 'string' && tab.tabID.length > 0, 'tab_id_missing');
            return call('session.tabs.activate', {
                worktree: worktree(tab.worktreeID), tabId: tab.tabID,
                navigation: 'host', notifyClients: false,
            }, tab.runtimeID, true);
        },
    });
}

module.exports = { createRuntimeAdapter };
