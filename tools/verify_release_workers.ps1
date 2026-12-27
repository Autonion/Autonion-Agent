param([string]$BundlePath)

$ErrorActionPreference = 'Stop'
$source = Join-Path (Split-Path -Parent $PSScriptRoot) 'python'
$workers = Get-ChildItem -LiteralPath $source -Filter '*.py' -File
foreach ($name in 'desktop_agent.py', 'native_apps.py', 'notepad_editor.py', 'unlock_verification.py', 'window_tasks.py') {
    if ($name -notin $workers.Name) {
        throw "Missing required Python source file: python/$name"
    }
}
if (!$BundlePath) { return }

# Check every top-level module, including new imports added in future releases.
foreach ($worker in $workers) {
    $target = Join-Path $BundlePath "python/$($worker.Name)"
    if (!(Test-Path -LiteralPath $target -PathType Leaf)) {
        throw "Incomplete Windows release, missing python/$($worker.Name)."
    }
    if ((Get-FileHash -LiteralPath $target).Hash -ne (Get-FileHash -LiteralPath $worker.FullName).Hash) {
        throw "Stale Python worker in Windows release: python/$($worker.Name). Rebuild before packaging."
    }
}
Write-Host "Verified $($workers.Count) Python modules against the release source."
