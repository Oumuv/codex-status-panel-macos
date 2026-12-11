'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {activateOrcaProcess}=require('../../../Resources/orca-exact-navigation/activation.cjs');

test('native activation has a pinned PID and fixed argv without AppleScript or a shell',()=>{
    let call;
    const result=activateOrcaProcess({pid:123},()=>900,(...args)=>{
        call=args;return{status:0,stdout:JSON.stringify({activationAccepted:true,pid:123})};
    },'/synthetic/panel $(must-not-run)');
    assert.deepEqual(result,{accepted:true});
    assert.equal(call[0],'/synthetic/panel $(must-not-run)');
    assert.deepEqual(call[1],['--activate-orca-process','--pid','123','--authorize-exact-navigation']);
    assert.equal(call[2].timeout,900);
    assert.equal(call[2].shell,undefined);
});
test('unconfirmed, malformed or mismatched activation receipts cannot imply foreground success',()=>{
    for(const output of [{status:1,stdout:'PRIVATE_ERROR'}, {status:0,stdout:'not json'},
        {status:0,stdout:'{"activationAccepted":false,"pid":123}'},
        {status:0,stdout:'{"activationAccepted":true,"pid":456}'}, {error:{code:'ETIMEDOUT'}}]){
        assert.throws(()=>activateOrcaProcess({pid:123},()=>900,()=>output),{code:'native_activation_unconfirmed'});
    }
});

test('cooperative activation passes a validated source process, without a name lookup',()=>{
    let argv;
    activateOrcaProcess({pid:123},()=>900,(_executable,args)=>{
        argv=args;return{status:0,stdout:'{"activationAccepted":true,"pid":123}'};
    },'/synthetic/panel',456);
    assert.deepEqual(argv.slice(-2),['--from-pid','456']);
    assert.throws(()=>activateOrcaProcess({pid:123},()=>900,()=>assert.fail('invalid source reached process'),'/synthetic/panel',0));
});
test('invalid process IDs and exhausted budgets cannot reach a process runner',()=>{
    const unexpected=()=>assert.fail('must not invoke a process');
    for(const pid of [undefined,0,-1,'123',NaN,1.5,2147483648]){
        assert.throws(()=>activateOrcaProcess({pid},()=>900,unexpected));
    }
    assert.throws(()=>activateOrcaProcess({pid:123},()=>0,unexpected));
});
