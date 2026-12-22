/// The agent output contract (#16): what d8ctl writes and how it exits.
///
/// - stdout: the API response unchanged (no envelope, so the OpenAPI spec is
///   the output schema). Compact JSON unless pretty is asked for or stdout is
///   a terminal.
/// - stderr: an error as one JSON line (`{"error":{…}}`), or as text in a
///   terminal. `--output=json|text` overrides.
/// - exit code: by error kind (see `exitCode`).
module d8ctl.output;

@safe:

import std.json;

/// What went wrong, as the `error.kind` field and the exit code.
enum ErrorKind
{
    other,
    usage,
    config,
    auth,
    notFound,
    conflict,
    client,
    server,
    network,
}

/// The process exit code for an error of `kind`.
int exitCode(ErrorKind kind) pure nothrow
{
    final switch (kind)
    {
    case ErrorKind.other: return 1;
    case ErrorKind.usage, ErrorKind.config: return 2;
    case ErrorKind.auth: return 3;
    case ErrorKind.notFound: return 4;
    case ErrorKind.conflict, ErrorKind.client: return 5;
    case ErrorKind.server: return 6;
    case ErrorKind.network: return 7;
    }
}

/// The `error.kind` spelling.
string kindName(ErrorKind kind) pure nothrow
{
    final switch (kind)
    {
    case ErrorKind.other: return "other";
    case ErrorKind.usage: return "usage";
    case ErrorKind.config: return "config";
    case ErrorKind.auth: return "auth";
    case ErrorKind.notFound: return "not-found";
    case ErrorKind.conflict: return "conflict";
    case ErrorKind.client: return "client";
    case ErrorKind.server: return "server";
    case ErrorKind.network: return "network";
    }
}

/// The kind of an HTTP error status.
ErrorKind kindOfStatus(int status) pure nothrow
{
    if (status == 401 || status == 403) return ErrorKind.auth;
    if (status == 404) return ErrorKind.notFound;
    if (status == 409) return ErrorKind.conflict;
    if (status >= 500) return ErrorKind.server;
    if (status >= 400) return ErrorKind.client;
    return ErrorKind.other;
}

/// One error, ready to print.
struct Failure
{
    ErrorKind kind;
    string message;
    /// HTTP status, or 0 when the request never got a response.
    int status;
    /// The command's operationId, when known.
    string operation;
    /// The response body, when there was one (an RFC 9457 problem, usually).
    string body_;
    /// Attempts made and their span, when the call was retried (#29).
    uint attempts;
    long elapsedMs;
    /// Appended to the message: " (after N attempts over X s[; …])".
    string retryNote;
}

/// How to write errors.
enum ErrorFormat
{
    auto_,
    json,
    text,
}

/// The JSON error line: `{"error":{kind,message[,status][,operation]
/// [,title,detail,type,instance][,body]}}`. Fields of an RFC 9457 problem
/// body are carried over; a body that isn't a JSON object goes in `body`.
string errorJson(const ref Failure f)
{
    JSONValue e = ["kind": kindName(f.kind), "message": f.message];
    if (f.status) e["status"] = f.status;
    if (f.operation.length) e["operation"] = f.operation;
    if (f.body_.length)
    {
        JSONValue problem;
        bool parsed;
        try
        {
            problem = parseJSON(f.body_);
            parsed = problem.type == JSONType.object;
        }
        catch (JSONException) {}
        if (parsed)
        {
            foreach (key; ["title", "detail", "type", "instance"])
                if (auto v = key in problem.objectNoRef)
                    e[key] = *v;
            // The body's fields are carried over, so the message need not
            // repeat it: `HTTP 404: Process instance not found`.
            if (f.status)
                if (auto t = "title" in problem.objectNoRef)
                    if (t.type == JSONType.string)
                    {
                        import std.format : format;
                        e["message"] = format("HTTP %s: %s", f.status, t.str);
                    }
        }
        else
            e["body"] = f.body_;
    }
    if (f.attempts > 1)
    {
        e["attempts"] = f.attempts;
        e["elapsedMs"] = f.elapsedMs;
    }
    if (f.retryNote.length) e["message"] = e["message"].str ~ f.retryNote;
    JSONValue root = ["error": e];
    return root.toString(JSONOptions.doNotEscapeSlashes);
}

/// The error as d8ctl's text line (`d8ctl: <message>`).
string errorText(const ref Failure f)
{
    return "d8ctl: " ~ f.message ~ f.retryNote;
}

/// A JSON response for stdout: pretty or compact.
string formatJson(const JSONValue v, bool pretty)
{
    return pretty ? v.toPrettyString(JSONOptions.doNotEscapeSlashes) : v.toString(JSONOptions.doNotEscapeSlashes);
}

// ---- Response field selection (`--fields`, #21) ----

import d8ctl.catalog : Command, ResponseField;

/// A `--fields` usage error (classified as exit code 2, like UsageException).
class FieldsException : Exception
{
    this(string msg) { super(msg); }
}

private const(ResponseField)* findResponseField(const(Command)* c, string name)
{
    foreach (i, ref f; c.responseFields)
        if (f.name == name)
            return &c.responseFields[i];
    return null;
}

private bool nameIn(const string[] xs, string x)
{
    import std.algorithm.searching : canFind;

    return xs.canFind(x);
}

private void collectPaths(const(ResponseField)[] fields, string prefix, ref string[] out_)
{
    foreach (f; fields)
    {
        out_ ~= prefix ~ f.name;
        collectPaths(f.children, prefix ~ f.name ~ ".", out_);
    }
}

/// Usage error (exit 2) with the valid field names, as the issue asks.
private noreturn throwFieldsError(const(Command)* c, string what)
{
    import std.array : join;

    string[] valid;
    collectPaths(c.responseFields, null, valid);
    throw new FieldsException(what ~ ". Valid --fields for " ~ c.operationId
        ~ ": " ~ valid.join(", "));
}

/// Split `path` at the first dot: (`head`, `rest`), rest empty without one.
private string[2] splitPath(string path)
{
    import std.string : indexOf;

    const dot = path.indexOf('.');
    if (dot < 0)
        return [path, null];
    return [path[0 .. dot], path[dot + 1 .. $]];
}

/// Schema-aware head match: the declared field whose name is all of `sel`
/// or a `name.` prefix of it, longest name first, so a declared property
/// whose name itself contains dots (e.g. `camunda.document.type`) is
/// selectable. `rest` receives the remaining dotted suffix (empty if none).
private const(ResponseField)* matchHead(const(ResponseField)[] fields, string sel, out string rest)
{
    import std.algorithm.searching : startsWith;

    const(ResponseField)* best;
    foreach (i, ref f; fields)
    {
        const n = f.name;
        if (best !is null && n.length <= best.name.length)
            continue;
        if (sel == n)
            best = &fields[i];
        // A trailing dot (`host.`) is no path step: only `host` itself matches.
        else if (sel.length > n.length + 1 && sel.startsWith(n) && sel[n.length] == '.')
            best = &fields[i];
    }
    if (best !is null)
        rest = sel.length > best.name.length ? sel[best.name.length + 1 .. $] : null;
    return best;
}

/// Validate one selection against the schema fields: every dotted step must
/// be a declared object/array-of-objects property.
private void validatePath(const(Command)* c, const(ResponseField)[] fields, string sel)
{
    string rest;
    auto f = matchHead(fields, sel, rest);
    if (f is null)
        throwFieldsError(c, "unknown field '" ~ splitPath(sel)[0] ~ "'");
    if (!rest.length)
        return;
    if (!f.children.length)
        throwFieldsError(c, "'" ~ f.name ~ "' has no nested fields ('" ~ sel ~ "')");
    validatePath(c, f.children, rest);
}

/// Validate the complete `--fields` selection against the command's response
/// schema — before any request is sent, so a mistyped selection on a mutating
/// command fails as a usage error instead of creating the resource and then
/// hiding its key. Independent of the (possibly empty) response contents.
void validateFields(const(Command)* c, const string[] fields)
{
    import std.array : join;

    if (!fields.length)
        return;
    switch (c.responseTarget)
    {
    case "array":
    case "object":
        foreach (f; fields)
            validatePath(c, c.responseFields, f);
        return;
    case "items":
        // A bare item-field name selects inside the array's items; every
        // other envelope field (including the array property itself) is
        // addressed by name or dotted path.
        auto arr = findResponseField(c, c.selection);
        foreach (f; fields)
        {
            auto hr = splitPath(f);
            if (hr[0] == c.selection)
            {
                if (!hr[1].length)
                    continue; // `items` alone keeps the whole array
                validatePath(c, arr.children, hr[1]);
            }
            else if (findResponseField(c, hr[0]) !is null)
                validatePath(c, c.responseFields, f);
            else if (isItemField(arr, f))
                validatePath(c, arr.children, f);
            else
                throwFieldsError(c, "unknown field '" ~ hr[0] ~ "'");
        }
        return;
    case "multi":
        // Every selection must be prefixed with one of the array names; a
        // bare name is a usage error that lists the arrays.
        string[] arrays;
        foreach (f; c.responseFields)
            arrays ~= f.name;
        foreach (f; fields)
        {
            auto hr = splitPath(f);
            auto rf = findResponseField(c, hr[0]);
            if (!hr[1].length || rf is null)
                throw new FieldsException("--fields on " ~ c.operationId
                    ~ " needs an array prefix (" ~ arrays.join(", ") ~ "), e.g. "
                    ~ arrays[0] ~ "." ~ c.responseFields[0].children[0].name ~ " — got '" ~ f ~ "'");
            validatePath(c, rf.children, hr[1]);
        }
        return;
    default:
        throw new FieldsException(c.operationId
            ~ " has no selectable JSON response fields; --fields does not apply.");
    }
}

private bool isItemField(const(ResponseField)* arr, string sel)
{
    string rest;
    return arr !is null && matchHead(arr.children, sel, rest) !is null;
}

/// A whole-field selection: keep only schema-declared properties, recursing
/// through objects and arrays of objects. A field with no declared children
/// (scalar, opaque `json`, free-form map) is kept as-is.
private JSONValue filterSchema(const JSONValue v, const(ResponseField)[] fields)
{
    if (!fields.length)
        return v;
    if (v.type == JSONType.array)
    {
        JSONValue[] items;
        foreach (it; v.arrayNoRef)
            items ~= filterSchema(it, fields);
        return JSONValue(items);
    }
    if (v.type != JSONType.object)
        return v;
    JSONValue out_ = parseJSON("{}");
    foreach (ref f; fields)
        if (auto sv = f.name in v.objectNoRef)
            out_[f.name] = filterSchema(*sv, f.children);
    return out_;
}

/// Project `v` to the selected `paths` (dotted `a.b` paths keep the
/// nesting). Selections are grouped per declared property before recursing,
/// so deep siblings (`a.b.x,a.b.y`) all survive; arrays of objects are
/// projected element-wise. Callers validate first (`validateFields`);
/// fields absent from this particular response are simply not printed.
private JSONValue projectObject(const JSONValue v, const string[] paths, const(ResponseField)[] fields)
{
    foreach (p; paths)
        if (!p.length)
            return filterSchema(v, fields); // the whole field was selected
    if (v.type == JSONType.array)
    {
        JSONValue[] items;
        foreach (it; v.arrayNoRef)
            items ~= projectObject(it, paths, fields);
        return JSONValue(items);
    }
    if (v.type != JSONType.object)
        return v; // the server sent a non-object where the schema declares one
    string[] order;
    string[][string] groups;
    const(ResponseField)*[string] byName;
    foreach (p; paths)
    {
        string rest;
        auto rf = matchHead(fields, p, rest);
        if (rf is null)
            continue;
        if (rf.name !in groups)
        {
            order ~= rf.name;
            groups[rf.name] = null;
            byName[rf.name] = rf;
        }
        groups[rf.name] ~= rest;
    }
    JSONValue out_ = parseJSON("{}");
    foreach (name; order)
        if (auto sv = name in v.objectNoRef)
            out_[name] = projectObject(*sv, groups[name], byName[name].children);
    return out_;
}

/// Apply `--fields` to a decoded JSON response per the command's selection
/// target (#21): `array` trims each item; `items` trims the items of the one
/// array-of-objects property (other top-level fields stay); `object` trims
/// the response itself; `multi` requires `name.field` prefixes. Anything
/// else is a usage error.
JSONValue selectFields(const JSONValue payload, const string[] fields, const(Command)* c)
{
    validateFields(c, fields);
    switch (c.responseTarget)
    {
    case "array":
        if (payload.type != JSONType.array)
            return payload; // the server broke the contract; print it as-is
        JSONValue[] items;
        foreach (it; payload.arrayNoRef)
            items ~= it.type == JSONType.object ? projectObject(it, fields, c.responseFields) : it;
        return JSONValue(items);
    case "items":
        if (payload.type != JSONType.object)
            return payload;
        auto arr = findResponseField(c, c.selection);
        // Split the selection: item fields trim the array's items; other
        // envelope fields stay as-is. `items.a` is the same as `a`.
        // A bare `items` keeps the empty suffix: the whole (schema-filtered)
        // item wins over any sibling `items.x`, as in projectObject.
        string[] itemSel;
        string[] envOrder;
        string[][string] envSel;
        const(ResponseField)*[string] envField;
        foreach (f; fields)
        {
            auto hr = splitPath(f);
            if (hr[0] == c.selection)
                itemSel ~= hr[1];
            else if (isItemField(arr, f))
                itemSel ~= f;
            else
            {
                // An envelope path (`page.totalItems`): unselected envelope
                // fields stay, selected envelope objects are projected.
                string rest;
                auto rf = matchHead(c.responseFields, f, rest);
                if (rf is null)
                    continue;
                if (rf.name !in envSel)
                {
                    envOrder ~= rf.name;
                    envSel[rf.name] = null;
                    envField[rf.name] = rf;
                }
                envSel[rf.name] ~= rest;
            }
        }
        // Only item fields named: trim the items, keep the whole envelope
        // (paging stays visible). Any envelope field named: print exactly
        // what was named — the items only if item fields were named too.
        // A fresh object either way: JSONValue copies share the object, so
        // writing into a copy of `payload` would change the caller's value.
        JSONValue out_ = parseJSON("{}");
        if (!envOrder.length)
            foreach (k, v; payload.objectNoRef)
                out_[k] = v;
        foreach (name; envOrder)
        {
            import std.algorithm.searching : canFind;

            auto sv = name in payload.objectNoRef;
            if (sv is null)
                continue;
            // A bare envelope selection keeps that field whole.
            out_[name] = envSel[name].canFind("") ? *sv
                : projectObject(*sv, envSel[name], envField[name].children);
        }
        if (!itemSel.length)
            return out_; // only envelope fields selected
        auto slot = c.selection in payload.objectNoRef;
        if (slot is null || slot.type != JSONType.array)
            return out_; // the array is absent from this response
        JSONValue[] items;
        foreach (it; slot.arrayNoRef)
            items ~= it.type == JSONType.object ? projectObject(it, itemSel, arr.children) : it;
        out_[c.selection] = JSONValue(items);
        return out_;
    case "object":
        if (payload.type != JSONType.object)
            return payload;
        return projectObject(payload, fields, c.responseFields);
    case "multi":
        if (payload.type != JSONType.object)
            return payload;
        string[][string] byArray;
        foreach (f; fields)
        {
            auto hr = splitPath(f);
            byArray[hr[0]] ~= hr[1];
        }
        JSONValue out_ = payload;
        foreach (arr, sel; byArray)
        {
            auto rf = findResponseField(c, arr);
            auto slot = arr in out_.objectNoRef;
            if (slot is null || slot.type != JSONType.array)
                continue;
            JSONValue[] items;
            foreach (it; slot.arrayNoRef)
                items ~= it.type == JSONType.object ? projectObject(it, sel, rf.children) : it;
            out_[arr] = JSONValue(items);
        }
        return out_;
    default:
        assert(0, "validateFields rejects an empty responseTarget");
    }
}

unittest
{
    assert(exitCode(ErrorKind.usage) == 2 && exitCode(ErrorKind.config) == 2);
    assert(exitCode(kindOfStatus(401)) == 3 && exitCode(kindOfStatus(403)) == 3);
    assert(exitCode(kindOfStatus(404)) == 4);
    assert(exitCode(kindOfStatus(409)) == 5 && exitCode(kindOfStatus(400)) == 5);
    assert(exitCode(kindOfStatus(503)) == 6);
    assert(exitCode(ErrorKind.network) == 7 && exitCode(ErrorKind.other) == 1);
}

unittest
{
    auto f = Failure(ErrorKind.notFound, "API error: HTTP 404", 404, "getProcessInstance",
        `{"type":"about:blank","title":"NOT_FOUND","status":404,"detail":"no such instance","instance":"/v2/x","extra":1}`);
    auto j = parseJSON(errorJson(f))["error"];
    assert(j["kind"].str == "not-found");
    assert(j["status"].integer == 404);
    assert(j["operation"].str == "getProcessInstance");
    assert(j["title"].str == "NOT_FOUND" && j["detail"].str == "no such instance");
    assert(j["instance"].str == "/v2/x" && j["type"].str == "about:blank");
    assert(j["message"].str == "HTTP 404: NOT_FOUND");
    assert("extra" !in j.objectNoRef && "body" !in j.objectNoRef);

    auto plain = Failure(ErrorKind.server, "boom", 502, null, "<html>bad gateway</html>");
    auto p = parseJSON(errorJson(plain))["error"];
    assert(p["body"].str == "<html>bad gateway</html>" && "operation" !in p.objectNoRef);

    auto usage = Failure(ErrorKind.usage, "unknown command");
    auto u = errorJson(usage);
    assert(u == `{"error":{"kind":"usage","message":"unknown command"}}`, u);
    assert(errorText(usage) == "d8ctl: unknown command");
}

unittest
{
    auto v = parseJSON(`{"a":[1,2]}`);
    assert(formatJson(v, false) == `{"a":[1,2]}`);
    assert(formatJson(parseJSON(`{"p":"/v2/x"}`), false) == `{"p":"/v2/x"}`, "slashes are not escaped");
    assert(formatJson(v, true) != formatJson(v, false));
}

unittest
{
    import d8ctl.specmodel : buildCatalog;
    import d8ctl.catalog : toCommand;

    auto cat = buildCatalog(`{"paths": {"/s": {"post": {"operationId": "s",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "object", "properties": {
            "page": {"type": "object", "properties": {"totalItems": {"type": "integer"}}},
            "items": {"type": "array", "items": {"type": "object", "properties": {
              "a": {"type": "string"}, "b": {"type": "string"}}}}}}}}}}}}}}`, null, "x");
    auto c = new Command;
    *c = toCommand(cat.commands[0]);
    assert(c.responseTarget == "items");
    assert(c.selection == "items");
    auto r = selectFields(parseJSON(`{"page":{"totalItems":1},"items":[{"a":"1","b":"2"}]}`),
        ["page.totalItems", "items.a"], c);
    assert(r.toString == `{"items":[{"a":"1"}],"page":{"totalItems":1}}`, r.toString);

    auto full = parseJSON(`{"page":{"totalItems":1},"items":[{"a":"1","b":"2"}]}`);
    // The input is never modified.
    selectFields(full, ["a"], c);
    assert(full["items"][0]["b"].str == "2");
    // Envelope only: exactly what was named, no items.
    assert(selectFields(full, ["page.totalItems"], c).toString == `{"page":{"totalItems":1}}`);
    assert(selectFields(full, ["page"], c).toString == `{"page":{"totalItems":1}}`);
    // Item fields only: items trimmed, envelope kept.
    assert(selectFields(full, ["a"], c).toString == `{"items":[{"a":"1"}],"page":{"totalItems":1}}`);
    // A bare `items` with an envelope field: whole items plus that field.
    auto both = selectFields(full, ["items", "page.totalItems"], c).toString;
    assert(both == `{"items":[{"a":"1","b":"2"}],"page":{"totalItems":1}}`, both);
}

/// `--fields` validation is content-independent (#21 review): a typo fails
/// before any request, even when the response would be an empty array.
unittest
{
    import d8ctl.specmodel : buildCatalog;
    import d8ctl.catalog : toCommand;
    import std.exception : assertThrown;

    auto cat = buildCatalog(`{"paths": {"/s": {"post": {"operationId": "s",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "object", "properties": {
            "page": {"type": "object", "properties": {"totalItems": {"type": "integer"}}},
            "items": {"type": "array", "items": {"type": "object", "properties": {
              "a": {"type": "string"}, "b": {"type": "string"}}}}}}}}}}}}}}`, null, "x");
    auto c = new Command;
    *c = toCommand(cat.commands[0]);

    // A mistyped item field is a usage error on an empty response too.
    assertThrown!FieldsException(selectFields(parseJSON(`{"items":[]}`), ["procesInstnaceKey"], c));
    // An undeclared envelope path never silently succeeds.
    assertThrown!FieldsException(selectFields(parseJSON(`{"items":[],"page":{"totalItems":0}}`),
        ["page.notAField"], c));
    assertThrown!FieldsException(selectFields(parseJSON(`{"items":[]}`), ["notAField"], c));
    // A dotted path into a scalar envelope field is a usage error.
    assertThrown!FieldsException(selectFields(parseJSON(`{"items":[]}`), ["page.totalItems.x"], c));
    // Valid selections pass validation regardless of content.
    validateFields(c, ["a", "items.b", "page.totalItems", "items", "page"]);
    auto r = selectFields(parseJSON(`{"page":{"totalItems":0},"items":[]}`), ["a"], c);
    assert(r.toString == `{"items":[],"page":{"totalItems":0}}`, r.toString);
    // Selecting only envelope fields prints exactly those, without items.
    auto env = selectFields(parseJSON(`{"page":{"totalItems":1},"items":[{"a":"1","b":"2"}]}`),
        ["page.totalItems"], c);
    assert(env.toString == `{"page":{"totalItems":1}}`, env.toString);
}

/// Envelope projections and whole-array selections in the `items` target.
unittest
{
    import d8ctl.specmodel : buildCatalog;
    import d8ctl.catalog : toCommand;

    auto cat = buildCatalog(`{"paths": {"/s": {"post": {"operationId": "s",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "object", "properties": {
            "page": {"type": "object", "properties": {"totalItems": {"type": "integer"},
              "endCursor": {"type": "string"}}},
            "items": {"type": "array", "items": {"type": "object", "properties": {
              "a": {"type": "string"}, "b": {"type": "string"}}}}}}}}}}}}}}`, null, "x");
    auto c = new Command;
    *c = toCommand(cat.commands[0]);
    const body_ = `{"page":{"totalItems":1,"endCursor":"z"},"items":[{"a":"1","b":"2"}]}`;
    // An explicit envelope path projects that envelope object.
    auto r = selectFields(parseJSON(body_), ["page.totalItems"], c);
    assert(r.toString == `{"page":{"totalItems":1}}`, r.toString);
    r = selectFields(parseJSON(body_), ["page.totalItems", "items.a"], c);
    assert(r.toString == `{"items":[{"a":"1"}],"page":{"totalItems":1}}`, r.toString);
    // A bare envelope selection keeps it whole, even beside a child path.
    r = selectFields(parseJSON(body_), ["page", "page.totalItems"], c);
    assert(r.toString == `{"page":{"endCursor":"z","totalItems":1}}`, r.toString);
    // A whole-array selection wins over sibling item projections.
    r = selectFields(parseJSON(body_), ["items", "items.a"], c);
    assert(r.toString == parseJSON(body_).toString, r.toString);
}

/// `--fields` projection (#21): each selection target, dotted paths, unknown
/// fields as usage errors with the valid names.
unittest
{
    import d8ctl.specmodel : buildCatalog;
    import d8ctl.catalog : toCommand;
    import std.exception : assertThrown;
    import std.string : indexOf;

    enum spec = `{
      "paths": {
        "/search": {"post": {"operationId": "searchThings",
          "responses": {"200": {"description": "ok", "content": {"application/json":
            {"schema": {"$ref": "#/components/schemas/SearchResult"}}}}}}},
        "/list": {"get": {"operationId": "listThings",
          "responses": {"200": {"description": "ok", "content": {"application/json":
            {"schema": {"type": "array", "items": {"$ref": "#/components/schemas/Thing"}}}}}}}},
        "/one": {"get": {"operationId": "getThing",
          "responses": {"200": {"description": "ok", "content": {"application/json":
            {"schema": {"$ref": "#/components/schemas/Thing"}}}}}}},
        "/status": {"get": {"operationId": "getStatus",
          "responses": {"200": {"description": "ok", "content": {"application/json":
            {"schema": {"$ref": "#/components/schemas/Status"}}}}}}}
      },
      "components": {"schemas": {
        "SearchResult": {"type": "object", "properties": {
          "items": {"type": "array", "items": {"$ref": "#/components/schemas/Thing"}},
          "page": {"type": "object", "properties": {"totalItems": {"type": "integer"}}}}},
        "Thing": {"type": "object", "properties": {
          "key": {"type": "string"}, "state": {"type": "string"},
          "spec": {"type": "object", "properties": {"name": {"type": "string"}}}}},
        "Status": {"type": "object", "properties": {
          "prs": {"type": "array", "items": {"type": "object", "properties": {
            "prKey": {"type": "string"}, "status": {"type": "string"}}}},
          "deliveries": {"type": "array", "items": {"type": "object", "properties": {
            "id": {"type": "string"}}}},
          "count": {"type": "integer"}}}
      }}}`;
    auto model = buildCatalog(spec, null, "t");
    auto cmds = new Command[4];
    foreach (i, ref mc; model.commands)
        cmds[i] = toCommand(mc);

    // items target: each item trimmed, other top-level fields kept.
    auto payload = parseJSON(`{"items":[{"key":"k1","state":"A","extra":1},
        {"key":"k2","state":"B","spec":{"name":"n","x":1}}],"page":{"totalItems":2}}`);
    auto got = selectFields(payload, ["key", "spec.name"], &cmds[0]);
    assert(formatJson(got, false) ==
        `{"items":[{"key":"k1"},{"key":"k2","spec":{"name":"n"}}],"page":{"totalItems":2}}`,
        formatJson(got, false));

    // array target.
    auto arr = parseJSON(`[{"key":"k1","state":"A"},{"key":"k2","state":"B"}]`);
    assert(formatJson(selectFields(arr, ["state"], &cmds[1]), false)
        == `[{"state":"A"},{"state":"B"}]`);

    // object target, with a dotted path into a nested object.
    auto one = parseJSON(`{"key":"k","state":"A","spec":{"name":"n","other":2}}`);
    assert(formatJson(selectFields(one, ["spec.name", "state"], &cmds[2]), false)
        == `{"spec":{"name":"n"},"state":"A"}`);

    // Unknown field: usage error listing the valid names.
    string emsg;
    try
        cast(void) selectFields(payload, ["kye"], &cmds[0]);
    catch (FieldsException e)
        emsg = e.msg;
    assert(emsg.indexOf("unknown field 'kye'") >= 0, emsg);
    assert(emsg.indexOf("key") >= 0 && emsg.indexOf("spec.name") >= 0, emsg);
    // A dotted path into a scalar is a usage error too.
    assertThrown!FieldsException(selectFields(one, ["key.name"], &cmds[2]));

    // multi target: bare names are a usage error listing the arrays.
    auto status = parseJSON(`{"prs":[{"prKey":"1","status":"open","x":1}],
        "deliveries":[{"id":"d1","y":2}],"count":3}`);
    string mmsg;
    try
        cast(void) selectFields(status, ["prKey"], &cmds[3]);
    catch (FieldsException e)
        mmsg = e.msg;
    assert(mmsg.indexOf("prs") >= 0 && mmsg.indexOf("deliveries") >= 0, mmsg);
    auto mgot = selectFields(status, ["prs.prKey", "prs.status", "deliveries.id"], &cmds[3]);
    auto mj = parseJSON(formatJson(mgot, false));
    assert(mj["prs"].arrayNoRef[0] == parseJSON(`{"prKey":"1","status":"open"}`));
    assert(mj["deliveries"].arrayNoRef[0] == parseJSON(`{"id":"d1"}`));
    assert(mj["count"].integer == 3); // untouched top-level fields stay
    assertThrown!FieldsException(selectFields(status, ["prs.nope"], &cmds[3]));

    // No selectable response: usage error.
    auto plain = buildCatalog(`{"paths": {"/p": {"get": {"operationId": "getP",
        "responses": {"204": {"description": "none"}}}}}}`, null, "t");
    auto pc = new Command;
    *pc = toCommand(plain.commands[0]);
    assertThrown!FieldsException(selectFields(parseJSON(`{}`), ["a"], pc));
}

/// Multi-array responses project dotted paths inside the items (#21 review):
/// the suffix is a nested path, not a literal property name.
unittest
{
    import d8ctl.specmodel : buildCatalog;
    import d8ctl.catalog : toCommand;
    import std.exception : assertThrown;

    auto cat = buildCatalog(`{"paths": {"/m": {"get": {"operationId": "getM",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "object", "properties": {
            "prs": {"type": "array", "items": {"type": "object", "properties": {
              "prKey": {"type": "string"},
              "spec": {"type": "object", "properties": {"name": {"type": "string"},
                "extra": {"type": "string"}}}}}},
            "runs": {"type": "array", "items": {"type": "object", "properties": {
              "id": {"type": "string"}}}}}}}}}}}}}}`, null, "t");
    auto c = new Command;
    *c = toCommand(cat.commands[0]);
    assert(c.responseTarget == "multi");

    auto payload = parseJSON(`{"prs":[{"prKey":"1","spec":{"name":"n","extra":"e"}}],
        "runs":[{"id":"r1","z":0}]}`);
    auto got = selectFields(payload, ["prs.spec.name", "runs.id"], c);
    assert(formatJson(got, false)
        == `{"prs":[{"spec":{"name":"n"}}],"runs":[{"id":"r1"}]}`, formatJson(got, false));
    // An invalid nested suffix never silently passes.
    assertThrown!FieldsException(selectFields(payload, ["prs.spec.nope"], c));
    assertThrown!FieldsException(selectFields(payload, ["prs.nope.name"], c));
    // Deeper than the schema declares: `spec.name.x` has no object to enter.
    assertThrown!FieldsException(selectFields(payload, ["prs.spec.name.x"], c));
}

unittest
{
    // #22 round 3: literal dotted keys, deep siblings, nested arrays, and
    // whole-parent selections are all schema-filtered.
    auto c = new Command;
    c.operationId = "t";
    c.responseTarget = "object";
    ResponseField leaf(string n) { return ResponseField(n, "string", null); }
    c.responseFields = [
        ResponseField("doc", "object", [leaf("camunda.document.type"), leaf("camunda")]),
        ResponseField("a", "object", [ResponseField("b", "object", [leaf("x"), leaf("y")])]),
        ResponseField("parts", "array", [leaf("id"), leaf("role")]),
        ResponseField("spec", "object", [leaf("name")]),
        ResponseField("meta", "json", null),
    ];
    auto in_ = parseJSON(`{"doc":{"camunda.document.type":"t","camunda":"c"},
        "a":{"b":{"x":1,"y":2,"z":3}},"parts":[{"id":1,"role":"L","h":0}],
        "spec":{"name":"n","other":2},"meta":{"k":1}}`);
    auto r = selectFields(in_, ["doc.camunda.document.type"], c);
    assert(r["doc"].objectNoRef.length == 1 && r["doc"]["camunda.document.type"].str == "t");
    r = selectFields(in_, ["a.b.x", "a.b.y"], c);
    assert(r["a"]["b"]["x"].integer == 1 && r["a"]["b"]["y"].integer == 2
        && "z" !in r["a"]["b"].objectNoRef);
    r = selectFields(in_, ["parts.id"], c);
    assert(r["parts"][0].objectNoRef.length == 1 && r["parts"][0]["id"].integer == 1);
    r = selectFields(in_, ["spec", "parts", "meta"], c);
    assert("other" !in r["spec"].objectNoRef && "h" !in r["parts"][0].objectNoRef);
    assert(r["meta"]["k"].integer == 1);
    bool threw;
    try selectFields(in_, ["doc.camunda.nope"], c);
    catch (FieldsException) threw = true;
    assert(threw);
}

/// #29: a retried failure carries its attempts and span.
unittest
{
    auto f = Failure(ErrorKind.network, "network error: SSL connect error", 0, "getTopology", null,
        6, 8123, " (after 6 attempts over 8.1 s)");
    auto j = parseJSON(errorJson(f))["error"];
    assert(j["attempts"].integer == 6 && j["elapsedMs"].integer == 8123);
    assert(j["message"].str == "network error: SSL connect error (after 6 attempts over 8.1 s)", j["message"].str);
    assert(errorText(f) == "d8ctl: network error: SSL connect error (after 6 attempts over 8.1 s)");
    auto once = Failure(ErrorKind.network, "x");
    assert(("attempts" in parseJSON(errorJson(once))["error"].objectNoRef) is null);
}

// ---- --output=table (#44) ----

/// Columns shown when neither `--columns` nor `x-cli.table` names them.
enum defaultTableColumns = 6;

/// The item fields of the rows `--output=table` renders: the array's items
/// (`array`), the selected array property's items (`items`), the object
/// itself (`object`), or the envelope's arrays (`multi`, one row; each array
/// is a whole cell). Empty when the schema does not describe them; then
/// `--columns` is not validated and any dotted path is accepted.
private const(ResponseField)[] tableItemFields(const(Command)* c)
{
    if (c is null || c.tableSelection.length)
        return null;
    // No --fields target: tableFields holds a scalar array's `value` row.
    if (c.responseTarget == "multi" || !c.responseTarget.length)
        return c.tableFields;
    if (c.responseTarget == "array" || c.responseTarget == "object")
        return c.responseFields;
    if (c.responseTarget == "items")
        if (auto f = findResponseField(c, c.selection))
            return f.children;
    return null;
}

private bool isScalarKind(string kind)
{
    return kind == "string" || kind == "integer" || kind == "number" || kind == "boolean";
}

/// The rows of `payload`. With a response schema the rows follow it exactly
/// (the same target `validateColumns` checks against): a top-level array, the
/// selected array property, or the response as one row. Without one: a
/// top-level array, an `items` array of objects, the only array of objects
/// of an envelope, or else the response itself as a single row.
JSONValue[] tableRows(const JSONValue payload, const(Command)* c)
{
    const target = c is null ? "" : c.responseTarget;
    if (payload.type == JSONType.array)
        return payload.arrayNoRef.dup;
    if (payload.type != JSONType.object)
        return [payload];
    const obj = payload.objectNoRef;
    if (c !is null && c.tableSelection.length)
    {
        if (auto p = c.tableSelection in obj)
            if (p.type == JSONType.array)
                return p.arrayNoRef.dup;
        return null;
    }
    if (target == "items")
    {
        if (auto p = c.selection in obj)
            if (p.type == JSONType.array)
                return p.arrayNoRef.dup;
        return null;
    }
    if (target.length)
        return [payload];
    // Every element an object: a mixed array is a value, not rows.
    static bool objectArray(const JSONValue v)
    {
        if (v.type != JSONType.array || !v.arrayNoRef.length)
            return false;
        foreach (e; v.arrayNoRef)
            if (e.type != JSONType.object)
                return false;
        return true;
    }

    if (auto p = "items" in obj)
    {
        // An explicit empty `items` page is zero rows, not one envelope row.
        if (p.type == JSONType.array && !p.arrayNoRef.length)
            return null;
        if (objectArray(*p))
            return p.arrayNoRef.dup;
    }
    const(JSONValue)[] only;
    size_t arrays;
    foreach (_, v; obj)
        if (objectArray(v))
        {
            arrays++;
            only = v.arrayNoRef;
        }
    if (arrays == 1)
        return only.dup;
    return [payload];
}

/// The default columns: the spec's `x-cli.table.columns`, else the first
/// `defaultTableColumns` scalar item fields of the schema, else the first
/// row's scalar keys, else (nested-only rows) its keys as compact JSON cells.
string[] tableColumns(const(Command)* c, const JSONValue[] rows)
{
    if (c !is null && c.tableColumns.length)
        return c.tableColumns.dup;
    string[] cols;
    foreach (f; tableItemFields(c))
        if (isScalarKind(f.kind) && cols.length < defaultTableColumns)
            cols ~= f.name;
    if (cols.length)
        return cols;
    if (rows.length && rows[0].type == JSONType.object)
    {
        import std.algorithm.sorting : sort;

        auto keys = rows[0].objectNoRef.keys;
        sort(keys);
        foreach (k; keys)
        {
            const t = rows[0].objectNoRef[k].type;
            if (t != JSONType.object && t != JSONType.array && cols.length < defaultTableColumns)
                cols ~= k;
        }
        if (!cols.length)
            foreach (k; keys)
                if (cols.length < defaultTableColumns)
                    cols ~= k;
    }
    if (!cols.length)
        cols = ["value"];
    return cols;
}

/// The paths `--columns` accepts: every declared field, without descending
/// into arrays (an array is one compact-JSON cell).
private void collectColumnPaths(const(ResponseField)[] fields, string prefix, ref string[] out_)
{
    foreach (f; fields)
    {
        out_ ~= prefix ~ f.name;
        if (f.kind != "array")
            collectColumnPaths(f.children, prefix ~ f.name ~ ".", out_);
    }
}

/// Validate `--columns` against the item schema, when the schema has one
/// (#44): a typo, or a path through an array (the renderer only follows
/// object properties), is a usage error, not a silently empty column.
void validateColumns(const(Command)* c, const string[] columns)
{
    import std.array : join;

    auto fields = tableItemFields(c);
    if (!fields.length)
        return;
    foreach (sel; columns)
    {
        string rest = sel;
        const(ResponseField)[] sub = fields;
        bool ok = true;
        while (ok && rest.length)
        {
            string next;
            auto g = matchHead(sub, rest, next);
            ok = g !is null && (g.kind != "array" || !next.length);
            if (ok) sub = g.children;
            rest = next;
        }
        if (!ok)
        {
            string[] valid;
            collectColumnPaths(fields, null, valid);
            throw new FieldsException("unknown column '" ~ sel ~ "'. Valid --columns for "
                ~ c.operationId ~ ": " ~ valid.join(", "));
        }
    }
}

/// The value at dotted `path` of `row`, as cell text: strings bare, null and
/// missing empty, objects and arrays as compact JSON. Declared property names
/// containing dots win over nesting.
string tableCell(const JSONValue row, string path)
{
    // The synthetic `value` column names a scalar row itself, at the root only.
    if (path == "value" && row.type != JSONType.object)
        return cellText(row);
    return cellAt(row, path);
}

/// The declared key path `sel` names in `fields` (the same longest-name
/// match `validateColumns` uses), or null when the schema does not declare
/// it. Rendering follows these keys exactly, so a declared literal
/// `spec.name` that is absent is an empty cell, not the nested `spec.name`.
private string[] resolveColumn(const(ResponseField)[] fields, string sel)
{
    string[] keys;
    string rest = sel;
    auto sub = fields;
    while (rest.length)
    {
        string next;
        auto g = matchHead(sub, rest, next);
        if (g is null || (g.kind == "array" && next.length))
            return null;
        keys ~= g.name;
        sub = g.children;
        rest = next;
    }
    return keys;
}

private string cellAtKeys(const JSONValue row, const string[] keys)
{
    const(JSONValue)* v = &row;
    foreach (k; keys)
    {
        if (v.type != JSONType.object)
            return "";
        v = k in v.objectNoRef;
        if (v is null)
            return "";
    }
    return cellText(*v);
}

private string cellAt(const JSONValue row, string path)
{
    if (row.type != JSONType.object)
        return "";
    if (auto p = path in row.objectNoRef)
        return cellText(*p);
    // Longest declared prefix first.
    for (ptrdiff_t dot = path.length - 1; dot > 0; dot--)
    {
        if (path[dot] != '.')
            continue;
        if (auto p = path[0 .. dot] in row.objectNoRef)
            return cellAt(*p, path[dot + 1 .. $]);
    }
    return "";
}

private string cellText(const JSONValue v)
{
    if (v.type == JSONType.null_)
        return "";
    return singleLine(v.type == JSONType.string ? v.str : formatJson(v, false));
}

/// One line of terminal-safe text: C0/C1 control characters (newlines,
/// escapes) become spaces. Cells and headers both go through it.
private string singleLine(string s)
{
    import std.array : appender;

    auto o = appender!string;
    foreach (dchar ch; s)
        o.put(ch < 0x20 || (ch >= 0x7f && ch < 0xa0) ? ' ' : ch);
    return o[];
}

/// Terminal columns of one code point that starts a grapheme: 2 for East
/// Asian wide/fullwidth and emoji, 0 for marks and zero-width format
/// characters, else 1.
private size_t codePointWidth(dchar ch)
{
    import std.uni : isMark;

    if (isMark(ch) || ch == 0x200b || ch == 0x200c || ch == 0x200d || ch == 0x2060 || ch == 0xfeff)
        return 0;
    static immutable uint[2][] wide = [
        [0x1100, 0x115f], [0x231a, 0x231b], [0x2329, 0x232a], [0x23e9, 0x23ec], [0x23f0, 0x23f0],
        [0x23f3, 0x23f3], [0x25fd, 0x25fe], [0x2614, 0x2615], [0x2648, 0x2653], [0x267f, 0x267f],
        [0x2693, 0x2693], [0x26a1, 0x26a1], [0x26aa, 0x26ab], [0x26bd, 0x26be], [0x26c4, 0x26c5],
        [0x26ce, 0x26ce], [0x26d4, 0x26d4], [0x26ea, 0x26ea], [0x26f2, 0x26f3], [0x26f5, 0x26f5],
        [0x26fa, 0x26fa], [0x26fd, 0x26fd], [0x2705, 0x2705], [0x270a, 0x270b], [0x2728, 0x2728],
        [0x274c, 0x274c], [0x274e, 0x274e], [0x2753, 0x2755], [0x2757, 0x2757], [0x2795, 0x2797],
        [0x27b0, 0x27b0], [0x27bf, 0x27bf], [0x2b1b, 0x2b1c], [0x2b50, 0x2b50], [0x2b55, 0x2b55],
        [0x2e80, 0x303e], [0x3041, 0x33ff], [0x3400, 0x4dbf], [0x4e00, 0x9fff], [0xa000, 0xa4cf],
        [0xa960, 0xa97f], [0xac00, 0xd7a3], [0xf900, 0xfaff], [0xfe10, 0xfe19], [0xfe30, 0xfe6f],
        [0xff00, 0xff60], [0xffe0, 0xffe6], [0x16fe0, 0x18cff], [0x1b000, 0x1b2ff], [0x1f004, 0x1f004],
        [0x1f0cf, 0x1f0cf], [0x1f18e, 0x1f18e], [0x1f191, 0x1f19a], [0x1f200, 0x1f2ff],
        [0x1f300, 0x1f64f], [0x1f680, 0x1f6ff], [0x1f7e0, 0x1f7eb], [0x1f900, 0x1f9ff],
        [0x1fa70, 0x1faff], [0x20000, 0x3fffd]];
    foreach (r; wide)
        if (ch >= r[0] && ch <= r[1])
            return 2;
    return 1;
}

/// Terminal columns of one grapheme cluster: its first code point's width,
/// or 2 when an emoji presentation selector (U+FE0F) follows.
private size_t graphemeWidth(string g)
{
    import std.utf : decode;

    size_t i;
    const first = decode(g, i);
    auto w = codePointWidth(first);
    // A regional-indicator pair is one flag, two columns; a lone one is one.
    const flag = first >= 0x1f1e6 && first <= 0x1f1ff;
    while (i < g.length)
    {
        const ch = decode(g, i);
        if (w == 1 && (ch == 0xfe0f || (flag && ch >= 0x1f1e6 && ch <= 0x1f1ff)))
            w = 2;
    }
    return w;
}

/// Terminal display width of `s` (grapheme clusters, wide characters).
private size_t displayWidth(string s)
{
    import std.uni : graphemeStride;

    size_t w, i;
    while (i < s.length)
    {
        const n = graphemeStride(s, i);
        w += graphemeWidth(s[i .. i + n]);
        i += n;
    }
    return w;
}

/// Cut `s` to at most `width` terminal columns, ending in `…` when cut; never
/// splits a grapheme cluster (combining sequence, emoji).
private string clip(string s, size_t width)
{
    import std.uni : graphemeStride;

    if (displayWidth(s) <= width)
        return s;
    if (width == 0)
        return "";
    size_t w, i;
    while (i < s.length)
    {
        const n = graphemeStride(s, i);
        const gw = graphemeWidth(s[i .. i + n]);
        if (w + gw > width - 1)
            break;
        w += gw;
        i += n;
    }
    return s[0 .. i] ~ "…";
}

/// Render `payload` as an aligned table (#44): one header line, one line per
/// row, columns separated by two spaces. `columns` overrides the default
/// columns; `width` > 0 truncates each line to it (0: no limit, e.g. a pipe).
string renderTable(const JSONValue payload, const(Command)* c, const string[] columns, size_t width)
{
    import std.algorithm.comparison : max;
    import std.array : appender;
    import std.string : stripRight, toUpper;

    auto rows = tableRows(payload, c);
    string[] cols = columns.length ? columns.dup : tableColumns(c, rows);
    // With a width limit, nothing past it can show: clipping every cell and
    // header up front bounds column widths and padding by the terminal.
    string fit(string s)
    {
        return width ? clip(s, width) : s;
    }

    string[] heads;
    foreach (i, col; cols)
    {
        string h;
        if (!columns.length && c !is null && i < c.tableHeaders.length)
            h = c.tableHeaders[i];
        heads ~= fit(singleLine(h.length ? h : col.toUpper));
    }
    // Resolve each column against the row schema once; payload lookup only
    // for columns the schema does not declare.
    auto schemaFields = tableItemFields(c);
    string[][] keys;
    foreach (col; cols)
        keys ~= schemaFields.length ? resolveColumn(schemaFields, col) : null;
    string[][] cells;
    foreach (row; rows)
    {
        string[] line;
        foreach (i, col; cols)
            line ~= fit(keys[i] !is null && row.type == JSONType.object
                ? cellAtKeys(row, keys[i]) : tableCell(row, col));
        cells ~= line;
    }
    auto w = new size_t[cols.length];
    foreach (i, h; heads)
        w[i] = displayWidth(h);
    foreach (line; cells)
        foreach (i, s; line)
            w[i] = max(w[i], displayWidth(s));

    auto o = appender!string;
    void emit(const string[] line)
    {
        auto l = appender!string;
        foreach (i, s; line)
        {
            l.put(s);
            if (i + 1 < line.length)
                foreach (_; 0 .. w[i] - displayWidth(s) + 2)
                    l.put(' ');
        }
        auto text = l[].stripRight;
        o.put(width ? clip(text, width) : text);
        o.put('\n');
    }
    emit(heads);
    foreach (line; cells)
        emit(line);
    return o[];
}

unittest
{
    import d8ctl.specmodel : buildCatalog;
    import d8ctl.catalog : toCommand;

    auto cat = buildCatalog(`{"paths": {
      "/s": {"post": {"operationId": "searchThings",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "object", "properties": {
            "page": {"type": "object", "properties": {"totalItems": {"type": "integer"}}},
            "items": {"type": "array", "items": {"type": "object", "properties": {
              "key": {"type": "string"}, "tags": {"type": "array", "items": {"type": "string"}},
              "state": {"type": "string"},
              "spec": {"type": "object", "properties": {"name": {"type": "string"}}}}}}}}}}}}}},
      "/h": {"get": {"operationId": "listHinted",
        "x-cli": {"table": {"columns": ["spec.name", {"path": "key", "header": "ID"}]}},
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "array", "items": {"type": "object", "properties": {
            "key": {"type": "string"},
            "spec": {"type": "object", "properties": {"name": {"type": "string"}}}}}}}}}}}}}}`, null, "x");
    auto s = new Command;
    *s = toCommand(cat.commands[0]);
    auto h = new Command;
    *h = toCommand(cat.commands[1]);
    assert(h.tableColumns == ["spec.name", "key"] && h.tableHeaders == ["", "ID"]);

    // items envelope; default = first scalar item fields (schema order).
    auto env = parseJSON(`{"page":{"totalItems":2},"items":[
        {"key":"1","state":"ACTIVE","spec":{"name":"a"}},
        {"key":"22","state":null,"spec":{"name":"line\nbreak"}}]}`);
    assert(renderTable(env, s, null, 0) == "KEY  STATE\n1    ACTIVE\n22\n", renderTable(env, s, null, 0));
    // --columns: dotted paths, missing cells empty, nested values sanitized.
    assert(renderTable(env, s, ["spec.name", "key"], 0)
        == "SPEC.NAME   KEY\na           1\nline break  22\n", renderTable(env, s, ["spec.name", "key"], 0));
    // Truncated to the terminal width.
    assert(renderTable(env, s, ["spec.name", "key"], 6) == "SPEC.…\na    …\nline …\n",
        renderTable(env, s, ["spec.name", "key"], 6));

    // x-cli.table hint on a top-level array, with a header override.
    auto arr = parseJSON(`[{"key":"k1","spec":{"name":"n1"}}]`);
    assert(renderTable(arr, h, null, 0) == "SPEC.NAME  ID\nn1         k1\n", renderTable(arr, h, null, 0));
    // --columns beats the hint and uses path headers.
    assert(renderTable(arr, h, ["key"], 0) == "KEY\nk1\n");

    // Empty list: header only.
    assert(renderTable(parseJSON(`{"items":[]}`), s, null, 0) == "KEY  STATE\n");

    // No schema: first scalar keys of the first row, a single object as one row.
    assert(renderTable(parseJSON(`{"b":1,"a":"x","o":{}}`), null, null, 0) == "A  B\nx  1\n");
    assert(renderTable(parseJSON(`[1, "two"]`), null, null, 0) == "VALUE\n1\ntwo\n");

    // Column validation against the item schema.
    validateColumns(s, ["key", "spec.name"]);
    import std.exception : assertThrown;

    assertThrown!FieldsException(validateColumns(s, ["nope"]));
    assertThrown!FieldsException(validateColumns(s, ["key.x"]));
    assertThrown!FieldsException(validateColumns(s, ["spec.zzz"]));

    import std.algorithm.iteration : splitter;
    import std.algorithm.searching : canFind;

    // Paths through arrays are rejected; the whole array is a valid column.
    assertThrown!FieldsException(validateColumns(s, ["tags.x"]));
    validateColumns(s, ["tags"]);
    try validateColumns(s, ["nope"]);
    catch (FieldsException e)
        assert(e.msg.canFind("tags") && !e.msg.canFind("tags."), e.msg);

    // Schema target wins: a scalar `items` next to the declared envelope is
    // not a row source for an object response.
    auto objCat = buildCatalog(`{"paths": {"/o": {"get": {"operationId": "getO",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "object", "properties": {"name": {"type": "string"},
            "items": {"type": "array", "items": {"type": "string"}}}}}}}}}}}}`, null, "x");
    auto o = new Command;
    *o = toCommand(objCat.commands[0]);
    assert(renderTable(parseJSON(`{"name":"n","items":["a","b"]}`), o, null, 0) == "NAME\nn\n",
        renderTable(parseJSON(`{"name":"n","items":["a","b"]}`), o, null, 0));

    // Nested-only rows render their actual keys as compact JSON.
    assert(renderTable(parseJSON(`{"detail":{"id":1}}`), null, null, 0) == "DETAIL\n{\"id\":1}\n",
        renderTable(parseJSON(`{"detail":{"id":1}}`), null, null, 0));

    // Display width: wide characters count two columns, combining marks none.
    assert(displayWidth("東京") == 4 && displayWidth("e\u0301") == 1 && displayWidth("ab") == 2);
    assert(renderTable(parseJSON(`[{"a":"東京","b":"x"},{"a":"ab","b":"y"}]`), null, null, 0)
        == "A     B\n東京  x\nab    y\n");
    // Clipping never splits a grapheme and respects wide characters.
    assert(clip("東京都", 4) == "東…" && clip("e\u0301e\u0301e\u0301", 2) == "e\u0301…");
    assert(displayWidth(clip("東京東京", 5)) <= 5);

    // Headers are sanitized like cells.
    assert(renderTable(parseJSON(`[{"a\nb\u001b":"x"}]`), null, null, 0) == "A B\nx\n",
        renderTable(parseJSON(`[{"a\nb\u001b":"x"}]`), null, null, 0));

    // A huge cell is clipped before padding: lines stay within the width.
    import std.array : replicate;

    auto big = parseJSON(`[{"a":"` ~ "x".replicate(100_000) ~ `","b":"y"},{"a":"s","b":"z"}]`);
    auto bt = renderTable(big, null, null, 20);
    assert(bt.length < 200, "padding bounded by the terminal width");
    foreach (line; bt.splitter('\n'))
        assert(displayWidth(line) <= 20);
}

unittest
{
    // #44 review round 5: rows, the synthetic value column, trailing dots,
    // multi envelopes, hint validation, non-JSON media, positional inputs.
    import d8ctl.specmodel : buildCatalog, SpecModelException;
    import d8ctl.catalog : toCommand;
    import d8ctl.dispatch : declaresInput;
    import std.exception : assertThrown;

    // An explicit empty `items` page is zero rows; a mixed array is no rows.
    assert(renderTable(parseJSON(`{"items":[],"page":{"totalItems":0}}`), null, ["key"], 0) == "KEY\n");
    assert(tableRows(parseJSON(`{"items":[{"a":1},2]}`), null).length == 1, "mixed: envelope row");
    assert(tableRows(parseJSON(`{"x":[{"a":1},"s"]}`), null).length == 1);
    // A last row of empty cells keeps its line.
    assert(renderTable(parseJSON(`[{"a":"x"},{"a":null}]`), null, ["a"], 0) == "A\nx\n\n");
    // `value` names a scalar row at the root only.
    assert(tableCell(parseJSON(`"OK"`), "value") == "OK");
    assert(tableCell(parseJSON(`{"status":"OK"}`), "status.value") == "");

    auto cat = buildCatalog(`{"paths": {
      "/t": {"get": {"operationId": "getTopo",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "object", "properties": {"host": {"type": "string"}}}}}}}}},
      "/e": {"post": {"operationId": "evaluate",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "object", "properties": {
            "expression": {"type": "string"}, "result": {"type": "string"},
            "a": {"type": "array", "items": {"type": "object", "properties": {"x": {"type": "string"}}}},
            "b": {"type": "array", "items": {"type": "object", "properties": {"y": {"type": "string"}}}}}}}}}}}},
      "/x/{columns}": {"post": {"operationId": "getXml",
        "parameters": [{"name": "columns", "in": "path", "required": true, "schema": {"type": "string"}}],
        "responses": {"200": {"description": "ok", "content": {"text/xml": {"schema": {"type": "string"}}}}}}},
      "/p": {"get": {"operationId": "getPlain",
        "responses": {"200": {"description": "ok", "content": {"*/*": {"schema": {"type": "string"}}}}}}}}}`,
        null, "x");
    Command[] cs;
    foreach (ref m; cat.commands)
        cs ~= toCommand(m);
    // `host.` is not `host`.
    validateColumns(&cs[0], ["host"]);
    assertThrown!FieldsException(validateColumns(&cs[0], ["host."]));
    // multi: the envelope's scalar fields are table columns; --fields unchanged.
    assert(cs[1].responseTarget == "multi");
    validateColumns(&cs[1], ["expression", "result", "a"]);
    assertThrown!FieldsException(validateColumns(&cs[1], ["nope"]));
    assertThrown!FieldsException(validateFields(&cs[1], ["expression"]));
    // Declared non-JSON media is known up front; a wildcard is not.
    assert(cs[2].nonJsonResponse && !cs[3].nonJsonResponse);
    // A path parameter owns no flag.
    assert(!declaresInput(&cs[2], "columns"));

    // A hint must name row fields when the schema declares them.
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/h": {"get": {"operationId": "listH",
        "x-cli": {"table": {"columns": ["tags.name"]}},
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "array", "items": {"type": "object", "properties": {
            "tags": {"type": "array", "items": {"type": "object", "properties": {"name": {"type": "string"}}}}}}}}}}}}}}}`,
        null, "x"));
}

unittest
{
    // #44 review round 6: open object items, scalar arrays, flags, schema-
    // resolved columns, nullable objects, every 2xx media type.
    import d8ctl.specmodel : buildCatalog;
    import d8ctl.catalog : toCommand;
    import std.exception : assertThrown;

    // Regional-indicator pairs are one two-column flag; a lone one is one.
    assert(displayWidth("\U0001F1E9\U0001F1EA") == 2);
    assert(displayWidth("\U0001F1E9") == 1);
    assert(displayWidth("\U0001F1E9\U0001F1EA\U0001F1EB\U0001F1F7") == 4);

    auto cat = buildCatalog(`{"paths": {
      "/o": {"get": {"operationId": "listOpen",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "object", "properties": {"total": {"type": "integer"},
            "items": {"type": "array", "items": {"type": "object"}}}}}}}}}},
      "/s": {"get": {"operationId": "listNames",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "array", "items": {"type": "string"}}}}}}}},
      "/l": {"get": {"operationId": "listLit",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "array", "items": {"type": "object", "properties": {
            "spec.name": {"type": "string"},
            "spec": {"type": "object", "properties": {"name": {"type": "string"}}},
            "owner": {"anyOf": [{"type": "object", "properties": {"name": {"type": "string"}}},
              {"type": "null"}]}}}}}}}}}},
      "/m": {"post": {"operationId": "mixed",
        "responses": {"200": {"description": "ok", "content": {"text/plain": {"schema": {"type": "string"}}}},
          "201": {"description": "ok", "content": {"application/JSON": {}}}}}},
      "/i": {"post": {"operationId": "image",
        "responses": {"200": {"description": "ok", "content": {"image/*": {"schema": {"type": "string"}}}}}}}}}`,
        null, "x");
    Command[] cs;
    foreach (ref m; cat.commands)
        cs ~= toCommand(m);

    // Object items without named properties are still rows.
    auto open = parseJSON(`{"total":2,"items":[{"k":"a"},{"k":"b"}]}`);
    assert(tableRows(open, &cs[0]).length == 2);
    validateColumns(&cs[0], ["k"]);
    assert(renderTable(open, &cs[0], ["k"], 0) == "K\na\nb\n", renderTable(open, &cs[0], ["k"], 0));

    // A scalar array accepts only the synthetic value column.
    validateColumns(&cs[1], ["value"]);
    assertThrown!FieldsException(validateColumns(&cs[1], ["typo"]));
    assert(renderTable(parseJSON(`["a","b"]`), &cs[1], null, 0) == "VALUE\na\nb\n");

    // A declared literal `spec.name` wins; absent, its cell is empty.
    auto lit = parseJSON(`[{"spec":{"name":"nested"}}]`);
    assert(renderTable(lit, &cs[2], ["spec.name"], 0) == "SPEC.NAME\n\n", renderTable(lit, &cs[2], ["spec.name"], 0));
    // Nullable object: paths through the object branch; null is empty.
    validateColumns(&cs[2], ["owner.name"]);
    assert(renderTable(parseJSON(`[{"owner":null},{"owner":{"name":"o"}}]`), &cs[2], ["owner.name"], 0)
        == "OWNER.NAME\n\no\n");

    // Every 2xx counts; JSON media match case-insensitively; image/* is not JSON.
    assert(!cs[3].nonJsonResponse);
    assert(cs[4].nonJsonResponse);
}

unittest
{
    // #44 review round 7: open arrays keep --fields, self-referencing nullable
    // components load, stream media is rejected for json operations too.
    import d8ctl.specmodel : buildCatalog;
    import d8ctl.catalog : toCommand;

    auto cat = buildCatalog(`{"paths": {
      "/o": {"get": {"operationId": "listOpen",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"type": "object", "properties": {"total": {"type": "integer"},
            "items": {"type": "array", "items": {"type": "object"}}}}}}}}}},
      "/n": {"get": {"operationId": "getNode",
        "responses": {"200": {"description": "ok", "content": {"application/json":
          {"schema": {"$ref": "#/components/schemas/Node"}}}}}}},
      "/s": {"post": {"operationId": "stream",
        "responses": {"200": {"description": "ok", "content": {"application/x-ndjson":
          {"schema": {"type": "object", "properties": {"k": {"type": "string"}}}}}}}}}},
      "components": {"schemas": {"Node": {"anyOf": [{"type": "object", "properties": {
        "name": {"type": "string"}, "next": {"$ref": "#/components/schemas/Node"}}}, {"type": "null"}]}}}}`,
        null, "x");
    Command[] cs;
    foreach (ref m; cat.commands)
        cs ~= toCommand(m);

    // --fields=items keeps only `items`; the table still renders its rows.
    assert(cs[0].responseTarget == "object" && cs[0].tableSelection == "items");
    validateFields(&cs[0], ["items"]);
    auto open = parseJSON(`{"total":2,"items":[{"k":"a"},{"k":"b"}]}`);
    assert(selectFields(open, ["items"], &cs[0]).toString == `{"items":[{"k":"a"},{"k":"b"}]}`,
        selectFields(open, ["items"], &cs[0]).toString);
    assert(tableRows(open, &cs[0]).length == 2);
    validateColumns(&cs[0], ["k"]);

    // The self-referencing nullable component loaded (getNode is listed).
    assert(cs[1].operationId == "getNode");
    // A schema-described ndjson stream is not JSON: no table.
    assert(cs[2].nonJsonResponse);
}
