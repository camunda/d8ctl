/// Program entry. Kept out of `d8ctl.app` so `dub test` can compile that
/// module (dub excludes any file that contains `main`).
module app;

@safe:

import d8ctl.app : run;
import d8ctl.safeio : exitNow;

int main(string[] args)
{
    // Not `return`: druntime teardown can crash under the SDK's I/O thread (#60).
    exitNow(run(args));
}
