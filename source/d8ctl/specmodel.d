/**
OpenAPI spec → d8ctl command model.

Holds the CLI rules shared by the build-time catalog generator
(`scripts/generate.d`) and runtime extension loading: operationId → resource
and verb, kebab flag naming, request body → flags, help text, and root-server
detection.

Works from a plain OpenAPI document. A Camunda `spec-metadata.json` sidecar is
optional; when present it supplies the operation list (and the spec hash).
Every failure is an exception (`OpenApiException` or `SpecModelException`),
never a process exit.
*/
module d8ctl.specmodel;

@safe:

import std.algorithm.iteration : map;
import std.algorithm.searching : all, canFind;
import std.array : appender, array, join, replace;
import std.conv : to;
import std.regex : ctRegex, matchFirst, replaceAll;
import std.string : endsWith, indexOf, startsWith, strip, stripRight, toLower, toUpper;
import std.uni : isUpper;

import camunda.openapi;

/// A model error that is not about JSON/OpenAPI structure (e.g. an unsupported server path).
class SpecModelException : OpenApiException
{
    this(string msg, string path = null, string file = __FILE__, size_t line = __LINE__)
    {
        super(msg, path, file, line);
    }
}

/// A top-level JSON body property, exposed as `--name=value`.
struct ModelField
{
    string name;
    /// `string`, `integer`, `number`, `boolean`, or `json`.
    string kind;
    bool required;
    string doc;
    /// Allowed values from the schema's string `enum` (shell completion, help).
    string[] values;
}

/// A path or query parameter, exposed as `--name=value` (d8ctl#39).
struct ModelParam
{
    string name;
    /// `path` or `query`.
    string location;
    /// `string`, `integer`, `number`, `boolean`, or `json`.
    string kind;
    bool required;
    string doc;
    /// Allowed values from the schema's (or array items') string `enum`.
    string[] values;
    /// The schema's scalar `default`, as text; empty when none.
    string defaultValue;
    /// A scalar `example` from the spec (the parameter's, else its schema's
    /// `example` or first `examples` entry), as text; empty when none.
    /// A non-binding hint (d8ctl#46): never validated against.
    string example;
}

/// One shape of a `oneOf`/`anyOf` request body: a label and the top-level
/// fields that shape requires. A body must satisfy at least one.
struct ModelVariant
{
    /// Human label, e.g. `by key` (from the variant schema's name or title).
    string name;
    string[] required;
}

/// A selectable response field: a top-level name of the selection target
/// (see `ModelCommand.responseTarget`), with its own object properties as
/// children (dotted `--fields=a.b` paths, recursing as deep as the schema
/// declares objects).
struct ModelResponseField
{
    string name;
    /// `string`, `integer`, `number`, `boolean`, `array`, `object`, or `json`.
    string kind;
    /// Nested object property fields (one level per `.` in a dotted path).
    ModelResponseField[] children;
}

/// One CLI command derived from one OpenAPI operation.
struct ModelCommand
{
    string operationId;
    string namespace;
    string resource;
    string verb;
    string method;
    string path;
    string summary;
    string addedInVersion;
    /// `json`, `void`, `text`, or `multipart`.
    string kind;
    bool hasBody;
    string[] pathParams;
    string[] requiredQuery;
    string[] optionalQuery;
    ModelField[] bodyFields;
    /// Typed path + query parameters, in spec order (d8ctl#39).
    ModelParam[] params;
    /// `oneOf`/`anyOf` body shapes (d8ctl#36); empty = not a union, or a
    /// union where some shape requires nothing.
    ModelVariant[] variants;
    bool rootServer;
    /// Hidden unless `--operator` (`x-cli.audience: operator`, or `x-mcp`
    /// exclusion with no `x-cli` — the nano-workforce operator default).
    bool operatorOnly;
    /// `x-cli.exclude: true` — the command does not exist at all.
    bool excluded;
    /// Positional argument names from `x-cli.positional`; empty = path order.
    string[] positional;
    /// Explicit command paths from `x-cli.command` + `x-cli.aliases`
    /// (namespace-relative words, as authored). Non-empty = the command is
    /// reached only by these exact word paths, never by resource/verb reordering.
    string[][] paths;
    /// Where `--fields` selection applies (#21): `array` (trim each item),
    /// `items` (trim each item of the one array-of-objects property), `object`
    /// (trim the response itself), `multi` (several arrays of objects: a
    /// `name.field` prefix is required), or empty (no JSON object/array
    /// response — `--fields` is a usage error).
    string responseTarget;
    /// `items` target: the name of the array-of-objects property the
    /// selection trims (the schema declares it, so the projector looks it up
    /// by name rather than guessing the first array in the payload).
    string selection;
    /// Selection-target fields, in declaration order. `items` targets carry
    /// the envelope's top-level fields (the array property's children are the
    /// item fields); `multi` targets carry the array names, each with its
    /// items' fields as children.
    ModelResponseField[] responseFields;
    /// `x-cli.table.columns` (d8ctl#44): dotted item paths for `--output=table`,
    /// and their headers (parallel; an empty header means the path itself).
    /// Empty = the first scalar item fields.
    string[] tableColumns;
    string[] tableHeaders;
    /// `multi` targets (d8ctl#44): the whole envelope's fields, the row
    /// `--output=table` renders (`responseFields` keeps only the arrays,
    /// which `--fields` selects through). Empty for other targets.
    ModelResponseField[] tableFields;
    /// The success response declares only non-JSON media (XML, octet-stream,
    /// plain text): `--output=table` is rejected before any request.
    bool nonJsonResponse;
    /// The envelope's only array of open objects (`items: {type: object}`):
    /// the rows `--output=table` renders, columns from the payload. `--fields`
    /// keeps the `object` target, so it is recorded apart from `selection`.
    string tableSelection;
    /// `x-idempotency-key` (d8ctl#42), resolved against its lookup
    /// operation; `fields` empty = the operation has none.
    ModelIdempotency idempotency;
}

/// The `x-idempotency-key` operation extension (d8ctl#42): the request input
/// holding the key, and the read operation that tells whether a request with
/// that key was applied. The lookup is resolved at build time so the
/// dispatcher needs no second catalog lookup.
struct ModelIdempotency
{
    /// Selectors of the input holding the key, in preference order: a body
    /// field, path or query parameter, or a dotted path into the body
    /// (`dispatch.idempotencyKey`). The first present in a request is used.
    string[] fields;
    /// Per `fields` entry: true when the selector was resolved as a dotted
    /// walk into the body, false when it names a declared input exactly.
    /// The dispatcher honours this binding and never falls back (#64).
    bool[] nested;
    /// operationId of the lookup.
    string lookup;
    /// The lookup parameter the key binds to.
    string lookupParam;
    string lookupMethod;
    string lookupPath;
    /// Whether `lookupParam` is a path parameter (else a query parameter).
    bool lookupParamInPath;
    /// `json`, `void` or `text`.
    string lookupKind;
    bool lookupRootServer;
}

/// The command model of a whole spec.
struct Catalog
{
    ModelCommand[] commands;
    /// `specHash` from metadata; empty without metadata.
    string specHash;
}

/// Verbs recognised at the start of an operationId, longest first.
immutable string[] VERBS = sortedVerbs();

/// Body properties that would collide with built-in switches.
immutable string[] RESERVED_FLAGS = ["help", "version", "dry-run", "order", "body", "h", "fields"];

/// True when `--<name>` is consumed by the CLI itself (help, profile, header, `--camunda-*`).
bool isReservedFlag(string name)
{
    import std.algorithm.searching : canFind;

    foreach (n; [name, kebab(name)])
        if (RESERVED_FLAGS.canFind(n) || n == "profile" || n == "header" || n.startsWith("camunda-"))
            return true;
    return false;
}

private string[] sortedVerbs() pure
{
    import std.algorithm.mutation : SwapStrategy;
    import std.algorithm.sorting : sort;

    auto v = [
        "search", "create", "update", "delete", "cancel", "trigger", "assign",
        "unassign", "complete", "fail", "throw", "activate", "pin", "reset",
        "take", "list", "resume", "suspend", "migrate", "modify", "resolve",
        "publish", "correlate", "evaluate", "deploy", "get", "broadcast",
        "pause", "restore", "change", "sync",
    ];
    v.sort!((a, b) => a.length > b.length, SwapStrategy.stable);
    return v;
}

/// `camelCase/stuff` → `camel-case-stuff`.
string kebab(string s)
{
    s = s.replaceAll(ctRegex!`([a-z0-9])([A-Z])`, "$1-$2");
    s = s.replaceAll(ctRegex!`[^a-zA-Z0-9]+`, "-");
    while (s.startsWith("-"))
        s = s[1 .. $];
    while (s.endsWith("-"))
        s = s[0 .. $ - 1];
    return s.toLower;
}

/// operationId → (verb, resource), e.g. `searchProcessInstances` → (`search`, `ProcessInstances`).
string[2] splitOp(string oid)
{
    foreach (v; VERBS)
    {
        if (oid == v)
            return [v, oid];
        if (oid.startsWith(v) && oid.length > v.length && isUpper(oid[v.length]))
            return [v, oid[v.length .. $]];
    }
    auto m = oid.matchFirst(ctRegex!`^([a-z]+)(.*)$`);
    if (!m.empty)
        return [m[1], m[2].length ? m[2] : oid];
    return [oid, oid];
}

/// `text` with HTML tags removed and whitespace collapsed: the full
/// description, kept in the model so `--help --json` can carry it whole (#23).
string cleanDoc(string text)
{
    text = text.replaceAll(ctRegex!`<[^>]+>`, "");
    return text.replaceAll(ctRegex!`\s+`, " ").strip;
}

/// Index of the period that ends the first sentence of `t` (a `.` followed
/// by whitespace or the end), or -1. Common abbreviations such as "e.g." and
/// "i.e." do not end a sentence (#23).
ptrdiff_t sentenceEnd(const(dchar)[] t)
{
    import std.uni : isAlpha, isWhite, toLower;

    static immutable dstring[] abbrevs = ["e.g", "i.e", "etc", "vs", "cf", "approx"];
    foreach (i, ch; t)
    {
        if (ch != '.' || (i + 1 < t.length && !isWhite(t[i + 1])))
            continue;
        bool abbrev;
        foreach (a; abbrevs)
            if (i >= a.length && toLower(t[i - a.length .. i]) == a
                && (i == a.length || !isAlpha(t[i - a.length - 1])))
            {
                abbrev = true;
                break;
            }
        if (!abbrev)
            return i;
    }
    return -1;
}

/// First sentence of `text` (HTML tags removed, whitespace collapsed), at most `limit` characters.
string firstSentence(string text, size_t limit = 96)
{
    import std.utf : toUTF8, toUTF32;

    text = cleanDoc(text);
    if (!text.length)
        return "";
    dstring t = text.toUTF32;
    const cut = sentenceEnd(t);
    if (cut >= 0 && cut < limit)
        t = t[0 .. cut + 1];
    else if (t.length > limit)
        t = t[0 .. limit - 1].stripRight ~ "…"d;
    return t.toUTF8;
}

private enum maxSchemaDepth = 200;
/// Cap on response fields expanded per operation (#21): a compact spec whose
/// properties fan out to the next component expands exponentially otherwise.
private enum maxResponseFields = 20_000;

/// Best-effort JSON type of a (possibly `$ref` / `allOf`) schema.
private string unwrapType(Spec spec, J schema, ref bool[string] seen, size_t depth = 0)
{
    if (schema is null || !schema.isObj || !truthy(schema))
        return null;
    if (depth > maxSchemaDepth)
        throw new OpenApiLimitException("schema type resolution too deep");
    if (schema.has("$ref"))
    {
        const name = spec.refName(schema);
        if (!name.length || name in seen)
            return null;
        seen[name] = true;
        return unwrapType(spec, spec.schemas.get(name), seen, depth + 1);
    }
    if (auto t = schema.get("type"))
        if (truthy(t))
            return t.isStr ? t.text : null; // 3.1 type unions (arrays) → json
    if (truthy(schema.get("enum")))
        return "string";
    if (truthy(schema.get("oneOf")) || truthy(schema.get("anyOf")))
        return null;
    foreach (part; itemsOf(schema.get("allOf")))
        if (auto got = unwrapType(spec, part, seen, depth + 1))
            return got;
    return null;
}

/// String `enum` values of a (possibly `$ref` / `allOf`) schema; empty when
/// none. Capped at 256 values so a hostile spec cannot bloat the catalog.
private string[] enumValues(Spec spec, J schema, ref bool[string] seen, size_t depth = 0)
{
    if (schema is null || !schema.isObj || !truthy(schema))
        return null;
    if (depth > maxSchemaDepth)
        throw new OpenApiLimitException("schema enum resolution too deep");
    if (schema.has("$ref"))
    {
        const name = spec.refName(schema);
        if (!name.length || name in seen)
            return null;
        seen[name] = true;
        return enumValues(spec, spec.schemas.get(name), seen, depth + 1);
    }
    string[] out_;
    foreach (v; itemsOf(schema.get("enum")))
        if (v !is null && v.isStr && out_.length < 256)
            out_ ~= v.text;
    if (out_.length)
        return out_;
    foreach (part; itemsOf(schema.get("allOf")))
        if (auto got = enumValues(spec, part, seen, depth + 1))
            return got;
    return null;
}

/// Flag kind of a body property.
string classifyProp(Spec spec, J prop)
{
    bool[string] seen;
    const t = unwrapType(spec, prop, seen);
    switch (t)
    {
    case "string", "integer", "number", "boolean":
        return t;
    default:
        return "json";
    }
}

/// Text of a scalar JSON value (a schema `default`); empty for anything else.
private string scalarText(J v)
{
    if (v is null)
        return "";
    final switch (v.kind)
    {
    case Kind.bool_:
        return v.boolean ? "true" : "false";
    case Kind.number, Kind.string_:
        return v.text;
    case Kind.null_, Kind.array, Kind.object:
        return "";
    }
}

/// A scalar keyword (`default`, or `example` with `examples[0]` as its
/// fallback) of a schema, looked up through `$ref` and `allOf` (cycle- and
/// depth-bounded). The outermost schema wins, so a sibling next to a `$ref`
/// (OpenAPI 3.1) overrides the referenced component. Empty when none.
private string schemaScalar(Spec spec, J schema, string key, ref bool[string] seen, size_t depth = 0)
{
    if (schema is null || !schema.isObj || !truthy(schema))
        return "";
    if (depth > maxSchemaDepth)
        throw new OpenApiLimitException("schema " ~ key ~ " resolution too deep");
    auto own = scalarText(schema.get(key));
    if (!own.length && key == "example")
        foreach (e; itemsOf(schema.get("examples")))
        {
            own = scalarText(e);
            break;
        }
    if (own.length)
        return own;
    if (schema.has("$ref"))
    {
        const name = spec.refName(schema);
        if (name.length && name !in seen)
        {
            seen[name] = true;
            const viaRef = schemaScalar(spec, spec.schemas.get(name), key, seen, depth + 1);
            if (viaRef.length)
                return viaRef;
        }
    }
    foreach (part; itemsOf(schema.get("allOf")))
    {
        const got = schemaScalar(spec, part, key, seen, depth + 1);
        if (got.length)
            return got;
    }
    return "";
}

/// The typed form of a resolved OpenAPI parameter object (d8ctl#39). An
/// array parameter takes its allowed values from its items.
private ModelParam paramOf(Spec spec, J p, string location)
{
    ModelParam m;
    m.name = p.get("name").orS("");
    m.location = location;
    m.required = location == "path" || truthy(p.get("required"));
    m.doc = cleanDoc(p.get("description").orS(""));
    m.example = scalarText(p.get("example"));
    auto sch = p.get("schema");
    if (sch is null || !sch.isObj)
    {
        m.kind = "string";
        return m;
    }
    m.kind = classifyProp(spec, sch);
    bool[string] seen;
    m.values = enumValues(spec, sch, seen);
    if (!m.values.length)
    {
        bool[string] seenItems;
        m.values = enumValues(spec, sch.get("items"), seenItems);
    }
    bool[string] seenDefault;
    m.defaultValue = schemaScalar(spec, sch, "default", seenDefault);
    if (!m.example.length)
    {
        bool[string] seenExample;
        m.example = schemaScalar(spec, sch, "example", seenExample);
    }
    return m;
}

/// Typed parameters of a raw operation, path-level parameters first (an
/// operation-level one of the same name and location overrides it).
private ModelParam[] paramsOf(Spec spec, J pathItem, J op, string where)
{
    ModelParam[] out_;
    foreach (src; [pathItem, op])
        foreach (i, p; itemsOf(src is null ? null : src.get("parameters")))
        {
            auto r = resolveComponent(spec, p, "parameters", where ~ "/parameters/" ~ i.to!string);
            const loc = r.get("in").orS("");
            if (loc != "path" && loc != "query")
                continue;
            auto m = paramOf(spec, r, loc);
            if (!m.name.length)
                continue;
            bool replaced;
            foreach (ref e; out_)
                if (e.name == m.name && e.location == loc)
                {
                    e = m;
                    replaced = true;
                }
            if (!replaced)
                out_ ~= m;
        }
    return out_;
}

private struct Flat
{
    bool isUnion;
    /// The first flattened union's shapes (see ModelVariant).
    ModelVariant[] variants;
    string[] names;
    J[string] props;
    bool[string] required;

    void put(string k, J v)
    {
        if (k !in props)
            names ~= k;
        props[k] = v;
    }
}

/// A `oneOf`/`anyOf` of object variants as flags: every variant's
/// properties (the first declaration wins), required only when every variant
/// requires it. The server still validates which combination is sent.
/// `isUnion` (give up: `--body` only) when a variant is not an object with
/// properties. Each variant gets its own copy of `seen`, so variants sharing
/// a base schema both count it.
private Flat flattenUnion(Spec spec, J schema, ref bool[string] seen, size_t depth)
{
    Flat out_;
    J[] variants = itemsOf(schema.get("oneOf")).dup ~ itemsOf(schema.get("anyOf"));
    bool[string] req;
    string[] labels;
    ModelVariant[] shapes;
    bool anyEmpty;
    foreach (i, v; variants)
    {
        auto own = seen.dup;
        Flat f;
        string label = v.isObj ? v.get("title").orS("") : "";
        if (v.isObj && v.has("$ref"))
        {
            const r = spec.refName(v);
            if (!label.length)
                label = r;
            f = r.length ? flattenSchema(spec, r, spec.schemas.get(r), own, depth + 1) : Flat.init;
        }
        else
            f = flattenSchema(spec, null, v, own, depth + 1);
        if (f.isUnion || !f.names.length)
        {
            out_.isUnion = true;
            return out_;
        }
        foreach (pn; f.names)
            if (pn !in out_.props)
                out_.put(pn, f.props[pn]);
        string[] need;
        foreach (pn; f.names) // declaration order
            if (pn in f.required)
                need ~= pn;
        if (!need.length)
            anyEmpty = true;
        labels ~= label;
        shapes ~= ModelVariant(null, need);
        if (i == 0)
        {
            foreach (k; f.required.byKey)
                req[k] = true;
        }
        else
            foreach (k; req.keys)
                if (k !in f.required)
                    req.remove(k);
    }
    out_.required = req;
    if (!anyEmpty && shapes.length > 1)
    {
        // Untitled inline shapes: name them by the fields only they require.
        foreach (i, ref l; labels)
            if (!l.length)
            {
                string[] own;
                foreach (n; shapes[i].required)
                    if (!shapes.all!(o => o.required.canFind(n)))
                        own ~= n;
                if (own.length)
                    l = "by " ~ own.join(" + ");
            }
        auto names = variantLabels(labels);
        foreach (i, ref sh; shapes)
            sh.name = names[i];
        out_.variants = shapes;
    }
    return out_;
}

/// Readable labels for union shapes: names or titles lose their shared
/// leading words and become lower-case words. The last shared word stays when
/// a remainder would be a single word (`…ByKey`, `…ById` → `by key`, `by id`;
/// `AuthorizationIdBasedRequest` → `id based request`). Missing → `shape N`.
private string[] variantLabels(const string[] raw)
{
    import std.conv : to;
    import std.string : split, strip;
    import std.uni : isUpper, toLower;

    // Each label as words: titles split on spaces, schema names on capitals.
    string[][] words;
    foreach (r; raw)
    {
        string[] ws;
        if (r.indexOf(' ') >= 0)
            ws = r.strip.split(" ");
        else
        {
            string w;
            foreach (j, ch; r)
            {
                if (j && isUpper(ch) && !isUpper(r[j - 1]) && w.length)
                {
                    ws ~= w;
                    w = null;
                }
                w ~= ch;
            }
            if (w.length)
                ws ~= w;
        }
        string[] lower;
        foreach (w; ws)
            if (w.length)
                lower ~= w.toLower.to!string;
        words ~= lower;
    }
    size_t common;
    if (raw.length > 1 && words.all!(w => w.length))
    {
        common = words[0].length;
        foreach (w; words[1 .. $])
        {
            size_t k;
            while (k < common && k < w.length && w[k] == words[0][k])
                k++;
            common = k;
        }
        foreach (w; words)
            if (common >= w.length)
                common = common ? w.length - 1 : 0;
        foreach (w; words)
            if (common && w.length - common == 1)
            {
                common--;
                break;
            }
    }
    string[] out_;
    foreach (i, w; words)
        out_ ~= w.length ? w[common .. $].join(" ") : "shape " ~ (i + 1).to!string;
    return out_;
}

unittest
{
    assert(variantLabels(["ProcessInstanceCreationInstructionByKey",
            "ProcessInstanceCreationInstructionById",
            "ProcessInstanceCreationInstructionByVersionTag"]) == ["by key", "by id", "by version tag"]);
    assert(variantLabels(["Cat", ""]) == ["cat", "shape 2"]);
    assert(variantLabels(["Pet by name", "Pet by tag"]) == ["by name", "by tag"]);
    assert(variantLabels(["Id based request", "Property based request"])
        == ["id based request", "property based request"]);
    assert(variantLabels(["AuthorizationIdBasedRequest", "AuthorizationPropertyBasedRequest"])
        == ["id based request", "property based request"]);
}

/// Merge `from` into `into`; false (stop: `--body` only) when `from` is an
/// unusable oneOf/anyOf.
private bool mergeFlat(ref Flat into, Flat from)
{
    if (from.isUnion)
    {
        into = from;
        return false;
    }
    foreach (pn; from.names)
        into.put(pn, from.props[pn]);
    foreach (rn; from.required.byKey)
        into.required[rn] = true;
    // A second union in one body: checking only the first is still sound.
    if (!into.variants.length)
        into.variants = from.variants;
    return true;
}

/// Top-level properties after unfolding `allOf` and object `oneOf`/`anyOf`
/// (see flattenUnion); `isUnion` when a oneOf/anyOf cannot be flattened.
private Flat flattenSchema(Spec spec, string name, J schema, ref bool[string] seen, size_t depth = 0)
{
    Flat out_;
    if (depth > maxSchemaDepth)
        throw new OpenApiLimitException("schema flattening too deep");
    if (name !is null)
    {
        if (name in seen)
            return out_;
        seen[name] = true;
    }
    if (schema is null || !schema.isObj || !truthy(schema))
        return out_;
    J[] parts = itemsOf(schema.get("allOf")).dup ~ schema;
    foreach (part; parts)
    {
        if (part.has("$ref"))
        {
            const r = spec.refName(part);
            auto nested = r.length ? flattenSchema(spec, r, spec.schemas.get(r), seen, depth + 1) : Flat.init;
            if (!mergeFlat(out_, nested))
                return out_;
            // OpenAPI 3.1: sibling keywords next to `$ref` still apply.
        }
        if (truthy(part.get("oneOf")) || truthy(part.get("anyOf")))
            if (!mergeFlat(out_, flattenUnion(spec, part, seen, depth)))
                return out_;
        if (part !is schema && truthy(part.get("allOf")))
        {
            if (!mergeFlat(out_, flattenSchema(spec, null, part, seen, depth + 1)))
                return out_;
            continue;
        }
        auto props = part.get("properties");
        foreach (pn; keysOf(props))
            out_.put(pn, props.fields[pn]);
        foreach (r; itemsOf(part.get("required")))
            if (r.isStr)
                out_.required[r.text] = true;
    }
    return out_;
}

/// Operation fields the model needs, from metadata or from `paths`.
private struct OpInfo
{
    string operationId;
    string method;
    string path;
    string summary;
    string[] pathParams;
    string[] requiredQuery;
    string[] optionalQuery;
    ModelParam[] params;
    long successStatus = 200;
    bool hasResponseSchema;
    /// `components/schemas` name of the 2xx JSON response, when it is one.
    string responseRef;
    /// The 2xx JSON response schema itself, when not a bare `$ref`.
    J responseSchema;
    string[] requestBodyContentTypes;
    bool hasRequestBody;
    string bodyRef;
    J bodySchema;
    J vendorExtensions;
}

/// The JSON schema of a response object, or null when it has none (no JSON
/// media type, or an empty/false schema). The one null check for both
/// response readers, so the type-aware SD022 sees the guard.
private J responseSchemaOf(J resp)
{
    auto media = jsonContent(resp.get("content"));
    if (media is null)
        return null;
    auto sch = media.get("schema");
    return truthy(sch) ? sch : null;
}

private bool isMultipart(const string[] ctypes)
{
    foreach (c; ctypes)
        if (c.indexOf("multipart") >= 0)
            return true;
    return false;
}

private string kindOf(ref OpInfo op)
{
    if (isMultipart(op.requestBodyContentTypes))
        return "multipart";
    if (op.successStatus == 204)
        return "void";
    if (!op.hasResponseSchema)
        return "text";
    return "json";
}

/// `arrayFields` names the fields whose schema accepts a JSON array: a field's
/// `json` kind covers objects and unions too.
private ModelField[] bodyFieldsOf(Spec spec, ref OpInfo op, out ModelVariant[] variants,
    out string[] arrayFields)
{
    import std.algorithm.searching : canFind;

    if (!op.hasRequestBody || isMultipart(op.requestBodyContentTypes))
        return null;
    bool[string] seen;
    Flat flat;
    if (op.bodyRef.length)
        flat = flattenSchema(spec, op.bodyRef, spec.schemas.get(op.bodyRef), seen);
    else if (op.bodySchema !is null)
        flat = flattenSchema(spec, null, op.bodySchema, seen);
    if (flat.isUnion)
        return null;
    variants = flat.variants;
    ModelField[] fields;
    foreach (n; flat.names)
    {
        if (isReservedFlag(n))
            continue;
        auto p = flat.props[n];
        bool[string] seenEnum;
        fields ~= ModelField(n, classifyProp(spec, p), (n in flat.required) !is null,
            cleanDoc(p.get("description").orS("")), enumValues(spec, p, seenEnum));
        if (acceptsArray(spec, p, null))
        {
            arrayFields ~= n;
            // A field that accepts an array takes its value as JSON, even
            // when the schema's shape (an untyped enum of arrays, say) would
            // classify it as a scalar (d8ctl#69).
            fields[$ - 1].kind = "json";
            fields[$ - 1].values = null;
        }
    }
    return fields;
}

// ---- Response field selection (`--fields`, #21) ----

/// The property names of an object schema (one level), after unfolding
/// `$ref`/`allOf`/object `oneOf`/`anyOf`. Empty for non-objects and
/// unflattenable unions.
private string[] propNames(Spec spec, J schema, bool[string] seen, size_t depth = 0)
{
    if (schema is null || !schema.isObj || !truthy(schema))
        return null;
    if (depth > maxSchemaDepth)
        throw new OpenApiLimitException("schema property listing too deep");
    if (schema.has("$ref"))
    {
        const name = spec.refName(schema);
        if (!name.length || name in seen)
            return null;
        seen[name] = true;
        return propNames(spec, spec.schemas.get(name), seen, depth + 1);
    }
    string[] out_;
    foreach (part; itemsOf(schema.get("allOf")))
        foreach (n; propNames(spec, part, seen, depth + 1))
        {
            import std.algorithm.searching : canFind;

            if (!out_.canFind(n))
                out_ ~= n;
        }
    if (truthy(schema.get("oneOf")) || truthy(schema.get("anyOf")))
    {
        auto own = seen.dup;
        auto flat = flattenUnion(spec, schema, own, depth);
        if (!flat.isUnion)
            foreach (n; flat.names)
            {
                import std.algorithm.searching : canFind;

                if (!out_.canFind(n))
                    out_ ~= n;
            }
    }
    auto props = schema.get("properties");
    foreach (k; keysOf(props))
    {
        import std.algorithm.searching : canFind;

        if (!out_.canFind(k))
            out_ ~= k;
    }
    return out_;
}

/// The `items` schema of an array schema (through `$ref`/`allOf` and array
/// `oneOf`/`anyOf` variants), or null.
private J arrayItems(Spec spec, J schema, bool[string] seen, size_t depth = 0)
{
    if (schema is null || !schema.isObj || !truthy(schema))
        return null;
    if (depth > maxSchemaDepth)
        throw new OpenApiLimitException("array items resolution too deep");
    if (schema.has("$ref"))
    {
        const name = spec.refName(schema);
        if (!name.length || name in seen)
            return null;
        seen[name] = true;
        return arrayItems(spec, spec.schemas.get(name), seen, depth + 1);
    }
    if (auto it = schema.get("items"))
        if (truthy(it) && it.isObj)
            return it;
    foreach (part; itemsOf(schema.get("allOf")))
        if (auto got = arrayItems(spec, part, seen, depth + 1))
            return got;
    foreach (v; itemsOf(schema.get("oneOf")).dup ~ itemsOf(schema.get("anyOf")))
        if (auto got = arrayItems(spec, v, seen, depth + 1))
            return got;
    return null;
}

/// True when the schema declares that it accepts a JSON array: `type: array`
/// (or a 3.1 type list containing it), or untyped with `items`, directly or
/// through `$ref`/`allOf`/`oneOf`/`anyOf`. An explicit other type wins over
/// `items`; an unconstrained schema declares nothing, so it is false.
private bool acceptsArray(Spec spec, J schema, bool[string] seen, size_t depth = 0)
{
    if (schema is null || !schema.isObj || !truthy(schema))
        return false;
    if (depth > maxSchemaDepth)
        throw new OpenApiLimitException("array check too deep");
    if (auto t = schema.get("type"))
        if (truthy(t))
        {
            if (t.isStr)
                return t.text == "array";
            foreach (v; itemsOf(t))
                if (v.orS("") == "array")
                    return true;
            return false;
        }
    if (auto it = schema.get("items"))
        if (it.isObj)
            return true;
    if (schema.has("$ref"))
    {
        const name = spec.refName(schema);
        if (name.length && name !in seen)
        {
            seen[name] = true;
            if (acceptsArray(spec, spec.schemas.get(name), seen, depth + 1))
                return true;
        }
    }
    foreach (part; itemsOf(schema.get("allOf")).dup ~ itemsOf(schema.get("oneOf"))
        ~ itemsOf(schema.get("anyOf")))
        if (acceptsArray(spec, part, seen, depth + 1))
            return true;
    return false;
}

/// True when the schema is (through `$ref`/`allOf`/object `oneOf`/`anyOf`)
/// an object with properties.
private bool isObjectWithProps(Spec spec, J schema, bool[string] seen, size_t depth = 0)
{
    if (schema is null || !schema.isObj || !truthy(schema))
        return false;
    if (depth > maxSchemaDepth)
        throw new OpenApiLimitException("object check too deep");
    if (schema.has("$ref"))
    {
        const name = spec.refName(schema);
        if (!name.length || name in seen)
            return false;
        seen[name] = true;
        return isObjectWithProps(spec, spec.schemas.get(name), seen, depth + 1);
    }
    if (truthy(schema.get("properties")))
        return true;
    foreach (part; itemsOf(schema.get("allOf")))
        if (isObjectWithProps(spec, part, seen, depth + 1))
            return true;
    if (truthy(schema.get("oneOf")) || truthy(schema.get("anyOf")))
    {
        auto own = seen.dup;
        if (!flattenUnion(spec, schema, own, depth).isUnion)
            return true;
    }
    return false;
}

/// The one non-null variant of a `oneOf`/`anyOf` whose other variants are
/// all `{type: null}` (a nullable property), else null.
private J nullableBranch(Spec spec, J prop)
{
    if (prop is null || !prop.isObj)
        return null;
    if (prop.has("$ref") && prop.fields.length == 1)
    {
        const n = spec.refName(prop);
        prop = n.length ? spec.schemas.get(n) : null;
        if (prop is null || !prop.isObj)
            return null;
    }
    J[] variants = itemsOf(prop.get("oneOf")).dup ~ itemsOf(prop.get("anyOf"));
    if (variants.length < 2)
        return null;
    J only;
    foreach (v; variants)
    {
        if (v.isObj && v.fields.length == 1 && v.get("type") !is null && v.get("type").orS("") == "null")
            continue;
        if (only !is null)
            return null;
        only = v;
    }
    return only;
}

/// One flattened property as a selectable response field. Object properties
/// recurse, so a dotted path can go as deep as the schema declares objects;
/// arrays of objects carry their item fields as children.
private ModelResponseField responseFieldOf(Spec spec, string name, J prop, bool[string] seen,
    ref size_t work, size_t depth = 0)
{
    if (++work > maxResponseFields)
        throw new OpenApiLimitException("response schema expands to too many fields");
    if (depth > maxSchemaDepth)
        throw new OpenApiLimitException("response field nesting too deep");
    // A nullable object (`anyOf: [object, {type: null}]`) selects like the
    // object: a null value renders as an empty cell.
    if (auto branch = nullableBranch(spec, prop))
    {
        // A `$ref` to a nullable component is expanded here, so record the
        // component on this branch: a self-reference stays a leaf.
        if (prop.has("$ref") && prop.fields.length == 1)
        {
            const comp = spec.refName(prop);
            if (comp.length)
            {
                if (comp in seen)
                    return ModelResponseField(name, "object");
                seen = seen.dup;
                seen[comp] = true;
            }
        }
        work--;
        return responseFieldOf(spec, name, branch, seen, work, depth + 1);
    }
    ModelResponseField f;
    f.name = name;
    f.kind = classifyProp(spec, prop);
    if (f.kind == "json")
    {
        // classifyProp only knows scalars; label arrays and objects.
        bool[string] own;
        const t = unwrapType(spec, prop, own);
        if (t == "array")
            f.kind = "array";
        else if (t == "object")
            f.kind = "object";
        else
        {
            bool[string] objSeen;
            if (isObjectWithProps(spec, prop, objSeen))
                f.kind = "object";
        }
    }
    if (f.kind == "object")
        f.children = objectFields(spec, prop, seen.dup, work, depth + 1);
    else if (f.kind == "array")
    {
        auto items = arrayItems(spec, prop, seen.dup);
        if (items !is null && isObjectWithProps(spec, items, seen.dup))
            f.children = objectFields(spec, items, seen.dup, work, depth + 1);
    }
    return f;
}

/// The selectable fields of an object schema, in declaration order.
private ModelResponseField[] objectFields(Spec spec, J schema, bool[string] seen, ref size_t work,
    size_t depth = 0)
{
    ModelResponseField[] out_;
    if (schema is null || !schema.isObj || !truthy(schema))
        return out_;
    if (depth > maxSchemaDepth)
        throw new OpenApiLimitException("response field listing too deep");
    if (schema.has("$ref"))
    {
        const name = spec.refName(schema);
        if (!name.length || name in seen)
            return out_;
        seen[name] = true;
        return objectFields(spec, spec.schemas.get(name), seen, work, depth + 1);
    }
    foreach (part; itemsOf(schema.get("allOf")))
        foreach (f; objectFields(spec, part, seen, work, depth + 1))
        {
            import std.algorithm.searching : canFind;

            if (!out_.map!(x => x.name).canFind(f.name))
                out_ ~= f;
        }
    if (truthy(schema.get("oneOf")) || truthy(schema.get("anyOf")))
    {
        auto own = seen.dup;
        auto flat = flattenUnion(spec, schema, own, depth);
        if (!flat.isUnion)
            foreach (n; flat.names)
            {
                import std.algorithm.searching : canFind;

                if (!out_.map!(x => x.name).canFind(n))
                    out_ ~= responseFieldOf(spec, n, flat.props[n], seen, work, depth + 1);
            }
    }
    auto props = schema.get("properties");
    foreach (k; keysOf(props))
    {
        import std.algorithm.searching : canFind;

        if (!out_.map!(x => x.name).canFind(k))
            out_ ~= responseFieldOf(spec, k, props.fields[k], seen, work, depth + 1);
    }
    return out_;
}

/// Derive the `--fields` selection target and its fields from the 2xx JSON
/// response schema (#21): an array trims each item; an object with exactly
/// one array-of-objects property (Camunda `items`, nwf `prs`, …) trims that
/// array's items and keeps the other top-level fields; several such arrays
/// require a `name.field` prefix (`multi`); anything else trims the object.
///
/// The envelope is flattened with the request-body traversal, so a `$ref`
/// with sibling keywords (OpenAPI 3.1) and object-only unions contribute
/// their fields too; type inspection never consumes the visited set the
/// property enumeration needs.
private void responseModel(Spec spec, ref OpInfo op, out string target, out string selection,
    out ModelResponseField[] fields, out ModelResponseField[] envelope, out string tableSelection)
{
    envelope = null;
    tableSelection = null;
    target = null;
    selection = null;
    fields = null;
    size_t work;
    if (!op.hasResponseSchema || op.successStatus == 204)
        return;
    J schema;
    if (op.responseRef.length)
    {
        schema = spec.schemas.get(op.responseRef);
        if (schema is null)
            throw new OpenApiException("$ref to missing schema component: #/components/schemas/"
                ~ pointerEscape(op.responseRef));
    }
    else
        schema = op.responseSchema;
    bool[string] typeSeen;
    const t = unwrapType(spec, schema, typeSeen);
    if (t == "array")
    {
        auto items = arrayItems(spec, schema, null);
        if (!propNames(spec, items, null))
        {
            // An array of scalars: nothing for --fields to select, but its
            // table rows are known to be the synthetic `value` column.
            const ik = classifyProp(spec, items);
            if (items !is null && (ik == "string" || ik == "integer" || ik == "number" || ik == "boolean"))
                envelope = [ModelResponseField("value", ik)];
            return;
        }
        target = "array";
        fields = objectFields(spec, items, null, work);
        return;
    }
    // Object (or unknown) shape: flatten the envelope's properties.
    bool[string] envSeen;
    auto flat = flattenSchema(spec, op.responseRef.length ? op.responseRef : null, schema, envSeen);
    if (flat.isUnion || !flat.names.length)
        return; // scalar, opaque JSON, or an unflattenable oneOf/anyOf: usage error
    // The array-of-objects properties (Camunda `items`; nwf `prs`, …). The
    // property declaration comes from the flattened envelope, so arrays
    // declared inside a oneOf/anyOf variant are found too.
    ModelResponseField[] arrays;
    // Each envelope property is expanded once (against maxResponseFields)
    // and reused for every target below.
    ModelResponseField[] all;
    ModelResponseField[] openArrays;
    foreach (n; flat.names)
    {
        auto prop = flat.props[n];
        auto f = responseFieldOf(spec, n, prop, null, work);
        all ~= f;
        if (f.kind != "array")
        {
            // classifyProp reports a oneOf/anyOf as `json`; an array variant
            // still makes it a selection target.
            if (arrayItems(spec, prop, null) !is null)
            {
                f.kind = "array";
                auto items = arrayItems(spec, prop, null);
                if (items !is null && isObjectWithProps(spec, items, null))
                    f.children = objectFields(spec, items, null, work);
            }
        }
        all[$ - 1] = f;
        auto items = arrayItems(spec, prop, null);
        if (f.kind == "array" && items !is null && !f.children.length)
        {
            // Object items without named properties (`items: {type: object}`)
            // are still table rows; their columns come from the payload.
            bool[string] own;
            if (unwrapType(spec, items, own) == "object" && !isObjectWithProps(spec, items, null))
                openArrays ~= f;
        }
        if (f.kind != "array" || !f.children.length)
            continue;
        if (items is null || !isObjectWithProps(spec, items, null))
            continue;
        arrays ~= f;
    }
    if (!arrays.length && openArrays.length == 1)
    {
        // Table rows only: --fields keeps the plain `object` target.
        tableSelection = openArrays[0].name;
        target = "object";
        fields = all;
        return;
    }
    if (arrays.length == 1)
    {
        // The envelope's fields stay selectable next to the array's item
        // fields: `page.totalItems` validates against the `page` schema, and
        // `items.a` reaches an item field through the array's name.
        target = "items";
        selection = arrays[0].name;
        foreach (i, n; flat.names)
            fields ~= n == selection ? arrays[0] : all[i];
        return;
    }
    if (arrays.length > 1)
    {
        target = "multi";
        fields = arrays;
        // `all` already holds every expanded envelope field (arrays included)
        // in declaration order: no per-array rescan.
        envelope = all;
        return;
    }
    target = "object";
    fields = all;
}

/// The (possibly `$ref`/`allOf`/object-union-nested) declaration of property
/// `name`.
private J findProp(Spec spec, J schema, string name, bool[string] seen, size_t depth = 0)
{
    if (schema is null || !schema.isObj || !truthy(schema))
        return null;
    if (depth > maxSchemaDepth)
        throw new OpenApiLimitException("property lookup too deep");
    if (schema.has("$ref"))
    {
        const n = spec.refName(schema);
        if (!n.length || n in seen)
            return null;
        seen[n] = true;
        return findProp(spec, spec.schemas.get(n), name, seen, depth + 1);
    }
    if (auto props = schema.get("properties"))
        if (auto p = props.get(name))
            return p;
    foreach (part; itemsOf(schema.get("allOf")))
        if (auto p = findProp(spec, part, name, seen, depth + 1))
            return p;
    if (truthy(schema.get("oneOf")) || truthy(schema.get("anyOf")))
        foreach (v; itemsOf(schema.get("oneOf")).dup ~ itemsOf(schema.get("anyOf")))
            if (auto p = findProp(spec, v, name, seen, depth + 1))
                return p;
    return null;
}

/// Path part of the first server URL (`{schema}://{host}:{port}/v2` → `/v2`); null without servers.
private string serverPath(J servers)
{
    auto list = itemsOf(servers);
    if (!list.length)
        return null;
    string rest = list[0].get("url").orS("");
    // Server variables take their declared defaults (as resolveBaseUrl does).
    if (auto vars = list[0].get("variables"))
        foreach (k; keysOf(vars))
            rest = rest.replace("{" ~ k ~ "}", vars.get(k).get("default").orS(""));
    const sep = rest.indexOf("://");
    string p;
    if (sep >= 0)
    {
        rest = rest[sep + 3 .. $];
        const i = rest.indexOf('/');
        if (i < 0)
            return "";
        p = rest[i .. $];
    }
    else // relative server URL (`api`, `/api`, `/`): the whole value is the path
        p = rest.startsWith("/") ? rest : "/" ~ rest;
    while (p.endsWith("/"))
        p = p[0 .. $ - 1];
    return p;
}

/// True when the operation (or its path) declares the bare-root server
/// instead of the top-level one (e.g. Camunda cluster-admin ops).
private bool isRootServer(Spec spec, ref OpInfo op)
{
    auto item = spec.spec.get("paths").get(op.path);
    auto operation = item.get(op.method.toLower);
    auto own = operation.get("servers");
    if (!truthy(own))
        own = item.get("servers");
    const ownPath = serverPath(own);
    string top = serverPath(spec.spec.get("servers"));
    if (top is null)
        top = "";
    if (ownPath is null || ownPath == top)
        return false;
    if (ownPath == "")
        return true;
    throw new SpecModelException("unsupported server path '" ~ ownPath ~ "' for " ~ op.operationId
        ~ " (top-level '" ~ top ~ "')", "#/paths/" ~ pointerEscape(op.path));
}

/// The parsed `x-cli` operation extension (nano-ide#617): explicit command
/// naming and visibility for runtime extensions. All fields optional.
struct CliExt
{
    /// Explicit command path (non-empty array of kebab-case words, as
    /// authored — nano-ide ADR 0068); overrides operationId splitting.
    string[] command;
    /// Extra command paths reaching the same operation.
    string[][] aliases;
    /// `audience: operator` hides the command unless `--operator`.
    string audience;
    /// `exclude: true` removes the command entirely.
    bool exclude;
    /// Positional argument names, overriding path-parameter order.
    string[] positional;
    /// `table.columns` (d8ctl#44): dotted item paths and their headers (parallel).
    string[] tableColumns;
    string[] tableHeaders;
    /// True when `x-cli` is empty or holds a safety/naming key (it then
    /// overrides the x-mcp operator default; unknown/display keys do not).
    bool present;
}

/**
Runtime-extension compatibility for `x-cli` (#58). Pass one to `buildCatalog`
when loading a runtime extension; `null` (build-time generation) stays strict.

With it, an unknown `x-cli` key is ignored and a malformed display hint (such
as `table`) is dropped, so one new server hint does not make a whole spec
unusable. Keys that affect safety or naming (`command`, `aliases`, `audience`,
`exclude`, `positional`, `mustUnderstand`) stay strict, an unknown key that
looks like a typo of `audience` or `exclude` stays an error, and an operation
whose `x-cli.mustUnderstand` names a key this d8ctl does not know is left out.
*/
struct CliCompat
{
    /// False (the default): strict, as at build time.
    bool lenient;
    /// Unknown keys seen (ignored), in first-seen order.
    string[] unknownKeys;
    /// Display hints dropped as malformed, as `key (operationId)`.
    string[] droppedHints;
    /// Operations left out by `mustUnderstand`, as `operationId (key, …)`.
    string[] leftOut;
    /// Unusable `x-idempotency-key`s dropped (#64), as `operationId: reason`:
    /// the operation loads without safe retry.
    string[] droppedIdempotency;

    /// The stderr warnings for one install/update: empty when all was understood.
    string[] warnings() const
    {
        string[] w;
        if (unknownKeys.length)
            w ~= "ignored unknown x-cli key" ~ (unknownKeys.length > 1 ? "s " : " ")
                ~ quoteList(unknownKeys) ~ "; upgrade d8ctl to use them";
        if (droppedHints.length)
            w ~= "dropped malformed x-cli display hint" ~ (droppedHints.length > 1 ? "s " : " ")
                ~ droppedHints.join(", ") ~ "; the commands still work";
        if (leftOut.length)
            w ~= "left out operation" ~ (leftOut.length > 1 ? "s " : " ") ~ leftOut.join(", ")
                ~ ": x-cli.mustUnderstand names keys this d8ctl does not know; upgrade d8ctl";
        foreach (d; droppedIdempotency)
            w ~= "ignored unusable x-idempotency-key on " ~ d ~ "; that operation has no safe retry";
        return w;
    }

    /// A lenient collector, for runtime extensions.
    static CliCompat runtime()
    {
        CliCompat c;
        c.lenient = true;
        return c;
    }

    private void unknown(string k)
    {
        if (!unknownKeys.canFind(k))
            unknownKeys ~= k;
    }
}

private string quoteList(const string[] xs)
{
    string[] q;
    foreach (x; xs)
        q ~= "'" ~ x ~ "'";
    return q.join(", ");
}

/// `x-cli` keys that affect safety or naming: always strict.
private immutable string[] CLI_SAFETY_KEYS = ["command", "aliases", "audience", "exclude",
    "positional", "mustUnderstand"];
/// `x-cli` display hints: only change presentation, droppable at runtime.
private immutable string[] CLI_DISPLAY_KEYS = ["table"];

/// True when the unknown key `k` closely resembles a safety key whose typo
/// would publish a restricted or excluded command (`exlude`, `Audience`).
bool isSafetyKeyTypo(string k)
{
    import std.algorithm.comparison : levenshteinDistance;

    string norm(string s)
    {
        return s.toLower.replace("-", "").replace("_", "");
    }

    const n = norm(k);
    foreach (target; ["audience", "exclude"])
        if (levenshteinDistance(n, target) <= 2)
            return true;
    return false;
}

/// Read and validate `x-cli`; `where` qualifies errors with a JSON pointer.
/// Unknown keys, a non-kebab or empty `command`, and non-string `positional`
/// entries are SpecModelException (untrusted input must fail closed). With
/// `compat` (runtime extensions, #58) unknown keys and malformed display hints
/// are recorded and ignored instead, except likely typos of the safety keys.
CliExt parseCliExt(J vendorExtensions, string where)
{
    CliCompat strict;
    return parseCliExt(vendorExtensions, where, strict, null);
}

/// ditto
CliExt parseCliExt(J vendorExtensions, string where, ref CliCompat compat, string opId)
{
    CliExt c;
    auto x = vendorExtensions.get("x-cli");
    if (x is null)
        return c;
    if (!x.isObj)
        throw new SpecModelException("x-cli must be an object", where ~ "/x-cli");
    string[] mustUnderstand;
    // An empty `x-cli` is an explicit opt-out of the x-mcp operator default
    // (the bundler's vectors); one holding only unknown or display keys is not,
    // so a new display hint cannot make an operator-only operation public.
    c.present = keysOf(x).length == 0;
    foreach (k; keysOf(x))
    {
        if (CLI_SAFETY_KEYS.canFind(k) && k != "mustUnderstand")
            c.present = true;
        switch (k)
        {
        case "command":
            c.command = parseWordPath(x.fields[k], where ~ "/x-cli/command", "x-cli.command");
            break;
        case "aliases":
            if (!x.fields[k].isArr)
                throw new SpecModelException("x-cli.aliases must be an array of word arrays",
                    where ~ "/x-cli/aliases");
            foreach (i, a; itemsOf(x.fields[k]))
                c.aliases ~= parseWordPath(a, where ~ "/x-cli/aliases/" ~ i.to!string, "x-cli.aliases entry");
            break;
        case "audience":
            c.audience = x.fields[k].isStr ? x.fields[k].text : null;
            if (c.audience is null)
                throw new SpecModelException("x-cli.audience must be a string", where ~ "/x-cli/audience");
            // Only `operator` is defined; anything else (a typo such as
            // `operater`) would otherwise silently publish the operation.
            if (c.audience != "operator")
                throw new SpecModelException("unsupported x-cli.audience '" ~ c.audience
                    ~ "' (only 'operator' is defined)", where ~ "/x-cli/audience");
            break;
        case "exclude":
            if (x.fields[k].kind == Kind.bool_)
                c.exclude = x.fields[k].boolean;
            else
                throw new SpecModelException("x-cli.exclude must be a boolean", where ~ "/x-cli/exclude");
            break;
        case "positional":
            if (!x.fields[k].isArr)
                throw new SpecModelException("x-cli.positional must be an array of names",
                    where ~ "/x-cli/positional");
            foreach (i, p; itemsOf(x.fields[k]))
            {
                if (!p.isStr || !p.text.length)
                    throw new SpecModelException("x-cli.positional entries must be non-empty names",
                        where ~ "/x-cli/positional/" ~ i.to!string);
                // A trailing `...` marks the LAST entry variadic (d8ctl#69,
                // nano-ide ADR 0068); it is kept inline in the name.
                const bare = positionalName(p.text);
                if (!bare.length)
                    throw new SpecModelException("x-cli.positional entries must be non-empty names",
                        where ~ "/x-cli/positional/" ~ i.to!string);
                if (isVariadicPositional(p.text) && i + 1 != itemsOf(x.fields[k]).length)
                    throw new SpecModelException("the variadic marker '...' is only allowed on the "
                        ~ "last x-cli.positional entry", where ~ "/x-cli/positional/" ~ i.to!string);
                c.positional ~= p.text;
            }
            break;
        case "mustUnderstand":
            if (!x.fields[k].isArr)
                throw new SpecModelException("x-cli.mustUnderstand must be an array of key names",
                    where ~ "/x-cli/mustUnderstand");
            foreach (i, p; itemsOf(x.fields[k]))
            {
                if (!p.isStr || !p.text.length)
                    throw new SpecModelException("x-cli.mustUnderstand entries must be non-empty key names",
                        where ~ "/x-cli/mustUnderstand/" ~ i.to!string);
                mustUnderstand ~= p.text;
            }
            break;
        case "table":
            // Display hint: only picks default table columns.
            if (!x.fields[k].isObj)
            {
                if (!compat.lenient)
                    throw new SpecModelException("x-cli.table must be an object", where ~ "/x-cli/table");
                compat.droppedHints ~= "'table' (" ~ (opId.length ? opId : where) ~ ")";
            }
            else if (!compat.lenient)
                parseTableHint(x.fields[k], where ~ "/x-cli/table", c);
            else
            {
                // Runtime: a malformed hint drops the whole hint, not the extension.
                auto t = c;
                try
                {
                    parseTableHint(x.fields[k], where ~ "/x-cli/table", t);
                    c = t;
                }
                catch (SpecModelException)
                    compat.droppedHints ~= "'table' (" ~ (opId.length ? opId : where) ~ ")";
            }
            break;
        default:
            if (!compat.lenient || isSafetyKeyTypo(k))
                throw new SpecModelException("unknown x-cli key '" ~ k ~ "'"
                    ~ (isSafetyKeyTypo(k) ? " (a typo of 'audience' or 'exclude'?)" : ""),
                    where ~ "/x-cli/" ~ pointerEscape(k));
            compat.unknown(k);
            break;
        }
    }
    if (c.aliases.length && !c.command.length)
        throw new SpecModelException("x-cli.aliases requires x-cli.command", where ~ "/x-cli/aliases");
    string[] missing;
    foreach (m; mustUnderstand)
        if (!CLI_SAFETY_KEYS.canFind(m) && !CLI_DISPLAY_KEYS.canFind(m) && !missing.canFind(m))
            missing ~= m;
    if (missing.length)
    {
        if (!compat.lenient)
            throw new SpecModelException("x-cli.mustUnderstand names unknown key"
                ~ (missing.length > 1 ? "s " : " ") ~ quoteList(missing), where ~ "/x-cli/mustUnderstand");
        compat.leftOut ~= (opId.length ? opId : where) ~ " (" ~ quoteList(missing) ~ ")";
        c.exclude = true;
    }
    return c;
}

/// The fields a `--output=table` row has, per the response schema (mirrors
/// `d8ctl.output.tableItemFields`); empty when the schema does not say.
private const(ModelResponseField)[] modelTableFields(const ref ModelCommand c)
{
    if (c.tableSelection.length)
        return null;
    if (c.responseTarget == "multi" || !c.responseTarget.length)
        return c.tableFields;
    if (c.responseTarget == "array" || c.responseTarget == "object")
        return c.responseFields;
    if (c.responseTarget == "items")
        foreach (ref f; c.responseFields)
            if (f.name == c.selection)
                return f.children;
    return null;
}

/// True when dotted `path` names a declared row field without crossing an
/// array (longest declared name first; an empty remainder is an exact match).
private bool tablePathDeclared(const(ModelResponseField)[] fields, string path)
{
    import std.algorithm.searching : startsWith;

    while (path.length)
    {
        const(ModelResponseField)* best;
        foreach (i, ref f; fields)
            if ((best is null || f.name.length > best.name.length)
                && (path == f.name || (path.length > f.name.length + 1 && path.startsWith(f.name)
                    && path[f.name.length] == '.')))
                best = &fields[i];
        if (best is null)
            return false;
        path = path.length > best.name.length ? path[best.name.length + 1 .. $] : null;
        if (path.length && best.kind == "array")
            return false;
        fields = best.children;
    }
    return true;
}

/// `x-cli.table.columns` must name row fields when the schema declares them
/// (d8ctl#44): a hint the renderer could only show as a blank column fails
/// at load time, like the same `--columns` fails at the command line.
private void validateTableHint(const ref ModelCommand c, string where)
{
    auto fields = modelTableFields(c);
    if (!fields.length)
        return;
    foreach (i, path; c.tableColumns)
        if (!tablePathDeclared(fields, path))
            throw new SpecModelException("x-cli.table column '" ~ path ~ "' is not a field of the "
                ~ c.operationId ~ " response rows", where ~ "/x-cli/table/columns/" ~ i.to!string);
}

/// `x-cli.table` (d8ctl#44): `{"columns": [path | {"path", "header"?}, ...]}`.
/// Paths are dotted item field names; anything else fails closed.
private void parseTableHint(J t, string where, ref CliExt c)
{
    if (!t.isObj)
        throw new SpecModelException("x-cli.table must be an object", where);
    foreach (k; keysOf(t))
        if (k != "columns")
            throw new SpecModelException("unknown x-cli.table key '" ~ k ~ "'", where ~ "/" ~ pointerEscape(k));
    auto cols = t.get("columns");
    if (cols is null || !cols.isArr || !itemsOf(cols).length)
        throw new SpecModelException("x-cli.table.columns must be a non-empty array", where ~ "/columns");
    foreach (i, col; itemsOf(cols))
    {
        const at = where ~ "/columns/" ~ i.to!string;
        string path, header;
        if (col.isStr)
            path = col.text;
        else if (col.isObj)
        {
            foreach (k; keysOf(col))
                if (k != "path" && k != "header")
                    throw new SpecModelException("unknown x-cli.table column key '" ~ k ~ "'",
                        at ~ "/" ~ pointerEscape(k));
            auto p = col.get("path");
            if (p is null || !p.isStr)
                throw new SpecModelException("x-cli.table column needs a string path", at ~ "/path");
            path = p.text;
            if (auto h = col.get("header"))
            {
                if (!h.isStr)
                    throw new SpecModelException("x-cli.table column header must be a string", at ~ "/header");
                header = h.text;
            }
        }
        else
            throw new SpecModelException("x-cli.table column must be a path or {path, header}", at);
        import std.algorithm : any, splitter;

        if (!path.length || path.splitter('.').any!(s => !s.length))
            throw new SpecModelException("x-cli.table column path '" ~ path ~ "' is not a dotted field path", at);
        c.tableColumns ~= path;
        c.tableHeaders ~= header;
    }
}

/// A non-empty JSON array of kebab-case words. A string (the pre-ADR-0068
/// `"resource verb"` shape) is rejected with a pointer to the array form.
private string[] parseWordPath(J v, string where, string what)
{
    if (v.isStr)
        throw new SpecModelException(what ~ " must be an array of kebab-case words (e.g. [\"start\", \"feature\"]), not the string '"
            ~ v.text ~ "'", where);
    if (!v.isArr)
        throw new SpecModelException(what ~ " must be a non-empty array of kebab-case words", where);
    string[] words;
    foreach (i, w; itemsOf(v))
    {
        if (!w.isStr || !w.text.length || w.text != kebab(w.text) || w.text != w.text.toLower)
            throw new SpecModelException(what ~ " words must be non-empty kebab-case strings",
                where ~ "/" ~ i.to!string);
        words ~= w.text;
    }
    if (!words.length)
        throw new SpecModelException(what ~ " must be a non-empty array of kebab-case words", where);
    return words;
}

private OpInfo fromMeta(Spec spec, J op, size_t i)
{
    OpInfo o;
    auto oid = op.get("operationId");
    if (oid is null || !oid.isStr || !oid.text.length)
        throw new OpenApiException("metadata operation has no operationId", "#/operations/" ~ i.to!string);
    o.operationId = oid.text;
    o.method = op.get("method").orS("get");
    o.path = op.get("path").orS("/");
    o.summary = op.get("summary").orS(o.operationId);
    foreach (p; itemsOf(op.get("pathParams")))
        o.pathParams ~= pyStr(p);
    foreach (q; itemsOf(op.get("queryParams")))
    {
        if (!q.isObj || !truthy(q.get("name")))
            continue;
        if (truthy(q.get("required")))
            o.requiredQuery ~= pyStr(q.get("name"));
        else
            o.optionalQuery ~= pyStr(q.get("name"));
    }
    {
        auto item = spec.spec.get("paths").get(o.path);
        o.params = paramsOf(spec, item, item is null ? null : item.get(o.method.toLower),
            "#/paths/" ~ pointerEscape(o.path) ~ "/" ~ o.method.toLower);
    }
    auto st = op.get("successStatus");
    o.successStatus = truthy(st) ? pyStr(st).to!double.to!long : 200;
    o.responseRef = pyStrOrNull(op.get("successResponseSchemaRef"));
    o.hasResponseSchema = o.responseRef.length > 0;
    if (!o.hasResponseSchema)
    {
        // Metadata without a component reference: recover the operation's own
        // 2xx JSON schema from the bundled paths (inline response schemas,
        // e.g. listRuntimeBackups' array), so --fields and the json kind
        // still apply. Non-JSON media (XML, octet-stream) stays `text`.
        const where = "#/paths/" ~ pointerEscape(o.path) ~ "/" ~ o.method.toLower;
        auto responses = spec.spec.get("paths").get(o.path).get(o.method.toLower).get("responses");
        foreach (code; keysOf(responses))
        {
            if (!(code.length == 3 && code[0] == '2'))
                continue;
            import std.conv : ConvException;

            long status;
            if (code[1 .. $] == "XX" || code[1 .. $] == "xx")
                status = 200;
            else
            {
                try
                    status = code.to!long;
                catch (ConvException)
                    continue;
            }
            if (status != o.successStatus)
                continue;
            auto resp = resolveComponent(spec, responses.fields[code], "responses",
                where ~ "/responses/" ~ code);
            auto respSchema = responseSchemaOf(resp);
            if (respSchema is null)
                continue;
            // A `$ref` with siblings (OpenAPI 3.1) keeps the whole schema.
            if (respSchema.isObj && keysOf(respSchema).length == 1)
                o.responseRef = spec.refName(respSchema);
            if (o.responseRef.length)
                o.hasResponseSchema = true;
            else
            {
                o.responseSchema = respSchema;
                o.hasResponseSchema = true;
            }
            break;
        }
    }
    foreach (c; itemsOf(op.get("requestBodyContentTypes")))
        o.requestBodyContentTypes ~= pyStr(c);
    o.hasRequestBody = truthy(op.get("hasRequestBody"));
    o.bodyRef = pyStrOrNull(op.get("requestBodySchemaRef"));
    o.vendorExtensions = op.get("vendorExtensions");
    return o;
}

/// `{verb}{Path}` operationId for operations that have none, e.g. `get /users/{id}` → `getUsersId`.
private string syntheticOperationId(string method, string path)
{
    import std.uni : asCapitalized;

    auto b = appender!string;
    b.put(method.toLower);
    foreach (seg; kebab(path).splitHyphen)
        b.put(seg.asCapitalized.to!string);
    return b[];
}

private string[] splitHyphen(string s)
{
    import std.array : split;

    return s.length ? s.split("-") : null;
}

/// Resolve `#/components/<kind>/X` `$ref`s on a non-schema object (bounded).
private J resolveComponent(Spec spec, J node, string kind, string where)
{
    const prefix = "#/components/" ~ kind ~ "/";
    foreach (_; 0 .. spec.limits.maxRefChain + 1)
    {
        if (node is null || !node.has("$ref"))
            return node;
        if (_ == spec.limits.maxRefChain)
            break;
        const r = fragmentDecode(node.get("$ref").orS(""));
        if (!r.startsWith(prefix))
            throw new OpenApiException("unsupported $ref: " ~ r, where);
        node = spec.spec.get("components").get(kind).get(pointerUnescape(r[prefix.length .. $]));
        if (node is null)
            throw new OpenApiException("unresolvable $ref: " ~ r, where);
    }
    throw new OpenApiLimitException("$ref chain too long", where);
}

/// True when the operation's success response declares content and none of
/// its media types is JSON (or a `*/*` wildcard): its body is never JSON.
private bool successMediaNonJson(Spec spec, ref OpInfo op)
{
    auto item = spec.spec.get("paths").get(op.path);
    auto opNode = item is null ? null : item.get(op.method.toLower);
    if (opNode is null)
        return false;
    auto responses = opNode.get("responses");
    const where = "#/paths/" ~ pointerEscape(op.path) ~ "/" ~ op.method.toLower;
    // Every declared 2xx counts: any JSON-capable media type means the body
    // may be JSON; only content that is never JSON makes the answer true.
    bool declared;
    foreach (code; keysOf(responses))
    {
        if (!(code.length == 3 && code[0] == '2'))
            continue;
        auto resp = resolveComponent(spec, responses.fields[code], "responses", where ~ "/responses/" ~ code);
        foreach (m; keysOf(resp.get("content")))
        {
            if (jsonCapableMedia(m))
                return false;
            declared = true;
        }
    }
    return declared;
}

/// A media type whose body may be JSON: `…json` / `…+json` (any case,
/// parameters ignored) or the `*/*` / `application/*` wildcards.
private bool jsonCapableMedia(string m)
{
    import std.string : strip;
    import std.uni : toLower;

    auto t = m.toLower;
    const semi = t.indexOf(';');
    if (semi >= 0)
        t = t[0 .. semi];
    t = t.strip;
    if (t == "*/*" || t == "application/*")
        return true;
    const slash = t.indexOf('/');
    if (slash < 0)
        return false;
    const sub = t[slash + 1 .. $];
    return sub == "json" || (sub.length > 5 && sub[$ - 5 .. $] == "+json");
}

private J jsonContent(J content)
{
    import std.uni : toLower;

    foreach (k; keysOf(content))
        if (k.toLower.indexOf("json") >= 0)
            return content.fields[k];
    return null;
}

private OpInfo fromPaths(Spec spec, J op)
{
    OpInfo o;
    o.method = op.get("method").orS("get");
    o.path = op.get("path").orS("/");
    const where = "#/paths/" ~ pointerEscape(o.path) ~ "/" ~ o.method;
    auto oid = op.get("operationId");
    o.operationId = oid !is null && oid.isStr && oid.text.length ? oid.text : syntheticOperationId(o.method, o.path);
    o.summary = op.get("summary").orS(o.operationId);
    o.params = paramsOf(spec, null, op, where);
    foreach (i, p; itemsOf(op.get("parameters")))
    {
        auto r = resolveComponent(spec, p, "parameters", where ~ "/parameters/" ~ i.to!string);
        const name = r.get("name").orS("");
        if (!name.length)
            continue;
        switch (r.get("in").orS(""))
        {
        case "path":
            o.pathParams ~= name;
            break;
        case "query":
            if (truthy(r.get("required")))
                o.requiredQuery ~= name;
            else
                o.optionalQuery ~= name;
            break;
        default:
            break;
        }
    }
    auto raw = spec.spec.get("paths").get(o.path).get(o.method);
    auto responses = raw.get("responses");
    // Consider every 2xx: the first sets the status, but a later one with a
    // JSON body wins so member order never turns a payload into `void`.
    bool found;
    int bestRank;
    foreach (code; keysOf(responses))
    {
        if (!(code.length == 3 && code[0] == '2'))
            continue;
        import std.conv : ConvException;

        long status;
        // OpenAPI range key `2XX`: rank it as a generic body-bearing 200.
        if (code[1 .. $] == "XX" || code[1 .. $] == "xx")
            status = 200;
        else
        {
            try
                status = code.to!long;
            catch (ConvException)
                continue;
        }
        auto resp = resolveComponent(spec, responses.fields[code], "responses", where ~ "/responses/" ~ code);
        auto respSchema = responseSchemaOf(resp);
        const hasSchema = respSchema !is null;
        // Rank: JSON schema > any body > no content.
        const rank = hasSchema ? 2 : (keysOf(resp.get("content")).length ? 1 : 0);
        if (!found || rank > bestRank)
        {
            o.successStatus = status;
            o.hasResponseSchema = hasSchema;
            bestRank = rank;
            o.responseRef = null;
            o.responseSchema = null;
            if (respSchema !is null)
            {
                // A `$ref` with siblings (OpenAPI 3.1) keeps the whole schema.
                if (respSchema.isObj && keysOf(respSchema).length == 1)
                    o.responseRef = spec.refName(respSchema);
                if (!o.responseRef.length)
                    o.responseSchema = respSchema;
            }
        }
        found = true;
        if (hasSchema)
            break;
    }
    if (!found)
        o.successStatus = 200;
    if (op.has("requestBody"))
    {
        auto body = resolveComponent(spec, op.get("requestBody"), "requestBodies", where ~ "/requestBody");
        o.hasRequestBody = true;
        auto content = body.get("content");
        o.requestBodyContentTypes = keysOf(content).dup;
        if (auto media = jsonContent(content))
        {
            auto schema = media.get("schema");
            // A `$ref` with siblings (OpenAPI 3.1) keeps the whole schema.
            if (schema !is null && schema.isObj && keysOf(schema).length == 1)
                o.bodyRef = spec.refName(schema);
            if (!o.bodyRef.length)
                o.bodySchema = schema;
        }
    }
    o.vendorExtensions = op.get("vendorExtensions");
    return o;
}

/// One operation as command naming sees it: the bundler's `CliNamingInput`
/// (camunda-schema-bundler `computeCliNaming()`, fixture
/// `test/fixtures/naming/cli-naming.json`).
struct NamingInput
{
    string operationId;
    string method;
    string path;
    string[] pathParams;
    /// Query parameter and top-level body field names `x-cli.positional` may
    /// name. Checked only when `knownInputs` is set.
    string[] queryParams;
    /// ditto
    string[] bodyFields;
    /// ditto
    bool knownInputs;
    J vendorExtensions;
}

/// The command name for one operation: the bundler's `cli` object.
struct CliNaming
{
    /// No command (`x-cli.exclude`, or a method the transport does not send).
    bool none;
    string resource;
    string verb;
    string[] command;
    string[][] aliases;
    /// `public` or `operator`.
    string audience;
    string[] positional;
    /// True when `command` came from `x-cli.command` (matched word for word).
    bool explicit;
    /// True when `positional` came from `x-cli.positional` (else path order).
    bool explicitPositional;
}

private bool isCliMethod(string method)
{
    return ["GET", "POST", "PUT", "PATCH", "DELETE"].canFind(method.toUpper);
}

private string pointerOf(string path, string method)
{
    return "#/paths/" ~ pointerEscape(path) ~ "/" ~ method.toLower;
}

/**
Name every operation of one spec the way camunda-schema-bundler names them in
`spec-metadata.json` (`operations[].cli`, d8ctl 0.13.0's rule). The bundled
cluster spec reads the names from the metadata; this is for specs that do not
go through the bundler (runtime extensions), and is held to the bundler's
shared test vectors so the two cannot drift.

Collisions (same resource, case-insensitive verb) are settled independently of
spec order: a derived name equal to an `x-cli.command` always yields; derived
names are sorted by operationId (code units), then path, then method; the
first keeps the name and the rest take the whole operationId in kebab case
(a fallback never displaces another operation's derived name).
A collision that remains, a duplicate explicit path, or an explicit path that
shadows a derived command throws.
*/
CliNaming[] computeCliNaming(NamingInput[] ops)
{
    CliCompat strict;
    return computeCliNaming(ops, strict);
}

/// ditto
CliNaming[] computeCliNaming(NamingInput[] ops, ref CliCompat compat)
{
    import std.algorithm.sorting : sort;

    auto out_ = new CliNaming[ops.length];
    bool[string] explicitKeys;
    string[][] explicitPaths;
    size_t[] derived;
    foreach (i, ref op; ops)
    {
        const where = pointerOf(op.path, op.method);
        auto x = parseCliExt(op.vendorExtensions, where, compat, op.operationId);
        auto n = &out_[i];
        if (x.exclude || !isCliMethod(op.method))
        {
            n.none = true;
            continue;
        }
        n.audience = x.audience == "operator" || (!x.present && isMcpExcluded(op.vendorExtensions))
            ? "operator" : "public";
        n.positional = x.positional.length ? x.positional : placeholderOrder(op.path, op.pathParams);
        n.explicitPositional = x.positional.length > 0;
        if (x.positional.length)
            validatePositionalNames(op, x.positional, where);
        if (x.command.length)
        {
            n.explicit = true;
            n.command = x.command;
            n.aliases = x.aliases;
            foreach (pi, p; [x.command] ~ x.aliases)
                checkPathConflicts(explicitPaths, p, op.operationId,
                    where ~ (pi == 0 ? "/x-cli/command" : "/x-cli/aliases/" ~ (pi - 1).to!string));
            n.resource = x.command[0 .. $ - 1].join(" ");
            n.verb = x.command[$ - 1];
            explicitKeys[n.resource ~ "\0" ~ n.verb.toLower] = true;
            continue;
        }
        auto vr = splitOp(op.operationId);
        n.verb = vr[0];
        n.resource = kebab(vr[1]);
        if (!n.resource.length)
            n.resource = kebab(n.verb);
        derived ~= i;
    }
    // Order-independent: settle derived collisions by operationId, path, method.
    derived.sort!((a, b) {
        if (ops[a].operationId != ops[b].operationId)
            return ops[a].operationId < ops[b].operationId;
        if (ops[a].path != ops[b].path)
            return ops[a].path < ops[b].path;
        return ops[a].method < ops[b].method;
    });
    // Pass 1: the first operation per derived name keeps it (unless an
    // explicit path owns it). Pass 2: the rest take the whole operationId;
    // a fallback that hits any name already taken fails.
    bool[string] seen;
    size_t[] fallback;
    foreach (i; derived)
    {
        auto n = &out_[i];
        const key = n.resource ~ "\0" ~ n.verb.toLower;
        if (key in seen || key in explicitKeys)
            fallback ~= i;
        else
            seen[key] = true;
    }
    foreach (i; fallback)
    {
        auto n = &out_[i];
        n.resource = kebab(ops[i].operationId);
        const key = n.resource ~ "\0" ~ n.verb.toLower;
        if (key in seen || key in explicitKeys)
            throw new SpecModelException("duplicate command '" ~ n.resource ~ " " ~ n.verb ~ "' for "
                ~ ops[i].operationId, "#/paths/" ~ pointerEscape(ops[i].path));
        seen[key] = true;
    }
    foreach (i; derived)
        out_[i].command = [out_[i].resource, out_[i].verb];
    checkDerivedAgainstExplicit(ops, out_, explicitPaths);
    return out_;
}

/**
Build the command model for `spec`. With metadata, operations come from
`meta.operations` and their command names from `operations[].cli` (written by
camunda-schema-bundler >= 2.6.0; metadata without it fails); otherwise
operations come from `paths` in document order and are named by
`computeCliNaming`. Every command gets namespace `ns`. `x-cli` extensions
(nano-ide#617) override naming and visibility: `command` names the command,
`audience: operator` and `x-mcp` exclusion (without `x-cli`) mark it
operator-only, `exclude: true` drops it.
*/
Catalog buildCatalog(Spec spec, string ns = "cluster")
{
    CliCompat strict;
    return buildCatalog(spec, ns, strict);
}

/// ditto, with runtime-extension compatibility (#58).
Catalog buildCatalog(Spec spec, string ns, ref CliCompat compat)
{
    Catalog cat;
    cat.specHash = spec.meta.get("specHash").orS("");
    const fromMetadata = spec.meta.has("operations");
    OpInfo[] ops;
    CliNaming[] names;
    foreach (i, raw; spec.operations)
    {
        ops ~= fromMetadata ? fromMeta(spec, raw, i) : fromPaths(spec, raw);
        if (fromMetadata)
            names ~= metadataNaming(raw, ops[$ - 1], compat);
    }
    if (!fromMetadata)
    {
        NamingInput[] ins;
        foreach (ref op; ops)
            ins ~= NamingInput(op.operationId, op.method, op.path, op.pathParams,
                op.requiredQuery ~ op.optionalQuery, null, false, op.vendorExtensions);
        names = computeCliNaming(ins, compat);
    }
    foreach (i, ref op; ops)
    {
        auto n = names[i];
        if (n.none || !isCliMethod(op.method))
            continue;
        const where = pointerOf(op.path, op.method);
        ModelCommand c;
        c.operationId = op.operationId;
        c.namespace = ns;
        c.resource = n.resource;
        c.verb = n.verb;
        c.method = op.method.toUpper;
        c.path = op.path;
        c.summary = op.summary.strip;
        c.addedInVersion = op.vendorExtensions.get("x-added-in-version").orS("");
        c.kind = kindOf(op);
        c.hasBody = op.hasRequestBody;
        c.pathParams = placeholderOrder(op.path, op.pathParams);
        c.requiredQuery = op.requiredQuery;
        c.optionalQuery = op.optionalQuery;
        c.params = op.params;
        string[] arrayFields;
        c.bodyFields = bodyFieldsOf(spec, op, c.variants, arrayFields);
        c.rootServer = isRootServer(spec, op);
        c.operatorOnly = n.audience == "operator";
        // Empty means path order (the default); only x-cli.positional is recorded.
        c.positional = n.explicitPositional ? n.positional : null;
        c.paths = n.explicit ? [n.command] ~ n.aliases : null;
        responseModel(spec, op, c.responseTarget, c.selection, c.responseFields, c.tableFields,
            c.tableSelection);
        c.nonJsonResponse = (c.kind == "json" || c.kind == "text") && successMediaNonJson(spec, op);
        {
            // Already validated (and its unknown keys reported) by the naming
            // pass; re-read with the same leniency, quietly.
            CliCompat quiet;
            quiet.lenient = compat.lenient;
            auto hint = parseCliExt(op.vendorExtensions, where, quiet, op.operationId);
            c.tableColumns = hint.tableColumns;
            c.tableHeaders = hint.tableHeaders;
            if (!compat.lenient)
                validateTableHint(c, where);
            else
            {
                // Runtime: a hint naming fields the schema lacks falls back to defaults.
                try
                    validateTableHint(c, where);
                catch (SpecModelException)
                {
                    c.tableColumns = null;
                    c.tableHeaders = null;
                    compat.droppedHints ~= "'table' (" ~ (op.operationId.length ? op.operationId : where) ~ ")";
                }
            }
        }
        if (c.positional.length)
        {
            string[] fields;
            foreach (f; c.bodyFields)
                fields ~= f.name;
            auto in_ = NamingInput(op.operationId, op.method, op.path, c.pathParams,
                op.requiredQuery ~ op.optionalQuery, fields, true, op.vendorExtensions);
            validatePositionalNames(in_, c.positional, where);
            // A variadic positional sends a JSON array: its field must accept one.
            if (isVariadicPositional(c.positional[$ - 1]))
            {
                const vn = positionalName(c.positional[$ - 1]);
                if (!arrayFields.canFind(vn))
                    throw new SpecModelException("variadic x-cli.positional '" ~ vn
                        ~ "' must bind a request-body field of type array", where);
            }
        }
        // An unusable x-idempotency-key does not block a runtime extension
        // (#64): the operation loads without safe retry, with a warning.
        // Build time (strict) still fails.
        try
            c.idempotency = idempotencyOf(spec, op, c, ops, where);
        catch (SpecModelException e)
        {
            if (!compat.lenient)
                throw e;
            c.idempotency = ModelIdempotency.init;
            compat.droppedIdempotency ~= op.operationId ~ ": " ~ e.msg;
        }
        cat.commands ~= c;
    }
    return cat;
}

/// Read and validate `x-idempotency-key` (d8ctl#42):
/// `{field, lookup, lookupParam?}`. `field` is one selector or a non-empty
/// list of them (#64): a top-level body field, path or query parameter of
/// the operation, or a dotted path whose first segment is a top-level body
/// field. `lookup` is an operationId of the same spec with a `lookupParam`
/// path or query parameter (optional when the lookup has exactly one path
/// parameter). Untrusted input fails closed.
private ModelIdempotency idempotencyOf(Spec spec, ref OpInfo op, const ref ModelCommand c,
    OpInfo[] ops, string where)
{
    import std.algorithm.searching : canFind, count;
    import std.array : split;

    ModelIdempotency m;
    auto x = op.vendorExtensions.get("x-idempotency-key");
    if (x is null)
        return m;
    const at = where ~ "/x-idempotency-key";
    if (!x.isObj)
        throw new SpecModelException("x-idempotency-key must be an object", at);
    foreach (k; keysOf(x))
    {
        if (k != "field" && k != "lookup" && k != "lookupParam")
            throw new SpecModelException("unknown x-idempotency-key key '" ~ k ~ "'", at ~ "/" ~ pointerEscape(k));
        auto v = x.fields[k];
        if (k == "field" && v.isArr)
        {
            if (!itemsOf(v).length)
                throw new SpecModelException("x-idempotency-key.field must not be an empty list", at ~ "/field");
            foreach (i, it; itemsOf(v))
            {
                if (!it.isStr || !it.text.length)
                    throw new SpecModelException("x-idempotency-key.field entries must be non-empty strings",
                        at ~ "/field/" ~ to!string(i));
                if (m.fields.canFind(it.text))
                    throw new SpecModelException("x-idempotency-key.field lists '" ~ it.text ~ "' twice",
                        at ~ "/field/" ~ to!string(i));
                m.fields ~= it.text;
            }
            continue;
        }
        if (!v.isStr || !v.text.length)
            throw new SpecModelException("x-idempotency-key." ~ k ~ (k == "field"
                ? " must be a non-empty string or a non-empty list of them"
                : " must be a non-empty string"), at ~ "/" ~ k);
        if (k == "field")
            m.fields = [v.text];
    }
    m.lookup = x.get("lookup").orS("");
    m.lookupParam = x.get("lookupParam").orS("");
    if (!m.fields.length || !m.lookup.length)
        throw new SpecModelException("x-idempotency-key needs field and lookup", at);
    const(string)[] params = c.pathParams ~ c.requiredQuery ~ c.optionalQuery;
    // Every top-level body property, including names reserved as CLI flags
    // (`profile`, `fields`, ...): those are still supplied through `--body`.
    string[] bodyNames;
    if (op.hasRequestBody && !isMultipart(op.requestBodyContentTypes))
    {
        bool[string] seen;
        Flat flat;
        if (op.bodyRef.length)
            flat = flattenSchema(spec, op.bodyRef, spec.schemas.get(op.bodyRef), seen);
        else if (op.bodySchema !is null)
            flat = flattenSchema(spec, null, op.bodySchema, seen);
        bodyNames = flat.names;
    }
    const inputs = params ~ bodyNames;
    foreach (f; m.fields)
    {
        // An exact declared input name wins over a dotted body path (a
        // parameter may be named `request.id`); ambiguity is rejected below.
        const dot = inputs.canFind(f) ? -1 : f.indexOf('.');
        m.nested ~= dot >= 0;
        if (dot >= 0)
        {
            // A dotted selector walks into the body (#64): its first segment
            // must be a top-level body field, and no segment may be empty.
            foreach (seg; f.split("."))
                if (!seg.length)
                    throw new SpecModelException("x-idempotency-key.field '" ~ f ~ "' has an empty segment",
                        at ~ "/field");
            const head = f[0 .. dot];
            if (!bodyNames.canFind(head))
                throw new SpecModelException("x-idempotency-key.field '" ~ f ~ "': '" ~ head
                    ~ "' is not a body field of " ~ op.operationId, at ~ "/field");
            continue;
        }
        if (inputs.count(f) > 1)
            throw new SpecModelException("x-idempotency-key.field '" ~ f ~ "' is ambiguous: " ~ op.operationId
                ~ " declares it in more than one input location", at ~ "/field");
        if (!inputs.canFind(f))
            throw new SpecModelException("x-idempotency-key.field '" ~ f ~ "' is not a body field or parameter of "
                ~ op.operationId, at ~ "/field");
    }
    foreach (ref l; ops)
    {
        if (l.operationId != m.lookup)
            continue;
        if (!m.lookupParam.length)
        {
            if (l.pathParams.length != 1)
                throw new SpecModelException("x-idempotency-key.lookupParam is required: " ~ m.lookup
                    ~ " does not have exactly one path parameter", at);
            m.lookupParam = l.pathParams[0];
        }
        m.lookupParamInPath = l.pathParams.canFind(m.lookupParam);
        if (!m.lookupParamInPath && !(l.requiredQuery ~ l.optionalQuery).canFind(m.lookupParam))
            throw new SpecModelException("x-idempotency-key.lookupParam '" ~ m.lookupParam
                ~ "' is not a parameter of " ~ m.lookup, at ~ "/lookupParam");
        foreach (p; l.pathParams)
            if (p != m.lookupParam)
                throw new SpecModelException("x-idempotency-key lookup " ~ m.lookup
                    ~ " has path parameter '" ~ p ~ "' the key cannot fill", at ~ "/lookup");
        foreach (q; l.requiredQuery)
            if (m.lookupParamInPath || q != m.lookupParam)
                throw new SpecModelException("x-idempotency-key lookup " ~ m.lookup
                    ~ " requires query parameter '" ~ q ~ "' the key cannot fill", at ~ "/lookup");
        // Header and cookie parameters (path-item level or the operation's,
        // `$ref`s resolved) are not modelled as flags: a required one is an
        // input the key alone cannot supply.
        {
            auto item = spec.spec.get("paths").get(l.path);
            J[] raw;
            if (item !is null)
            {
                raw ~= itemsOf(item.get("parameters"));
                auto lop = item.get(l.method.toLower);
                if (lop !is null)
                    raw ~= itemsOf(lop.get("parameters"));
            }
            // Operation entries override path-item ones with the same (in, name).
            J[string] merged;
            string[] order;
            foreach (p; raw)
            {
                auto r = resolveComponent(spec, p, "parameters", at ~ "/lookup");
                const k = r.get("in").orS("") ~ "\0" ~ r.get("name").orS("");
                if (k !in merged)
                    order ~= k;
                merged[k] = r;
            }
            foreach (k; order)
            {
                auto r = merged[k];
                const loc = r.get("in").orS("");
                if ((loc == "header" || loc == "cookie") && truthy(r.get("required")))
                    throw new SpecModelException("x-idempotency-key lookup " ~ m.lookup ~ " requires " ~ loc
                        ~ " parameter '" ~ r.get("name").orS("") ~ "' the key cannot fill", at ~ "/lookup");
            }
        }
        const kind = kindOf(l);
        if (kind == "multipart")
            throw new SpecModelException("x-idempotency-key lookup " ~ m.lookup ~ " must not be multipart", at ~ "/lookup");
        // The lookup runs after an ambiguous write: it must be side-effect free
        // and callable with the key alone. GET only: the SDK transport does
        // not send HEAD, so a HEAD lookup could never resolve.
        const lm = l.method.toUpper;
        if (lm != "GET")
            throw new SpecModelException("x-idempotency-key lookup " ~ m.lookup ~ " must be GET, not "
                ~ lm, at ~ "/lookup");
        if (l.hasRequestBody)
            throw new SpecModelException("x-idempotency-key lookup " ~ m.lookup ~ " must not take a request body",
                at ~ "/lookup");
        m.lookupMethod = l.method.toUpper;
        m.lookupPath = l.path;
        m.lookupKind = kind;
        m.lookupRootServer = isRootServer(spec, l);
        return m;
    }
    throw new SpecModelException("x-idempotency-key.lookup '" ~ m.lookup ~ "' is not an operation of this spec",
        at ~ "/lookup");
}

/// The bundler's `cli` naming for one metadata operation. `cli: null` means
/// no command; a missing `cli` is metadata from before camunda-schema-bundler
/// 2.6.0 and fails rather than silently deriving other names.
private CliNaming metadataNaming(J raw, ref OpInfo op, ref CliCompat compat)
{
    const where = pointerOf(op.path, op.method);
    if (!raw.has("cli"))
        throw new SpecModelException("metadata operation " ~ op.operationId
            ~ " has no cli naming; rebundle with camunda-schema-bundler >= 2.6.0 (npm install && npm run bundle:spec)",
            where);
    auto j = raw.get("cli");
    CliNaming n;
    if (j is null || j.kind == Kind.null_)
    {
        n.none = true;
        return n;
    }
    if (!j.isObj)
        throw new SpecModelException("metadata cli of " ~ op.operationId ~ " must be an object or null", where);
    string str(string k)
    {
        auto v = j.get(k);
        if (v is null || !v.isStr)
            throw new SpecModelException("metadata cli." ~ k ~ " of " ~ op.operationId ~ " must be a string", where);
        return v.text;
    }

    string[] words(J v, string what)
    {
        if (v is null || !v.isArr)
            throw new SpecModelException("metadata cli." ~ what ~ " of " ~ op.operationId
                ~ " must be an array of strings", where);
        string[] o;
        foreach (w; itemsOf(v))
        {
            if (!w.isStr || !w.text.length)
                throw new SpecModelException("metadata cli." ~ what ~ " of " ~ op.operationId
                    ~ " must be an array of non-empty strings", where);
            o ~= w.text;
        }
        return o;
    }

    n.resource = str("resource");
    n.verb = str("verb");
    n.audience = str("audience");
    if (n.audience != "public" && n.audience != "operator")
        throw new SpecModelException("unsupported metadata cli.audience '" ~ n.audience ~ "' of "
            ~ op.operationId, where);
    n.command = words(j.get("command"), "command");
    if (!n.command.length || n.command[$ - 1] != n.verb || n.command[0 .. $ - 1].join(" ") != n.resource)
        throw new SpecModelException("metadata cli.command of " ~ op.operationId
            ~ " does not match its resource and verb", where);
    if (!n.verb.length)
        throw new SpecModelException("metadata cli.verb of " ~ op.operationId ~ " is empty", where);
    auto al = j.get("aliases");
    if (al !is null && !al.isArr)
        throw new SpecModelException("metadata cli.aliases of " ~ op.operationId ~ " must be an array", where);
    foreach (a; itemsOf(al))
        n.aliases ~= words(a, "aliases");
    n.positional = words(j.get("positional"), "positional");
    // The projection records a variadic last positional as `variadic: true`
    // beside the stripped names (nano-ide ADR 0068); keep it inline (d8ctl#69).
    auto va = j.get("variadic");
    if (truthy(va) && n.positional.length
        && !isVariadicPositional(n.positional[$ - 1]))
        n.positional[$ - 1] ~= "...";
    // Explicit (word-for-word) paths are what x-cli.command authored; derived
    // names keep d8ctl's resource/verb lookup in either order.
    auto x = parseCliExt(op.vendorExtensions, where, compat, op.operationId);
    n.explicit = x.command.length > 0;
    n.explicitPositional = x.positional.length > 0;
    return n;
}

/// `params` ordered by where their `{name}` placeholder appears in `path`
/// (default positional order must follow the URL, not the spec's parameter
/// array). Names without a placeholder keep their relative order, last.
string[] placeholderOrder(string path, const string[] params) pure
{
    import std.algorithm : sort, SwapStrategy;
    import std.typecons : tuple;

    auto keyed = new typeof(tuple(size_t.init, size_t.init, ""))[params.length];
    foreach (i, p; params)
    {
        const at = path.indexOf("{" ~ p ~ "}");
        keyed[i] = tuple(at < 0 ? size_t.max : cast(size_t) at, i, p);
    }
    sort!((a, b) => a[0] < b[0] || (a[0] == b[0] && a[1] < b[1]), SwapStrategy.stable)(keyed);
    string[] o;
    foreach (k; keyed)
        o ~= k[2];
    return o;
}

unittest
{
    assert(placeholderOrder("/parents/{parentId}/children/{childId}", ["childId", "parentId"])
        == ["parentId", "childId"]);
    assert(placeholderOrder("/a/{x}", ["y", "x"]) == ["x", "y"]);
}

/// Explicit paths are matched before operationId-derived commands, so an
/// explicit path or alias equal to, or a prefix of, either accepted order of
/// a derived command (`resource verb` / `verb resource`) would silently steal
/// it — whatever the declaration order. Checked after every op is named.
private void checkDerivedAgainstExplicit(const NamingInput[] ops, const CliNaming[] names,
    const string[][] explicitPaths)
{
    import std.algorithm : map;
    import std.array : array;

    string[] low(const string[] w) { return w.map!(x => x.toLower).array; }

    foreach (i, ref c; names)
    {
        if (c.none || c.explicit)
            continue;
        foreach (d; [[c.resource, c.verb], [c.verb, c.resource]])
        {
            const dl = low(d);
            foreach (k; explicitPaths)
            {
                const kl = low(k);
                const n = kl.length < dl.length ? kl.length : dl.length;
                if (kl[0 .. n] != dl[0 .. n])
                    continue;
                throw new SpecModelException("x-cli command path '" ~ k.join(" ")
                    ~ "' conflicts with the command '" ~ d.join(" ") ~ "' derived from "
                    ~ ops[i].operationId ~ " (give it an x-cli.command, or pick another path)",
                    "#/paths/" ~ pointerEscape(ops[i].path));
            }
        }
    }
}

/// Register `p`; a duplicate path is ambiguous and fails clearly. A path
/// that is a prefix of another (`guide` and `guide skill`) is allowed, as the
/// x-cli contract allows it (nano-ide#617): the command is also a group, and
/// the parser matches the longest path first.
private void checkPathConflicts(ref string[][] known, string[] p, string opId, string where)
{
    foreach (k; known)
        if (k == p)
            throw new SpecModelException("duplicate x-cli command path '" ~ p.join(" ") ~ "' for " ~ opId, where);
    known ~= p;
}

/// True when an `x-cli.positional` entry carries the variadic marker
/// (a trailing `...`, d8ctl#69): it takes all remaining arguments as an array.
bool isVariadicPositional(string p) pure nothrow @nogc
{
    return p.length > 3 && p[$ - 3 .. $] == "...";
}

/// An `x-cli.positional` entry without its variadic marker.
string positionalName(string p) pure nothrow @nogc
{
    return p.length >= 3 && p[$ - 3 .. $] == "..." ? p[0 .. $ - 3] : p;
}

/// `x-cli.positional` must name each input at most once and bind every path
/// parameter (an unbound placeholder would otherwise reach the request URL).
/// With `op.knownInputs`, each name must also be a path or query parameter or
/// a top-level body field of the operation.
private void validatePositionalNames(const ref NamingInput op, const string[] positional, string where)
{
    bool[string] seen;
    foreach (i, marked; positional)
    {
        const at = where ~ "/x-cli/positional/" ~ i.to!string;
        const p = positionalName(marked);
        if (isVariadicPositional(marked) && (i + 1 != positional.length || op.pathParams.canFind(p)
            || op.queryParams.canFind(p)))
            throw new SpecModelException("variadic x-cli.positional '" ~ p ~ "' must be the last "
                ~ "entry and bind a request-body field", at);
        if (p in seen)
            throw new SpecModelException("duplicate x-cli.positional name '" ~ p ~ "'", at);
        seen[p] = true;
        if (op.knownInputs && !op.pathParams.canFind(p) && !op.queryParams.canFind(p)
            && !op.bodyFields.canFind(p))
            throw new SpecModelException("x-cli.positional name '" ~ p ~ "' of " ~ op.operationId
                ~ " is not a path parameter, query parameter or body field", at);
    }
    foreach (p; op.pathParams)
        if (p !in seen)
            throw new SpecModelException("x-cli.positional omits path parameter '" ~ p ~ "' of "
                ~ op.operationId, where ~ "/x-cli/positional");
}

/// True when `x-mcp` excludes the operation (`x-mcp: false` or
/// `x-mcp: {exclude: true}` — nano-workforce's operator-only marker).
bool isMcpExcluded(J vendorExtensions)
{
    auto x = vendorExtensions.get("x-mcp");
    if (x is null)
        return false;
    if (x.kind == Kind.bool_)
        return !x.boolean;
    if (x.isObj)
    {
        auto e = x.get("exclude");
        if (e !is null && e.kind == Kind.bool_)
            return e.boolean;
    }
    return false;
}

/// Parse `specJson` (and optional `metaJson`) and build the command model.
Catalog buildCatalog(string specJson, string metaJson = null, string ns = "cluster")
{
    CliCompat strict;
    return buildCatalog(specJson, metaJson, ns, strict);
}

/// ditto, with runtime-extension compatibility (#58).
Catalog buildCatalog(string specJson, string metaJson, string ns, ref CliCompat compat)
{
    auto spec = new Spec(parseJson(specJson), metaJson is null ? null : parseJson(metaJson));
    return buildCatalog(spec, ns, compat);
}

private string dString(string v) { return jsonQuote(v, false); }

private string dStringArray(const string[] values)
{
    if (!values.length)
        return "null";
    string[] parts;
    foreach (v; values)
        parts ~= dString(v);
    return "[" ~ parts.join(", ") ~ "]";
}

private string dBodyFields(const ModelField[] fields)
{
    if (!fields.length)
        return "null";
    string[] parts;
    foreach (f; fields)
        parts ~= "BodyField(" ~ dString(f.name) ~ ", " ~ dString(f.kind) ~ ", "
            ~ (f.required ? "true" : "false") ~ ", " ~ dString(f.doc)
            ~ (f.values.length ? ", " ~ dStringArray(f.values) : "") ~ ")";
    return "[" ~ parts.join(", ") ~ "]";
}

private string dResponseFields(const ModelResponseField[] fields)
{
    if (!fields.length)
        return "null";
    string[] parts;
    foreach (f; fields)
        parts ~= "ResponseField(" ~ dString(f.name) ~ ", " ~ dString(f.kind) ~ ", "
            ~ dResponseFields(f.children) ~ ")";
    return "[" ~ parts.join(", ") ~ "]";
}

private string dPaths(const string[][] paths)
{
    if (!paths.length)
        return "null";
    string[] parts;
    foreach (p; paths)
        parts ~= dStringArray(p);
    return "[" ~ parts.join(", ") ~ "]";
}

private string dParams(const ModelParam[] ps)
{
    if (!ps.length)
        return "null";
    string[] parts;
    foreach (p; ps)
        parts ~= "ParamField(" ~ dString(p.name) ~ ", " ~ dString(p.location) ~ ", " ~ dString(p.kind) ~ ", "
            ~ (p.required ? "true" : "false") ~ ", " ~ dString(p.doc) ~ ", " ~ dStringArray(p.values)
            ~ ", " ~ dString(p.defaultValue) ~ ", " ~ dString(p.example) ~ ")";
    return "[" ~ parts.join(", ") ~ "]";
}

private string dVariants(const ModelVariant[] vs)
{
    if (!vs.length)
        return "null";
    string[] parts;
    foreach (v; vs)
        parts ~= "BodyVariant(" ~ dString(v.name) ~ ", " ~ dStringArray(v.required) ~ ")";
    return "[" ~ parts.join(", ") ~ "]";
}

private string dIdempotency(const ref ModelIdempotency m)
{
    if (!m.fields.length)
        return "IdempotencyKey.init";
    return "IdempotencyKey(" ~ dStringArray(m.fields) ~ ", " ~ dString(m.lookup) ~ ", " ~ dString(m.lookupParam)
        ~ ", " ~ dString(m.lookupMethod) ~ ", " ~ dString(m.lookupPath) ~ ", "
        ~ (m.lookupParamInPath ? "true" : "false") ~ ", " ~ dString(m.lookupKind) ~ ", "
        ~ (m.lookupRootServer ? "true" : "false") ~ ", " ~ dBoolArray(m.nested) ~ ")";
}

private string dBoolArray(const bool[] a)
{
    string r = "[";
    foreach (i, b; a)
        r ~= (i ? ", " : "") ~ (b ? "true" : "false");
    return r ~ "]";
}

/// Render `cat` as the D source of `d8ctl.generated.catalog`; `generator` names the script in the header.
string renderCatalogModule(const ref Catalog cat, string generator)
{
    auto rows = appender!string;
    foreach (i, c; cat.commands)
    {
        if (i)
            rows.put("\n");
        rows.put("    Command(\n");
        foreach (v; [dString(c.operationId), dString(c.namespace), dString(c.resource), dString(c.verb),
                dString(c.method), dString(c.path), dString(c.summary), dString(c.addedInVersion),
                dString(c.kind), c.hasBody ? "true" : "false", dStringArray(c.pathParams),
                dStringArray(c.requiredQuery), dStringArray(c.optionalQuery), dBodyFields(c.bodyFields),
                c.rootServer ? "true" : "false", c.operatorOnly ? "true" : "false",
                dStringArray(c.positional), dPaths(c.paths),
                dString(c.responseTarget), dString(c.selection), dResponseFields(c.responseFields),
                dVariants(c.variants), dParams(c.params),
                dStringArray(c.tableColumns), dStringArray(c.tableHeaders),
                dResponseFields(c.tableFields), c.nonJsonResponse ? "true" : "false",
                dString(c.tableSelection), dIdempotency(c.idempotency)])
            rows.put("        " ~ v ~ ",\n");
        rows.put("    ),");
    }
    return "/// Generated by " ~ generator ~ " — DO NOT EDIT.\n" ~ catalogPreamble
        ~ "/// SHA-256 of the bundled spec this catalog was generated from.\n"
        ~ "enum catalogSpecHash = " ~ dString(cat.specHash) ~ ";\n\n"
        ~ "/// Number of operations in the catalog.\n"
        ~ "enum catalogOperationCount = " ~ cat.commands.length.to!string ~ ";\n\n"
        ~ "immutable Command[] catalog = [\n" ~ rows[] ~ "\n];\n";
}

private enum catalogPreamble = `///
/// One row per Orchestration Cluster REST operation, derived from the D SDK's
/// bundled spec-metadata.json + rest-api.bundle.json. The argv parser and the
/// HTTP dispatcher both walk this table; there is no hand-written per-operation
/// handler.
module d8ctl.generated.catalog;

@safe:

/// A top-level JSON body property, exposed as ` ~ "`--name=value`" ~ `.
/// ` ~ "`kind` is `string`, `integer`, `number`, `boolean`, or `json`" ~ ` (pass a JSON
/// value — object, array, or anything the flag cannot type).
struct BodyField
{
    string name;
    string kind;
    bool required;
    string doc;
    /// Allowed values (the schema's string ` ~ "`enum`" ~ `); empty = any.
    string[] values;
}

/// One shape of a ` ~ "`oneOf`/`anyOf`" ~ ` request body: a label and the
/// top-level fields it requires (d8ctl#36).
struct BodyVariant
{
    string name;
    string[] required;
}

/// A selectable response field (` ~ "`--fields`" ~ `, d8ctl#21): a top-level name of the
/// command's selection target. ` ~ "`children`" ~ ` are its own object property fields
/// (dotted ` ~ "`a.b`" ~ ` paths recurse through them); on an ` ~ "`items`" ~ ` target the
/// array property's children are the item fields, on a ` ~ "`multi`" ~ ` target the array's.
struct ResponseField
{
    string name;
    /// ` ~ "`string`, `integer`, `number`, `boolean`, `array`, `object`, or `json`" ~ `.
    string kind;
    ResponseField[] children;
}

/// A generated CLI command. ` ~ "`namespace`" ~ ` is always ` ~ "`cluster`" ~ ` (the OC
/// surface). ` ~ "`resource` / `verb`" ~ ` are split from the operationId so the
/// parser can accept either order.
struct Command
{
    string operationId;
    string namespace;
    string resource;
    string verb;
    string method;
    string path;
    string summary;
    string addedInVersion;
    /// ` ~ "`json`, `void`, `text`, or `multipart`" ~ `.
    string kind;
    bool hasBody;
    string[] pathParams;
    string[] requiredQuery;
    string[] optionalQuery;
    BodyField[] bodyFields;
    /// Resolved against the bare root (` ~ "`{schema}://{host}:{port}`" ~ `), not ` ~ "`/v2`" ~ `.
    bool rootServer;
    /// Hidden unless ` ~ "`--operator`" ~ ` (runtime extensions, d8ctl#9).
    bool operatorOnly;
    /// Positional argument names from ` ~ "`x-cli.positional`" ~ `; empty = path order.
    string[] positional;
    /// Explicit command paths from ` ~ "`x-cli.command`/`aliases`" ~ `; empty = resource/verb.
    string[][] paths;
    /// Where ` ~ "`--fields`" ~ ` selection applies (d8ctl#21): ` ~ "`array`, `items`, `object`" ~ `
    /// or ` ~ "`multi`" ~ `; empty = no selectable JSON response (usage error).
    string responseTarget;
    /// ` ~ "`items`" ~ ` target: the name of the array-of-objects property the selection trims.
    string selection;
    /// Selection-target fields, in declaration order.
    ResponseField[] responseFields;
    /// ` ~ "`oneOf`/`anyOf`" ~ ` body shapes (d8ctl#36): a body must satisfy one. Empty = no check.
    BodyVariant[] variants;
    /// Typed path + query parameters (d8ctl#39), in spec order.
    ParamField[] params;
    /// ` ~ "`x-cli.table.columns`" ~ ` (d8ctl#44): dotted item paths for ` ~ "`--output=table`" ~ `.
    string[] tableColumns;
    /// Their headers (parallel; empty = the path itself).
    string[] tableHeaders;
    /// ` ~ "`multi`" ~ ` targets: the whole envelope's fields (the row ` ~ "`--output=table`" ~ ` renders).
    ResponseField[] tableFields;
    /// The success response declares only non-JSON media: no ` ~ "`--output=table`" ~ `.
    bool nonJsonResponse;
    /// The envelope's only open-object array: the table's rows (` ~ "`--fields`" ~ ` keeps ` ~ "`object`" ~ `).
    string tableSelection;
    /// ` ~ "`x-idempotency-key`" ~ ` (d8ctl#42); ` ~ "`fields`" ~ ` empty = none.
    IdempotencyKey idempotency;
}

/// ` ~ "`x-idempotency-key`" ~ ` (d8ctl#42): the input holding the key and the resolved
/// lookup operation that says whether a request with that key was applied.
struct IdempotencyKey
{
    /// Key selectors in preference order (d8ctl#64); dotted ones walk the body.
    string[] fields;
    string lookup;
    string lookupParam;
    string lookupMethod;
    string lookupPath;
    bool lookupParamInPath;
    string lookupKind;
    bool lookupRootServer;
    /// Per fields entry: a dotted walk into the body (true) or an exact input name (false).
    bool[] nested;
}

/// A path or query parameter (d8ctl#39). ` ~ "`location`" ~ ` is ` ~ "`path` or `query`" ~ `;
/// ` ~ "`kind`" ~ ` as for ` ~ "`BodyField`" ~ `; ` ~ "`values`" ~ ` the allowed values (empty = any).
struct ParamField
{
    string name;
    string location;
    string kind;
    bool required;
    string doc;
    string[] values;
    string defaultValue;
    /// A spec example (d8ctl#46): a non-binding hint; empty = none.
    string example;
}

`;

unittest
{
    assert(splitOp("searchProcessInstances") == ["search", "ProcessInstances"]);
    assert(splitOp("getTopology") == ["get", "Topology"]);
    assert(splitOp("unassignUser") == ["unassign", "User"]);
    assert(splitOp("pinClock") == ["pin", "Clock"]);
    assert(splitOp("frobnicateThing") == ["frobnicate", "Thing"]);
    assert(splitOp("get") == ["get", "get"]);
    assert(kebab("ProcessInstances") == "process-instances");
    assert(kebab("--a_b--") == "a-b");
    assert(firstSentence("Hello <b>world</b>.  More text.") == "Hello world.");
    assert(firstSentence("") == "");
    // #23: abbreviations do not end a sentence.
    assert(firstSentence("An npm name (e.g. `pkg`) to use. More.") == "An npm name (e.g. `pkg`) to use.");
    assert(firstSentence("One, i.e. two. Three.") == "One, i.e. two.");
    assert(firstSentence("Ends with etc.") == "Ends with etc.");
    assert(firstSentence("A vs. B. C.") == "A vs. B.");
    assert(firstSentence("Version 1.2. Next.") == "Version 1.2.");
    assert(cleanDoc("a <b>b</b>\n  c. d.") == "a b c. d.");
}

/// A small non-Camunda spec, no metadata: the model still builds.
unittest
{
    enum petstore = `{
      "openapi": "3.0.3",
      "info": {"title": "Pets", "version": "1"},
      "servers": [{"url": "https://pets.example/api"}],
      "paths": {
        "/pets": {
          "get": {
            "operationId": "listPets",
            "summary": " List pets ",
            "parameters": [
              {"name": "limit", "in": "query"},
              {"$ref": "#/components/parameters/Owner"}
            ],
            "responses": {"200": {"description": "ok",
              "content": {"application/json": {"schema": {"type": "array"}}}}}
          },
          "post": {
            "operationId": "createPet",
            "x-added-in-version": "1.2",
            "requestBody": {"content": {"application/json": {"schema": {"$ref": "#/components/schemas/NewPet"}}}},
            "responses": {"201": {"description": "created",
              "content": {"application/json": {"schema": {"$ref": "#/components/schemas/Pet"}}}}}
          }
        },
        "/pets/{petId}": {
          "parameters": [{"name": "petId", "in": "path", "required": true}],
          "delete": {"operationId": "deletePet", "responses": {"204": {"description": "gone"}}},
          "put": {
            "operationId": "updatePet",
            "requestBody": {"content": {"application/json": {"schema": {
              "type": "object", "required": ["name"],
              "properties": {"name": {"type": "string", "description": "New name. Ignored rest."},
                             "help": {"type": "string"}}}}}},
            "responses": {"200": {"description": "ok"}}
          }
        },
        "/health": {"get": {"responses": {"200": {"description": "ok"}}}}
      },
      "components": {
        "parameters": {"Owner": {"name": "owner", "in": "query", "required": true}},
        "schemas": {
          "Pet": {"allOf": [{"$ref": "#/components/schemas/NewPet"},
                            {"type": "object", "properties": {"id": {"type": "integer"}}}]},
          "NewPet": {"type": "object", "required": ["name"],
            "properties": {"name": {"type": "string"},
                           "tag": {"$ref": "#/components/schemas/Tag"},
                           "meta": {"type": "object"}}},
          "Tag": {"type": "string", "enum": ["a", "b"]}
        }
      }
    }`;
    auto cat = buildCatalog(petstore, null, "pets");
    assert(cat.specHash == "");
    assert(cat.commands.length == 5);

    auto list = cat.commands[0];
    assert(list.operationId == "listPets" && list.namespace == "pets");
    assert(list.resource == "pets" && list.verb == "list" && list.method == "GET");
    assert(list.summary == "List pets" && list.kind == "json" && !list.hasBody);
    assert(list.requiredQuery == ["owner"] && list.optionalQuery == ["limit"]);
    assert(!list.rootServer);
    assert(list.params.length == 2 && list.params[0].name == "limit" && list.params[0].kind == "string");
    assert(list.params[1].name == "owner" && list.params[1].required && list.params[1].location == "query");

    auto create = cat.commands[1];
    assert(create.verb == "create" && create.resource == "pet" && create.addedInVersion == "1.2");
    assert(create.hasBody && create.kind == "json");
    assert(create.bodyFields == [
        ModelField("name", "string", true, ""),
        ModelField("tag", "string", false, "", ["a", "b"]), // $ref enum
        ModelField("meta", "json", false, ""),
    ]);

    auto del = cat.commands[2];
    assert(del.verb == "delete" && del.kind == "void" && del.pathParams == ["petId"]);

    auto update = cat.commands[3];
    assert(update.kind == "text");
    // #23: the model keeps the whole description; help shortens it for display.
    assert(update.bodyFields == [ModelField("name", "string", true, "New name. Ignored rest.")]);

    assert(cat.commands[4].operationId == "getHealth");
    assert(cat.commands[4].verb == "get" && cat.commands[4].resource == "health");

    const src = renderCatalogModule(cat, "test");
    assert(src.startsWith("/// Generated by test — DO NOT EDIT.\n"));
    assert(src.indexOf("enum catalogOperationCount = 5;") >= 0);
}

/// Errors are exceptions, not exits.
unittest
{
    import std.exception : assertThrown;

    assertThrown!OpenApiException(buildCatalog(`{"paths": `));
    assertThrown!SpecModelException(buildCatalog(`{"servers": [{"url": "http://h/v2"}],
        "paths": {"/x": {"servers": [{"url": "http://h/other"}],
        "get": {"operationId": "getX", "responses": {}}}}}`));
}

/// x-cli: explicit naming, operator audience, exclude, positional.
unittest
{
    import std.exception : assertThrown;

    enum spec = `{
      "paths": {
        "/status": {"get": {"operationId": "listActivePrs",
          "x-cli": {"command": ["status", "show"]},
          "responses": {"200": {"description": "ok"}}}},
        "/dispatch": {"post": {"operationId": "dispatchDeliveryGraph",
          "x-mcp": {"exclude": true},
          "responses": {"200": {"description": "ok"}}}},
        "/cancel": {"post": {"operationId": "cancelPrRun",
          "x-cli": {"command": ["pr", "cancel"], "audience": "operator"},
          "x-mcp": {"exclude": true},
          "responses": {"200": {"description": "ok"}}}},
        "/internal": {"post": {"operationId": "agentCompleteEscalation",
          "x-cli": {"exclude": true},
          "responses": {"200": {"description": "ok"}}}},
        "/library/{id}": {"get": {"operationId": "getLibraryEntry",
          "x-cli": {"positional": ["id"]},
          "parameters": [{"name": "id", "in": "path", "required": true}],
          "responses": {"200": {"description": "ok"}}}}
      }
    }`;
    auto cat = buildCatalog(spec, null, "nwf");
    assert(cat.commands.length == 4); // agentCompleteEscalation excluded

    auto status = cat.commands[0];
    assert(status.resource == "status" && status.verb == "show");
    assert(status.paths == [["status", "show"]]);
    assert(!status.operatorOnly);

    auto dispatch = cat.commands[1];
    assert(dispatch.resource == "delivery-graph" && dispatch.verb == "dispatch");
    assert(dispatch.operatorOnly); // x-mcp exclude, no x-cli

    auto cancel = cat.commands[2];
    assert(cancel.resource == "pr" && cancel.verb == "cancel");
    assert(cancel.operatorOnly); // explicit audience wins (x-cli present)

    auto entry = cat.commands[3];
    assert(entry.positional == ["id"] && !entry.operatorOnly);

    // Validation: unknown keys, non-kebab/empty command, bad positional.
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-cli": {"nope": 1}, "responses": {}}}}}`));
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-cli": {"command": ["Not Kebab"]}, "responses": {}}}}}`));
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-cli": {"command": []}, "responses": {}}}}}`));
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-cli": {"command": ""}, "responses": {}}}}}`));
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-cli": {"positional": "id"}, "responses": {}}}}}`));
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-cli": {"exclude": "yes"}, "responses": {}}}}}`));
    // x-cli.table (d8ctl#44) fails closed on malformed hints.
    foreach (bad; [`{"columns": []}`, `{"columns": "a"}`, `{"cols": ["a"]}`, `{"columns": ["a..b"]}`,
            `{"columns": [1]}`, `{"columns": [{"header": "H"}]}`, `{"columns": [{"path": "a", "x": 1}]}`,
            `{"columns": [{"path": "a", "header": 2}]}`, `[]`])
        assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
            {"operationId": "getX", "x-cli": {"table": ` ~ bad ~ `}, "responses": {}}}}}`, null, "t"));
    // The pre-ADR-0068 string form is rejected with a clear message.
    try
    {
        buildCatalog(`{"paths": {"/x": {"get": {"operationId": "getX",
            "x-cli": {"command": "status show"}, "responses": {}}}}}`);
        assert(0);
    }
    catch (SpecModelException e)
        assert(e.msg.indexOf("array of kebab-case words") >= 0, e.msg);
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-cli": {"command": ["ok", 1]}, "responses": {}}}}}`));
    // Aliases: word arrays, need a command, and share the path namespace.
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-cli": {"aliases": [["a", "b"]]}, "responses": {}}}}}`));
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-cli": {"command": ["a", "b"], "aliases": ["a b"]}, "responses": {}}}}}`));
    // Duplicate paths are ambiguous; a path that prefixes another is a
    // command that is also a group (nwf: `guide`, `guide skill`).
    assertThrown!SpecModelException(buildCatalog(`{"paths": {
        "/x": {"get": {"operationId": "getX", "x-cli": {"command": ["a", "b"]}, "responses": {}}},
        "/y": {"get": {"operationId": "getY", "x-cli": {"command": ["a", "b"]}, "responses": {}}}}}`));
    assertThrown!SpecModelException(buildCatalog(`{"paths": {
        "/x": {"get": {"operationId": "getX", "x-cli": {"command": ["a", "b"]}, "responses": {}}},
        "/y": {"get": {"operationId": "getY", "x-cli": {"command": ["z"], "aliases": [["a", "b"]]},
          "responses": {}}}}}`));
    assert(buildCatalog(`{"paths": {
        "/x": {"get": {"operationId": "getX", "x-cli": {"command": ["a"]}, "responses": {}}},
        "/y": {"get": {"operationId": "getY", "x-cli": {"command": ["a", "b"]}, "responses": {}}}}}`)
        .commands.length == 2);
    assert(buildCatalog(`{"paths": {
        "/x": {"get": {"operationId": "getX", "x-cli": {"command": ["a", "b", "c"]}, "responses": {}}},
        "/y": {"get": {"operationId": "getY", "x-cli": {"command": ["z"], "aliases": [["a", "b"]]},
          "responses": {}}}}}`).commands.length == 2);
    // A derived name equal to an explicit path yields to it, in either spec
    // order (bundler rule, #50): the derived one takes the whole operationId.
    foreach (yspec; [`{"paths": {
        "/x": {"get": {"operationId": "getStatus", "responses": {}}},
        "/y": {"get": {"operationId": "getY", "x-cli": {"command": ["status", "get"]}, "responses": {}}}}}`,
        `{"paths": {
        "/y": {"get": {"operationId": "getY", "x-cli": {"command": ["status", "get"]}, "responses": {}}},
        "/x": {"get": {"operationId": "getStatus", "responses": {}}}}}`])
    {
        auto yc = buildCatalog(yspec);
        foreach (c; yc.commands)
            assert(c.operationId == "getStatus" ? c.resource == "get-status" : c.resource == "status");
    }
    // 3+ word paths and aliases are kept as authored.
    auto deep = buildCatalog(`{"paths": {"/x": {"get": {"operationId": "getX",
        "x-cli": {"command": ["pr", "run", "cancel"], "aliases": [["cancel", "run"]]},
        "responses": {}}}}}`, null, "nwf");
    assert(deep.commands[0].paths == [["pr", "run", "cancel"], ["cancel", "run"]]);
    assert(deep.commands[0].resource == "pr run" && deep.commands[0].verb == "cancel");
    // Unsupported audience fails closed (a typo must not publish the op).
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-cli": {"audience": "operater"}, "x-mcp": {"exclude": true},
        "responses": {}}}}}`));
    // Variadic last positional (d8ctl#69): kept inline as `name...`; only on
    // the last entry, and only bound to an array body field.
    enum vdoc = `{"paths": {"/b": {"post": {"operationId": "startBatch",
        "x-cli": {"positional": %s}, "requestBody": {"content": {"application/json": {"schema":
          {"type": "object", "properties": {"n": {"type": "string"},
           "issues": {"type": "array", "items": {"type": "string"}}}}}}}, "responses": {}}}}}`;
    {
        import std.format : format;

        assert(buildCatalog(format(vdoc, `["n", "issues..."]`)).commands[0].positional == ["n", "issues..."]);
        assertThrown!SpecModelException(buildCatalog(format(vdoc, `["issues...", "n"]`)));
        assertThrown!SpecModelException(buildCatalog(format(vdoc, `["n..."]`)));
        assertThrown!SpecModelException(buildCatalog(format(vdoc, `["..."]`)));
        assert(isVariadicPositional("xs...") && !isVariadicPositional("xs") && positionalName("xs...") == "xs");

        // The field's schema must accept an array; the `json` flag kind alone
        // (objects, unions, untyped) is not enough.
        enum fdoc = `{"openapi": "3.1.0", "paths": {"/b": {"post": {"operationId": "startBatch",
            "x-cli": {"positional": ["f..."]}, "requestBody": {"content": {"application/json": {"schema":
              {"type": "object", "properties": {"f": %s}}}}}, "responses": {}}}},
            "components": {"schemas": {"Obj": {"type": "object"},
              "Arr": {"type": "array", "items": {"type": "string"}},
              "Loop": {"allOf": [{"$ref": "#/components/schemas/Loop"}]}}}}`;
        foreach (bad; [`{"type": "object"}`, `{"type": "object", "properties": {"a": {"type": "string"}}}`,
            `{"properties": {"a": {"type": "string"}}}`, `{"$ref": "#/components/schemas/Obj"}`,
            `{"allOf": [{"$ref": "#/components/schemas/Obj"}]}`, `{"type": ["object", "null"]}`,
            `{"oneOf": [{"type": "object"}, {"type": "string"}]}`, `{}`,
            `{"type": "object", "items": {"type": "string"}}`, `{"$ref": "#/components/schemas/Loop"}`])
            assertThrown!SpecModelException(buildCatalog(format(fdoc, bad)), bad);
        foreach (good; [`{"type": "array"}`, `{"$ref": "#/components/schemas/Arr"}`,
            `{"allOf": [{"$ref": "#/components/schemas/Arr"}]}`, `{"type": ["array", "null"]}`,
            `{"anyOf": [{"$ref": "#/components/schemas/Arr"}, {"type": "null"}]}`,
            `{"oneOf": [{"type": "string"}, {"type": "array", "items": {"type": "string"}}]}`,
            `{"items": {"type": "string"}}`, `{"items": {"type": "string"}, "enum": [["a"], ["b"]]}`])
        {
            auto gc = buildCatalog(format(fdoc, good)).commands[0];
            assert(gc.positional == ["f..."], good);
            // The array reaches dispatch as JSON, never as a quoted string.
            assert(gc.bodyFields[0].kind == "json", good ~ " -> " ~ gc.bodyFields[0].kind);
        }
    }
    // Positional: unknown name, duplicate name, unbound path parameter.
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-cli": {"positional": ["nope"]}, "responses": {}}}}}`));
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x/{a}": {"get":
        {"operationId": "getX", "x-cli": {"positional": ["a", "a"]},
        "parameters": [{"name": "a", "in": "path", "required": true}], "responses": {}}}}}`));
    assertThrown!SpecModelException(buildCatalog(`{"paths": {"/x/{a}/{b}": {"get":
        {"operationId": "getX", "x-cli": {"positional": ["a"]},
        "parameters": [{"name": "a", "in": "path", "required": true},
          {"name": "b", "in": "path", "required": true}], "responses": {}}}}}`));
    // Positional may name a query parameter.
    auto q = buildCatalog(`{"paths": {"/x": {"get": {"operationId": "getX",
        "x-cli": {"positional": ["q"]},
        "parameters": [{"name": "q", "in": "query"}], "responses": {}}}}}`, null, "nwf");
    assert(q.commands[0].positional == ["q"]);

    // An explicit path/alias may not equal or prefix a derived command
    // (either order), whatever the declaration order.
    foreach (alias_; [`["status", "get"]`, `["get", "status"]`, `["status"]`, `["get"]`])
    {
        const post = `"/s2": {"post": {"operationId": "poke", "x-cli": {"command": ["poke"],
            "aliases": [` ~ alias_ ~ `]}, "responses": {}}}`;
        const get_ = `"/s": {"get": {"operationId": "getStatus", "responses": {}}}`;
        assertThrown!SpecModelException(buildCatalog(`{"paths": {` ~ get_ ~ `, ` ~ post ~ `}}`, null, "t"), alias_);
        assertThrown!SpecModelException(buildCatalog(`{"paths": {` ~ post ~ `, ` ~ get_ ~ `}}`, null, "t"), alias_);
    }
    // A sibling path that shares only a first word is fine.
    buildCatalog(`{"paths": {"/s": {"get": {"operationId": "getStatus", "responses": {}}},
        "/s2": {"post": {"operationId": "poke", "x-cli": {"command": ["status", "poke"]}, "responses": {}}}}}`, null, "t");

    // x-mcp: false also excludes (the MCP surface's off switch).
    auto mcpOff = buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-mcp": false, "responses": {}}}}}`, null, "nwf");
    assert(mcpOff.commands[0].operatorOnly);
    // A table-only x-cli hint keeps the x-mcp operator-only default (#44).
    auto mcpTable = buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-mcp": false, "x-cli": {"table": {"columns": ["a"]}}, "responses": {}}}}}`,
        null, "nwf");
    assert(mcpTable.commands[0].operatorOnly);
    auto mcpExcl = buildCatalog(`{"paths": {"/x": {"get":
        {"operationId": "getX", "x-mcp": {"exclude": true}, "x-cli": {"table": {"columns": ["a"]}},
         "responses": {}}}}}`, null, "nwf");
    assert(mcpExcl.commands[0].operatorOnly);
}

/// Review regressions: response order, type unions, required merge, nested allOf, ref limit, collisions.
unittest
{
    import std.exception : assertThrown;

    enum spec = `{
      "paths": {
        "/a": {"get": {"operationId": "getA", "responses": {
          "204": {"description": "none"},
          "200": {"description": "ok", "content": {"application/json": {"schema": {"type": "object"}}}}}}},
        "/b": {"get": {"operationId": "getB", "responses": {
          "200": {"description": "ok", "content": {"application/json": {"schema": {"type": "object"}}}},
          "204": {"description": "none"}}}},
        "/c": {"post": {"operationId": "createC",
          "requestBody": {"$ref": "#/components/requestBodies/C"},
          "responses": {"204": {"description": "none"}}}}
      },
      "components": {
        "requestBodies": {"C": {"content": {"application/json": {"schema": {"allOf": [
          {"$ref": "#/components/schemas/RequiredName"},
          {"properties": {"name": {"type": "string"}, "u": {"type": ["string", "null"]}}},
          {"allOf": [{"properties": {"deep": {"type": "integer"}}, "required": ["deep"]}]}
        ]}}}}},
        "schemas": {"RequiredName": {"required": ["name"]}}
      }
    }`;
    auto spec_ = new Spec(parseJson(spec), null);
    spec_.limits.maxRefChain = 1;
    auto cat = buildCatalog(spec_);
    assert(cat.commands[0].kind == "json");
    assert(cat.commands[1].kind == "json");
    assert(cat.commands[2].bodyFields == [
        ModelField("name", "string", true, ""),
        ModelField("u", "json", false, ""),
        ModelField("deep", "integer", true, ""),
    ]);

    assertThrown!SpecModelException(buildCatalog(`{"paths": {
        "/foo-bar": {"get": {"responses": {}}},
        "/foo_bar": {"get": {"responses": {}}},
        "/foo/bar": {"get": {"responses": {}}}}}`));
}

unittest
{
    import std.exception : assertThrown;

    enum spec = `{
      "paths": {
        "/t": {"get": {"operationId": "getT", "responses": {
          "204": {"description": "none"},
          "200": {"description": "ok", "content": {"text/plain": {"schema": {"type": "string"}}}}}}},
        "/r": {"post": {"operationId": "createR",
          "requestBody": {"content": {"application/json": {"schema": {
            "$ref": "#/components/schemas/R", "required": ["a"],
            "properties": {"extra": {"type": "boolean"}}}}}},
          "responses": {"204": {"description": "none"}}}}
      },
      "components": {"schemas": {"R": {"properties": {
        "a": {"type": "string"}, "profile": {"type": "string"}, "header": {"type": "string"},
        "camundaRestAddress": {"type": "string"}}}}}
    }`;
    auto cat = buildCatalog(spec);
    assert(cat.commands[0].kind == "text");
    assert(cat.commands[1].bodyFields == [
        ModelField("a", "string", true, ""),
        ModelField("extra", "boolean", false, ""),
    ]);

    assertThrown!SpecModelException(buildCatalog(`{"paths": {
        "/p": {"get": {"operationId": "ping", "responses": {}}},
        "/q": {"get": {"operationId": "PING", "responses": {}}}}}`));

    // `2XX` range keys are successes; a JSON `2XX` beats an empty 204.
    auto ranged = buildCatalog(`{"paths": {"/x": {"get": {"operationId": "getX", "responses": {
        "204": {"description": "none"},
        "2XX": {"description": "ok", "content": {"application/json": {"schema": {"type": "object"}}}}}}}}}`);
    assert(ranged.commands[0].kind != "void" && ranged.commands[0].kind != "text");
}

unittest
{
    // Relative server URLs: `api` top-level + `/` per-operation is a root server.
    auto cat = buildCatalog(`{"servers": [{"url": "api"}], "paths": {
      "/health": {"get": {"operationId": "getHealth", "servers": [{"url": "/"}],
        "responses": {"200": {"description": "ok"}}}},
      "/x": {"get": {"operationId": "getX", "responses": {"200": {"description": "ok"}}}}}}`,
        null, "t");
    foreach (c; cat.commands)
        assert(c.rootServer == (c.operationId == "getHealth"), c.operationId);

    // Server-variable defaults apply before comparing: `/{version}` (v1) == `/v1`.
    auto vcat = buildCatalog(`{"servers": [{"url": "/{version}", "variables": {"version": {"default": "v1"}}}],
      "paths": {"/x": {"get": {"operationId": "getX", "servers": [{"url": "/v1"}],
        "responses": {"200": {"description": "ok"}}}}}}`, null, "t");
    assert(!vcat.commands[0].rootServer);
}

/// Object unions become flags (nwf's ConvergenceStart: `pr` or `url`).
unittest
{
    auto cat = buildCatalog(`{"paths": {
      "/start": {"post": {"operationId": "startLoop",
        "requestBody": {"required": true, "content": {"application/json": {"schema": {"oneOf": [
          {"type": "object", "required": ["pr", "mode"], "properties": {
            "pr": {"type": "string", "description": "PR reference."},
            "mode": {"type": "string"}, "rounds": {"type": "integer"}}},
          {"type": "object", "required": ["url", "mode"], "properties": {
            "url": {"type": "string"}, "mode": {"type": "string"},
            "rounds": {"type": "string"}}}]}}}},
        "responses": {"200": {"description": "ok"}}}},
      "/shared": {"post": {"operationId": "startShared",
        "requestBody": {"content": {"application/json": {"schema": {"anyOf": [
          {"allOf": [{"$ref": "#/components/schemas/Base"}, {"properties": {"a": {"type": "string"}}}]},
          {"allOf": [{"$ref": "#/components/schemas/Base"}, {"properties": {"b": {"type": "string"}}}]}]}}}},
        "responses": {"200": {"description": "ok"}}}},
      "/mixed": {"post": {"operationId": "startMixed",
        "requestBody": {"content": {"application/json": {"schema": {"oneOf": [
          {"type": "string"}, {"type": "object", "properties": {"x": {"type": "string"}}}]}}}},
        "responses": {"200": {"description": "ok"}}}}},
      "components": {"schemas": {"Base": {"type": "object", "required": ["tenant"],
        "properties": {"tenant": {"type": "string"}}}}}}`);
    assert(cat.commands[0].bodyFields == [
        ModelField("pr", "string", false, "PR reference."),
        ModelField("mode", "string", true, ""),
        ModelField("rounds", "integer", false, ""),
        ModelField("url", "string", false, ""),
    ], "every variant's fields; required only when every variant requires it; first declaration wins");
    // Each shape's own required set (d8ctl#36); untitled shapes are named by their own fields.
    assert(cat.commands[0].variants == [ModelVariant("by pr", ["pr", "mode"]),
        ModelVariant("by url", ["url", "mode"])]);
    // Both variants see the shared base (own `seen` per variant).
    assert(cat.commands[1].bodyFields == [
        ModelField("tenant", "string", true, ""),
        ModelField("a", "string", false, ""),
        ModelField("b", "string", false, ""),
    ]);
    // A non-object variant: --body only.
    assert(cat.commands[2].bodyFields.length == 0);
    assert(cat.commands[2].variants.length == 0);
}

/// A shape that requires nothing satisfies any body: no variant check.
unittest
{
    auto cat = buildCatalog(`{"paths": {"/x": {"post": {"operationId": "makeX",
      "requestBody": {"content": {"application/json": {"schema": {"oneOf": [
        {"title": "X by name", "type": "object", "required": ["name"], "properties": {"name": {"type": "string"}}},
        {"title": "X by nothing", "type": "object", "properties": {"tag": {"type": "string"}}}]}}}},
      "responses": {"200": {"description": "ok"}}}}}}`, null, "t");
    assert(cat.commands[0].bodyFields.length == 2);
    assert(cat.commands[0].variants.length == 0);
}

/// Response field selection (#21): target derivation per response shape.
unittest
{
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
            {"schema": {"$ref": "#/components/schemas/Status"}}}}}}},
        "/plain": {"get": {"operationId": "getPlain",
          "responses": {"200": {"description": "ok", "content": {"application/json":
            {"schema": {"type": "string"}}}}}}},
        "/empty": {"get": {"operationId": "deleteThing",
          "responses": {"204": {"description": "gone"}}}}
      },
      "components": {"schemas": {
        "SearchResult": {"type": "object", "properties": {
          "items": {"type": "array", "items": {"$ref": "#/components/schemas/Thing"}},
          "page": {"type": "object", "properties": {
            "totalItems": {"type": "integer"}, "limit": {"type": "integer"}}}}},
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
    auto cat = buildCatalog(spec, null, "t");

    // One array-of-objects property → items target: the envelope's fields are
    // selectable (`page.totalItems` validates against `page`), and the array
    // carries the item fields as its children (`items.spec.name`).
    auto search = cat.commands[0];
    assert(search.responseTarget == "items");
    assert(search.selection == "items");
    assert(search.responseFields.map!(f => f.name).array == ["items", "page"]);
    assert(search.responseFields[0].children.map!(f => f.name).array == ["key", "state", "spec"]);
    assert(search.responseFields[0].children[2].children.map!(f => f.name).array == ["name"]);
    assert(search.responseFields[1].children.map!(f => f.name).array == ["totalItems", "limit"]);

    // A bare array → each item is trimmed.
    auto list = cat.commands[1];
    assert(list.responseTarget == "array");
    assert(list.responseFields.map!(f => f.name).array == ["key", "state", "spec"]);
    assert(list.responseFields[2].children.map!(f => f.name).array == ["name"]);

    // A plain object → the object itself is trimmed; nested names ride along.
    auto one = cat.commands[2];
    assert(one.responseTarget == "object");
    assert(one.responseFields.map!(f => f.name).array == ["key", "state", "spec"]);

    // Two arrays of objects → multi: the fields are the array names, the
    // children their item fields (nwf status: prs + deliveries).
    auto status = cat.commands[3];
    assert(status.responseTarget == "multi");
    assert(status.responseFields.map!(f => f.name).array == ["prs", "deliveries"]);
    assert(status.responseFields[0].children.map!(f => f.name).array == ["prKey", "status"]);
    assert(status.responseFields[1].children.map!(f => f.name).array == ["id"]);

    // A scalar JSON response and a 204 have no selection target.
    assert(cat.commands[4].responseTarget == "");
    assert(cat.commands[5].responseTarget == "");
}

/// Response selection edge cases (#21 review): object-only unions contribute
/// fields, a `$ref` with sibling keywords keeps both, and `allOf` type
/// resolution never consumes the visited set property enumeration needs.
unittest
{
    enum spec = `{
      "paths": {
        "/wait": {"post": {"operationId": "searchWaitStates",
          "responses": {"200": {"description": "ok", "content": {"application/json":
            {"schema": {"$ref": "#/components/schemas/WaitStateQueryResult"}}}}}}},
        "/merged": {"get": {"operationId": "getMerged",
          "responses": {"200": {"description": "ok", "content": {"application/json":
            {"schema": {"$ref": "#/components/schemas/Base", "properties": {
              "extra": {"type": "string"}}}}}}}}},
        "/composed": {"get": {"operationId": "getComposed",
          "responses": {"200": {"description": "ok", "content": {"application/json":
            {"schema": {"$ref": "#/components/schemas/Composed"}}}}}}},
        "/unionarray": {"get": {"operationId": "getUnionArray",
          "responses": {"200": {"description": "ok", "content": {"application/json":
            {"schema": {"$ref": "#/components/schemas/UnionArrayResult"}}}}}}}
      },
      "components": {"schemas": {
        "WaitStateQueryResult": {"type": "object", "properties": {
          "items": {"type": "array", "items": {"$ref": "#/components/schemas/WaitState"}}}},
        "WaitState": {"type": "object", "properties": {
          "key": {"type": "string"},
          "details": {"oneOf": [
            {"$ref": "#/components/schemas/JobDetails"},
            {"$ref": "#/components/schemas/TimerDetails"}]}}},
        "JobDetails": {"type": "object", "properties": {"jobKey": {"type": "string"}}},
        "TimerDetails": {"type": "object", "properties": {"dueDate": {"type": "string"}}},
        "Base": {"type": "object", "properties": {"baseField": {"type": "string"}}},
        "Composed": {"allOf": [{"$ref": "#/components/schemas/Base"}]},
        "UnionArrayResult": {"type": "object", "properties": {
          "rows": {"oneOf": [
            {"type": "array", "items": {"type": "object", "properties": {
              "a": {"type": "string"}}}},
            {"type": "null"}]}}}
      }}}`;
    auto cat = buildCatalog(spec, null, "t");

    // An object-only oneOf is an object with the union's fields:
    // `details.jobKey` / `details.dueDate` are selectable.
    auto wait = cat.commands[0];
    assert(wait.responseTarget == "items");
    assert(wait.selection == "items");
    auto itemFields = wait.responseFields[0].children;
    assert(itemFields.map!(f => f.name).array == ["key", "details"]);
    assert(itemFields[1].kind == "object");
    assert(itemFields[1].children.map!(f => f.name).array == ["jobKey", "dueDate"]);

    // A `$ref` with sibling `properties` (OpenAPI 3.1) selects both.
    auto merged = cat.commands[1];
    assert(merged.responseTarget == "object");
    assert(merged.responseFields.map!(f => f.name).array == ["baseField", "extra"]);

    // `allOf: [{$ref: Base}]` with no own `type`: resolving the type must not
    // mark `Base` visited for the property enumeration.
    auto composed = cat.commands[2];
    assert(composed.responseTarget == "object");
    assert(composed.responseFields.map!(f => f.name).array == ["baseField"]);

    // An array declared inside a union variant is found as a selection target.
    auto ua = cat.commands[3];
    assert(ua.responseTarget == "items");
    assert(ua.selection == "rows");
    assert(ua.responseFields[0].children.map!(f => f.name).array == ["a"]);
}

/// Metadata without a component reference recovers the operation's inline
/// response schema from the bundled paths (listRuntimeBackups-style arrays).
unittest
{
    enum spec = `{
      "paths": {
        "/backups": {"get": {"operationId": "listBackups",
          "responses": {"200": {"description": "ok", "content": {"application/json":
            {"schema": {"type": "array", "items": {"type": "object", "properties": {
              "backupId": {"type": "integer"}, "state": {"type": "string"}}}}}}}}}},
        "/def.xml": {"get": {"operationId": "getDefXml",
          "responses": {"200": {"description": "ok", "content": {"application/xml":
            {"schema": {"type": "string"}}}}}}}
      },
      "components": {"schemas": {}}}`;
    enum meta = `{"operations": [
      {"operationId": "listBackups", "method": "get", "path": "/backups", "successStatus": "200",
       "cli": {"resource": "backups", "verb": "list", "command": ["backups", "list"], "aliases": [], "audience": "public", "positional": []}},
      {"operationId": "getDefXml", "method": "get", "path": "/def.xml", "successStatus": "200",
       "cli": {"resource": "def-xml", "verb": "get", "command": ["def-xml", "get"], "aliases": [], "audience": "public", "positional": []}}]}`;
    auto cat = buildCatalog(spec, meta, "t");
    // The inline array-of-objects schema is recovered: json + array target.
    assert(cat.commands[0].kind == "json");
    assert(cat.commands[0].responseTarget == "array");
    assert(cat.commands[0].responseFields.map!(f => f.name).array == ["backupId", "state"]);
    // No JSON content in the response: still text, --fields does not apply.
    assert(cat.commands[1].kind == "text");
    assert(cat.commands[1].responseTarget == "");
}

/// `--fields` is a reserved flag: a body property named `fields` never
/// becomes a generated body flag (it is supplied through --body).
unittest
{
    auto cat = buildCatalog(`{"paths": {"/x": {"post": {"operationId": "doX",
        "requestBody": {"content": {"application/json": {"schema": {"type": "object",
          "required": ["fields"], "properties": {
            "fields": {"type": "string"}, "note": {"type": "string"}}}}}},
        "responses": {"200": {"description": "ok"}}}}}}`, null, "t");
    assert(cat.commands[0].bodyFields.map!(f => f.name).array == ["note"]);
}

/// A compact spec whose properties fan out to the next component (2^N
/// response fields) or nest beyond the depth cap fails closed instead of
/// hanging or exhausting memory (#21).
unittest
{
    import std.conv : to;
    import std.exception : assertThrown;

    string schemas;
    foreach (i; 0 .. 40)
        schemas ~= `"S` ~ i.to!string ~ `": {"type": "object", "properties": {`
            ~ `"a": {"$ref": "#/components/schemas/S` ~ (i + 1).to!string ~ `"},`
            ~ `"b": {"$ref": "#/components/schemas/S` ~ (i + 1).to!string ~ `"}}},`;
    schemas ~= `"S40": {"type": "object", "properties": {"x": {"type": "string"}}}`;
    const spec = `{"paths": {"/x": {"get": {"operationId": "getX", "responses": {"200": {
        "description": "ok", "content": {"application/json": {"schema":
        {"$ref": "#/components/schemas/S0"}}}}}}}}, "components": {"schemas": {` ~ schemas ~ `}}}`;
    enum meta = `{"operations": [{"operationId": "getX", "method": "get", "path": "/x",
        "successStatus": "200", "successResponseSchemaRef": "S0",
        "cli": {"resource": "x", "verb": "get", "command": ["x", "get"], "aliases": [], "audience": "public", "positional": []}}]}`;
    assertThrown!OpenApiLimitException(buildCatalog(spec, meta, "t"));

    // A long acyclic single-property chain exceeds the cumulative depth cap.
    string chain;
    foreach (i; 0 .. 300)
        chain ~= `"C` ~ i.to!string ~ `": {"type": "object", "properties": {"n": {"$ref": "#/components/schemas/C`
            ~ (i + 1).to!string ~ `"}}},`;
    chain ~= `"C300": {"type": "object", "properties": {"x": {"type": "string"}}}`;
    const spec2 = `{"paths": {"/x": {"get": {"operationId": "getX", "responses": {"200": {
        "description": "ok", "content": {"application/json": {"schema":
        {"$ref": "#/components/schemas/C0"}}}}}}}}, "components": {"schemas": {` ~ chain ~ `}}}`;
    enum meta2 = `{"operations": [{"operationId": "getX", "method": "get", "path": "/x",
        "successStatus": "200", "successResponseSchemaRef": "C0",
        "cli": {"resource": "x", "verb": "get", "command": ["x", "get"], "aliases": [], "audience": "public", "positional": []}}]}`;
    assertThrown!OpenApiLimitException(buildCatalog(spec2, meta2, "t"));
}

/// Typed path + query parameters (d8ctl#39): kind, description, enum (inline,
/// `$ref`, array items), default; path-level parameters with operation-level
/// overrides.
unittest
{
    enum spec = `{
      "openapi": "3.1.0", "info": {"title": "t", "version": "1"},
      "paths": {
        "/things/{id}": {
          "parameters": [
            {"name": "id", "in": "path", "required": true, "description": "The thing. More text.",
             "schema": {"type": "integer"}},
            {"name": "state", "in": "query", "schema": {"type": "string"}}
          ],
          "get": {
            "operationId": "getThing",
            "parameters": [
              {"name": "state", "in": "query", "description": "Filter by state.",
               "schema": {"type": "string", "enum": ["open", "closed"], "default": "open"}},
              {"name": "sort", "in": "query", "schema": {"$ref": "#/components/schemas/Sort"}},
              {"name": "tags", "in": "query", "schema": {"type": "array", "items": {"type": "string", "enum": ["a", "b"]}}},
              {"name": "limit", "in": "query", "required": true, "schema": {"type": "integer", "default": 20}},
              {"name": "subject", "in": "query", "example": "orders", "schema": {"type": "string"}},
              {"name": "kind", "in": "query", "schema": {"type": "string", "examples": ["retry"]}},
              {"name": "prefix", "in": "query", "schema": {"$ref": "#/components/schemas/Prefix"}},
              {"name": "wrapped", "in": "query", "schema": {"allOf": [{"$ref": "#/components/schemas/Prefix"}]}},
              {"name": "own", "in": "query", "schema": {"$ref": "#/components/schemas/Prefix", "example": "mine"}},
              {"name": "loop", "in": "query", "schema": {"$ref": "#/components/schemas/Loop"}},
              {"name": "mixed", "in": "query", "schema": {"$ref": "#/components/schemas/Sort", "allOf": [{"example": "asc"}]}},
              {"name": "X-Trace", "in": "header", "schema": {"type": "string"}}
            ],
            "responses": {"204": {"description": "ok"}}
          }
        }
      },
      "components": {"schemas": {"Sort": {"type": "string", "enum": ["asc", "desc"]},
        "Prefix": {"type": "string", "example": "17567*", "default": "1*"},
        "Loop": {"allOf": [{"$ref": "#/components/schemas/Loop"}]}}}
    }`;
    auto cat = buildCatalog(spec, null, "t");
    auto ps = cat.commands[0].params;
    assert(ps.length == 12, ps.length.to!string);
    assert(ps[0].name == "id" && ps[0].location == "path" && ps[0].required && ps[0].kind == "integer");
    assert(ps[0].doc.startsWith("The thing."));
    // The operation-level `state` replaces the path-level one, in place.
    assert(ps[1].name == "state" && ps[1].values == ["open", "closed"] && ps[1].defaultValue == "open");
    assert(ps[1].doc == "Filter by state." && !ps[1].required);
    assert(ps[2].name == "sort" && ps[2].values == ["asc", "desc"] && ps[2].kind == "string");
    assert(ps[3].name == "tags" && ps[3].kind == "json" && ps[3].values == ["a", "b"]);
    assert(ps[4].name == "limit" && ps[4].required && ps[4].kind == "integer" && ps[4].defaultValue == "20");
    // Spec examples (d8ctl#46): the parameter's, else its schema's; never invented.
    assert(ps[5].name == "subject" && ps[5].example == "orders");
    assert(ps[6].name == "kind" && ps[6].example == "retry");
    assert(ps[1].example == "");
    // Through `$ref` / `allOf`; a sibling next to `$ref` wins; cycles end empty.
    assert(ps[7].name == "prefix" && ps[7].example == "17567*" && ps[7].defaultValue == "1*");
    assert(ps[8].name == "wrapped" && ps[8].example == "17567*" && ps[8].defaultValue == "1*");
    assert(ps[9].name == "own" && ps[9].example == "mine" && ps[9].defaultValue == "1*");
    assert(ps[10].name == "loop" && ps[10].example == "" && ps[10].defaultValue == "");
    // A `$ref` without a value still lets a sibling `allOf` contribute.
    assert(ps[11].name == "mixed" && ps[11].example == "asc");

    auto src = renderCatalogModule(cat, "test");
    assert(src.indexOf(`ParamField("state", "query", "string", false, "Filter by state.", ["open", "closed"], "open", "")`) >= 0);
}

version (unittest) private string repoFile(string[] parts...)
{
    import std.file : readText;
    import std.path : buildPath, dirName;

    return readText(buildPath([__FILE_FULL_PATH__.dirName.dirName.dirName] ~ parts));
}

version (unittest) private string[] strs(J v)
{
    string[] o;
    foreach (w; itemsOf(v))
        o ~= w.isStr ? w.text : pyStr(w.get("name"));
    return o;
}

/// Key-sorted JSON text of `v`, for comparing parsed documents.
version (unittest) private string canon(J v)
{
    import std.algorithm.sorting : sort;

    if (v is null || v.kind == Kind.null_)
        return "null";
    if (v.isStr)
        return jsonQuote(v.text, false);
    if (v.isArr)
        return "[" ~ itemsOf(v).map!(x => canon(x)).join(",") ~ "]";
    if (v.isObj)
    {
        auto ks = keysOf(v).dup;
        ks.sort();
        return "{" ~ ks.map!(k => jsonQuote(k, false) ~ ":" ~ canon(v.fields[k])).join(",") ~ "}";
    }
    return pyStr(v);
}

version (unittest) private J cliJson(const ref CliNaming n)
{
    import std.format : format;

    if (n.none)
        return parseJson("null");
    string arr(const string[] a)
    {
        string[] q;
        foreach (w; a)
            q ~= jsonQuote(w, false);
        return "[" ~ q.join(",") ~ "]";
    }

    string[] al;
    foreach (a; n.aliases)
        al ~= arr(a);
    return parseJson(format!`{"resource":%s,"verb":%s,"command":%s,"aliases":[%s],"audience":%s,"positional":%s}`(
        jsonQuote(n.resource, false), jsonQuote(n.verb, false), arr(n.command), al.join(","),
        jsonQuote(n.audience, false), arr(n.positional)));
}

/// The D naming rule (runtime extensions) against camunda-schema-bundler's
/// shared test vectors, vendored from camunda-schema-bundler 2.6.0
/// `fixtures/cli-naming.json` (#50). Refresh the copy when bumping the bundler.
unittest
{
    import std.exception : collectException;

    auto fx = parseJson(repoFile("test", "fixtures", "naming", "cli-naming.json"));
    NamingInput[] inputs(J ops)
    {
        NamingInput[] o;
        foreach (op; itemsOf(ops))
            o ~= NamingInput(op.get("operationId").text, op.get("method").text, op.get("path").text,
                strs(op.get("pathParams")), strs(op.get("queryParams")), strs(op.get("bodyFields")),
                true, op.get("vendorExtensions"));
        return o;
    }

    size_t cases;
    foreach (c; itemsOf(fx.get("cases")))
    {
        const name = c.get("name").text;
        auto got = computeCliNaming(inputs(c.get("operations")));
        auto want = itemsOf(c.get("expected"));
        assert(got.length == want.length, name);
        foreach (i, ref g; got)
            assert(canon(cliJson(g)) == canon(want[i]),
                name ~ ": " ~ canon(cliJson(g)) ~ " != " ~ canon(want[i]));
        cases++;
    }
    assert(cases >= 10);
    foreach (e; itemsOf(fx.get("errors")))
    {
        const name = e.get("name").text;
        auto ex = collectException!SpecModelException(computeCliNaming(inputs(e.get("operations"))));
        assert(ex !is null, name ~ ": did not throw");
        assert(ex.msg.indexOf(e.get("error").text) >= 0, name ~ ": " ~ ex.msg);
    }
}

/**
Golden parity (#50): the command names the bundler writes for d8ctl's bundled
spec equal d8ctl 0.13.0's catalog for every operation 0.13.0 had
(`test/fixtures/naming/catalog-0.13.0.json`), and the D rule names the same
spec identically. Any difference must be listed in `justified` with a reason.
Operations added to the spec since 0.13.0 are only held to the D rule.
*/
unittest
{
    // operationId → reason. Empty: no naming difference from 0.13.0.
    string[string] justified;

    auto golden = parseJson(repoFile("test", "fixtures", "naming", "catalog-0.13.0.json")).get("operations");
    auto cat = buildCatalog(repoFile("external-spec", "bundled", "rest-api.bundle.json"),
        repoFile("external-spec", "bundled", "spec-metadata.json"), "cluster");
    ModelCommand[string] byId;
    foreach (c; cat.commands)
        byId[c.operationId] = c;
    foreach (oid; keysOf(golden))
    {
        if (oid in justified)
            continue;
        auto c = oid in byId;
        assert(c !is null, oid ~ ": in the 0.13.0 catalog but has no command now");
        auto g = golden.get(oid);
        assert(c.resource == g.get("resource").text && c.verb == g.get("verb").text,
            oid ~ ": " ~ c.resource ~ " " ~ c.verb ~ " != 0.13.0 " ~ g.get("resource").text
            ~ " " ~ g.get("verb").text);
        assert(!c.paths.length && !c.operatorOnly, oid);
    }

    // The D rule (runtime extensions) names the bundled spec as the bundler did.
    auto meta = parseJson(repoFile("external-spec", "bundled", "spec-metadata.json"));
    NamingInput[] ins;
    J[] want;
    foreach (op; itemsOf(meta.get("operations")))
    {
        ins ~= NamingInput(op.get("operationId").text, op.get("method").text, op.get("path").text,
            strs(op.get("pathParams")), strs(op.get("queryParams")), null, false, op.get("vendorExtensions"));
        want ~= op.get("cli");
    }
    auto got = computeCliNaming(ins);
    foreach (i, ref g; got)
        assert(canon(cliJson(g)) == canon(want[i]), ins[i].operationId ~ ": " ~ canon(cliJson(g)) ~ " != " ~ canon(want[i]));

    // Operations d8ctl cannot bind are handled here, not renamed by the
    // bundler: multipart bodies keep their command (help, catalog, --dry-run)
    // but get no body flags and dispatch refuses them; body fields named like
    // d8ctl's own switches (`isReservedFlag`) are not offered as flags.
    foreach (oid; ["createDeployment", "createDocument", "createDocuments"])
    {
        assert(byId[oid].kind == "multipart" && !byId[oid].bodyFields.length, oid);
    }
    foreach (c; cat.commands)
        foreach (f; c.bodyFields)
            assert(!isReservedFlag(f.name), c.operationId ~ " --" ~ f.name);
}

/// Bundled metadata without `cli` (pre-2.6.0 bundler) fails generation.
unittest
{
    import std.exception : collectException;

    auto ex = collectException!SpecModelException(buildCatalog(
        `{"paths": {"/x": {"get": {"operationId": "getX", "responses": {}}}}}`,
        `{"operations": [{"operationId": "getX", "method": "get", "path": "/x"}]}`));
    assert(ex !is null && ex.msg.indexOf("no cli naming") >= 0);
    // cli: null drops the operation; an explicit command keeps word-for-word paths.
    auto cat = buildCatalog(
        `{"paths": {"/x": {"get": {"operationId": "getX", "responses": {}}},
          "/y": {"get": {"operationId": "getY", "x-cli": {"command": ["why", "show"]}, "responses": {}}}}}`,
        `{"operations": [{"operationId": "getX", "method": "get", "path": "/x", "cli": null},
          {"operationId": "getY", "method": "get", "path": "/y",
           "vendorExtensions": {"x-cli": {"command": ["why", "show"]}},
           "cli": {"resource": "why", "verb": "show", "command": ["why", "show"], "aliases": [],
                   "audience": "public", "positional": []}}]}`);
    assert(cat.commands.length == 1 && cat.commands[0].paths == [["why", "show"]]);
}

/// x-idempotency-key (d8ctl#42): resolved against its lookup; malformed fails closed.
unittest
{
    import std.exception : assertThrown;

    enum lookup = `"/runs/{key}": {"get": {"operationId": "getRun",
        "parameters": [{"name": "key", "in": "path", "required": true}], "responses": {}}}`;
    string spec(string ext)
    {
        return `{"servers": [{"url": "http://h/api"}], "paths": {` ~ lookup ~ `,
            "/runs": {"post": {"operationId": "startRun", "x-idempotency-key": ` ~ ext ~ `,
            "requestBody": {"content": {"application/json": {"schema": {"type": "object",
              "properties": {"issue": {"type": "string"}}}}}}, "responses": {}}}}}`;
    }

    auto cat = buildCatalog(spec(`{"field": "issue", "lookup": "getRun"}`), null, "nwf");
    foreach (c; cat.commands)
    {
        if (c.operationId == "getRun")
        {
            assert(!c.idempotency.fields.length);
            continue;
        }
        assert(c.idempotency.fields == ["issue"] && c.idempotency.lookup == "getRun");
        assert(c.idempotency.lookupParam == "key" && c.idempotency.lookupParamInPath);
        assert(c.idempotency.lookupMethod == "GET" && c.idempotency.lookupPath == "/runs/{key}");
        assert(c.idempotency.lookupKind.length && c.idempotency.lookupKind != "multipart");
    }
    // Unknown field, unknown lookup, unknown lookupParam, unknown key, wrong types.
    assertThrown!SpecModelException(buildCatalog(spec(`{"field": "nope", "lookup": "getRun"}`)));
    assertThrown!SpecModelException(buildCatalog(spec(`{"field": "issue", "lookup": "nope"}`)));
    assertThrown!SpecModelException(buildCatalog(spec(`{"field": "issue", "lookup": "getRun", "lookupParam": "x"}`)));
    assertThrown!SpecModelException(buildCatalog(spec(`{"field": "issue", "lookup": "getRun", "extra": "x"}`)));
    assertThrown!SpecModelException(buildCatalog(spec(`{"field": 1, "lookup": "getRun"}`)));
    assertThrown!SpecModelException(buildCatalog(spec(`{"lookup": "getRun"}`)));
    assertThrown!SpecModelException(buildCatalog(spec(`"issue"`)));

    // #64: a list of selectors, and a dotted path into the body.
    string spec2(string ext)
    {
        return `{"servers": [{"url": "http://h/api"}], "paths": {` ~ lookup ~ `,
            "/runs": {"post": {"operationId": "startRun", "x-idempotency-key": ` ~ ext ~ `,
            "requestBody": {"content": {"application/json": {"schema": {"type": "object",
              "properties": {"pr": {"type": "string"}, "url": {"type": "string"},
                "dispatch": {"type": "object", "properties": {"idempotencyKey": {"type": "string"}}}}}}}},
            "responses": {}}}}}`;
    }
    ModelIdempotency keyOf(Catalog k)
    {
        foreach (c; k.commands)
            if (c.operationId == "startRun") return c.idempotency;
        assert(0);
    }
    assert(keyOf(buildCatalog(spec2(`{"field": ["pr", "url"], "lookup": "getRun"}`))).fields == ["pr", "url"]);
    assert(keyOf(buildCatalog(spec2(`{"field": "dispatch.idempotencyKey", "lookup": "getRun"}`))).fields
        == ["dispatch.idempotencyKey"]);
    assert(keyOf(buildCatalog(spec2(`{"field": ["dispatch.idempotencyKey", "pr"], "lookup": "getRun"}`))).fields
        == ["dispatch.idempotencyKey", "pr"]);
    // The binding (nested walk vs exact input) is kept per selector.
    assert(keyOf(buildCatalog(spec2(`{"field": ["dispatch.idempotencyKey", "pr"], "lookup": "getRun"}`))).nested
        == [true, false]);
    // An exact declared name containing a dot (a query parameter
    // `request.id`) resolves as that input, not as a body path.
    {
        const q = `{"servers": [{"url": "http://h/api"}], "paths": {` ~ lookup ~ `,
            "/runs": {"post": {"operationId": "startRun",
            "x-idempotency-key": {"field": "request.id", "lookup": "getRun"},
            "parameters": [{"name": "request.id", "in": "query", "schema": {"type": "string"}}],
            "responses": {}}}}}`;
        assert(keyOf(buildCatalog(q)).fields == ["request.id"]);
        assert(keyOf(buildCatalog(q)).nested == [false]);
    }
    // Invalid values fail closed at build time (strict).
    foreach (bad; [`[]`, `[""]`, `["pr", 1]`, `["pr", "pr"]`, `["pr", "nope"]`, `"nope.x"`, `"pr..x"`,
            `"dispatch."`, `{"a": 1}`])
        assertThrown!SpecModelException(buildCatalog(spec2(`{"field": ` ~ bad ~ `, "lookup": "getRun"}`)), bad);
    // A runtime extension (lenient) loads anyway: the operation has no safe
    // retry and one warning names it; the rest of the spec is untouched.
    {
        auto compat = CliCompat.runtime;
        auto k = buildCatalog(spec2(`{"field": ["pr", 1], "lookup": "getRun"}`), null, "nwf", compat);
        assert(k.commands.length == 2 && !keyOf(k).fields.length);
        auto w = compat.warnings;
        assert(w.length == 1 && w[0].indexOf("startRun") >= 0 && w[0].indexOf("no safe retry") >= 0, w.join("|"));
        compat = CliCompat.runtime;
        k = buildCatalog(spec2(`{"field": "pr", "lookup": "nope"}`), null, "nwf", compat);
        assert(!keyOf(k).fields.length && compat.warnings.length == 1);
    }

    // The lookup must be GET, take no body, and need no input the key cannot fill.
    string withLookup(string lk)
    {
        return `{"servers": [{"url": "http://h/api"}], "paths": {"/runs/{key}": ` ~ lk ~ `,
            "/runs": {"post": {"operationId": "startRun", "x-idempotency-key": {"field": "issue", "lookup": "getRun"},
            "requestBody": {"content": {"application/json": {"schema": {"type": "object",
              "properties": {"issue": {"type": "string"}}}}}}, "responses": {}}}}}`;
    }
    enum keyParam = `{"name": "key", "in": "path", "required": true}`;
    buildCatalog(withLookup(`{"get": {"operationId": "getRun", "parameters": [` ~ keyParam ~ `], "responses": {}}}`));
    // HEAD is not sent by the SDK transport: rejected.
    assertThrown!SpecModelException(buildCatalog(withLookup(
        `{"head": {"operationId": "getRun", "parameters": [` ~ keyParam ~ `], "responses": {}}}`)));
    // A body property reserved as a CLI flag (`profile`) is still a valid key (sent via --body).
    buildCatalog(`{"servers": [{"url": "http://h/api"}], "paths": {"/runs/{key}": {"get": {"operationId": "getRun",
        "parameters": [` ~ keyParam ~ `], "responses": {}}},
        "/runs": {"post": {"operationId": "startRun", "x-idempotency-key": {"field": "profile", "lookup": "getRun"},
        "requestBody": {"content": {"application/json": {"schema": {"type": "object",
          "properties": {"profile": {"type": "string"}}}}}}, "responses": {}}}}}`);
    assertThrown!SpecModelException(buildCatalog(withLookup(
        `{"delete": {"operationId": "getRun", "parameters": [` ~ keyParam ~ `], "responses": {}}}`)));
    assertThrown!SpecModelException(buildCatalog(withLookup(
        `{"get": {"operationId": "getRun", "parameters": [` ~ keyParam ~ `], "requestBody": {"required": true,
          "content": {"application/json": {"schema": {"type": "object"}}}}, "responses": {}}}`)));
    assertThrown!SpecModelException(buildCatalog(withLookup(
        `{"get": {"operationId": "getRun", "parameters": [` ~ keyParam ~ `, {"name": "key", "in": "query",
          "required": true}], "responses": {}}}`)));
    // Required header/cookie inputs (inline, `$ref`, path-item level) cannot be filled by the key.
    assertThrown!SpecModelException(buildCatalog(withLookup(
        `{"get": {"operationId": "getRun", "parameters": [` ~ keyParam ~ `, {"name": "X-Tenant", "in": "header",
          "required": true}], "responses": {}}}`)));
    assertThrown!SpecModelException(buildCatalog(withLookup(
        `{"get": {"operationId": "getRun", "parameters": [` ~ keyParam ~ `, {"name": "s", "in": "cookie",
          "required": true}], "responses": {}}}`)));
    assertThrown!SpecModelException(buildCatalog(withLookup(
        `{"parameters": [{"name": "X-Tenant", "in": "header", "required": true}],
          "get": {"operationId": "getRun", "parameters": [` ~ keyParam ~ `], "responses": {}}}`)));
    assertThrown!SpecModelException(buildCatalog(`{"servers": [{"url": "http://h/api"}],
        "components": {"parameters": {"T": {"name": "X-Tenant", "in": "header", "required": true}}},
        "paths": {"/runs/{key}": {"get": {"operationId": "getRun", "parameters": [` ~ keyParam ~ `,
          {"$ref": "#/components/parameters/T"}], "responses": {}}},
        "/runs": {"post": {"operationId": "startRun", "x-idempotency-key": {"field": "issue", "lookup": "getRun"},
        "requestBody": {"content": {"application/json": {"schema": {"type": "object",
          "properties": {"issue": {"type": "string"}}}}}}, "responses": {}}}}}`));
    buildCatalog(withLookup(`{"get": {"operationId": "getRun", "parameters": [` ~ keyParam ~ `, {"name": "X-Opt",
        "in": "header"}], "responses": {}}}`));
    // An operation-level optional override of an inherited required header/cookie wins.
    buildCatalog(withLookup(`{"parameters": [{"name": "X-Tenant", "in": "header", "required": true},
          {"name": "s", "in": "cookie", "required": true}],
        "get": {"operationId": "getRun", "parameters": [` ~ keyParam ~ `, {"name": "X-Tenant", "in": "header",
          "required": false}, {"name": "s", "in": "cookie"}], "responses": {}}}`));
    // A key name declared both as a query parameter and a body field is ambiguous.
    assertThrown!SpecModelException(buildCatalog(`{"servers": [{"url": "http://h/api"}], "paths": {` ~ lookup ~ `,
        "/runs": {"post": {"operationId": "startRun", "x-idempotency-key": {"field": "issue", "lookup": "getRun"},
        "parameters": [{"name": "issue", "in": "query"}],
        "requestBody": {"content": {"application/json": {"schema": {"type": "object",
          "properties": {"issue": {"type": "string"}}}}}}, "responses": {}}}}}`));
}

/// Runtime-extension compatibility (#58): unknown keys and malformed display
/// hints are ignored with a warning; safety keys, their typos and
/// `mustUnderstand` stay strict; build-time (no CliCompat) stays strict.
unittest
{
    import std.exception : assertThrown, collectException;

    static CliCompat lenient() { return CliCompat.runtime; }
    Catalog buildLenient(string spec, string meta, string ns, CliCompat c)
    {
        return d8ctl.specmodel.buildCatalog(spec, meta, ns, c);
    }

    enum unknownKey = `{"paths": {
      "/a": {"get": {"operationId": "getA", "x-cli": {"command": ["a", "show"], "sparkle": 1,
        "table": {"columns": ["id"]}}, "responses": {}}},
      "/b": {"get": {"operationId": "getB", "x-cli": {"glitter": true}, "responses": {}}}}}`;
    // Build time: an unknown key is an error.
    assertThrown!SpecModelException(buildCatalog(unknownKey));
    // Runtime: ignored, everything else loads, one warning names the keys.
    auto compat = CliCompat.runtime;
    auto cat = buildCatalog(unknownKey, null, "x", compat);
    assert(cat.commands.length == 2);
    assert(cat.commands[0].paths == [["a", "show"]]);
    assert(compat.unknownKeys == ["sparkle", "glitter"], compat.unknownKeys.join(","));
    auto w = compat.warnings;
    assert(w.length == 1 && w[0].indexOf("'sparkle', 'glitter'") >= 0
        && w[0].indexOf("upgrade d8ctl") >= 0, w.join("|"));
    // A fully understood spec warns about nothing.
    auto clean = CliCompat.runtime;
    buildCatalog(`{"paths": {"/a": {"get": {"operationId": "getA",
        "x-cli": {"table": {"columns": ["id"]}}, "responses": {}}}}}`, null, "x", clean);
    assert(!clean.warnings.length);

    // Runtime: a malformed or stale table hint drops the hint, not the extension.
    foreach (xcli; [`{"table": {"columns": []}}`, `{"table": {"columns": ["nope"]}}`])
    {
        auto doc = `{"paths": {"/a": {"get": {"operationId": "getA", "x-cli": ` ~ xcli
            ~ `, "responses": {"200": {"description": "ok", "content": {"application/json": {"schema":
            {"type": "object", "properties": {"id": {"type": "string"}}}}}}}}}}}`;
        assertThrown!SpecModelException(buildCatalog(doc), xcli);
        auto rc = CliCompat.runtime;
        auto rcat = buildCatalog(doc, null, "x", rc);
        assert(rcat.commands.length == 1 && !rcat.commands[0].tableColumns.length, xcli);
        assert(rc.warnings.length == 1 && rc.warnings[0].indexOf("getA") >= 0, rc.warnings.join("|"));
    }

    // An unknown or display-only x-cli does not lift x-mcp's operator default.
    foreach (xcli; [`{"sparkle": 1}`, `{"table": {"columns": ["id"]}}`, `{"table": 3}`])
    {
        auto op = buildLenient(`{"paths": {"/a": {"get": {"operationId": "getA", "x-cli": ` ~ xcli
            ~ `, "x-mcp": {"exclude": true}, "responses": {}}}}}`, null, "x", lenient);
        assert(op.commands.length == 1 && op.commands[0].operatorOnly, xcli);
    }

    // Malformed display hint: strict at build time, dropped at runtime.
    enum badTable = `{"paths": {"/a": {"get": {"operationId": "getA", "x-cli": {"table": "id,name"},
        "responses": {}}}}}`;
    assertThrown!SpecModelException(buildCatalog(badTable));
    auto dropped = CliCompat.runtime;
    assert(buildCatalog(badTable, null, "x", dropped).commands.length == 1);
    assert(dropped.warnings.length == 1 && dropped.warnings[0].indexOf("getA") >= 0, dropped.warnings.join("|"));

    // Safety and naming keys stay strict even at runtime.
    foreach (xcli; [`{"audience": "operater"}`, `{"audience": 1}`, `{"exclude": "yes"}`,
        `{"command": "a show"}`, `{"aliases": [["x"]]}`, `{"positional": "id"}`,
        `{"mustUnderstand": "colour"}`, `{"mustUnderstand": [1]}`])
        assertThrown!SpecModelException(buildLenient(`{"paths": {"/a": {"get": {"operationId": "getA",
            "x-cli": ` ~ xcli ~ `, "responses": {}}}}}`, null, "x", lenient), xcli);

    // Likely typos of audience/exclude are errors, never silently ignored.
    foreach (typo; ["exlude", "excludes", "Exclude", "audiance", "audeince", "x_clude", "audience_"])
    {
        assert(isSafetyKeyTypo(typo), typo);
        auto e = collectException!SpecModelException(buildLenient(`{"paths": {"/a": {"get":
            {"operationId": "getA", "x-cli": {"` ~ typo ~ `": true}, "responses": {}}}}}`,
            null, "x", lenient));
        assert(e !is null && e.msg.indexOf("typo") >= 0, typo);
    }
    foreach (fine; ["table", "sparkle", "colour", "summary", "group"])
        assert(!isSafetyKeyTypo(fine), fine);

    // mustUnderstand: an unknown required key leaves out that operation only.
    enum must = `{"paths": {
      "/a": {"get": {"operationId": "getA", "x-cli": {"mustUnderstand": ["tenantGuard"],
        "tenantGuard": "strict"}, "responses": {}}},
      "/b": {"get": {"operationId": "getB", "x-cli": {"mustUnderstand": ["audience", "table"],
        "audience": "operator"}, "responses": {}}}}}`;
    assertThrown!SpecModelException(buildCatalog(must));
    auto mc = CliCompat.runtime;
    auto mcat = buildCatalog(must, null, "x", mc);
    assert(mcat.commands.length == 1 && mcat.commands[0].operationId == "getB");
    assert(mcat.commands[0].operatorOnly);
    assert(mc.leftOut == ["getA ('tenantGuard')"], mc.leftOut.join(","));
    assert(mc.warnings.length == 2, mc.warnings.join("|")); // ignored key + left out
}
