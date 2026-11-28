param([string]$Mode, [string]$Path)
$ErrorActionPreference = 'Stop'
$PSModuleAutoLoadingPreference = 'None'
$marker = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-21-101-202-303-4242')
$entry = if ([System.IO.Directory]::Exists($Path)) {
    [System.IO.DirectoryInfo]::new($Path)
} else {
    [System.IO.FileInfo]::new($Path)
}
$acl = $entry.GetAccessControl()
if ($Mode -eq 'prepare') {
    $rule = [System.Security.AccessControl.FileSystemAccessRule]::new($marker, 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    $acl.AddAccessRule($rule)
    $entry.SetAccessControl($acl)
    exit 0
}
$rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
$allowed = @($rules | Where-Object { $_.AccessControlType -eq 'Allow' })
if ($Mode -eq 'control') {
    if (!($allowed | Where-Object { $_.IdentityReference -eq $marker -and $_.IsInherited })) {
        throw 'The control directory did not inherit the marker grant.'
    }
    exit 0
}
$user = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
$others = @($allowed | Where-Object { $_.IdentityReference -ne $user })
$rights = [System.Security.AccessControl.FileSystemRights]::FullControl
$full = @($allowed | Where-Object { ($_.FileSystemRights -band $rights) -eq $rights })
if ($others.Count -or !$full.Count) { throw 'The caller must be the only principal granted full access.' }
if ($Mode -eq 'directory' -and !$acl.AreAccessRulesProtected) { throw 'The private workspace still inherits parent grants.' }
