// Metcatty — GPL-3.0-or-later.
// Catty Agent P1 tool catalogue (docs/ai/netcatty-catty-spec.md §7.1–§7.2).
// Names, descriptions and input schemas are copied verbatim from Netcatty's
// generated `cattyToolSpecs.json` so they can be diffed against upstream.
// Inputs are only strings and numbers.
import Foundation

extension CattyTools {
    // MARK: - Background jobs

    public static let terminalStart = AgentToolSpec(
        name: "terminal_start",
        capabilityId: "terminal.start",
        description: "Start a long-running command in a terminal session. Use this instead of the local shell for long-running commands on a Netcatty terminal or remote host. Call get_environment first to resolve the sessionId. Prefer for builds, scans, log-following, or anything likely to exceed about 2 minutes. Shell state such as cd or export does not persist between calls — combine cd with the command.",
        inputSchema: schema([
            ("sessionId", "string", "The terminal session ID to start a long-running command on."),
            ("command", "string", "The command to start in the target session."),
        ], required: ["sessionId", "command"]),
        policy: ToolPolicy(write: true, longRunning: true, bypassesApproval: false, bypassesChatCancel: false, grantable: true)
    )

    public static let terminalPoll = AgentToolSpec(
        name: "terminal_poll",
        capabilityId: "terminal.poll",
        description: "Poll incremental output from a long-running terminal job. Wait at least about 30 seconds between polls unless output justifies checking sooner.",
        inputSchema: schema([
            ("jobId", "string", "The background job ID returned by terminal_start."),
            ("offset", "number", "Character offset from a previous poll (default 0)."),
        ], required: ["jobId"]),
        policy: ToolPolicy.readOnly
    )

    public static let terminalStop = AgentToolSpec(
        name: "terminal_stop",
        capabilityId: "terminal.stop",
        description: "Stop a long-running terminal job.",
        inputSchema: schema([
            ("jobId", "string", "The background job ID returned by terminal_start."),
        ], required: ["jobId"]),
        policy: ToolPolicy(write: true, bypassesObserverBlock: true, bypassesApproval: true, bypassesChatCancel: true, grantable: false)
    )

    // MARK: - SFTP

    public static let sftpList = AgentToolSpec(
        name: "sftp_list",
        capabilityId: "sftp.list",
        description: "List a remote directory over the session file backend (SFTP or SCP-mode).",
        inputSchema: schema([
            ("sessionId", "string", "SFTP session ID."),
            ("path", "string", "Remote directory path."),
        ], required: ["sessionId", "path"]),
        policy: ToolPolicy(write: false, sensitiveRead: true, longRunning: true, bypassesApproval: true, bypassesChatCancel: true)
    )

    public static let sftpStat = AgentToolSpec(
        name: "sftp_stat",
        capabilityId: "sftp.stat",
        description: "Get remote file metadata over the session file backend (SFTP or SCP-mode).",
        inputSchema: schema([
            ("sessionId", "string", "SFTP session ID."),
            ("path", "string", "Remote path to stat."),
        ], required: ["sessionId", "path"]),
        policy: ToolPolicy(write: false, sensitiveRead: true, longRunning: true, bypassesApproval: true, bypassesChatCancel: true)
    )

    public static let sftpHome = AgentToolSpec(
        name: "sftp_home",
        capabilityId: "sftp.home",
        description: "Get the remote home directory for a session.",
        inputSchema: schema([
            ("sessionId", "string", "SFTP session ID."),
        ], required: ["sessionId"]),
        policy: ToolPolicy(write: false, sensitiveRead: true, longRunning: true, bypassesApproval: true, bypassesChatCancel: true)
    )

    public static let sftpReadFile = AgentToolSpec(
        name: "sftp_read_file",
        capabilityId: "sftp.read",
        description: "Read a remote file over the session file backend (SFTP or SCP-mode).",
        inputSchema: schema([
            ("sessionId", "string", "SFTP session ID."),
            ("path", "string", "Remote file path to read."),
        ], required: ["sessionId", "path"]),
        policy: ToolPolicy(write: false, sensitiveRead: true, longRunning: true, bypassesApproval: true, bypassesChatCancel: true)
    )

    public static let sftpWriteFile = AgentToolSpec(
        name: "sftp_write_file",
        capabilityId: "sftp.write",
        description: "Write a remote file over the session file backend (SFTP or SCP-mode).",
        inputSchema: schema([
            ("sessionId", "string", "SFTP session ID."),
            ("path", "string", "Remote file path to write."),
            ("content", "string", "File content to write."),
        ], required: ["sessionId", "path", "content"]),
        policy: ToolPolicy(write: true, longRunning: true, bypassesApproval: false, bypassesChatCancel: false, grantable: true)
    )

    public static let sftpMkdir = AgentToolSpec(
        name: "sftp_mkdir",
        capabilityId: "sftp.mkdir",
        description: "Create a remote directory over the session file backend (SFTP or SCP-mode).",
        inputSchema: schema([
            ("sessionId", "string", "SFTP session ID."),
            ("path", "string", "Remote directory path to create."),
        ], required: ["sessionId", "path"]),
        policy: ToolPolicy(write: true, longRunning: true, bypassesApproval: false, bypassesChatCancel: false, grantable: true)
    )

    public static let sftpDelete = AgentToolSpec(
        name: "sftp_delete",
        capabilityId: "sftp.delete",
        description: "Delete a remote file or directory over the session file backend (SFTP or SCP-mode).",
        inputSchema: schema([
            ("sessionId", "string", "SFTP session ID."),
            ("path", "string", "Remote file or directory path to delete."),
        ], required: ["sessionId", "path"]),
        policy: ToolPolicy(write: true, longRunning: true, bypassesApproval: false, bypassesChatCancel: false, grantable: true)
    )

    public static let sftpRename = AgentToolSpec(
        name: "sftp_rename",
        capabilityId: "sftp.rename",
        description: "Rename a remote file or directory over the session file backend (SFTP or SCP-mode).",
        inputSchema: schema([
            ("sessionId", "string", "SFTP session ID."),
            ("oldPath", "string", "Current remote path."),
            ("newPath", "string", "New remote path."),
        ], required: ["sessionId", "oldPath", "newPath"]),
        policy: ToolPolicy(write: true, longRunning: true, bypassesApproval: false, bypassesChatCancel: false, grantable: true)
    )

    public static let sftpChmod = AgentToolSpec(
        name: "sftp_chmod",
        capabilityId: "sftp.chmod",
        description: "Change remote file permissions over the session file backend (SFTP or SCP-mode).",
        inputSchema: schema([
            ("sessionId", "string", "SFTP session ID."),
            ("path", "string", "Remote file path."),
            ("mode", "string", "Octal permission mode (e.g. 755)."),
        ], required: ["sessionId", "path", "mode"]),
        policy: ToolPolicy(write: true, longRunning: true, bypassesApproval: false, bypassesChatCancel: false, grantable: true)
    )

    // MARK: - Snippets

    public static let snippetsList = AgentToolSpec(
        name: "snippets_list",
        capabilityId: "vault.snippets.list",
        description: "List code snippets stored in the vault.",
        inputSchema: schema([]),
        policy: ToolPolicy.readOnly
    )

    public static let snippetsGet = AgentToolSpec(
        name: "snippets_get",
        capabilityId: "vault.snippets.get",
        description: "Get a single code snippet from the vault.",
        inputSchema: schema([
            ("snippetId", "string", "Snippet ID."),
        ], required: ["snippetId"]),
        policy: ToolPolicy.readOnly
    )

    public static let snippetsRun = AgentToolSpec(
        name: "snippets_run",
        capabilityId: "vault.snippets.run",
        description: "Run a vault snippet or automation script in a terminal session. Text snippets paste shell commands; scripts (kind=script) run via the nct JavaScript runtime. Text snippets (kind=snippet) paste shell commands with optional named placeholders written with two curly braces on each side. Scripts (kind=script) run via nct JavaScript runtime — use scripts_run for script-only workflows.",
        inputSchema: schema([
            ("snippetId", "string", "Snippet ID to run."),
            ("sessionId", "string", "Terminal session ID to execute on."),
            ("variables", "string", "JSON object of snippet variable values."),
            ("wait", "string", "Set to true to wait for script completion when kind=script."),
        ], required: ["snippetId", "sessionId"]),
        policy: ToolPolicy(write: true, longRunning: true, bypassesApproval: false, bypassesChatCancel: false, grantable: true)
    )

    // MARK: - Port forwarding

    public static let portforwardRulesList = AgentToolSpec(
        name: "portforward_rules_list",
        capabilityId: "portforward.rules.list",
        description: "List persisted port forwarding rules.",
        inputSchema: schema([]),
        policy: ToolPolicy.readOnly
    )

    public static let portforwardTunnelsList = AgentToolSpec(
        name: "portforward_tunnels_list",
        capabilityId: "portforward.tunnels.list",
        description: "List active port forwarding tunnels.",
        inputSchema: schema([]),
        policy: ToolPolicy.readOnly
    )

    public static let portforwardStart = AgentToolSpec(
        name: "portforward_start",
        capabilityId: "portforward.start",
        description: "Start a port forwarding tunnel for a rule.",
        inputSchema: schema([
            ("ruleId", "string", "Port forwarding rule ID."),
        ], required: ["ruleId"]),
        policy: ToolPolicy(write: true, longRunning: true, bypassesApproval: false, bypassesChatCancel: false, grantable: true)
    )

    public static let portforwardStop = AgentToolSpec(
        name: "portforward_stop",
        capabilityId: "portforward.stop",
        description: "Stop an active port forwarding tunnel.",
        inputSchema: schema([
            ("ruleId", "string", "Port forwarding rule ID."),
        ], required: ["ruleId"]),
        policy: ToolPolicy(write: true, bypassesApproval: false, bypassesChatCancel: false, grantable: true)
    )

    // MARK: - Sessions

    public static let sessionReconnect = AgentToolSpec(
        name: "session_reconnect",
        capabilityId: "session.reconnect",
        description: "Request reconnect of a disconnected session in the current scope, preserving its tab and workspace. Does not restart connected sessions or replay commands. Returns acknowledgement, not shell readiness. Recovery is limited to three attempts with 2/5 second backoff in a 120 second incident; inspect authentication or exhausted recovery instead of retrying indefinitely.",
        inputSchema: schema([
            ("sessionId", "string", "An existing disconnected terminal session ID in the current granted scope."),
        ], required: ["sessionId"]),
        policy: ToolPolicy(write: true, bypassesApproval: false, bypassesChatCancel: false, grantable: true)
    )

    public static let sessionClose = AgentToolSpec(
        name: "session_close",
        capabilityId: "session.close",
        description: "Close a terminal session previously opened by host_open in the current AI scope.",
        inputSchema: schema([
            ("sessionId", "string", "The session ID returned by host_open."),
        ], required: ["sessionId"]),
        // Netcatty bypasses approval only because it allows closing host_open
        // sessions exclusively. Metcatty applies an ownership check in the
        // handler (only AI-opened sessions can be closed), and still requires
        // approval and respects observer mode.
        policy: ToolPolicy(write: true, bypassesObserverBlock: false, bypassesApproval: false, bypassesChatCancel: false, grantable: false)
    )

    // MARK: - Workspace

    public static let workspaceGetInfo = AgentToolSpec(
        name: "workspace_get_info",
        capabilityId: "harness.workspace.get_info",
        description: "Get information about the current workspace, including all terminal sessions and their connection status.",
        inputSchema: schema([]),
        policy: ToolPolicy.readOnly
    )

    public static let workspaceGetSessionInfo = AgentToolSpec(
        name: "workspace_get_session_info",
        capabilityId: "harness.workspace.get_session_info",
        description: "Get detailed information about a specific terminal or SFTP session.",
        inputSchema: schema([
            ("sessionId", "string", "The session ID to get information about."),
        ], required: ["sessionId"]),
        policy: ToolPolicy.readOnly
    )

    // MARK: - Vault (read-only)

    public static let vaultHostsList = AgentToolSpec(
        name: "vault_hosts_list",
        capabilityId: "vault.host.list",
        description: "List saved hosts in the vault (metadata only — no passwords or keys). Use when the user names a saved Netcatty host but get_environment has no matching live session. Resolve the hostId here, call host_open, then call get_environment to obtain the new sessionId. Use query with the host name the user gave, or group, to narrow the list instead of returning every host.",
        inputSchema: schema([
            ("query", "string", "Optional case-insensitive search text. Every space-separated word must match the label, hostname, username, or tags. Does not search group."),
            ("group", "string", "Optional group path (e.g. prod). Includes subgroups: prod matches prod/web but not production. Case-sensitive."),
        ]),
        policy: ToolPolicy(write: false, sensitiveRead: true, bypassesApproval: true, bypassesChatCancel: true)
    )

    public static let hostGet = AgentToolSpec(
        name: "host_get",
        capabilityId: "vault.host.get",
        description: "Get host metadata from the vault.",
        inputSchema: schema([
            ("hostId", "string", "Vault host ID."),
        ], required: ["hostId"]),
        policy: ToolPolicy(write: false, sensitiveRead: true, bypassesApproval: true, bypassesChatCancel: true)
    )
}
