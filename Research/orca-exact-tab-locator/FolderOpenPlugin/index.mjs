function refusal(code) {
    throw Object.assign(new Error(code), { code });
}

export default function activate(orca) {
    orca.panels.handle('folder.open', async input => {
        const workspaceId = input?.workspaceId;
        if (typeof input !== 'object' || input === null || Array.isArray(input)
            || Object.keys(input).length !== 1 || typeof workspaceId !== 'string'
            || !/^folder:[A-Za-z0-9_-]{1,128}$/u.test(workspaceId)) {
            refusal('invalid_folder_workspace_id');
        }
        if (!orca.host.has('workspace.open')) refusal('workspace_open_unavailable');

        const response = await orca.host.call('workspace.open', { workspaceId });
        if (response?.opened !== true) refusal('workspace_open_unconfirmed');
        return { workspaceId, opened: true };
    });
}
