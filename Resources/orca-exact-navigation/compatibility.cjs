'use strict';

// The tab RPCs are internal. Validate the transport here and the reply shapes
// at each operation so a change in the Orca release number alone is harmless.
async function verifyRuntimePin(client, runtimeID, timeoutMs, signal) {
    if (client?.isRemote !== false || typeof client.call !== 'function') {
        throw Object.assign(new Error(), { code: 'orca_runtime_client_unavailable' });
    }
    // Exercise the runtime pin with a read-only request before trusting it
    // to keep later navigation requests on the same local Orca instance.
    try {
        await client.call('status.get', { probe: true }, {
            preflightRuntimeId: runtimeID + '-capability-probe', timeoutMs, signal,
        });
    } catch (error) {
        if (error.code === 'runtime_unavailable' && error.data?.requestSent === false) return;
        throw error;
    }
    throw Object.assign(new Error(), { code: 'orca_runtime_pin_unavailable' });
}
module.exports = { verifyRuntimePin };
