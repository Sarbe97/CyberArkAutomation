function Test-IsTextFile {
    param(
        [System.IO.FileInfo]$FileInfo
    )
    
    # Get configured text extensions
    $textExts = @('.log')
    if ($null -ne $script:SavedUsers -and $script:SavedUsers.ContainsKey("LogExtensions")) {
        $val = $script:SavedUsers["LogExtensions"]
        $rawExts = @()
        if ($val -is [System.Array]) {
            $rawExts = @($val | ForEach-Object { $_.ToString().ToLower().Trim() })
        } elseif ($val -is [string] -and -not [string]::IsNullOrWhiteSpace($val)) {
            $rawExts = @($val.ToLower() -split ',' | ForEach-Object { $_.Trim() })
        }
        
        $textExts = @()
        foreach ($raw in $rawExts) {
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                if (-not $raw.StartsWith(".")) { $raw = "." + $raw }
                $textExts += $raw
            }
        }
    }
    
    # 1. Quick extension check using whitelist match (including rotated logs like .log.1)
    $matchedWhitelist = $false
    foreach ($pat in $textExts) {
        if ($FileInfo.Name -like "*$pat" -or $FileInfo.Name -like "*$pat.*") {
            $matchedWhitelist = $true
            break
        }
    }
    if (-not $matchedWhitelist) { return $false }
    
    # 2. Blacklist check to reject binary extensions matching the whitelist pattern (e.g. app.log.zip)
    $ext = $FileInfo.Extension.ToLower()
    $binaryExts = @('.exe', '.dll', '.zip', '.tar', '.gz', '.tgz', '.7z', '.rar', '.bin', '.pdf', '.png', '.jpg', '.jpeg', '.gif', '.ico', '.mp3', '.mp4', '.avi', '.mov', '.xlsx', '.xls', '.docx', '.doc', '.pptx', '.ppt', '.msi', '.cab', '.sys', '.jar', '.war', '.class', '.db', '.sqlite', '.pdb')
    if ($binaryExts -contains $ext) { return $false }
    
    # 3. Content check: check first 512 bytes for null bytes
    if ($FileInfo.Length -eq 0) { return $true } # Empty file is fine
    
    try {
        $bytesToRead = [System.Math]::Min(512, $FileInfo.Length)
        $buffer = New-Object byte[] $bytesToRead
        $stream = [System.IO.FileStream]::new($FileInfo.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $bytesRead = $stream.Read($buffer, 0, $bytesToRead)
        $stream.Close()
        
        # If there's a null byte in the read buffer, it's likely a binary file
        for ($i = 0; $i -lt $bytesRead; $i++) {
            if ($buffer[$i] -eq 0) {
                return $false
            }
        }
        return $true
    }
    catch {
        # If we can't open/read the file (maybe locked), default to true for logs
        return $true
    }
}

function Show-LogViewer {
    param(
        [PSCustomObject]$Server,
        [PSCredential]$Credential
    )

    if ($null -eq $Server -or [string]::IsNullOrWhiteSpace($Server.Path)) {
        [System.Windows.Forms.MessageBox]::Show("Log path is not configured for this server.", "Error", "OK", "Warning")
        return
    }

    Update-StatusBar "Connecting to $($Server.Path)..." "Info"
    $connection = Connect-ServerPath -UncPath $Server.Path -Credential $Credential

    if (-not $connection.Success) {
        Update-StatusBar "Connection failed" "Error"
        [System.Windows.Forms.MessageBox]::Show(
            "Could not connect to the server log path.`n`n$($connection.Message)",
            "Connection Failed", "OK", "Error")
        return
    }

    if (-not (Test-Path $Server.Path)) {
        Update-StatusBar "Log path not found" "Error"
        [System.Windows.Forms.MessageBox]::Show(
            "Connected to the server, but the log path does not exist:`n`n$($Server.Path)",
            "Path Not Found", "OK", "Error")
        return
    }

    Update-StatusBar "Logs connection established" "OK"

    # State variables
    $script:ActiveLogLines = @()
    $script:TailFilePath = $null
    $script:TailLastPosition = 0
    $script:LogFilterText = ""
    $script:ViewerCurrentPath = $Server.Path

    # Form setup
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Log Viewer - $($Server.Name) ($($Server.Path))"
    $dlg.Size = New-Object System.Drawing.Size(1140, 720)
    $dlg.StartPosition = "CenterParent"
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(245, 246, 250)
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)
    
    # Enable resizing but keep a minimum size
    $dlg.MinimumSize = New-Object System.Drawing.Size(900, 520)

    # -- SPLIT CONTAINER --
    $splitContainer = New-Object System.Windows.Forms.SplitContainer
    $splitContainer.Size = New-Object System.Drawing.Size(1120, 620)
    $splitContainer.Dock = "Fill"
    $splitContainer.Panel1MinSize = 180
    $splitContainer.Panel2MinSize = 500
    $splitContainer.SplitterDistance = 250
    $dlg.Controls.Add($splitContainer)

    # -- LEFT PANEL (FILE LIST) --
    $leftPanel = New-Object System.Windows.Forms.Panel
    $leftPanel.Dock = "Fill"
    $leftPanel.Padding = New-Object System.Windows.Forms.Padding(10)
    $splitContainer.Panel1.Controls.Add($leftPanel)

    $lblFiles = New-Object System.Windows.Forms.Label
    $lblFiles.Text = "Log Folder Tree:"
    $lblFiles.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
    $lblFiles.Dock = "Top"
    $lblFiles.Height = 25
    $leftPanel.Controls.Add($lblFiles)

    $treeFiles = New-Object System.Windows.Forms.TreeView
    $treeFiles.Dock = "Fill"
    $treeFiles.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $treeFiles.BorderStyle = "FixedSingle"
    $treeFiles.ShowNodeToolTips = $true
    $leftPanel.Controls.Add($treeFiles)
    $treeFiles.SendToBack()

    $btnRefreshList = New-Object System.Windows.Forms.Button
    $btnRefreshList.Text = "Refresh File List"
    $btnRefreshList.Dock = "Bottom"
    $btnRefreshList.Height = 32
    $btnRefreshList.FlatStyle = "Flat"
    $btnRefreshList.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(200, 205, 215)
    $btnRefreshList.BackColor = [System.Drawing.Color]::White
    $btnRefreshList.Cursor = "Hand"
    $btnRefreshList.Margin = New-Object System.Windows.Forms.Padding(0, 10, 0, 0)
    $leftPanel.Controls.Add($btnRefreshList)

    $btnSearchAll = New-Object System.Windows.Forms.Button
    $btnSearchAll.Text = "Search All Files"
    $btnSearchAll.Dock = "Bottom"
    $btnSearchAll.Height = 34
    $btnSearchAll.FlatStyle = "Flat"
    $btnSearchAll.FlatAppearance.BorderSize = 0
    $btnSearchAll.BackColor = [System.Drawing.Color]::FromArgb(25, 118, 210)
    $btnSearchAll.ForeColor = [System.Drawing.Color]::White
    $btnSearchAll.Cursor = "Hand"
    $btnSearchAll.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
    $leftPanel.Controls.Add($btnSearchAll)

    # -- RIGHT PANEL (CONTENT VIEWER) --
    $rightPanel = New-Object System.Windows.Forms.Panel
    $rightPanel.Dock = "Fill"
    $rightPanel.Padding = New-Object System.Windows.Forms.Padding(10)
    $splitContainer.Panel2.Controls.Add($rightPanel)

    # Toolbar Panel (FlowLayoutPanel so controls never clip on resize)
    $toolbar = New-Object System.Windows.Forms.FlowLayoutPanel
    $toolbar.Dock = "Top"
    $toolbar.AutoSize = $true
    $toolbar.AutoSizeMode = "GrowAndShrink"
    $toolbar.WrapContents = $true
    $toolbar.Padding = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
    $rightPanel.Controls.Add($toolbar)

    $lblFilter = New-Object System.Windows.Forms.Label
    $lblFilter.Text = "Filter:"
    $lblFilter.AutoSize = $true
    $lblFilter.Margin = New-Object System.Windows.Forms.Padding(0, 6, 4, 4)
    $toolbar.Controls.Add($lblFilter)

    $txtFilter = New-Object System.Windows.Forms.TextBox
    $txtFilter.Size = New-Object System.Drawing.Size(190, 23)
    $txtFilter.Margin = New-Object System.Windows.Forms.Padding(0, 3, 10, 4)
    $toolbar.Controls.Add($txtFilter)

    $chkLive = New-Object System.Windows.Forms.CheckBox
    $chkLive.Text = "Live Tail"
    $chkLive.Checked = $true
    $chkLive.AutoSize = $true
    $chkLive.Margin = New-Object System.Windows.Forms.Padding(0, 5, 8, 4)
    $toolbar.Controls.Add($chkLive)

    $chkWrap = New-Object System.Windows.Forms.CheckBox
    $chkWrap.Text = "Word Wrap"
    $chkWrap.Checked = $false
    $chkWrap.AutoSize = $true
    $chkWrap.Margin = New-Object System.Windows.Forms.Padding(0, 5, 10, 4)
    $toolbar.Controls.Add($chkWrap)

    $btnClear = New-Object System.Windows.Forms.Button
    $btnClear.Text = "Clear"
    $btnClear.Size = New-Object System.Drawing.Size(64, 27)
    $btnClear.FlatStyle = "Flat"
    $btnClear.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(200, 205, 215)
    $btnClear.BackColor = [System.Drawing.Color]::White
    $btnClear.Cursor = "Hand"
    $btnClear.Margin = New-Object System.Windows.Forms.Padding(0, 1, 6, 4)
    $toolbar.Controls.Add($btnClear)

    $btnCopy = New-Object System.Windows.Forms.Button
    $btnCopy.Text = "Copy Logs"
    $btnCopy.Size = New-Object System.Drawing.Size(84, 27)
    $btnCopy.FlatStyle = "Flat"
    $btnCopy.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(200, 205, 215)
    $btnCopy.BackColor = [System.Drawing.Color]::White
    $btnCopy.Cursor = "Hand"
    $btnCopy.Margin = New-Object System.Windows.Forms.Padding(0, 1, 6, 4)
    $toolbar.Controls.Add($btnCopy)

    $btnExplorer = New-Object System.Windows.Forms.Button
    $btnExplorer.Text = "Open in Explorer"
    $btnExplorer.Size = New-Object System.Drawing.Size(120, 27)
    $btnExplorer.FlatStyle = "Flat"
    $btnExplorer.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(200, 205, 215)
    $btnExplorer.BackColor = [System.Drawing.Color]::White
    $btnExplorer.Cursor = "Hand"
    $btnExplorer.Margin = New-Object System.Windows.Forms.Padding(0, 1, 6, 4)
    $toolbar.Controls.Add($btnExplorer)

    $btnExport = New-Object System.Windows.Forms.Button
    $btnExport.Text = "Export"
    $btnExport.Size = New-Object System.Drawing.Size(68, 27)
    $btnExport.FlatStyle = "Flat"
    $btnExport.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(200, 205, 215)
    $btnExport.BackColor = [System.Drawing.Color]::White
    $btnExport.Cursor = "Hand"
    $btnExport.Margin = New-Object System.Windows.Forms.Padding(0, 1, 0, 4)
    $toolbar.Controls.Add($btnExport)

    # Bottom status label inside right panel
    $lblViewerStatus = New-Object System.Windows.Forms.Label
    $lblViewerStatus.Text = "Ready."
    $lblViewerStatus.Dock = "Bottom"
    $lblViewerStatus.Height = 22
    $lblViewerStatus.TextAlign = "MiddleLeft"
    $lblViewerStatus.Font = New-Object System.Drawing.Font("Segoe UI", 8.5)
    $lblViewerStatus.ForeColor = [System.Drawing.Color]::FromArgb(90, 95, 105)
    $lblViewerStatus.Padding = New-Object System.Windows.Forms.Padding(2, 4, 0, 0)
    $rightPanel.Controls.Add($lblViewerStatus)

    $btnExport.Add_Click({
        if ([string]::IsNullOrWhiteSpace($txtContent.Text)) {
            [System.Windows.Forms.MessageBox]::Show("No log content to export.", "Export", "OK", "Information")
            return
        }
        $sfd = New-Object System.Windows.Forms.SaveFileDialog
        $sfd.Filter = "Log Files (*.log)|*.log|Text Files (*.txt)|*.txt|All Files (*.*)|*.*"
        $sfd.FileName = "$($Server.Name)_logs_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"
        if ($sfd.ShowDialog() -eq "OK") {
            try {
                $txtContent.Text | Set-Content -Path $sfd.FileName -Encoding UTF8
                [System.Windows.Forms.MessageBox]::Show("Exported to:`n$($sfd.FileName)", "Export Complete", "OK", "Information")
            }
            catch {
                [System.Windows.Forms.MessageBox]::Show("Export failed: $($_.Exception.Message)", "Error", "OK", "Error")
            }
        }
        $sfd.Dispose()
    })

    # Container Panel for custom padding and border around the text box
    $txtContainer = New-Object System.Windows.Forms.Panel
    $txtContainer.Dock = "Fill"
    $txtContainer.BorderStyle = "FixedSingle"
    $txtContainer.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
    $txtContainer.Padding = New-Object System.Windows.Forms.Padding(12, 12, 12, 12) # Padding on all sides
    $rightPanel.Controls.Add($txtContainer)
    $txtContainer.BringToFront()

    # Content TextBox (Dark Mode theme)
    $txtContent = New-Object System.Windows.Forms.TextBox
    $txtContent.Multiline = $true
    $txtContent.ReadOnly = $true
    $txtContent.Dock = "Fill"
    $txtContent.ScrollBars = "Both"
    $txtContent.Font = New-Object System.Drawing.Font("Consolas", 9.5)
    $txtContent.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
    $txtContent.ForeColor = [System.Drawing.Color]::FromArgb(220, 220, 220)
    $txtContent.BorderStyle = "None" # Borderless to prevent vertical clipping of text
    $txtContent.WordWrap = $false
    $txtContainer.Controls.Add($txtContent)

    # -- TIMER FOR LIVE TAIL --
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1000

    # Helper: literal case-insensitive substring match (avoids -like wildcard issues)
    $matchesFilter = {
        param([string]$Line, [string]$Query)
        if ([string]::IsNullOrEmpty($Query)) { return $true }
        if ($null -eq $Line) { return $false }
        return ($Line.IndexOf($Query, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
    }

    # Timer Tick Handler
    $timer.Add_Tick({
            if ([string]::IsNullOrEmpty($script:TailFilePath) -or -not (Test-Path $script:TailFilePath)) { return }
            $fs = $null
            $reader = $null
            try {
                $fileInfo = New-Object System.IO.FileInfo($script:TailFilePath)
                $len = $fileInfo.Length

                if ($len -lt $script:TailLastPosition) {
                    # Rotated or cleared file
                    $script:TailLastPosition = 0
                    $script:ActiveLogLines = @()
                    $txtContent.Text = ""
                }

                if ($len -gt $script:TailLastPosition) {
                    $fs = [System.IO.FileStream]::new($script:TailFilePath, 'Open', 'Read', 'ReadWrite')
                    $fs.Seek($script:TailLastPosition, [System.IO.SeekOrigin]::Begin) | Out-Null
                    $reader = [System.IO.StreamReader]::new($fs)
                    $newText = $reader.ReadToEnd()
                    $script:TailLastPosition = $fs.Position

                    if (-not [string]::IsNullOrEmpty($newText)) {
                        $newLines = $newText -split "`r?`n" | Where-Object { $_ -ne "" }
                        foreach ($line in $newLines) {
                            $script:ActiveLogLines += $line
                            if (& $matchesFilter $line $script:LogFilterText) {
                                $txtContent.AppendText($line + "`r`n")
                            }
                        }
                        # Cap in-memory history at 2000 lines
                        if ($script:ActiveLogLines.Count -gt 2000) {
                            $script:ActiveLogLines = $script:ActiveLogLines[-2000..-1]
                        }
                    }
                }
            }
            catch {
                # Temp read error
            }
            finally {
                if ($null -ne $reader) { $reader.Close(); $reader.Dispose() }
                if ($null -ne $fs) { $fs.Close(); $fs.Dispose() }
            }
        })

    # Helper: Load subnodes dynamically for a folder node
    $loadSubNodes = {
        param([System.Windows.Forms.TreeNode]$parentNode)
        $parentNode.Nodes.Clear()
        $dirPath = $parentNode.Tag
        
        try {
            # 1. Add directories
            $subDirs = Get-ChildItem -Path $dirPath -Directory | Sort-Object Name
            foreach ($dir in $subDirs) {
                $node = New-Object System.Windows.Forms.TreeNode
                $node.Text = "[Dir] $($dir.Name)"
                $node.Tag = $dir.FullName
                $node.ToolTipText = $dir.FullName
                # Add dummy node to make it expandable
                $dummyNode = New-Object System.Windows.Forms.TreeNode
                $dummyNode.Text = "..."
                $node.Nodes.Add($dummyNode) | Out-Null
                $parentNode.Nodes.Add($node) | Out-Null
            }
            
            # 2. Add whitelisted files
            $files = Get-ChildItem -Path $dirPath -File | Where-Object { Test-IsTextFile $_ } | Sort-Object LastWriteTime -Descending
            foreach ($file in $files) {
                $node = New-Object System.Windows.Forms.TreeNode
                $node.Text = "[File] $($file.Name)"
                $node.Tag = $file.FullName
                $node.ToolTipText = $file.FullName
                $parentNode.Nodes.Add($node) | Out-Null
            }
        }
        catch {
            $errorNode = New-Object System.Windows.Forms.TreeNode
            $errorNode.Text = "[Error reading folder]"
            $parentNode.Nodes.Add($errorNode) | Out-Null
        }
    }

    # Helper: Populates/refreshes the root tree view
    $populateTree = {
        $treeFiles.Nodes.Clear()
        try {
            $rootNode = New-Object System.Windows.Forms.TreeNode
            $rootNode.Text = "[Dir] $($Server.Name)"
            $rootNode.Tag = $Server.Path
            $rootNode.ToolTipText = $Server.Path
            $treeFiles.Nodes.Add($rootNode) | Out-Null
            
            # Populate root level folders and files
            $loadSubNodes.Invoke($rootNode)
            $rootNode.Expand()
            
            # Auto-select the first log file at root level if any exists
            $foundFirst = $false
            foreach ($node in $rootNode.Nodes) {
                if ($node.Text.StartsWith("[File] ")) {
                    $treeFiles.SelectedNode = $node
                    $foundFirst = $true
                    break
                }
            }
            if (-not $foundFirst) {
                $treeFiles.SelectedNode = $null
                $txtContent.Text = ""
                $script:TailFilePath = $null
                $script:ActiveLogLines = @()
                $timer.Stop()
            }
        }
        catch {
            [System.Windows.Forms.MessageBox]::Show("Error reading log folder: $($_.Exception.Message)", "Error", "OK", "Error")
        }
    }

    # Helper: Read file tail
    $loadFileTail = {
        param([string]$filePath)
        $timer.Stop()
        
        $fileName = Split-Path -Leaf $filePath
        $txtContent.Text = "Loading $fileName..."
        
        $script:TailFilePath = $filePath
        $script:ActiveLogLines = @()
        
        $fs = $null
        $reader = $null
        try {
            $fs = [System.IO.FileStream]::new($filePath, 'Open', 'Read', 'ReadWrite')
            $fileSize = $fs.Length
            $script:TailLastPosition = $fileSize

            # If file is larger than 100KB, read only the end
            if ($fileSize -gt 100KB) {
                $fs.Seek(-100KB, [System.IO.SeekOrigin]::End) | Out-Null
            }
            
            $reader = [System.IO.StreamReader]::new($fs)
            $content = $reader.ReadToEnd()

            $lines = $content -split "`r?`n"
            # Discard the first line if it's partial due to seeking
            if ($fileSize -gt 100KB -and $lines.Count -gt 1) {
                $lines = $lines[1..($lines.Count - 1)]
            }
            # Cap at the last 500 lines for initial view; strip blanks so filter works cleanly
            $nonBlankLines = @($lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($nonBlankLines.Count -gt 500) {
                $script:ActiveLogLines = $nonBlankLines[-500..-1]
            }
            else {
                $script:ActiveLogLines = $nonBlankLines
            }

            # Apply current filter and show
            $filtered = if ([string]::IsNullOrEmpty($script:LogFilterText)) {
                $script:ActiveLogLines
            }
            else {
                @($script:ActiveLogLines | Where-Object { & $matchesFilter $_ $script:LogFilterText })
            }
            
            $txtContent.Text = ($filtered -join "`r`n") + "`r`n"
            $txtContent.SelectionStart = 0
            $txtContent.ScrollToCaret()

            $sizeNote = if ($fileSize -gt 100KB) { " (tail: last 100 KB / max 500 lines)" } else { "" }
            $lblViewerStatus.Text = "$fileName | Showing $($filtered.Count) of $($script:ActiveLogLines.Count) line(s)$sizeNote"

            # Start timer if live tail is active
            if ($chkLive.Checked) {
                $timer.Start()
            }
        }
        catch {
            $txtContent.Text = "Error loading file: $($_.Exception.Message)"
            $lblViewerStatus.Text = "Error loading $fileName"
        }
        finally {
            if ($null -ne $reader) { $reader.Close(); $reader.Dispose() }
            if ($null -ne $fs) { $fs.Close(); $fs.Dispose() }
        }
    }

    # Helper: Resolve the active folder path based on current TreeView selection
    $getActiveSearchPath = {
        $selectedNode = $treeFiles.SelectedNode
        if ($null -ne $selectedNode -and $null -ne $selectedNode.Tag) {
            $path = $selectedNode.Tag
            if (Test-Path $path -PathType Container) {
                return $path
            } else {
                return Split-Path -Parent $path
            }
        }
        return $Server.Path
    }

    # -- EVENT HANDLERS --
    $btnRefreshList.Add_Click($populateTree)
    
    # Expand node dynamically when expanded in TreeView
    $treeFiles.Add_BeforeExpand({
            param($sender, $e)
            $node = $e.Node
            if ($node.Nodes.Count -eq 1 -and $node.Nodes[0].Text -eq "...") {
                $loadSubNodes.Invoke($node)
            }
        })

    # Select node inside TreeView
    $treeFiles.Add_AfterSelect({
            param($sender, $e)
            $node = $e.Node
            $path = $node.Tag
            if ($null -ne $path -and (Test-Path $path -PathType Leaf)) {
                $loadFileTail.Invoke($path)
            } else {
                # If directory/root selected, clear search/tail selection
                $timer.Stop()
                $txtContent.Text = ""
                $script:TailFilePath = $null
                $script:ActiveLogLines = @()
            }
        })

    $chkLive.Add_CheckedChanged({
            if ($chkLive.Checked) {
                if ($script:TailFilePath) { $timer.Start() }
            }
            else {
                $timer.Stop()
            }
        })

    $chkWrap.Add_CheckedChanged({
            $txtContent.WordWrap = $chkWrap.Checked
        })

    $btnClear.Add_Click({
            $txtContent.Clear()
            $script:ActiveLogLines = @()
        })

    $btnExplorer.Add_Click({
            $searchPath = $getActiveSearchPath.Invoke()
            explorer.exe $searchPath
        })

    $btnCopy.Add_Click({
            if (-not [string]::IsNullOrEmpty($txtContent.Text)) {
                [System.Windows.Forms.Clipboard]::SetText($txtContent.Text)
                Update-StatusBar "Copied log content to clipboard" "OK"
            }
        })

    $showSearchPrompt = {
        param([string]$title)
        $promptForm = New-Object System.Windows.Forms.Form
        $promptForm.Text = $title
        $promptForm.Size = New-Object System.Drawing.Size(350, 160)
        $promptForm.StartPosition = "CenterParent"
        $promptForm.FormBorderStyle = "FixedDialog"
        $promptForm.MaximizeBox = $false
        $promptForm.MinimizeBox = $false
        $promptForm.BackColor = [System.Drawing.Color]::FromArgb(250, 250, 252)
        $promptForm.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = "Enter search keyword:"
        $lbl.Location = New-Object System.Drawing.Point(20, 15)
        $lbl.Size = New-Object System.Drawing.Size(300, 20)
        $promptForm.Controls.Add($lbl)

        $txt = New-Object System.Windows.Forms.TextBox
        $txt.Location = New-Object System.Drawing.Point(20, 40)
        $txt.Size = New-Object System.Drawing.Size(290, 23)
        $promptForm.Controls.Add($txt)

        $btnOK = New-Object System.Windows.Forms.Button
        $btnOK.Text = "Search"
        $btnOK.Location = New-Object System.Drawing.Point(110, 80)
        $btnOK.Size = New-Object System.Drawing.Size(90, 30)
        $btnOK.DialogResult = "OK"
        $promptForm.AcceptButton = $btnOK
        $promptForm.Controls.Add($btnOK)

        $btnCancel = New-Object System.Windows.Forms.Button
        $btnCancel.Text = "Cancel"
        $btnCancel.Location = New-Object System.Drawing.Point(210, 80)
        $btnCancel.Size = New-Object System.Drawing.Size(90, 30)
        $btnCancel.DialogResult = "Cancel"
        $promptForm.CancelButton = $btnCancel
        $promptForm.Controls.Add($btnCancel)

        $promptForm.Add_Shown({ $txt.Focus() })

        $res = $promptForm.ShowDialog()
        $val = $txt.Text
        $promptForm.Dispose()
        if ($res -eq "OK") { return $val.Trim() }
        return $null
    }

    $btnSearchAll.Add_Click({
            $query = $showSearchPrompt.Invoke("Search All Log Files")
            if ([string]::IsNullOrWhiteSpace($query)) { return }

            # Resolve search path BEFORE clearing SelectedNode so subfolder selection is respected
            $searchPath = $getActiveSearchPath.Invoke()

            $timer.Stop()
            $script:TailFilePath = $null
            $txtContent.Text = "Searching all log files in '$searchPath' for '$query'..."
            $lblViewerStatus.Text = "Searching in $searchPath..."
            $treeFiles.SelectedNode = $null
            [System.Windows.Forms.Application]::DoEvents()
        
            try {
                $files = Get-ChildItem -Path $searchPath -File -Recurse | Where-Object { Test-IsTextFile $_ } | Sort-Object LastWriteTime -Descending
                $results = [System.Collections.Generic.List[string]]::new()
                $results.Add("=== MULTI-FILE SEARCH RESULTS FOR: '$query' ===")
                $results.Add("Search path: $searchPath")
                $results.Add("Search performed on: $(Get-Date)")
                $results.Add("")

                $totalMatches = 0
                $skippedFiles = 0
                foreach ($file in $files) {
                    if ($file.Length -gt 20MB) {
                        $skippedFiles++
                        $sizeMB = [math]::Round($file.Length / 1MB, 1)
                        $results.Add("[Skipped - >20MB] $($file.Name) ($sizeMB MB)")
                        $results.Add("")
                        continue
                    }
                
                    $fs = $null
                    $reader = $null
                    try {
                        $fs = [System.IO.FileStream]::new($file.FullName, 'Open', 'Read', 'ReadWrite')
                        $reader = [System.IO.StreamReader]::new($fs)
                    
                        $lineNum = 0
                        $fileMatches = 0
                        $fileLines = [System.Collections.Generic.List[string]]::new()

                        while (($line = $reader.ReadLine()) -ne $null) {
                            $lineNum++
                            if (& $matchesFilter $line $query) {
                                $fileMatches++
                                $totalMatches++
                                $fileLines.Add("  [Line $lineNum] $line")
                            }
                        }

                        if ($fileMatches -gt 0) {
                            $results.Add("Found in: $($file.Name) ($fileMatches matches)")
                            $results.AddRange($fileLines)
                            $results.Add("")
                        }
                    }
                    catch {
                        # Skip locked files
                    }
                    finally {
                        if ($null -ne $reader) { $reader.Close(); $reader.Dispose() }
                        if ($null -ne $fs) { $fs.Close(); $fs.Dispose() }
                    }
                }

                $results.Add("==================================================")
                $results.Add("Total Matches Found: $totalMatches")
                if ($skippedFiles -gt 0) {
                    $results.Add("Skipped Large Files (>20MB): $skippedFiles")
                }
                $results.Add("==================================================")

                $script:ActiveLogLines = $results.ToArray()
                $txtContent.Text = $results -join "`r`n"
                $txtContent.SelectionStart = 0
                $txtContent.ScrollToCaret()
                $lblViewerStatus.Text = "Search complete: $totalMatches match(es) across $($files.Count) file(s)"
            }
            catch {
                $txtContent.Text = "Search failed: $($_.Exception.Message)"
                $lblViewerStatus.Text = "Search failed"
            }
        })

    $txtFilter.Add_TextChanged({
            $script:LogFilterText = $txtFilter.Text
            # Re-apply filter on existing in-memory lines (works for both single-file
            # and search-all modes since ActiveLogLines is always kept up to date)
            $filtered = if ([string]::IsNullOrEmpty($script:LogFilterText)) {
                $script:ActiveLogLines
            }
            else {
                @($script:ActiveLogLines | Where-Object { & $matchesFilter $_ $script:LogFilterText })
            }
            $txtContent.Text = ($filtered -join "`r`n") + "`r`n"
            $txtContent.SelectionStart = 0
            $txtContent.ScrollToCaret()
            $modeLabel = if ($script:TailFilePath) { Split-Path -Leaf $script:TailFilePath } else { "Search results" }
            $lblViewerStatus.Text = "$modeLabel | Showing $($filtered.Count) of $($script:ActiveLogLines.Count) line(s)"
        })

    # Cleanup timer on close
    $dlg.Add_FormClosing({
            $timer.Stop()
            $timer.Dispose()
        })

    # Initial load
    $populateTree.Invoke()

    # Show form
    $dlg.ShowDialog()
    $dlg.Dispose()
}
