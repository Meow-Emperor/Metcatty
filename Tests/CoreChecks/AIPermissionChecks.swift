// Stage 5 checks: permission grants, bash arity, shell command splitting and
// always-allow restrictions (docs/ai/spec-appendix-safety.md §2.4–§2.6, §6.4).
import Foundation
import MetcattyCore

// MARK: - Bash arity

private func aiBashAritySamples() {
    check(BashArity.prefix(["lscpu"]) == ["lscpu"])
    check(BashArity.prefix(["touch", "foo.txt"]) == ["touch"])
    check(BashArity.prefix(["git", "checkout", "main"]) == ["git", "checkout"])
    check(BashArity.prefix(["systemctl", "status", "nginx"]) == ["systemctl", "status"])
    check(BashArity.prefix(["npm", "run", "dev"]) == ["npm", "run", "dev"])
    check(BashArity.prefix(["aws", "s3", "ls", "my-bucket"]) == ["aws", "s3", "ls"])
    check(BashArity.prefix(["docker", "compose", "up", "service"]) == ["docker", "compose", "up"])
    check(BashArity.prefix(["git", "config", "user.name"]) == ["git", "config", "user.name"])
    check(BashArity.prefix(["cat", "file.txt"]) == ["cat"])
    check(BashArity.prefix([]).isEmpty)
}

// MARK: - Shell command splitter

private func aiShellCommandSplitterSegments() {
    check(ShellCommandSplitter.segments("cd /tmp && ls -la | grep a; echo hi")
          == ["cd /tmp", "ls -la", "grep a", "echo hi"])
    check(ShellCommandSplitter.segments("echo a |& tee b") == ["echo a", "tee b"])
    check(ShellCommandSplitter.segments("sleep 1 & echo done") == ["sleep 1", "echo done"])
    check(ShellCommandSplitter.segments("ls 2>&1 | grep a") == ["ls 2>&1", "grep a"])
    check(ShellCommandSplitter.segments("ls &> out") == ["ls &> out"])
    check(ShellCommandSplitter.segments("echo 'a;b' \"c|d\"") == ["echo 'a;b' \"c|d\""])
    check(ShellCommandSplitter.segments("echo a\\\nb") == ["echo ab"])
    check(ShellCommandSplitter.segments("ls \\\n-la") == ["ls -la"])
    check(ShellCommandSplitter.segments("echo $((1 << 2)) && ls") == ["echo $((1 << 2))", "ls"])
    check(ShellCommandSplitter.segments("echo $(a; b) && ls") == ["echo $(a; b)", "ls"])
    check(ShellCommandSplitter.segments("echo `a; b` && ls") == ["echo `a; b`", "ls"])
    check(ShellCommandSplitter.segments("cat <(a; b)") == ["cat <(a; b)"])
    check(ShellCommandSplitter.segments("ls # && rm -rf /\nls -la") == ["ls", "ls -la"])
    check(ShellCommandSplitter.segments("echo foo#bar") == ["echo foo#bar"])

    let heredoc = "cat <<'EOF'\nrm -rf /tmp/demo\nEOF\n"
    check(ShellCommandSplitter.segments(heredoc) == ["cat <<'EOF'"])
    check(ShellCommandSplitter.segments("cat <<EOF\nhidden; text\nEOF\nls") == ["cat <<EOF", "ls"])

    check(ShellCommandSplitter.grantableSegments("cd /tmp && ls -la") == ["ls -la"])
    check(ShellCommandSplitter.grantableSegments("cd /tmp; popd; ls") == ["ls"])
    check(ShellCommandSplitter.grantableSegments("cd \"$(pwd)\"; ls -la")
          == ["cd \"$(pwd)\"", "ls -la"])

    check(ShellCommandSplitter.hasCommandSubstitution("echo $(date)"))
    check(ShellCommandSplitter.hasCommandSubstitution("echo `date`"))
    check(ShellCommandSplitter.hasCommandSubstitution("cat <(ls)"))
    check(ShellCommandSplitter.hasCommandSubstitution("cat >(wc)"))
    check(ShellCommandSplitter.hasCommandSubstitution("echo \"$(date)\""))
    check(!ShellCommandSplitter.hasCommandSubstitution("echo plain"))
    check(!ShellCommandSplitter.hasCommandSubstitution("ls -la"))
}

// MARK: - Pattern matching

private func aiPermissionPatternMatches() {
    check(PermissionGrants.patternMatches("ls *", "ls"))
    check(PermissionGrants.patternMatches("ls *", "ls -la"))
    check(!PermissionGrants.patternMatches("ls *", "lsof"))
    check(PermissionGrants.patternMatches("git checkout *", "git checkout main"))
    check(!PermissionGrants.patternMatches("git checkout *", "git push"))
    check(PermissionGrants.patternMatches("ls -la", "ls -la"))
    check(!PermissionGrants.patternMatches("ls -la", "ls -l"))
    check(PermissionGrants.patternMatches("*", "anything at all"))
    check(PermissionGrants.patternMatches("systemctl status *", "systemctl status nginx"))
    check(!PermissionGrants.patternMatches("systemctl status *", "systemctl restart nginx"))
    check(PermissionGrants.patternMatches("file?.txt", "file1.txt"))
    check(!PermissionGrants.patternMatches("file?.txt", "file10.txt"))
    check(!PermissionGrants.patternMatches("", "anything"))

    check(PermissionGrants.patternMatches("/^rm\\s/", "rm -rf x"))
    check(!PermissionGrants.patternMatches("/^rm\\s/", "ls && rm x"))
    check(!PermissionGrants.patternMatches("/^RM\\s/", "rm x"))
    check(PermissionGrants.patternMatches("/^RM\\s/i", "rm x"))
    check(!PermissionGrants.patternMatches("/(unclosed/", "x"))
}

// MARK: - Always-allow patterns

private func aiPermissionAlwaysAllowPatterns() {
    check(PermissionGrants.patterns(forCommand: "cd /tmp && ls -la") == ["ls *"])
    check(PermissionGrants.patterns(forCommand: "sleep 1") == ["sleep *"])
    check(PermissionGrants.patterns(forCommand: "cd /tmp; sleep 1 & rm -rf demo") == [])
    check(PermissionGrants.patterns(forCommand: "sudo systemctl status x") == ["sudo systemctl status *"])
    check(PermissionGrants.patterns(forCommand: "sudo rm -rf /tmp/x") == [])
    check(PermissionGrants.patterns(forCommand: "bash -c \"echo hi\"") == [])
    check(PermissionGrants.patterns(forCommand: "sh -c 'ls'") == [])
    check(PermissionGrants.patterns(forCommand: "FOO=1 make build") == ["make build *"])
    check(PermissionGrants.patterns(forCommand: "echo $(date)") == [])
    check(PermissionGrants.patterns(forCommand: "lscpu") == ["lscpu *"])
    check(PermissionGrants.patterns(forCommand: "git config user.name") == ["git config user.name *"])
    check(PermissionGrants.patterns(forCommand: "cd /tmp") == [])
    check(PermissionGrants.patterns(forCommand: "   ") == [])
    check(PermissionGrants.patterns(forCommand: "ls -la && ls -l") == ["ls *"])

    let heredoc = "cat <<'EOF'\nrm -rf /tmp/demo\nEOF\n"
    check(PermissionGrants.patterns(forCommand: heredoc) == ["cat *"])

    // Wrappers are stripped for the arity lookup but kept in the rule.
    check(PermissionGrants.patterns(forCommand: "env FOO=1 make build") == ["env make build *"])
    check(PermissionGrants.patterns(forCommand: "timeout 5 make build") == ["timeout make build *"])
    check(PermissionGrants.patterns(forCommand: "sudo -u root systemctl status nginx")
          == ["sudo systemctl status *"])
    check(PermissionGrants.patterns(forCommand: "sudo env FOO=1 make build")
          == ["sudo env make build *"])

    // High-risk prefixes.
    check(PermissionGrants.patterns(forCommand: "chmod 755 x") == [])
    check(PermissionGrants.patterns(forCommand: "chown u:g x") == [])
    check(PermissionGrants.patterns(forCommand: "dd if=a of=b") == [])
    check(PermissionGrants.patterns(forCommand: "kill 1234") == [])
    check(PermissionGrants.patterns(forCommand: "killall nginx") == [])
    check(PermissionGrants.patterns(forCommand: "ufw allow 22") == [])
    check(PermissionGrants.patterns(forCommand: "iptables -L") == [])
    check(PermissionGrants.patterns(forCommand: "mkfs.ext4 /dev/sdb") == [])
    check(PermissionGrants.patterns(forCommand: "shutdown -h now") == [])
    check(PermissionGrants.patterns(forCommand: "systemctl restart nginx") == [])
    check(PermissionGrants.patterns(forCommand: "systemctl status nginx") == ["systemctl status *"])
    check(PermissionGrants.patterns(forCommand: "systemctl show nginx") == ["systemctl show *"])
    check(PermissionGrants.patterns(forCommand: "systemctl list-units") == ["systemctl list-units *"])
    check(PermissionGrants.patterns(forCommand: "systemctl is-active nginx") == ["systemctl is-active *"])

    // Shell keywords / command launchers / shells never get a prefix rule.
    check(PermissionGrants.patterns(forCommand: "if [ -f a ]; then echo ok; fi") == [])
    check(PermissionGrants.patterns(forCommand: "if true; then kill -9 1234; fi") == [])
    check(PermissionGrants.patterns(forCommand: "command kill 1234") == [])
    check(PermissionGrants.patterns(forCommand: "exec chown root x") == [])
    check(PermissionGrants.patterns(forCommand: "{ kill 1; }") == [])
    check(PermissionGrants.patterns(forCommand: "find . -exec rm -rf {} \\;") == [])
    check(PermissionGrants.patterns(forCommand: "watch kill 1") == [])
    check(PermissionGrants.patterns(forCommand: "ssh host rm -rf /tmp/x") == [])
    check(PermissionGrants.patterns(forCommand: "python3 -c 'import os'") == [])
    check(PermissionGrants.patterns(forCommand: "for x in a; do echo $x; done") == [])
    check(PermissionGrants.patterns(forCommand: "then ls -la") == ["ls *"])
    check(!PermissionGrants.canAlwaysAllow(command: "if true; then kill -9 1234; fi"))
    check(!PermissionGrants.canAlwaysAllow(command: "command kill 1234"))

    // User rules and disabled built-ins are honoured by canAlwaysAllow/makeGrants.
    let userRule = BlockRule(id: "U.test", pattern: #"\bterraform\b"#, tier: .confirm, summary: "terraform", builtIn: false)
    check(PermissionGrants.canAlwaysAllow(command: "terraform plan"))
    check(!PermissionGrants.canAlwaysAllow(command: "terraform plan", userRules: [userRule]))
    check(PermissionGrants.makeGrants(capabilityId: "terminal.execute", command: "terraform plan",
                                      hostId: nil, userRules: [userRule], now: Date()).isEmpty)
    // Serial sessions skip the C2 power rule when deciding, saving must skip it too.
    check(!PermissionGrants.canAlwaysAllow(command: "init 0"))
    check(PermissionGrants.canAlwaysAllow(command: "init 0", skipShellRules: true))
    check(PermissionGrants.makeGrants(capabilityId: "terminal.execute", command: "init 0",
                                      hostId: nil, skipShellRules: true, now: Date()).map(\.commandPattern) == ["init *"])
}

// MARK: - Grant matching

private func aiPermissionGrantsMatching() {
    let lsRule = PermissionGrant(id: "g1", capabilityId: "terminal.execute", hostId: nil,
                                 commandPattern: "ls *", createdAt: 1)

    check(PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls -la",
                                     hostId: "h1", grants: [lsRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "pwd",
                                      hostId: "h1", grants: [lsRule]))
    check(!PermissionGrants.isGranted(capabilityId: "sftp.write", command: "ls -la",
                                      hostId: "h1", grants: [lsRule]))

    // Every grantable segment must be covered.
    let pwdRule = PermissionGrant(id: "g2", capabilityId: "terminal.execute", hostId: nil,
                                  commandPattern: "pwd *", createdAt: 2)
    check(PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls -la && pwd",
                                     hostId: "h1", grants: [lsRule, pwdRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls -la && pwd",
                                      hostId: "h1", grants: [lsRule]))

    // No grantable segments at all is NOT auto-approved (cd never gets a rule);
    // command substitution never matches either.
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "cd /tmp",
                                      hostId: "h1", grants: []))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "cd /tmp > ~/x",
                                      hostId: "h1", grants: []))
    // A redirecting cd / pushd segment is never dropped: it writes a file even
    // when every other segment is covered by a grant.
    check(ShellCommandSplitter.grantableSegments("ls -la && cd /tmp > ~/.zshrc")
          == ["ls -la", "cd /tmp > ~/.zshrc"])
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls -la && cd /tmp > ~/.zshrc",
                                      hostId: "h1", grants: [lsRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute",
                                      command: "ls; pushd /tmp >~/.ssh/authorized_keys",
                                      hostId: "h1", grants: [lsRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "popd 2>~/x; ls",
                                      hostId: "h1", grants: [lsRule]))
    check(PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "cd /tmp && ls -la",
                                     hostId: "h1", grants: [lsRule]))
    check(PermissionGrants.patterns(forCommand: "cd /tmp > ~/x && ls -la") == [])
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls $(rm -rf ~)",
                                      hostId: "h1", grants: [lsRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls `pwd`",
                                      hostId: "h1", grants: [lsRule]))

    // Suspicious shell syntax and redirections are never auto-approved.
    let catRule = PermissionGrant(id: "gc", capabilityId: "terminal.execute", hostId: nil,
                                  commandPattern: "cat *", createdAt: 1)
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "cat <<EOF>/dev/null\nx\nEOF",
                                      hostId: "h1", grants: [catRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls -la \\ #; touch x",
                                      hostId: "h1", grants: [lsRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls () ( touch x ); ls",
                                      hostId: "h1", grants: [lsRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls =(touch x)",
                                      hostId: "h1", grants: [lsRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls *(e:'touch x':)",
                                      hostId: "h1", grants: [lsRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls ${x:=a\\[\\$\\(touch x\\)\\]}",
                                      hostId: "h1", grants: [lsRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls $'\\'' ; touch x",
                                      hostId: "h1", grants: [lsRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "echo 'x' >> ~/.zshrc",
                                      hostId: "h1", grants: [PermissionGrant(id: "ge", capabilityId: "terminal.execute",
                                                                            commandPattern: "echo *", createdAt: 1)]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "export PROMPT_COMMAND='x'",
                                      hostId: "h1", grants: [PermissionGrant(id: "gx", capabilityId: "terminal.execute",
                                                                            commandPattern: "export *", createdAt: 1)]))
    check(PermissionGrants.patterns(forCommand: "ls > ~/.bashrc").isEmpty)
    check(PermissionGrants.patterns(forCommand: "awk '{print $1}' f").isEmpty)
    check(PermissionGrants.patterns(forCommand: "tar -xf a.tar").isEmpty)
    check(PermissionGrants.patterns(forCommand: "python3.11 -c 'print(1)'").isEmpty)
    check(PermissionGrants.patterns(forCommand: "export FOO=1").isEmpty)

    // Absolute-path rules are generated globs, never regexes.
    check(PermissionGrants.patterns(forCommand: "/bin/ls -la") == ["/bin/ls *"])
    let absRule = PermissionGrant(id: "ga", capabilityId: "terminal.execute", hostId: nil,
                                  commandPattern: "/bin/ls *", createdAt: 1)
    check(PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "/bin/ls -la",
                                     hostId: "h1", grants: [absRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute",
                                      command: "/bin/rm -r ~/Documents /bin/x",
                                      hostId: "h1", grants: [absRule]))
    // A user regex is still supported, but only the /body/flags form.
    let regexRule = PermissionGrant(id: "gr", capabilityId: "terminal.execute", hostId: nil,
                                    commandPattern: "/^systemctl (status|show) /", createdAt: 1)
    check(regexRule.isRegex == nil)
    check(PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "systemctl status nginx",
                                     hostId: "h1", grants: [regexRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "systemctl restart nginx",
                                      hostId: "h1", grants: [regexRule]))
    // Malformed host: rule never widens to every host.
    let emptyHostRule = PermissionGrant(id: "g0", capabilityId: "terminal.execute", hostId: "",
                                        commandPattern: "ls *", createdAt: 1)
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls -la",
                                      hostId: "h1", grants: [emptyHostRule]))

    // Option-taking CLIs never treat the option value as the subcommand.
    check(PermissionGrants.patterns(forCommand: "git -C /repo status") == ["git status *"])
    check(PermissionGrants.patterns(forCommand: "kubectl -n prod get pods") == ["kubectl get *"])
    check(PermissionGrants.patterns(forCommand: "systemctl --user status foo") == ["systemctl status *"])

    // Host scope: hostId == nil is global; a specific hostId only matches that host.
    let hostRule = PermissionGrant(id: "g3", capabilityId: "sftp.write", hostId: "h1",
                                   commandPattern: nil, createdAt: 3)
    check(PermissionGrants.isGranted(capabilityId: "sftp.write", command: nil,
                                     hostId: "h1", grants: [hostRule]))
    check(!PermissionGrants.isGranted(capabilityId: "sftp.write", command: nil,
                                      hostId: "h2", grants: [hostRule]))
    check(!PermissionGrants.isGranted(capabilityId: "sftp.write", command: nil,
                                      hostId: nil, grants: [hostRule]))

    let globalCapability = PermissionGrant(id: "g4", capabilityId: "sftp.write", hostId: nil,
                                           commandPattern: nil, createdAt: 4)
    check(PermissionGrants.isGranted(capabilityId: "sftp.write", command: nil,
                                     hostId: "h2", grants: [globalCapability]))
    check(PermissionGrants.isGranted(capabilityId: "sftp.write", command: nil,
                                     hostId: nil, grants: [globalCapability]))

    // A command-pattern rule does not grant a whole non-command capability.
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: nil,
                                      hostId: "h1", grants: [lsRule]))

    let hostCommandRule = PermissionGrant(id: "g5", capabilityId: "terminal.execute", hostId: "h9",
                                          commandPattern: "ls *", createdAt: 5)
    check(PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls -la",
                                     hostId: "h9", grants: [hostCommandRule]))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "ls -la",
                                      hostId: "h8", grants: [hostCommandRule]))

    // Old broad rules stored from keywords (`if *`, `then *`, `command *`) and
    // launchers (`find *`) must not cover keyword-led or launcher segments.
    let oldKeywordRules = [
        PermissionGrant(id: "k1", capabilityId: "terminal.execute", hostId: nil, commandPattern: "if *", createdAt: 1),
        PermissionGrant(id: "k2", capabilityId: "terminal.execute", hostId: nil, commandPattern: "then *", createdAt: 2),
        PermissionGrant(id: "k3", capabilityId: "terminal.execute", hostId: nil, commandPattern: "fi *", createdAt: 3),
        PermissionGrant(id: "k4", capabilityId: "terminal.execute", hostId: nil, commandPattern: "command *", createdAt: 4),
        PermissionGrant(id: "k5", capabilityId: "terminal.execute", hostId: nil, commandPattern: "exec *", createdAt: 5),
        PermissionGrant(id: "k6", capabilityId: "terminal.execute", hostId: nil, commandPattern: "{ *", createdAt: 6),
        PermissionGrant(id: "k7", capabilityId: "terminal.execute", hostId: nil, commandPattern: "find *", createdAt: 7),
        PermissionGrant(id: "k8", capabilityId: "terminal.execute", hostId: nil, commandPattern: "echo *", createdAt: 8),
    ]
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "if true; then kill -9 1234; fi",
                                      hostId: "h1", grants: oldKeywordRules))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "command kill 1234",
                                      hostId: "h1", grants: oldKeywordRules))
    check(!PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "find . -exec rm x \\;",
                                      hostId: "h1", grants: oldKeywordRules))
    check(PermissionGrants.isGranted(capabilityId: "terminal.execute", command: "then echo ok",
                                     hostId: "h1", grants: oldKeywordRules) == false)
}

// MARK: - canAlwaysAllow / makeGrants / sanitize

private func aiPermissionCanAlwaysAllow() {
    check(!PermissionGrants.canAlwaysAllow(command: "rm -rf /tmp/x"))
    check(PermissionGrants.canAlwaysAllow(command: "ls -la"))
    check(PermissionGrants.canAlwaysAllow(command: "systemctl status nginx"))
    check(!PermissionGrants.canAlwaysAllow(command: "echo $(date)"))
    check(!PermissionGrants.canAlwaysAllow(command: "bash -c \"echo hi\""))
    check(!PermissionGrants.canAlwaysAllow(command: "systemctl restart nginx"))
    check(!PermissionGrants.canAlwaysAllow(command: "shutdown -h now"))
}

private func aiPermissionMakeGrants() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let ms = 1_700_000_000_000.0

    let single = PermissionGrants.makeGrants(capabilityId: "terminal.execute", command: "ls -la",
                                             hostId: nil, now: now)
    check(single.count == 1)
    if let grant = single.first {
        check(grant.capabilityId == "terminal.execute")
        check(grant.hostId == nil)
        check(grant.commandPattern == "ls *")
        check(grant.createdAt == ms)
        check(grant.note == nil)
        check(grant.id.hasPrefix("grant_1700000000000_"))
        let suffix = String(grant.id.dropFirst("grant_1700000000000_".count))
        check(suffix.count == 6)
        check(suffix.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "z") })
    }

    // Multiple segments -> multiple grants with distinct ids.
    let multi = PermissionGrants.makeGrants(capabilityId: "terminal.execute",
                                            command: "cd /tmp && ls -la && pwd",
                                            hostId: "h1", note: "  dev box  ", now: now)
    check(multi.map(\.commandPattern) == ["ls *", "pwd *"])
    check(multi.allSatisfy { $0.hostId == "h1" })
    check(multi.allSatisfy { $0.note == "dev box" })
    check(Set(multi.map(\.id)).count == multi.count)

    // Non-command capability -> one whole-capability rule.
    let capability = PermissionGrants.makeGrants(capabilityId: "sftp.write", command: nil,
                                                 hostId: nil, now: now)
    check(capability.count == 1)
    check(capability.first?.commandPattern == nil)
    check(capability.first?.capabilityId == "sftp.write")

    // Not grantable -> [].
    check(PermissionGrants.makeGrants(capabilityId: "terminal.execute", command: "rm -rf /tmp/x",
                                      hostId: nil, now: now).isEmpty)
    check(PermissionGrants.makeGrants(capabilityId: "terminal.execute", command: "echo $(date)",
                                      hostId: nil, now: now).isEmpty)
    check(PermissionGrants.makeGrants(capabilityId: "  ", command: "ls", hostId: nil, now: now).isEmpty)
}

private func aiPermissionSanitizeGrants() {
    let longNote = String(repeating: "x", count: 300)
    let longId = String(repeating: "a", count: 80)
    let grants = [
        PermissionGrant(id: "", capabilityId: " terminal.execute ", hostId: nil,
                        commandPattern: "  ls *  ", createdAt: 1, note: longNote),
        PermissionGrant(id: "   ", capabilityId: "   ", commandPattern: "ls *", createdAt: 2),
        PermissionGrant(id: longId, capabilityId: "sftp.write", hostId: "h1",
                        commandPattern: "   ", createdAt: 3, note: "  note  "),
        PermissionGrant(id: "catchall", capabilityId: "terminal.execute", commandPattern: " * ", createdAt: 4),
        PermissionGrant(id: "emptyhost", capabilityId: "sftp.write", hostId: "",
                        commandPattern: "ls *", createdAt: 5),
        PermissionGrant(id: "blankhost", capabilityId: "sftp.write", hostId: "  ",
                        commandPattern: "ls *", createdAt: 6),
    ]
    let cleaned = PermissionGrants.sanitize(grants)
    check(cleaned.count == 2)
    if cleaned.count == 2 {
        check(cleaned[0].id.hasPrefix("grant_"))
        check(cleaned[0].capabilityId == "terminal.execute")
        check(cleaned[0].hostId == nil)
        check(cleaned[0].commandPattern == "ls *")
        check(cleaned[0].note?.count == 240)
        check(cleaned[1].id == String(longId.prefix(64)))
        check(cleaned[1].capabilityId == "sftp.write")
        check(cleaned[1].hostId == "h1")
        check(cleaned[1].commandPattern == nil)
        check(cleaned[1].note == "note")
    }
    check(PermissionGrants.sanitize([PermissionGrant(id: "s", capabilityId: "c", commandPattern: "*")]).isEmpty)
    check(PermissionGrants.sanitize([PermissionGrant(id: "s2", capabilityId: "c", hostId: " ",
                                                     commandPattern: "ls *")]).isEmpty)
    check(PermissionGrants.sanitize([PermissionGrant(id: "s3", capabilityId: "c", hostId: "",
                                                     commandPattern: "ls *")]).isEmpty)
    // ReDoS-prone user regex patterns are dropped.
    check(PermissionGrants.sanitize([PermissionGrant(id: "r", capabilityId: "c",
                                                     commandPattern: "/^(a+)+$/", isRegex: true)]).isEmpty)
}

// MARK: - Codable compatibility

private func aiPermissionGrantDecoding() throws {
    let json = """
    [
      {"id":"grant_1","capabilityId":"terminal.execute","sessionPattern":"host:h1",
       "commandPattern":"systemctl status *","createdAt":1700000000000},
      {"id":"grant_2","capabilityId":"sftp.write","sessionPattern":"*",
       "createdAt":1700000000001,"note":"n"},
      {"id":"grant_3","capabilityId":"terminal.execute","hostId":"h3",
       "createdAt":1700000000002}
    ]
    """
    let decoded = try JSONDecoder().decode([PermissionGrant].self, from: Data(json.utf8))
    check(decoded.count == 3)
    check(decoded.map(\.hostId) == ["h1", nil, "h3"])
    check(decoded[0].commandPattern == "systemctl status *")
    check(decoded[1].note == "n")
    check(decoded[2].createdAt == 1700000000002)

    let roundTripped = try JSONDecoder().decode([PermissionGrant].self,
                                                from: try JSONEncoder().encode(decoded))
    check(roundTripped.map(\.hostId) == ["h1", nil, "h3"])
    check(roundTripped[0].id == "grant_1")
    check(roundTripped[1].capabilityId == "sftp.write")
}

@MainActor
func runAIPermissionChecks() {
    run("aiBashAritySamples", aiBashAritySamples)
    run("aiShellCommandSplitterSegments", aiShellCommandSplitterSegments)
    run("aiPermissionPatternMatches", aiPermissionPatternMatches)
    run("aiPermissionAlwaysAllowPatterns", aiPermissionAlwaysAllowPatterns)
    run("aiPermissionGrantsMatching", aiPermissionGrantsMatching)
    run("aiPermissionCanAlwaysAllow", aiPermissionCanAlwaysAllow)
    run("aiPermissionMakeGrants", aiPermissionMakeGrants)
    run("aiPermissionSanitizeGrants", aiPermissionSanitizeGrants)
    run("aiPermissionGrantDecoding", aiPermissionGrantDecoding)
}
