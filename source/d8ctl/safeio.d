/// `@trusted` wrappers around Phobos stdio. `stdout`/`stderr` are `@system`
/// only because the `File` is a `__gshared` global; every `File` operation
/// locks the stream itself.
module d8ctl.safeio;

@safe:

import std.stdio : File;

/// `std.stdio.stdout`.
@property ref File stdOut() @trusted
{
    import std.stdio : stdout;
    return stdout;
}

/// `std.stdio.stderr`.
@property ref File stdErr() @trusted
{
    import std.stdio : stderr;
    return stderr;
}

/// Lowercase hex SHA-256 of `data` (extension cache fingerprints, #9).
/// `@trusted`: std.digest.sha is `@system` by inference default only — it
/// hashes the bytes it is handed and returns a value; no pointers escape.
string sha256Hex(scope const(char)[] data) @trusted
{
    import std.digest.sha : sha256Of;
    import std.digest : toHexString, LetterCase;

    return sha256Of(data).toHexString!(LetterCase.lower).idup;
}

unittest
{
    assert(sha256Hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    assert(sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
}

/// Set (`value` non-null) or remove (null) a process environment variable.
/// `@trusted`: `std.process.environment` mutation is `@system` because the
/// environ block is process-global; d8ctl mutates it only while building an
/// extension transport (single-threaded, before any request), so no data
/// race is possible.
void setEnv(string name, string value) @trusted
{
    import std.process : environment;

    // std.process maps to setenv/unsetenv on POSIX and
    // SetEnvironmentVariableW on Windows (which has no setenv).
    if (value is null)
        environment.remove(name);
    else
        environment[name] = value;
}

/// The process value of `name`, or null when unset.
string getEnv(string name) @trusted
{
    import std.process : environment;

    return environment.get(name, null);
}

/// Names of every variable in the process environment.
/// `@trusted`: `environment.toAA` copies the environ block into GC strings;
/// nothing aliases the process-global storage afterwards.
string[] envNames() @trusted
{
    import std.process : environment;

    return environment.toAA().keys;
}

/// Status and body of a bounded GET.
struct BoundedResponse
{
    int status;
    string body_;
    string etag;
}

/// GET `url` like the SDK's `camunda.http.perform`, but abort the transfer
/// as soon as more than `maxBytes` arrive, so an untrusted server cannot
/// exhaust memory before any later size check runs. Captures the ETag.
/// `@trusted`: std.net.curl's `HTTP` is `@system` only through its C handle;
/// the callbacks copy received bytes into a GC buffer that never escapes
/// the request.
BoundedResponse boundedGet(string url, const string[string] headers, size_t maxBytes,
    string certPath, string keyPath, string caPath, string keyPassphrase,
    long timeoutMs = 30_000) @trusted
{
    import camunda.errors : NetworkException;
    import core.time : msecs;
    import etc.c.curl : CurlOption;
    import std.conv : to;
    import std.net.curl : CurlException, HTTP;
    import std.uni : toLower;

    auto http = HTTP(url);
    foreach (k, v; headers)
        http.addRequestHeader(k, v);
    http.connectTimeout = timeoutMs.msecs;
    http.operationTimeout = timeoutMs.msecs;
    if (caPath.length)
        http.caInfo = caPath;
    if (certPath.length)
    {
        http.handle.set(CurlOption.sslcert, certPath);
        if (keyPath.length)
            http.handle.set(CurlOption.sslkey, keyPath);
        if (keyPassphrase.length)
            http.handle.set(CurlOption.keypasswd, keyPassphrase);
    }
    http.method = HTTP.Method.get;
    ubyte[] buf;
    bool tooBig;
    string etag;
    http.onReceiveHeader = (in char[] key, in char[] value) {
        if (key.toLower == "etag")
            etag = value.idup;
    };
    http.onReceive = (ubyte[] data) {
        if (buf.length + data.length > maxBytes)
        {
            tooBig = true;
            return cast(size_t) 0; // short write: curl aborts the transfer
        }
        buf ~= data;
        return data.length;
    };
    try
        http.perform();
    catch (CurlException e)
    {
        if (tooBig)
            throw new NetworkException("response exceeds " ~ maxBytes.to!string ~ " bytes",
                __FILE__, __LINE__, e);
        throw new NetworkException(e.msg, __FILE__, __LINE__, e);
    }
    BoundedResponse r;
    r.status = http.statusLine.code;
    r.body_ = cast(string) buf.idup;
    r.etag = etag;
    return r;
}

/// Whether `f` is an interactive terminal (output contract, #16: pretty JSON
/// and text errors for people, compact JSON and JSON errors otherwise).
/// `@trusted`: reads the descriptor's / handle's mode only — `isatty` on
/// POSIX, `GetConsoleMode` on Windows (fails for files, pipes and NUL) —
/// with a local out-parameter; nothing is written through or retained.
bool isTerminal(ref File f) @trusted
{
    if (!f.isOpen) return false;
    version (Windows)
    {
        import core.sys.windows.wincon : GetConsoleMode;
        import core.sys.windows.windef : DWORD;

        DWORD mode;
        return GetConsoleMode(f.windowsHandle, &mode) != 0;
    }
    else
    {
        import core.sys.posix.unistd : isatty;

        return isatty(f.fileno) == 1;
    }
}

/// The width of the terminal `f` is attached to, in columns; 0 when `f` is
/// not a terminal or the width is unknown (`--output=table`, #44).
/// `@trusted`: queries the descriptor / console handle into a local struct
/// (`TIOCGWINSZ` on POSIX, `GetConsoleScreenBufferInfo` on Windows); nothing
/// is written through or retained.
size_t terminalColumns(ref File f) @trusted
{
    if (!isTerminal(f)) return 0;
    version (Windows)
    {
        import core.sys.windows.wincon : CONSOLE_SCREEN_BUFFER_INFO, GetConsoleScreenBufferInfo;

        CONSOLE_SCREEN_BUFFER_INFO info;
        if (!GetConsoleScreenBufferInfo(f.windowsHandle, &info)) return 0;
        const w = info.srWindow.Right - info.srWindow.Left + 1;
        return w > 0 ? cast(size_t) w : 0;
    }
    else
    {
        import core.sys.posix.sys.ioctl : TIOCGWINSZ, ioctl, winsize;

        winsize ws;
        if (ioctl(f.fileno, TIOCGWINSZ, &ws) != 0) return 0;
        return ws.ws_col;
    }
}

unittest
{
    import std.file : deleteme, remove;

    auto path = deleteme ~ ".isterminal";
    auto f = File(path, "w");
    scope (exit) { f.close(); remove(path); }
    assert(!isTerminal(f), "a regular file is not a terminal");
    assert(terminalColumns(f) == 0, "a regular file has no width");
}

/// End the process with `status` once C stdio is flushed, without druntime's
/// termination or the `atexit` handlers (#60).
///
/// The SDK's HTTP engine (`camunda-orchestration-sdk:runtime`) serves
/// requests from a daemon I/O thread that idles in `curl_multi_poll` for up
/// to 5 s after the last request, and the SDK has no call that stops it.
/// Returning from `main` tears the runtime down under it: `rt_term`
/// suspends and then frees the thread records while that thread may be in
/// druntime's suspend handler, and libc's `atexit` handlers run
/// `OPENSSL_cleanup` (and std.net.curl's `curl_global_cleanup`) while it may
/// still be inside libcurl. Either way the process can die with SIGSEGV
/// after its work succeeded. Nothing left to clean up at exit outlives the
/// process (memory, sockets and file descriptors go with it), and output is
/// flushed here, so skipping the teardown loses nothing.
/// POSIX only in practice: on Windows the SDK's `camunda.winhttp` module
/// destructor deletes persisted mTLS CNG keys, so `main` returns normally.
/// `@trusted`: `fflush(null)` and `_Exit` take no pointers from the caller.
noreturn exitNow(int status) @trusted nothrow @nogc
{
    import core.stdc.stdio : fflush;
    import core.stdc.stdlib : _Exit;

    fflush(null);
    _Exit(status);
}

version (unittest) version (Posix)
{
    /// Not on Windows: the SDK's WinHTTP module destructor must run there.
    /// The test binary ends through `exitNow` too: druntime's default runner
    /// returns to `rt_term`, which crashed with SDK I/O threads still alive
    /// (#60). The tests run by druntime's own runner; only the exit differs.
    /// `@trusted`: sets a druntime hook to a function that takes nothing.
    shared static this() @trusted
    {
        import core.runtime : Runtime;

        Runtime.extendedModuleUnitTester = &testThenExit;
    }

    /// `@trusted`: swaps the druntime hook back and calls the default runner.
    private auto testThenExit() @trusted
    {
        import core.runtime : Runtime, runModuleUnitTests;
        import core.stdc.stdio : printf;

        Runtime.extendedModuleUnitTester = null; // the default runner, not us again
        auto r = runModuleUnitTests();
        if (r.runMain)
            return r;
        if (r.passed == r.executed)
            printf("%d modules passed unittests\n", cast(int) r.executed);
        else
            printf("%d/%d modules FAILED unittests\n", cast(int)(r.executed - r.passed),
                cast(int) r.executed);
        exitNow(r.passed == r.executed ? 0 : 1);
    }
}
