@{
    # PSScriptAnalyzer settings for the EnhancedInventory module.
    # Run:  Invoke-ScriptAnalyzer -Path . -Recurse -Settings .\PSScriptAnalyzerSettings.psd1
    Severity     = @("Error", "Warning")

    ExcludeRules = @(
        # Collectors that install/import vendor modules (Initialize-HPCMSL /
        # Initialize-DellBIOSProvider) are intentionally non-ShouldProcess helpers.
        "PSUseShouldProcessForStateChangingFunctions",

        # The CMTrace logger and some collectors intentionally write to the host /
        # information streams; logging is mirrored deliberately.
        "PSAvoidUsingWriteHost",

        # Inventory payloads are plain telemetry; no plaintext credentials are handled.
        "PSAvoidUsingPlainTextForPassword",

        # The module dot-sources Private/Public files; some helpers are used only by
        # other dot-sourced files and the analyzer cannot see cross-file usage.
        "PSReviewUnusedParameter"
    )
}

