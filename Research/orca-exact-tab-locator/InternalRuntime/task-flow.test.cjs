'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {navigateProviderTask}=require('../../../Resources/orca-exact-navigation/task-flow.cjs');
const SID='11111111-1111-4111-8111-111111111111';
const THREAD='22222222-2222-4222-8222-222222222222';
const BUNDLE='com.stablyai.orca';

function fixture() {
    const actions=[];
    const provider={sessionID:SID,threadID:THREAD,hostID:'local',worktreeID:'synthetic::/workspace',workspaceKind:'git-worktree',
        runtimeFence:4,headLinkID:'head-4',claimStatus:'live'};
    const state={provider,active:false,tabID:'opaque-tab',groupID:'group-1',windows:1,front:true,sequence:0,epoch:'epoch-1'};
    const reply=result=>({ok:true,_meta:{runtimeId:'runtime-1'},result});
    const frame=()=>reply({worktree:provider.worktreeID,publicationEpoch:state.epoch,snapshotVersion:++state.sequence,
        activeGroupId:state.groupID,activeTabType:'agent-session',activeTabId:state.active?state.tabID:'other',
        tabs:[{id:state.tabID,type:'agent-session',sessionId:SID,isActive:state.active,title:'SAME TITLE'}],
        tabGroups:[{id:state.groupID,tabOrder:[state.tabID],activeTabId:state.active?state.tabID:'other'}],
        agentSenderAssociations:{associations:[{identity:`orca_session_id:${SID}`,sessionId:SID,
            worktreeId:provider.worktreeID,paneKey:`structured-agent-session-${SID}:44444444-4444-4444-8444-444444444444`}]}});
    const options={threadID:THREAD,authorized:true,runtimeID:'runtime-1',
        readTaskIdentity:async id=>{assert.equal(id,THREAD);return {...state.provider};},
        runtime:{readTabs:async()=>frame(),activateTab:async tab=>{
            actions.push('activate');assert.equal(tab.sessionID,SID);assert.equal(tab.tabID,state.tabID);
            state.active=true;return frame();}},
        activateWorkspace:async tab=>{actions.push('workspace');return reply({activated:true,hostWindow:'requested',worktreeId:tab.worktreeID});},
        listWindows:async()=>{const app={bundleId:BUNDLE,isRunning:true,pid:123};return reply({app,
            windows:Array.from({length:state.windows},(_,i)=>({id:7+i,app}))});},
        restoreWindow:async()=>{actions.push('restore');return{accepted:true};},
        readFrontmost:async()=>state.front?{bundleID:BUNDLE,pid:123}:{bundleID:null,pid:null},
        waitForNextObservation:async()=>{},now:()=>100,
    };
    return{options,state,actions,frame};
}

test('task navigation combines pane and tab reads without nested duplicate inspections',async()=>{
    const f=fixture();const result=await navigateProviderTask(f.options);
    assert.deepEqual(f.actions,['workspace','activate','restore']);
    assert.equal(result.providerIdentity.threadID,THREAD);
    assert.equal(result.identity.sessionID,SID);
    assert.equal(result.appFrontmost,true);
    assert.equal(result.displayedSessionVerified,false);
    assert(result.metrics.snapshotReads<=5);
    assert(result.metrics.identityReads<=6);
    assert(result.metrics.windowReads<=4);
    assert(!JSON.stringify(result).includes('SAME TITLE'));
});
test('restored workspace and dashboard windows navigate only the proven workspace native ID', async () => {
    const f = fixture(); f.state.windows = 2;
    const original = f.options.listWindows;
    f.options.listWindows = async () => {
        const r = await original();
        r.result.windows.reverse();
        r.result.nativeWindowRoles = { source: 'native_ax_surface_url', pid: 123, bundleID: BUNDLE,
            windows: [{ windowID: 7, kind: 'workspace' }, { windowID: 8, kind: 'dashboard' }] };
        return r;
    };
    f.options.restoreWindow = async window => { assert.equal(window.windowID, 7); f.actions.push('restore'); return { accepted: true }; };
    const result = await navigateProviderTask(f.options);
    assert.equal(result.window.windowID, 7); assert.equal(result.displayedSessionVerified, false);
    assert.deepEqual(f.actions, ['workspace', 'activate', 'restore']);
});
test('a workspace surface becoming unknown before restoration prevents raising any window', async () => {
    const f = fixture(), original = f.options.listWindows; let reads = 0;
    f.options.listWindows = async () => {
        const r = await original(); reads++;
        r.result.nativeWindowRoles = { source: 'native_ax_surface_url', pid: 123, bundleID: BUNDLE,
            windows: [{ windowID: 7, kind: reads < 3 ? 'workspace' : 'unknown' }] };
        return r;
    };
    await assert.rejects(navigateProviderTask(f.options), { code: 'window_ownership_unproven' });
    assert.deepEqual(f.actions, ['workspace', 'activate']);
});
test('declined additional activation is not a failure when Orca is independently foreground',async()=>{
    const f=fixture();f.options.restoreWindow=async()=>{f.actions.push('restore');return{accepted:true,appActivationAccepted:false};};
    const result=await navigateProviderTask(f.options);
    assert.equal(result.status,'exact_tab_active_app_frontmost_display_unverified');
    assert.deepEqual(f.actions,['workspace','activate','restore']);
});
test('selected chat with an unconfirmed foreground is reported as partial, without a retry',async()=>{
    const f=fixture();f.state.front=false;let samples=0;
    f.options.readFrontmost=async()=>{samples++;return{bundleID:null,pid:null};};
    const result=await navigateProviderTask(f.options);
    assert.equal(result.status,'exact_tab_selected_foreground_unconfirmed');
    assert.equal(result.appFrontmost,false);assert.equal(result.tab.isActive,true);
    assert.equal(result.displayedSessionVerified,false);assert.equal(samples,4);
    assert.deepEqual(f.actions,['workspace','activate','restore']);
});
test('identity changes during workspace activation prevent selecting an unrelated chat',async()=>{
    const f=fixture();const original=f.options.activateWorkspace;
    f.options.activateWorkspace=async tab=>{const r=await original(tab);f.state.provider={...f.state.provider,runtimeFence:5};return r;};
    await assert.rejects(navigateProviderTask(f.options),{code:'task_identity_changed'});
    assert.deepEqual(f.actions,['workspace']);
});
test('closed or ambiguous pane associations stop before any UI request',async()=>{
    for(const duplicate of [false,true]){
        const f=fixture();f.options.runtime.readTabs=async()=>{const r=f.frame(),a=r.result.agentSenderAssociations.associations;
            if(duplicate)a.push({...a[0]});else a.length=0;return r;};
        await assert.rejects(navigateProviderTask(f.options), {
            code: 'task_place_not_unique', navigationStage: 'target_tab_lookup', workspaceKind: 'git-worktree',
        });
        assert.deepEqual(f.actions,[]);
    }
});
test('missing provider identity is diagnosed before any tab or window lookup', async () => {
    const f = fixture();
    f.options.readTaskIdentity = async () => { throw Object.assign(new Error(), { code: 'task_identity_not_found' }); };
    f.options.runtime.readTabs = async () => assert.fail('unexpected tab lookup');
    f.options.listWindows = async () => assert.fail('unexpected window lookup');
    await assert.rejects(navigateProviderTask(f.options), {
        code: 'task_identity_not_found', navigationStage: 'task_identity', workspaceKind: undefined,
    });
    assert.deepEqual(f.actions, []);
});
test('folder selection uses the bound sidebar window and never calls Git activation', async () => {
    const f = fixture();
    Object.assign(f.state.provider, { workspaceKind: 'folder', worktreeID: 'folder:synthetic' });
    f.options.activateWorkspace = async () => assert.fail('unexpected Git activation');
    f.options.selectFolderWorkspace = async (tab, window) => {
        assert.equal(tab.worktreeID, 'folder:synthetic');
        assert.equal(tab.sessionID, SID);
        assert.deepEqual(window, { windowID: 7, pid: 123, runtimeID: 'runtime-1' });
        f.actions.push('folder');
        return { ok: true, _meta: { runtimeId: 'runtime-1' }, result: {
            activated: true, hostWindow: 'requested', worktreeId: tab.worktreeID,
        } };
    };
    const result = await navigateProviderTask(f.options);
    assert.equal(result.displayedSessionVerified, false);
    assert.deepEqual(f.actions, ['folder', 'activate', 'restore']);
});
test('unavailable sidebar target stops without guessing or activating any tab', async () => {
    const f = fixture();
    f.state.provider.workspaceKind = 'folder';
    f.options.activateWorkspace = async () => assert.fail('unexpected Git activation');
    f.options.selectFolderWorkspace = async () => {
        f.actions.push('folder');
        throw Object.assign(new Error(), { code: 'folder_sidebar_row_not_visible' });
    };
    await assert.rejects(navigateProviderTask(f.options), {
        code: 'folder_sidebar_row_not_visible', navigationStage: 'workspace_request', workspaceKind: 'folder',
    });
    assert.deepEqual(f.actions, ['folder']);
});
test('materialized opaque tabs are located by the same complete session identity',async()=>{
    const f=fixture();const original=f.options.activateWorkspace;
    f.options.activateWorkspace=async tab=>{const r=await original(tab);f.state.tabID='new-opaque';f.state.groupID='new-group';f.state.epoch='new-renderer-epoch';return r;};
    const result=await navigateProviderTask(f.options);
    assert.equal(result.tab.tabID,'new-opaque');assert.equal(result.tab.groupID,'new-group');
});
test('a second window appearing during workspace activation blocks tab activation',async()=>{
    const f=fixture();const original=f.options.activateWorkspace;
    f.options.activateWorkspace=async tab=>{const r=await original(tab);f.state.windows=2;return r;};
    await assert.rejects(navigateProviderTask(f.options),{code:'window_ownership_unproven'});
    assert.deepEqual(f.actions,['workspace']);
});
test('a stale inactive activation reply is followed only by read-only observations',async()=>{
    const f=fixture();f.options.runtime.activateTab=async()=>{f.actions.push('activate');const r=f.frame();f.state.active=true;return r;};
    const result=await navigateProviderTask(f.options);
    assert.equal(result.tab.isActive,true);assert(result.metrics.snapshotReads<=6);
    assert.deepEqual(f.actions,['workspace','activate','restore']);
});
test('losing the target selection during final observation cannot produce a selected result',async()=>{
    const f=fixture();f.options.readFrontmost=async()=>{f.state.active=false;return{bundleID:BUNDLE,pid:123};};
    await assert.rejects(navigateProviderTask(f.options),{code:'exact_tab_not_active'});
    assert.deepEqual(f.actions,['workspace','activate','restore']);
});
