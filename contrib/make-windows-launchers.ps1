<#
.SYNOPSIS
    Builds lightweight native Windows launcher shims (kak.exe and bash.exe) for a Cygwin Kakoune installation.

.DESCRIPTION
    Compiles tiny (~5 KB) standalone Win32 .exe shims using the built-in .NET Framework C# compiler (csc.exe),
    which ships pre-installed on every Windows 10/11 system (works from both Windows PowerShell 5.1 and PowerShell 7+).

    Why native .exe shims instead of .cmd/.bat scripts or global PATH edits?
      - Works in UNC working directories (e.g. \\tsclient\..., \\wsl$\...) where cmd.exe fails.
      - Keeps C:\cygwin64\bin out of your global Windows PATH (avoiding clashes with System32 find/sort or Git's msys-2.0.dll).
      - Forwards the raw Win32 command line directly via CreateProcessW without cmd.exe quote/pipe/% mangling.
      - Preserves your current working directory in bash via CHERE_INVOKING=1 and handles Ctrl+C properly.

.PARAMETER CygwinRoot
    Root directory of the Cygwin installation (default: C:\cygwin64).

.PARAMETER KakTarget
    Path to the Cygwin-compiled kak.exe binary (default: <CygwinRoot>\usr\local\bin\kak.exe, or <CygwinRoot>\bin\kak.exe).

.PARAMETER OutputDir
    Directory on your Windows PATH where the launcher shims will be written (default: $HOME\bin).

.PARAMETER SkipBash
    Only generate kak.exe (skip generating bash.exe).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\contrib\make-windows-launchers.ps1
    powershell -ExecutionPolicy Bypass -File .\contrib\make-windows-launchers.ps1 -CygwinRoot D:\cygwin64 -OutputDir C:\tools\bin
#>
[CmdletBinding()]
param(
    [string]$CygwinRoot = "C:\cygwin64",
    [string]$KakTarget  = "",
    [string]$OutputDir  = (Join-Path $HOME "bin"),
    [switch]$SkipBash
)

$ErrorActionPreference = "Stop"

$CygwinRoot = $CygwinRoot.TrimEnd('\', '/')
if (-not (Test-Path (Join-Path $CygwinRoot "bin\cygwin1.dll"))) {
    throw "Cygwin installation not found at '$CygwinRoot' (missing bin\cygwin1.dll). Specify -CygwinRoot <path>."
}

if ([string]::IsNullOrWhiteSpace($KakTarget)) {
    $localKakExe = Join-Path $CygwinRoot "usr\local\bin\kak.exe"
    $localKak    = Join-Path $CygwinRoot "usr\local\bin\kak"
    $usrKakExe   = Join-Path $CygwinRoot "bin\kak.exe"
    if ((-not (Test-Path $localKakExe)) -and (Test-Path $localKak)) {
        # 'make install-strip' copies the 'src/kak' symlink as extensionless '/usr/local/bin/kak';
        # materialize a real kak.exe via Cygwin cp so Win32 CreateProcessW can execute it directly.
        $cygBash = Join-Path $CygwinRoot "bin\bash.exe"
        & $cygBash -lc "cp -Lf /usr/local/bin/kak /usr/local/bin/kak.exe && chmod 0755 /usr/local/bin/kak.exe"
    }
    if (Test-Path $localKakExe) {
        $KakTarget = $localKakExe
    } elseif (Test-Path $usrKakExe) {
        $KakTarget = $usrKakExe
    } else {
        $KakTarget = $localKakExe
        Write-Warning "Kakoune binary not found yet at '$KakTarget' (build & run 'make install-strip' in Cygwin first)."
    }
}

$csc = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $csc)) {
    $csc = Join-Path $env:WINDIR "Microsoft.NET\Framework\v4.0.30319\csc.exe"
}
if (-not (Test-Path $csc)) {
    throw "Built-in C# compiler (csc.exe) not found under '$env:WINDIR\Microsoft.NET\Framework*'."
}

if (-not (Test-Path $OutputDir)) {
    New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
}

$shimTemplate = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

static class CygwinShim
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO
    {
        public int cb;
        public string lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION
    {
        public IntPtr hProcess, hThread;
        public int dwProcessId, dwThreadId;
    }

    delegate bool ConsoleCtrlDelegate(uint ctrlType);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr GetCommandLineW();

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcessW(
        string lpApplicationName,
        StringBuilder lpCommandLine,
        IntPtr lpProcessAttributes,
        IntPtr lpThreadAttributes,
        bool bInheritHandles,
        uint dwCreationFlags,
        IntPtr lpEnvironment,
        string lpCurrentDirectory,
        ref STARTUPINFO lpStartupInfo,
        out PROCESS_INFORMATION lpProcessInformation);

    [DllImport("kernel32.dll")]
    static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

    [DllImport("kernel32.dll")]
    static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll")]
    static extern bool SetConsoleCtrlHandler(ConsoleCtrlDelegate handler, bool add);

    static string RestOfCommandLine()
    {
        string raw = Marshal.PtrToStringUni(GetCommandLineW());
        int i = 0;
        if (i < raw.Length && raw[i] == '"')
        {
            i++;
            while (i < raw.Length && raw[i] != '"') i++;
            if (i < raw.Length) i++;
        }
        else
        {
            while (i < raw.Length && raw[i] != ' ' && raw[i] != '\t') i++;
        }
        return raw.Substring(i);
    }

    static string ToPosixPath(string path)
    {
        if (string.IsNullOrEmpty(path))
            return path;
        if (path.Length >= 3 && char.IsLetter(path[0]) && path[1] == ':' && (path[2] == '\\' || path[2] == '/'))
            return "/cygdrive/" + char.ToLowerInvariant(path[0]) + path.Substring(2).Replace('\\', '/');
        return path.Replace('\\', '/');
    }

    static int Main()
    {
        string target = @"__TARGET__";

__ENV_SETUP__

        string xdg = Environment.GetEnvironmentVariable("XDG_CONFIG_HOME");
        if (string.IsNullOrEmpty(xdg))
        {
            string profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (!string.IsNullOrEmpty(profile))
                xdg = Path.Combine(profile, ".config");
        }
        if (!string.IsNullOrEmpty(xdg))
            Environment.SetEnvironmentVariable("XDG_CONFIG_HOME", ToPosixPath(xdg));

        string kakCfg = Environment.GetEnvironmentVariable("KAKOUNE_CONFIG_DIR");
        if (!string.IsNullOrEmpty(kakCfg))
            Environment.SetEnvironmentVariable("KAKOUNE_CONFIG_DIR", ToPosixPath(kakCfg));

        if (!File.Exists(target))
        {
            Console.Error.WriteLine("Target binary not found: " + target);
            return 127;
        }

        StringBuilder cmd = new StringBuilder("\"" + target + "\"__EXTRA_ARGS__" + RestOfCommandLine());

        // Ignore Ctrl+C in the shim without setting the inheritable ignore flag,
        // so the child process handles SIGINT normally while we wait for it.
        ConsoleCtrlDelegate ctrlHandler = delegate(uint t) { return true; };
        SetConsoleCtrlHandler(ctrlHandler, true);

        STARTUPINFO si = new STARTUPINFO();
        si.cb = Marshal.SizeOf(si);
        PROCESS_INFORMATION pi;
        if (!CreateProcessW(target, cmd, IntPtr.Zero, IntPtr.Zero, true, 0, IntPtr.Zero, null, ref si, out pi))
        {
            Console.Error.WriteLine("Failed to launch " + target + " (Win32 error " + Marshal.GetLastWin32Error() + ")");
            return 1;
        }

        WaitForSingleObject(pi.hProcess, 0xFFFFFFFF);
        uint exitCode = 0;
        GetExitCodeProcess(pi.hProcess, out exitCode);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        GC.KeepAlive(ctrlHandler);
        return (int)exitCode;
    }
}
'@

function Build-Shim {
    param(
        [string]$OutExe,
        [string]$TargetExe,
        [string]$ExtraArgs,
        [string]$EnvSetup
    )

    $escapedRoot   = $CygwinRoot.Replace('"', '""')
    $escapedTarget = $TargetExe.Replace('"', '""')
    $source = $shimTemplate.
        Replace("__TARGET__", $escapedTarget).
        Replace("__EXTRA_ARGS__", $ExtraArgs).
        Replace("__ENV_SETUP__", $EnvSetup).
        Replace("__CYGWIN_ROOT__", $escapedRoot)

    $id      = [Guid]::NewGuid().ToString("N")
    $tempCs  = Join-Path ([System.IO.Path]::GetTempPath()) ("kak_shim_$id.cs")
    $tempExe = "$OutExe.new.$id"
    try {
        Get-ChildItem -Path (Split-Path -Parent $OutExe) -Filter ((Split-Path -Leaf $OutExe) + ".old.*") -ErrorAction SilentlyContinue |
            ForEach-Object { Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue }

        [System.IO.File]::WriteAllText($tempCs, $source, [System.Text.Encoding]::UTF8)
        & $csc /nologo /optimize+ /target:exe /platform:anycpu "/out:$tempExe" $tempCs
        if ($LASTEXITCODE -ne 0) {
            throw "csc.exe failed with exit code $LASTEXITCODE while building '$OutExe'."
        }

        try {
            Move-Item -Path $tempExe -Destination $OutExe -Force -ErrorAction Stop
        } catch {
            # Windows allows renaming a running .exe even though overwriting it directly is blocked
            $oldExe = "$OutExe.old.$PID"
            Move-Item -Path $OutExe -Destination $oldExe -Force -ErrorAction Stop
            Move-Item -Path $tempExe -Destination $OutExe -Force -ErrorAction Stop
        }
        Write-Host "Built: $OutExe -> $TargetExe"
    } finally {
        Remove-Item $tempCs, $tempExe -Force -ErrorAction SilentlyContinue
    }
}

$kakEnvSetup = @'
        string cygwinRoot = @"__CYGWIN_ROOT__";
        string curPath = Environment.GetEnvironmentVariable("PATH") ?? "";
        string cygPaths = Path.Combine(cygwinRoot, @"usr\local\bin") + ";" + Path.Combine(cygwinRoot, "bin");
        Environment.SetEnvironmentVariable("PATH", cygPaths + ";" + curPath);

        if (string.IsNullOrEmpty(Environment.GetEnvironmentVariable("KAKOUNE_POSIX_SHELL")) &&
            File.Exists(Path.Combine(cygwinRoot, @"bin\dash.exe")))
        {
            Environment.SetEnvironmentVariable("KAKOUNE_POSIX_SHELL", "/bin/dash");
        }
'@

$kakOut = Join-Path $OutputDir "kak.exe"
Build-Shim -OutExe $kakOut -TargetExe $KakTarget -ExtraArgs "" -EnvSetup $kakEnvSetup

if (-not $SkipBash) {
    $bashEnvSetup = @'
        Environment.SetEnvironmentVariable("CHERE_INVOKING", "1");
'@
    $bashTarget = Join-Path $CygwinRoot "bin\bash.exe"
    $bashOut    = Join-Path $OutputDir "bash.exe"
    Build-Shim -OutExe $bashOut -TargetExe $bashTarget -ExtraArgs " --login" -EnvSetup $bashEnvSetup
}

$resolvedOut = (Resolve-Path $OutputDir).ProviderPath.TrimEnd('\')
$onPath = ($env:PATH -split ';') | Where-Object { $_.Trim().TrimEnd('\') -ieq $resolvedOut }
if (-not $onPath) {
    Write-Host ""
    Write-Warning "'$resolvedOut' is not currently on your Windows PATH."
    Write-Host "Add it to your user PATH with:"
    Write-Host "  [Environment]::SetEnvironmentVariable('Path', [Environment]::GetEnvironmentVariable('Path', 'User') + ';$resolvedOut', 'User')"
}
