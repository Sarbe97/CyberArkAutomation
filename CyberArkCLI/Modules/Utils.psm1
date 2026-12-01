# ============================================================================
# MODULE: Utils.psm1
# DESCRIPTION: Logging and utility functions for CyberArk CLI
# ============================================================================

# Script-scope log file path
$Script:LogFile = $null

function Initialize-CACLogging {
    [CmdletBinding()]
    param(
        [string]$LogDir = "$PSScriptRoot/../Logs",
        [string]$Prefix = "CAC"
    )

    if (-not (Test-Path $LogDir)) {
        New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    }

    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $Script:LogFile = Join-Path $LogDir "${Prefix}_${timestamp}.log"
    
    Write-Log "Logging initialized: $Script:LogFile" "INFO"
}

function Write-Log {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter(Mandatory = $false)]
        [ValidateSet("DEBUG", "INFO", "WARN", "ERROR", "SUCCESS")]
        [string]$Level = "INFO",

        [Parameter(Mandatory = $false)]
        [string]$CustomLogFile
    )

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logEntry = "[$timestamp] [$Level] $Message"

    # Determine log file
    $targetLog = if ($CustomLogFile) { $CustomLogFile } else { $Script:LogFile }

    # Write to log file if available
    if ($targetLog) {
        try {
            Add-Content -Path $targetLog -Value $logEntry -ErrorAction SilentlyContinue
        }
        catch { }
    }

    # Console output with colors
    $color = switch ($Level) {
        "DEBUG" { "Gray" }
        "INFO" { "White" }
        "WARN" { "Yellow" }
        "ERROR" { "Red" }
        "SUCCESS" { "Green" }
        default { "White" }
    }

    # Only show non-debug messages on console (unless verbose)
    if ($Level -ne "DEBUG" -or $VerbosePreference -eq "Continue") {
        Write-Host $logEntry -ForegroundColor $color
    }
}

function Convert-CACTimestamp {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipeline = $true)]
        $UnixTimestamp
    )

    process {
        if ($null -eq $UnixTimestamp -or $UnixTimestamp -eq 0) {
            return "N/A"
        }

        try {
            # Handle both seconds and milliseconds
            if ($UnixTimestamp -gt 9999999999) {
                $UnixTimestamp = $UnixTimestamp / 1000
            }
            return [DateTimeOffset]::FromUnixTimeSeconds($UnixTimestamp).LocalDateTime.ToString("yyyy-MM-dd HH:mm:ss")
        }
        catch {
            return "Invalid"
        }
    }
}

function Get-CACOutputDir {
    param(
        [string]$SubFolder = ""
    )

    $baseDir = "$PSScriptRoot/../Output"
    $targetDir = if ($SubFolder) { Join-Path $baseDir $SubFolder } else { $baseDir }

    if (-not (Test-Path $targetDir)) {
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
    }

    return (Resolve-Path $targetDir).Path
}


# ============================================================
# FILE PATH & BATCH INPUT UTILITIES (No GUI Browse Popups)
# ============================================================
function Get-CACFilePath {
    <#
    .SYNOPSIS
        Prompts the user to manually enter a full file path (no GUI browse popup).
    #>
    [CmdletBinding()]
    param(
        [string]$Title = "Enter CSV File Path",
        [string]$Filter = "",
        [string]$InitialDirectory = $null,
        [string]$Instruction = ""
    )

    if (-not [string]::IsNullOrWhiteSpace($Instruction)) {
        Write-Host $Instruction -ForegroundColor Yellow
    }

    $inputPath = Read-Host "$Title (full path)"
    if ([string]::IsNullOrWhiteSpace($inputPath)) {
        Write-Host "No file path provided." -ForegroundColor Yellow
        return $null
    }

    $cleanPath = $inputPath.Trim().Trim('"', "'")
    if (-not (Test-Path -LiteralPath $cleanPath -PathType Leaf)) {
        Write-Host "File not found: $cleanPath" -ForegroundColor Red
        return $null
    }

    return $cleanPath
}

function Read-CACListOrCsv {
    <#
    .SYNOPSIS
        Streamlined input helper: accepts comma-separated manual input OR a simple CSV file path.
    #>
    [CmdletBinding()]
    param(
        [string]$Title = "Select Input Method",
        [string]$ManualPrompt = "Enter value(s) (comma-separated)",
        [Parameter(Mandatory = $true)]
        [string]$CsvHeader,
        [string[]]$FallbackHeaders = @()
    )

    Write-Host ""
    Write-Host "=== $Title ===" -ForegroundColor Cyan
    Write-Host "1. Manual Input (Single or comma-separated)"
    Write-Host "2. CSV File (Full path | Single column header: $CsvHeader)"

    $choice = (Read-Host "Select Input Method (1/2)").Trim()

    if ($choice -eq '1') {
        $raw = Read-Host $ManualPrompt
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return @()
        }
        return @($raw -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    elseif ($choice -eq '2') {
        $csvPath = Get-CACFilePath -Title "Enter CSV File Path" -Instruction "CSV Format: Single column with header '$CsvHeader'"
        if (-not $csvPath) {
            return $null
        }

        $rows = @(Import-Csv -LiteralPath $csvPath)
        if ($rows.Count -eq 0) {
            Write-Host "CSV file is empty." -ForegroundColor Yellow
            return @()
        }

        $headersToTry = @($CsvHeader) + $FallbackHeaders
        $items = [System.Collections.Generic.List[string]]::new()
        foreach ($row in $rows) {
            $val = $null
            foreach ($h in $headersToTry) {
                if ($row.PSObject.Properties[$h] -and -not [string]::IsNullOrWhiteSpace($row.$h)) {
                    $val = $row.$h.Trim()
                    break
                }
            }
            if ($val) {
                $items.Add($val)
            }
        }

        if ($items.Count -eq 0) {
            Write-Host "No valid values found under column '$CsvHeader'." -ForegroundColor Yellow
        }
        return @($items)
    }
    else {
        Write-Host "Invalid selection." -ForegroundColor Red
        return $null
    }
}

# ============================================================
# Send Email Notification
# ============================================================
function Get-CACMailConfig {
    <#
    .SYNOPSIS
        Gets mail configuration from config.json (Mail object).
    #>
    [CmdletBinding()]
    param()

    $config = Get-CACConfig
    
    if ($null -eq $config.Mail) {
        Write-Log "Mail configuration not found in config.json" "WARN"
        return $null
    }

    return $config.Mail
}

function Send-CACEmail {
    <#
    .SYNOPSIS
        Sends an email using SMTP settings from config.json (Mail object).
    .PARAMETER To
        Recipient email address.
    .PARAMETER Subject
        Email subject line.
    .PARAMETER Body
        Email body content (HTML supported).
    .PARAMETER CC
        CC recipients (array of email addresses). If not provided, uses DefaultCC from config.
    .PARAMETER BCC
        BCC recipients (array of email addresses). If not provided, uses DefaultBCC from config.
    .PARAMETER Attachments
        Array of file paths to attach to the email.
    .PARAMETER IsHtml
        If true, sends email as HTML. Default: true.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$To,

        [Parameter(Mandatory = $true)]
        [string]$Subject,

        [Parameter(Mandatory = $true)]
        [string]$Body,

        [string[]]$CC = $null,

        [string[]]$BCC = $null,

        [string[]]$Attachments = $null,

        [bool]$IsHtml = $true
    )

    Write-Log "Sending email to: $To" "DEBUG"

    try {
        # Load mail config from main config.json
        $mailConfig = Get-CACMailConfig
        
        if ($null -eq $mailConfig) {
            throw "Mail configuration not found. Please configure 'Mail' section in config.json"
        }

        # Validate SMTP settings
        if ([string]::IsNullOrWhiteSpace($mailConfig.SmtpServer)) {
            throw "Mail.SmtpServer not configured in config.json"
        }
        if ([string]::IsNullOrWhiteSpace($mailConfig.SmtpFrom)) {
            throw "Mail.SmtpFrom not configured in config.json"
        }

        $smtpParams = @{
            From       = $mailConfig.SmtpFrom
            To         = $To
            Subject    = $Subject
            Body       = $Body
            SmtpServer = $mailConfig.SmtpServer
            BodyAsHtml = $IsHtml
        }

        # Add optional port
        if ($mailConfig.SmtpPort) {
            $smtpParams["Port"] = $mailConfig.SmtpPort
        }

        # Add SSL if configured
        if ($mailConfig.SmtpUseSSL -eq $true) {
            $smtpParams["UseSsl"] = $true
        }

        # Add CC - use provided CC or default from config
        $ccList = if ($CC -and $CC.Count -gt 0) { $CC } elseif ($mailConfig.DefaultCC) { @($mailConfig.DefaultCC) } else { $null }
        if ($ccList -and $ccList.Count -gt 0) {
            $smtpParams["Cc"] = $ccList
            Write-Log "CC recipients: $($ccList -join ', ')" "DEBUG"
        }

        # Add BCC - use provided BCC or default from config
        $bccList = if ($BCC -and $BCC.Count -gt 0) { $BCC } elseif ($mailConfig.DefaultBCC) { @($mailConfig.DefaultBCC) } else { $null }
        if ($bccList -and $bccList.Count -gt 0) {
            $smtpParams["Bcc"] = $bccList
            Write-Log "BCC recipients: $($bccList -join ', ')" "DEBUG"
        }

        # Add attachments if provided
        if ($Attachments -and $Attachments.Count -gt 0) {
            $validAttachments = @()
            foreach ($attachment in $Attachments) {
                if (Test-Path $attachment) {
                    $validAttachments += $attachment
                    Write-Log "Attaching file: $attachment" "DEBUG"
                }
                else {
                    Write-Log "Attachment not found: $attachment" "WARN"
                }
            }
            if ($validAttachments.Count -gt 0) {
                $smtpParams["Attachments"] = $validAttachments
            }
        }

        Send-MailMessage @smtpParams -ErrorAction Stop

        Write-Log "Email sent successfully to: $To" "SUCCESS"
        return $true
    }
    catch {
        Write-Log "Failed to send email to $To : $($_.Exception.Message)" "ERROR"
        return $false
    }
}

Export-ModuleMember -Function Initialize-CACLogging, Write-Log, Convert-CACTimestamp, Get-CACOutputDir, Get-CACFilePath, Read-CACListOrCsv, Get-CACMailConfig, Send-CACEmail
