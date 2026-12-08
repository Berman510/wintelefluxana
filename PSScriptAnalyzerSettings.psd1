# PSScriptAnalyzer settings for wintelefluxana (tests\Invoke-Tests.ps1 -Analyze, CI).
# Excluded rules and why:
#   PSAvoidUsingWriteHost        - these are interactive console installers; coloured progress output is the UI.
#   PSUseShouldProcessForStateChangingFunctions - internal helpers; the scripts implement -WhatIf at plan level.
#   PSUseSingularNouns           - names such as Get-FixtureProfilePaths read better plural.
#   PSAvoidUsingPositionalParameters - short internal helpers (Q, TS, StatP...) are positional by design.
#   PSShouldProcess              - nested helpers deliberately use the calling script's $PSCmdlet.ShouldProcess
#                                  so one -WhatIf on the script covers them.
@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        'PSAvoidUsingWriteHost',
        'PSUseShouldProcessForStateChangingFunctions',
        'PSUseSingularNouns',
        'PSAvoidUsingPositionalParameters',
        'PSShouldProcess'
    )
}
