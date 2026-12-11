'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const { mkdtempSync, rmSync, readFileSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join } = require('node:path');
const { taskIdentityQuery, resolveTaskIdentity, sameTaskIdentity, taskPlaceResponse } = require('../../../Resources/orca-exact-navigation/task-identity.cjs');
const { createTaskIdentityReader } = require('../../../Resources/orca-exact-navigation/task-identity-reader.cjs');
const sessionID = '11111111-1111-4111-8111-111111111111';
const threadID = '22222222-2222-4222-8222-222222222222';
const oldThreadID = '33333333-3333-4333-8333-333333333333';
const row = () => ({ sessionID, schemaVersion: 2, recordSessionID: sessionID, provider: 'codex',
    threadID, hostID: 'local', worktreeID: 'repo::/synthetic/project', workspaceKind: 'git-worktree',
    leaseSessionID: sessionID, runtimeFence: 7, provenHandleLinkID: 'link-7', claimStatus: 'live',
    unreconciled: 0, hasOwner: 1, headLinkID: 'link-7', headFence: 7,
    command: null, commandPhase: null, pendingProviderSwitch: 0 });

test('current provider identity resolves with no title or manually selected ID', () => {
    const result = resolveTaskIdentity([row()], threadID);
    assert.equal(result.sessionID, sessionID);
    assert.deepEqual(Object.keys(result).sort(), ['claimStatus','headLinkID','hostID','runtimeFence','sessionID','threadID','workspaceKind','worktreeID']);
});
test('missing and duplicate current handles are refused', () => {
    assert.throws(() => resolveTaskIdentity([], threadID), { code: 'task_identity_not_found' });
    assert.throws(() => resolveTaskIdentity([row(), row()], threadID), { code: 'task_identity_not_unique' });
});
test('restarting, unproven, remote and replaced conversations cannot navigate', () => {
    for (const patch of [ {claimStatus:'released'}, {claimStatus:'reserved'}, {claimStatus:'conflicted'},
        {unreconciled:1}, {runtimeFence:8}, {headFence:6}, {provenHandleLinkID:null},
        {hasOwner:0}, {pendingProviderSwitch:1},
        {hostID:'remote'}, {threadID:oldThreadID}, {recordSessionID:oldThreadID},
        {leaseSessionID:oldThreadID}, {schemaVersion:3}, {command:'clear',commandPhase:'committed'} ]) {
        assert.throws(() => resolveTaskIdentity([{...row(),...patch}], threadID));
    }
});
test('released process can retain an exact current conversation without restarting it', () => {
    const released={...row(),claimStatus:'released',hasOwner:0,runtimeFence:8};
    assert.equal(resolveTaskIdentity([released],threadID).sessionID,sessionID);
    assert.throws(() => resolveTaskIdentity([{...released,headFence:9}],threadID));
    assert.throws(() => resolveTaskIdentity([{...released,provenHandleLinkID:'old'}],threadID));
});
test('recheck detects new process fence even when the Orca ID stays the same', () => {
    const first = resolveTaskIdentity([row()], threadID);
    const next = resolveTaskIdentity([{...row(),runtimeFence:8,headFence:8}], threadID);
    assert.equal(sameTaskIdentity(first,next),false);
    const folder = resolveTaskIdentity([{ ...row(), workspaceKind: 'folder' }], threadID);
    assert.equal(folder.workspaceKind, 'folder');
    assert.equal(sameTaskIdentity(first, folder), false);
    assert.equal(sameTaskIdentity(first,{...first}),true);
});
test('SQL rejects injection before any database call', () => {
    for (const invalid of ["';SELECT * FROM journal_rows;--", '', 'hi', threadID + '\n']) {
        assert.throws(() => taskIdentityQuery(invalid));
    }
    const sql=taskIdentityQuery(threadID);
    assert(!/SELECT\s+\*|accountHome|conversationName|journal_rows|queued_messages/.test(sql));
    assert(!/SELECT\s+record_json/.test(sql));
});
test('synthetic SQLite schema only maps the last handle; duplicate titles have no effect', () => {
    const dir=mkdtempSync(join(tmpdir(),'orca-identity-synthetic-'));
    try {
        const record={ schemaVersion:2,sessionId:sessionID,provider:'codex',
            location:{executionHostId:'local',workspaceId:'repo::/synthetic/project',workspaceKind:'git-worktree'},
            lease:{sessionId:sessionID,runtimeFence:7,provenHandleLinkId:'link-7',claimStatus:'live',unreconciled:false,ownerProcess:{}},
            providerHandleChain:[{handle:{nativeId:oldThreadID}},{handle:{nativeId:threadID},linkId:'link-7',mintedAtFence:7}],
            conversationName:'same title',accountHome:{secret:'must-not-return'} };
        // Python creates only our temporary synthetic database, never user state.
        const fixture=spawnSync('/usr/bin/python3',['-c',
            'import sqlite3,sys,json\nc=sqlite3.connect(sys.argv[1])\nc.execute("CREATE TABLE agent_session_records(session_id TEXT PRIMARY KEY,record_json TEXT NOT NULL,adopted_native_id TEXT GENERATED ALWAYS AS (json_extract(record_json,\'$.providerHandleChain[#-1].handle.nativeId\')) VIRTUAL)")\nc.execute("INSERT INTO agent_session_records(session_id,record_json) VALUES (?,?)",(sys.argv[2],sys.argv[3]))\nc.commit()\nc.close()',
            join(dir,'synthetic.db'),sessionID,JSON.stringify(record)],{encoding:'utf8'});
        assert.equal(fixture.status,0,fixture.stderr);
        const query=id=>{
            const result=spawnSync('/usr/bin/sqlite3',['-readonly','-json',join(dir,'synthetic.db'),taskIdentityQuery(id)],{encoding:'utf8'});
            assert.equal(result.status,0,result.stderr);
            assert(!result.stdout.includes('must-not-return'));
            return JSON.parse(result.stdout||'[]');
        };
        assert.equal(resolveTaskIdentity(query(threadID),threadID).sessionID,sessionID);
        assert.deepEqual(query(oldThreadID),[]);
        const before=readFileSync(join(dir,'synthetic.db'));
        let invocation;
        const read=createTaskIdentityReader({remaining:()=>1000,databasePath:join(dir,'synthetic.db'),
            run:(...args)=>{ invocation=args; return spawnSync(...args); }});
        assert.equal(read(threadID).sessionID,sessionID);
        assert(invocation[1].includes('-readonly'));
        assert.deepEqual(invocation[1].slice(4,6),['-init','/dev/null']);
        assert.deepEqual(before,readFileSync(join(dir,'synthetic.db')));
        assert.throws(()=>read(oldThreadID),{code:'task_identity_not_found'});
    } finally { rmSync(dir,{recursive:true,force:true}); }
});

function place(id=sessionID,worktreeID=row().worktreeID) {
    return {ok:true,result:{orcaSessionId:id,kind:'chat',places:[{orcaSessionId:id,kind:'chat',
        hostId:'local',worktreeId:worktreeID,paneKey:`structured-agent-session-${id}:44444444-4444-4444-8444-444444444444`}]}};
}
test('metadata-reader failures never expose database errors or raw output',()=>{
    let calls=0;
    const read=createTaskIdentityReader({remaining:()=>1000,databasePath:__filename,
        run:()=>{calls++;return {status:1,stderr:'SECRET',stdout:'PRIVATE'};}});
    assert.throws(()=>read("bad';SQL"),{code:'invalid_session_id'});
    assert.equal(calls,0);
    assert.throws(()=>read(threadID),{code:'task_identity_unavailable'});
    assert.equal(calls,1);
});

function tabFrame() {
    return {ok:true,_meta:{runtimeId:'runtime-1'},result:{worktree:row().worktreeID,
        agentSenderAssociations:{associations:[{identity:`orca_session_id:${sessionID}`,
            sessionId:sessionID,worktreeId:row().worktreeID,paneKey:place().result.places[0].paneKey}]},
        title:'same title',preview:'SYNTHETIC_MUST_NOT_RETURN'}};
}
test('runtime location uses an exact metadata association without a message-bearing agent query',()=>{
    const task=resolveTaskIdentity([row()],threadID);
    const result=taskPlaceResponse(tabFrame(),task,'runtime-1');
    assert.equal(result.result.places[0].paneKey,place().result.places[0].paneKey);
    assert(!JSON.stringify(result).includes('SYNTHETIC_MUST_NOT_RETURN'));
    assert(!JSON.stringify(result).includes('same title'));
});
test('closed, duplicated, redirected and stale pane associations fail without guessing a pane',()=>{
    const task=resolveTaskIdentity([row()],threadID);
    for(const mutate of [
        f=>{f.result.agentSenderAssociations.associations=[];},
        f=>{f.result.agentSenderAssociations.associations.push({...f.result.agentSenderAssociations.associations[0]});},
        f=>{f.result.agentSenderAssociations.associations[0].sessionId=oldThreadID;},
        f=>{f.result.agentSenderAssociations.associations[0].identity=`orca_session_id:${oldThreadID}`;},
        f=>{f.result.agentSenderAssociations.associations[0].worktreeId='other';},
        f=>{f.result.agentSenderAssociations.associations[0].paneKey=place(oldThreadID).result.places[0].paneKey;},
        f=>{f._meta.runtimeId='restarted';},
    ]){const f=tabFrame();mutate(f);assert.throws(()=>taskPlaceResponse(f,task,'runtime-1'));}
});
