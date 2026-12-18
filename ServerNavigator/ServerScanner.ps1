# ============================================================================
# ServerScanner.ps1 - Services, Scheduled Tasks & Patch/KB Scanner
# ============================================================================

function Get-ServerHostInfo {
    param($Server)
    if ($null -eq $Server) { return $null }
    if ($Server.SharePath -like "\\*") {
        $hostName = $Server.SharePath.TrimStart('\').Split('\')[0]
        return [PSCustomObject]@{
            DisplayName = $Server.Name
            HostName    = $hostName
            IsLocal     = $false
        }
    }
    return [PSCustomObject]@{
        DisplayName = $Server.Name
        HostName    = $env:COMPUTERNAME
        IsLocal     = $true
    }
}

function Get-ListedServerObjects {
    $result = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $script:lstServers -or $script:lstServers.Items.Count -eq 0) {
        return $result
    }

    foreach ($itemText in $script:lstServers.Items) {
        $srvName = ($itemText -split '  ')[0].Trim()
        $match = $script:Servers | Where-Object {
            $_.Name -eq $srvName -and $_.Environment -eq $script:ActiveEnv
        } | Select-Object -First 1
        if ($match) {
            $result.Add($match)
        }
    }
    return $result
}

function ConvertTo-PlainHashtable {
    param($InputObject)
    $ht = @{}
    if ($null -eq $InputObject) { return $ht }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($k in $InputObject.Keys) {
            $ht[$k] = $InputObject[$k]
        }
        return $ht
    }
    if ($InputObject -is [PSCustomObject]) {
        foreach ($p in $InputObject.PSObject.Properties) {
            $ht[$p.Name] = $p.Value
        }
    }
    return $ht
}

function Get-MonitoredConfig {
    param([string]$Environment)

    $services = @()
    $tasks = @()

    if ($script:SavedUsers -and $script:SavedUsers.ContainsKey("Monitoring")) {
        $monitoring = ConvertTo-PlainHashtable $script:SavedUsers["Monitoring"]
        if ($monitoring.ContainsKey($Environment)) {
            $envCfg = ConvertTo-PlainHashtable $monitoring[$Environment]
            if ($envCfg.ContainsKey("Services") -and $null -ne $envCfg["Services"]) {
                $services = @($envCfg["Services"] | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            }
            if ($envCfg.ContainsKey("Tasks") -and $null -ne $envCfg["Tasks"]) {
                $tasks = @($envCfg["Tasks"] | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            }
        }
    }

    return [PSCustomObject]@{
        Services = $services
        Tasks    = $tasks
    }
}

function Save-MonitoredConfig {
    param(
        [string]$Environment,
        [string[]]$Services = $null,
        [string[]]$Tasks = $null
    )

    if (-not $script:SavedUsers) { $script:SavedUsers = @{} }

    $monitoring = @{}
    if ($script:SavedUsers.ContainsKey("Monitoring")) {
        $rawMon = ConvertTo-PlainHashtable $script:SavedUsers["Monitoring"]
        foreach ($envKey in $rawMon.Keys) {
            $envHt = ConvertTo-PlainHashtable $rawMon[$envKey]
            $monitoring[$envKey] = @{
                Services = if ($envHt.ContainsKey("Services") -and $null -ne $envHt["Services"]) { @($envHt["Services"]) } else { @() }
                Tasks    = if ($envHt.ContainsKey("Tasks") -and $null -ne $envHt["Tasks"]) { @($envHt["Tasks"]) } else { @() }
            }
        }
    }

    $existing = if ($monitoring.ContainsKey($Environment)) { $monitoring[$Environment] } else { @{ Services = @(); Tasks = @() } }

    $monitoring[$Environment] = @{
        Services = if ($PSBoundParameters.ContainsKey("Services")) { @($Services | Select-Object -Unique | Sort-Object) } else { @($existing.Services) }
        Tasks    = if ($PSBoundParameters.ContainsKey("Tasks")) { @($Tasks | Select-Object -Unique | Sort-Object) } else { @($existing.Tasks) }
    }

    $script:SavedUsers["Monitoring"] = $monitoring
    Save-Servers $script:Servers
}

function Invoke-ServerScan {
    param(
        [array]$TargetServers,
        [scriptblock]$ScriptBlock,
        [object[]]$ArgumentList = @(),
        [System.Windows.Forms.Label]$StatusLabel = $null
    )

    $cred = $script:Credentials[$script:ActiveEnv]
    $rawResults = [System.Collections.Generic.List[object]]::new()
    $errorRows = [System.Collections.Generic.List[object]]::new()

    $localTargets = @()
    $remoteMap = @{} # HostName (lower) -> DisplayName

    foreach ($srv in $TargetServers) {
        $info = Get-ServerHostInfo -Server $srv
        if ($null -eq $info) { continue }
        if ($info.IsLocal) {
            $localTargets += $info
        }
        else {
            $key = $info.HostName.ToLowerInvariant()
            if (-not $remoteMap.ContainsKey($key)) {
                $remoteMap[$key] = $info
            }
        }
    }

    # 1. Local execution
    if ($localTargets.Count -gt 0) {
        if ($StatusLabel) {
            $StatusLabel.Text = "Scanning local machine..."
            [System.Windows.Forms.Application]::DoEvents()
        }
        try {
            $localOut = & $ScriptBlock @ArgumentList
            foreach ($item in $localOut) {
                $item | Add-Member -MemberType NoteProperty -Name "_ServerName" -Value $localTargets[0].DisplayName -Force
                $rawResults.Add($item)
            }
        }
        catch {
            $errorRows.Add([PSCustomObject]@{
                Server  = $localTargets[0].DisplayName
                Message = "Local scan failed: $($_.Exception.Message)"
            })
        }
    }

    # 2. Remote execution: Test-WSMan per host, then parallel Invoke-Command
    $reachableHosts = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $remoteMap.Keys) {
        $info = $remoteMap[$key]
        if ($StatusLabel) {
            $StatusLabel.Text = "Testing WinRM on $($info.HostName)..."
            [System.Windows.Forms.Application]::DoEvents()
        }
        try {
            Test-WSMan -ComputerName $info.HostName -ErrorAction Stop | Out-Null
            $reachableHosts.Add($info.HostName)
        }
        catch {
            $errorRows.Add([PSCustomObject]@{
                Server  = $info.DisplayName
                Message = "WinRM unreachable ($($info.HostName)): $($_.Exception.Message)"
            })
        }
    }

    if ($reachableHosts.Count -gt 0) {
        if ($StatusLabel) {
            $StatusLabel.Text = "Running Invoke-Command on $($reachableHosts.Count) server(s)..."
            [System.Windows.Forms.Application]::DoEvents()
        }
        $remoteErrors = $null
        try {
            $icParams = @{
                ComputerName  = $reachableHosts.ToArray()
                ScriptBlock   = $ScriptBlock
                ArgumentList  = $ArgumentList
                ErrorAction   = "Continue"
                ErrorVariable = "remoteErrors"
            }
            if ($null -ne $cred) {
                $icParams["Credential"] = $cred
            }

            $remoteOut = Invoke-Command @icParams
            foreach ($item in $remoteOut) {
                $psComp = if ($item.PSComputerName) { $item.PSComputerName.ToLowerInvariant() } else { "" }
                $dispName = if ($psComp -and $remoteMap.ContainsKey($psComp)) { $remoteMap[$psComp].DisplayName } else { $item.PSComputerName }
                $item | Add-Member -MemberType NoteProperty -Name "_ServerName" -Value $dispName -Force
                $rawResults.Add($item)
            }
        }
        catch {
            $errorRows.Add([PSCustomObject]@{
                Server  = ($reachableHosts -join ", ")
                Message = "Invoke-Command error: $($_.Exception.Message)"
            })
        }

        if ($remoteErrors) {
            foreach ($err in $remoteErrors) {
                $targetObj = if ($err.TargetObject) { [string]$err.TargetObject } else { "Remote" }
                $key = $targetObj.ToLowerInvariant()
                $dispName = if ($remoteMap.ContainsKey($key)) { $remoteMap[$key].DisplayName } else { $targetObj }
                $errorRows.Add([PSCustomObject]@{
                    Server  = $dispName
                    Message = $err.Exception.Message
                })
            }
        }
    }

    return [PSCustomObject]@{
        Results = $rawResults
        Errors  = $errorRows
    }
}

function Export-GridDataToCsv {
    param(
        [array]$Rows,
        [string]$DefaultFileName
    )

    if ($null -eq $Rows -or $Rows.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("There is no data to export.", "Export CSV", "OK", "Information")
        return
    }

    $sfd = New-Object System.Windows.Forms.SaveFileDialog
    $sfd.Filter = "CSV Files (*.csv)|*.csv|All Files (*.*)|*.*"
    $sfd.FileName = $DefaultFileName
    $sfd.DefaultExt = "csv"

    if ($sfd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        try {
            $Rows | Export-Csv -Path $sfd.FileName -NoTypeInformation -Encoding UTF8
            [System.Windows.Forms.MessageBox]::Show("Exported $($Rows.Count) row(s) to:`n$($sfd.FileName)", "Export Complete", "OK", "Information")
        }
        catch {
            [System.Windows.Forms.MessageBox]::Show("Failed to export CSV:`n$($_.Exception.Message)", "Export Error", "OK", "Error")
        }
    }
}

function Show-ServicesTasksDialog {
    param(
        [ValidateSet("Service", "Task")]
        [string]$Mode = "Service"
    )

    if (-not (Ensure-Credentials)) { return }

    $isService = ($Mode -eq "Service")
    $modeLabel = if ($isService) { "Services" } else { "Scheduled Tasks" }

    $selectedServer = $null
    if ($script:lstServers.SelectedItem) {
        $srvName = ($script:lstServers.SelectedItem -split '  ')[0].Trim()
        $selectedServer = $script:Servers | Where-Object {
            $_.Name -eq $srvName -and $_.Environment -eq $script:ActiveEnv
        } | Select-Object -First 1
    }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "$modeLabel Scanner [$($script:ActiveEnv)]"
    $dlg.Size = New-Object System.Drawing.Size(1040, 640)
    $dlg.StartPosition = "CenterParent"
    $dlg.MinimumSize = New-Object System.Drawing.Size(860, 480)
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(250, 250, 252)
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

    # Top Controls
    $lblScope = New-Object System.Windows.Forms.Label
    $lblScope.Text = "Scope:"
    $lblScope.Location = New-Object System.Drawing.Point(15, 16)
    $lblScope.Size = New-Object System.Drawing.Size(48, 22)
    $dlg.Controls.Add($lblScope)

    $cmbScope = New-Object System.Windows.Forms.ComboBox
    $cmbScope.DropDownStyle = "DropDownList"
    $cmbScope.Location = New-Object System.Drawing.Point(65, 13)
    $cmbScope.Size = New-Object System.Drawing.Size(190, 24)
    [void]$cmbScope.Items.Add("Selected Server")
    [void]$cmbScope.Items.Add("All Listed Servers")
    $cmbScope.SelectedIndex = if ($selectedServer) { 0 } else { 1 }
    $dlg.Controls.Add($cmbScope)

    $lblFilter = New-Object System.Windows.Forms.Label
    $lblFilter.Text = "Filter:"
    $lblFilter.Location = New-Object System.Drawing.Point(275, 16)
    $lblFilter.Size = New-Object System.Drawing.Size(42, 22)
    $dlg.Controls.Add($lblFilter)

    $txtFilter = New-Object System.Windows.Forms.TextBox
    $txtFilter.Location = New-Object System.Drawing.Point(320, 13)
    $txtFilter.Size = New-Object System.Drawing.Size(260, 24)
    $dlg.Controls.Add($txtFilter)

    $btnScan = New-Object System.Windows.Forms.Button
    $btnScan.Text = "Scan (Configured)"
    $btnScan.Location = New-Object System.Drawing.Point(600, 11)
    $btnScan.Size = New-Object System.Drawing.Size(140, 28)
    $btnScan.BackColor = [System.Drawing.Color]::FromArgb(25, 118, 210)
    $btnScan.ForeColor = [System.Drawing.Color]::White
    $btnScan.FlatStyle = "Flat"
    $btnScan.Cursor = "Hand"
    $dlg.Controls.Add($btnScan)

    $btnFullScan = New-Object System.Windows.Forms.Button
    $btnFullScan.Text = "Full Scan (All)"
    $btnFullScan.Location = New-Object System.Drawing.Point(750, 11)
    $btnFullScan.Size = New-Object System.Drawing.Size(125, 28)
    $btnFullScan.FlatStyle = "Flat"
    $btnFullScan.Cursor = "Hand"
    $dlg.Controls.Add($btnFullScan)

    # DataGridView
    $dgv = New-Object System.Windows.Forms.DataGridView
    $dgv.Location = New-Object System.Drawing.Point(15, 50)
    $dgv.Size = New-Object System.Drawing.Size(995, 485)
    $dgv.Anchor = "Top,Bottom,Left,Right"
    $dgv.AllowUserToAddRows = $false
    $dgv.AllowUserToDeleteRows = $false
    $dgv.RowHeadersVisible = $false
    $dgv.SelectionMode = "FullRowSelect"
    $dgv.AutoSizeColumnsMode = "Fill"
    $dgv.BackgroundColor = [System.Drawing.Color]::White
    $dgv.BorderStyle = "FixedSingle"

    $colChk = New-Object System.Windows.Forms.DataGridViewCheckBoxColumn
    $colChk.Name = "Selected"
    $colChk.HeaderText = "Select"
    $colChk.FillWeight = 35
    $colChk.ReadOnly = $false
    [void]$dgv.Columns.Add($colChk)

    $colDefs = if ($isService) {
        @(
            @{ Name = "Server"; Header = "Server"; Weight = 85 },
            @{ Name = "Name"; Header = "Service Name"; Weight = 150 },
            @{ Name = "Detail"; Header = "Display Name"; Weight = 210 },
            @{ Name = "Status"; Header = "Status"; Weight = 75 },
            @{ Name = "StartOrLastRun"; Header = "Start Type"; Weight = 85 }
        )
    }
    else {
        @(
            @{ Name = "Server"; Header = "Server"; Weight = 80 },
            @{ Name = "Name"; Header = "Task Name"; Weight = 150 },
            @{ Name = "Detail"; Header = "Task Path"; Weight = 180 },
            @{ Name = "Status"; Header = "State"; Weight = 70 },
            @{ Name = "StartOrLastRun"; Header = "Last Run"; Weight = 110 },
            @{ Name = "NextRun"; Header = "Next Run"; Weight = 110 },
            @{ Name = "LastResult"; Header = "Last Result"; Weight = 75 }
        )
    }
    foreach ($cd in $colDefs) {
        $c = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $c.Name = $cd.Name
        $c.HeaderText = $cd.Header
        $c.FillWeight = $cd.Weight
        $c.ReadOnly = $true
        [void]$dgv.Columns.Add($c)
    }
    $dlg.Controls.Add($dgv)

    # Bottom Controls
    $lblStatus = New-Object System.Windows.Forms.Label
    $lblStatus.Text = "Ready."
    $lblStatus.Location = New-Object System.Drawing.Point(15, 552)
    $lblStatus.Size = New-Object System.Drawing.Size(550, 24)
    $lblStatus.Anchor = "Bottom,Left"
    $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(80, 80, 80)
    $dlg.Controls.Add($lblStatus)

    $btnSaveConfig = New-Object System.Windows.Forms.Button
    $btnSaveConfig.Text = "Save Selected to Config"
    $btnSaveConfig.Location = New-Object System.Drawing.Point(665, 547)
    $btnSaveConfig.Size = New-Object System.Drawing.Size(175, 32)
    $btnSaveConfig.Anchor = "Bottom,Right"
    $btnSaveConfig.BackColor = [System.Drawing.Color]::FromArgb(46, 125, 50)
    $btnSaveConfig.ForeColor = [System.Drawing.Color]::White
    $btnSaveConfig.FlatStyle = "Flat"
    $btnSaveConfig.Cursor = "Hand"
    $dlg.Controls.Add($btnSaveConfig)

    $btnExport = New-Object System.Windows.Forms.Button
    $btnExport.Text = "Export CSV"
    $btnExport.Location = New-Object System.Drawing.Point(850, 547)
    $btnExport.Size = New-Object System.Drawing.Size(160, 32)
    $btnExport.Anchor = "Bottom,Right"
    $btnExport.FlatStyle = "Flat"
    $btnExport.Cursor = "Hand"
    $dlg.Controls.Add($btnExport)

    # State
    $script:ScanAllRows = [System.Collections.Generic.List[object]]::new()

    $syncCheckStatesFromGrid = {
        for ($i = 0; $i -lt $dgv.Rows.Count; $i++) {
            $rowObj = $dgv.Rows[$i].Tag
            if ($null -ne $rowObj) {
                $rowObj.Selected = [bool]$dgv.Rows[$i].Cells["Selected"].Value
            }
        }
    }

    $refreshGrid = {
        & $syncCheckStatesFromGrid
        $dgv.Rows.Clear()
        $searchText = $txtFilter.Text.Trim()

        $shown = 0
        foreach ($r in $script:ScanAllRows) {
            if ($searchText) {
                $haystack = "$($r.Server) $($r.Name) $($r.Detail) $($r.Status)"
                if ($haystack -notlike "*$searchText*") { continue }
            }
            $idx = if ($isService) {
                $dgv.Rows.Add($r.Selected, $r.Server, $r.Name, $r.Detail, $r.Status, $r.StartOrLastRun)
            }
            else {
                $dgv.Rows.Add($r.Selected, $r.Server, $r.Name, $r.Detail, $r.Status, $r.StartOrLastRun, $r.NextRun, $r.LastResult)
            }
            $dgv.Rows[$idx].Tag = $r
            $shown++
        }
        $lblStatus.Text = "Showing $shown of $($script:ScanAllRows.Count) item(s) [$($script:ActiveEnv)]."
    }

    $runScan = {
        param([bool]$ForceFull)

        $targets = @()
        if ($cmbScope.SelectedItem -eq "Selected Server") {
            if ($null -eq $selectedServer) {
                [System.Windows.Forms.MessageBox]::Show("No server is selected in the main list. Switch Scope to 'All Listed Servers' or select a server.", "No Selection", "OK", "Information")
                return
            }
            $targets = @($selectedServer)
        }
        else {
            $targets = @(Get-ListedServerObjects)
            if ($targets.Count -eq 0) {
                [System.Windows.Forms.MessageBox]::Show("No servers are listed in the current environment/filter.", "No Servers", "OK", "Information")
                return
            }
        }

        $cfg = Get-MonitoredConfig -Environment $script:ActiveEnv
        $savedList = if ($isService) { @($cfg.Services) } else { @($cfg.Tasks) }
        $useFilter = (-not $ForceFull) -and ($savedList.Count -gt 0)
        $filterItems = if ($useFilter) { $savedList } else { @() }

        $btnScan.Enabled = $false
        $btnFullScan.Enabled = $false
        $dlg.Cursor = [System.Windows.Forms.Cursors]::WaitCursor

        try {
            $sb = if ($isService) {
                {
                    param([string[]]$ItemFilter, [bool]$ApplyFilter)
                    $items = [System.Collections.Generic.List[object]]::new()
                    $set = $null
                    if ($ApplyFilter) {
                        $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                        foreach ($s in $ItemFilter) { [void]$set.Add($s) }
                    }
                    foreach ($svc in (Get-Service -ErrorAction SilentlyContinue)) {
                        if ($ApplyFilter -and (-not $set.Contains($svc.Name))) { continue }
                        $startType = try { [string]$svc.StartType } catch { "" }
                        $items.Add([PSCustomObject]@{
                            Name           = $svc.Name
                            Detail         = $svc.DisplayName
                            Status         = [string]$svc.Status
                            StartOrLastRun = $startType
                            NextRun        = ""
                            LastResult     = ""
                            IsError        = $false
                        })
                    }
                    return $items
                }
            }
            else {
                {
                    param([string[]]$ItemFilter, [bool]$ApplyFilter)
                    $items = [System.Collections.Generic.List[object]]::new()
                    $set = $null
                    if ($ApplyFilter) {
                        $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                        foreach ($t in $ItemFilter) { [void]$set.Add($t) }
                    }
                    if (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue) {
                        foreach ($t in (Get-ScheduledTask -ErrorAction SilentlyContinue)) {
                            $fullTaskKey = "$($t.TaskPath)$($t.TaskName)"
                            if ($ApplyFilter -and (-not $set.Contains($fullTaskKey)) -and (-not $set.Contains($t.TaskName))) { continue }

                            $info = $null
                            try { $info = Get-ScheduledTaskInfo -TaskName $t.TaskName -TaskPath $t.TaskPath -ErrorAction SilentlyContinue } catch {}
                            $lastRun = if ($info -and $info.LastRunTime -and $info.LastRunTime.Year -gt 1900) { $info.LastRunTime.ToString("yyyy-MM-dd HH:mm:ss") } else { "" }
                            $nextRun = if ($info -and $info.NextRunTime -and $info.NextRunTime.Year -gt 1900) { $info.NextRunTime.ToString("yyyy-MM-dd HH:mm:ss") } else { "" }
                            $lastRes = if ($info) { [string]$info.LastTaskResult } else { "" }

                            $items.Add([PSCustomObject]@{
                                Name           = $t.TaskName
                                Detail         = $t.TaskPath
                                Status         = [string]$t.State
                                StartOrLastRun = $lastRun
                                NextRun        = $nextRun
                                LastResult     = $lastRes
                                IsError        = $false
                            })
                        }
                    }
                    return $items
                }
            }

            $scanOut = Invoke-ServerScan -TargetServers $targets -ScriptBlock $sb -ArgumentList @($filterItems, $useFilter) -StatusLabel $lblStatus

            $savedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($x in $savedList) { [void]$savedSet.Add($x) }

            $script:ScanAllRows.Clear()
            foreach ($item in $scanOut.Results) {
                $isSelected = if ($isService) {
                    $savedSet.Contains($item.Name)
                }
                else {
                    $savedSet.Contains("$($item.Detail)$($item.Name)") -or $savedSet.Contains($item.Name)
                }

                $script:ScanAllRows.Add([PSCustomObject]@{
                    Selected       = $isSelected
                    Server         = $item._ServerName
                    Name           = $item.Name
                    Detail         = $item.Detail
                    Status         = $item.Status
                    StartOrLastRun = $item.StartOrLastRun
                    NextRun        = $item.NextRun
                    LastResult     = $item.LastResult
                    IsError        = $false
                })
            }

            foreach ($err in $scanOut.Errors) {
                $script:ScanAllRows.Add([PSCustomObject]@{
                    Selected       = $false
                    Server         = $err.Server
                    Name           = "Connection/Scan Error"
                    Detail         = $err.Message
                    Status         = "Failed"
                    StartOrLastRun = ""
                    NextRun        = ""
                    LastResult     = ""
                    IsError        = $true
                })
            }

            $dgv.Rows.Clear()
            & $refreshGrid
            $modeText = if ($useFilter) { "Filtered by $($script:ActiveEnv) config" } else { "Full Scan (all items)" }
            $lblStatus.Text = "$modeText - $($script:ScanAllRows.Count) item(s) across $($targets.Count) server(s)."
        }
        finally {
            $btnScan.Enabled = $true
            $btnFullScan.Enabled = $true
            $dlg.Cursor = [System.Windows.Forms.Cursors]::Default
        }
    }

    $btnScan.Add_Click({ & $runScan $false })
    $btnFullScan.Add_Click({ & $runScan $true })
    $txtFilter.Add_TextChanged({ & $refreshGrid })

    $btnSaveConfig.Add_Click({
        & $syncCheckStatesFromGrid
        $selectedItems = [System.Collections.Generic.List[string]]::new()

        foreach ($r in $script:ScanAllRows) {
            if (-not $r.Selected -or $r.IsError) { continue }
            if ($isService) {
                $selectedItems.Add($r.Name)
            }
            else {
                $selectedItems.Add("$($r.Detail)$($r.Name)")
            }
        }

        if ($isService) {
            Save-MonitoredConfig -Environment $script:ActiveEnv -Services $selectedItems.ToArray()
        }
        else {
            Save-MonitoredConfig -Environment $script:ActiveEnv -Tasks $selectedItems.ToArray()
        }
        [System.Windows.Forms.MessageBox]::Show(
            "Saved $($selectedItems.Count) $($modeLabel.ToLower()) for environment '$($script:ActiveEnv)' to servers.json.",
            "Config Saved", "OK", "Information")
    })

    $btnExport.Add_Click({
        & $syncCheckStatesFromGrid
        $exportRows = if ($isService) {
            $script:ScanAllRows | Select-Object Server, @{ N = "ServiceName"; E = { $_.Name } }, @{ N = "DisplayName"; E = { $_.Detail } }, Status, @{ N = "StartType"; E = { $_.StartOrLastRun } }, Selected
        }
        else {
            $script:ScanAllRows | Select-Object Server, @{ N = "TaskName"; E = { $_.Name } }, @{ N = "TaskPath"; E = { $_.Detail } }, @{ N = "State"; E = { $_.Status } }, @{ N = "LastRun"; E = { $_.StartOrLastRun } }, NextRun, LastResult, Selected
        }
        $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
        $prefix = if ($isService) { "Services" } else { "ScheduledTasks" }
        Export-GridDataToCsv -Rows $exportRows -DefaultFileName "${prefix}_$($script:ActiveEnv)_$stamp.csv"
    })

    $dlg.Add_Shown({ & $runScan $false })
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
}

function Show-PatchKBDialog {
    if (-not (Ensure-Credentials)) { return }

    $selectedServer = $null
    if ($script:lstServers.SelectedItem) {
        $srvName = ($script:lstServers.SelectedItem -split '  ')[0].Trim()
        $selectedServer = $script:Servers | Where-Object {
            $_.Name -eq $srvName -and $_.Environment -eq $script:ActiveEnv
        } | Select-Object -First 1
    }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Last 3 Patched KBs [$($script:ActiveEnv)]"
    $dlg.Size = New-Object System.Drawing.Size(960, 520)
    $dlg.StartPosition = "CenterParent"
    $dlg.MinimumSize = New-Object System.Drawing.Size(780, 400)
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(250, 250, 252)
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

    $lblScope = New-Object System.Windows.Forms.Label
    $lblScope.Text = "Scope:"
    $lblScope.Location = New-Object System.Drawing.Point(15, 16)
    $lblScope.Size = New-Object System.Drawing.Size(48, 22)
    $dlg.Controls.Add($lblScope)

    $cmbScope = New-Object System.Windows.Forms.ComboBox
    $cmbScope.DropDownStyle = "DropDownList"
    $cmbScope.Location = New-Object System.Drawing.Point(65, 13)
    $cmbScope.Size = New-Object System.Drawing.Size(190, 24)
    [void]$cmbScope.Items.Add("Selected Server")
    [void]$cmbScope.Items.Add("All Listed Servers")
    $cmbScope.SelectedIndex = if ($selectedServer) { 0 } else { 1 }
    $dlg.Controls.Add($cmbScope)

    $btnScan = New-Object System.Windows.Forms.Button
    $btnScan.Text = "Scan Last 3 KBs"
    $btnScan.Location = New-Object System.Drawing.Point(270, 11)
    $btnScan.Size = New-Object System.Drawing.Size(135, 28)
    $btnScan.BackColor = [System.Drawing.Color]::FromArgb(25, 118, 210)
    $btnScan.ForeColor = [System.Drawing.Color]::White
    $btnScan.FlatStyle = "Flat"
    $btnScan.Cursor = "Hand"
    $dlg.Controls.Add($btnScan)

    $dgv = New-Object System.Windows.Forms.DataGridView
    $dgv.Location = New-Object System.Drawing.Point(15, 50)
    $dgv.Size = New-Object System.Drawing.Size(915, 365)
    $dgv.Anchor = "Top,Bottom,Left,Right"
    $dgv.AllowUserToAddRows = $false
    $dgv.AllowUserToDeleteRows = $false
    $dgv.ReadOnly = $true
    $dgv.RowHeadersVisible = $false
    $dgv.SelectionMode = "FullRowSelect"
    $dgv.AutoSizeColumnsMode = "Fill"
    $dgv.BackgroundColor = [System.Drawing.Color]::White
    $dgv.BorderStyle = "FixedSingle"

    $kbCols = @(
        @{ Name = "Server"; Header = "Server"; Weight = 95 },
        @{ Name = "HotFixID"; Header = "KB / HotFixID"; Weight = 90 },
        @{ Name = "Description"; Header = "Description"; Weight = 110 },
        @{ Name = "InstalledOn"; Header = "Installed On"; Weight = 95 },
        @{ Name = "InstalledBy"; Header = "Installed By"; Weight = 120 },
        @{ Name = "Caption"; Header = "Info / URL"; Weight = 180 }
    )
    foreach ($cd in $kbCols) {
        $c = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $c.Name = $cd.Name
        $c.HeaderText = $cd.Header
        $c.FillWeight = $cd.Weight
        [void]$dgv.Columns.Add($c)
    }
    $dlg.Controls.Add($dgv)

    $lblStatus = New-Object System.Windows.Forms.Label
    $lblStatus.Text = "Ready."
    $lblStatus.Location = New-Object System.Drawing.Point(15, 432)
    $lblStatus.Size = New-Object System.Drawing.Size(650, 24)
    $lblStatus.Anchor = "Bottom,Left"
    $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(80, 80, 80)
    $dlg.Controls.Add($lblStatus)

    $btnExport = New-Object System.Windows.Forms.Button
    $btnExport.Text = "Export CSV"
    $btnExport.Location = New-Object System.Drawing.Point(770, 427)
    $btnExport.Size = New-Object System.Drawing.Size(160, 32)
    $btnExport.Anchor = "Bottom,Right"
    $btnExport.FlatStyle = "Flat"
    $btnExport.Cursor = "Hand"
    $dlg.Controls.Add($btnExport)

    $script:KbRows = [System.Collections.Generic.List[object]]::new()

    $runKbScan = {
        $targets = @()
        if ($cmbScope.SelectedItem -eq "Selected Server") {
            if ($null -eq $selectedServer) {
                [System.Windows.Forms.MessageBox]::Show("No server is selected in the main list. Switch Scope to 'All Listed Servers' or select a server.", "No Selection", "OK", "Information")
                return
            }
            $targets = @($selectedServer)
        }
        else {
            $targets = @(Get-ListedServerObjects)
            if ($targets.Count -eq 0) {
                [System.Windows.Forms.MessageBox]::Show("No servers are listed in the current environment/filter.", "No Servers", "OK", "Information")
                return
            }
        }

        $btnScan.Enabled = $false
        $dlg.Cursor = [System.Windows.Forms.Cursors]::WaitCursor

        try {
            $sb = {
                $hotfixes = Get-HotFix -ErrorAction SilentlyContinue | ForEach-Object {
                    $dt = [datetime]::MinValue
                    if ($_.InstalledOn -is [datetime]) {
                        $dt = $_.InstalledOn
                    }
                    elseif ($_.InstalledOn) {
                        [void][datetime]::TryParse([string]$_.InstalledOn, [ref]$dt)
                    }
                    [PSCustomObject]@{
                        HotFixID    = $_.HotFixID
                        Description = $_.Description
                        InstalledOn = if ($dt -ne [datetime]::MinValue) { $dt.ToString("yyyy-MM-dd") } else { [string]$_.InstalledOn }
                        InstalledBy = $_.InstalledBy
                        Caption     = $_.Caption
                        SortDate    = $dt
                    }
                } | Sort-Object SortDate -Descending | Select-Object -First 3

                return @($hotfixes)
            }

            $scanOut = Invoke-ServerScan -TargetServers $targets -ScriptBlock $sb -StatusLabel $lblStatus
            $script:KbRows.Clear()
            $dgv.Rows.Clear()

            foreach ($item in $scanOut.Results) {
                $row = [PSCustomObject]@{
                    Server      = $item._ServerName
                    HotFixID    = $item.HotFixID
                    Description = $item.Description
                    InstalledOn = $item.InstalledOn
                    InstalledBy = $item.InstalledBy
                    Caption     = $item.Caption
                }
                $script:KbRows.Add($row)
                [void]$dgv.Rows.Add($row.Server, $row.HotFixID, $row.Description, $row.InstalledOn, $row.InstalledBy, $row.Caption)
            }

            foreach ($err in $scanOut.Errors) {
                $row = [PSCustomObject]@{
                    Server      = $err.Server
                    HotFixID    = "ERROR"
                    Description = $err.Message
                    InstalledOn = ""
                    InstalledBy = ""
                    Caption     = ""
                }
                $script:KbRows.Add($row)
                [void]$dgv.Rows.Add($row.Server, $row.HotFixID, $row.Description, $row.InstalledOn, $row.InstalledBy, $row.Caption)
            }

            $lblStatus.Text = "Retrieved $($script:KbRows.Count) row(s) across $($targets.Count) server(s)."
        }
        finally {
            $btnScan.Enabled = $true
            $dlg.Cursor = [System.Windows.Forms.Cursors]::Default
        }
    }

    $btnScan.Add_Click({ & $runKbScan })
    $btnExport.Add_Click({
        $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
        Export-GridDataToCsv -Rows $script:KbRows.ToArray() -DefaultFileName "Last3KBs_$($script:ActiveEnv)_$stamp.csv"
    })

    $dlg.Add_Shown({ & $runKbScan })
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
}
