/// Program entry. Kept out of `d8ctl.app` so `dub test` can compile that
/// module (dub excludes any file that contains `main`).
module app;

@safe:

import d8ctl.app : run;
import d8ctl.safeio : exitNow;

int main(string[] args)
{
    // POSIX: not `return`, druntime teardown can crash under the SDK's
    // curl I/O thread (#60). Windows keeps normal shutdown: the SDK's WinHTTP
    // module destructor deletes the persisted mTLS CNG keys.
    version (Windows)
        return run(args);
    else
        exitNow(run(args));
}
