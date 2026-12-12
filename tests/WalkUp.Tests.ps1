# Pester tests for Walk-Up Diagnostics pure helpers.
# The engine and window are monolithic scripts, so the tests extract
# function definitions via the PowerShell AST and dot-source only the
# pure helpers. Nothing here runs a check or touches the machine.

BeforeAll {
    $script:repoRoot = Split-Path $PSScriptRoot -Parent
    $script:parseErrors = @{}
    $pureHelpers = 'Html', 'Safe', 'FmtGB', 'FmtMB', 'TableHtml', 'Get-BootSeconds'

    foreach ($file in 'WalkUp-Diagnostics.ps1', 'WalkUp-Diagnostics-App.ps1') {
        $path = Join-Path $script:repoRoot $file
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            $path, [ref]$tokens, [ref]$errors)
        $script:parseErrors[$file] = @($errors)

        $funcs = $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
        }, $true)
        foreach ($f in $funcs) {
            if ($f.Name -in $pureHelpers) {
                . ([scriptblock]::Create($f.Extent.Text))
            }
        }
    }
}

Describe 'Script hygiene' {
    It 'engine parses with no syntax errors' {
        $script:parseErrors['WalkUp-Diagnostics.ps1'].Count | Should -Be 0
    }

    It 'window parses with no syntax errors' {
        $script:parseErrors['WalkUp-Diagnostics-App.ps1'].Count | Should -Be 0
    }

    It 'engine is ASCII-only (PowerShell 5.1 reads it correctly)' {
        $bytes = [System.IO.File]::ReadAllBytes(
            (Join-Path $script:repoRoot 'WalkUp-Diagnostics.ps1'))
        @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }

    It 'window is ASCII-only (PowerShell 5.1 reads it correctly)' {
        $bytes = [System.IO.File]::ReadAllBytes(
            (Join-Path $script:repoRoot 'WalkUp-Diagnostics-App.ps1'))
        @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }
}

Describe 'Html' {
    It 'encodes angle brackets and ampersands' {
        Html '<b>a & b</b>' | Should -Be '&lt;b&gt;a &amp; b&lt;/b&gt;'
    }

    It 'leaves plain text alone' {
        Html 'Battery health' | Should -Be 'Battery health'
    }
}

Describe 'Safe' {
    It 'returns the block result' {
        Safe { 40 + 2 } | Should -Be 42
    }

    It 'returns null when the block throws' {
        Safe { throw 'boom' } | Should -BeNullOrEmpty
    }
}

Describe 'FmtGB and FmtMB' {
    It 'formats gigabytes with one decimal' {
        FmtGB 1GB | Should -Match '^1[.,]0 GB$'
    }

    It 'formats megabytes with no decimals' {
        FmtMB 512MB | Should -Match '^512 MB$'
    }
}

Describe 'TableHtml' {
    It 'chunks a flat name/value list into rows (flattening regression)' {
        $html = TableHtml -Rows @('Name', 'Value', 'Other', 'Thing')
        $html | Should -Match '<th>Name</th><td>Value</td>'
        $html | Should -Match '<th>Other</th><td>Thing</td>'
        ([regex]::Matches($html, '<tr>')).Count | Should -Be 2
    }

    It 'escapes HTML in names and values' {
        $html = TableHtml -Rows @('<script>', 'a & b')
        $html | Should -Not -Match '<script>'
        $html | Should -Match '&lt;script&gt;'
        $html | Should -Match 'a &amp; b'
    }

    It 'renders a muted note for no rows' {
        TableHtml -Rows @() | Should -Match 'Nothing to show'
    }
}

Describe 'Get-BootSeconds' {
    It 'parses boot duration milliseconds from the event message' {
        $ev = [pscustomobject]@{ Message = 'Boot Duration : 121200 ms' }
        Get-BootSeconds $ev | Should -Be 121.2
    }

    It 'returns null when no duration is present' {
        $ev = [pscustomobject]@{ Message = 'something else entirely' }
        $ev | Add-Member -MemberType ScriptMethod -Name ToXml -Value {
            '<Event><EventData></EventData></Event>'
        }
        Get-BootSeconds $ev | Should -BeNullOrEmpty
    }
}
