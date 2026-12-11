'use strict';

// Identity-only projection, derived from Orca 1.4.292's own journal schema.
// No database is opened here. The caller must supply an authorized read adapter.
const { parseSessionID, resolveIdentity } = require('./identity.cjs');

function fail(code) { throw Object.assign(new Error(code), { code }); }

function taskIdentityQuery(threadID) {
    const id = parseSessionID(threadID);
    // UUID validation above makes this fixed SQL literal safe. Never accept SQL,
    // a title, a rollout path or a legacy binding from a caller.
    return `SELECT session_id AS sessionID,
 json_extract(record_json,'$.schemaVersion') AS schemaVersion,
 json_extract(record_json,'$.sessionId') AS recordSessionID,
 json_extract(record_json,'$.provider') AS provider,
 adopted_native_id AS threadID,
 json_extract(record_json,'$.location.executionHostId') AS hostID,
 json_extract(record_json,'$.location.workspaceId') AS worktreeID,
 json_extract(record_json,'$.location.workspaceKind') AS workspaceKind,
 json_extract(record_json,'$.lease.sessionId') AS leaseSessionID,
 json_extract(record_json,'$.lease.runtimeFence') AS runtimeFence,
 json_extract(record_json,'$.lease.provenHandleLinkId') AS provenHandleLinkID,
 json_extract(record_json,'$.lease.claimStatus') AS claimStatus,
 json_extract(record_json,'$.lease.unreconciled') AS unreconciled,
 CASE WHEN json_type(record_json,'$.lease.ownerProcess')='object' THEN 1 ELSE 0 END AS hasOwner,
 json_extract(record_json,'$.providerHandleChain[#-1].linkId') AS headLinkID,
 json_extract(record_json,'$.providerHandleChain[#-1].mintedAtFence') AS headFence,
 json_extract(record_json,'$.conversationCommand.command') AS command,
 json_extract(record_json,'$.conversationCommand.phase') AS commandPhase,
 CASE WHEN json_type(record_json,'$.pendingProviderSwitch') IS NOT NULL THEN 1 ELSE 0 END AS pendingProviderSwitch
FROM agent_session_records
WHERE adopted_native_id='${id}' AND json_extract(record_json,'$.provider')='codex'
LIMIT 2;`;
}

function resolveTaskIdentity(rows, threadID) {
    const id = parseSessionID(threadID);
    if (!Array.isArray(rows)) fail('task_identity_shape_invalid');
    if (rows.length === 0) fail('task_identity_not_found');
    if (rows.length !== 1) fail('task_identity_not_unique');
    const row = rows[0];
    const sessionID = parseSessionID(row?.sessionID);
    if (row.schemaVersion !== 2 || row.recordSessionID !== sessionID
        || row.leaseSessionID !== sessionID || row.provider !== 'codex'
        || row.threadID !== id) fail('task_identity_mismatch');
    if (row.hostID !== 'local') fail('nonlocal_place');
    if (typeof row.worktreeID !== 'string' || row.worktreeID.length === 0
        || row.worktreeID.length > 8192) fail('worktree_missing');
    if (!['git-worktree', 'folder'].includes(row.workspaceKind)) fail('unsupported_workspace_kind');
    if (row.unreconciled !== 0 || !['live', 'released'].includes(row.claimStatus)) fail('task_identity_unsettled');
    if (!Number.isSafeInteger(row.runtimeFence) || row.runtimeFence < 0
        || !Number.isSafeInteger(row.headFence) || row.headFence < 0 || row.headFence > row.runtimeFence
        || (row.claimStatus === 'live' && (row.headFence !== row.runtimeFence || row.hasOwner !== 1))
        || (row.claimStatus === 'released' && row.hasOwner !== 0) || typeof row.headLinkID !== 'string'
        || row.headLinkID.length === 0 || row.provenHandleLinkID !== row.headLinkID) {
        fail('task_identity_head_unproven');
    }
    // A /clear record may retain its old provider handle while redirecting the
    // public Orca ID. Refuse instead of following it into a different task.
    if (row.command !== null || row.commandPhase !== null || row.pendingProviderSwitch !== 0) fail('task_identity_transition');
    return Object.freeze({ sessionID, threadID: id, hostID: 'local', worktreeID: row.worktreeID,
        workspaceKind: row.workspaceKind, runtimeFence: row.runtimeFence,
        headLinkID: row.headLinkID, claimStatus: row.claimStatus });
}

function sameTaskIdentity(a, b) {
    return ['sessionID', 'threadID', 'hostID', 'worktreeID', 'workspaceKind', 'runtimeFence', 'headLinkID', 'claimStatus']
        .every(key => a[key] === b[key]);
}

function taskPlaceResponse(frame, identity, runtimeID) {
    if (frame?.ok !== true || frame._meta?.runtimeId !== runtimeID) fail('runtime_changed');
    if (frame.result?.worktree !== identity.worktreeID) fail('task_workspace_mismatch');
    const associations = frame.result.agentSenderAssociations?.associations;
    if (!Array.isArray(associations)) fail('task_place_unproven');
    // Orca publishes these rows from current chat records. Both the public Orca
    // address and current underlying session must agree; never follow /clear.
    const matches = associations.filter(row => row.sessionId === identity.sessionID
        || row.identity === `orca_session_id:${identity.sessionID}`);
    if (matches.length !== 1) fail('task_place_not_unique');
    const row = matches[0];
    if (row.sessionId !== identity.sessionID || row.identity !== `orca_session_id:${identity.sessionID}`
        || row.worktreeId !== identity.worktreeID) fail('task_place_mismatch');
    const response = { ok: true, _meta: { runtimeId: runtimeID }, result: {
        orcaSessionId: identity.sessionID, kind: 'chat', places: [{
            orcaSessionId: identity.sessionID, kind: 'chat', hostId: 'local',
            worktreeId: identity.worktreeID, paneKey: row.paneKey,
        }],
    } };
    resolveIdentity(response, identity.sessionID, runtimeID);
    return response;
}

module.exports = { taskIdentityQuery, resolveTaskIdentity, sameTaskIdentity, taskPlaceResponse };
