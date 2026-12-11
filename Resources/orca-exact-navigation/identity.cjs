'use strict';

// No runtime, filesystem, preferences or process access in this module.
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function requireEvidence(condition, code) {
    if (!condition) throw Object.assign(new Error(code), { code });
}

function parseSessionID(value) {
    const id = String(value ?? '').replace(/^orca_session_id:/, '');
    requireEvidence(UUID.test(id), 'invalid_session_id');
    return id.toLowerCase();
}

function resolveRuntimeStatus(response, supportedVersion) {
    requireEvidence(response?.ok === true, 'runtime_status_failed');
    const r = response.result;
    requireEvidence(r?.app?.running === true && r?.runtime?.reachable === true
        && r.runtime.state === 'ready', 'runtime_unavailable');
    requireEvidence(r.runtime.appVersion === supportedVersion, 'unsupported_runtime_version');
    requireEvidence(typeof r.runtime.runtimeId === 'string' && r.runtime.runtimeId.length > 0
        && response._meta?.runtimeId === r.runtime.runtimeId, 'runtime_id_missing');
    return r.runtime.runtimeId;
}

function resolveIdentity(response, sessionID, expectedRuntimeID) {
    const id = parseSessionID(sessionID);
    requireEvidence(response?.ok === true, 'identity_request_failed');
    if (expectedRuntimeID !== undefined) {
        requireEvidence(response._meta?.runtimeId === expectedRuntimeID, 'runtime_changed');
    }
    const r = response.result;
    requireEvidence(r?.orcaSessionId === id, 'session_mismatch');
    requireEvidence(r.kind === 'chat', 'unsupported_session_kind');
    requireEvidence(Array.isArray(r.places) && r.places.length === 1, 'place_not_unique');
    const p = r.places[0];
    requireEvidence(p.orcaSessionId === id && p.kind === 'chat', 'place_identity_mismatch');
    requireEvidence(p.hostId === 'local', 'nonlocal_place');
    requireEvidence(typeof p.worktreeId === 'string' && p.worktreeId.length > 0, 'worktree_missing');
    const prefix = `structured-agent-session-${id}:`;
    requireEvidence(typeof p.paneKey === 'string' && p.paneKey.startsWith(prefix), 'pane_session_mismatch');
    requireEvidence(UUID.test(p.paneKey.slice(prefix.length)), 'pane_leaf_invalid');
    // Deliberately excludes titles, message previews, config and credentials.
    return { sessionID: id, hostID: 'local', worktreeID: p.worktreeId, paneKey: p.paneKey };
}

function sameIdentity(a, b) {
    return ['sessionID', 'hostID', 'worktreeID', 'paneKey'].every(key => a[key] === b[key]);
}

function resolveTab(response, identity) {
    requireEvidence(response?.ok === true, 'inventory_request_failed');
    const r = response.result;
    requireEvidence(r?.worktree === identity.worktreeID, 'inventory_worktree_mismatch');
    requireEvidence(typeof response._meta?.runtimeId === 'string' && response._meta.runtimeId.length > 0, 'runtime_id_missing');
    requireEvidence(typeof r.publicationEpoch === 'string' && r.publicationEpoch.length > 0, 'publication_epoch_missing');
    requireEvidence(Number.isSafeInteger(r.snapshotVersion) && r.snapshotVersion >= 0, 'snapshot_version_invalid');
    requireEvidence(Array.isArray(r.tabs) && Array.isArray(r.tabGroups), 'inventory_shape_invalid');
    const matches = r.tabs.filter(t => t.type === 'agent-session' && t.sessionId === identity.sessionID);
    requireEvidence(matches.length === 1, 'session_tab_not_unique');
    const tab = matches[0];
    requireEvidence(typeof tab.id === 'string' && tab.id.length > 0, 'tab_id_missing');
    requireEvidence(r.tabs.filter(t => t.id === tab.id).length === 1, 'tab_id_not_unique');
    const groups = r.tabGroups.filter(g => Array.isArray(g.tabOrder) && g.tabOrder.includes(tab.id));
    requireEvidence(groups.length === 1 && typeof groups[0].id === 'string'
        && groups[0].id.length > 0, 'tab_group_not_unique');
    const group = groups[0];
    requireEvidence(r.tabGroups.filter(g => g.id === group.id).length === 1, 'tab_group_not_unique');
    requireEvidence(group.tabOrder.filter(id => id === tab.id).length === 1, 'tab_group_membership_not_unique');
    const isActive = tab.isActive === true && group.activeTabId === tab.id
        && r.activeTabId === tab.id && r.activeGroupId === group.id
        && r.activeTabType === 'agent-session';
    return {
        sessionID: identity.sessionID,
        worktreeID: identity.worktreeID,
        tabID: tab.id,
        groupID: group.id,
        runtimeID: response._meta.runtimeId,
        publicationEpoch: r.publicationEpoch,
        snapshotVersion: r.snapshotVersion,
        isActive,
    };
}

function checkContinuity(before, after) {
    requireEvidence(before.runtimeID === after.runtimeID, 'runtime_changed');
    requireEvidence(before.publicationEpoch === after.publicationEpoch, 'publication_changed');
    requireEvidence(after.snapshotVersion >= before.snapshotVersion, 'snapshot_regressed');
    requireEvidence(['sessionID', 'worktreeID', 'tabID', 'groupID'].every(k => before[k] === after[k]), 'tab_identity_changed');
}

module.exports = { parseSessionID, resolveRuntimeStatus, resolveIdentity, resolveTab, sameIdentity, checkContinuity };
