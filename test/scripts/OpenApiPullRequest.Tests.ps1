# Copyright (c) Microsoft Corporation. All Rights Reserved. Licensed under the MIT License.
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$template = Get-Content (Join-Path $repoRoot '.azure-pipelines/generation-templates/capture-openapi.yml') -Raw
$pipeline = Get-Content (Join-Path $repoRoot '.azure-pipelines/generation-pipeline.yml') -Raw
$scriptPath = Join-Path $repoRoot 'scripts/create-pull-request.ps1'

$openapiOverride = [regex]::Match($template, '(?m)^\s+OverrideSkipCI: (true)\s*$')
if (!$openapiOverride.Success -or $template.Contains('$(overrideSkipCI)')) {
    throw 'The OpenAPI PR task must bypass the shared manual-run gate independently of the SDK override.'
}
if ($pipeline -notmatch '- name: skipOpenAPIPRGeneration\s+default: false\s+type: boolean') {
    throw 'The existing OpenAPI skip parameter must default to false.'
}
$skipMapping = 'skipOpenAPIPRGeneration: \$\{\{ parameters.skipOpenAPIPRGeneration\s*\}\}'
if ([regex]::Matches($pipeline, $skipMapping).Count -ne 4) {
    throw 'The shared variable and all three OpenAPI stages must use the existing skip parameter directly.'
}
foreach ($file in @('language-generation.yml', 'language-generation-kiota.yml')) {
    $sdkTemplate = Get-Content (Join-Path $repoRoot ".azure-pipelines/generation-templates/$file") -Raw
    if ($sdkTemplate -notmatch '(?m)^\s+OverrideSkipCI: \$\(overrideSkipCI\)\s*$') {
        throw "SDK manual-run control changed in $file."
    }
}
$prodPrCondition = "condition: and(succeeded(), eq('`${{ parameters.skipOpenAPIPRGeneration }}', false), eq(variables.publishChanges, true))"
if (!$template.Contains($prodPrCondition)) {
    throw 'Prod OpenAPI PR creation must require successful enabled publication.'
}
$fairfaxPrCondition = "condition: and(succeeded(), eq('`${{ parameters.skipOpenAPIPRGeneration }}', false), eq(variables.publishChanges, true), eq(variables.publicationHasChanges, true))"
if (!$template.Contains($fairfaxPrCondition)) {
    throw 'Fairfax OpenAPI PR creation must also require published changes.'
}

$names = @('OverrideSkipCI', 'BUILD_REASON', 'GeneratePullRequest', 'RepoName', 'Version',
    'BaseBranch', 'BranchName', 'ScriptsDirectory', 'GhAppId', 'GhAppKey', 'GITHUB_TOKEN')
$originalEnvironment = @{}
foreach ($name in $names) {
    $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
}
$originalExitCode = $global:LASTEXITCODE
$ghState = @{ Calls = [System.Collections.Generic.List[object]]::new() }
$function:gh = {
    $ghState.Calls.Add(@($args))
    $global:LASTEXITCODE = 0
}.GetNewClosure()

try {
    $env:RepoName = 'microsoftgraph/msgraph-metadata'
    $env:ScriptsDirectory = Join-Path $PSScriptRoot 'fixtures'
    $env:BaseBranch = 'master'
    $env:GhAppId = 'test-app'
    $env:GhAppKey = 'test-key'
    foreach ($version in @('v1.0', 'beta', 'Fairfax v1.0')) {
        $env:Version = $version
        $identifier = $version.Replace(' ', '/')
        $env:BranchName = "publish-open-api-files/123/$identifier"
        foreach ($case in @(
            @{ Reason = 'Manual'; Enabled = 'True'; Expected = 1 },
            @{ Reason = 'Schedule'; Enabled = 'True'; Expected = 1 },
            @{ Reason = 'Manual'; Enabled = 'False'; Expected = 0 },
            @{ Reason = 'Schedule'; Enabled = 'False'; Expected = 0 }
        )) {
            $env:BUILD_REASON = $case.Reason
            $env:OverrideSkipCI = $openapiOverride.Groups[1].Value
            $env:GeneratePullRequest = $case.Enabled
            $ghState.Calls.Clear()
            & $scriptPath 6>$null
            $creates = @($ghState.Calls | Where-Object { $_[0] -eq 'pr' -and $_[1] -eq 'create' })
            if ($creates.Count -ne $case.Expected) {
                throw "Unexpected PR creation for $version, reason=$($case.Reason), enabled=$($case.Enabled)."
            }
            if ($case.Expected -eq 1) {
                $arguments = $creates[0]
                if ($arguments[[Array]::IndexOf($arguments, '-R') + 1] -ne $env:RepoName -or
                    $arguments[[Array]::IndexOf($arguments, '-B') + 1] -ne 'master' -or
                    $arguments[[Array]::IndexOf($arguments, '-H') + 1] -ne $env:BranchName) {
                    throw 'OpenAPI PR must target metadata master from the publication branch.'
                }
            }
        }
    }
    $env:RepoName = 'microsoftgraph/msgraph-sdk-dotnet'
    $env:GeneratePullRequest = 'True'
    foreach ($case in @(
        @{ Reason = 'Manual'; Override = 'False'; Expected = 0 },
        @{ Reason = 'Manual'; Override = 'True'; Expected = 1 },
        @{ Reason = 'Schedule'; Override = 'False'; Expected = 1 }
    )) {
        $env:BUILD_REASON = $case.Reason
        $env:OverrideSkipCI = $case.Override
        $ghState.Calls.Clear()
        & $scriptPath 6>$null
        $creates = @($ghState.Calls | Where-Object { $_[0] -eq 'pr' -and $_[1] -eq 'create' })
        if ($creates.Count -ne $case.Expected) {
            throw 'SDK manual/scheduled PR behavior changed.'
        }
    }
    Write-Host 'Passed: default-enabled independent OpenAPI PRs, explicit opt-out, publication guards, and unchanged SDK manual/scheduled behavior.'
}
finally {
    foreach ($name in $names) {
        [Environment]::SetEnvironmentVariable($name, $originalEnvironment[$name])
    }
    $global:LASTEXITCODE = $originalExitCode
}
