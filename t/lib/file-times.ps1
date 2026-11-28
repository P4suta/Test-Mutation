param([string]$Mode,[string]$Path,[int64]$Epoch,[int64]$Access=0,[int64]$Write=0)
$ErrorActionPreference='Stop'
$start=[DateTimeOffset]::FromUnixTimeSeconds($Epoch).UtcDateTime
if ($Mode -eq 'set') {
    [IO.File]::SetLastAccessTimeUtc($Path,$start.AddTicks($Access))
    [IO.File]::SetLastWriteTimeUtc($Path,$start.AddTicks($Write))
} else {
    Write-Output ([IO.File]::GetLastAccessTimeUtc($Path).Ticks - $start.Ticks)
    Write-Output ([IO.File]::GetLastWriteTimeUtc($Path).Ticks - $start.Ticks)
}
