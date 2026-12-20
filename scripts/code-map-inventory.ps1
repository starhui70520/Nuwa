param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = 'Stop'
$codeExtensions = @(
    '.kt', '.java', '.swift', '.m', '.mm', '.h', '.cpp', '.cc', '.c',
    '.ets', '.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs', '.py', '.sh',
    '.gradle', '.cmake', '.yml', '.yaml', '.json', '.json5', '.xml',
    '.html', '.css'
)
$testPattern = '(?i)(^|/)(test|tests|__tests__)(/|$)|(^|/)[^/]*(test|tests|spec)\.[^.]+$|(^|/)[^/]*(Test|Tests)\.(kt|java|swift|ets|cpp|h)$'
$roots = @(
    'android-native', 'ios', 'harmony', 'chat-demo', 'portal',
    'extension', 'desktop-qt', '.github', 'scripts'
)

Push-Location $RepoRoot
try {
    $tracked = @(git ls-files)
    $code = @($tracked | Where-Object {
        $codeExtensions -contains ([IO.Path]::GetExtension($_).ToLowerInvariant())
    })
    $tests = @($code | Where-Object { $_ -match $testPattern })

    Write-Output '# Nuwa code-map inventory'
    Write-Output "# generated $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')"
    Write-Output ''
    Write-Output '| scope | tracked | code_or_config | test_like |'
    Write-Output '| --- | ---: | ---: | ---: |'
    Write-Output "| all | $($tracked.Count) | $($code.Count) | $($tests.Count) |"
    foreach ($root in $roots) {
        $prefix = "$root/"
        $scope = @($tracked | Where-Object { $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
        $scopeCode = @($code | Where-Object { $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
        $scopeTests = @($tests | Where-Object { $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
        Write-Output "| $root | $($scope.Count) | $($scopeCode.Count) | $($scopeTests.Count) |"
    }
}
finally {
    Pop-Location
}
