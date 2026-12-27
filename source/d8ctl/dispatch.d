/// Dispatch a parsed command through the D SDK's generic HTTP surface.
///
/// Every catalog row is live: we substitute path params, attach query flags
/// and an optional JSON body, and call Transport.requestJson / requestVoid
/// / requestText. Multipart ops are refused until we grow a file-flag story.
module d8ctl.dispatch;

@safe:

import camunda.runtime;
import d8ctl.catalog : BodyField, Command, ParamField;
import d8ctl.parse : Result;
import d8ctl.specmodel : isVariadicPositional, positionalName;
import std.json;
import std.string : replace;
import std.uri : encodeComponent;

class UsageException : Exception
{
    this(string msg) { super(msg); }
}

string substitutePath(string path, const string[] names, const string[] values)
{
    if (names.length != values.length)
        throw new UsageException("internal: path param count mismatch");
    auto out_ = path;
    foreach (i, name; names)
        out_ = out_.replace("{" ~ name ~ "}", encodeComponent(values[i]));
    return out_;
}

string invoke(Transport client, const ref Result r, string headersJson = null, string baseUrl = null,
    bool pretty = true, RetryStats stats = oneShotStats(), size_t tableWidth = 0,
    Transport lookupClient = null)
{
    auto c = r.command;
    if (c is null) throw new UsageException("no command");
    if (c.kind == "multipart")
        throw new UsageException(
            c.operationId ~ " is multipart; file flags are not in this spike. "
            ~ "Use the SDK's deployResources helper or wait for the next slice.");

    // Positional arguments: path parameters in path order, or the order
    // x-cli.positional declares (runtime extensions, #9).
    auto posNames = c.positional.length ? c.positional.dup : c.pathParams.dup;
    // A variadic last positional (`name...`, d8ctl#69) takes every remaining
    // argument as one JSON array.
    const variadic = c.positional.length && isVariadicPositional(c.positional[$ - 1]);
    if (variadic)
        posNames[$ - 1] = positionalName(posNames[$ - 1]);

    // Path parameters are always required positionally. An x-cli.positional
    // query/body field may be omitted (or given as a flag / via --body); the
    // query and body validation below still enforces the required ones.
    size_t needed;
    foreach (i, p; posNames)
        if (isPathParam(c, p))
            needed = i + 1;
    if (r.positionals.length < needed)
        throw new UsageException(
            "missing positional argument(s). Need: " ~ joinComma(posNames[0 .. needed])
            ~ ". See `d8ctl " ~ c.namespace ~ " " ~ c.resource ~ " " ~ c.verb ~ " --help`.");

    if (!variadic && r.positionals.length > posNames.length)
        throw new UsageException("unexpected extra argument(s).");

    // Bind positionals: path parameters fill the path; with x-cli.positional
    // a name may also be a query parameter or a body field, which binds it
    // exactly like the matching `--name=` flag (before any validation).
    string[string] named;
    foreach (k, v; r.flags.named)
        named[k] = v;

    // --columns (#44) is a table option unless the operation declares a
    // request input named `columns`: then the request input wins, so adding
    // table output never breaks an existing operation (--table-columns likewise);
    // --output=table:a,b is the spelling that never collides.
    string[] columns = r.flags.tableColumns.dup;
    foreach (sel; [["columns", r.flags.columnsRaw], ["table-columns", r.flags.tableColumnsRaw]])
    {
        if (sel[1] is null)
            continue;
        if (declaresInput(c, sel[0]))
        {
            if (sel[0] in named)
                throw new UsageException("'" ~ sel[0] ~ "' was given twice.");
            named[sel[0]] = sel[1];
        }
        else
            columns ~= splitColumns(sel[1], "--" ~ sel[0]);
    }
    string[] pathNames, pathValues;
    const fixedCount = variadic ? posNames.length - 1 : posNames.length;
    const boundCount = r.positionals.length < fixedCount ? r.positionals.length : fixedCount;
    if (variadic)
    {
        const vn = posNames[$ - 1];
        auto rest = r.positionals[boundCount .. $];
        if (rest.length)
        {
            // A `--name=JSON` flag for the same field wins on conflict.
            if (vn !in named)
            {
                JSONValue[] items;
                foreach (a; rest)
                    items ~= JSONValue(a);
                named[vn] = JSONValue(items).toString();
            }
        }
        // With --body, buildBody's required-field check decides.
        else if (vn !in named && !r.flags.bodyJson.length)
        {
            foreach (f; c.bodyFields)
                if (f.name == vn && f.required)
                    throw new UsageException("missing <" ~ vn ~ ">...: give at least one. See `d8ctl "
                        ~ c.namespace ~ " " ~ c.resource ~ " " ~ c.verb ~ " --help`.");
        }
    }
    foreach (i, p; posNames[0 .. boundCount])
    {
        if (isPathParam(c, p))
        {
            pathNames ~= p;
            pathValues ~= r.positionals[i];
            continue;
        }
        if (p in named)
            throw new UsageException("'" ~ p ~ "' was given both positionally and as --" ~ p ~ "=.");
        named[p] = r.positionals[i];
    }
    foreach (p; c.pathParams)
        if (!isPathParam(pathNames, p))
            throw new UsageException("internal: path parameter '" ~ p ~ "' has no positional binding");

    foreach (q; c.requiredQuery)
        if (q !in named)
            throw new UsageException("missing required flag --" ~ q ~ "=…");

    string[string] query;
    foreach (q; c.requiredQuery)
        query[q] = named[q];
    foreach (q; c.optionalQuery)
        if (q in named) query[q] = named[q];

    JSONValue body_ = JSONValue(null);
    if (c.hasBody)
        body_ = buildBody(c, named, r.flags.bodyJson);
    else if (r.flags.bodyJson.length)
        throw new UsageException("this operation does not take --body.");
    else
    {
        foreach (name, _; named)
            if (!isQueryFlag(c, name))
                throw new UsageException(
                    "unknown flag --" ~ name ~ "=. See `d8ctl "
                    ~ c.namespace ~ " " ~ c.resource ~ " " ~ c.verb ~ " --help`.");
    }

    foreach (i, p; pathNames)
        requireAllowed(c, p, pathValues[i]);
    foreach (q, v; query)
        requireAllowed(c, q, v);

    auto path = substitutePath(c.path, pathNames, pathValues);

    // --fields (#21): only JSON responses are selectable, and the whole
    // selection is validated against the response schema up front — a typo
    // must fail as a usage error before a mutating request creates anything,
    // never after (the returned key would be hidden and a retry would
    // duplicate the creation).
    if (r.flags.fields.length)
    {
        if (c.kind != "json")
            throw new UsageException("--fields does not apply to " ~ c.operationId
                ~ " (its response is " ~ c.kind ~ ", not JSON).");
        // A keyed write may answer with its lookup's response after an
        // ambiguous failure, whose shape the selection was not validated
        // against: refuse the selection up front rather than vary the output.
        if (c.idempotency.fields.length)
            throw new UsageException("--fields does not apply to " ~ c.operationId
                ~ " (it has an x-idempotency-key, so its output may be the lookup response).");
        import d8ctl.output : validateFields;

        validateFields(c, r.flags.fields);
    }

    // --output=table (#44): JSON responses only (a schema-free `text`
    // response is parsed as JSON at render time); --columns is checked
    // against the item schema up front, like --fields.
    if (columns.length && !r.flags.table)
        throw new UsageException("--columns needs --output=table.");
    if (r.flags.table)
    {
        // Known non-JSON (XML, octet-stream): fail before a write can land.
        if (c.nonJsonResponse)
            throw new UsageException("--output=table does not apply to " ~ c.operationId
                ~ " (its success response media type is not JSON).");
        if (c.kind != "json" && c.kind != "text")
            throw new UsageException("--output=table does not apply to " ~ c.operationId
                ~ " (its response is " ~ c.kind ~ ", not JSON).");
        // --fields trims the response before rendering, so it could drop the
        // very values the table shows: --columns is the table's selection.
        if (r.flags.fields.length)
            throw new UsageException("--fields does not combine with --output=table; use --columns.");
        // A keyed write may answer with its lookup's response (JSON/text, not
        // validated against this item schema): refuse the table up front.
        if (c.idempotency.fields.length)
            throw new UsageException("--output=table does not apply to " ~ c.operationId
                ~ " (it has an x-idempotency-key, so its output may be the lookup response).");
        import d8ctl.output : validateColumns;

        validateColumns(c, columns);
    }

    if (r.flags.dryRun)
        return formatDryRun(c, path, query, body_, headersJson, baseUrl, r.flags.fields);

    // Cluster-admin operations live at the bare root, not under /v2.
    const server = c.rootServer ? ServerBase.root : ServerBase.api;

    // x-idempotency-key (#42): a write with a key never blindly resends after
    // an ambiguous failure; it asks the lookup operation first.
    // A request with none of the key's selectors gets the plain retry (#64).
    string keyField;
    const keyValue = idempotencyKeyValue(c, body_, named, pathNames, pathValues, keyField);
    if (keyValue.length)
    {
        // The keyed loop owns every retry: it needs the counted policy and a
        // one-attempt transport, or the transport would blindly resend.
        if (client.config.retry.maxAttempts > 1)
            throw new UsageException("internal: " ~ c.operationId
                ~ " has an x-idempotency-key and needs a one-attempt transport with retry state");
        return idempotentInvoke(client, lookupClient, r, stats, path, query, body_, server, keyField, keyValue, pretty);
    }

    if (c.kind == "void")
    {
        retrying!bool(client, stats, c.method, {
            client.requestVoid(c.method, path, body_, query, server);
            return true;
        });
        return "";
    }
    if (c.kind == "text")
    {
        auto text = retrying!string(client, stats, c.method,
            () => client.requestText(c.method, path, body_, query, server));
        if (!r.flags.table)
            return text;
        // A success response without a schema: render it if it is JSON.
        import d8ctl.output : renderTable;
        import std.json : JSONException, parseJSON;
        JSONValue parsed;
        try parsed = parseJSON(text);
        catch (JSONException)
            throw new UsageException("--output=table: the response of " ~ c.operationId ~ " is not JSON.");
        return renderTable(parsed, c, columns, tableWidth);
    }
    auto payload = retrying!JSONValue(client, stats, c.method,
        () => client.requestJson(c.method, path, body_, query, server));
    // The response unchanged: the spec is the output schema (#16) — except
    // --fields, which trims it client-side to the schema's names (#21).
    import d8ctl.output : formatJson, selectFields;
    auto out_ = r.flags.fields.length ? selectFields(payload, r.flags.fields, c) : payload;
    if (r.flags.table)
    {
        import d8ctl.output : renderTable;

        // The full table, final newline included: a last row of empty cells
        // is a blank line that must survive (writeResult adds none).
        return renderTable(out_, c, columns, tableWidth);
    }
    return formatJson(out_, pretty);
}

/// True when `c` takes a named request input (query or top-level body
/// field) called `name`. Path parameters are positional: they own no flag.
bool declaresInput(const(Command)* c, string name)
{
    import std.algorithm.searching : canFind;

    if (c.requiredQuery.canFind(name) || c.optionalQuery.canFind(name))
        return true;
    foreach (f; c.bodyFields)
        if (f.name == name)
            return true;
    return false;
}

/// `--columns=a, b.c` split and trimmed; an empty entry is a usage error.
private string[] splitColumns(string raw, string flag)
{
    import std.algorithm.iteration : map;
    import std.array : array, split;
    import std.string : strip;

    if (!raw.strip.length)
        throw new UsageException(flag ~ ": empty column list");
    auto cols = raw.split(",").map!(x => x.strip).array;
    foreach (col; cols)
        if (!col.length)
            throw new UsageException(flag ~ ": empty column name in '" ~ raw ~ "'");
    return cols;
}

// ---- CLI retry window (#29) ----

import camunda.config : RetryConfig;

/// The retry settings d8ctl applies when neither a `--camunda-*` switch, the
/// profile nor the environment sets them. A one-shot CLI should ride out a
/// few seconds of flaky link (a Tailscale Funnel TLS drop) rather than fail
/// in the SDK's ~0.3 s worker-sized window: worst case about 10 s.
immutable string[2][3] cliRetryDefaults = [
    ["CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS", "6"],
    ["CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS", "250"],
    ["CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS", "4000"],
];

/// Fill the unset retry keys of `overrides` with `cliRetryDefaults`. A key
/// counts as set when the overrides or the environment (`getenv`, null for
/// none) have a non-blank value — the SDK treats blank as absent too.
void applyRetryDefaults(ref string[string] overrides, string delegate(string) @safe getenv = null)
{
    import std.string : strip;

    foreach (kv; cliRetryDefaults)
    {
        if (auto v = kv[0] in overrides)
            if ((*v).strip.length) continue;
        if (getenv !is null && getenv(kv[0]).strip.length) continue;
        overrides[kv[0]] = kv[1];
    }
}

/// Retry state for a caller that brings none: one attempt, nothing counted
/// beyond it (the transport's own policy applies to unkeyed calls).
RetryStats oneShotStats()
{
    auto s = new RetryStats;
    s.config.maxAttempts = 1;
    return s;
}

/// What the retry loop of one CLI call did, for the error envelope.
final class RetryStats
{
    /// The resolved policy (the transport itself is built with one attempt).
    RetryConfig config;
    /// Attempts made, and the time from the first to the last one ending.
    uint attempts;
    long elapsedMs;
    string method;
    /// The `x-idempotency-key` resolution after an ambiguous failure (#42):
    /// `applied …`, `not applied …` or `unknown …`; empty when no lookup ran.
    string idempotency;

    /// Whether the call was retried at all.
    bool retried() const { return attempts > 1; }

    /// Whether a retried write may already have been applied.
    bool mayHaveApplied() const
    {
        return retried && (method == "POST" || method == "PUT" || method == "PATCH");
    }

    /// " (after 6 attempts over 8.1 s; retried, the request may have been
    /// applied)" — empty when the call was not retried.
    string note() const
    {
        import std.format : format;

        if (idempotency.length)
            return format(" (after %s attempts over %.1f s; idempotency key %s)",
                attempts, elapsedMs / 1000.0, idempotency);
        if (!retried) return "";
        auto s = format(" (after %s attempts over %.1f s", attempts, elapsedMs / 1000.0);
        if (mayHaveApplied)
            s ~= "; retried, the request may have been applied — check state before retrying";
        return s ~ ")";
    }
}

/// A transport whose own retry is off, with the policy it would have used in
/// `stats`: d8ctl retries in `invoke` so it can count the attempts. `make`
/// builds a transport from overrides (`Transport.fromEnv`, or the
/// environment-masked `extensionTransport`).
Transport countedTransport(string[string] overrides, RetryStats stats,
    scope Transport delegate(string[string]) @safe make)
{
    import std.conv : to;

    stats.config = make(overrides).config.retry;
    auto once = overrides.dup;
    once["CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS"] = "1";
    return make(once);
}

/// Run `op` under `stats.config` (the SDK's backoff and retryable set),
/// recording the attempts. With no `stats`, `op` runs once (the transport's
/// own retry applies).
T retrying(T)(Transport client, RetryStats stats, string method, scope T delegate() @safe op)
{
    import camunda.retry : backoffDelayMs, isRetryable;

    if (stats is null) return op();
    stats.method = method;
    auto clock = client.clock;
    const start = clock.nowMs;
    const maxAttempts = stats.config.maxAttempts < 1 ? 1 : stats.config.maxAttempts;
    // Record the whole call (backoffs and the final attempt) on every exit.
    scope (exit) stats.elapsedMs = clock.nowMs - start;
    while (true)
    {
        stats.attempts += 1;
        try return op();
        catch (Exception err)
        {
            if (stats.attempts >= maxAttempts || !isRetryable(err)) throw err;
            clock.sleep(backoffDelayMs(stats.config, stats.attempts - 1));
        }
    }
}

/// The key value of an `x-idempotency-key` operation (#42), from the first
/// of its selectors present in the request (#64), each read only from its
/// declared input location (path, then query, else body: the model rejects a
/// name declared in more than one), so a same-named body member can never
/// stand in for the query value actually sent. A dotted selector walks
/// nested body objects. `field` is the selector used. Null when the
/// operation has no extension or none of its selectors was given.
string idempotencyKeyValue(const Command* c, JSONValue body_, const string[string] named,
    const string[] pathNames, const string[] pathValues, out string field)
{
    foreach (f; c.idempotency.fields)
    {
        bool present;
        auto v = selectorValue(c, f, body_, named, pathNames, pathValues, present);
        if (!present)
            continue;
        // A supplied but empty key would read as "no key" and allow a blind
        // resend after an ambiguous failure: reject it in every location.
        if (!v.length)
            throw new UsageException("the idempotency key '" ~ f ~ "' of " ~ c.operationId
                ~ " must not be empty.");
        field = f;
        return v;
    }
    return null;
}

/// ditto
string idempotencyKeyValue(const Command* c, JSONValue body_, const string[string] named,
    const string[] pathNames, const string[] pathValues)
{
    string field;
    return idempotencyKeyValue(c, body_, named, pathNames, pathValues, field);
}

/// The value of one key selector; `present` false when it is not supplied.
private string selectorValue(const Command* c, string f, JSONValue body_, const string[string] named,
    const string[] pathNames, const string[] pathValues, out bool present)
{
    // The spec model bound each selector to one location (#64): an exact
    // declared input, or a dotted walk into the body. Honour that binding;
    // a missing bound location is absent, never a fallback to the other.
    foreach (i, sel; c.idempotency.fields)
        if (sel == f && i < c.idempotency.nested.length && c.idempotency.nested[i])
            return walkBody(f, body_, present);
    if (isPathParam(c, f))
    {
        foreach (i, p; pathNames)
            if (p == f)
            {
                present = true;
                return pathValues[i];
            }
        return null;
    }
    if (isQueryFlag(c, f))
    {
        if (auto v = f in named)
        {
            present = true;
            return *v;
        }
        return null;
    }
    if (body_.type != JSONType.object)
        return null;
    auto exact = f in body_.objectNoRef;
    if (exact is null)
        return null;
    present = true;
    if (exact.type == JSONType.string) return exact.str;
    if (exact.type == JSONType.null_) return null;
    return exact.toString;
}

/// Walk a dotted selector into the body.
private string walkBody(string f, JSONValue body_, out bool present)
{
    import std.array : split;

    JSONValue cur = body_;
    foreach (seg; f.split("."))
    {
        if (cur.type != JSONType.object)
            return null;
        auto next = seg in cur.objectNoRef;
        if (next is null)
            return null;
        cur = *next;
    }
    present = true;
    if (cur.type == JSONType.string) return cur.str;
    if (cur.type == JSONType.null_) return null;
    return cur.toString;
}

/// Whether a network failure message says the request was never sent
/// (DNS, connect, TLS handshake, queued for a connection): not applied, so
/// safe to retry for any operation. Anything else may have reached the server.
bool isNotSentNetworkError(string msg) pure
{
    import std.algorithm.searching : canFind;
    import std.uni : toLower;

    static immutable markers = [
        "couldn't resolve host", "couldn't resolve proxy", "couldn't connect",
        "ssl connect error", "ssl peer certificate", "ssl certificate problem",
        "problem with the local ssl certificate", "problem with the ssl ca cert",
        "queued for a connection", "host name not resolved", "could not connect",
        "timed out before sending to", "network error: tls: ", "tls failure",
    ];
    // Receive-stage failures happen after the request was sent, whatever
    // the underlying error (a WinHTTP TLS failure while reading, say).
    static immutable sentStages = [
        "no response from", "no status line from", "cannot read the response from",
        "timed out waiting for a response from", "timed out reading the response from",
        "recv failure", "failure when receiving",
    ];
    const m = msg.toLower;
    foreach (stage; sentStages)
        if (m.canFind(stage)) return false;
    foreach (marker; markers)
        if (m.canFind(marker)) return true;
    return false;
}

/// The outcome of the lookup after an ambiguous failure.
enum LookupOutcome { applied, notApplied, unknown }

/// Run an `x-idempotency-key` write (#42). Failures that provably did not
/// apply (connect/TLS, 429, 503) are retried under the normal policy. An
/// ambiguous failure stops the loop and calls the lookup with the key:
/// `applied` returns the lookup response (and says so in `stats`), `not
/// applied` retries the write once. A failing lookup rethrows the original
/// error with the state reported unknown.
private string idempotentInvoke(Transport client, Transport lookupClient, const ref Result r, RetryStats stats, string path,
    string[string] query, JSONValue body_, ServerBase server, string field, string key, bool pretty)
{
    import d8ctl.output : formatJson, selectFields;

    auto c = r.command;
    string send()
    {
        if (c.kind == "void")
        {
            client.requestVoid(c.method, path, body_, query, server);
            return "";
        }
        if (c.kind == "text")
            return client.requestText(c.method, path, body_, query, server);
        auto payload = client.requestJson(c.method, path, body_, query, server);
        return formatJson(r.flags.fields.length ? selectFields(payload, r.flags.fields, c) : payload, pretty);
    }

    stats.method = c.method;
    auto lc = lookupClient is null ? client : lookupClient;
    return idempotentLoop(&send, (out string found) => lookupKey(lc, lookupClient !is null, c, key, pretty, found),
        client.clock, stats, c.idempotency.lookup, field, key);
}

/// The retry/lookup loop of `idempotentInvoke`, over `send` and `lookup` so
/// it can be tested without a server.
private string idempotentLoop(scope string delegate() @safe send,
    scope LookupOutcome delegate(out string) @safe lookup, Clock clock, RetryStats stats,
    string lookupName, string field, string key)
{
    import camunda.errors : ApiException, NetworkException;
    import camunda.retry : backoffDelayMs, isRetryable;

    const start = clock.nowMs;
    const maxAttempts = stats.config.maxAttempts < 1 ? 1 : stats.config.maxAttempts;
    scope (exit) stats.elapsedMs = clock.nowMs - start;
    while (true)
    {
        stats.attempts += 1;
        Exception err;
        bool ambiguous;
        try return send();
        catch (ApiException e)
        {
            err = e;
            ambiguous = e.status == 500 || e.status == 502 || e.status == 504;
        }
        catch (NetworkException e)
        {
            err = e;
            ambiguous = !isNotSentNetworkError(e.msg);
        }
        {
            if (!ambiguous)
            {
                if (stats.attempts >= maxAttempts || !isRetryable(err)) throw err;
                clock.sleep(backoffDelayMs(stats.config, stats.attempts - 1));
                continue;
            }
            string found;
            final switch (lookup(found))
            {
            case LookupOutcome.unknown:
                stats.idempotency = "unknown (lookup " ~ lookupName ~ " failed: " ~ found
                    ~ ") — check state before retrying";
                throw err;
            case LookupOutcome.applied:
                stats.idempotency = "applied (" ~ lookupName ~ " found " ~ field
                    ~ " '" ~ key ~ "'); the output is the lookup response";
                return found;
            case LookupOutcome.notApplied:
                break;
            }
            const notApplied = "not applied (" ~ lookupName ~ " found no " ~ field ~ " '" ~ key ~ "'); ";
            if (stats.attempts >= maxAttempts)
            {
                stats.idempotency = notApplied ~ "retry limit reached, not resent";
                throw err;
            }
            // Not applied: one more attempt; its failure is final.
            stats.attempts += 1;
            stats.idempotency = notApplied ~ "retried once, which failed — check state before retrying";
            auto out_ = send();
            stats.idempotency = notApplied ~ "retried once and it succeeded";
            return out_;
        }
    }
}

unittest
{
    import camunda.clock : TestClock;
    import camunda.errors : ApiException;
    import std.exception : collectException;

    foreach (maxAttempts; [1u, 2u])
    {
        auto stats = new RetryStats;
        stats.config.maxAttempts = maxAttempts;
        uint writes, lookups;
        auto first = new ApiException(504, "gateway timeout");
        string send()
        {
            writes += 1;
            if (writes == 1) throw first;
            return "ok";
        }
        LookupOutcome lookup(out string found)
        {
            lookups += 1;
            return LookupOutcome.notApplied;
        }
        string out_;
        auto e = collectException(out_ = idempotentLoop(&send, &lookup, new TestClock, stats, "getRun", "issue", "k"));
        assert(lookups == 1);
        if (maxAttempts == 1)
        {
            assert(writes == 1 && stats.attempts == 1);
            assert(e is first);
            assert(stats.idempotency == "not applied (getRun found no issue 'k'); retry limit reached, not resent");
        }
        else
        {
            assert(e is null && out_ == "ok");
            assert(writes == 2 && stats.attempts == 2);
        }
    }
}

/// Call the lookup of `c`'s `x-idempotency-key` with `key`: 2xx is applied
/// (`found` the response), 404 is not applied; any other failure is
/// unknown (`found` the error message). `resolvedBase`: `client`'s address is
/// already the lookup's own server (an extension, whose root and API bases
/// are not the SDK's `/v2` split), so it is called as-is.
LookupOutcome lookupKey(Transport client, bool resolvedBase, const Command* c, string key, bool pretty,
    out string found)
{
    import camunda.errors : ApiException, CamundaException;
    import d8ctl.output : formatJson;

    const id = &c.idempotency;
    string[string] q;
    string path = id.lookupPath;
    if (id.lookupParamInPath)
        path = substitutePath(path, [id.lookupParam], [key]);
    else
        q[id.lookupParam] = key;
    const server = !resolvedBase && id.lookupRootServer ? ServerBase.root : ServerBase.api;
    try
    {
        if (id.lookupKind == "void")
            client.requestVoid(id.lookupMethod, path, JSONValue(null), q, server);
        else if (id.lookupKind == "text")
            found = client.requestText(id.lookupMethod, path, JSONValue(null), q, server);
        else
            found = formatJson(client.requestJson(id.lookupMethod, path, JSONValue(null), q, server), pretty);
        return LookupOutcome.applied;
    }
    catch (ApiException e)
    {
        if (e.status == 404) return LookupOutcome.notApplied;
        found = e.msg;
        return LookupOutcome.unknown;
    }
    catch (CamundaException e)
    {
        found = e.msg;
        return LookupOutcome.unknown;
    }
}

bool isPathParam(const Command* c, string name)
{
    return isPathParam(c.pathParams, name);
}

bool isPathParam(const string[] names, string name)
{
    foreach (p; names)
        if (p == name) return true;
    return false;
}

bool isQueryFlag(const Command* c, string name)
{
    foreach (q; c.requiredQuery)
        if (q == name) return true;
    foreach (q; c.optionalQuery)
        if (q == name) return true;
    return false;
}

/// The typed path/query parameter `name` (d8ctl#39), or null.
const(ParamField)* findParam(return scope const Command* c, string name)
{
    foreach (i, ref p; c.params)
        if (p.name == name) return &c.params[i];
    return null;
}

/// Refuse a path/query value outside the parameter's `enum` before sending
/// (d8ctl#39): a usage error that lists the allowed values. Array parameters
/// (kind `json`) take a comma-separated list; each item is checked.
void requireAllowed(scope const Command* c, string name, string value)
{
    import std.algorithm.searching : canFind;
    import std.array : split;

    auto p = findParam(c, name);
    if (p is null || !p.values.length)
        return;
    foreach (item; p.kind == "json" ? value.split(",") : [value])
        if (!p.values.canFind(item))
            throw new UsageException("--" ~ name ~ ": '" ~ item ~ "' is not one of: "
                ~ joinComma(p.values) ~ ".");
}

const(BodyField)* findBodyField(const Command* c, string name)
{
    foreach (i, ref f; c.bodyFields)
        if (f.name == name) return &c.bodyFields[i];
    return null;
}

JSONValue parseTyped(const BodyField* f, string raw)
{
    if (f.kind == "boolean")
    {
        if (raw == "true") return JSONValue(true);
        if (raw == "false") return JSONValue(false);
        throw new UsageException("--" ~ f.name ~ " expects true or false, got '" ~ raw ~ "'");
    }
    if (f.kind == "integer")
    {
        import std.conv : ConvException, to;
        try return JSONValue(to!long(raw));
        catch (ConvException)
            throw new UsageException("--" ~ f.name ~ " expects an integer, got '" ~ raw ~ "'");
    }
    if (f.kind == "number")
    {
        import std.conv : ConvException, to;
        try return JSONValue(to!double(raw));
        catch (ConvException)
            throw new UsageException("--" ~ f.name ~ " expects a number, got '" ~ raw ~ "'");
    }
    if (f.kind == "json")
    {
        try return parseJSON(raw);
        catch (Exception e)
            throw new UsageException("--" ~ f.name ~ " expects JSON: " ~ e.msg);
    }
    return JSONValue(raw);
}

JSONValue emptyObject()
{
    return parseJSON("{}");
}

JSONValue parseBodyObject(string raw)
{
    JSONValue v;
    try v = parseJSON(raw);
    catch (Exception e)
        throw new UsageException("invalid --body JSON: " ~ e.msg);
    if (v.type == JSONType.null_)
        return emptyObject();
    if (v.type != JSONType.object)
        throw new UsageException("--body must be a JSON object");
    return v;
}

JSONValue buildBody(const Command* c, const ref Result r)
{
    return buildBody(c, r.flags.named, r.flags.bodyJson);
}

JSONValue buildBody(const Command* c, const string[string] named, string bodyJson)
{
    auto obj = emptyObject();

    foreach (name, raw; named)
    {
        if (isQueryFlag(c, name)) continue;
        auto f = findBodyField(c, name);
        if (f is null)
            throw new UsageException(
                "unknown flag --" ~ name ~ "=. See `d8ctl "
                ~ c.namespace ~ " " ~ c.resource ~ " " ~ c.verb ~ " --help`.");
        obj[name] = parseTyped(f, raw);
    }

    if (bodyJson.length)
    {
        auto extra = parseBodyObject(bodyJson);
        foreach (k, v; extra.objectNoRef)
            obj[k] = v;
    }

    if (obj.objectNoRef.length == 0 && !bodyJson.length && c.bodyFields.length == 0)
        throw new UsageException(
            "this operation has a JSON body; pass --body='{…}'.");

    foreach (f; c.bodyFields)
    {
        if (!f.required) continue;
        if ((f.name in obj.objectNoRef) !is null) continue;
        throw new UsageException(
            "missing required --" ~ f.name ~ "=" ~ bodyKindHint(f.kind)
            ~ " (or pass it inside --body). See `d8ctl "
            ~ c.namespace ~ " " ~ c.resource ~ " " ~ c.verb ~ " --help`.");
    }
    requireVariant(c, obj);
    return obj;
}

/// A `oneOf`/`anyOf` body (d8ctl#36) must satisfy at least one shape's
/// required fields; otherwise a usage error listing the shapes as flags.
/// Which of several satisfied shapes applies is the server's call.
void requireVariant(const Command* c, JSONValue obj)
{
    if (!c.variants.length)
        return;
    foreach (ref v; c.variants)
    {
        bool ok = true;
        foreach (n; v.required)
            if ((n in obj.objectNoRef) is null)
            {
                ok = false;
                break;
            }
        if (ok)
            return;
    }
    throw new UsageException(c.resource ~ " " ~ c.verb ~ " needs one of:\n" ~ variantLines(c)
        ~ "or the same fields inside --body. See `d8ctl " ~ c.namespace ~ " "
        ~ c.resource ~ " " ~ c.verb ~ " --help`.");
}

/// The shapes of a union body as flag lines, `  --a=VALUE --b=INT   (by key)`.
string variantLines(const Command* c)
{
    import std.format : format;

    string[] flagsOf;
    size_t width;
    foreach (ref v; c.variants)
    {
        string line;
        foreach (n; v.required)
        {
            string kind = "string";
            foreach (ref f; c.bodyFields)
                if (f.name == n)
                    kind = f.kind;
            line ~= (line.length ? " " : "") ~ "--" ~ n ~ "=" ~ bodyKindHint(kind);
        }
        flagsOf ~= line;
        if (line.length > width)
            width = line.length;
    }
    string out_;
    foreach (i, ref v; c.variants)
        out_ ~= format("  %-*s  (%s)\n", width, flagsOf[i], v.name);
    return out_;
}

unittest
{
    import std.exception : assertThrown, collectExceptionMsg;
    import std.string : indexOf;
    import d8ctl.catalog : findByOperationId;

    auto c = findByOperationId("createProcessInstance");
    assert(c !is null && c.variants.length == 3);
    string[string] none;
    auto msg = collectExceptionMsg!UsageException(buildBody(c, none, null));
    assert(msg.indexOf("needs one of:") >= 0, msg);
    assert(msg.indexOf("--processDefinitionKey=VALUE") >= 0 && msg.indexOf("(by version tag)") >= 0, msg);
    // Any one shape is enough, via flags or --body.
    cast(void) buildBody(c, ["processDefinitionId": "p"], null);
    cast(void) buildBody(c, ["processDefinitionKey": "1"], null);
    cast(void) buildBody(c, none, `{"processDefinitionKey":"1"}`);
    // Other fields alone are not.
    assertThrown!UsageException(buildBody(c, ["processDefinitionVersionTag": "v1"], null));
}

string bodyKindHint(string kind)
{
    if (kind == "boolean") return "true|false";
    if (kind == "integer") return "INT";
    if (kind == "number") return "NUM";
    if (kind == "json") return "JSON";
    return "VALUE";
}

string formatDryRun(const Command* c, string path, string[string] query, JSONValue body_,
    string headersJson = null, string baseUrl = null, const string[] fields = null)
{
    import d8ctl.profiles : headersFromJson;
    import std.format : format;
    auto s = format("dry-run %s %s%s", c.method, baseUrl.length ? baseUrl : "", path);
    if (c.rootServer && !baseUrl.length) s ~= " (root server, not under /v2)";
    if (query.length)
    {
        s ~= " ?";
        bool first = true;
        foreach (k, v; query)
        {
            if (!first) s ~= "&";
            first = false;
            s ~= k ~ "=" ~ v;
        }
    }
    // Custom headers: names only, values are treated as secrets.
    foreach (h; headersFromJson(headersJson))
        s ~= "\n" ~ h.name ~ ": ********";
    if (body_.type != JSONType.null_)
        s ~= "\n" ~ body_.toPrettyString(JSONOptions.doNotEscapeSlashes);
    else if (c.hasBody)
        s ~= "\n{}";
    if (fields.length)
    {
        import std.array : join;
        s ~= "\nfields: " ~ fields.join(",");
    }
    return s ~ "\n";
}

string joinComma(const string[] xs)
{
    string s;
    foreach (i, x; xs)
    {
        if (i) s ~= ", ";
        s ~= x;
    }
    return s;
}

unittest
{
    assert(substitutePath("/jobs/{jobKey}/completion", ["jobKey"], ["123"])
        == "/jobs/123/completion");
    assert(joinComma(["a", "b"]) == "a, b");

    import d8ctl.catalog : findByOperationId;
    import d8ctl.parse : parse, Kind;

    auto fail = findByOperationId("failJob");
    assert(fail !is null);
    auto parsed = parse([
        "cluster", "job", "fail", "99",
        "--retries=0",
        "--errorMessage=boom",
        "--dry-run",
    ]);
    assert(parsed.kind == Kind.invoke);
    auto built = buildBody(fail, parsed);
    assert(built["retries"].integer == 0);
    assert(built["errorMessage"].str == "boom");

    auto merged = parse([
        "cluster", "job", "fail", "99",
        "--retries=3",
        "--body={\"retries\":1,\"errorMessage\":\"from-body\"}",
        "--dry-run",
    ]);
    auto won = buildBody(fail, merged);
    assert(won["retries"].integer == 1);
    assert(won["errorMessage"].str == "from-body");

    auto search = findByOperationId("searchProcessInstances");
    auto emptySearch = parse(["cluster", "process-instances", "search", "--dry-run"]);
    auto emptyBody = buildBody(search, emptySearch);
    assert(emptyBody.type == JSONType.object);
    assert(emptyBody.objectNoRef.length == 0);

    auto filtered = parse([
        "cluster", "process-instances", "search",
        "--filter={\"state\":\"ACTIVE\"}",
        "--page={\"limit\":1}",
        "--dry-run",
    ]);
    auto searchBody = buildBody(search, filtered);
    assert(searchBody["filter"]["state"].str == "ACTIVE");
    assert(searchBody["page"]["limit"].integer == 1);

    bool threw;
    try
    {
        auto activate = findByOperationId("activateJobs");
        auto missing = parse(["cluster", "jobs", "activate", "--dry-run"]);
        cast(void) buildBody(activate, missing);
    }
    catch (UsageException) threw = true;
    assert(threw);
}

unittest
{
    // SDK #6: cluster-admin commands are resolved against the bare root.
    import d8ctl.catalog : findByOperationId;
    auto status = findByOperationId("getClusterStatus");
    assert(status !is null && status.rootServer);
    auto topo = findByOperationId("getTopology");
    auto dry = formatDryRun(topo, "/topology", null, JSONValue(null), `{"X-Api-Key":"s3cret"}`);
    import std.string : indexOf;
    assert(dry.indexOf("s3cret") < 0 && dry.indexOf("X-Api-Key: ********") >= 0);
    // Case variants collapse to one preview line, like the SDK's send path.
    auto dup = formatDryRun(topo, "/topology", null, JSONValue(null),
        `{"X-Api-Key":"a","x-api-key":"b"}`);
    assert(dup.indexOf("X-Api-Key") < 0 && dup.indexOf("x-api-key: ********") >= 0);
    // Whitespace-only CAMUNDA_DEFAULT_HEADERS is unset, not a parse error.
    auto blank = formatDryRun(topo, "/topology", null, JSONValue(null), "   ");
    assert(blank.indexOf("********") < 0);
    assert(topo !is null && !topo.rootServer);
}

/// Dry-run previews show the body as sent: `/` is not escaped (#16).
unittest
{
    import d8ctl.catalog : findByOperationId;
    import std.string : indexOf;

    auto c = findByOperationId("searchProcessInstances");
    auto preview = formatDryRun(c, "/process-instances/search", null,
        parseJSON(`{"filter":{"processDefinitionId":"a/b"}}`));
    assert(preview.indexOf(`"a/b"`) >= 0, preview);
    assert(preview.indexOf(`\/`) < 0, preview);
}

/// #29: CLI retry defaults fill only what nothing else set.
unittest
{
    string[string] o;
    applyRetryDefaults(o);
    assert(o["CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS"] == "6");
    assert(o["CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS"] == "250");
    assert(o["CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS"] == "4000");

    string[string] p = ["CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "2", "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": " "];
    applyRetryDefaults(p, (string k) => k == "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS" ? "7" : null);
    assert(p["CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS"] == "2"); // profile/switch wins
    assert(("CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS" in p) is null); // env wins
    assert(p["CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS"] == "4000"); // blank is unset

    auto s = new RetryStats;
    s.attempts = 1;
    assert(s.note == "");
    s.attempts = 6;
    s.elapsedMs = 8123;
    s.method = "GET";
    assert(s.note == " (after 6 attempts over 8.1 s)", s.note);
    s.method = "POST";
    import std.string : indexOf;
    assert(s.note.indexOf("may have been applied") >= 0);
}

/// Enum parameters are checked before sending (d8ctl#39): a scalar value
/// must be one of them, each item of an array parameter's comma list too;
/// parameters without an enum, and unknown names, pass through.
unittest
{
    import std.exception : assertThrown, collectExceptionMsg;

    Command c;
    c.params = [ParamField("state", "query", "string", false, "", ["open", "closed"], "", ""),
        ParamField("tags", "query", "json", false, "", ["a", "b"], "", ""),
        ParamField("q", "query", "string", false, "", null, "", "")];
    requireAllowed(&c, "state", "open");
    requireAllowed(&c, "tags", "a,b");
    requireAllowed(&c, "q", "anything");
    requireAllowed(&c, "other", "anything");
    assert(collectExceptionMsg(requireAllowed(&c, "state", "OPEN"))
        == "--state: 'OPEN' is not one of: open, closed.");
    assertThrown!UsageException(requireAllowed(&c, "tags", "a,c"));
}

/// #42: the key value comes from the body, a path or a query input; the
/// not-sent classification keeps connect/TLS failures safely retryable.
unittest
{
    import std.exception : assertThrown;
    import std.string : indexOf;

    auto c = new Command;
    c.idempotency.fields = ["issue"];
    auto body_ = parseJSON(`{"issue": "o/r#1", "n": 2}`);
    assert(idempotencyKeyValue(c, body_, null, null, null) == "o/r#1");
    // A query key reads only the query value, never a same-named body member.
    c.optionalQuery = ["issue"];
    assert(idempotencyKeyValue(c, JSONValue(null), ["issue": "q"], null, null) == "q");
    assert(idempotencyKeyValue(c, body_, ["issue": "A"], null, null) == "A");
    assert(idempotencyKeyValue(c, body_, null, null, null) is null);
    c.optionalQuery = null;
    // A path key reads only the path value.
    c.pathParams = ["issue"];
    assert(idempotencyKeyValue(c, body_, null, ["issue"], ["p"]) == "p");
    assert(idempotencyKeyValue(c, JSONValue(null), null, null, null) is null);
    c.pathParams = null;
    c.idempotency.fields = ["n"];
    assert(idempotencyKeyValue(c, body_, null, null, null) == "2");
    // A supplied empty key is rejected in every location, never read as absent.
    c.idempotency.fields = ["issue"];
    assertThrown!UsageException(idempotencyKeyValue(c, parseJSON(`{"issue": ""}`), null, null, null));
    assertThrown!UsageException(idempotencyKeyValue(c, parseJSON(`{"issue": null}`), null, null, null));
    c.optionalQuery = ["issue"];
    assertThrown!UsageException(idempotencyKeyValue(c, JSONValue(null), ["issue": ""], null, null));
    c.optionalQuery = null;
    c.pathParams = ["issue"];
    assertThrown!UsageException(idempotencyKeyValue(c, JSONValue(null), null, ["issue"], [""]));
    c.pathParams = null;
    c.idempotency.fields = null;
    assert(idempotencyKeyValue(c, body_, null, null, null) is null);

    // #64: a list uses the first selector present; a dotted one walks the
    // body; a request with none of them has no key (plain retry).
    string used;
    c.idempotency.fields = ["pr", "url"];
    assert(idempotencyKeyValue(c, parseJSON(`{"url": "u", "x": 1}`), null, null, null, used) == "u" && used == "url");
    assert(idempotencyKeyValue(c, parseJSON(`{"url": "u", "pr": "o/r#2"}`), null, null, null, used) == "o/r#2"
        && used == "pr");
    used = null;
    assert(idempotencyKeyValue(c, parseJSON(`{"x": 1}`), null, null, null, used) is null && !used.length);
    assertThrown!UsageException(idempotencyKeyValue(c, parseJSON(`{"pr": "", "url": "u"}`), null, null, null));
    c.idempotency.fields = ["dispatch.idempotencyKey"];
    c.idempotency.nested = [true];
    assert(idempotencyKeyValue(c, parseJSON(`{"dispatch": {"idempotencyKey": "k1"}}`), null, null, null, used)
        == "k1" && used == "dispatch.idempotencyKey");
    assert(idempotencyKeyValue(c, parseJSON(`{"dispatch": {}}`), null, null, null) is null);
    assert(idempotencyKeyValue(c, parseJSON(`{"dispatch": "s"}`), null, null, null) is null);
    assert(idempotencyKeyValue(c, parseJSON(`{"dispatch": {"idempotencyKey": 7}}`), null, null, null) == "7");
    assertThrown!UsageException(idempotencyKeyValue(c, parseJSON(`{"dispatch": {"idempotencyKey": null}}`),
        null, null, null));
    // An exact name with a dot: a query parameter, then a top-level body key.
    c.idempotency.fields = ["request.id"];
    c.idempotency.nested = [false];
    c.optionalQuery = ["request.id"];
    assert(idempotencyKeyValue(c, JSONValue(null), ["request.id": "rq"], null, null, used) == "rq");
    c.optionalQuery = null;
    assert(idempotencyKeyValue(c, parseJSON(`{"request.id": "flat", "request": {"id": "n"}}`), null, null, null)
        == "flat");
    // A missing literal binding is absent: never falls through to the nested value.
    assert(idempotencyKeyValue(c, parseJSON(`{"request": {"id": "n"}}`), null, null, null) is null);
    // A nested binding reads only the nested value, never a same-named literal key.
    c.idempotency.nested = [true];
    assert(idempotencyKeyValue(c, parseJSON(`{"request.id": "wrong", "request": {"id": "real"}}`),
        null, null, null) == "real");
    assert(idempotencyKeyValue(c, parseJSON(`{"request.id": "wrong"}`), null, null, null) is null);
    c.idempotency.nested = null;
    c.idempotency.fields = null;

    assert(isNotSentNetworkError("network error: Couldn't connect to server"));
    assert(isNotSentNetworkError("network error: SSL connect error"));
    assert(!isNotSentNetworkError("network error: Timeout was reached"));
    assert(!isNotSentNetworkError("network error: Recv failure: Connection reset by peer"));
    // Receive-stage TLS errors were sent: ambiguous, not "not sent".
    assert(!isNotSentNetworkError("no response from https://h/x: WinHTTP 12175 TLS failure"));
    assert(!isNotSentNetworkError("cannot read the response from https://h/x: WinHTTP 12175 TLS failure"));
    assert(isNotSentNetworkError("cannot send to https://h/x: WinHTTP 12175 TLS failure"));

    auto s = new RetryStats;
    s.attempts = 2;
    s.method = "POST";
    s.idempotency = "applied (getRun found issue 'x')";
    assert(s.note.indexOf("idempotency key applied") >= 0);
    assert(s.note.indexOf("may have been applied") < 0);
}
