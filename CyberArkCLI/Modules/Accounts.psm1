# ============================================================================
# MODULE: Accounts.psm1
# DESCRIPTION: Account operations using raw CyberArk REST API
# ============================================================================

# ============================================================
# 1. Get Accounts by Search/Safe with Pagination
# ============================================================
function Get-CACAccounts {
    <#
    .SYNOPSIS
        Search for accounts by keyword, safe name, or batch CSV.
    #>
    [CmdletBinding()]
    param(
        [string]$Search,
        [string]$SafeName,
        [switch]$All,
        [switch]$FailedAccounts,
        [int]$LimitPerPage = 1000
    )

    Write-Log "Started Get-CACAccounts()" "DEBUG"
    Write-Log "Search='$Search', Safe='$SafeName', All=$All, Limit=$LimitPerPage" "INFO"

    try {
        $searchQueries = @()
        $isSafeSearch = $false

        # ---------- 1. BUILD QUERY LIST ----------
        if ($FailedAccounts) {
            $searchQueries += [PSCustomObject]@{ Search = $null; Safe = $null; Failed = $true }
        }
        elseif ($All) {
            $searchQueries += [PSCustomObject]@{ Search = $null; Safe = $null; Failed = $false }
        }
        elseif ($Search) {
            $searchQueries += [PSCustomObject]@{ Search = $Search; Safe = $null; Failed = $false }
        }
        elseif ($SafeName) {
            $isSafeSearch = $true
            foreach ($safe in ($SafeName -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
                $searchQueries += [PSCustomObject]@{ Search = $null; Safe = $safe; Failed = $false }
            }
        }

        # ---------- 2. INTERACTIVE MODE ----------
        if (-not $searchQueries) {
            Write-Host "Choose search method:" -ForegroundColor Cyan
            Write-Host "1 = Search by keyword"
            Write-Host "2 = Search by safe name"
            Write-Host "3 = Batch search from CSV"
            Write-Host "4 = Fetch all accounts (no search criteria)"

            switch (Read-Host "Enter choice") {
                '1' {
                    $k = Read-Host "Enter search keywords"
                    if ($k) { $searchQueries += [PSCustomObject]@{ Search = $k; Safe = $null; Failed = $false } }
                }
                '2' {
                    $s = Read-Host "Enter safe name(s) (comma-separated for multiple)"
                    if ($s) {
                        $isSafeSearch = $true
                        foreach ($safe in ($s -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
                            $searchQueries += [PSCustomObject]@{ Search = $null; Safe = $safe; Failed = $false }
                        }
                    }
                }
                '3' {
                    $p = Get-CACFilePath -Title "Enter Search CSV Path" -Instruction "CSV Format: Columns 'SafeName' (or 'Safe') and/or 'Search' (or 'Keywords')"
                    if (-not $p) { return }

                    $csvData = Import-Csv $p
                    foreach ($row in $csvData) {
                        $sVal = if ($row.Search) { $row.Search } elseif ($row.Keywords) { $row.Keywords } else { $null }
                        # Standardized to SafeName, fallback to Safe
                        $safeVal = if ($row.SafeName) { $row.SafeName } elseif ($row.Safe) { $row.Safe } else { $null }

                        if ($sVal) {
                            $searchQueries += [PSCustomObject]@{ Search = $sVal; Safe = $null; Failed = $false }
                        }
                        if ($safeVal) {
                            $searchQueries += [PSCustomObject]@{ Search = $null; Safe = $safeVal; Failed = $false }
                        }
                    }
                }
                '4' {
                    $searchQueries += [PSCustomObject]@{ Search = $null; Safe = $null; Failed = $false }
                }
                default {
                    Write-Host "Invalid option. Please select 1, 2, 3, or 4." -ForegroundColor Yellow
                    return
                }
            }
        }

        if (-not $searchQueries) { throw "No valid search criteria provided." }

        # ---------- 3. PASSWORD OPTION (TEMPORARILY DISABLED) ----------
        # $retrievePassword = ((Read-Host "Retrieve passwords? (Y/N)") -match '^[Yy]$')
        # if ($retrievePassword) {
        #     Write-Log "Password retrieval enabled for all accounts." "WARN"
        # }
        $retrievePassword = $false

        # ---------- 3b. ADDITIONAL PROPERTIES & JSON OUTPUT OPTIONS ----------
        $includeAdditionalProps = $false
        if ($isSafeSearch) {
            $includeAdditionalProps = ((Read-Host "Include additional platformAccountProperties as extra columns? (Y/N)") -match '^[Yy]$')
        }
        $exportJson = ((Read-Host "Also export raw JSON output? (Y/N)") -match '^[Yy]$')

        # ---------- 4. OUTPUT SETUP ----------
        $outputDir = Get-CACOutputDir
        $allResults = [System.Collections.Generic.List[object]]::new() 
        $queryIndex = 0

        # ---------- 5. EXECUTE SEARCHES ----------
        foreach ($query in $searchQueries) {
            $queryIndex++
            $statusMsg = "Processing Query $queryIndex / $($searchQueries.Count)"
            Write-Progress -Activity "Searching Accounts" -Status $statusMsg -PercentComplete (($queryIndex / $searchQueries.Count) * 100)
            Write-Log $statusMsg "INFO"

            try {
                # Build API endpoint with query parameters
                $queryParams = @()
                if (-not [string]::IsNullOrWhiteSpace($query.Search)) { 
                    $queryParams += "search=$([System.Web.HttpUtility]::UrlEncode($query.Search))" 
                }
                if (-not [string]::IsNullOrWhiteSpace($query.Safe)) { 
                    $queryParams += "filter=safeName eq $([System.Web.HttpUtility]::UrlEncode($query.Safe))" 
                }
                if ($query.Failed) {
                    $queryParams += "savedFilter=PolicyFailures"
                }
                if ($LimitPerPage) { 
                    $queryParams += "limit=$LimitPerPage" 
                }

                $endpoint = "/api/Accounts"
                if ($queryParams.Count -gt 0) {
                    $endpoint += "?" + ($queryParams -join "&")
                }

                # Paginated API calls - follow nextLink until all pages retrieved
                $accounts = @()
                $pageNum = 0

                do {
                    $pageNum++
                    Write-Log "Calling endpoint (page $pageNum): $endpoint" "DEBUG"
                    Write-Host "  Fetching page $pageNum ..." -ForegroundColor Gray -NoNewline

                    $response = Invoke-CACAPIRequest -Method GET -Endpoint $endpoint

                    # Parse accounts from response
                    $pageAccounts = @()
                    if ($response.value) {
                        $pageAccounts = @($response.value)
                    }
                    elseif ($response -is [array]) {
                        $pageAccounts = @($response)
                    }

                    $accounts += $pageAccounts
                    Write-Host " $($pageAccounts.Count) account(s)" -ForegroundColor Gray
                    Write-Log "Page $pageNum returned $($pageAccounts.Count) account(s). Total so far: $($accounts.Count)" "INFO"

                    # Check for next page
                    $endpoint = $null
                    if ($response.nextLink) {
                        # nextLink is a full URL - extract the relative endpoint path
                        $baseUri = $global:CACApiSession.BaseURI
                        if ($response.nextLink.StartsWith($baseUri)) {
                            $endpoint = $response.nextLink.Substring($baseUri.Length)
                        }
                        else {
                            # If nextLink is already relative, use as-is
                            $endpoint = $response.nextLink
                        }
                        Write-Log "nextLink found, fetching next page..." "DEBUG"
                    }

                } while ($endpoint)

                if ($accounts.Count -gt 0) {
                    Write-Host "  Total: $($accounts.Count) account(s) retrieved" -ForegroundColor Cyan
                    foreach ($acc in $accounts) {
                        $allResults.Add([PSCustomObject]@{
                            Query   = $query
                            Account = $acc
                            Found   = $true
                            Error   = $null
                        })
                    }
                }
                else {
                    Write-Log "No accounts found for criteria: $($query.Search) $($query.Safe)" "WARN"
                    $allResults.Add([PSCustomObject]@{
                        Query   = $query
                        Account = $null
                        Found   = $false
                        Error   = "No accounts found"
                    })
                }
            }
            catch {
                Write-Host "`nError in search [Search=$($query.Search), Safe=$($query.Safe)]: $($_.Exception.Message)" -ForegroundColor Red
                Write-Log "Error processing query: $($_.Exception.Message)" "ERROR"
                
                $allResults.Add([PSCustomObject]@{
                    Query   = $query
                    Account = $null
                    Found   = $false
                    Error   = $_.Exception.Message
                })
            }
        }
        Write-Progress -Activity "Searching Accounts" -Completed

        if ($allResults.Count -eq 0) {
            Write-Host "No results generated." -ForegroundColor Yellow
            return
        }

        # ---------- 6. FORMAT OUTPUT ----------
        $extraPropNames = [System.Collections.Generic.List[string]]::new()
        if ($includeAdditionalProps) {
            $seenProps = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($item in $allResults) {
                if (-not $item.Found -or $null -eq $item.Account -or $null -eq $item.Account.platformAccountProperties) {
                    continue
                }
                $props = $item.Account.platformAccountProperties
                if ($props -is [System.Collections.IDictionary]) {
                    foreach ($key in $props.Keys) {
                        if ($seenProps.Add([string]$key)) { $extraPropNames.Add([string]$key) }
                    }
                }
                else {
                    foreach ($prop in $props.PSObject.Properties) {
                        if ($seenProps.Add($prop.Name)) { $extraPropNames.Add($prop.Name) }
                    }
                }
            }
            if ($extraPropNames.Count -gt 0) {
                Write-Log "Collected $($extraPropNames.Count) additional platformAccountProperties column(s): $($extraPropNames -join ', ')" "INFO"
            }
        }

        $formatted = [System.Collections.Generic.List[object]]::new()
        $processed = 0

        foreach ($item in $allResults) {
            $processed++
            $account = $item.Account
            $query = $item.Query
            $found = $item.Found

            if ($processed % 10 -eq 0) {
                Write-Progress -Activity "Formatting Output" -Status "$processed / $($allResults.Count)" -PercentComplete (($processed / $allResults.Count) * 100)
            }

            $inputSearch = if ($query.Search) { $query.Search } else { "N/A" }
            $inputSafe = if ($query.Safe) { $query.Safe } else { "N/A" }

            if ($found) {
                $createdStr = Convert-CACTimestamp $account.createdTime
                $modifiedStr = Convert-CACTimestamp $account.lastModifiedTime

                # Secret Management timestamps
                $sm = $account.secretManagement
                $smLastModified = if ($sm.lastModifiedTime) { Convert-CACTimestamp $sm.lastModifiedTime }   else { "" }
                $smLastReconciled = if ($sm.lastReconciledTime) { Convert-CACTimestamp $sm.lastReconciledTime } else { "" }
                $smLastVerified = if ($sm.lastVerifiedTime) { Convert-CACTimestamp $sm.lastVerifiedTime }   else { "" }

                $row = [Ordered]@{
                    InputSearch    = $inputSearch
                    InputSafe      = $inputSafe
                    Status         = "Found"
                    AccountID      = $account.id
                    AccountName    = $account.name
                    UserName       = $account.userName
                    Address        = $account.address
                    PlatformID     = $account.platformId
                    SafeName       = $account.safeName
                    CreatedDate    = $createdStr
                    ModifiedDate   = $modifiedStr
                    LastModified   = $smLastModified
                    LastReconciled = $smLastReconciled
                    LastVerified   = $smLastVerified
                }

                if ($retrievePassword) {
                    try {
                        $pwdResponse = Invoke-CACAPIRequest -Method POST -Endpoint "/api/Accounts/$($account.id)/Password/Retrieve"
                        $row['Password'] = $pwdResponse
                    }
                    catch {
                        $row['Password'] = "ERROR: $($_.Exception.Message)"
                        Write-Log "Password fetch failed for $($account.id)" "WARN"
                    }
                }

                if ($includeAdditionalProps -and $extraPropNames.Count -gt 0) {
                    $props = $account.platformAccountProperties
                    foreach ($propName in $extraPropNames) {
                        $colName = if ($row.Contains($propName)) { "Prop_$propName" } else { $propName }
                        $val = ""
                        if ($null -ne $props) {
                            if ($props -is [System.Collections.IDictionary]) {
                                if ($props.Contains($propName) -and $null -ne $props[$propName]) {
                                    $val = [string]$props[$propName]
                                }
                            }
                            else {
                                $p = $props.PSObject.Properties[$propName]
                                if ($null -ne $p -and $null -ne $p.Value) {
                                    $val = [string]$p.Value
                                }
                            }
                        }
                        $row[$colName] = $val
                    }
                }
            }
            else {
                $row = [Ordered]@{
                    InputSearch    = $inputSearch
                    InputSafe      = $inputSafe
                    Status         = if ($item.Error) { "Error: $($item.Error)" } else { "Not Found" }
                    AccountID      = ""
                    AccountName    = ""
                    UserName       = ""
                    Address        = ""
                    PlatformID     = ""
                    SafeName       = ""
                    CreatedDate    = ""
                    ModifiedDate   = ""
                    LastModified   = ""
                    LastReconciled = ""
                    LastVerified   = ""
                }
                if ($retrievePassword) { $row['Password'] = "" }
                if ($includeAdditionalProps -and $extraPropNames.Count -gt 0) {
                    foreach ($propName in $extraPropNames) {
                        $colName = if ($row.Contains($propName)) { "Prop_$propName" } else { $propName }
                        $row[$colName] = ""
                    }
                }
            }

            $formatted.Add([PSCustomObject]$row)
        }
        Write-Progress -Activity "Formatting Output" -Completed

        # ---------- 7. EXPORT ----------
        $timestamp = Get-Date -Format yyyyMMdd_HHmmss
        
        # CSV Export (Always generated - mandatory for validation/error tracking)
        $csvFile = "$outputDir/accounts_Batch_Search_$($allResults.Count)_$timestamp.csv"
        $formatted | Export-Csv $csvFile -NoTypeInformation -Encoding UTF8
        Write-Log "CSV Export successful: $csvFile" "SUCCESS"
        Write-Host "CSV Report: $csvFile" -ForegroundColor Green

        # JSON Export (Optional - only if user confirmed)
        if ($exportJson) {
            $jsonFile = "$outputDir/accounts_Batch_Search_$($allResults.Count)_$timestamp.json"
            
            # Build raw JSON data with all account details
            $jsonData = @{
                ExportedAt   = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
                TotalResults = $allResults.Count
                Accounts     = @($allResults | Where-Object { $_.Found -eq $true } | ForEach-Object { $_.Account })
                Errors       = @($allResults | Where-Object { $_.Found -eq $false } | ForEach-Object { 
                        @{
                            Query = @{ Search = $_.Query.Search; Safe = $_.Query.Safe; Failed = $_.Query.Failed }
                            Error = $_.Error
                        }
                    })
            }
            $jsonData | ConvertTo-Json -Depth 10 | Out-File -FilePath $jsonFile -Encoding UTF8
            Write-Log "JSON Export successful: $jsonFile" "SUCCESS"
            Write-Host "JSON Report: $jsonFile" -ForegroundColor Green
        }

        Write-Host ""
        Write-Host "Exported $($allResults.Count) rows" -ForegroundColor Cyan

        return
    }
    catch {
        Write-Log "Fatal error in Get-CACAccounts: $($_.Exception.Message)" "ERROR"
        throw
    }
}

# ============================================================
# 2. Get Account Details by ID
# ============================================================
function Get-CACAccountById {
    <#
    .SYNOPSIS
        Get detailed account information by account ID.
    #>
    [CmdletBinding()]
    param(
        [string]$AccountID
    )

    Write-Log "Started Get-CACAccountById()" "DEBUG"

    try {
        if ([string]::IsNullOrWhiteSpace($AccountID)) {
            $AccountID = Read-Host "Enter Account ID"
            if ([string]::IsNullOrWhiteSpace($AccountID)) {
                Write-Log "Account ID is empty" "WARN"
                Write-Host "Account ID cannot be empty." -ForegroundColor Yellow
                return
            }
        }

        Write-Log "Fetching account details for ID: $AccountID" "INFO"

        $account = Invoke-CACAPIRequest -Method GET -Endpoint "/api/Accounts/$AccountID"

        if (-not $account) {
            Write-Log "Account not found for ID: $AccountID" "WARN"
            Write-Host "Account not found." -ForegroundColor Yellow
            return
        }

        Write-Log "Account retrieved successfully: $($account.name)" "INFO"

        # Display to console
        Write-Host "===== Account Details =====" -ForegroundColor Cyan
        Write-Host ""
        Write-Host "Account ID:                $($account.id)"
        Write-Host "Account Name:              $($account.name)"
        Write-Host "User Name:                 $($account.userName)"
        Write-Host "Address:                   $($account.address)"
        Write-Host "Platform ID:               $($account.platformId)"
        Write-Host "Safe Name:                 $($account.safeName)"
        Write-Host "Policy ID:                 $($account.policyId)"
        Write-Host "Automatic Management:      $($account.secretManagement.automaticManagementEnabled)"
        Write-Host "Manual Management Reason:  $($account.secretManagement.manualManagementReason)"
        Write-Host "Created Date:              $(Convert-CACTimestamp $account.createdTime)"
        Write-Host "Last Modified Date:        $(Convert-CACTimestamp $account.lastModifiedTime)"
        Write-Host ""

        Write-Log "Completed Get-CACAccountById()" "DEBUG"
        return $account
    }
    catch {
        Write-Log "Error in Get-CACAccountById(): $($_.Exception.Message)" "ERROR"
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ============================================================
# 3. Get Account Activity
# ============================================================
function Get-CACAccountActivity {
    <#
    .SYNOPSIS
        Get activity log for an account.
    #>
    [CmdletBinding()]
    param(
        [string]$AccountID,
        [switch]$AutoExport
    )

    Write-Log "Started Get-CACAccountActivity()" "DEBUG"

    try {
        if ([string]::IsNullOrWhiteSpace($AccountID)) {
            $AccountID = Read-Host "Enter Account ID"
            if ([string]::IsNullOrWhiteSpace($AccountID)) {
                Write-Log "Account ID is empty" "WARN"
                Write-Host "Account ID cannot be empty." -ForegroundColor Yellow
                return
            }
        }

        Write-Log "Fetching account activity for ID: $AccountID" "INFO"

        $response = Invoke-CACAPIRequest -Method GET -Endpoint "/api/Accounts/$AccountID/Activities"

        $activities = @()
        if ($response.value) {
            $activities = @($response.value)
        }
        elseif ($response -is [array]) {
            $activities = @($response)
        }

        if (-not $activities -or $activities.Count -eq 0) {
            Write-Log "No activities found for account: $AccountID" "WARN"
            Write-Host "No account activity found." -ForegroundColor Yellow
            return
        }

        Write-Log "Retrieved $($activities.Count) activity records" "INFO"

        # Display to console
        Write-Host "===== Account Activity for $AccountID =====" -ForegroundColor Cyan
        Write-Host ""

        $formattedActivities = $activities | ForEach-Object {
            [PSCustomObject]@{
                Time        = Convert-CACTimestamp $_.Time
                Activity    = $_.Activity
                UserName    = $_.UserName
                AccountName = $_.AccountName
            }
        }

        $formattedActivities | Format-Table -AutoSize

        # Export option
        $exportChoice = if ($AutoExport) { "y" } else { (Read-Host "`nExport to CSV? (Y/N)") }

        if ($exportChoice -eq 'Y' -or $exportChoice -eq 'y') {
            $outputDir = Get-CACOutputDir
            $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
            $outputFile = "$outputDir/account_activity_${AccountID}_$timestamp.csv"

            Write-Log "Exporting activity to CSV: $outputFile" "INFO"
            $formattedActivities | Export-Csv -Path $outputFile -NoTypeInformation -Encoding UTF8

            Write-Log "Activity export successful: $outputFile" "SUCCESS"
            Write-Host "Activity exported to: $outputFile" -ForegroundColor Green
        }

        Write-Log "Completed Get-CACAccountActivity()" "DEBUG"
        return $formattedActivities
    }
    catch {
        Write-Log "Error in Get-CACAccountActivity(): $($_.Exception.Message)" "ERROR"
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ============================================================
# 4. Reconcile Account Credentials
# ============================================================
function Invoke-CACAccountReconcile {
    <#
    .SYNOPSIS
        Trigger CPM reconcile for accounts (single, multiple comma-separated, or CSV batch).
    #>
    [CmdletBinding()]
    param(
        [string]$AccountID
    )

    Write-Log "Started Invoke-CACAccountReconcile()" "DEBUG"

    try {
        $itemsToProcess = @()

        if (-not [string]::IsNullOrWhiteSpace($AccountID)) {
            $ids = $AccountID -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
            foreach ($id in $ids) {
                $itemsToProcess += [PSCustomObject]@{
                    AccountID     = $id
                    ProcessSource = "Parameter"
                }
            }
        }
        else {
            Write-Host "Select Reconcile Mode:" -ForegroundColor Cyan
            Write-Host "1. Manual Input (Single or multiple comma-separated Account IDs)"
            Write-Host "2. Batch CSV File"

            $mode = Read-Host "Mode (1/2)"
            if ($mode -eq '1') {
                $val = Read-Host "Enter Account ID(s) to reconcile (comma-separated)"
                if (-not [string]::IsNullOrWhiteSpace($val)) {
                    $ids = $val -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
                    foreach ($id in $ids) {
                        $itemsToProcess += [PSCustomObject]@{
                            AccountID     = $id
                            ProcessSource = "ManualInput"
                        }
                    }
                }
            }
            elseif ($mode -eq '2') {
                $CsvPath = Get-CACFilePath -Title "Enter Account Reconcile CSV Path" -Instruction "CSV Format: Single column with header 'AccountID'"
                if (-not $CsvPath) {
                    return
                }
                Write-Log "Processing CSV: $CsvPath" "INFO"
                $itemsToProcess = @(Import-Csv $CsvPath)
            }
            else {
                Write-Warning "Invalid selection."
                return
            }
        }

        if ($itemsToProcess.Count -eq 0) {
            Write-Warning "No account IDs provided or found to process."
            return
        }

        # --- SUMMARY CONFIRMATION ---
        Write-Host ""
        Write-Host "===== RECONCILE SUMMARY =====" -ForegroundColor Cyan
        Write-Host "Total Accounts to Reconcile: $($itemsToProcess.Count)"
        if ($itemsToProcess.Count -lt 11) {
            $itemsToProcess | ForEach-Object {
                $disp = if ($_.PSObject.Properties['AccountID'] -and $_.AccountID) { $_.AccountID } elseif ($_.PSObject.Properties['id'] -and $_.id) { $_.id } else { "Unknown" }
                Write-Host " - ID: $disp" -ForegroundColor DarkGray
            }
        }
        else {
            $firstItem = $itemsToProcess[0]
            $dispFirst = if ($firstItem.PSObject.Properties['AccountID'] -and $firstItem.AccountID) { $firstItem.AccountID } elseif ($firstItem.PSObject.Properties['id'] -and $firstItem.id) { $firstItem.id } else { "Unknown" }
            Write-Host " - ID: $dispFirst" -ForegroundColor DarkGray
            Write-Host " - ..." -ForegroundColor DarkGray
            Write-Host " ... and $(($itemsToProcess.Count - 1)) more." -ForegroundColor DarkGray
        }
        Write-Host "=============================" -ForegroundColor Cyan

        $confirm = Read-Host "Proceed with reconcile? (Y/N)"
        if ($confirm -ne 'Y' -and $confirm -ne 'y') {
            Write-Log "Reconcile cancelled by user" "INFO"
            Write-Host "Reconcile cancelled." -ForegroundColor Yellow
            return
        }

        $outputDir = Get-CACOutputDir
        $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
        $OutputCsvPath = "$outputDir/AccountReconcile_Result_$timestamp.csv"

        $results = @()
        $i = 0
        $total = $itemsToProcess.Count
        $successCount = 0
        $failCount = 0

        foreach ($item in $itemsToProcess) {
            $i++
            $accId = if ($item.PSObject.Properties['AccountID'] -and $item.AccountID) { $item.AccountID.Trim() } elseif ($item.PSObject.Properties['id'] -and $item.id) { $item.id.Trim() } else { $null }

            if (-not $accId) {
                Write-Warning "Row $i missing 'AccountID' or 'id'"
                continue
            }

            $percentComplete = [math]::Round(($i / $total) * 100)
            Write-Progress -Activity "Reconciling Accounts" -Status "[$i/$total] $accId" -PercentComplete $percentComplete
            Write-Host "[$i/$total] Reconciling Account: $accId ... " -NoNewline

            $resObj = $item | Select-Object *

            try {
                Invoke-CACAPIRequest -Method POST -Endpoint "/api/Accounts/$accId/Reconcile" | Out-Null
                Write-Host "Success" -ForegroundColor Green
                $resObj | Add-Member -MemberType NoteProperty -Name "ReconcileStatus" -Value "Success" -Force
                $resObj | Add-Member -MemberType NoteProperty -Name "Message" -Value "Reconcile initiated successfully" -Force
                $successCount++
            }
            catch {
                $errMsg = $_.Exception.Message
                Write-Host "Failed ($errMsg)" -ForegroundColor Red
                $resObj | Add-Member -MemberType NoteProperty -Name "ReconcileStatus" -Value "Failed" -Force
                $resObj | Add-Member -MemberType NoteProperty -Name "Message" -Value $errMsg -Force
                Write-Log "Failed to reconcile account $accId : $errMsg" "ERROR"
                $failCount++
            }

            $results += $resObj
        }

        Write-Progress -Activity "Reconciling Accounts" -Completed

        # Export results
        $results | Export-Csv -Path $OutputCsvPath -NoTypeInformation -Force -Encoding UTF8

        Write-Host ""
        Write-Host "===== Summary =====" -ForegroundColor Cyan
        Write-Host "  Total:     $total"
        Write-Host "  Success:   $successCount" -ForegroundColor Green
        Write-Host "  Failed:    $failCount" -ForegroundColor $(if ($failCount -gt 0) { "Red" } else { "White" })
        Write-Host ""
        Write-Host "Results exported to: $OutputCsvPath" -ForegroundColor Green
        Write-Log "Account Reconcile Complete. Success: $successCount, Failed: $failCount. Results saved to $OutputCsvPath" "INFO"
    }
    catch {
        Write-Log "Error in Invoke-CACAccountReconcile(): $($_.Exception.Message)" "ERROR"
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ============================================================
# 5. Change Account Password
# ============================================================
function Invoke-CACAccountChange {
    <#
    .SYNOPSIS
        Trigger CPM password change for an account.
    #>
    [CmdletBinding()]
    param(
        [string]$AccountID
    )

    Write-Log "Started Invoke-CACAccountChange()" "DEBUG"

    try {
        if ([string]::IsNullOrWhiteSpace($AccountID)) {
            $AccountID = Read-Host "Enter Account ID to change password"
            if ([string]::IsNullOrWhiteSpace($AccountID)) {
                Write-Host "Account ID cannot be empty." -ForegroundColor Yellow
                return
            }
        }

        # Get account details for confirmation
        $account = Invoke-CACAPIRequest -Method GET -Endpoint "/api/Accounts/$AccountID"
        if (-not $account) {
            Write-Host "Account not found." -ForegroundColor Yellow
            return
        }

        Write-Host "===== Change Password Confirmation =====" -ForegroundColor Yellow
        Write-Host "Account ID: $AccountID"
        Write-Host "Account Name: $($account.name)"
        Write-Host "User Name: $($account.userName)"
        Write-Host ""

        $confirm = Read-Host "Proceed with password change? (Y/N)"
        if ($confirm -ne 'Y' -and $confirm -ne 'y') {
            Write-Host "Password change cancelled." -ForegroundColor Yellow
            return
        }

        Write-Host "Initiating password change..." -ForegroundColor Cyan
        Invoke-CACAPIRequest -Method POST -Endpoint "/api/Accounts/$AccountID/Change"

        Write-Log "Password change initiated for account: $AccountID" "SUCCESS"
        Write-Host "Password change initiated successfully!" -ForegroundColor Green
    }
    catch {
        Write-Log "Error in Invoke-CACAccountChange(): $($_.Exception.Message)" "ERROR"
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ============================================================
# 6. Verify Account Password
# ============================================================
function Invoke-CACAccountVerify {
    <#
    .SYNOPSIS
        Trigger CPM password verification for an account.
    #>
    [CmdletBinding()]
    param(
        [string]$AccountID
    )

    Write-Log "Started Invoke-CACAccountVerify()" "DEBUG"

    try {
        if ([string]::IsNullOrWhiteSpace($AccountID)) {
            $AccountID = Read-Host "Enter Account ID to verify"
            if ([string]::IsNullOrWhiteSpace($AccountID)) {
                Write-Host "Account ID cannot be empty." -ForegroundColor Yellow
                return
            }
        }

        # Get account details for confirmation
        $account = Invoke-CACAPIRequest -Method GET -Endpoint "/api/Accounts/$AccountID"
        if (-not $account) {
            Write-Host "Account not found." -ForegroundColor Yellow
            return
        }

        Write-Host "===== Verify Password Confirmation =====" -ForegroundColor Yellow
        Write-Host "Account ID: $AccountID"
        Write-Host "Account Name: $($account.name)"
        Write-Host ""

        $confirm = Read-Host "Proceed with password verification? (Y/N)"
        if ($confirm -ne 'Y' -and $confirm -ne 'y') {
            Write-Host "Verification cancelled." -ForegroundColor Yellow
            return
        }

        Write-Host "Initiating password verification..." -ForegroundColor Cyan
        Invoke-CACAPIRequest -Method POST -Endpoint "/api/Accounts/$AccountID/Verify"

        Write-Log "Password verification initiated for account: $AccountID" "SUCCESS"
        Write-Host "Password verification initiated successfully!" -ForegroundColor Green
    }
    catch {
        Write-Log "Error in Invoke-CACAccountVerify(): $($_.Exception.Message)" "ERROR"
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ============================================================
# 7. Add New Account
# ============================================================
function New-CACAccount {
   
    [CmdletBinding()]
    param(
        [string]$SafeName,
        [string]$PlatformID,
        [string]$Address,
        [string]$UserName,
        [string]$Password,
        [string]$Name
    )

    Write-Log "Started New-CACAccount()" "DEBUG"

    try {
        # Prompt for required fields if not provided
        if ([string]::IsNullOrWhiteSpace($SafeName)) { $SafeName = Read-Host "Safe Name" }
        if ([string]::IsNullOrWhiteSpace($PlatformID)) { $PlatformID = Read-Host "Platform ID" }
        if ([string]::IsNullOrWhiteSpace($Address)) { $Address = Read-Host "Address" }
        if ([string]::IsNullOrWhiteSpace($UserName)) { $UserName = Read-Host "User Name" }
        if ([string]::IsNullOrWhiteSpace($Password)) { $Password = Read-Host "Password (leave blank for no password)" }
        if ([string]::IsNullOrWhiteSpace($Name)) { $Name = "$UserName@$Address" }

        # Validate required fields
        if ([string]::IsNullOrWhiteSpace($SafeName)) { throw "SafeName is required" }
        if ([string]::IsNullOrWhiteSpace($PlatformID)) { throw "PlatformID is required" }
        if ([string]::IsNullOrWhiteSpace($Address)) { throw "Address is required" }
        if ([string]::IsNullOrWhiteSpace($UserName)) { throw "UserName is required" }

        Write-Host "===== Create Account Confirmation =====" -ForegroundColor Yellow
        Write-Host "Safe Name:    $SafeName"
        Write-Host "Platform ID:  $PlatformID"
        Write-Host "Address:      $Address"
        Write-Host "User Name:    $UserName"
        Write-Host "Account Name: $Name"
        Write-Host ""

        $confirm = Read-Host "Create this account? (Y/N)"
        if ($confirm -ne 'Y' -and $confirm -ne 'y') {
            Write-Host "Account creation cancelled." -ForegroundColor Yellow
            return
        }

        # Build account object
        $accountBody = @{
            safeName   = $SafeName
            platformId = $PlatformID
            name       = $Name
            address    = $Address
            userName   = $UserName
        }

        if (-not [string]::IsNullOrWhiteSpace($Password)) {
            $accountBody["secret"] = $Password
        }

        Write-Host "Creating account..." -ForegroundColor Cyan
        $result = Invoke-CACAPIRequest -Method POST -Endpoint "/api/Accounts" -Body $accountBody

        Write-Log "Account created successfully: $($result.id)" "SUCCESS"
        Write-Host "Account created successfully! ID: $($result.id)" -ForegroundColor Green

        return $result
    }
    catch {
        Write-Log "Error in New-CACAccount(): $($_.Exception.Message)" "ERROR"
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ============================================================
# 8. Remove Account by ID
# ============================================================
function Remove-CACAccount {
    <#
    .SYNOPSIS
        Delete an account from CyberArk.
    #>
    [CmdletBinding()]
    param(
        [string]$AccountID
    )

    Write-Log "Started Remove-CACAccount()" "DEBUG"

    try {
        if ([string]::IsNullOrWhiteSpace($AccountID)) {
            $AccountID = Read-Host "Enter Account ID to delete"
            if ([string]::IsNullOrWhiteSpace($AccountID)) {
                Write-Host "Account ID cannot be empty." -ForegroundColor Yellow
                return
            }
        }

        # Get account details for confirmation
        try {
            $account = Invoke-CACAPIRequest -Method GET -Endpoint "/api/Accounts/$AccountID"
            if (-not $account) {
                Write-Host "Account not found." -ForegroundColor Yellow
                return
            }
        }
        catch {
            Write-Host "Error retrieving account: $($_.Exception.Message)" -ForegroundColor Red
            return
        }

        Write-Host "===== Delete Confirmation =====" -ForegroundColor Red
        Write-Host "Account ID:   $AccountID"
        Write-Host "Account Name: $($account.name)"
        Write-Host "Safe:         $($account.safeName)"
        Write-Host "Username:     $($account.userName)"
        Write-Host ""
        Write-Host "WARNING: This action cannot be undone." -ForegroundColor Red

        $confirm = Read-Host "Are you sure you want to PERMANENTLY DELETE this account? (Y/N)"

        if ($confirm -ne 'Y' -and $confirm -ne 'y') {
            Write-Log "Delete cancelled by user" "INFO"
            Write-Host "Delete cancelled." -ForegroundColor Yellow
            return
        }

        Write-Log "User confirmed; deleting account: $AccountID" "WARN"

        Invoke-CACAPIRequest -Method DELETE -Endpoint "/api/Accounts/$AccountID"

        Write-Log "Account deleted successfully: $AccountID" "SUCCESS"
        Write-Host "Account deleted successfully." -ForegroundColor Green
    }
    catch {
        Write-Log "Error in Remove-CACAccount(): $($_.Exception.Message)" "ERROR"
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ============================================================
# 9. Batch Delete Accounts
# ============================================================
function Invoke-CACBatchAccountDeletion {
    <#
    .SYNOPSIS
        Delete multiple accounts by ID or from CSV.
    #>
    [CmdletBinding()]
    param()

    $outputDir = Get-CACOutputDir
    $OutputCsvPath = "$outputDir/BatchDeletion_Result_$(Get-Date -Format 'yyyyMMdd_HHmmss').csv"

    Write-Log "Started Invoke-CACBatchAccountDeletion()" "DEBUG"

    $itemsToProcess = @()
    $Id = $null
    $CsvPath = $null

    # Interactive mode
    Write-Host "Select Deletion Mode:" -ForegroundColor Cyan
    Write-Host "1. Manual Input (Single or comma-separated Account IDs)"
    Write-Host "2. Batch CSV File (Full path)"

    $mode = Read-Host "Mode (1/2)"
    if ($mode -eq '1') {
        $val = Read-Host "Enter Account ID(s) to delete (comma-separated)"
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            $ids = $val -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
            foreach ($accId in $ids) {
                $itemsToProcess += [PSCustomObject]@{
                    id            = $accId
                    ProcessSource = "ManualInput"
                }
            }
        }
    }
    elseif ($mode -eq '2') {
        $CsvPath = Get-CACFilePath -Title "Enter Account Deletion CSV Path" -Instruction "CSV Format: Single column with header 'AccountID' (or 'id')"
        if (-not $CsvPath) { return }
    }
    else {
        Write-Warning "Invalid selection."
        return
    }

    if ($itemsToProcess.Count -gt 0) {
        Write-Log "Processing $($itemsToProcess.Count) manual Account ID(s)" "INFO"
    }
    elseif (-not [string]::IsNullOrWhiteSpace($CsvPath)) {
        if (-not (Test-Path $CsvPath)) {
            Write-Error "CSV file not found: $CsvPath"
            return
        }
        Write-Log "Processing CSV: $CsvPath" "INFO"
        $itemsToProcess = Import-Csv $CsvPath
    }
    else {
        Write-Warning "No input provided."
        return
    }

    if ($itemsToProcess.Count -eq 0) {
        Write-Warning "No items to process."
        return
    }

    # --- SUMMARY CONFIRMATION ---
    Write-Host ""
    Write-Host "===== DELETION SUMMARY =====" -ForegroundColor Red
    Write-Host "Total Accounts to Delete: $($itemsToProcess.Count)"
    if ($itemsToProcess.Count -lt 11) {
        $itemsToProcess | ForEach-Object { 
            $disp = if ($_.id) { $_.id } elseif ($_.AccountID) { $_.AccountID } else { "Unknown" }
            Write-Host " - ID: $disp" -ForegroundColor DarkGray 
        }
    }
    else {
        $firstItem = $itemsToProcess[0]
        $dispFirst = if ($firstItem.id) { $firstItem.id } elseif ($firstItem.AccountID) { $firstItem.AccountID } else { "Unknown" }
        Write-Host " - $dispFirst" -ForegroundColor DarkGray
        Write-Host " - ..." -ForegroundColor DarkGray
        Write-Host " ... and $(($itemsToProcess.Count - 1)) more." -ForegroundColor DarkGray
    }
    Write-Host "============================" -ForegroundColor Red

    $confirm = Read-Host "Are you sure you want to PERMANENTLY DELETE these accounts? (Y/N)"
    if ($confirm -ne 'Y' -and $confirm -ne 'y') {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        return
    }

    $results = @()
    $i = 0
    $total = $itemsToProcess.Count
    $successCount = 0
    $failCount = 0

    foreach ($item in $itemsToProcess) {
        $i++
        # Flexible column names: 'id' or 'AccountID'
        $accId = if ($item.id) { $item.id } elseif ($item.AccountID) { $item.AccountID } else { $null }

        if (-not $accId) {
            Write-Warning "Row $i missing 'id' or 'AccountID'"
            continue
        }

        $percentComplete = [math]::Round(($i / $total) * 100)
        Write-Progress -Activity "Deleting Accounts (Batch)" -Status "$i of $total : $accId" -PercentComplete $percentComplete
        Write-Host "[$i/$total] Deleting Account: $accId ... " -NoNewline

        $resObj = $item | Select-Object *

        try {
            Invoke-CACAPIRequest -Method DELETE -Endpoint "/api/Accounts/$accId"
            Write-Host "Deleted" -ForegroundColor Green
            $resObj | Add-Member -MemberType NoteProperty -Name "DeletionStatus" -Value "Deleted" -Force
            $resObj | Add-Member -MemberType NoteProperty -Name "Message" -Value "Success" -Force
            $successCount++
        }
        catch {
            $errMsg = $_.Exception.Message
            Write-Host "Failed ($errMsg)" -ForegroundColor Red
            $resObj | Add-Member -MemberType NoteProperty -Name "DeletionStatus" -Value "Failed" -Force
            $resObj | Add-Member -MemberType NoteProperty -Name "Message" -Value $errMsg -Force
            Write-Log "Failed to delete $accId : $errMsg" "ERROR"
            $failCount++
        }

        $results += $resObj
    }

    Write-Progress -Activity "Deleting Accounts (Batch)" -Completed

    # Export results
    $results | Export-Csv -Path $OutputCsvPath -NoTypeInformation -Force -Encoding UTF8

    Write-Host ""
    Write-Host "===== Summary =====" -ForegroundColor Cyan
    Write-Host "  Total:     $total"
    Write-Host "  Deleted:   $successCount" -ForegroundColor Green
    Write-Host "  Failed:    $failCount" -ForegroundColor $(if ($failCount -gt 0) { "Red" } else { "White" })
    Write-Host ""
    Write-Host "Results: $OutputCsvPath" -ForegroundColor Green
    Write-Log "Batch Deletion Complete. Deleted: $successCount, Failed: $failCount" "INFO"
}

# ============================================================
# 10. PSM Connect
# ============================================================
function Invoke-CACPSMConnect {
    <#
    .SYNOPSIS
        Connect to an account via PSM (Privileged Session Manager).
    .DESCRIPTION
        Initiates a PSM connection to the specified account.
        Returns an RDP file that can be launched for connection.
    #>
    [CmdletBinding()]
    param()

    Write-Log "Started Invoke-CACPSMConnect()" "DEBUG"

    try {
        $accountId = Read-Host "Enter Account ID"
        if ([string]::IsNullOrWhiteSpace($accountId)) {
            Write-Host "Account ID cannot be empty." -ForegroundColor Yellow
            return
        }

        # Get account details for confirmation
        Write-Host "Fetching account details..." -ForegroundColor Cyan
        $account = Invoke-CACAPIRequest -Method GET -Endpoint "/API/Accounts/$accountId"
        
        if (-not $account) {
            Write-Host "Account not found." -ForegroundColor Yellow
            return
        }

        Write-Host ""
        Write-Host "===== PSM Connect =====" -ForegroundColor Cyan
        Write-Host "Account ID:   $accountId"
        Write-Host "Account Name: $($account.name)"
        Write-Host "User Name:    $($account.userName)"
        Write-Host "Address:      $($account.address)"
        Write-Host "Platform:     $($account.platformId)"
        Write-Host ""

        # Optional parameters
        $reason = Read-Host "Enter reason for connection (optional)"
        $connectionComponent = Read-Host "Enter Connection Component ID (optional, press Enter for default)"

        # Build body
        $body = @{}
        
        if (-not [string]::IsNullOrWhiteSpace($reason)) {
            $body["reason"] = $reason
        }
        if (-not [string]::IsNullOrWhiteSpace($connectionComponent)) {
            $body["ConnectionComponent"] = $connectionComponent
        }

        Write-Host ""
        $confirm = Read-Host "Initiate PSM connection? (Y/N)"
        if ($confirm -ne 'Y' -and $confirm -ne 'y') {
            Write-Host "Connection cancelled." -ForegroundColor Yellow
            return
        }

        Write-Host "Initiating PSM connection..." -ForegroundColor Cyan

        # Call PSM Connect API
        $session = Get-CACSession
        $endpoint = "/API/Accounts/$accountId/PSMConnect/"
        $connectUrl = "$($session.BaseURI)$endpoint"

        # Request RDP file
        $headers = @{
            "Authorization" = $session.Token
            "Content-Type"  = "application/json"
            "Accept"        = "* / *"
        }

        $response = Invoke-WebRequest -Uri $connectUrl -Method POST -Headers $headers -Body ($body | ConvertTo-Json) -UseBasicParsing

        # Check response type
        $contentType = $response.Headers["Content-Type"]
        
        if ($contentType -like "*application/octet-stream*" -or $contentType -like "*application/rdp*") {
            # Save as RDP file
            $outputDir = Get-CACOutputDir
            $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
            $rdpFile = "$outputDir/PSMConnect_${accountId}_$timestamp.rdp"
            
            [System.IO.File]::WriteAllBytes($rdpFile, $response.Content)
            
            Write-Log "RDP file saved: $rdpFile" "SUCCESS"
            Write-Host ""
            Write-Host "RDP file saved: $rdpFile" -ForegroundColor Green
            Write-Host ""
            
            $launchChoice = Read-Host "Launch RDP connection now? (Y/N)"
            if ($launchChoice -eq 'Y' -or $launchChoice -eq 'y') {
                Start-Process $rdpFile
                Write-Host "RDP connection launched." -ForegroundColor Green
            }
        }
        else {
            # JSON response (possibly HTML5 gateway)
            $jsonResponse = $response.Content | ConvertFrom-Json
            
            if ($jsonResponse.PSMGWURL) {
                Write-Host ""
                Write-Host "HTML5 Gateway URL: $($jsonResponse.PSMGWURL)" -ForegroundColor Cyan
                Write-Host ""
                
                $openChoice = Read-Host "Open in browser? (Y/N)"
                if ($openChoice -eq 'Y' -or $openChoice -eq 'y') {
                    Start-Process $jsonResponse.PSMGWURL
                }
            }
            else {
                Write-Host "Connection response received." -ForegroundColor Green
                $jsonResponse | ConvertTo-Json | Write-Host
            }
        }

        Write-Log "PSM Connect completed for account: $accountId" "SUCCESS"
    }
    catch {
        Write-Log "Error in Invoke-CACPSMConnect(): $($_.Exception.Message)" "ERROR"
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ============================================================
# 11. Batch Account Onboarding (Create/Update)
# ============================================================
function Invoke-CACBatchAccountOnboarding {
    <#
    .SYNOPSIS
        Onboard or update multiple accounts from a CSV file.
    .DESCRIPTION
        - If AccountID is provided: UPDATE existing account (only non-empty fields)
        - If AccountID is empty: CREATE new account
        
        Supports extended properties via column prefixes:
        - Prop_*  : Platform Account Properties (e.g., Prop_LogonDomain, Prop_Port)
        - SM_*    : Secret Management (e.g., SM_AutomaticManagementEnabled)
        - RMA_*   : Remote Machine Access (e.g., RMA_RemoteMachines)
    #>
    [CmdletBinding()]
    param()

    $outputDir = Get-CACOutputDir
    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $OutputCsvPath = "$outputDir/AccountOnboarding_Result_$timestamp.csv"

    Write-Log "Started Invoke-CACBatchAccountOnboarding()" "DEBUG"

    # Menu
    Write-Host "===== Batch Account Onboarding/Update =====" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "Options:" -ForegroundColor Yellow
    Write-Host "  1. Process CSV file"
    Write-Host "  2. Generate CSV template"
    Write-Host ""

    $menuChoice = Read-Host "Select option (1/2)"

    if ($menuChoice -eq '2') {
        New-CACAccountOnboardingTemplate
        return
    }

    if ($menuChoice -ne '1') {
        Write-Host "Invalid option." -ForegroundColor Yellow
        return
    }

    # CSV processing
    Write-Host ""
    Write-Host "CSV Column Guide:" -ForegroundColor Yellow
    Write-Host "  Core:    AccountID (for update), SafeName, PlatformId, Address, UserName, Name, Password"
    Write-Host "  Props:   Prop_LogonDomain, Prop_Port, Prop_Database, Prop_Index, etc."
    Write-Host "  SecMgmt: SM_AutomaticManagementEnabled, SM_ManualManagementReason"
    Write-Host "  RMA:     RMA_RemoteMachines, RMA_AccessRestrictedToRemoteMachines"
    Write-Host ""

    $CsvPath = Read-Host "Enter CSV Path"
    
    if ([string]::IsNullOrWhiteSpace($CsvPath) -or -not (Test-Path $CsvPath)) {
        Write-Host "CSV file not found." -ForegroundColor Red
        return
    }

    Write-Log "Processing CSV: $CsvPath" "INFO"
    
    try {
        $itemsToProcess = @(Import-Csv $CsvPath)
    }
    catch {
        Write-Host "Error reading CSV: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    if ($itemsToProcess.Count -eq 0) {
        Write-Host "No items found in CSV." -ForegroundColor Yellow
        return
    }

    # Count creates vs updates
    $createCount = ($itemsToProcess | Where-Object { [string]::IsNullOrWhiteSpace($_.AccountID) }).Count
    $updateCount = ($itemsToProcess | Where-Object { -not [string]::IsNullOrWhiteSpace($_.AccountID) }).Count

    Write-Host ""
    Write-Host "Found $($itemsToProcess.Count) row(s): $createCount CREATE, $updateCount UPDATE" -ForegroundColor Cyan
    Write-Host ""

    $confirm = Read-Host "Proceed? (Y/N)"
    if ($confirm -ne 'Y' -and $confirm -ne 'y') {
        Write-Host "Cancelled." -ForegroundColor Yellow
        return
    }

    # Process
    $results = @()
    $total = $itemsToProcess.Count
    $current = 0
    $successCount = 0
    $failCount = 0

    foreach ($item in $itemsToProcess) {
        $current++
        $resObj = $item | Select-Object *
        $isUpdate = -not [string]::IsNullOrWhiteSpace($item.AccountID)
        $operationType = if ($isUpdate) { "Update" } else { "Create" }
        $displayName = if ($item.Name) { $item.Name } elseif ($item.UserName -and $item.Address) { "$($item.UserName)@$($item.Address)" } else { "Row $current" }

        Write-Progress -Activity "Processing Accounts" -Status "[$operationType] $displayName" -PercentComplete (($current / $total) * 100)
        Write-Host "[$current/$total] [$operationType] $displayName ... " -NoNewline

        try {
            if ($isUpdate) {
                # ========== UPDATE MODE ==========
                $patchOps = @()
                
                # SafeName cannot be changed via update - warn and ignore
                if (-not [string]::IsNullOrWhiteSpace($item.SafeName)) {
                    Write-Log "Row $current : SafeName='$($item.SafeName)' ignored for update (safe cannot be changed)" "WARN"
                }

                # Core fields (only if non-empty)
                if (-not [string]::IsNullOrWhiteSpace($item.Name)) {
                    $patchOps += @{ op = "replace"; path = "/name"; value = $item.Name }
                }
                if (-not [string]::IsNullOrWhiteSpace($item.Address)) {
                    $patchOps += @{ op = "replace"; path = "/address"; value = $item.Address }
                }
                if (-not [string]::IsNullOrWhiteSpace($item.UserName)) {
                    $patchOps += @{ op = "replace"; path = "/userName"; value = $item.UserName }
                }
                if (-not [string]::IsNullOrWhiteSpace($item.PlatformId)) {
                    $patchOps += @{ op = "replace"; path = "/platformId"; value = $item.PlatformId }
                }
                if (-not [string]::IsNullOrWhiteSpace($item.Password)) {
                    $patchOps += @{ op = "replace"; path = "/secret"; value = $item.Password }
                }

                # Platform Account Properties (Prop_*)
                foreach ($prop in $item.PSObject.Properties) {
                    if ($prop.Name -like "Prop_*" -and -not [string]::IsNullOrWhiteSpace($prop.Value)) {
                        $propName = $prop.Name.Substring(5)  # Remove "Prop_" prefix
                        $patchOps += @{ op = "replace"; path = "/platformAccountProperties/$propName"; value = $prop.Value }
                    }
                }

                # Secret Management (SM_*)
                if (-not [string]::IsNullOrWhiteSpace($item.SM_AutomaticManagementEnabled)) {
                    $boolVal = $item.SM_AutomaticManagementEnabled -match '^(true|1|yes)$'
                    $patchOps += @{ op = "replace"; path = "/secretManagement/automaticManagementEnabled"; value = $boolVal }
                }
                if (-not [string]::IsNullOrWhiteSpace($item.SM_ManualManagementReason)) {
                    $patchOps += @{ op = "replace"; path = "/secretManagement/manualManagementReason"; value = $item.SM_ManualManagementReason }
                }

                # Remote Machine Access (RMA_*)
                if (-not [string]::IsNullOrWhiteSpace($item.RMA_RemoteMachines)) {
                    $patchOps += @{ op = "replace"; path = "/remoteMachinesAccess/remoteMachines"; value = $item.RMA_RemoteMachines }
                }
                if (-not [string]::IsNullOrWhiteSpace($item.RMA_AccessRestrictedToRemoteMachines)) {
                    $boolVal = $item.RMA_AccessRestrictedToRemoteMachines -match '^(true|1|yes)$'
                    $patchOps += @{ op = "replace"; path = "/remoteMachinesAccess/accessRestrictedToRemoteMachines"; value = $boolVal }
                }

                if ($patchOps.Count -eq 0) {
                    Write-Host "Skipped (no fields to update)" -ForegroundColor Yellow
                    $resObj | Add-Member -MemberType NoteProperty -Name "Status" -Value "Skipped" -Force
                    $resObj | Add-Member -MemberType NoteProperty -Name "Message" -Value "No non-empty fields to update" -Force
                    $results += $resObj
                    continue
                }

                # Call PATCH API - Body must be a JSON array per CyberArk API spec
                # Build JSON array manually: serialize each op individually, wrap in [...]
                $jsonParts = [System.Collections.Generic.List[string]]::new()
                foreach ($op in $patchOps) {
                    $jsonParts.Add((ConvertTo-Json $op -Depth 10 -Compress))
                }
                $patchBody = '[' + ($jsonParts -join ',') + ']'

                Write-Host "" # newline after "..."
                Write-Host "    Body: $patchBody" -ForegroundColor DarkGray
                Write-Log "PATCH body: $patchBody" "DEBUG"

                # Call PATCH API (body is pre-serialized as JSON array string)
                $result = Invoke-CACAPIRequest -Method PATCH -Endpoint "/API/Accounts/$($item.AccountID)" -Body $patchBody
                Write-Host "Success" -ForegroundColor Green
                
                $resObj | Add-Member -MemberType NoteProperty -Name "Status" -Value "Updated" -Force
                $resObj | Add-Member -MemberType NoteProperty -Name "Message" -Value "Updated $($patchOps.Count) field(s)" -Force
                $successCount++
            }
            else {
                # ========== CREATE MODE ==========
                # Validate required fields
                $missingFields = @()
                if ([string]::IsNullOrWhiteSpace($item.SafeName)) { $missingFields += "SafeName" }
                if ([string]::IsNullOrWhiteSpace($item.PlatformId)) { $missingFields += "PlatformId" }
                if ([string]::IsNullOrWhiteSpace($item.Address)) { $missingFields += "Address" }
                if ([string]::IsNullOrWhiteSpace($item.UserName)) { $missingFields += "UserName" }

                if ($missingFields.Count -gt 0) {
                    Write-Host "Skipped (Missing: $($missingFields -join ', '))" -ForegroundColor Yellow
                    $resObj | Add-Member -MemberType NoteProperty -Name "Status" -Value "Skipped" -Force
                    $resObj | Add-Member -MemberType NoteProperty -Name "Message" -Value "Missing: $($missingFields -join ', ')" -Force
                    $resObj | Add-Member -MemberType NoteProperty -Name "AccountID" -Value "" -Force
                    $results += $resObj
                    $failCount++
                    continue
                }

                # Build account body
                $accountBody = @{
                    safeName   = $item.SafeName
                    platformId = $item.PlatformId
                    address    = $item.Address
                    userName   = $item.UserName
                }
                if (-not [string]::IsNullOrWhiteSpace($item.Name)) {
                    $accountBody["name"] = $item.Name
                }

                if (-not [string]::IsNullOrWhiteSpace($item.Password)) {
                    $accountBody["secret"] = $item.Password
                }

                # Platform Account Properties (Prop_*)
                $platformProps = @{}
                foreach ($prop in $item.PSObject.Properties) {
                    if ($prop.Name -like "Prop_*" -and -not [string]::IsNullOrWhiteSpace($prop.Value)) {
                        $propName = $prop.Name.Substring(5)
                        $platformProps[$propName] = $prop.Value
                    }
                }
                if ($platformProps.Count -gt 0) {
                    $accountBody["platformAccountProperties"] = $platformProps
                }

                # Secret Management (SM_*)
                $secretMgmt = @{}
                if (-not [string]::IsNullOrWhiteSpace($item.SM_AutomaticManagementEnabled)) {
                    $secretMgmt["automaticManagementEnabled"] = $item.SM_AutomaticManagementEnabled -match '^(true|1|yes)$'
                }
                if (-not [string]::IsNullOrWhiteSpace($item.SM_ManualManagementReason)) {
                    $secretMgmt["manualManagementReason"] = $item.SM_ManualManagementReason
                }
                if ($secretMgmt.Count -gt 0) {
                    $accountBody["secretManagement"] = $secretMgmt
                }

                # Remote Machine Access (RMA_*)
                $rma = @{}
                if (-not [string]::IsNullOrWhiteSpace($item.RMA_RemoteMachines)) {
                    $rma["remoteMachines"] = $item.RMA_RemoteMachines
                }
                if (-not [string]::IsNullOrWhiteSpace($item.RMA_AccessRestrictedToRemoteMachines)) {
                    $rma["accessRestrictedToRemoteMachines"] = $item.RMA_AccessRestrictedToRemoteMachines -match '^(true|1|yes)$'
                }
                if ($rma.Count -gt 0) {
                    $accountBody["remoteMachinesAccess"] = $rma
                }

                # Call POST API
                $result = Invoke-CACAPIRequest -Method POST -Endpoint "/API/Accounts" -Body $accountBody
                Write-Host "Success (ID: $($result.id))" -ForegroundColor Green
                
                $resObj | Add-Member -MemberType NoteProperty -Name "Status" -Value "Created" -Force
                $resObj | Add-Member -MemberType NoteProperty -Name "Message" -Value "Account created" -Force
                $resObj | Add-Member -MemberType NoteProperty -Name "AccountID" -Value $result.id -Force
                $successCount++
            }
        }
        catch {
            $errMsg = $_.Exception.Message
            Write-Host "Failed ($errMsg)" -ForegroundColor Red
            
            $resObj | Add-Member -MemberType NoteProperty -Name "Status" -Value "Failed" -Force
            $resObj | Add-Member -MemberType NoteProperty -Name "Message" -Value $errMsg -Force
            if (-not $isUpdate) {
                $resObj | Add-Member -MemberType NoteProperty -Name "AccountID" -Value "" -Force
            }
            
            Write-Log "Failed [$operationType] $displayName : $errMsg" "ERROR"
            $failCount++
        }

        $results += $resObj
    }

    Write-Progress -Activity "Processing Accounts" -Completed

    # Export results
    $results | Export-Csv -Path $OutputCsvPath -NoTypeInformation -Force -Encoding UTF8

    # Summary
    Write-Host ""
    Write-Host "===== Summary =====" -ForegroundColor Cyan
    Write-Host "  Total:     $total"
    Write-Host "  Success:   $successCount" -ForegroundColor Green
    Write-Host "  Failed:    $failCount" -ForegroundColor $(if ($failCount -gt 0) { "Red" } else { "White" })
    Write-Host ""
    Write-Host "Results: $OutputCsvPath" -ForegroundColor Green

    Write-Log "Batch Account Processing Complete. Success: $successCount, Failed: $failCount" "INFO"
}

# ============================================================
# 11b. Generate Account Onboarding CSV Template
# ============================================================
function New-CACAccountOnboardingTemplate {
    <#
    .SYNOPSIS
        Generates a CSV template for batch account onboarding/update.
    #>
    $outputDir = Get-CACOutputDir
    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $templatePath = "$outputDir/AccountOnboarding_Template_$timestamp.csv"

    $template = @(
        # Row 1: Remarks / Instructions (delete this row before processing)
        [PSCustomObject]@{
            AccountID                            = "REMARKS: Leave EMPTY to CREATE a new account. Provide an existing Account ID to UPDATE."
            SafeName                             = "REMARKS: Required for CREATE. Ignored for UPDATE (safe cannot be changed)."
            PlatformId                           = "REMARKS: Required for CREATE. Optional for UPDATE (updates platform if provided)."
            Address                              = "REMARKS: Required for CREATE. Optional for UPDATE (updates address if provided)."
            UserName                             = "REMARKS: Required for CREATE. Optional for UPDATE (updates username if provided)."
            Name                                 = "REMARKS: Optional display name. Auto-generated as UserName@Address if left empty on CREATE."
            Password                             = "REMARKS: Optional. Sets the account secret/password."
            Prop_LogonDomain                     = "REMARKS: Platform property - Logon domain. Use Prop_ prefix for any platform-specific property."
            Prop_Port                            = "REMARKS: Platform property - Port number. Leave empty if not applicable."
            Prop_Database                        = "REMARKS: Platform property - Database name. Leave empty if not applicable."
            SM_AutomaticManagementEnabled        = "REMARKS: true/false - Enable or disable automatic password management by CPM."
            SM_ManualManagementReason            = "REMARKS: Required when SM_AutomaticManagementEnabled is false. Reason for manual management."
            RMA_RemoteMachines                   = "REMARKS: Semicolon-separated list of remote machines (e.g. host1;host2)."
            RMA_AccessRestrictedToRemoteMachines = "REMARKS: true/false - Restrict access to the listed remote machines only."
        }
        # Row 2: Sample data for CREATE (new account)
        [PSCustomObject]@{
            AccountID                            = ""
            SafeName                             = "MySafe"
            PlatformId                           = "WinServerLocal"
            Address                              = "server01.domain.com"
            UserName                             = "admin"
            Name                                 = "admin@server01"
            Password                             = "MySecretPassword"
            Prop_LogonDomain                     = "DOMAIN"
            Prop_Port                            = ""
            Prop_Database                        = ""
            SM_AutomaticManagementEnabled        = "true"
            SM_ManualManagementReason            = ""
            RMA_RemoteMachines                   = "host1;host2"
            RMA_AccessRestrictedToRemoteMachines = "false"
        }
        # Row 3: Sample data for UPDATE (existing account)
        [PSCustomObject]@{
            AccountID                            = "123_45"
            SafeName                             = ""
            PlatformId                           = "WinDomain"
            Address                              = "newserver.domain.com"
            UserName                             = ""
            Name                                 = ""
            Password                             = ""
            Prop_LogonDomain                     = "NEWDOMAIN"
            Prop_Port                            = ""
            Prop_Database                        = ""
            SM_AutomaticManagementEnabled        = ""
            SM_ManualManagementReason            = ""
            RMA_RemoteMachines                   = ""
            RMA_AccessRestrictedToRemoteMachines = ""
        }
    )

    $template | Export-Csv -Path $templatePath -NoTypeInformation -Encoding UTF8

    Write-Host ""
    Write-Host "Template created: $templatePath" -ForegroundColor Green
    Write-Host ""
    Write-Host "Column Guide:" -ForegroundColor Yellow
    Write-Host "  AccountID           : Leave empty to CREATE new account, or provide existing ID to UPDATE" -ForegroundColor White
    Write-Host "  SafeName            : Target safe name (Required for CREATE | Ignored for UPDATE - safe cannot be changed)" -ForegroundColor White
    Write-Host "  PlatformId          : Platform ID e.g. WinServerLocal (Required for CREATE | Optional for UPDATE)" -ForegroundColor White
    Write-Host "  Address             : Target machine address (Required for CREATE | Optional for UPDATE)" -ForegroundColor White
    Write-Host "  UserName            : Account username (Required for CREATE | Optional for UPDATE)" -ForegroundColor White
    Write-Host "  Name                : Display name - auto-generated if empty (Optional)" -ForegroundColor White
    Write-Host "  Password            : Account secret/password (Optional)" -ForegroundColor White
    Write-Host "  Prop_*              : Platform-specific properties (Prop_LogonDomain, Prop_Port, Prop_Database, etc.)" -ForegroundColor White
    Write-Host "  SM_*                : Secret management (SM_AutomaticManagementEnabled, SM_ManualManagementReason)" -ForegroundColor White
    Write-Host "  RMA_*               : Remote machine access (RMA_RemoteMachines, RMA_AccessRestrictedToRemoteMachines)" -ForegroundColor White
    Write-Host ""
    Write-Host "NOTE: Row 1 in the template contains REMARKS/instructions. Delete it before processing." -ForegroundColor Magenta
    Write-Host "      Row 2 is a sample CREATE entry. Row 3 is a sample UPDATE entry." -ForegroundColor Magenta
    Write-Host ""

    return $templatePath
}

# ============================================================
# 12. Retrieve Account Password (by ID)
# ============================================================
function Get-CACAccountPassword {
    <#
    .SYNOPSIS
        Retrieves the secret/password for a single Account ID with confirmation.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AccountID
    )

    Write-Log "Started Get-CACAccountPassword()" "DEBUG"

    if ([string]::IsNullOrWhiteSpace($AccountID)) {
        $AccountID = Read-Host "Enter Account ID"
    }
    if ([string]::IsNullOrWhiteSpace($AccountID)) {
        Write-Host "Account ID cannot be empty." -ForegroundColor Yellow
        return
    }

    try {
        $account = Invoke-CACAPIRequest -Method GET -Endpoint "/api/Accounts/$AccountID"
        Write-Host ""
        Write-Host "Account: $($account.userName) @ $($account.address) (Safe: $($account.safeName))" -ForegroundColor Cyan

        $confirm = Read-Host "Retrieve password for this account? (Y/N)"
        if ($confirm -notmatch '^[Yy]$') {
            Write-Host "Cancelled." -ForegroundColor Yellow
            return
        }

        $reason = Read-Host "Reason (optional, press Enter to skip)"
        $body = if ([string]::IsNullOrWhiteSpace($reason)) { @{} } else { @{ reason = $reason.Trim() } }

        $secret = Invoke-CACAPIRequest -Method POST -Endpoint "/api/Accounts/$AccountID/Password/Retrieve" -Body $body
        Write-Host ""
        Write-Host "===== Retrieved Secret =====" -ForegroundColor Green
        Write-Host "  Account ID : $AccountID"
        Write-Host "  Username   : $($account.userName)"
        Write-Host "  Secret     : $secret" -ForegroundColor Yellow
        Write-Host "============================" -ForegroundColor Green
        Write-Log "Retrieved password for Account ID: $AccountID" "INFO"
    }
    catch {
        Write-Log "Failed to retrieve password for $AccountID : $($_.Exception.Message)" "ERROR"
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ============================================================
# 13. Update Account Properties / Toggle CPM (PATCH)
# ============================================================
function Update-CACAccountProperties {
    <#
    .SYNOPSIS
        Updates properties on an existing account via PATCH /API/Accounts/{id}.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AccountID
    )

    Write-Log "Started Update-CACAccountProperties()" "DEBUG"

    if ([string]::IsNullOrWhiteSpace($AccountID)) {
        $AccountID = Read-Host "Enter Account ID to update"
    }
    if ([string]::IsNullOrWhiteSpace($AccountID)) {
        Write-Host "Account ID cannot be empty." -ForegroundColor Yellow
        return
    }

    try {
        $account = Invoke-CACAPIRequest -Method GET -Endpoint "/API/Accounts/$AccountID"
        $autoMgmt = if ($account.secretManagement) { $account.secretManagement.automaticManagementEnabled } else { $null }

        Write-Host ""
        Write-Host "===== Current Account ($AccountID) =====" -ForegroundColor Cyan
        Write-Host "  Name     : $($account.name)"
        Write-Host "  Safe     : $($account.safeName)"
        Write-Host "  Address  : $($account.address)"
        Write-Host "  UserName : $($account.userName)"
        Write-Host "  Auto CPM : $autoMgmt"
        Write-Host ""
        Write-Host "What would you like to update?" -ForegroundColor Yellow
        Write-Host "1. Address"
        Write-Host "2. UserName"
        Write-Host "3. Account Name"
        Write-Host "4. Automatic CPM Management (Enable/Disable)"
        Write-Host "0. Cancel"

        $choice = (Read-Host "Select option").Trim()
        $patchOps = @()

        switch ($choice) {
            '1' {
                $val = Read-Host "Enter new Address"
                if ([string]::IsNullOrWhiteSpace($val)) { return }
                $patchOps += @{ op = "replace"; path = "/address"; value = $val.Trim() }
            }
            '2' {
                $val = Read-Host "Enter new UserName"
                if ([string]::IsNullOrWhiteSpace($val)) { return }
                $patchOps += @{ op = "replace"; path = "/userName"; value = $val.Trim() }
            }
            '3' {
                $val = Read-Host "Enter new Account Name"
                if ([string]::IsNullOrWhiteSpace($val)) { return }
                $patchOps += @{ op = "replace"; path = "/name"; value = $val.Trim() }
            }
            '4' {
                $toggle = (Read-Host "Enable Automatic CPM Management? (Y/N)").Trim()
                $enabled = ($toggle -match '^[Yy]$')
                $patchOps += @{ op = "replace"; path = "/secretManagement/automaticManagementEnabled"; value = $enabled }
            }
            default {
                Write-Host "Cancelled." -ForegroundColor Yellow
                return
            }
        }

        $updated = Invoke-CACAPIRequest -Method PATCH -Endpoint "/API/Accounts/$AccountID" -Body $patchOps
        Write-Host "Account '$AccountID' updated successfully." -ForegroundColor Green
        Write-Log "Updated account $AccountID" "SUCCESS"
        return $updated
    }
    catch {
        Write-Log "Failed to update account $AccountID : $($_.Exception.Message)" "ERROR"
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ============================================================
# EXPORT ALL FUNCTIONS
# ============================================================
Export-ModuleMember -Function `
    Get-CACAccounts, `
    Get-CACAccountById, `
    Get-CACAccountActivity, `
    Invoke-CACAccountReconcile, `
    Invoke-CACAccountChange, `
    Invoke-CACAccountVerify, `
    New-CACAccount, `
    Remove-CACAccount, `
    Invoke-CACBatchAccountDeletion, `
    Invoke-CACPSMConnect, `
    Invoke-CACBatchAccountOnboarding, `
    New-CACAccountOnboardingTemplate, `
    Get-CACAccountPassword, `
    Update-CACAccountProperties

