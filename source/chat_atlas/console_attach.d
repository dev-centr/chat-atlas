/// Re-attach GUI-subsystem binaries to the parent console when invoked from CLI.
module chat_atlas.console_attach;

void attachParentConsoleIfAny() @trusted nothrow
{
    version (Windows)
    {
        import core.sys.windows.windows;
        import std.stdio : stdout, stderr, stdin;

        enum DWORD ATTACH_PARENT_PROCESS_ = cast(DWORD)-1;
        auto outH = GetStdHandle(STD_OUTPUT_HANDLE);
        if (outH !is null && outH != INVALID_HANDLE_VALUE)
            return;
        if (!AttachConsole(ATTACH_PARENT_PROCESS_))
            return;
        try
        {
            stdout.reopen("CONOUT$", "w");
            stderr.reopen("CONOUT$", "w");
            stdin.reopen("CONIN$", "r");
        }
        catch (Exception)
        {
        }
    }
}
