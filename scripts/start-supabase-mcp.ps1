#requires -Version 5.1
<#
.SYNOPSIS
    Credential-free launcher for the PostgreSQL MCP server used against the
    NexCargo development Supabase database.

.DESCRIPTION
    Retrieves the database password from Windows Credential Manager at runtime,
    passes it to the child process through the PGPASSWORD environment variable,
    and starts the unmodified @modelcontextprotocol/server-postgres server with a
    connection URL that contains no secret.

    This script contains no secrets and must never contain secrets.

.NOTES
    Credential target : NexCargo/Supabase/Development/Postgres
    Provisioning      : cmdkey /generic:NexCargo/Supabase/Development/Postgres /user:<db-user> /pass
                        (or any tool that writes a Windows generic credential)
    Requires          : Node.js/npx on PATH, no interactive input.
#>
[CmdletBinding()]
param(
    [string]$Target   = 'NexCargo/Supabase/Development/Postgres',
    [string]$DbHost   = 'aws-1-eu-west-3.pooler.supabase.com',
    [int]   $Port     = 5432,
    [string]$Database = 'postgres',
    [string]$User     = 'postgres.cvdggspiudmudbbdkjrc'
)

$ErrorActionPreference = 'Stop'

function Write-LauncherError {
    param([string]$Message)
    # Safe diagnostics only: never include the secret or the full connection URL.
    [Console]::Error.WriteLine("nexcargo-mcp: $Message")
}

# --- Windows Credential Manager (CredRead) -----------------------------------
if (-not ('NexCargo.McpCredential' -as [type])) {
    Add-Type -Namespace NexCargo -Name McpCredential -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
public struct CREDENTIAL {
    public int Flags;
    public int Type;
    public string TargetName;
    public string Comment;
    public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
    public int CredentialBlobSize;
    public IntPtr CredentialBlob;
    public int Persist;
    public int AttributeCount;
    public IntPtr Attributes;
    public string TargetAlias;
    public string UserName;
}

[DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool CredRead(string target, int type, int reservedFlag, out IntPtr credentialPtr);

[DllImport("advapi32.dll", SetLastError = true)]
public static extern void CredFree(IntPtr buffer);
'@
}

$CRED_TYPE_GENERIC = 1
$credPtr = [IntPtr]::Zero
if (-not [NexCargo.McpCredential]::CredRead($Target, $CRED_TYPE_GENERIC, 0, [ref]$credPtr)) {
    $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    Write-LauncherError "credential '$Target' is not available in Windows Credential Manager (Win32 $code). Provision it before starting the MCP server."
    exit 2
}

try {
    $cred = [System.Runtime.InteropServices.Marshal]::PtrToStructure($credPtr, [type][NexCargo.McpCredential+CREDENTIAL])
    if ($cred.CredentialBlobSize -le 0 -or $cred.CredentialBlob -eq [IntPtr]::Zero) {
        Write-LauncherError "credential '$Target' has an empty secret; refusing to start."
        exit 3
    }
    $secret = [System.Runtime.InteropServices.Marshal]::PtrToStringUni($cred.CredentialBlob, [int]($cred.CredentialBlobSize / 2))
    if ([string]::IsNullOrEmpty($secret)) {
        Write-LauncherError "credential '$Target' could not be decoded; refusing to start."
        exit 3
    }
}
finally {
    if ($credPtr -ne [IntPtr]::Zero) { [NexCargo.McpCredential]::CredFree($credPtr) }
}

# --- Child process -----------------------------------------------------------
$npx = Get-Command 'npx.cmd' -ErrorAction SilentlyContinue
if (-not $npx) { $npx = Get-Command 'npx' -ErrorAction SilentlyContinue }
if (-not $npx) {
    Write-LauncherError 'npx was not found on PATH; install Node.js or fix PATH.'
    exit 4
}

# Password is intentionally absent from this URL; pg falls back to PGPASSWORD.
$connectionUrl = 'postgresql://{0}@{1}:{2}/{3}' -f `
    [uri]::EscapeDataString($User), $DbHost, $Port, [uri]::EscapeDataString($Database)

if ($connectionUrl -match '://[^@/]*:[^@/]*@') {
    Write-LauncherError 'refusing to start: the generated connection URL unexpectedly contains a password.'
    exit 5
}

$previous = [Environment]::GetEnvironmentVariable('PGPASSWORD', 'Process')
$exitCode = 1
try {
    $env:PGPASSWORD = $secret
    $secret = $null
    # Same console: stdin/stdout/stderr are inherited so MCP JSON-RPC is preserved.
    & $npx.Source -y '@modelcontextprotocol/server-postgres' $connectionUrl
    $exitCode = $LASTEXITCODE
}
finally {
    if ($null -eq $previous) {
        Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
    }
    else {
        $env:PGPASSWORD = $previous
    }
}

exit $exitCode
