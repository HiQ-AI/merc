#requires -Version 7.2
# Manage only dedicated Windows consoles created by this entry point.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Version = $env:VERSION ? $env:VERSION : 'dev'

function Get-ConsoleHostSource {
    return @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

namespace Merc
{
    public static class ConsoleHost
    {
        public static string LastError { get; private set; }

        private static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
        private static readonly int SelfId = Environment.ProcessId;
        private static readonly string StartTicks = Process.GetCurrentProcess().StartTime.ToUniversalTime().Ticks.ToString(CultureInfo.InvariantCulture);

        [StructLayout(LayoutKind.Explicit, CharSet = CharSet.Unicode, Size = 20)]
        private struct InputRecord
        {
            [FieldOffset(0)] public ushort EventType;
            [FieldOffset(4)] public int KeyDown;
            [FieldOffset(8)] public ushort RepeatCount;
            [FieldOffset(10)] public ushort VirtualKey;
            [FieldOffset(12)] public ushort ScanCode;
            [FieldOffset(14)] public char Character;
            [FieldOffset(16)] public uint ControlKeyState;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint GetConsoleProcessList([Out] uint[] processes, uint count);
        [DllImport("kernel32.dll")] private static extern IntPtr GetStdHandle(int kind);
        [DllImport("kernel32.dll")] private static extern IntPtr GetConsoleWindow();
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr window, int command);

        [DllImport("kernel32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetConsoleMode(IntPtr handle, out uint mode);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
        [DllImport("kernel32.dll", EntryPoint = "WriteConsoleInputW", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool WriteConsoleInput(SafeFileHandle input, InputRecord[] records, uint count, out uint written);

        private static string StringField(JsonElement value, string name)
        {
            if (!value.TryGetProperty(name, out JsonElement field) || field.ValueKind != JsonValueKind.String)
                throw new InvalidDataException("Missing or invalid field: " + name);
            return field.GetString();
        }

        private static bool HasControls(string value)
        {
            foreach (char character in value)
                if (character < 32 || character == 127) return true;
            return false;
        }

        private static void CheckLease(long deadline)
        {
            if (Environment.TickCount64 >= deadline)
                throw new TimeoutException("Startup ownership confirmation expired.");
        }

        private static void CheckDeadline(long deadline)
        {
            if (DateTime.UtcNow.Ticks >= deadline)
                throw new TimeoutException("Request expired; no new operation was started.");
        }

        private static bool ChildAlive(Process child)
        {
            return child != null && !child.HasExited;
        }

        private static IntPtr CheckConsole(IntPtr expectedInput, Process child)
        {
            // A pseudoconsole's HWND is not its visible Terminal window. Bind console input instead.
            IntPtr input = GetStdHandle(-10);
            if (expectedInput != IntPtr.Zero && input != expectedInput)
                throw new InvalidOperationException("The console input handle changed; refusing operation.");
            foreach (int kind in new[] { -10, -11, -12 })
                if (!GetConsoleMode(GetStdHandle(kind), out _))
                    throw new InvalidOperationException("Standard handles must belong to the native console.");
            uint[] processes = new uint[256];
            uint count = GetConsoleProcessList(processes, (uint)processes.Length);
            if (count == 0 || count > processes.Length)
                throw new InvalidOperationException("Cannot verify console process ownership.");
            int childId = child == null ? -1 : child.Id;
            bool selfAttached = false;
            bool childAttached = child == null;
            for (int index = 0; index < count; index++)
            {
                if (processes[index] == SelfId) selfAttached = true;
                else if (processes[index] == childId) childAttached = true;
                else throw new InvalidOperationException("Console has an additional attached process; refusing operation.");
            }
            if (!selfAttached) throw new InvalidOperationException("The supervisor is not attached to its console.");
            if (!childAttached) throw new InvalidOperationException("The supervised child is not attached to this console.");
            return input;
        }

        private static void WriteInput(string text)
        {
            using (SafeFileHandle input = CreateFile("CONIN$", 0x40000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero))
            {
                if (input.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
                var records = new InputRecord[text.Length * 2];
                for (int index = 0; index < text.Length; index++)
                {
                    char character = text[index];
                    for (int direction = 0; direction < 2; direction++)
                        records[index * 2 + direction] = new InputRecord {
                            EventType = 1, KeyDown = direction == 0 ? 1 : 0, RepeatCount = 1,
                            VirtualKey = character == '\r' ? (ushort)13 : (ushort)0,
                            ScanCode = character == '\r' ? (ushort)28 : (ushort)0,
                            Character = character
                        };
                }
                if (!WriteConsoleInput(input, records, (uint)records.Length, out uint written))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                if (written != records.Length)
                    throw new IOException("Partial console input write; result unknown, do not retry automatically.");
            }
        }

        private static async Task<string> ReadRequest(Stream pipe, CancellationToken cancellation)
        {
            using (var contents = new MemoryStream())
            {
                byte[] buffer = new byte[1024];
                while (true)
                {
                    int count = await pipe.ReadAsync(buffer, 0, buffer.Length, cancellation).ConfigureAwait(false);
                    if (count == 0) throw new IOException("Client disconnected before its request was complete.");
                    int newline = Array.IndexOf(buffer, (byte)'\n', 0, count);
                    int length = newline < 0 ? count : newline;
                    if (contents.Length + length > 65536) throw new InvalidDataException("Request exceeds 64 KiB.");
                    contents.Write(buffer, 0, length);
                    if (newline >= 0) return Utf8.GetString(contents.ToArray()).TrimEnd('\r');
                }
            }
        }

        private static void Respond(Stream pipe, bool ok, string error, Process child)
        {
            byte[] bytes = Utf8.GetBytes(JsonSerializer.Serialize(new {
                ok, error, processId = SelfId, processStartTicks = StartTicks, childAlive = ChildAlive(child)
            }) + "\n");
            using (var timeout = new CancellationTokenSource(2000))
            {
                pipe.WriteAsync(bytes, 0, bytes.Length, timeout.Token).GetAwaiter().GetResult();
                pipe.FlushAsync(timeout.Token).GetAwaiter().GetResult();
            }
        }

        private static bool StopChild(Process child)
        {
            if (!ChildAlive(child)) return true;
            // Never kill a process name or tree: retain the original child Process and its handle.
            child.Kill(false);
            return child.WaitForExit(5000);
        }

        private static int Serve(string pipeName, string token, Process child, IntPtr input, long startupDeadline, IntPtr window)
        {
            bool committed = false;
            while (ChildAlive(child))
            {
                if (!committed) CheckLease(startupDeadline);
                using (var pipe = new NamedPipeServerStream(pipeName, PipeDirection.InOut, 1,
                    PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly))
                using (var connectionCancellation = new CancellationTokenSource())
                {
                    Task connect = pipe.WaitForConnectionAsync(connectionCancellation.Token);
                    while (!connect.Wait(100))
                    {
                        if (!ChildAlive(child) || (!committed && Environment.TickCount64 >= startupDeadline))
                        {
                            connectionCancellation.Cancel();
                            return 0;
                        }
                    }
                    connect.GetAwaiter().GetResult();
                    bool close = false;
                    long closeDeadline = 0;
                    try
                    {
                        string request;
                        using (var timeout = new CancellationTokenSource(5000))
                            request = ReadRequest(pipe, timeout.Token).GetAwaiter().GetResult();
                        using (JsonDocument document = JsonDocument.Parse(request))
                        {
                            JsonElement root = document.RootElement;
                            string suppliedToken = StringField(root, "token");
                            if (!CryptographicOperations.FixedTimeEquals(Utf8.GetBytes(token), Utf8.GetBytes(suppliedToken)))
                                throw new InvalidOperationException("Authentication failed.");
                            string operation = StringField(root, "operation");
                            if (!long.TryParse(StringField(root, "deadlineUtcTicks"), NumberStyles.None,
                                CultureInfo.InvariantCulture, out long deadline))
                                throw new InvalidDataException("Invalid request deadline.");
                            CheckDeadline(deadline);
                            bool check = false;
                            if (root.TryGetProperty("check", out JsonElement checkField))
                            {
                                if (checkField.ValueKind != JsonValueKind.True && checkField.ValueKind != JsonValueKind.False)
                                    throw new InvalidDataException("check must be boolean.");
                                check = checkField.GetBoolean();
                            }
                            string instructions = root.TryGetProperty("instructions", out JsonElement field)
                                ? field.GetString() : "";
                            if (instructions == null || instructions.Length > 4096 || HasControls(instructions))
                                throw new InvalidDataException("Instructions must be one line, without control characters, at most 4096 characters.");
                            if (!ChildAlive(child)) throw new InvalidOperationException("The supervised child has exited.");
                            if (!committed) CheckLease(startupDeadline);
                            switch (operation)
                            {
                                case "ping":
                                    if (!check) committed = true;
                                    break;
                                case "clear":
                                case "compact":
                                    if (!committed) throw new InvalidOperationException("Startup ownership is not committed.");
                                    CheckConsole(input, child);
                                    if (!check)
                                    {
                                        string text = operation == "clear" ? "/clear" : "/compact" + (instructions.Length == 0 ? "" : " " + instructions);
                                        CheckDeadline(deadline);
                                        if (!pipe.IsConnected || !ChildAlive(child)) throw new IOException("Client or child disconnected.");
                                        WriteInput(text + "\r");
                                    }
                                    break;
                                case "view":
                                    if (!committed || window == IntPtr.Zero)
                                        throw new InvalidOperationException("view is available for the default managed console only.");
                                    CheckConsole(input, child);
                                    if (!check) ShowWindow(window, IsWindowVisible(window) ? 0 : 5);
                                    break;
                                case "close":
                                    if (!committed) throw new InvalidOperationException("Startup ownership is not committed.");
                                    CheckConsole(input, child);
                                    CheckDeadline(deadline);
                                    close = !check;
                                    closeDeadline = deadline;
                                    break;
                                default:
                                    throw new InvalidDataException("Unknown operation.");
                            }
                            Respond(pipe, true, null, child);
                        }
                    }
                    catch (Exception error)
                    {
                        close = false;
                        try { Respond(pipe, false, error.Message, child); }
                        catch (IOException) { }
                        catch (OperationCanceledException) { }
                    }
                    if (close)
                    {
                        try
                        {
                            CheckConsole(input, child);
                            CheckDeadline(closeDeadline);
                            if (StopChild(child)) return 0;
                        }
                        catch (Exception error) { Console.Error.WriteLine("merc supervisor: owned child close failed: " + error.Message); }
                    }
                }
            }
            return 0;
        }

        public static int Run(string bootstrapJson, long startupDeadline)
        {
            Process child = null;
            LastError = null;
            try
            {
                CheckLease(startupDeadline);
                using (JsonDocument document = JsonDocument.Parse(bootstrapJson))
                {
                    JsonElement root = document.RootElement;
                    if (!root.TryGetProperty("version", out JsonElement version) || version.GetInt32() != 1)
                        throw new InvalidDataException("Unsupported bootstrap version.");
                    string name = StringField(root, "name");
                    string directory = StringField(root, "directory");
                    string launcher = StringField(root, "launcher");
                    string pipeName = StringField(root, "pipeName");
                    string token = StringField(root, "token");
                    if (!Regex.IsMatch(name, "\\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\\z") ||
                        !Regex.IsMatch(pipeName, "\\Amerc-[0-9a-f]{32}\\z") ||
                        !Regex.IsMatch(token, "\\A[0-9a-f]{64}\\z"))
                        throw new InvalidDataException("Invalid bootstrap identity.");
                    if (!Path.IsPathFullyQualified(directory) || !Directory.Exists(directory) || HasControls(directory))
                        throw new InvalidDataException("Working directory must be an existing absolute path without controls.");
                    if (!Path.IsPathFullyQualified(launcher) || !File.Exists(launcher) ||
                        !string.Equals(Path.GetExtension(launcher), ".exe", StringComparison.OrdinalIgnoreCase) || HasControls(launcher))
                        throw new InvalidDataException("Launcher must be an existing native .exe absolute path.");
                    if (!root.TryGetProperty("arguments", out JsonElement arguments) || arguments.ValueKind != JsonValueKind.Array)
                        throw new InvalidDataException("arguments must be a string array.");
                    var start = new ProcessStartInfo(launcher) { UseShellExecute = false, WorkingDirectory = directory };
                    // This is a new attended session, not a transcript-disabled child of the controller.
                    start.Environment.Remove("CLAUDE_CODE_CHILD_SESSION");
                    foreach (JsonElement argument in arguments.EnumerateArray())
                    {
                        if (argument.ValueKind != JsonValueKind.String || argument.GetString().IndexOf('\0') >= 0)
                            throw new InvalidDataException("Each argument must be a string without NUL.");
                        start.ArgumentList.Add(argument.GetString());
                    }
                    if (start.ArgumentList.Count < 2 || start.ArgumentList[0] != "-n" || start.ArgumentList[1] != name)
                        throw new InvalidDataException("Bootstrap must preserve the managed child name.");
                    IntPtr input = CheckConsole(IntPtr.Zero, null);
                    Console.Title = "merc " + name;
                    IntPtr window = IntPtr.Zero;
                    if (root.TryGetProperty("hiddenConsole", out JsonElement hidden) && hidden.GetBoolean())
                    {
                        window = GetConsoleWindow();
                        if (window == IntPtr.Zero) throw new InvalidOperationException("The managed console has no window.");
                        ShowWindow(window, 0);
                    }
                    CheckLease(startupDeadline);
                    child = Process.Start(start);
                    if (child == null) throw new InvalidOperationException("Child process did not start.");
                    _ = child.SafeHandle;
                    CheckLease(startupDeadline);
                    return Serve(pipeName, token, child, input, startupDeadline, window);
                }
            }
            catch (Exception error)
            {
                LastError = error.Message;
                Console.Error.WriteLine("merc supervisor: " + error.Message);
                return 1;
            }
            finally
            {
                if (child != null)
                {
                    try { if (!StopChild(child)) Console.Error.WriteLine("merc supervisor: owned child did not exit."); }
                    catch (Exception error) { Console.Error.WriteLine("merc supervisor: child cleanup failed: " + error.Message); }
                    child.Dispose();
                }
            }
        }
    }
}
'@
}

function Invoke-InternalHost([string] $BootstrapPath) {
    # Establish a private data path before reading JSON or choosing a diagnostic destination.
    try {
        if (-not [IO.Path]::IsPathFullyQualified($BootstrapPath) -or (Has-Controls $BootstrapPath) -or
            [IO.Path]::GetFileName($BootstrapPath) -cne 'bootstrap.json') { Fail 'invalid internal bootstrap path' }
        $BootstrapPath = [IO.Path]::GetFullPath($BootstrapPath)
        $startupPath = [IO.Path]::GetDirectoryName($BootstrapPath)
        if ([IO.Path]::GetFileName($startupPath) -cnotmatch '\Astartup-[0-9a-f]{32}\z' -or
            -not [IO.File]::Exists($BootstrapPath)) { Fail 'invalid internal startup directory' }
        $statePath = [IO.Path]::GetDirectoryName($startupPath)
        $script:userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
        Assert-State $statePath
        Assert-State $startupPath
        Assert-State $BootstrapPath -File
        $diagnosticTarget = Join-Path $startupPath 'startup-error.json'
        Assert-NoReparse $diagnosticTarget
        if ([IO.File]::Exists($diagnosticTarget) -or [IO.Directory]::Exists($diagnosticTarget)) { Fail 'internal diagnostic target already exists' }
    } catch {
        [Console]::Error.WriteLine($_.Exception.Message)
        exit 1
    }
    $stage = 'read-bootstrap'
    $diagnosticPath = Join-Path $startupPath 'startup-error.json'
    try {
        if (-not $IsWindows -or $PSVersionTable.PSVersion -lt [version]'7.2') {
            throw 'The console supervisor requires Windows and PowerShell 7.2 or later.'
        }
        $startupDeadline = [Environment]::TickCount64 + 30000
        $bootstrapJson = [IO.File]::ReadAllText($BootstrapPath, [Text.UTF8Encoding]::new($false, $true))
        $stage = 'compile-helper'
        if (-not ('Merc.ConsoleHost' -as [type])) {
            Add-Type -TypeDefinition (Get-ConsoleHostSource)
        }
        $stage = 'run'
        $result = [Merc.ConsoleHost]::Run($bootstrapJson, $startupDeadline)
        if ($result -ne 0) { throw [Merc.ConsoleHost]::LastError }
        exit $result
    } catch {
        $message = $_.Exception.Message
        try {
            $identity = [Diagnostics.Process]::GetCurrentProcess()
            try {
                $diagnostic = @{ version = 1; stage = $stage; error = $message; processId = $PID;
                    processStartTicks = $identity.StartTime.ToUniversalTime().Ticks.ToString() }
                $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($diagnostic | ConvertTo-Json -Compress))
                $diagnosticFile = [IO.File]::Open($diagnosticPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
                try { $diagnosticFile.Write($bytes, 0, $bytes.Length) }
                finally { $diagnosticFile.Dispose() }
            } finally { $identity.Dispose() }
        } catch { [Console]::Error.WriteLine('merc supervisor: could not persist startup diagnostic.') }
        [Console]::Error.WriteLine("merc supervisor: $message")
        exit 1
    }
}


function Invoke-RetryFailure([string] $State) {
    $event = [Console]::In.ReadToEnd() | ConvertFrom-Json -AsHashtable
    $errorType = $event['error']
    if ($errorType -ceq 'unknown') {
        $details = $event['error_details'], $event['last_assistant_message'] -join "`n"
        if ($details -cnotmatch 'Connection lost mid-response|Connection dropped|Connection error|Request timed out|Request timeout|ECONNRESET|ETIMEDOUT|ECONNREFUSED|stale_connection') { exit 0 }
    } elseif ($errorType -cne 'server_error') { exit 0 }
    $id = $event['session_id']
    if (-not (Test-Uuid $id)) { exit 0 }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $path = Join-Path $State "retry-$id"
    $file = [IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        $reader = [IO.StreamReader]::new($file, [Text.Encoding]::UTF8, $false, 1024, $true)
        try { $attempts = @($reader.ReadToEnd() -split '\r?\n' | Where-Object { $_ -and ($now - [long]$_ -lt 600) }) }
        finally { $reader.Dispose() }
        if ($attempts.Count -ge 3) { exit 0 }
        $bytes = [Text.Encoding]::UTF8.GetBytes((($attempts + $now) -join "`n") + "`n")
        $file.SetLength(0)
        $file.Write($bytes)
    } finally { $file.Dispose() }
    Start-Sleep -Seconds (@(30, 60, 120)[$attempts.Count])
    [Console]::Error.WriteLine("上一轮因 API 错误中断（$errorType），从中断处继续。")
    exit 2
}

function Fail([string] $Message) { throw "merc: $Message" }
function Has-Controls([string] $Value) { return $Value -cmatch '[\x00-\x1f\x7f]' }
function Assert-Name([string] $Name) {
    if ($Name.Length -gt 64 -or $Name -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]*\z') {
        Fail 'invalid session name; see help'
    }
}
function Test-Uuid([string] $Value) {
    return $Value -cmatch '\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z'
}
function Get-ProjectKey([string] $Directory) {
    # Claude maps UTF-16 units, and hashes the original path only when the key exceeds 200 units.
    $key = [Regex]::Replace($Directory, '[^A-Za-z0-9]', '-')
    if ($key.Length -le 200) { return $key }
    [long]$hash = 0
    foreach ($unit in $Directory.ToCharArray()) { $hash = ($hash * 31 + [int]$unit) -band 4294967295L }
    if ($hash -ge 2147483648L) { $hash -= 4294967296L }
    [long]$value = [Math]::Abs($hash)
    $suffix = ''
    $digits = '0123456789abcdefghijklmnopqrstuvwxyz'
    do {
        $suffix = $digits[[int]($value % 36)] + $suffix
        $value = [long][Math]::Floor($value / 36)
    } while ($value -gt 0)
    return $key.Substring(0, 200) + '-' + $suffix
}
function Get-CanonicalDirectory([string] $Directory) {
    Assert-NoReparse $Directory
    if (-not ('MercWindows.DirectoryIdentity' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
namespace MercWindows {
    public static class DirectoryIdentity {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, StringBuilder path, uint size, uint flags);
        public static string Resolve(string directory) {
            using (var handle = CreateFileW(directory, 0x80, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero)) {
                if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
                var path = new StringBuilder(32768);
                uint length = GetFinalPathNameByHandleW(handle, path, (uint)path.Capacity, 0);
                if (length == 0) throw new Win32Exception(Marshal.GetLastWin32Error());
                if (length >= path.Capacity) throw new InvalidOperationException("Canonical directory exceeds the supported path length.");
                string result = path.ToString();
                if (result.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase)) return @"\\" + result.Substring(8);
                if (result.StartsWith(@"\\?\", StringComparison.Ordinal)) return result.Substring(4);
                throw new InvalidOperationException("Unsupported canonical Windows directory form.");
            }
        }
    }
}
'@
    }
    return [MercWindows.DirectoryIdentity]::Resolve($Directory)
}
function Get-TranscriptPath([string] $Directory, [string] $Uuid) {
    if (-not [string]::IsNullOrEmpty($env:CLAUDE_CODE_PROJECT_DIR_NAME)) {
        Fail 'resume does not support CLAUDE_CODE_PROJECT_DIR_NAME overrides'
    }
    $configRoot = [Environment]::GetEnvironmentVariable('CLAUDE_CONFIG_DIR')
    if ($null -eq $configRoot) { $configRoot = Join-Path $HOME '.claude' }
    if ([string]::IsNullOrEmpty($configRoot) -or (Has-Controls $configRoot) -or -not [IO.Path]::IsPathFullyQualified($configRoot)) {
        Fail 'resume requires a nonempty absolute CLAUDE_CONFIG_DIR or the default Claude config directory'
    }
    $configRoot = [IO.Path]::GetFullPath($configRoot.Normalize([Text.NormalizationForm]::FormC))
    Assert-NoReparse $configRoot
    $canonical = Get-CanonicalDirectory $Directory
    $projectsRoot = Join-Path $configRoot 'projects'
    try { $projectsAttributes = [IO.File]::GetAttributes($projectsRoot) }
    catch [IO.FileNotFoundException] { Fail "no transcript for session $Uuid under $Directory; Claude projects directory does not exist" }
    catch [IO.DirectoryNotFoundException] { Fail "no transcript for session $Uuid under $Directory; Claude projects directory does not exist" }
    if (($projectsAttributes -band [IO.FileAttributes]::Directory) -eq 0) { Fail 'Claude projects path is not a directory' }
    # Claude may intentionally place its projects root behind one junction; resolve only that declared root.
    $projectsRoot = [MercWindows.DirectoryIdentity]::Resolve($projectsRoot)
    Assert-NoReparse $projectsRoot
    $path = Join-Path $projectsRoot (Join-Path (Get-ProjectKey $canonical) "$Uuid.jsonl")
    Assert-NoReparse $path
    try { $attributes = [IO.File]::GetAttributes($path) }
    catch [IO.FileNotFoundException] { Fail "no transcript for session $Uuid under $Directory; check the UUID and directory" }
    catch [IO.DirectoryNotFoundException] { Fail "no transcript for session $Uuid under $Directory; check the UUID and directory" }
    if (($attributes -band [IO.FileAttributes]::Directory) -ne 0) {
        Fail "no transcript file for session $Uuid under $Directory; check the UUID and directory"
    }
    return $path
}
function Get-IdentityState($Record) {
    try { $process = [Diagnostics.Process]::GetProcessById([int]$Record.processId) }
    catch [ArgumentException] { return 'closed' }
    try {
        $null = $process.SafeHandle
        if ($process.StartTime.ToUniversalTime().Ticks.ToString() -cne [string]$Record.processStartTicks) { return 'conflict' }
        if ($process.HasExited) { return 'closed' }
        return 'live'
    } catch { return 'unknown' }
    finally { $process.Dispose() }
}
function Get-RecordFingerprint([string] $Path) {
    Assert-NoReparse $Path
    if ([IO.Directory]::Exists($Path)) { Fail 'invalid state record path: expected a file' }
    if (-not [IO.File]::Exists($Path)) { return $null }
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($Path)))
}
function Assert-RecordSnapshot([string] $Path, $Expected) {
    if ((Get-RecordFingerprint $Path) -cne $Expected) { Fail 'session record changed during startup; previous state not replaced' }
}
function Assert-SessionAvailable([string] $State, [string] $Name, [string] $Uuid) {
    if (-not [IO.Directory]::Exists($State)) { return }
    foreach ($file in Get-ChildItem -LiteralPath $State -Filter 'session-*.json' -File -Force) {
        $entry = Read-Record $file.FullName -SkipMissing
        if ($null -eq $entry -or $entry.name -ieq $Name -or -not $entry.ContainsKey('claudeSessionId')) { continue }
        if ([string]$entry.claudeSessionId -ieq $Uuid -and (Get-IdentityState $entry) -cne 'closed') {
            Fail "Claude session $Uuid is already active or unverified under '$($entry.name)' in this state directory"
        }
    }
}
function Assert-ResumeRecord([string] $Path) {
    if ([IO.File]::Exists($Path)) {
        $existing = Read-Record $Path
        if ((Get-IdentityState $existing) -cne 'closed') { Fail 'resume requires a confirmed closed supervisor; live, conflicting or unknown identities are not replaceable' }
    }
}

function Usage {
    @'
Usage: merc.ps1 version
       merc.ps1 skill install [--force] [directory]
       merc.ps1 preset list | show <name> | rm <name> | set <name> --engine <eng> [-- <args...>]
       merc.ps1 [global options] open <name> [dir] [--engine <eng>] [--controller <name>] [--dir <path>] [--preset <name>] [--worktree <branch>] [-- <args...>]
       merc.ps1 [global options] resume <name> [uuid] [dir] [--engine <eng>] [--controller <name>] [--dir <path>] [--preset <name>] [-- <args...>]
       merc.ps1 [global options] send <name> (<text> | --file <path> | -)
       merc.ps1 [global options] read <name> [--pane] [--json]
       merc.ps1 [global options] tail <name> [-n <lines>] [-f|--follow]
       merc.ps1 [global options] stop <name>
       merc.ps1 [global options] wait <name> [--after <seq>] [--timeout <sec>] [--json]
       merc.ps1 [global options] clear <name>
       merc.ps1 [global options] compact <name> [instructions]
       merc.ps1 [global options] close <name> [--cleanup-worktree]
       merc.ps1 [global options] view <name>
       merc.ps1 [global options] list
       merc.ps1 [global options] top [--once] [--interval <sec>] [--all-owners]
       merc.ps1 [global options] stats [--json] [--all-owners]
       merc.ps1 bus register <name> [--project <dir>] [--role <text>] [--host <host>] [--session-id <id>] [--pid <pid>]
       merc.ps1 bus unregister <name>
       merc.ps1 bus peers [--json]
       merc.ps1 bus post --from NAME --to NAME [--kind post|info|done] BODY
       merc.ps1 bus ask --from NAME --to NAME [--timeout SEC] [--notify] BODY
       merc.ps1 bus reply --from NAME --to-msg ID BODY (text, --file PATH or -)
       merc.ps1 bus inbox --for NAME [--after SEQ]
       merc.ps1 bus watch --for NAME [--after SEQ] [--timeout SEC] [--since-now]
       merc.ps1 bus log [--limit 20]
       merc.ps1 [global options] msg post --from NAME --to NAME [--kind post|info|done] BODY
       merc.ps1 [global options] msg ask --from NAME --to NAME [--timeout SEC] [--notify] BODY
       merc.ps1 [global options] msg reply --from NAME --to-msg ID BODY (text, --file PATH or -)
       merc.ps1 [global options] msg inbox --for NAME [--after SEQ]
       merc.ps1 [global options] msg watch --for NAME [--after SEQ] [--timeout SEC] [--all] [--since-now] [--worker NAME[:SEQ]]...
       merc.ps1 [global options] msg log [--limit 20]

Global options (before the command):
  --owner <controller-id>          Scope every command to this controller's private state namespace.
  --controller <session-name>     Route questions to the controller on open/resume.
  --engine <claude|codex|gemini>  Select engine (default: claude). Reused on resume if omitted.
  --preset <name>                 Apply a saved preset from presets.json.
  --state-dir <path>              Use an explicit private state directory.
  --check                         Validate without creating state or opening a window.
  --terminal-path <absolute .exe> Use a PowerShell host or an explicit wrapper.
  --terminal-arg <value>          Repeat a terminal argument; {command} expands the managed command.
Terminal options are open/resume-only. Without {command}, the executable must be a PowerShell-compatible host.
Exactly one whole {command} selects wrapper mode; embedded markers and semicolons are rejected there.
Preflight does not execute or certify a terminal wrapper's own argument interpretation.

Requires Windows 11 and PowerShell 7.2 or newer. The default console is hidden; view toggles it. PowerShell profiles still load.
Check ListAgents first: clear/compact/close are ONLY for idle sessions.
Input acknowledgement is not Claude readiness, idleness or successful compaction.
compact may incur model costs; clear discards active context, not history files.
open/resume defaults: local Claude model, --effort medium --autocompact 472k. Override after -- (e.g. -- --model opus).
Codex workers using merc msg under --sandbox workspace-write need --add-dir "$env:LOCALAPPDATA\merc" (or --dangerously-bypass-approvals-and-sandbox when explicitly authorized).
Names: 1-64 ASCII letters/digits/dots/underscores/hyphens, starting alphanumeric.
Windows names are case-insensitive. The default working directory is the caller's.
Agents must pass their own stable --owner ID for every command, including list and resume.
Without --owner only legacy unscoped records are addressable. Owner IDs are non-secret labels, not authentication.
Claude must already be installed/logged in and the directory trusted.
No permission mode is forced. Pass Claude options after --.
Adds a session-only StopFailure retry hook; --settings is reserved.
Print/background/name overrides and session selectors (--resume/--continue/--session-id/--fork-session, -r/-c) are reserved.
open generates a Claude UUID; resume reopens a confirmed-closed record or adopts an explicit UUID.
list reports open/closed/unverified records; process status does not establish model idleness.
close deletes the record: afterwards use an explicit UUID and original directory to resume.
--check validates without creating state, opening, sending input or closing.
'@
}
function Assert-NoReparse([string] $Path) {
    $current = [IO.Path]::GetFullPath($Path)
    while ($current) {
        try {
            $attributes = [IO.File]::GetAttributes($current)
            if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                Fail "state path must not contain a reparse point: $current"
            }
        } catch [IO.FileNotFoundException] { } catch [IO.DirectoryNotFoundException] { }
        $parent = [IO.Directory]::GetParent($current)
        $current = if ($null -eq $parent) { $null } else { $parent.FullName }
    }
}
function Assert-State([string] $Path, [switch] $File) {
    Assert-NoReparse $Path
    if ($File) {
        if (-not [IO.File]::Exists($Path)) { Fail 'private state file does not exist' }
    } else {
        if ([IO.File]::Exists($Path)) { Fail 'state directory is a file' }
        if (-not [IO.Directory]::Exists($Path)) { return }
    }
    $acl = Get-Acl -LiteralPath $Path
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -ne $script:userSid.Value) {
        Fail 'state directory belongs to another user'
    }
    foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
            $rule.IdentityReference.Value -notin @($script:userSid.Value, 'S-1-5-18', 'S-1-5-32-544')) {
            Fail 'state directory grants access to other users; inspect its permissions'
        }
    }
}
function New-PrivateDirectory([string] $Path) {
    Assert-NoReparse $Path
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetOwner($script:userSid)
    $security.SetAccessRuleProtection($true, $false)
    $rule = [Security.AccessControl.FileSystemAccessRule]::new($script:userSid,
        [Security.AccessControl.FileSystemRights]::FullControl,
        [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
        [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow)
    $security.AddAccessRule($rule)
    $null = [IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]::new($Path), $security)
}
function Read-Record([string] $Path, [switch] $SkipMissing) {
    Assert-NoReparse $Path
    if (-not [IO.File]::Exists($Path)) {
        if ($SkipMissing) { return $null }
        Fail 'session is not owned by merc (no state record)'
    }
    try { $text = [IO.File]::ReadAllText($Path) }
    catch [IO.FileNotFoundException] {
        if ($SkipMissing) { return $null }
        Fail 'session is not owned by merc (no state record)'
    }
    $record = $text | ConvertFrom-Json -AsHashtable
    if ($record -isnot [Collections.IDictionary]) { Fail 'invalid state record' }
    $required = @('version', 'name', 'directory')
    foreach ($key in $required) { if (-not $record.ContainsKey($key)) { Fail 'invalid state record' } }
    if ($record.name -isnot [string] -or $record.directory -isnot [string] -or
        (Has-Controls $record.directory) -or -not [IO.Path]::IsPathFullyQualified($record.directory)) { Fail 'invalid state record' }
    if ($record.version -ne 1) { Fail 'invalid state record' }
    $recordEngine = if ($record.ContainsKey('engine') -and $record.engine) { [string]$record.engine } else { 'claude' }
    if ($recordEngine -ceq 'codex') {
        if ($record.ContainsKey('codexThreadId') -and $record.codexThreadId -cne '-' -and -not (Test-Uuid ([string]$record.codexThreadId))) { Fail 'invalid recorded Codex thread UUID' }
    } elseif ($recordEngine -ceq 'gemini') {
        if ($record.ContainsKey('geminiSessionId') -and -not ($record.geminiSessionId -is [string])) { Fail 'invalid recorded Gemini session ID' }
    } else {
        foreach ($key in @('processId', 'processStartTicks', 'pipeName', 'token')) { if (-not $record.ContainsKey($key)) { Fail 'invalid state record' } }
        if (($record.processId -isnot [long] -and $record.processId -isnot [int]) -or
            $record.processId -le 0 -or [string]$record.processStartTicks -cnotmatch '\A[0-9]+\z' -or
            $record.pipeName -cnotmatch '\Amerc-[0-9a-f]{32}\z' -or
            $record.token -cnotmatch '\A[0-9a-f]{64}\z') { Fail 'invalid state record' }
    }
    Assert-Name $record.name
    if ($record.ContainsKey('claudeSessionId') -and ($record.claudeSessionId -isnot [string] -or -not (Test-Uuid $record.claudeSessionId))) { Fail 'invalid recorded Claude session UUID' }
    if ([IO.Path]::GetFileName($Path) -cne "session-$($record.name.ToLowerInvariant()).json") {
        Fail 'state name does not match record filename'
    }
    return $record
}
function Test-Identity($Record) {
    try {
        $process = [Diagnostics.Process]::GetProcessById([int]$Record.processId)
        try { return -not $process.HasExited -and $process.StartTime.ToUniversalTime().Ticks.ToString() -ceq [string]$Record.processStartTicks }
        finally { $process.Dispose() }
    } catch [ArgumentException] { return $false }
}
function Invoke-Control($Record, [string] $Operation, [bool] $CheckOnly, [string] $Instructions = '') {
    if (-not ('MercWindows.PipeIdentity' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace MercWindows {
    public static class PipeIdentity {
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint processId);
        public static int GetServerId(SafePipeHandle pipe) {
            uint id;
            if (!GetNamedPipeServerProcessId(pipe, out id)) throw new Win32Exception();
            return checked((int)id);
        }
    }
}
'@
    }
    $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', $Record.pipeName, [IO.Pipes.PipeDirection]::InOut,
        [IO.Pipes.PipeOptions]::Asynchronous, [Security.Principal.TokenImpersonationLevel]::Identification)
    try {
        $pipe.Connect($(if ($Record.ContainsKey('processId')) { 5000 } else { 20000 }))
        # Bind the connected pipe before sending credentials or a mutating operation.
        $serverId = [MercWindows.PipeIdentity]::GetServerId($pipe.SafePipeHandle)
        $server = [Diagnostics.Process]::GetProcessById($serverId)
        try { $serverTicks = $server.StartTime.ToUniversalTime().Ticks.ToString() }
        finally { $server.Dispose() }
        if ($Record.ContainsKey('processId') -and
            ($serverId -ne [int]$Record.processId -or $serverTicks -cne [string]$Record.processStartTicks)) {
            Fail 'console supervisor identity mismatch before request (no operation sent; state retained)'
        }
        $encoding = [Text.UTF8Encoding]::new($false)
        $reader = [IO.StreamReader]::new($pipe, $encoding, $false, 1024, $true)
        try {
            $deadline = [DateTime]::UtcNow.AddSeconds(10)
            $request = @{ operation = $Operation; token = $Record.token; check = $CheckOnly; instructions = $Instructions;
                deadlineUtcTicks = $deadline.Ticks.ToString() }
            $payload = $encoding.GetBytes(($request | ConvertTo-Json -Compress) + "`n")
            $write = $pipe.WriteAsync($payload, 0, $payload.Length)
            if (-not $write.Wait(10000)) {
                $pipe.Dispose()
                Fail 'console supervisor request write timed out (state retained)'
            }
            $remaining = [Math]::Max(1, [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds)
            $read = $reader.ReadLineAsync()
            if (-not $read.Wait($remaining)) {
                $pipe.Dispose()
                Fail 'console supervisor response timed out (state retained)'
            }
            if ($null -eq $read.Result) { Fail 'console supervisor disconnected (state retained)' }
            $response = $read.Result | ConvertFrom-Json -AsHashtable
            if (-not $response.ContainsKey('ok') -or -not $response.ok) {
                $detail = if ($response.ContainsKey('error')) { $response.error } else { 'invalid response' }
                Fail "console supervisor refused: $detail"
            }
            if ([int]$response.processId -ne $serverId -or [string]$response.processStartTicks -cne $serverTicks) {
                Fail 'console supervisor identity mismatch (state retained)'
            }
            return $response
        } finally { $pipe.Dispose(); $reader.Dispose() }
    } finally { $pipe.Dispose() }
}

function Read-Messages([string] $Path) {
    if (-not [IO.File]::Exists($Path)) { return }
    $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    $reader = [IO.StreamReader]::new($stream)
    try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
    $text.Substring(0, $text.LastIndexOf("`n") + 1) -split "`n" | Where-Object { $_ } | ConvertFrom-Json
}

function Add-Message($Message) {
    $path = Join-Path $state '.msg.lock'
    Assert-NoReparse $path
    for ($i = 0; ; $i++) {
        try { $guard = [IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None'); break }
        catch [IO.IOException] {
            if ($i -ge 199) { throw }
            Start-Sleep -Milliseconds 30
        }
    }
    try {
        if ([IO.File]::Exists($board)) {
            $last = Get-Content -LiteralPath $board -Tail 1 | ConvertFrom-Json
            if ($last) { $Message.seq = $last.seq + 1 }
        }
        $Message.created_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        [IO.File]::AppendAllText($board, ($Message | ConvertTo-Json -Compress) + "`n")
    } finally { $guard.Dispose() }
}

function Invoke-Message {
    if (!$tokens.Count) { Fail 'msg needs a subcommand' }
    $op = $tokens[0]; $tokens.RemoveAt(0)
    $options = @{
        post = 'from','to','kind','file'; ask = 'from','to','timeout','notify','file'
        reply = 'from','to-msg','file'; inbox = 'for','after'; watch = 'for','after','timeout','worker','all','since-now'; log = 'limit'
    }
    if ($op -cnotin $options.Keys) { Fail 'unknown msg subcommand' }
    $opt = @{ after = 0; limit = 20; timeout = ($op -ceq 'watch' ? 3600 : 600); kind = $op; all = $false; 'since-now' = $false; afterSet = $false }
    $workers = @{}
    while ($tokens.Count -and $tokens[0].StartsWith('--')) {
        $key = $tokens[0].Substring(2); $tokens.RemoveAt(0)
        if ($key -cnotin $options[$op]) { Fail "unknown msg $op option: --$key" }
        if ($key -in @('notify', 'all', 'since-now')) { $opt[$key] = $true; continue }
        if (!$tokens.Count -or !$tokens[0]) { Fail "--$key needs a value" }
        $value = $tokens[0]; $tokens.RemoveAt(0)
        if ($key -in 'after','limit','timeout') {
            if ($value -notmatch '^[0-9]+$') { Fail "invalid --$key" }
            $opt[$key] = [long]$value
            if ($key -eq 'after') { $opt.afterSet = $true }
        } elseif ($key -eq 'worker') {
            $parts = $value.Split(':'); $worker = $parts[0]; Assert-Name $worker
            $turn = Join-Path $state "turn-$worker.json"
            $sent = Join-Path $state "sent-$worker.seq"
            if ($parts.Count -gt 1) {
                if ($parts.Count -ne 2 -or $parts[1] -notmatch '^[0-9]+$') { Fail 'invalid worker sequence' }
                $workers[$turn] = [long]$parts[1]
            } elseif ([IO.File]::Exists($sent)) { $workers[$turn] = [long][IO.File]::ReadAllText($sent) }
            elseif ([IO.File]::Exists($turn)) { $workers[$turn] = ([IO.File]::ReadAllText($turn) | ConvertFrom-Json).seq }
            else { $workers[$turn] = 0 }
        } else { $opt[$key] = $value }
    }
    $board = Join-Path $state 'messages.jsonl'
    Assert-NoReparse $board
    $scope = ([string]$owner).ToLowerInvariant()
    if ($op -in 'post','ask','reply') {
        if (!$opt['from']) { Fail '--from required' }
        if ($op -eq 'post' -and $opt.kind -cnotin 'post','info','done') { Fail 'invalid kind' }
        if ($op -eq 'reply') {
            $target = Read-Messages $board | Where-Object { $_.id -ceq $opt['to-msg'] } | Select-Object -First 1
            if (!$target) { Fail 'message not found' }
            $opt.to = $target.from
        }
        if (!$opt['to'] -or ($op -eq 'ask' -and $opt.to -ceq 'all')) { Fail 'invalid or missing --to' }
        if ($opt['file'] -and !$tokens.Count) { $body = Get-Content -LiteralPath $opt.file -Raw }
        elseif (!$opt['file'] -and $tokens.Count -eq 1) {
            $body = $tokens[0] -ceq '-' ? [Console]::In.ReadToEnd() : $tokens[0]
        } else { Fail 'expected one body' }
        $message = [ordered]@{ seq = 1; id = [guid]::NewGuid().ToString(); kind = $opt.kind; from = $opt.from
            to = $opt.to; reply_to = $opt['to-msg']; body = [string]$body; created_at = 0 }
        Add-Message $message
        if ($op -ne 'ask') {
            $message.Remove('body')
            if ($op -ne 'reply') { $message.Remove('reply_to') }
            $message | ConvertTo-Json -Compress
            return
        }
        if ($opt['notify'] -and (Get-Command New-BurntToastNotification -ErrorAction SilentlyContinue)) {
            try { $null = New-BurntToastNotification -Text 'merc', 'New question' } catch { Write-Verbose $_ }
        }
    } else {
        if ($tokens.Count) { Fail 'unexpected message argument' }
        if ($op -eq 'log') {
            @{ owner = $scope; messages = @(Read-Messages $board | Select-Object -Last $opt.limit) } | ConvertTo-Json -Depth 5 -Compress
            return
        }
        if (!$opt['for']) { Fail '--for required' }
    }
    if ($op -eq 'watch' -and $opt['since-now'] -and -not $opt.afterSet) {
        $existingRows = @(Read-Messages $board)
        if ($existingRows.Count -gt 0) { $opt.after = [long]$existingRows[-1].seq }
    }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        if ($op -eq 'ask') {
            $reply = Read-Messages $board | Where-Object { $_.reply_to -ceq $message.id } | Select-Object -First 1
            if ($reply) {
                @{ ask_id = $message.id; ask_seq = $message.seq; reply_id = $reply.id; reply_seq = $reply.seq
                   from = $reply.from; body = $reply.body; created_at = $reply.created_at } | ConvertTo-Json -Compress
                return
            }
        } else {
            $rows = @(Read-Messages $board | Where-Object { $_.seq -gt $opt.after -and $_.to -cin $opt['for'],'all' })
            if ($op -eq 'inbox' -or $rows.Count) {
                $result = @{ owner = $scope; messages = $rows }
                if ($op -eq 'inbox') { $result['for'] = $opt['for'] } else { $result.source = 'bus' }
                $result | ConvertTo-Json -Depth 5 -Compress
                return
            }
            if ($op -eq 'watch' -and $opt.all -and [IO.Directory]::Exists($state)) {
                foreach ($sf in Get-ChildItem -LiteralPath $state -Filter 'session-*.json' -File -Force) {
                    $rec = Read-Record $sf.FullName -SkipMissing
                    if ($null -eq $rec -or -not $rec.ContainsKey('name')) { continue }
                    $wn = [string]$rec.name
                    $tp = Join-Path $state "turn-$wn.json"
                    if (-not $workers.ContainsKey($tp)) {
                        $sp = Join-Path $state "sent-$wn.seq"
                        if ($opt['since-now']) {
                            $workers[$tp] = if ([IO.File]::Exists($tp)) { [long]([IO.File]::ReadAllText($tp) | ConvertFrom-Json).seq } else { 0 }
                        } elseif ([IO.File]::Exists($sp)) { $workers[$tp] = [long][IO.File]::ReadAllText($sp).Trim() }
                        elseif ([IO.File]::Exists($tp)) { $workers[$tp] = [long]([IO.File]::ReadAllText($tp) | ConvertFrom-Json).seq }
                        else { $workers[$tp] = 0 }
                    }
                }
            }
            $events = @(foreach ($path in $workers.Keys) {
                if ([IO.File]::Exists($path)) {
                    $turn = [IO.File]::ReadAllText($path) | ConvertFrom-Json
                    if ($turn.seq -gt $workers[$path]) { $turn }
                }
            })
            if ($events.Count) {
                @{ source = 'merc'; owner = $scope; events = $events } | ConvertTo-Json -Depth 5 -Compress
                return
            }
        }
        if ($opt.timeout -and $timer.Elapsed.TotalSeconds -ge $opt.timeout) {
            if ($op -eq 'ask') {
                [Console]::Error.WriteLine((@{ error = 'timeout'; ask_id = $message.id; ask_seq = $message.seq } | ConvertTo-Json -Compress))
            }
            exit 124
        }
        Start-Sleep -Milliseconds 500
    }
}

function Write-AtomicJson([string] $Path, $Value) {
    $tmp = "$Path.$PID.$([Guid]::NewGuid().ToString('N'))"
    [IO.File]::WriteAllText($tmp, ($Value | ConvertTo-Json -Depth 8 -Compress), [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($tmp, $Path, $true)
}

function Get-PresetsPath {
    $dir = if ($env:MERC_CONFIG_DIR) { $env:MERC_CONFIG_DIR }
        elseif ($env:APPDATA) { Join-Path $env:APPDATA 'merc' }
        else { Join-Path (Join-Path $HOME '.config') 'merc' }
    return Join-Path $dir 'presets.json'
}

function Read-PresetsFile {
    $p = Get-PresetsPath
    if (-not [IO.File]::Exists($p)) { return @{} }
    $raw = [IO.File]::ReadAllText($p, [Text.UTF8Encoding]::new($false))
    if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
    $parsed = $raw | ConvertFrom-Json -AsHashtable
    if ($parsed -isnot [Collections.IDictionary]) { Fail "invalid presets file: $p" }
    return $parsed
}

function Save-PresetsFile($Data) {
    $p = Get-PresetsPath
    $dir = Split-Path -Parent $p
    if (-not [IO.Directory]::Exists($dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Write-AtomicJson $p $Data
}

function Test-TransientError([string] $Text) {
    if ([string]::IsNullOrEmpty($Text)) { return $false }
    $low = $Text.ToLowerInvariant()
    if ($low -match 'model_not_found|unauthorized|invalid_request|invalid_api_key|rate_limit|insufficient_quota|quota|permission denied|operation not permitted|401|403|429') {
        return $false
    }
    return ($low -match 'server_error|overloaded|500|502|503|504|econnreset|etimedout|connection reset|timed out|timeout|stream disconnected|unexpected eof|network error|socket hang up|temporarily unavailable|bad gateway|service unavailable')
}

function Get-RetryDelays {
    $raw = if ($null -ne $env:MERC_RETRY_DELAYS) { [string]$env:MERC_RETRY_DELAYS } else { '30 60 120' }
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    return @($raw -split '\s+' | Where-Object { $_ -match '^[0-9]+$' } | ForEach-Object { [int]$_ })
}

function Assert-EngineArgs([string] $EngineName, [string[]] $EngArgs) {
    if ($EngineName -ceq 'codex') {
        foreach ($argument in $EngArgs) {
            if ($argument.IndexOf([char]0) -ge 0) { Fail 'Codex arguments must not contain NUL' }
            if ($argument -cmatch '\A--(?:json|ephemeral|output-last-message|cd)(?:=|\z)' -or $argument -cmatch '\A-[^-]*[oC]') {
                Fail 'reserved Codex argument; merc manages --json, -o, -C and session persistence'
            }
        }
    } elseif ($EngineName -ceq 'gemini') {
        foreach ($argument in $EngArgs) {
            if ($argument.IndexOf([char]0) -ge 0) { Fail 'Gemini arguments must not contain NUL' }
            if ($argument -cmatch '\A(?:--output-format|--prompt|--resume)(?:=|\z)' -or $argument -cmatch '\A-(?:o|p|r)') {
                Fail 'reserved Gemini argument; merc manages --output-format, -p and --resume'
            }
        }
    } else {
        foreach ($argument in $EngArgs) {
            if ($argument.IndexOf([char]0) -ge 0) { Fail 'Claude arguments must not contain NUL (not representable in a Windows command line)' }
            if ($argument -cmatch '\A--settings(?:=|\z)') { Fail 'reserved Claude settings argument; merc installs a session-only StopFailure hook' }
            if ($argument -cmatch '\A--(?:name|print|bg|background)(?:=|\z)' -or ($argument -cmatch '\A-[^-].*[np]' -or $argument -cmatch '\A-[np]')) {
                Fail 'reserved Claude mode/name argument; print/background and name overrides are not allowed'
            }
            if ($argument -cmatch '\A--(?:resume|continue|session-id|fork-session)(?:=|\z)' -or ($argument -cmatch '\A-[^-].*[rc]' -or $argument -cmatch '\A-[rc]')) {
                Fail 'reserved Claude session argument; merc assigns the session ID (use merc resume)'
            }
        }
    }
}

function Invoke-PresetCommand($ArgsList) {
    $sub = if ($ArgsList.Count -gt 0) { [string]$ArgsList[0] } else { 'list' }
    if ($ArgsList.Count -gt 0) { $ArgsList.RemoveAt(0) }
    switch -CaseSensitive ($sub) {
        'list' {
            if ($ArgsList.Count -ne 0) { Fail 'preset list takes no arguments' }
            $data = Read-PresetsFile
            foreach ($k in ($data.Keys | Sort-Object)) {
                $entry = $data[$k]
                $eng = if ($entry -is [Collections.IDictionary] -and $entry.ContainsKey('engine')) { [string]$entry.engine } else { 'claude' }
                $ea = if ($entry -is [Collections.IDictionary] -and $entry.ContainsKey('args')) { @($entry.args) -join ' ' } else { '' }
                Write-Output "$k`t$eng`t$ea"
            }
        }
        'show' {
            if ($ArgsList.Count -ne 1) { Fail 'usage: merc preset show <name>' }
            $pname = [string]$ArgsList[0]; Assert-Name $pname
            $data = Read-PresetsFile
            if (-not $data.ContainsKey($pname)) { Fail "preset not found: $pname" }
            $data[$pname] | ConvertTo-Json -Depth 6
        }
        { $_ -cin @('rm', 'delete') } {
            if ($ArgsList.Count -ne 1) { Fail 'usage: merc preset rm <name>' }
            $pname = [string]$ArgsList[0]; Assert-Name $pname
            $data = Read-PresetsFile
            if (-not $data.ContainsKey($pname)) { Fail "preset not found: $pname" }
            $null = $data.Remove($pname)
            Save-PresetsFile $data
            Write-Output "Removed preset $pname"
        }
        'set' {
            if ($ArgsList.Count -lt 1) { Fail 'usage: merc preset set <name> --engine <claude|codex|gemini> [-- <args...>]' }
            $pname = [string]$ArgsList[0]; $ArgsList.RemoveAt(0); Assert-Name $pname
            $peng = $null
            $pargs = @()
            while ($ArgsList.Count -gt 0) {
                $tok = [string]$ArgsList[0]; $ArgsList.RemoveAt(0)
                if ($tok -ceq '--engine') {
                    if ($null -ne $peng -or $ArgsList.Count -eq 0) { Fail '--engine needs claude, codex or gemini' }
                    $peng = [string]$ArgsList[0]; $ArgsList.RemoveAt(0)
                    if ($peng -cnotin @('claude', 'codex', 'gemini')) { Fail "invalid engine '$peng'; use claude, codex or gemini" }
                } elseif ($tok -ceq '--') {
                    $pargs = @($ArgsList.ToArray())
                    break
                } else { Fail "unknown preset set option: $tok (pass engine args after --)" }
            }
            if (-not $peng) { Fail 'preset set requires --engine <claude|codex|gemini>' }
            if ($pargs.Count -gt 0) { Assert-EngineArgs $peng $pargs }
            $data = Read-PresetsFile
            $data[$pname] = @{ engine = $peng; args = $pargs }
            Save-PresetsFile $data
            Write-Output "Saved preset $pname ($peng)"
        }
        default { Fail 'usage: merc preset list | show <name> | set <name> --engine <eng> [-- <args...>] | rm <name>' }
    }
}

function Append-TurnHistory([string] $State, [string] $Name, $TurnObj) {
    $histPath = Join-Path $State "turns-$Name.jsonl"
    [IO.File]::AppendAllText($histPath, ($TurnObj | ConvertTo-Json -Depth 8 -Compress) + "`n", [Text.UTF8Encoding]::new($false))
}

function Get-StateDirectories([string] $RootDir, [string] $CurrentState, [string] $OwnerName, [bool] $AllOwners) {
    $dirs = [Collections.Generic.List[hashtable]]::new()
    if ($AllOwners) {
        $ownersDir = Join-Path $RootDir 'owners'
        if ([IO.Directory]::Exists($ownersDir)) {
            foreach ($d in Get-ChildItem -LiteralPath $ownersDir -Directory -Filter 'owner-*.state' -Force) {
                $lbl = $d.Name -replace '^owner-', '' -replace '\.state$', ''
                $dirs.Add(@{ path = $d.FullName; label = $lbl })
            }
        }
        if ([IO.Directory]::Exists($RootDir)) {
            $hasLegacy = (@(Get-ChildItem -LiteralPath $RootDir -Filter 'session-*.json' -File -Force -ErrorAction SilentlyContinue).Count -gt 0) -or [IO.File]::Exists((Join-Path $RootDir 'messages.jsonl'))
            if ($hasLegacy) { $dirs.Add(@{ path = $RootDir; label = 'default' }) }
        }
    } elseif ([IO.Directory]::Exists($CurrentState)) {
        $dirs.Add(@{ path = $CurrentState; label = if ($OwnerName) { $OwnerName.ToLowerInvariant() } else { 'default' } })
    }
    return @($dirs.ToArray())
}

function Invoke-StatsCommand([string] $RootDir, [string] $CurrentState, [string] $OwnerName, $ArgsList) {
    $wantJson = $false; $allOwners = $false
    foreach ($tok in $ArgsList) {
        if ($tok -ceq '--json') { $wantJson = $true }
        elseif ($tok -ceq '--all-owners') { $allOwners = $true }
        else { Fail "unknown stats option: $tok" }
    }
    $sdirs = Get-StateDirectories $RootDir $CurrentState $OwnerName $allOwners
    $workers = [Collections.Generic.List[hashtable]]::new()
    foreach ($entry in $sdirs) {
        $sdir = [string]$entry.path; $slabel = [string]$entry.label
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($hf in Get-ChildItem -LiteralPath $sdir -Filter 'turns-*.jsonl' -File -Force -ErrorAction SilentlyContinue) {
            $wn = $hf.Name -replace '^turns-', '' -replace '\.jsonl$', ''
            $null = $seen.Add($wn)
            $rows = @()
            foreach ($line in [IO.File]::ReadAllLines($hf.FullName)) {
                if ($line) { try { $rows += ($line | ConvertFrom-Json -AsHashtable) } catch { } }
            }
            if ($rows.Count -eq 0) { continue }
            $eng = if ($rows[0].ContainsKey('engine')) { [string]$rows[0].engine } else { 'claude' }
            $errs = 0; $rets = 0; $inTok = 0L; $caTok = 0L; $outTok = 0L; $dur = 0L
            foreach ($r in $rows) {
                if ($r.ContainsKey('exit_code') -and [int]$r.exit_code -ne 0) { $errs++ }
                if ($r.ContainsKey('retries')) { $rets += [int]$r.retries }
                if ($r.ContainsKey('duration_ms')) { $dur += [long]$r.duration_ms }
                if ($r.ContainsKey('usage') -and $r.usage -is [Collections.IDictionary]) {
                    if ($r.usage.ContainsKey('input_tokens')) { $inTok += [long]$r.usage.input_tokens }
                    if ($r.usage.ContainsKey('cached_tokens')) { $caTok += [long]$r.usage.cached_tokens }
                    if ($r.usage.ContainsKey('output_tokens')) { $outTok += [long]$r.usage.output_tokens }
                }
            }
            $workers.Add(@{ owner = $slabel; name = $wn; engine = $eng; turns = $rows.Count; errors = $errs; retries = $rets; input_tokens = $inTok; cached_tokens = $caTok; output_tokens = $outTok; duration_ms = $dur })
        }
        foreach ($tf in Get-ChildItem -LiteralPath $sdir -Filter 'turn-*.json' -File -Force -ErrorAction SilentlyContinue) {
            $wn = $tf.Name -replace '^turn-', '' -replace '\.json$', ''
            if ($seen.Contains($wn)) { continue }
            try { $r = [IO.File]::ReadAllText($tf.FullName) | ConvertFrom-Json -AsHashtable } catch { continue }
            $eng = if ($r.ContainsKey('engine')) { [string]$r.engine } else { 'claude' }
            $u = if ($r.ContainsKey('usage') -and $r.usage -is [Collections.IDictionary]) { $r.usage } else { @{} }
            $workers.Add(@{
                owner = $slabel; name = $wn; engine = $eng
                turns = if ($r.ContainsKey('seq')) { [int]$r.seq } else { 1 }
                errors = if ($r.ContainsKey('exit_code') -and [int]$r.exit_code -ne 0) { 1 } else { 0 }
                retries = if ($r.ContainsKey('retries')) { [int]$r.retries } else { 0 }
                input_tokens = if ($u.ContainsKey('input_tokens')) { [long]$u.input_tokens } else { 0L }
                cached_tokens = if ($u.ContainsKey('cached_tokens')) { [long]$u.cached_tokens } else { 0L }
                output_tokens = if ($u.ContainsKey('output_tokens')) { [long]$u.output_tokens } else { 0L }
                duration_ms = if ($r.ContainsKey('duration_ms')) { [long]$r.duration_ms } else { 0L }
            })
        }
    }
    $totTurns = 0; $totErr = 0; $totRet = 0; $totIn = 0L; $totCa = 0L; $totOut = 0L; $totDur = 0L
    foreach ($w in $workers) {
        $totTurns += $w.turns; $totErr += $w.errors; $totRet += $w.retries
        $totIn += $w.input_tokens; $totCa += $w.cached_tokens; $totOut += $w.output_tokens; $totDur += $w.duration_ms
    }
    $ownerDisp = if ($allOwners) { 'all' } elseif ($OwnerName) { $OwnerName.ToLowerInvariant() } else { 'default' }
    $payload = @{
        owner = $ownerDisp
        totals = @{ turns = $totTurns; errors = $totErr; retries = $totRet; input_tokens = $totIn; cached_tokens = $totCa; output_tokens = $totOut; duration_ms = $totDur }
        workers = @($workers.ToArray())
    }
    if ($wantJson) { $payload | ConvertTo-Json -Depth 6 -Compress; return }
    Write-Output ('{0,-18} {1,-7} {2,5} {3,4} {4,5} {5,8} {6,8} {7,8} {8,8}' -f 'NAME','ENGINE','TURNS','ERR','RETRY','INPUT','CACHED','OUTPUT','DURATION')
    foreach ($w in $workers) {
        $ds = if ($w.duration_ms -le 0) { '-' } elseif ($w.duration_ms -lt 1000) { "$($w.duration_ms)ms" } else { '{0:F1}s' -f ($w.duration_ms / 1000.0) }
        Write-Output ('{0,-18} {1,-7} {2,5} {3,4} {4,5} {5,8} {6,8} {7,8} {8,8}' -f $w.name,$w.engine,$w.turns,$w.errors,$w.retries,$w.input_tokens,$w.cached_tokens,$w.output_tokens,$ds)
    }
    $tds = if ($totDur -le 0) { '-' } elseif ($totDur -lt 1000) { "${totDur}ms" } else { '{0:F1}s' -f ($totDur / 1000.0) }
    Write-Output ('{0,-18} {1,-7} {2,5} {3,4} {4,5} {5,8} {6,8} {7,8} {8,8}' -f 'TOTAL','-',$totTurns,$totErr,$totRet,$totIn,$totCa,$totOut,$tds)
}

function Invoke-TopCommand([string] $RootDir, [string] $CurrentState, [string] $OwnerName, $ArgsList) {
    $allOwners = $false
    foreach ($tok in $ArgsList) {
        if ($tok -ceq '--once') { }
        elseif ($tok -ceq '--all-owners') { $allOwners = $true }
        elseif ($tok -ceq '--interval') { }
        elseif ($tok -match '^[0-9]+$') { }
        else { Fail "unknown top option: $tok" }
    }
    $sdirs = Get-StateDirectories $RootDir $CurrentState $OwnerName $allOwners
    $ownerDisp = if ($allOwners) { 'all' } elseif ($OwnerName) { $OwnerName.ToLowerInvariant() } else { 'default' }
    $rows = @(); $asks = @(); $recents = @()
    $runningC = 0; $openC = 0
    foreach ($entry in $sdirs) {
        $sdir = [string]$entry.path; $slabel = [string]$entry.label
        foreach ($sf in Get-ChildItem -LiteralPath $sdir -Filter 'session-*.json' -File -Force -ErrorAction SilentlyContinue) {
            $rec = Read-Record $sf.FullName -SkipMissing
            if ($null -eq $rec) { continue }
            $eng = if ($rec.ContainsKey('engine') -and $rec.engine) { [string]$rec.engine } else { 'claude' }
            $st = if ($eng -cin @('codex', 'gemini')) { if (Test-DetachedPidAlive $sdir $eng $rec.name) { 'running' } else { 'open' } } else { 'open' }
            if ($st -ceq 'running') { $runningC++ } else { $openC++ }
            $tp = Join-Path $sdir "turn-$($rec.name).json"
            $seq = 0; $rc = '-'; $sum = '-'
            if ([IO.File]::Exists($tp)) {
                try {
                    $t = [IO.File]::ReadAllText($tp) | ConvertFrom-Json -AsHashtable
                    if ($t.ContainsKey('seq')) { $seq = $t.seq }
                    if ($t.ContainsKey('exit_code')) { $rc = $t.exit_code }
                    if ($t.ContainsKey('last_assistant_message')) { $sum = ([string]$t.last_assistant_message -replace '[\r\n\t]+', ' '); if ($sum.Length -gt 60) { $sum = $sum.Substring(0,60) } }
                } catch { }
            }
            $rows += ('{0,-18} {1,-7} {2,-8} {3,-4} {4,-4} {5}' -f $rec.name,$eng,$st,$seq,$rc,$sum)
        }
        $bp = Join-Path $sdir 'messages.jsonl'
        if ([IO.File]::Exists($bp)) {
            $msgs = @(Read-Messages $bp)
            $replied = [Collections.Generic.HashSet[string]]::new()
            foreach ($m in $msgs) { if ($m.reply_to) { $null = $replied.Add([string]$m.reply_to) } }
            foreach ($m in $msgs) {
                if ($m.kind -ceq 'ask' -and -not $replied.Contains([string]$m.id)) {
                    $asks += "  [$($m.seq)] $slabel $($m.id) $($m.from) -> $($m.to): $($m.body)"
                }
            }
            foreach ($m in ($msgs | Select-Object -Last 5)) {
                $recents += "  [$($m.seq)] $slabel $($m.kind) $($m.from) -> $($m.to): $($m.body)"
            }
        }
    }
    Write-Output "merc top | owner=$ownerDisp | $(Get-Date -Format 'HH:mm:ss') | running=$runningC open=$openC | pending_asks=$($asks.Count)`n"
    Write-Output ('{0,-18} {1,-7} {2,-8} {3,-4} {4,-4} {5}' -f 'NAME','ENGINE','STATE','TURN','EXIT','SUMMARY')
    if ($rows.Count) { foreach ($r in $rows) { Write-Output $r } } else { Write-Output '  (no workers)' }
    Write-Output "`nPending Asks:"
    if ($asks.Count) { foreach ($a in $asks) { Write-Output $a } } else { Write-Output '  (none)' }
    Write-Output "`nRecent Messages:"
    if ($recents.Count) { foreach ($r in $recents) { Write-Output $r } } else { Write-Output '  (none)' }

    $busDir = Join-Path $RootDir 'bus'
    $peersDir = Join-Path $busDir 'peers'
    $busPeerFiles = if ([IO.Directory]::Exists($peersDir)) { @(Get-ChildItem -LiteralPath $peersDir -Filter '*.json' -File -Force | Sort-Object Name) } else { @() }
    $busAsks = @()
    $busBoard = Join-Path $busDir 'messages.jsonl'
    if ([IO.File]::Exists($busBoard)) {
        $bmsgs = @(Read-Messages $busBoard)
        $breplied = [Collections.Generic.HashSet[string]]::new()
        foreach ($m in $bmsgs) { if ($m.reply_to) { $null = $breplied.Add([string]$m.reply_to) } }
        foreach ($m in $bmsgs) {
            if ($m.kind -ceq 'ask' -and -not $breplied.Contains([string]$m.id)) {
                $busAsks += "  [$($m.seq)] $($m.id) $($m.from) -> $($m.to): $($m.body)"
            }
        }
    }
    if ($busPeerFiles.Count -gt 0 -or $busAsks.Count -gt 0) {
        Write-Output "`nController Bus:"
        foreach ($pf in $busPeerFiles) {
            try {
                $p = [IO.File]::ReadAllText($pf.FullName) | ConvertFrom-Json -AsHashtable
                $st = if ($p.ContainsKey('watcher_pid') -and $p.watcher_pid -and (Test-PidAlive ([string]$p.watcher_pid))) { 'online' } else { 'idle' }
                Write-Output "  $($p.name) [$st] ($($p.host)) $($p.project) — $($p.role)"
            } catch { }
        }
        if ($busAsks.Count -gt 0) {
            Write-Output '  Pending Bus Asks:'
            foreach ($a in $busAsks) { Write-Output $a }
        }
    }
}

function Test-PidAlive([string] $RawPid) {
    if (-not $RawPid -or $RawPid -notmatch '^[0-9]+$') { return $false }
    try {
        $proc = [Diagnostics.Process]::GetProcessById([int]$RawPid)
        try { return -not $proc.HasExited } finally { $proc.Dispose() }
    } catch [ArgumentException] { return $false }
}

function Update-BusPeerWatcher([string] $BusDir, [string] $PeerName, $WatcherPid) {
    $peersDir = Join-Path $BusDir 'peers'
    if (-not [IO.Directory]::Exists($peersDir)) { New-Item -ItemType Directory -Path $peersDir -Force | Out-Null }
    $pf = Join-Path $peersDir "$PeerName.json"
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ([IO.File]::Exists($pf)) {
        $p = [IO.File]::ReadAllText($pf) | ConvertFrom-Json -AsHashtable
        $p.watcher_pid = $WatcherPid
        $p.updated_at = $now
    } else {
        $p = @{ name = $PeerName; project = ''; role = ''; host = 'unknown'; session_id = ''; watcher_pid = $WatcherPid; registered_at = $now; updated_at = $now }
    }
    Write-AtomicJson $pf $p
}

function Invoke-BusCommand([string] $RootDir, $ArgsList) {
    if ($ArgsList.Count -eq 0) { Fail 'bus needs register, unregister, peers, post, ask, reply, inbox, watch or log' }
    $sub = [string]$ArgsList[0]; $ArgsList.RemoveAt(0)
    $busDir = Join-Path $RootDir 'bus'
    $peersDir = Join-Path $busDir 'peers'
    foreach ($d in @($RootDir, $busDir, $peersDir)) {
        if (-not [IO.Directory]::Exists($d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
    switch -CaseSensitive ($sub) {
        'register' {
            if ($ArgsList.Count -lt 1) { Fail 'usage: merc bus register <name> [--project <dir>] [--role <text>] [--host <host>] [--session-id <id>] [--pid <pid>]' }
            $pname = [string]$ArgsList[0]; $ArgsList.RemoveAt(0); Assert-Name $pname
            if ($pname -ceq 'all') { Fail "peer name cannot be 'all'" }
            $proj = (Get-Location).ProviderPath; $role = ''; $peerHost = 'unknown'; $sess = ''; $wpid = $null; $wpidSet = $false
            while ($ArgsList.Count -gt 0) {
                $optTok = [string]$ArgsList[0]; $ArgsList.RemoveAt(0)
                if ($ArgsList.Count -eq 0) { Fail "$optTok needs a value" }
                $valTok = [string]$ArgsList[0]; $ArgsList.RemoveAt(0)
                switch -CaseSensitive ($optTok) {
                    '--project' { $proj = $valTok }
                    '--role' { $role = $valTok }
                    '--host' { $peerHost = $valTok }
                    '--session-id' { $sess = $valTok }
                    '--pid' { if ($valTok -notmatch '^[0-9]+$') { Fail '--pid needs a positive integer' }; $wpid = [long]$valTok; $wpidSet = $true }
                    default { Fail "unknown bus register option: $optTok" }
                }
            }
            $pf = Join-Path $peersDir "$pname.json"
            if (-not $wpidSet -and [IO.File]::Exists($pf)) {
                try {
                    $existing = [IO.File]::ReadAllText($pf) | ConvertFrom-Json -AsHashtable
                    if ($existing.ContainsKey('watcher_pid') -and $existing.watcher_pid -and (Test-PidAlive ([string]$existing.watcher_pid))) {
                        $wpid = [long]$existing.watcher_pid
                    }
                } catch { }
            }
            $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            $rec = @{ name = $pname; project = $proj; role = $role; host = $peerHost; session_id = $sess; watcher_pid = $wpid; registered_at = $now; updated_at = $now }
            Write-AtomicJson $pf $rec
            Write-Output "Registered peer $pname`t$peerHost`t$proj`t$role"
        }
        'unregister' {
            if ($ArgsList.Count -ne 1) { Fail 'usage: merc bus unregister <name>' }
            $pname = [string]$ArgsList[0]; Assert-Name $pname
            $pf = Join-Path $peersDir "$pname.json"
            if (-not [IO.File]::Exists($pf)) { Fail "peer not found: $pname" }
            [IO.File]::Delete($pf)
            Write-Output "Unregistered peer $pname"
        }
        'peers' {
            $wantJson = $false
            foreach ($tok in $ArgsList) {
                if ($tok -ceq '--json') { $wantJson = $true }
                else { Fail "unknown bus peers option: $tok" }
            }
            $peers = @()
            foreach ($pf in (Get-ChildItem -LiteralPath $peersDir -Filter '*.json' -File -Force | Sort-Object Name)) {
                try {
                    $p = [IO.File]::ReadAllText($pf.FullName) | ConvertFrom-Json -AsHashtable
                    $p['state'] = if ($p.ContainsKey('watcher_pid') -and $p.watcher_pid -and (Test-PidAlive ([string]$p.watcher_pid))) { 'online' } else { 'idle' }
                    $peers += $p
                } catch { }
            }
            if ($wantJson) { @{ peers = @($peers) } | ConvertTo-Json -Depth 6 -Compress; return }
            Write-Output ('{0,-16} {1,-7} {2,-12} {3,-32} {4,-28} {5}' -f 'NAME','STATE','HOST','PROJECT','ROLE','LAST_SEEN')
            foreach ($p in $peers) {
                $dt = [DateTimeOffset]::FromUnixTimeSeconds([long]$p.updated_at).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
                Write-Output ('{0,-16} {1,-7} {2,-12} {3,-32} {4,-28} {5}' -f $p.name,$p.state,$p.host,$p.project,$p.role,$dt)
            }
        }
        { $_ -cin @('post','ask','reply','inbox','log','watch') } {
            $recipient = $null
            if ($sub -ceq 'watch') {
                for ($i = 0; $i -lt $ArgsList.Count; $i++) {
                    if ($ArgsList[$i] -cin @('--worker', '--all')) { Fail 'bus watch does not accept --worker or --all' }
                    if ($ArgsList[$i] -ceq '--for' -and $i + 1 -lt $ArgsList.Count) { $recipient = [string]$ArgsList[$i + 1] }
                }
                if (-not $recipient) { Fail '--for required' }
                Assert-Name $recipient
            }
            $script:state = $busDir
            $script:owner = 'bus'
            $msgTokens = [Collections.Generic.List[string]]::new()
            $msgTokens.Add($sub)
            foreach ($a in $ArgsList) { $msgTokens.Add([string]$a) }
            $savedTokens = $script:tokens
            $script:tokens = $msgTokens
            try {
                if ($sub -ceq 'watch') { Update-BusPeerWatcher $busDir $recipient $PID }
                Invoke-Message
            } finally {
                if ($sub -ceq 'watch') { Update-BusPeerWatcher $busDir $recipient $null }
                $script:tokens = $savedTokens
            }
        }
        default { Fail 'bus needs register, unregister, peers, post, ask, reply, inbox, watch or log' }
    }
}

function Test-DetachedPidAlive([string] $State, [string] $EngineName, [string] $Name) {
    $pidPath = Join-Path $State "$EngineName-pid-$Name"
    if (-not [IO.File]::Exists($pidPath)) { return $false }
    $raw = [IO.File]::ReadAllText($pidPath).Trim()
    if ($raw -notmatch '^[0-9]+$') { return $false }
    try {
        $proc = [Diagnostics.Process]::GetProcessById([int]$raw)
        try { return -not $proc.HasExited } finally { $proc.Dispose() }
    } catch [ArgumentException] { return $false }
}

function Test-CodexPidAlive([string] $State, [string] $Name) {
    return (Test-DetachedPidAlive $State 'codex' $Name)
}

function Invoke-CodexRun([string] $State, [string] $Name, [string] $PromptPath) {
    $recordPath = Join-Path $State "session-$($Name.ToLowerInvariant()).json"
    $argsPath = Join-Path $State "codex-args-$Name.json"
    $pidPath = Join-Path $State "codex-pid-$Name"
    $logPath = Join-Path $State "codex-log-$Name.jsonl"
    $errPath = Join-Path $State "codex-err-$Name.log"
    $outPath = Join-Path $State "codex-out-$Name.txt"
    $turnPath = Join-Path $State "turn-$Name.json"
    $rc = 0
    $msg = ''
    $threadId = ''
    $retries = 0
    $usage = $null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $delays = Get-RetryDelays
    try {
        $record = Read-Record $recordPath
        $directory = [string]$record.directory
        $uuid = if ($record.ContainsKey('codexThreadId')) { [string]$record.codexThreadId } else { '-' }
        $savedArgs = @()
        if ([IO.File]::Exists($argsPath)) {
            $parsed = [IO.File]::ReadAllText($argsPath) | ConvertFrom-Json
            if ($null -ne $parsed) { $savedArgs = @($parsed | ForEach-Object { [string]$_ }) }
        }
        $codexCmd = Get-Command codex -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $codexCmd) {
            [IO.File]::WriteAllText($errPath, "codex is not on PATH`n", [Text.UTF8Encoding]::new($false))
            $rc = 127
        } else {
            $cliArgs = [Collections.Generic.List[string]]::new()
            $cliArgs.Add('exec')
            if ($uuid -and $uuid -cne '-') {
                $cliArgs.Add('resume'); $cliArgs.Add('--json'); $cliArgs.Add('-o'); $cliArgs.Add($outPath)
                $pendingSandbox = $false; $pendingAddDir = $false; $pendingColor = $false
                $addDirs = [Collections.Generic.List[string]]::new()
                foreach ($a in $savedArgs) {
                    if ($pendingSandbox) { $pendingSandbox = $false; $cliArgs.Add('-c'); $cliArgs.Add("sandbox_mode=`"$a`""); continue }
                    if ($pendingAddDir) { $pendingAddDir = $false; $addDirs.Add($a); continue }
                    if ($pendingColor) { $pendingColor = $false; continue }
                    if ($a -cin @('-s', '--sandbox')) { $pendingSandbox = $true }
                    elseif ($a.StartsWith('--sandbox=')) { $cliArgs.Add('-c'); $cliArgs.Add("sandbox_mode=`"$($a.Substring(10))`"") }
                    elseif ($a -ceq '--add-dir') { $pendingAddDir = $true }
                    elseif ($a.StartsWith('--add-dir=')) { $addDirs.Add($a.Substring(10)) }
                    elseif ($a -ceq '--color') { $pendingColor = $true }
                    elseif ($a.StartsWith('--color=')) { }
                    elseif ($a -cne '--approve-for-me') { $cliArgs.Add($a) }
                }
                if ($addDirs.Count -gt 0) {
                    $rootsJson = if ($addDirs.Count -eq 1) { "[$($addDirs[0] | ConvertTo-Json -Compress)]" } else { @($addDirs) | ConvertTo-Json -Compress }
                    $cliArgs.Add('-c'); $cliArgs.Add("sandbox_workspace_write.writable_roots=$rootsJson")
                }
                $cliArgs.Add($uuid); $cliArgs.Add('-')
            } else {
                $cliArgs.Add('--json'); $cliArgs.Add('-o'); $cliArgs.Add($outPath)
                foreach ($a in $savedArgs) { $cliArgs.Add($a) }
                $cliArgs.Add('-')
            }
            $promptText = [IO.File]::ReadAllText($PromptPath, [Text.UTF8Encoding]::new($false))
            $stdout = ''; $stderr = ''
            while ($true) {
                $start = [Diagnostics.ProcessStartInfo]::new($codexCmd.Source)
                $start.WorkingDirectory = $directory
                $start.UseShellExecute = $false
                $start.RedirectStandardInput = $true
                $start.RedirectStandardOutput = $true
                $start.RedirectStandardError = $true
                $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
                $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
                foreach ($a in $cliArgs) { $start.ArgumentList.Add($a) }
                $proc = [Diagnostics.Process]::Start($start)
                $proc.StandardInput.Write($promptText)
                $proc.StandardInput.Close()
                $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
                $stderrTask = $proc.StandardError.ReadToEndAsync()
                $proc.WaitForExit()
                $rc = $proc.ExitCode
                $stdout = $stdoutTask.GetAwaiter().GetResult()
                $stderr = $stderrTask.GetAwaiter().GetResult()
                [IO.File]::WriteAllText($logPath, $stdout, [Text.UTF8Encoding]::new($false))
                [IO.File]::WriteAllText($errPath, $stderr, [Text.UTF8Encoding]::new($false))
                $proc.Dispose()
                if ($rc -eq 0) { break }
                if ($retries -lt $delays.Count -and (Test-TransientError "$stderr`n$stdout")) {
                    $delay = $delays[$retries]; $retries++
                    [IO.File]::AppendAllText($errPath, "[merc] transient error (rc=$rc), retrying in ${delay}s (attempt $retries/$($delays.Count))`n")
                    Start-Sleep -Seconds $delay
                    continue
                }
                break
            }
            $inTok = 0L; $caTok = 0L; $outTok = 0L; $hasUsage = $false
            foreach ($line in ($stdout -split "`r?`n")) {
                if (-not $line) { continue }
                try {
                    $ev = $line | ConvertFrom-Json -AsHashtable
                    if (-not $threadId -and $ev['type'] -ceq 'thread.started' -and $ev['thread_id']) { $threadId = [string]$ev['thread_id'] }
                    if ($ev['type'] -ceq 'item.completed' -and $ev['item'] -and $ev['item']['type'] -ceq 'agent_message') { $msg = [string]$ev['item']['text'] }
                    elseif (-not $msg -and $ev['type'] -ceq 'turn.failed' -and $ev['error']) { $msg = [string]$ev['error']['message'] }
                    elseif (-not $msg -and $ev['type'] -ceq 'error' -and $ev['message']) { $msg = [string]$ev['message'] }
                    if ($ev['type'] -ceq 'turn.completed' -and $ev['usage'] -is [Collections.IDictionary]) {
                        $hasUsage = $true
                        if ($ev['usage'].ContainsKey('input_tokens')) { $inTok += [long]$ev['usage']['input_tokens'] }
                        if ($ev['usage'].ContainsKey('cached_input_tokens')) { $caTok += [long]$ev['usage']['cached_input_tokens'] }
                        if ($ev['usage'].ContainsKey('output_tokens')) { $outTok += [long]$ev['usage']['output_tokens'] }
                    }
                } catch { }
            }
            if ($hasUsage) { $usage = @{ input_tokens = $inTok; cached_tokens = $caTok; output_tokens = $outTok } }
            if ([IO.File]::Exists($outPath) -and (Get-Item -LiteralPath $outPath).Length -gt 0) {
                $msg = [IO.File]::ReadAllText($outPath, [Text.UTF8Encoding]::new($false))
            }
            if (-not $msg -and $stderr) { $msg = (($stderr -split "`r?`n") | Select-Object -Last 40) -join "`n" }
            if (-not $msg -and $rc -ne 0) { $msg = "codex exited with status $rc" }
            if ($threadId -and (-not $uuid -or $uuid -ceq '-')) {
                $record.codexThreadId = $threadId
                Write-AtomicJson $recordPath $record
                $uuid = $threadId
            }
        }
        $seq = if ([IO.File]::Exists($turnPath)) { ([IO.File]::ReadAllText($turnPath) | ConvertFrom-Json).seq + 1 } else { 1 }
        $turn = @{
            name = $Name; session_id = if ($uuid -ceq '-') { '' } else { $uuid }; seq = $seq
            timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); transcript_path = $logPath
            last_assistant_message = [string]$msg; engine = 'codex'; exit_code = $rc
            duration_ms = [long]$sw.ElapsedMilliseconds; retries = $retries
        }
        if ($null -ne $usage) { $turn.usage = $usage }
        Write-AtomicJson $turnPath $turn
        Append-TurnHistory $State $Name $turn
    } finally {
        if ([IO.File]::Exists($PromptPath)) { [IO.File]::Delete($PromptPath) }
        if ([IO.File]::Exists($outPath)) { [IO.File]::Delete($outPath) }
        if ([IO.File]::Exists($pidPath) -and [IO.File]::ReadAllText($pidPath).Trim() -ceq [string]$PID) {
            [IO.File]::Delete($pidPath)
        }
    }
}

if ($args.Count -eq 3 -and $args[0] -ceq '--internal-stop') {
    Assert-Name $args[2]
    $path = Join-Path $args[1] "turn-$($args[2]).json"
    $event = [Console]::In.ReadToEnd() | ConvertFrom-Json -AsHashtable
    $seq = if ([IO.File]::Exists($path)) { ([IO.File]::ReadAllText($path) | ConvertFrom-Json).seq + 1 } else { 1 }
    $turn = @{ name = $args[2]; session_id = [string]$event['session_id']; seq = $seq
        timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); transcript_path = [string]$event['transcript_path']
        last_assistant_message = [string]$event['last_assistant_message'] }
    [IO.File]::WriteAllText("$path.$PID", ($turn | ConvertTo-Json -Compress))
    [IO.File]::Move("$path.$PID", $path, $true)
    exit 0
}

function Invoke-GeminiRun([string] $State, [string] $Name, [string] $PromptPath) {
    $recordPath = Join-Path $State "session-$($Name.ToLowerInvariant()).json"
    $argsPath = Join-Path $State "gemini-args-$Name.json"
    $pidPath = Join-Path $State "gemini-pid-$Name"
    $logPath = Join-Path $State "gemini-log-$Name.jsonl"
    $errPath = Join-Path $State "gemini-err-$Name.log"
    $turnPath = Join-Path $State "turn-$Name.json"
    $rc = 0; $msg = ''; $gSid = ''; $retries = 0; $usage = $null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $delays = Get-RetryDelays
    try {
        $record = Read-Record $recordPath
        $directory = [string]$record.directory
        $uuid = if ($record.ContainsKey('geminiSessionId')) { [string]$record.geminiSessionId } else { '-' }
        $savedArgs = @()
        if ([IO.File]::Exists($argsPath)) {
            $parsed = [IO.File]::ReadAllText($argsPath) | ConvertFrom-Json
            if ($null -ne $parsed) { $savedArgs = @($parsed | ForEach-Object { [string]$_ }) }
        }
        $gCmd = Get-Command gemini -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $gCmd) {
            [IO.File]::WriteAllText($errPath, "gemini is not on PATH`n", [Text.UTF8Encoding]::new($false))
            $rc = 127
        } else {
            $promptText = [IO.File]::ReadAllText($PromptPath, [Text.UTF8Encoding]::new($false))
            $useStdin = [Text.Encoding]::UTF8.GetByteCount($promptText) -gt 65536
            $cliArgs = [Collections.Generic.List[string]]::new()
            if ($uuid -and $uuid -cne '-') { $cliArgs.Add('--resume'); $cliArgs.Add($uuid) }
            $cliArgs.Add('--output-format'); $cliArgs.Add('stream-json')
            foreach ($a in $savedArgs) { $cliArgs.Add($a) }
            $cliArgs.Add('-p'); $cliArgs.Add($(if ($useStdin) { 'Follow the instructions on stdin.' } else { $promptText }))
            $stdout = ''; $stderr = ''
            while ($true) {
                $start = [Diagnostics.ProcessStartInfo]::new($gCmd.Source)
                $start.WorkingDirectory = $directory
                $start.UseShellExecute = $false
                $start.RedirectStandardInput = $true
                $start.RedirectStandardOutput = $true
                $start.RedirectStandardError = $true
                $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
                $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
                foreach ($a in $cliArgs) { $start.ArgumentList.Add($a) }
                $proc = [Diagnostics.Process]::Start($start)
                if ($useStdin) { $proc.StandardInput.Write($promptText) }
                $proc.StandardInput.Close()
                $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
                $stderrTask = $proc.StandardError.ReadToEndAsync()
                $proc.WaitForExit()
                $rc = $proc.ExitCode
                $stdout = $stdoutTask.GetAwaiter().GetResult()
                $stderr = $stderrTask.GetAwaiter().GetResult()
                [IO.File]::WriteAllText($logPath, $stdout, [Text.UTF8Encoding]::new($false))
                [IO.File]::WriteAllText($errPath, $stderr, [Text.UTF8Encoding]::new($false))
                $proc.Dispose()
                if ($rc -eq 0) { break }
                if ($retries -lt $delays.Count -and (Test-TransientError "$stderr`n$stdout")) {
                    $delay = $delays[$retries]; $retries++
                    [IO.File]::AppendAllText($errPath, "[merc] transient error (rc=$rc), retrying in ${delay}s (attempt $retries/$($delays.Count))`n")
                    Start-Sleep -Seconds $delay
                    continue
                }
                break
            }
            $sb = [Text.StringBuilder]::new(); $resMsg = ''; $errMsg = ''
            $inTok = 0L; $caTok = 0L; $outTok = 0L; $hasUsage = $false
            foreach ($line in ($stdout -split "`r?`n")) {
                if (-not $line) { continue }
                try {
                    $ev = $line | ConvertFrom-Json -AsHashtable
                    if (-not $gSid -and $ev['type'] -ceq 'init') {
                        if ($ev.ContainsKey('session_id') -and $ev['session_id']) { $gSid = [string]$ev['session_id'] }
                        elseif ($ev.ContainsKey('sessionId') -and $ev['sessionId']) { $gSid = [string]$ev['sessionId'] }
                    }
                    if ($ev['type'] -ceq 'message' -and ($ev['role'] -cin @('assistant', 'model')) -and $ev['content'] -is [string]) {
                        $null = $sb.Append([string]$ev['content'])
                    } elseif ($ev['type'] -ceq 'result') {
                        if ($ev.ContainsKey('response') -and $ev['response'] -is [string]) { $resMsg = [string]$ev['response'] }
                        elseif ($ev.ContainsKey('result') -and $ev['result'] -is [string]) { $resMsg = [string]$ev['result'] }
                        $st = if ($ev.ContainsKey('stats') -and $ev['stats'] -is [Collections.IDictionary]) { $ev['stats'] } elseif ($ev.ContainsKey('usage') -and $ev['usage'] -is [Collections.IDictionary]) { $ev['usage'] } else { $null }
                        if ($null -ne $st) {
                            $hasUsage = $true
                            if ($st.ContainsKey('input_tokens')) { $inTok += [long]$st['input_tokens'] } elseif ($st.ContainsKey('prompt_tokens')) { $inTok += [long]$st['prompt_tokens'] }
                            if ($st.ContainsKey('cached_tokens')) { $caTok += [long]$st['cached_tokens'] } elseif ($st.ContainsKey('cached')) { $caTok += [long]$st['cached'] }
                            if ($st.ContainsKey('output_tokens')) { $outTok += [long]$st['output_tokens'] } elseif ($st.ContainsKey('candidates_tokens')) { $outTok += [long]$st['candidates_tokens'] }
                        }
                    } elseif ($ev['type'] -ceq 'error') {
                        if ($ev.ContainsKey('message') -and $ev['message'] -is [string]) { $errMsg = [string]$ev['message'] }
                        elseif ($ev.ContainsKey('error') -and $ev['error'] -is [string]) { $errMsg = [string]$ev['error'] }
                    }
                } catch { }
            }
            $msg = if ($sb.Length -gt 0) { $sb.ToString() } elseif ($resMsg) { $resMsg } elseif ($errMsg) { $errMsg } else { '' }
            if ($hasUsage) { $usage = @{ input_tokens = $inTok; cached_tokens = $caTok; output_tokens = $outTok } }
            if (-not $msg -and $stderr) { $msg = (($stderr -split "`r?`n") | Select-Object -Last 40) -join "`n" }
            if (-not $msg -and $rc -ne 0) { $msg = "gemini exited with status $rc" }
            if ($gSid -and (-not $uuid -or $uuid -ceq '-')) {
                $record.geminiSessionId = $gSid
                Write-AtomicJson $recordPath $record
                $uuid = $gSid
            }
        }
        $seq = if ([IO.File]::Exists($turnPath)) { ([IO.File]::ReadAllText($turnPath) | ConvertFrom-Json).seq + 1 } else { 1 }
        $turn = @{
            name = $Name; session_id = if ($uuid -ceq '-') { '' } else { $uuid }; seq = $seq
            timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); transcript_path = $logPath
            last_assistant_message = [string]$msg; engine = 'gemini'; exit_code = $rc
            duration_ms = [long]$sw.ElapsedMilliseconds; retries = $retries
        }
        if ($null -ne $usage) { $turn.usage = $usage }
        Write-AtomicJson $turnPath $turn
        Append-TurnHistory $State $Name $turn
    } finally {
        if ([IO.File]::Exists($PromptPath)) { [IO.File]::Delete($PromptPath) }
        if ([IO.File]::Exists($pidPath) -and [IO.File]::ReadAllText($pidPath).Trim() -ceq [string]$PID) {
            [IO.File]::Delete($pidPath)
        }
    }
}

if ($args.Count -eq 4 -and $args[0] -ceq '--internal-codex-run') {
    Assert-Name $args[2]
    Invoke-CodexRun ([string]$args[1]) ([string]$args[2]) ([string]$args[3])
    exit 0
}
if ($args.Count -eq 4 -and $args[0] -ceq '--internal-gemini-run') {
    Assert-Name $args[2]
    Invoke-GeminiRun ([string]$args[1]) ([string]$args[2]) ([string]$args[3])
    exit 0
}

if ($args.Count -eq 2 -and $args[0] -ceq '--internal-retry') { Invoke-RetryFailure ([string]$args[1]) }

# Dispatch only a leading internal token; literals inside public argv remain ordinary data.
if ($args.Count -gt 0 -and $args[0] -ceq '--internal-host') {
    if ($args.Count -ne 2) {
        [Console]::Error.WriteLine('merc: internal host needs exactly one bootstrap path')
        exit 1
    }
    Invoke-InternalHost ([string]$args[1])
    exit 1
}

$lock = $null
$bootstrapDirectory = $null
$console = $null
try {
    $tokens = [Collections.Generic.List[string]]::new()
    foreach ($argument in $args) { $tokens.Add([string]$argument) }
    $check = $false
    $controller = $null
    $owner = $null
    $engineOption = $null
    $presetOption = $null
    $stateOption = $null
    $terminalPathOption = $null
    $terminalArguments = [Collections.Generic.List[string]]::new()
    while ($tokens.Count -gt 0 -and $tokens[0] -cin @('--owner', '--controller', '--engine', '--preset', '--state-dir', '--check', '--terminal-path', '--terminal-arg')) {
        $option = $tokens[0]; $tokens.RemoveAt(0)
        if ($option -ceq '--check') {
            if ($check) { Fail 'duplicate --check' }
            $check = $true
        } elseif ($tokens.Count -eq 0) { Fail "$option needs one value" }
        elseif ($option -ceq '--engine') {
            if ($null -ne $engineOption -or $tokens[0] -cnotin @('claude', 'codex', 'gemini')) { Fail '--engine needs claude, codex or gemini' }
            $engineOption = $tokens[0]; $tokens.RemoveAt(0)
        } elseif ($option -ceq '--preset') {
            if ($null -ne $presetOption) { Fail 'duplicate --preset' }
            $presetOption = $tokens[0]; $tokens.RemoveAt(0); Assert-Name $presetOption
        } elseif ($option -ceq '--owner') {
            if ($null -ne $owner -or [string]::IsNullOrEmpty($tokens[0]) -or
                $tokens[0] -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z') { Fail '--owner needs a valid controller ID' }
            $owner = $tokens[0]; $tokens.RemoveAt(0)
        } elseif ($option -ceq '--controller') {
            if ($controller -or !$tokens[0] -or $tokens[0].Length -gt 64 -or (Has-Controls $tokens[0])) { Fail 'invalid controller name' }
            $controller = $tokens[0]; $tokens.RemoveAt(0)
        } elseif ($option -ceq '--state-dir') {
            if ($null -ne $stateOption -or [string]::IsNullOrEmpty($tokens[0])) { Fail '--state-dir needs one path' }
            $stateOption = $tokens[0]; $tokens.RemoveAt(0)
        } elseif ($option -ceq '--terminal-path') {
            if ($null -ne $terminalPathOption) { Fail 'duplicate --terminal-path' }
            $terminalPathOption = $tokens[0]; $tokens.RemoveAt(0)
        } else { $terminalArguments.Add($tokens[0]); $tokens.RemoveAt(0) }
    }
    if ($tokens.Count -eq 0) { Usage; exit 2 }
    $action = $tokens[0]; $tokens.RemoveAt(0)
    if ($action -cin @('help', '-h', '--help')) { Usage; exit 0 }
    switch -CaseSensitive ($action) {
        'version' {
            if ($tokens.Count) { Fail 'version takes no arguments' }
            $Version
            exit 0
        }
        'skill' {
            if ($tokens.Count -lt 1 -or $tokens[0] -cne 'install') { Fail 'usage: merc skill install [--force] [directory]' }
            $tokens.RemoveAt(0)
            $forceSkill = $false
            $dest = $null
            foreach ($tok in $tokens) {
                if ($tok -ceq '--force') { $forceSkill = $true }
                elseif ($tok.StartsWith('-')) { Fail "unknown skill install option: $tok" }
                elseif ($null -eq $dest) { $dest = $tok }
                else { Fail 'usage: merc skill install [--force] [directory]' }
            }
            $config = $env:CLAUDE_CONFIG_DIR ? $env:CLAUDE_CONFIG_DIR : "$HOME/.claude"
            if (-not $dest) { $dest = "$config/skills/merc" }
            $srcSkill = Join-Path $PSScriptRoot 'skills/merc'
            $target = Join-Path $dest 'SKILL.md'
            if (-not $forceSkill -and (Test-Path -LiteralPath $target) -and (Get-Item -LiteralPath $target).Length) {
                "Kept existing $target"
            } else {
                New-Item -ItemType Directory -Path $dest -Force | Out-Null
                Copy-Item -LiteralPath (Join-Path $srcSkill 'SKILL.md') -Destination $target -Force
                "Installed $target"
            }
            $srcRefs = Join-Path $srcSkill 'references'
            if ([IO.Directory]::Exists($srcRefs)) {
                $destRefs = Join-Path $dest 'references'
                New-Item -ItemType Directory -Path $destRefs -Force | Out-Null
                foreach ($rf in Get-ChildItem -LiteralPath $srcRefs -Filter '*.md' -File) {
                    $rt = Join-Path $destRefs $rf.Name
                    if (-not $forceSkill -and (Test-Path -LiteralPath $rt) -and (Get-Item -LiteralPath $rt).Length) {
                        "Kept existing $rt"
                    } else {
                        Copy-Item -LiteralPath $rf.FullName -Destination $rt -Force
                        "Installed $rt"
                    }
                }
            }
            exit 0
        }
        'preset' {
            Invoke-PresetCommand $tokens
            exit 0
        }
        'bus' {
            if ($null -ne $owner) { Fail 'bus is machine-wide and does not take --owner' }
            $rootDir = if ($null -ne $stateOption) { $stateOption } elseif ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'merc' } else { Join-Path $HOME '.local/state/merc' }
            Invoke-BusCommand $rootDir $tokens
            exit 0
        }
        'stats' {
            $rootDir = if ($null -ne $stateOption) { $stateOption } elseif ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'merc' } else { Join-Path $HOME '.local/state/merc' }
            $curState = if ($null -ne $owner) { Join-Path (Join-Path $rootDir 'owners') ('owner-' + $owner.ToLowerInvariant() + '.state') } else { $rootDir }
            Invoke-StatsCommand $rootDir $curState $owner $tokens
            exit 0
        }
        'top' {
            $rootDir = if ($null -ne $stateOption) { $stateOption } elseif ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'merc' } else { Join-Path $HOME '.local/state/merc' }
            $curState = if ($null -ne $owner) { Join-Path (Join-Path $rootDir 'owners') ('owner-' + $owner.ToLowerInvariant() + '.state') } else { $rootDir }
            Invoke-TopCommand $rootDir $curState $owner $tokens
            exit 0
        }
        { $_ -cin @('open', 'resume') } {
            if ($tokens.Count -lt 1) { Fail "$action needs a name" }
        }
        'send' { if ($tokens.Count -lt 2) { Fail 'send needs name and message (or --file <path> or -)' } }
        'read' { if ($tokens.Count -lt 1) { Fail 'read needs a name' } }
        'tail' { if ($tokens.Count -lt 1) { Fail 'tail needs a name' } }
        'stop' { if ($tokens.Count -ne 1) { Fail 'stop needs exactly one name' } }
        'wait' { if ($tokens.Count -lt 1) { Fail 'wait needs a name' } }
        'close' { if ($tokens.Count -lt 1) { Fail 'close needs a name' } }
        { $_ -cin @('clear', 'view') } { if ($tokens.Count -ne 1) { Fail "$action needs exactly one name" } }
        'compact' { if ($tokens.Count -lt 1 -or $tokens.Count -gt 2) { Fail 'compact needs name and optional one-line instructions' } }
        'msg' { if ($check) { Fail '--check is not supported for msg' } }
        'list' { if ($tokens.Count -ne 0) { Fail 'list takes no arguments' } }
        default { Usage; exit 2 }
    }
    $isLaunch = $action -cin @('open', 'resume')
    $name = $null
    $directory = $null
    $directoryExplicit = $false
    $worktreeBranch = $null
    $cleanupWorktree = $false
    $sessionUuid = $null
    $previousFingerprint = $null
    $claudeArguments = @()
    $instructions = ''
    if (-not $isLaunch -and ($null -ne $terminalPathOption -or $terminalArguments.Count -gt 0)) {
        Fail 'terminal options are only valid with open/resume'
    }
    if ($action -ceq 'close') {
        foreach ($tok in $tokens) {
            if ($tok -ceq '--cleanup-worktree') { $cleanupWorktree = $true }
            elseif ($tok.StartsWith('-')) { Fail "unknown close option: $tok" }
            elseif ($null -eq $name) { $name = $tok; Assert-Name $name }
            else { Fail 'close takes exactly one name' }
        }
        if ($null -eq $name) { Fail 'close needs a name' }
    } elseif ($action -cnotin 'list','msg') {
        if (-not $isLaunch) { $name = $tokens[0]; $tokens.RemoveAt(0); Assert-Name $name }
    }
    if ($isLaunch) {
        $pos = [Collections.Generic.List[string]]::new()
        $extraArgs = @()
        $explicitDirOpt = $null
        while ($tokens.Count -gt 0) {
            $tok = $tokens[0]; $tokens.RemoveAt(0)
            if ($tok -ceq '--') { $extraArgs = @($tokens.ToArray()); break }
            elseif ($tok -ceq '--engine') {
                if ($null -ne $engineOption -or $tokens.Count -eq 0 -or $tokens[0] -cnotin @('claude','codex','gemini')) { Fail '--engine needs claude, codex or gemini' }
                $engineOption = $tokens[0]; $tokens.RemoveAt(0)
            } elseif ($tok -ceq '--controller') {
                if ($controller -or $tokens.Count -eq 0 -or !$tokens[0] -or $tokens[0].Length -gt 64 -or (Has-Controls $tokens[0])) { Fail 'invalid controller name' }
                $controller = $tokens[0]; $tokens.RemoveAt(0)
            } elseif ($tok -ceq '--dir') {
                if ($null -ne $explicitDirOpt -or $tokens.Count -eq 0 -or !$tokens[0]) { Fail '--dir needs a directory path' }
                $explicitDirOpt = $tokens[0]; $tokens.RemoveAt(0)
            } elseif ($tok -ceq '--preset') {
                if ($null -ne $presetOption -or $tokens.Count -eq 0) { Fail '--preset needs a preset name' }
                $presetOption = $tokens[0]; $tokens.RemoveAt(0); Assert-Name $presetOption
            } elseif ($tok -ceq '--worktree') {
                if ($action -cne 'open') { Fail '--worktree is only supported on open' }
                if ($null -ne $worktreeBranch -or $tokens.Count -eq 0 -or !$tokens[0]) { Fail '--worktree needs a branch name' }
                $worktreeBranch = $tokens[0]; $tokens.RemoveAt(0)
            } elseif ($tok.StartsWith('-')) { Fail "unknown option '$tok' before --; pass engine arguments after --" }
            else { $pos.Add($tok) }
        }
        if ($pos.Count -lt 1) { Fail "$action needs a name" }
        $name = $pos[0]; Assert-Name $name
        $posDir = $null
        if ($action -ceq 'resume') {
            if ($pos.Count -eq 2) {
                if (Test-Uuid $pos[1]) { $sessionUuid = $pos[1].ToLowerInvariant() } else { $posDir = $pos[1] }
            } elseif ($pos.Count -eq 3) {
                if (-not (Test-Uuid $pos[1])) { Fail 'extra arguments must follow --' }
                $sessionUuid = $pos[1].ToLowerInvariant(); $posDir = $pos[2]
            } elseif ($pos.Count -gt 3) { Fail 'extra arguments must follow --' }
        } else {
            if ($pos.Count -eq 2) { $posDir = $pos[1] }
            elseif ($pos.Count -gt 2) { Fail 'extra arguments must follow --' }
        }
        if ($null -ne $explicitDirOpt -and $null -ne $posDir) { Fail 'cannot specify both --dir and positional directory' }
        $chosenDir = if ($null -ne $explicitDirOpt) { $explicitDirOpt } else { $posDir }
        $directory = if ($chosenDir) { $chosenDir } else { (Get-Location).ProviderPath }
        $directoryExplicit = ($null -ne $chosenDir)
        $presetArgs = @()
        if ($presetOption) {
            $pdata = Read-PresetsFile
            if (-not $pdata.ContainsKey($presetOption)) { Fail "preset not found: $presetOption" }
            $pentry = $pdata[$presetOption]
            $peng = if ($pentry.ContainsKey('engine')) { [string]$pentry.engine } else { 'claude' }
            if ($engineOption -and $engineOption -cne $peng) { Fail "preset '$presetOption' uses engine '$peng', not '$engineOption'" }
            $engineOption = $peng
            if ($pentry.ContainsKey('args')) { $presetArgs = @($pentry.args | ForEach-Object { [string]$_ }) }
        }
        $claudeArguments = @($presetArgs) + @($extraArgs)
        $effectiveEngine = if ($engineOption) { $engineOption } else { 'claude' }
        if ($effectiveEngine -ceq 'claude') {
            if (-not ($claudeArguments -cmatch '^--effort(=|$)')) { $claudeArguments += @('--effort', 'medium') }
            if (-not ($claudeArguments -cmatch '^--autocompact(=|$)')) { $claudeArguments += @('--autocompact', '472k') }
        }
        Assert-EngineArgs $effectiveEngine $claudeArguments
    }
    $engine = $engineOption
    if ($action -ceq 'compact' -and $tokens.Count -gt 0) {
        $instructions = $tokens[0]
        if (Has-Controls $instructions) { Fail 'compact instructions must be one line without control characters' }
        if ($instructions.Length -gt 4096) { Fail 'compact instructions must not exceed 4096 UTF-16 characters' }
    }
    if (-not $IsWindows) { Fail 'this entry requires Windows and PowerShell 7.2 or newer; use merc on macOS' }
    if ($isLaunch) {
        $selfPath = [IO.Path]::GetFullPath($PSCommandPath)
        $pwsh = Join-Path $PSHOME 'pwsh.exe'
        if (-not [IO.File]::Exists($pwsh)) { Fail 'native pwsh.exe is unavailable' }
        $hiddenConsole = $null -eq $terminalPathOption -and $terminalArguments.Count -eq 0
        $terminalPath = if ($hiddenConsole) { Join-Path ([Environment]::SystemDirectory) 'conhost.exe' }
            elseif ($null -eq $terminalPathOption) { $pwsh } else { $terminalPathOption }
        if ([string]::IsNullOrEmpty($terminalPath) -or (Has-Controls $terminalPath) -or
            -not [IO.Path]::IsPathFullyQualified($terminalPath) -or -not [IO.File]::Exists($terminalPath) -or
            [IO.Path]::GetExtension($terminalPath) -ine '.exe') { Fail 'terminal path must be an existing absolute .exe' }
        $terminalPath = [IO.Path]::GetFullPath($terminalPath)
        foreach ($argument in $terminalArguments) {
            if ($argument.IndexOf([char]0) -ge 0) { Fail 'terminal arguments must not contain NUL' }
            if ($argument.Contains('{command}', [StringComparison]::Ordinal) -and $argument -cne '{command}') {
                Fail '{command} must be a complete terminal argument, not embedded text'
            }
        }
        $commandMarkerCount = @($terminalArguments | Where-Object { $_ -ceq '{command}' }).Count
        if ($commandMarkerCount -gt 1) { Fail 'terminal arguments may contain {command} at most once as a complete argument' }
    }
    $script:userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    if ($null -eq $stateOption) {
        if ([string]::IsNullOrEmpty($env:LOCALAPPDATA)) { Fail 'LOCALAPPDATA is unavailable; pass --state-dir explicitly' }
        $stateOption = Join-Path $env:LOCALAPPDATA 'merc'
    }
    if (Has-Controls $stateOption) { Fail 'state directory must not contain control characters' }
    $state = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($stateOption)
    $stateDirectories = @($state)
    if ($null -ne $owner) {
        $ownersDirectory = Join-Path $state 'owners'
        $state = Join-Path $ownersDirectory ('owner-' + $owner.ToLowerInvariant() + '.state')
        $stateDirectories += @($ownersDirectory, $state)
    }
    if ($isLaunch -and $commandMarkerCount -eq 1) {
        foreach ($value in @($terminalPath, $pwsh, $selfPath, $state) + $terminalArguments.ToArray()) {
            if ($value.Contains(';', [StringComparison]::Ordinal)) {
                Fail 'terminal wrapper arguments and managed command paths must not contain semicolons; use a direct PowerShell host for literal semicolon paths'
            }
        }
    }
    foreach ($stateDirectory in $stateDirectories) { Assert-State $stateDirectory }
    if ($action -ceq 'msg') {
        foreach ($stateDirectory in $stateDirectories) {
            if (-not [IO.Directory]::Exists($stateDirectory)) { New-PrivateDirectory $stateDirectory }
        }
        Invoke-Message
        exit 0
    }
    $recordPath = if ($null -ne $name) { Join-Path $state "session-$($name.ToLowerInvariant()).json" } else { $null }
    if ($action -ceq 'list') {
        Write-Output "NAME`tSTATE`tPROCESS_ID`tCLAUDE_SESSION`tDIRECTORY`tENGINE"
        if (-not [IO.Directory]::Exists($state)) { exit 0 }
        foreach ($file in Get-ChildItem -LiteralPath $state -Filter 'session-*.json' -File -Force) {
            $record = Read-Record $file.FullName -SkipMissing
            if ($null -eq $record) { continue }
            $recEngine = if ($record.ContainsKey('engine') -and $record.engine) { [string]$record.engine } else { 'claude' }
            if ($recEngine -cin @('codex', 'gemini')) {
                $status = if (Test-DetachedPidAlive $state $recEngine $record.name) { 'running' } else { 'open' }
                $idKey = if ($recEngine -ceq 'gemini') { 'geminiSessionId' } else { 'codexThreadId' }
                $tid = if ($record.ContainsKey($idKey) -and $record[$idKey]) { $record[$idKey] } else { '-' }
                Write-Output "$($record.name)`t$status`t$recEngine`t$tid`t$($record.directory)`t$recEngine"
                continue
            }
            $status = 'unverified'
            switch (Get-IdentityState $record) {
                'closed' { $status = 'closed' }
                'live' {
                    try {
                        $ping = Invoke-Control $record 'ping' $true
                        if ($ping.childAlive) { $status = 'open' }
                    } catch { $status = 'unverified' }
                }
            }
            $uuid = if ($record.ContainsKey('claudeSessionId')) { $record.claudeSessionId } else { '-' }
            Write-Output "$($record.name)`t$status`t$($record.processId)`t$uuid`t$($record.directory)`tclaude"
        }
        exit 0
    }
    if ($isLaunch) {
        $targetLaunchEngine = if ($engineOption) { $engineOption } else { 'claude' }
        if ($action -ceq 'resume' -and [IO.File]::Exists($recordPath) -and -not $engineOption) {
            $tmpRec = Read-Record $recordPath
            if ($tmpRec.ContainsKey('engine') -and $tmpRec.engine) { $targetLaunchEngine = [string]$tmpRec.engine }
        }
        if ($targetLaunchEngine -cin @('codex', 'gemini')) {
            if (Has-Controls $directory) { Fail 'directory must not contain control characters' }
            if ([string]::IsNullOrEmpty($directory) -or -not (Test-Path -LiteralPath $directory -PathType Container)) { Fail "directory does not exist: $directory" }
            $directory = Get-CanonicalDirectory (Resolve-Path -LiteralPath $directory).ProviderPath
            $cliCmd = Get-Command $targetLaunchEngine -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -eq $cliCmd) { Fail "$targetLaunchEngine is not on PATH as an executable application" }
            if ($check) { Write-Output "Checked $action $name`t$directory`t$targetLaunchEngine (no state created)"; exit 0 }
            foreach ($stateDirectory in $stateDirectories) {
                if (-not [IO.Directory]::Exists($stateDirectory)) { New-PrivateDirectory $stateDirectory }
            }
            if ($worktreeBranch) {
                $null = & git check-ref-format --branch $worktreeBranch 2>$null
                if ($LASTEXITCODE -ne 0) { Fail "invalid git branch name: $worktreeBranch" }
                $repoRoot = (& git -C $directory rev-parse --show-toplevel 2>$null | Out-String).Trim()
                if ($LASTEXITCODE -ne 0 -or -not $repoRoot) { Fail "directory is not inside a git repository: $directory" }
                $wtRoot = if ($env:MERC_WORKTREE_ROOT) { $env:MERC_WORKTREE_ROOT } else { Join-Path $state 'worktrees' }
                if (-not [IO.Directory]::Exists($wtRoot)) { New-Item -ItemType Directory -Path $wtRoot -Force | Out-Null }
                $wtPath = Join-Path $wtRoot $name
                if (Test-Path -LiteralPath $wtPath) { Fail "worktree path already exists: $wtPath" }
                $null = & git -C $repoRoot show-ref --verify --quiet "refs/heads/$worktreeBranch" 2>$null
                if ($LASTEXITCODE -eq 0) { & git -C $repoRoot worktree add $wtPath $worktreeBranch | Out-Null }
                else { & git -C $repoRoot worktree add -b $worktreeBranch $wtPath | Out-Null }
                if ($LASTEXITCODE -ne 0) { Fail "failed to create git worktree at $wtPath" }
                Write-AtomicJson (Join-Path $state "worktree-$name.json") @{ repo = $repoRoot; path = $wtPath; branch = $worktreeBranch }
                $directory = Get-CanonicalDirectory (Resolve-Path -LiteralPath $wtPath).ProviderPath
            }
            $idKey = if ($targetLaunchEngine -ceq 'gemini') { 'geminiSessionId' } else { 'codexThreadId' }
            if ($action -ceq 'resume' -and [string]::IsNullOrEmpty($sessionUuid)) {
                $existing = Read-Record $recordPath
                if ($existing.ContainsKey($idKey)) { $sessionUuid = [string]$existing[$idKey] }
            }
            if ($action -ceq 'resume' -and ([string]::IsNullOrEmpty($sessionUuid) -or $sessionUuid -ceq '-')) {
                Fail "no $targetLaunchEngine session recorded for '$name'; pass the session ID to adopt one"
            }
            $tid = if ($action -ceq 'resume') { $sessionUuid } else { '-' }
            $argsPath = Join-Path $state "$targetLaunchEngine-args-$name.json"
            Write-AtomicJson $argsPath $claudeArguments
            if ($controller) {
                $pool = "& '" + $selfPath.Replace("'", "''") + "' --state-dir '" + $stateDirectories[0].Replace("'", "''") + "' --owner $owner msg"
                $target = "--from $name --to '" + $controller.Replace("'", "''") + "'"
                $engLabel = if ($targetLaunchEngine -ceq 'gemini') { 'Gemini' } else { 'Codex' }
                $prompt = "你是主控会话「$controller」派出的 $engLabel 工作会话。中途提问或请主控拍板用 $pool ask $target '...'，发进展用 $pool post $target '...'，最终仍把结论写进回复结束本轮。"
                [IO.File]::WriteAllText((Join-Path $state "controller-$name.md"), $prompt, [Text.UTF8Encoding]::new($false))
            }
            $record = @{ version = 1; name = $name; directory = $directory; engine = $targetLaunchEngine }
            $record[$idKey] = $tid
            Write-AtomicJson $recordPath $record
            $verb = if ($action -ceq 'resume') { 'Resumed' } else { 'Opened' }
            Write-Output "$verb $name`t$targetLaunchEngine`t$tid`t$directory`t$targetLaunchEngine"
            exit 0
        }
        $previousFingerprint = Get-RecordFingerprint $recordPath
        if ($null -ne $previousFingerprint) {
            $oldRecord = Read-Record $recordPath
            Assert-RecordSnapshot $recordPath $previousFingerprint
            if ($action -ceq 'open') {
                if ((Get-IdentityState $oldRecord) -cne 'closed') { Fail "name '$name' is already open or unverified; use list before reusing it" }
                Fail "'$name' has a stale record at $recordPath; resume it or inspect/remove it before reusing the name (no terminal touched)"
            }
            Assert-ResumeRecord $recordPath
            if (-not $directoryExplicit) { $directory = $oldRecord.directory }
            if ($null -eq $sessionUuid -and $oldRecord.ContainsKey('claudeSessionId')) { $sessionUuid = $oldRecord.claudeSessionId }
        }
        if ($action -ceq 'resume') {
            if ([string]::IsNullOrEmpty($sessionUuid)) { Fail "no Claude session recorded for '$name'; pass the session UUID to adopt one" }
            if (-not (Test-Uuid $sessionUuid)) { Fail 'invalid Claude session UUID' }
            $sessionUuid = $sessionUuid.ToLowerInvariant()
        }
        if (Has-Controls $directory) { Fail 'directory must not contain control characters' }
        if ([string]::IsNullOrEmpty($directory) -or -not (Test-Path -LiteralPath $directory -PathType Container)) { Fail "directory does not exist: $directory" }
        $resolved = Resolve-Path -LiteralPath $directory
        if ($resolved.Provider.Name -cne 'FileSystem') { Fail 'directory must use the filesystem provider' }
        $directory = Get-CanonicalDirectory $resolved.ProviderPath
        if ($action -ceq 'resume') {
            $null = Get-TranscriptPath $directory $sessionUuid
            Assert-SessionAvailable $state $name $sessionUuid
        }
        $launcherCommand = Get-Command claude -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $launcherCommand) { Fail 'claude is not on PATH as an executable application' }
        $launcher = $launcherCommand.Source
        if ([IO.Path]::GetExtension($launcher) -ine '.exe') { Fail 'claude must resolve to a native .exe; install the native Claude Code distribution' }
        if ($check) { Write-Output "Checked $action $name`t$directory (no state or console created)"; exit 0 }
        foreach ($stateDirectory in $stateDirectories) {
            if (-not [IO.Directory]::Exists($stateDirectory)) { New-PrivateDirectory $stateDirectory }
        }
    } elseif (-not [IO.Directory]::Exists($state)) { Fail 'session is not owned by merc (no state record)' }
    if (-not $check) {
        $lockPath = Join-Path $state '.lock'
        Assert-NoReparse $lockPath
        try { $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch { Fail 'another merc command is active or the lock file is inaccessible' }
    }
    if ($isLaunch) {
        Assert-RecordSnapshot $recordPath $previousFingerprint
        if ($action -ceq 'resume') {
            Assert-ResumeRecord $recordPath
            Assert-SessionAvailable $state $name $sessionUuid
            $null = Get-TranscriptPath $directory $sessionUuid
        } else { $sessionUuid = [Guid]::NewGuid().ToString('D') }
        $id = [Guid]::NewGuid().ToString('N')
        $bootstrapDirectory = Join-Path $state "startup-$id"
        New-PrivateDirectory $bootstrapDirectory
        $bootstrapPath = Join-Path $bootstrapDirectory 'bootstrap.json'
        $record = @{ version = 1; name = $name; directory = $directory; claudeSessionId = $sessionUuid;
            pipeName = "merc-$id"; token = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant() }
        $sessionFlag = if ($action -ceq 'resume') { '--resume' } else { '--session-id' }
        $settingsPath = Join-Path $state "settings-$name.json"
        Assert-NoReparse $settingsPath
        $settings = @{ hooks = @{ StopFailure = @(@{ matcher = 'server_error|unknown'; hooks = @(@{
            type = 'command'; command = $pwsh; args = @('-NoProfile', '-File', $selfPath, '--internal-retry', $state);
            asyncRewake = $true; timeout = 150
        }) }) } }
        $settings.hooks.Stop = @(@{ hooks = @(@{
            type = 'command'; command = $pwsh; args = @('-NoProfile', '-File', $selfPath, '--internal-stop', $state, $name)
        }) })
        if ($controller) {
            $prompt = "主控会话「$controller」负责决定和处理阻塞。优先用 SendMessage 向主控提问，不向用户提问。"
            if ($owner) {
                $pool = "& '" + $selfPath.Replace("'", "''") + "' --state-dir '" + $stateDirectories[0].Replace("'", "''") + "' --owner $owner msg"
                $target = "--from $name --to '" + $controller.Replace("'", "''") + "'"
                $prompt += "无 SendMessage 或找不到主控时，中途提问或请主控拍板用 $pool ask $target '...'，发进展用 $pool post $target '...'。"
            }
            $prompt += '最终仍把结论写进回复结束本轮。'
            $promptPath = Join-Path $state "controller-$name.md"
            Assert-NoReparse $promptPath
            [IO.File]::WriteAllText($promptPath, $prompt)
            $claudeArguments += @('--append-system-prompt-file', $promptPath)
            if ($action -eq 'resume') { $claudeArguments += @('--system-prompt-snapshot', 'off') }
        }
        [IO.File]::WriteAllText($settingsPath, ($settings | ConvertTo-Json -Depth 8))
        $claudeArguments += @('--settings', $settingsPath)
        $bootstrap = $record.Clone(); $bootstrap.launcher = $launcher
        $bootstrap.hiddenConsole = $hiddenConsole
        $bootstrap.arguments = @('-n', $name, $sessionFlag, $sessionUuid) + $claudeArguments
        [IO.File]::WriteAllText($bootstrapPath, ($bootstrap | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
        $start = [Diagnostics.ProcessStartInfo]::new($terminalPath)
        $start.UseShellExecute = $true
        $start.WorkingDirectory = $directory
        $managedCommand = @('-File', $selfPath, '--internal-host', $bootstrapPath)
        if ($hiddenConsole) {
            $start.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
            $launchArguments = @($pwsh) + $managedCommand
        } elseif ($commandMarkerCount -eq 0) { $launchArguments = @($terminalArguments.ToArray()) + $managedCommand }
        else {
            $launchArguments = [Collections.Generic.List[string]]::new()
            foreach ($argument in $terminalArguments) {
                if ($argument -ceq '{command}') {
                    foreach ($managedArgument in @($pwsh) + $managedCommand) { $launchArguments.Add($managedArgument) }
                } else { $launchArguments.Add($argument) }
            }
        }
        foreach ($argument in $launchArguments) { $start.ArgumentList.Add($argument) }
        $console = [Diagnostics.Process]::Start($start)
        $launchDescription = "launcher '$terminalPath'; supervisor identity not confirmed"
        if ($null -ne $console) {
            try {
                $null = $console.SafeHandle
                $launchDescription = "launcher PID $($console.Id), start ticks $($console.StartTime.ToUniversalTime().Ticks)"
            } catch { $launchDescription = "launcher '$terminalPath' already exited; supervisor identity not confirmed" }
        }
        try { $response = Invoke-Control $record 'ping' $true }
        catch {
            $message = $_.Exception.Message
            $diagnosticPath = Join-Path $bootstrapDirectory 'startup-error.json'
            if ([IO.File]::Exists($diagnosticPath)) {
                $diagnostic = [IO.File]::ReadAllText($diagnosticPath) | ConvertFrom-Json -AsHashtable
                $message += "; stage=$($diagnostic.stage): $($diagnostic.error)"
            }
            Fail "terminal startup was not confirmed ($launchDescription): $message; a user profile may still be running before the supervisor lease starts; inspect the new window before retrying"
        }
        $record.processId = [int]$response.processId
        $record.processStartTicks = [string]$response.processStartTicks
        if (-not $response.childAlive -or -not (Test-Identity $record)) { Fail 'supervisor started but its Claude child exited; inspect the new console' }
        Assert-RecordSnapshot $recordPath $previousFingerprint
        if ($action -ceq 'resume') {
            Assert-ResumeRecord $recordPath
            Assert-SessionAvailable $state $name $sessionUuid
        }
        $pendingRecord = Join-Path $bootstrapDirectory 'session.json'
        [IO.File]::WriteAllText($pendingRecord, ($record | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($pendingRecord, $recordPath, $null -ne $previousFingerprint)
        try { $null = Invoke-Control $record 'ping' $false }
        catch { Fail "startup takeover was not confirmed; state retained for inspection: $($_.Exception.Message)" }
        $verb = if ($action -ceq 'resume') { 'Resumed' } else { 'Opened' }
        Write-Output "$verb $name`t$($record.processId)`t$sessionUuid`t$directory"
        exit 0
    }
    $record = Read-Record $recordPath
    $recordEngine = if ($record.ContainsKey('engine') -and $record.engine) { [string]$record.engine } else { 'claude' }
    $isDetached = $recordEngine -cin @('codex', 'gemini')
    $wtPathMeta = Join-Path $state "worktree-$name.json"
    if ($action -ceq 'read') {
        $wantPane = $false; $wantJson = $false
        foreach ($tok in $tokens) {
            if ($tok -ceq '--pane') { $wantPane = $true }
            elseif ($tok -ceq '--json') { $wantJson = $true }
            else { Fail "unknown read option: $tok" }
        }
        if ($wantPane -and $isDetached) {
            $lp = Join-Path $state "$recordEngine-log-$name.jsonl"; $ep = Join-Path $state "$recordEngine-err-$name.log"
            if ([IO.File]::Exists($lp)) { Get-Content -LiteralPath $lp -Tail 100 }
            if ([IO.File]::Exists($ep)) { Get-Content -LiteralPath $ep -Tail 40 }
            exit 0
        }
        $turnPath = Join-Path $state "turn-$name.json"
        if (-not [IO.File]::Exists($turnPath)) { Fail "no completed turn recorded for '$name'" }
        if ($wantJson) { [IO.File]::ReadAllText($turnPath) }
        else { ([IO.File]::ReadAllText($turnPath) | ConvertFrom-Json).last_assistant_message }
        exit 0
    }
    if ($action -ceq 'tail') {
        $tailLines = 40; $follow = $false; $ti = 0
        while ($ti -lt $tokens.Count) {
            if ($tokens[$ti] -cin @('-f', '--follow')) { $follow = $true; $ti++ }
            elseif ($tokens[$ti] -ceq '-n' -and $ti + 1 -lt $tokens.Count -and $tokens[$ti + 1] -match '^[0-9]+$') { $tailLines = [int]$tokens[$ti + 1]; $ti += 2 }
            else { Fail "unknown tail option: $($tokens[$ti])" }
        }
        if ($null -ne $lock) { $lock.Dispose(); $lock = $null }
        if (-not $isDetached) { Fail 'tail on Windows is currently supported for codex and gemini engines' }
        $lp = Join-Path $state "$recordEngine-log-$name.jsonl"; $ep = Join-Path $state "$recordEngine-err-$name.log"
        $seen = 0
        if ([IO.File]::Exists($lp)) {
            $allLines = @([IO.File]::ReadAllLines($lp))
            $allLines | Select-Object -Last $tailLines | ForEach-Object { Write-Output $_ }
            $seen = $allLines.Count
        }
        if ([IO.File]::Exists($ep)) { Get-Content -LiteralPath $ep -Tail 20 | ForEach-Object { Write-Output "[stderr] $_" } }
        if ($follow) {
            while (Test-DetachedPidAlive $state $recordEngine $name) {
                Start-Sleep -Milliseconds 500
                if ([IO.File]::Exists($lp)) {
                    $allLines = @([IO.File]::ReadAllLines($lp))
                    if ($allLines.Count -gt $seen) {
                        $allLines[$seen..($allLines.Count - 1)] | ForEach-Object { Write-Output $_ }
                        $seen = $allLines.Count
                    }
                }
            }
        }
        exit 0
    }
    if ($action -ceq 'stop') {
        if (-not $isDetached) { Fail 'stop on Windows is currently supported for codex and gemini engines' }
        $pidFile = Join-Path $state "$recordEngine-pid-$name"
        if (Test-DetachedPidAlive $state $recordEngine $name) {
            $pidRaw = [IO.File]::ReadAllText($pidFile).Trim()
            try { $p = [Diagnostics.Process]::GetProcessById([int]$pidRaw); try { $p.Kill($true); $null = $p.WaitForExit(3000) } finally { $p.Dispose() } } catch { }
            if ([IO.File]::Exists($pidFile)) { [IO.File]::Delete($pidFile) }
            Write-Output "stopped active $recordEngine turn for $name (session preserved)"
        } else {
            if ([IO.File]::Exists($pidFile)) { [IO.File]::Delete($pidFile) }
            Write-Output "no active turn for $name"
        }
        exit 0
    }
    if ($action -ceq 'wait') {
        $afterSeq = $null; $timeout = $null; $wantJson = $false
        $i = 0
        while ($i -lt $tokens.Count) {
            if ($tokens[$i] -ceq '--json') { $wantJson = $true; $i++ }
            elseif ($tokens[$i] -ceq '--after' -and $i + 1 -lt $tokens.Count) { $afterSeq = [long]$tokens[$i + 1]; $i += 2 }
            elseif ($tokens[$i] -ceq '--timeout' -and $i + 1 -lt $tokens.Count) { $timeout = [long]$tokens[$i + 1]; $i += 2 }
            else { Fail "unknown wait option: $($tokens[$i])" }
        }
        $turnPath = Join-Path $state "turn-$name.json"; $sentPath = Join-Path $state "sent-$name.seq"
        if ($null -eq $afterSeq) {
            if ([IO.File]::Exists($sentPath)) { $afterSeq = [long][IO.File]::ReadAllText($sentPath).Trim() }
            elseif ([IO.File]::Exists($turnPath)) { $afterSeq = [long]([IO.File]::ReadAllText($turnPath) | ConvertFrom-Json).seq }
            else { $afterSeq = 0 }
        }
        if ($null -ne $lock) { $lock.Dispose(); $lock = $null }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            if ([IO.File]::Exists($turnPath)) {
                $t = [IO.File]::ReadAllText($turnPath) | ConvertFrom-Json
                if ([long]$t.seq -gt $afterSeq) {
                    if ($wantJson) { [IO.File]::ReadAllText($turnPath) } else { $t.last_assistant_message }
                    exit 0
                }
            }
            if ($isDetached -and -not (Test-DetachedPidAlive $state $recordEngine $name)) {
                if ([IO.File]::Exists($turnPath) -and [long]([IO.File]::ReadAllText($turnPath) | ConvertFrom-Json).seq -gt $afterSeq) {
                    if ($wantJson) { [IO.File]::ReadAllText($turnPath) } else { ([IO.File]::ReadAllText($turnPath) | ConvertFrom-Json).last_assistant_message }
                    exit 0
                }
                Fail "'$name' exited before completing turn"
            }
            if ($null -ne $timeout -and $sw.Elapsed.TotalSeconds -ge $timeout) {
                [Console]::Error.WriteLine("merc: wait timed out after ${timeout}s for $name")
                exit 124
            }
            Start-Sleep -Milliseconds 500
        }
    }
    $wtRepo = ''; $wtDir = ''; $wtBr = ''
    if ($action -ceq 'close') {
        if ($cleanupWorktree) {
            if (-not [IO.File]::Exists($wtPathMeta)) { Fail "no managed worktree recorded for '$name'" }
            $wm = [IO.File]::ReadAllText($wtPathMeta) | ConvertFrom-Json -AsHashtable
            $wtRepo = [string]$wm.repo; $wtDir = [string]$wm.path; $wtBr = [string]$wm.branch
            if ($wtDir -and [IO.Directory]::Exists($wtDir)) {
                $dirty = (& git -C $wtDir status --porcelain 2>$null | Out-String).Trim()
                if ($dirty) { Fail "worktree at $wtDir has uncommitted changes; commit/stash or close without --cleanup-worktree" }
            }
        } elseif ([IO.File]::Exists($wtPathMeta)) {
            $wm = [IO.File]::ReadAllText($wtPathMeta) | ConvertFrom-Json -AsHashtable
            $wtDir = [string]$wm.path; $wtBr = [string]$wm.branch
        }
    }
    if ($isDetached) {
        $idKey = if ($recordEngine -ceq 'gemini') { 'geminiSessionId' } else { 'codexThreadId' }
        if ($action -ceq 'close') {
            if (Test-DetachedPidAlive $state $recordEngine $name) {
                $pidRaw = [IO.File]::ReadAllText((Join-Path $state "$recordEngine-pid-$name")).Trim()
                try { $p = [Diagnostics.Process]::GetProcessById([int]$pidRaw); try { $p.Kill($true); $null = $p.WaitForExit(3000) } finally { $p.Dispose() } } catch { }
            }
            foreach ($f in @("session-$($name.ToLowerInvariant()).json", "turn-$name.json", "turns-$name.jsonl", "sent-$name.seq", "controller-$name.md", "$recordEngine-args-$name.json", "$recordEngine-pid-$name", "$recordEngine-log-$name.jsonl", "$recordEngine-err-$name.log", "$recordEngine-out-$name.txt", "worktree-$name.json")) {
                $fp = Join-Path $state $f
                if ([IO.File]::Exists($fp)) { [IO.File]::Delete($fp) }
            }
            if ($cleanupWorktree -and $wtRepo -and $wtDir) {
                if ([IO.Directory]::Exists($wtDir)) { & git -C $wtRepo worktree remove $wtDir | Out-Null }
                Write-Output "Removed clean worktree $wtDir"
            } elseif ($wtDir) {
                Write-Output "Worktree kept at $wtDir (branch $wtBr)"
            }
            Write-Output "close submitted for $name"; exit 0
        }
        if ($action -ceq 'compact') { Fail 'compact is only supported for claude engine' }
        if ($action -ceq 'view') { Fail 'view is only supported for claude engine' }
        if ($action -ceq 'clear') {
            if (Test-DetachedPidAlive $state $recordEngine $name) { Fail "'$name' is currently running a $recordEngine turn; wait, stop or close first" }
            $record[$idKey] = '-'
            Write-AtomicJson $recordPath $record
            Write-Output "clear submitted for $name"; exit 0
        }
        if ($action -ceq 'send') {
            if (Test-DetachedPidAlive $state $recordEngine $name) { Fail "'$name' is currently running a $recordEngine turn; wait or stop it before sending again" }
            if ($tokens[0] -ceq '--file' -and $tokens.Count -eq 2) { $bodyText = [IO.File]::ReadAllText($tokens[1], [Text.UTF8Encoding]::new($false)) }
            elseif ($tokens[0] -ceq '-' -and $tokens.Count -eq 1) { $bodyText = [Console]::In.ReadToEnd() }
            elseif ($tokens.Count -eq 1) { $bodyText = [string]$tokens[0] }
            else { Fail 'send accepts exactly one message argument (or --file <path> or -)' }
            if (-not $bodyText) { Fail 'send message is empty' }
            $ctrlPath = Join-Path $state "controller-$name.md"
            $tidNow = if ($record.ContainsKey($idKey)) { [string]$record[$idKey] } else { '-' }
            if (($tidNow -ceq '-' -or -not $tidNow) -and [IO.File]::Exists($ctrlPath)) {
                $bodyText = [IO.File]::ReadAllText($ctrlPath, [Text.UTF8Encoding]::new($false)) + "`n`n" + $bodyText
            }
            $promptPath = Join-Path $state "$recordEngine-prompt-$name.$PID"
            [IO.File]::WriteAllText($promptPath, $bodyText, [Text.UTF8Encoding]::new($false))
            $turnPath = Join-Path $state "turn-$name.json"
            $afterSeq = if ([IO.File]::Exists($turnPath)) { [long]([IO.File]::ReadAllText($turnPath) | ConvertFrom-Json).seq } else { 0 }
            [IO.File]::WriteAllText((Join-Path $state "sent-$name.seq"), "$afterSeq`n", [Text.UTF8Encoding]::new($false))
            $selfPath = [IO.Path]::GetFullPath($PSCommandPath)
            $pwsh = Join-Path $PSHOME 'pwsh.exe'
            $bgStart = [Diagnostics.ProcessStartInfo]::new($pwsh)
            $bgStart.UseShellExecute = $false; $bgStart.CreateNoWindow = $true
            foreach ($ba in @('-NoProfile', '-File', $selfPath, "--internal-$recordEngine-run", $state, $name, $promptPath)) { $bgStart.ArgumentList.Add($ba) }
            $bg = [Diagnostics.Process]::Start($bgStart)
            [IO.File]::WriteAllText((Join-Path $state "$recordEngine-pid-$name"), "$($bg.Id)`n", [Text.UTF8Encoding]::new($false))
            $bg.Dispose()
            Write-Output "send submitted for $name (after_seq=$afterSeq)"; exit 0
        }
    }
    if ($action -ceq 'send') { Fail 'send is currently supported for codex engine on Windows; use Claude native SendMessage for claude sessions' }
    if (-not (Test-Identity $record)) { Fail "'$name' supervisor is closed or its process identity changed; stale record retained (no terminal touched)" }
    try { $null = Invoke-Control $record $action $check $instructions }
    catch {
        if (-not $check -and $action -cin @('clear', 'compact')) { Fail "input result unknown; inspect the target and do not retry automatically: $($_.Exception.Message)" }
        throw
    }
    if ($check) { Write-Output "Checked $action $name (no input sent or console closed)"; exit 0 }
    if ($action -ceq 'close') {
        $process = $null
        try {
            $process = [Diagnostics.Process]::GetProcessById([int]$record.processId)
            if ($process.StartTime.ToUniversalTime().Ticks.ToString() -cne [string]$record.processStartTicks) { Fail 'supervisor identity changed during close; state retained' }
            if (-not $process.WaitForExit(10000)) { Fail "'$name' is still open; state retained" }
        } catch [ArgumentException] { } finally { if ($null -ne $process) { $process.Dispose() } }
        [IO.File]::Delete($recordPath)
        foreach ($file in "settings-$name.json", "controller-$name.md", "turn-$name.json", "sent-$name.seq") {
            [IO.File]::Delete((Join-Path $state $file))
        }
    }
    Write-Output "$action submitted for $name"
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
} finally {
    if ($null -ne $bootstrapDirectory -and [IO.Directory]::Exists($bootstrapDirectory)) {
        foreach ($file in @('bootstrap.json', 'session.json', 'startup-error.json')) {
            $path = Join-Path $bootstrapDirectory $file
            if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        }
        [IO.Directory]::Delete($bootstrapDirectory)
    }
    if ($null -ne $console) { $console.Dispose() }
    if ($null -ne $lock) { $lock.Dispose() }
}
