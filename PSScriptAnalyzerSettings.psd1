@{
    # Rules excluded deliberately, with reasons:
    # - PSAvoidUsingComputerNameHardcoded: the engine pings 8.8.8.8 on
    #   purpose as a public internet-connectivity check. Not a hardcoded
    #   internal host.
    # - PSAvoidUsingWriteHost: the engine is a tech-run console tool;
    #   progress output to the host is the intended interface.
    # - PSUseSingularNouns: existing helper naming; renaming for the
    #   linter would churn working code for no behavior gain.
    ExcludeRules = @(
        'PSAvoidUsingComputerNameHardcoded'
        'PSAvoidUsingWriteHost'
        'PSUseSingularNouns'
    )
}
