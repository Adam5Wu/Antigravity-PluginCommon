@{
    IncludeRules = @(
        'PSUseApprovedVerbs',
        'PSAvoidUsingCmdletAliases',
        'PSUseDeclaredVarsMoreThanAssignments',
        'PSAvoidGlobalVars',
        'PSPossibleIncorrectComparisonWithNull',
        'PSReservedCmdletChar'
    )
    Rules        = @{
        PSAvoidGlobalVars = @{
            Enable = $false
        }
    }
}
