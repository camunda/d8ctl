/// d8ctl — generated Camunda 8 Orchestration Cluster CLI (spike).
module d8ctl.app;

@safe:

import camunda.runtime;
import d8ctl.completion : complete, completeJson, completeWords, install, script;
import d8ctl.catalog : Command, catalogOperationCount, commandsFor, commandsIn, commandsUnderPath, namespaces;
import d8ctl.extensions;
import d8ctl.version_ : cliVersion;
import d8ctl.dispatch;
import d8ctl.help;
import d8ctl.parse;
import d8ctl.output;
import d8ctl.profiles;
import d8ctl.safeio : isTerminal, stdErr, stdOut, terminalColumns;

int run(string[] args)
{
    return run(args, defaultDirs());
}

/// `run` against explicit profile/config dirs (tests pass a temp dir).
int run(string[] args, Dirs dirs)
{
    // args[0] is the program name.
    auto argv = args.length > 1 ? args[1 .. $] : (string[]).init;
    Result r;
    // Shell completion (#34) runs before the parser: `__complete` must
    // answer for half-typed command lines the parser would reject.
    if (argv.length && argv[0] == "__complete")
    {
        stdOut.write(complete(argv[1 .. $], dirs));
        return 0;
    }
    if (argv.length && argv[0] == "completion")
        return completionCommand(argv[1 .. $]);
    // Agent-native discovery (d8ctl#46): offline, JSON only.
    if (argv.length && argv[0] == "complete")
        return completeCommand(argv[1 .. $], dirs);
    if (argv.length && argv[0] == "catalog")
        return catalogCommand(argv[1 .. $], dirs);
    try
        r = parse(argv, dirs.d8ctl);
    catch (ExtensionException e)
        return fail(r, Failure(ErrorKind.config, e.msg));
    final switch (r.kind)
    {
    case Kind.helpRoot:
        if (r.flags.json)
        {
            const(Command)[] all;
            foreach (ns; namespaces()) all ~= commandsIn(ns);
            stdOut.writeln(commandsHelpJson(all));
        }
        else
            stdOut.writeln(rootHelp());
        return 0;
    case Kind.helpNs:
        if (r.flags.json)
            stdOut.writeln(commandsHelpJson(commandsIn(r.ns, r.extCatalog, r.extRows, r.flags.operator)));
        else
            stdOut.writeln(nsHelp(r.ns, r.flags.order, r.extCatalog, r.extRows, r.flags.operator));
        return 0;
    case Kind.helpResource:
        if (r.flags.json)
        {
            import std.array : split;

            auto cmds = commandsFor(r.ns, r.resource, r.extCatalog, r.extRows, r.flags.operator);
            if (!cmds.length && r.extCatalog !is null) // an x-cli command group
                cmds = commandsUnderPath(r.extRows, r.resource.split(" "), r.flags.operator);
            stdOut.writeln(commandsHelpJson(cmds));
        }
        else
            stdOut.writeln(resourceHelp(r.ns, r.resource, r.extCatalog, r.extRows, r.flags.operator));
        return 0;
    case Kind.helpCommand:
        {
            // An x-cli command that is also a group lists what is under it.
            const(Command)[] subs;
            if (r.extCatalog !is null && r.command.paths.length)
                subs = commandsUnderPath(r.extRows, r.command.paths[0], r.flags.operator);
            if (r.flags.json)
                stdOut.writeln(commandHelpJson(r.command, subs));
            else
                stdOut.writeln(commandHelp(r.command) ~ subcommandsText(subs));
        }
        return 0;
    case Kind.version_:
        stdOut.writeln(versionString);
        return 0;
    case Kind.helpProfile:
        stdOut.writeln(profileHelp());
        return 0;
    case Kind.helpExtension:
        stdOut.writeln(extensionHelp());
        return 0;
    case Kind.error:
        return fail(r, Failure(ErrorKind.usage, r.message));
    case Kind.profile:
        try
        {
            stdOut.write(profileCommand(dirs, r.positionals, r.flags.config,
                r.flags.bare, configFromEnv(), r.flags.headers));
            return 0;
        }
        catch (Exception e)
            return fail(r, classify(e, null));
    case Kind.extension:
        try
        {
            auto sources = loadSources(dirs);
            foreach (w; sources.warnings) warn(r, w);
            import std.process : environment;

            stdOut.write(extensionCommand(dirs.d8ctl, sources, r.positionals,
                r.flags.named, r.flags.bare, &fetchSpecHttp, r.flags.profile,
                r.flags.config, r.flags.headers, environment.get("D8CTL_PROFILE"),
                (string w) @safe { warn(r, w); }));
            return 0;
        }
        catch (Exception e)
            return fail(r, classify(e, null));
    case Kind.invoke:
        auto stats = new RetryStats;
        try
        {
            import std.process : environment;

            auto sources = loadSources(dirs);
            foreach (w; sources.warnings) warn(r, w);
            if (r.extCatalog !is null)
                return invokeExtension(dirs, sources, r, stats);
            auto conn = resolveConnection(sources, r.flags.profile,
                environment.get("D8CTL_PROFILE"), r.flags.config,
                (string k) => environment.get(k), r.flags.headers);
            auto overrides = conn.overrides.dup;
            applyRetryDefaults(overrides, (string k) => environment.get(k));
            auto client = countedTransport(overrides, stats,
                (string[string] o) => Transport.fromEnv(o));
            client.userAgent = "d8ctl/" ~ cliVersion;
            // Dry-run preview: env-only CAMUNDA_DEFAULT_HEADERS never enter
            // conn.overrides (resolveConnection leaves them to the SDK), but
            // Transport.fromEnv still sends them — show them either way.
            auto previewHeaders = conn.overrides.get(headersKey,
                environment.get(headersKey, null));
            writeResult(invoke(client, r, previewHeaders, null, prettyJson(r), stats, terminalColumns(stdOut)));
            idempotencyWarning(r, stats);
            return 0;
        }
        catch (Exception e)
            return fail(r, classify(e, r.command is null ? null : r.command.operationId, stats));
    }
}

/// `d8ctl completion bash|zsh|fish|powershell|install [--shell=…]`.
private int completionCommand(string[] args)
{
    import std.algorithm : startsWith;
    import std.process : environment;

    Result r;
    string shell;
    string[] pos;
    foreach (a; args)
    {
        if (a.startsWith("--shell="))
            shell = a[8 .. $];
        else if (a == "--help" || a == "-h")
            pos = ["help"];
        else
            pos ~= a;
    }
    if (!pos.length || pos[0] == "help")
    {
        stdOut.write(completionHelp);
        return pos.length ? 0 : fail(r, Failure(ErrorKind.usage,
            "completion needs a shell: bash, zsh, fish, powershell or install"));
    }
    try
    {
        if (pos[0] == "install")
            stdOut.write(install(shell, environment.get("HOME", environment.get("USERPROFILE", "")),
                environment.get("SHELL", "")));
        else
            stdOut.write(script(pos[0]));
        return 0;
    }
    catch (Exception e)
        return fail(r, classify(e, null));
}

/// `d8ctl complete --json --tokens='…'|--line='…'` (d8ctl#46).
private int completeCommand(string[] args, Dirs dirs)
{
    import std.algorithm : canFind;

    Result r;
    if (args.canFind("--help") || args.canFind("-h"))
    {
        stdOut.write(completeHelp);
        return 0;
    }
    if (!args.canFind("--json"))
        return fail(r, Failure(ErrorKind.usage, "complete needs --json (`__complete` is the shell protocol)"));
    try
    {
        stdOut.writeln(completeJson(completeWords(args), dirs));
        return 0;
    }
    catch (UsageException e)
        return fail(r, classify(e, null));
}

private enum completeHelp = `d8ctl complete --json — completion for programs

Usage:
  d8ctl complete --json --tokens='cluster jobs activate --ty'
  d8ctl complete --json --line='d8ctl cluster jobs activate --ty'

--tokens: the words after d8ctl; --line: a whole line (a leading d8ctl is
dropped). Split on whitespace, no quoting; end with a space to ask for the
next word. Prints {"items":[{"value","description"}],"noSpace":bool}.
A query flag with a spec example offers it as a hint; any value is accepted.
Same answers as d8ctl __complete, which stays the shell protocol. Offline.
`;

/// `d8ctl catalog --json [--namespace=…] [--resource=…] [--operator]` (d8ctl#46).
private int catalogCommand(string[] args, Dirs dirs)
{
    import std.algorithm : startsWith;
    import std.file : FileException;

    Result r;
    bool json, op;
    string ns, res;
    foreach (a; args)
    {
        if (a == "--json") json = true;
        else if (a == "--operator") op = true;
        else if (a.startsWith("--namespace=")) ns = a[12 .. $];
        else if (a.startsWith("--resource=")) res = a[11 .. $];
        else if (a == "--help" || a == "-h")
        {
            stdOut.write(catalogHelp);
            return 0;
        }
        else
            return fail(r, Failure(ErrorKind.usage, "catalog: unknown argument " ~ a));
    }
    if (!json)
        return fail(r, Failure(ErrorKind.usage, "catalog needs --json"));
    CatalogNamespace[] nss;
    foreach (n; namespaces())
        nss ~= CatalogNamespace(n, "Camunda 8 Orchestration Cluster API", commandsIn(n, null, null, true));
    string[] exts;
    try
        exts = listExtensionNames(dirs.d8ctl);
    catch (FileException e) // an unreadable extensions dir: cluster only
        warn(r, e.msg);
    foreach (e; exts)
    {
        if (ns.length && ns != e)
            continue;
        try
        {
            auto er = parse([e], dirs.d8ctl);
            if (er.extCatalog !is null)
                nss ~= CatalogNamespace(e, "Extension", er.extRows);
        }
        catch (ExtensionException x) // a broken extension: list the rest
            warn(r, x.msg);
        catch (FileException x) // an unreadable cached spec: list the rest
            warn(r, e ~ ": " ~ x.msg);
    }
    if (ns.length)
    {
        bool found;
        foreach (ref n; nss) found |= n.name == ns;
        if (!found)
            return fail(r, Failure(ErrorKind.usage, "catalog: no loaded namespace " ~ ns));
    }
    stdOut.writeln(catalogJson(nss, ns, res, op));
    return 0;
}

private enum catalogHelp = `d8ctl catalog --json — the loaded command surface

Usage:
  d8ctl catalog --json [--namespace=NAME] [--resource=NAME] [--operator]

One offline JSON tree of every loaded namespace (cluster plus installed
extensions): {"namespaces":[{"name","summary","resources":[{"name","verbs":[…]}]}]}.
Each verb has the same fields as that command's --help --json, plus "verb".
--operator includes operator-only extension operations.
`;

private enum completionHelp = `d8ctl completion — shell completion

Usage:
  d8ctl completion bash|zsh|fish|powershell   Print the script
  d8ctl completion install [--shell=bash|zsh|fish]
                                              Add it to your shell's startup

Load it for this session:
  bash         source <(d8ctl completion bash)
  zsh          source <(d8ctl completion zsh)
  fish         d8ctl completion fish | source
  PowerShell   d8ctl completion powershell | Out-String | Invoke-Expression

Homebrew installs completion for bash, zsh and fish automatically.
Completions come from d8ctl itself on each Tab (d8ctl __complete <words…>),
so new extensions and profiles complete at once. No network calls.
`;

// ---- Output contract (#16; see d8ctl.output) ----

/// Pretty JSON on stdout: `--pretty`, or a terminal unless `--compact`.
private bool prettyJson(const ref Result r)
{
    if (r.flags.pretty) return true;
    if (r.flags.compact) return false;
    return isTerminal(stdOut);
}

/// JSON errors: `--output=json`, or stderr is not a terminal unless `--output=text`.
private bool jsonErrors(const ref Result r)
{
    if (r.flags.errorFormat == ErrorFormat.json) return true;
    if (r.flags.errorFormat == ErrorFormat.text) return false;
    return !isTerminal(stdErr);
}

/// Write `f` to stderr in the chosen format; its exit code.
private int fail(const ref Result r, Failure f)
{
    stdErr.writeln(jsonErrors(r) ? errorJson(f) : errorText(f));
    return exitCode(f.kind);
}

/// A non-fatal warning: `{"warning":"…"}` or `d8ctl: warning: …`.
private void warn(const ref Result r, string message)
{
    import std.json : JSONOptions, JSONValue;

    if (jsonErrors(r))
    {
        JSONValue w = ["warning": message];
        stdErr.writeln(w.toString(JSONOptions.doNotEscapeSlashes));
    }
    else
        stdErr.writeln("d8ctl: warning: ", message);
}

private void writeResult(string out_)
{
    if (out_.length) stdOut.write(out_);
    if (out_.length && out_[$ - 1] != '\n') stdOut.writeln();
}

/// The failure for an exception from parsing, config or a request.
Failure classify(Exception e, string operation, const RetryStats callStats = null)
{
    // A spec download carries its own retry statistics.
    const(RetryStats) stats = callStats !is null ? callStats
        : (cast(SpecDownloadException) e !is null ? (cast(SpecDownloadException) e).stats : null);
    Failure f;
    f.message = e.msg;
    f.operation = operation;
    if (stats !is null && (stats.retried || stats.idempotency.length))
    {
        f.attempts = stats.attempts;
        f.elapsedMs = stats.elapsedMs;
        f.retryNote = stats.note;
    }
    if (auto api = cast(ApiException) e)
    {
        f.kind = kindOfStatus(api.status);
        f.status = api.status;
        f.body_ = api.body_;
    }
    else if (cast(UsageException) e || cast(ValidationException) e || cast(FieldsException) e)
        f.kind = ErrorKind.usage;
    else if (cast(ProfileException) e || cast(ExtensionException) e || cast(ConfigException) e)
        f.kind = ErrorKind.config;
    else if (cast(AuthException) e)
        f.kind = ErrorKind.auth;
    else if (cast(NetworkException) e)
        f.kind = ErrorKind.network;
    else if (cast(BackpressureException) e)
        f.kind = ErrorKind.server;
    else
        f.kind = ErrorKind.other;
    return f;
}

/// Run one extension command against its own base URL. The profile (the
/// manifest's default or `--profile`) supplies only auth and headers — never
/// its cluster address — except for a profile-relative extension (#25), whose
/// paths resolve against the selected profile's origin; `--camunda-*` switches and `--header` apply on top.
/// With no profile, requests send no auth and no ambient default headers.
/// The manifest is the snapshot parsed with the command model (one cache
/// generation): an update between parse and invoke never pairs an old model
/// with a new base URL or profile.
private int invokeExtension(Dirs dirs, const ref Sources sources, const ref Result r,
    RetryStats stats)
{
    Manifest m;
    if (r.extManifest !is null)
        m = *r.extManifest;
    else
        m = readManifest(dirs.d8ctl, r.ns); // defensive: parse always sets it
    import std.process : environment;

    // A relative extension (#25) follows the selected profile, like `cluster`.
    string profileName, origin;
    if (m.relative)
    {
        auto route = relativeRoute(sources, r.flags.profile, environment.get("D8CTL_PROFILE"));
        profileName = route.profile;
        origin = route.origin;
    }
    else
        profileName = r.flags.profile.length ? r.flags.profile : m.profile;
    auto fullBase = baseUrlFor(m, origin);
    // Root-server operations go to the bare origin, not the spec's
    // top-level server path (which need not end in the SDK's `/v2`).
    auto base = r.command !is null && r.command.rootServer ? originOf(fullBase) : fullBase;
    auto overrides = extensionConnection(sources, profileName, r.flags.config,
        r.flags.headers, base);
    // X-Nano-Agent-Id (#67): extension operations only, never the Camunda
    // API or spec downloads.
    const agentId = environment.get(agentIdEnv, null);
    if (auto w = applyAgentId(overrides, agentId, profileName.length > 0))
        warn(r, w);
    auto client = countedTransport(overrides, stats, (string[string] o) => extensionTransport(o));
    client.userAgent = "d8ctl/" ~ cliVersion;
    auto previewHeaders = overrides.get(headersKey, null);
    // An x-idempotency-key lookup (#42) resolves its own server from the full
    // extension base: the write's base may have dropped (root write) or kept
    // (API write) the path the lookup needs.
    Transport lookupClient;
    if (r.command !is null && r.command.idempotency.fields.length)
    {
        auto lookupBase = r.command.idempotency.lookupRootServer ? originOf(fullBase) : fullBase;
        auto lookupOverrides = extensionConnection(sources, profileName, r.flags.config,
            r.flags.headers, lookupBase);
        applyAgentId(lookupOverrides, agentId, profileName.length > 0);
        lookupClient = extensionTransport(lookupOverrides);
        lookupClient.userAgent = "d8ctl/" ~ cliVersion;
    }
    writeResult(invoke(client, r, previewHeaders, base, prettyJson(r), stats, terminalColumns(stdOut), lookupClient));
    idempotencyWarning(r, stats);
    return 0;
}

/// After a successful call that resolved an ambiguous failure through its
/// `x-idempotency-key` lookup (#42), say how on stderr.
private void idempotencyWarning(const ref Result r, const RetryStats stats)
{
    if (stats.idempotency.length)
        warn(r, "request failed ambiguously; idempotency key " ~ stats.idempotency);
}

unittest
{
    assert(run(["d8ctl", "--version"]) == 0);
    assert(run(["d8ctl", "--help"]) == 0);
    assert(run(["d8ctl", "cluster"]) == 0);
    assert(run(["d8ctl", "cluster", "topology"]) == 0);
    assert(run(["d8ctl", "cluster", "topology", "get", "--help"]) == 0);
    assert(run(["d8ctl", "nope"]) == 2);
    // Output contract (#16).
    assert(run(["d8ctl", "cluster", "topology", "get", "--help", "--json"]) == 0);
    assert(run(["d8ctl", "cluster", "topology", "--help", "--json"]) == 0);
    assert(run(["d8ctl", "cluster", "topology", "get", "--pretty", "--compact"]) == 2);
    assert(run(["d8ctl", "cluster", "topology", "get", "--output=yaml"]) == 2);
    assert(run(["d8ctl", "cluster", "topology", "get", "--output"]) == 2);
    assert(catalogOperationCount > 200); // moves with the upstream spec
    // Shell completion (#34).
    assert(run(["d8ctl", "completion", "zsh"]) == 0);
    assert(run(["d8ctl", "completion"]) == 2);
    assert(run(["d8ctl", "completion", "tcsh"]) == 2);
    assert(run(["d8ctl", "__complete", "cluster", ""]) == 0);
    // Agent-native discovery (d8ctl#46).
    assert(run(["d8ctl", "catalog", "--json", "--namespace=cluster", "--resource=topology"]) == 0);
    assert(run(["d8ctl", "catalog"]) == 2);
    assert(run(["d8ctl", "catalog", "--json", "--namespace=nope"]) == 2);
    assert(run(["d8ctl", "complete", "--json", "--tokens=cluster topology "]) == 0);
    assert(run(["d8ctl", "complete", "--tokens=x"]) == 2);
}
