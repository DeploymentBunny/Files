<#
.SYNOPSIS
Provides a Windows Forms interface for the ESD download and WIM conversion scripts.

.DESCRIPTION
Runs the existing catalog, download, inspection, and conversion scripts in the
same folder while keeping long-running operations off the UI thread.

.EXAMPLE
.\Get-TSxWIMfileFromInternetUI.ps1

.NOTES
	FileName:    Get-TSxWIMfileFromInternetUI.ps1
	Version:     1.0.0
	Author:      Mikael Nystrom
	Contact:     deploymentbunny@outlook.com
	Created:     2026-11-27
	Updated:     2026-11-27
	Twitter:     @mikael_nystrom

	Disclaimer:
	This script is provided "AS IS" with no warranties, confers no rights and
	is not supported by the author.
.LINK
	https://www.deploymentbunny.com
#>
[CmdletBinding()]
param()

if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -ne 1) {
	throw 'This UI requires Windows PowerShell 5.1.'
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$Script:ToolName = 'Get-TSxWIMfileFromInternet'
$Script:ScriptPaths = @{
	Update  = Join-Path $PSScriptRoot 'Update-TSxESDCatalogs.ps1'
	List    = Join-Path $PSScriptRoot 'Show-TSxESDFiles.ps1'
	Download = Join-Path $PSScriptRoot 'Invoke-TSxESDDownload.ps1'
	Inspect = Join-Path $PSScriptRoot 'Get-TSxESDInfo.ps1'
	Convert = Join-Path $PSScriptRoot 'Convert-TSxESDtoWIM.ps1'
}
$Script:LogRoot = Join-Path $env:TEMP 'Get-TSxWIMfileFromInternet'
$Script:LogPath = Join-Path $Script:LogRoot 'Get-TSxWIMfileFromInternetUI.log'
$Script:IsAdministrator = $false
$Script:IsRunning = $false
$Script:CurrentOperation = $null
$Script:OperationFailed = $false
$Script:Runner = $null
$Script:RunnerHandle = $null
$Script:RunnerOutput = $null
$Script:OutputIndex = 0
$Script:ProgressIndex = 0
$Script:CatalogItems = New-Object System.Collections.Generic.List[object]
$Script:ImageItems = New-Object System.Collections.Generic.List[object]
$Script:DownloadedPath = $null
$Script:BusyControls = @()
$Script:AdministratorControls = @()

foreach ($scriptPath in $Script:ScriptPaths.Values) {
	if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
		throw "A required tool script was not found: $scriptPath"
	}
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
$Script:IsAdministrator = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

Import-Module -Name (Join-Path $PSScriptRoot 'Modules\TSxLogging\TSxLogging.psd1') -ErrorAction Stop

function Add-UiLine {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[AllowEmptyString()]
		[string]$Text,

		[ValidateSet('INFO', 'WARN', 'ERROR')]
		[string]$Level = 'INFO'
	)

	$timestamp = Get-Date -Format 'HH:mm:ss'
	$line = "[$timestamp] $Text"
	Write-TSxLog -LogFilePath $Script:LogPath -Message $Text -Level $Level

	if ($Script:LogBox) {
		$Script:LogBox.AppendText($line + [Environment]::NewLine)
		if ($Script:LogBox.TextLength -gt 60000) {
			$Script:LogBox.Text = $Script:LogBox.Text.Substring($Script:LogBox.TextLength - 45000)
		}
	}
}

function Show-UiError {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[string]$Message
	)

	[void][System.Windows.Forms.MessageBox]::Show(
		$Script:Form,
		$Message,
		$Script:ToolName,
		[System.Windows.Forms.MessageBoxButtons]::OK,
		[System.Windows.Forms.MessageBoxIcon]::Error
	)
}

function Test-ObjectHasProperty {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[object]$InputObject,

		[Parameter(Mandatory = $true)]
		[string]$Name
	)

	return ($null -ne $InputObject.PSObject.Properties[$Name])
}

function Write-UiBusyState {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[bool]$Busy
	)

	foreach ($control in $Script:BusyControls) {
		$control.Enabled = -not $Busy
	}

	foreach ($control in $Script:AdministratorControls) {
		$control.Enabled = (-not $Busy -and $Script:IsAdministrator)
	}

	$Script:Form.UseWaitCursor = $Busy
	if ($Busy) {
		$Script:StatusProgress.Style = [System.Windows.Forms.ProgressBarStyle]::Marquee
		$Script:StatusProgress.MarqueeAnimationSpeed = 25
		$Script:StatusLabel.Text = 'Arbetar...'
	}
	else {
		$Script:StatusProgress.Style = [System.Windows.Forms.ProgressBarStyle]::Blocks
		$Script:StatusProgress.Value = 0
		$Script:StatusLabel.Text = if ($Script:IsAdministrator) {
			'Redo'
		}
		else {
			'Redo - kör som administratör för att hämta, inspektera eller konvertera'
		}
	}
}

function Write-UiProgress {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[System.Management.Automation.ProgressRecord]$Record
	)

	if (-not [string]::IsNullOrWhiteSpace($Record.StatusDescription)) {
		$Script:StatusLabel.Text = $Record.StatusDescription
	}
	elseif (-not [string]::IsNullOrWhiteSpace($Record.Activity)) {
		$Script:StatusLabel.Text = $Record.Activity
	}

	if ($Record.PercentComplete -ge 0) {
		$Script:StatusProgress.Style = [System.Windows.Forms.ProgressBarStyle]::Blocks
		$Script:StatusProgress.Value = [Math]::Max(0, [Math]::Min(100, $Record.PercentComplete))
	}
}

function Add-CatalogGridEntry {
	[CmdletBinding()]
	param()

	$Script:CatalogGrid.Rows.Clear()
	foreach ($item in $Script:CatalogItems) {
		$rowIndex = $Script:CatalogGrid.Rows.Add()
		$row = $Script:CatalogGrid.Rows[$rowIndex]
		$row.Cells['Version'].Value = $item.OperatingSystem
		$row.Cells['Architecture'].Value = $item.OSArchitecture
		$row.Cells['License'].Value = $item.OSActivation
		$row.Cells['Language'].Value = $item.OSLanguageCode
		$row.Cells['Build'].Value = $item.OSBuildVersion
		$row.Cells['Size'].Value = $item.Size
		$row.Cells['FileName'].Value = $item.FileName
		$row.Tag = $item
	}
}

function Add-ImageGridEntry {
	[CmdletBinding()]
	param()

	$Script:ImageGrid.Rows.Clear()
	foreach ($item in $Script:ImageItems) {
		$rowIndex = $Script:ImageGrid.Rows.Add()
		$row = $Script:ImageGrid.Rows[$rowIndex]
		$row.Cells['Include'].Value = $true
		$row.Cells['ImageIndex'].Value = $item.ImageIndex
		$row.Cells['ImageName'].Value = $item.ImageName
		$row.Cells['Description'].Value = $item.ImageDescription
		$row.Tag = $item
	}
}

function Add-OperationOutput {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[object]$Item
	)

	if ($Item -is [System.Management.Automation.ProgressRecord]) {
		Write-UiProgress -Record $Item
		return
	}

	if ($Item -is [System.Management.Automation.ErrorRecord]) {
		$Script:OperationFailed = $true
		Add-UiLine -Level ERROR -Text "FEL: $($Item.Exception.Message)"
		return
	}

	if ($Item -is [System.Management.Automation.WarningRecord]) {
		Add-UiLine -Level WARN -Text "VARNING: $($Item.Message)"
		return
	}

	if ($Item -is [System.Management.Automation.VerboseRecord]) {
		Add-UiLine -Text $Item.Message
		return
	}

	switch ($Script:CurrentOperation) {
		'List' {
			if ((Test-ObjectHasProperty -InputObject $Item -Name 'FilePath') -and
				(Test-ObjectHasProperty -InputObject $Item -Name 'OSVersion')) {
				$Script:CatalogItems.Add($Item)
				return
			}
		}
		'Download' {
			if (Test-ObjectHasProperty -InputObject $Item -Name 'DownloadedPath') {
				$Script:DownloadedPath = [string]$Item.DownloadedPath
				return
			}
		}
		'Inspect' {
			if (Test-ObjectHasProperty -InputObject $Item -Name 'ImageIndex') {
				$Script:ImageItems.Add($Item)
				return
			}
		}
		'Update' {
			return
		}
	}

	if ($Item -is [string]) {
		if (-not [string]::IsNullOrWhiteSpace($Item)) {
			Add-UiLine -Text $Item
		}
		return
	}

	$text = ($Item | Out-String -Width 200).Trim()
	if (-not [string]::IsNullOrWhiteSpace($text)) {
		Add-UiLine -Text $text
	}
}

function Invoke-UiOperation {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[ValidateSet('Update', 'List', 'Download', 'Inspect', 'Convert')]
		[string]$Operation,

		[Parameter(Mandatory = $true)]
		[hashtable]$Parameters,

		[Parameter(Mandatory = $true)]
		[string]$Description
	)

	if ($Script:IsRunning) {
		return
	}

	$Script:CurrentOperation = $Operation
	$Script:OperationFailed = $false
	$Script:CatalogItems.Clear()
	$Script:ImageItems.Clear()
	$Script:DownloadedPath = $null
	$Script:OutputIndex = 0
	$Script:ProgressIndex = 0
	$Script:Runner = [System.Management.Automation.PowerShell]::Create()
	$Script:RunnerOutput = New-Object System.Management.Automation.PSDataCollection[psobject]
	$inputBuffer = New-Object System.Management.Automation.PSDataCollection[psobject]

	try {
		[void]$Script:Runner.AddScript({
			param($scriptPath, $scriptParameters)
			$ErrorActionPreference = 'Stop'
			& $scriptPath @scriptParameters *>&1
		})
		[void]$Script:Runner.AddArgument($Script:ScriptPaths[$Operation])
		[void]$Script:Runner.AddArgument($Parameters)
		$Script:RunnerHandle = $Script:Runner.BeginInvoke($inputBuffer, $Script:RunnerOutput)
		$Script:IsRunning = $true
		Write-UiBusyState -Busy $true
		$Script:StatusLabel.Text = $Description
		Add-UiLine -Text "Startar: $Description"
		$Script:OutputTimer.Start()
	}
	catch {
		if ($Script:Runner) {
			$Script:Runner.Dispose()
		}
		$Script:Runner = $null
		$Script:RunnerHandle = $null
		$Script:RunnerOutput = $null
		$Script:CurrentOperation = $null
		Write-UiBusyState -Busy $false
		throw
	}
}

function Find-CatalogEntry {
	[CmdletBinding()]
	param()

	$parameters = @{ }
	if ($Script:VersionFilter.SelectedItem -and $Script:VersionFilter.SelectedItem -ne 'Alla') {
		$parameters.Version = [string]$Script:VersionFilter.SelectedItem
	}
	if ($Script:ArchitectureFilter.SelectedItem -and $Script:ArchitectureFilter.SelectedItem -ne 'Alla') {
		$parameters.Architecture = [string]$Script:ArchitectureFilter.SelectedItem
	}
	if (-not [string]::IsNullOrWhiteSpace($Script:LanguageFilter.Text)) {
		$parameters.Language = $Script:LanguageFilter.Text.Trim()
	}
	if ($Script:LicenseFilter.SelectedItem -and $Script:LicenseFilter.SelectedItem -ne 'Alla') {
		$parameters.OSLicense = [string]$Script:LicenseFilter.SelectedItem
	}
	$parameters.NoProgress = $true

	Invoke-UiOperation -Operation 'List' -Parameters $parameters -Description 'Söker i ESD-katalogerna'
}

function Invoke-CatalogUpdate {
	[CmdletBinding()]
	param()

	Invoke-UiOperation -Operation 'Update' -Parameters @{ Force = $true; NoProgress = $true } -Description 'Uppdaterar ESD-katalogerna'
}

function Invoke-SelectedDownload {
	[CmdletBinding()]
	param()

	if (-not $Script:IsAdministrator) {
		throw 'Kör gränssnittet som administratör för att hämta ESD-filer.'
	}
	if ($Script:CatalogGrid.SelectedRows.Count -eq 0) {
		throw 'Välj först en ESD-post i listan.'
	}
	if ([string]::IsNullOrWhiteSpace($Script:DownloadPath.Text)) {
		throw 'Ange en målmapp för hämtningen.'
	}

	$item = $Script:CatalogGrid.SelectedRows[0].Tag
	if (-not $item) {
		throw 'Den valda ESD-posten saknar källinformation.'
	}
	$targetPath = Join-Path $Script:DownloadPath.Text $item.FileName
	if (Test-Path -LiteralPath $targetPath -PathType Leaf) {
		$message = "Filen finns redan:`r`n$targetPath`r`n`r`nVill du fortsätta? -Force: $($Script:ForceOverwrite.Checked)"
		$answer = [System.Windows.Forms.MessageBox]::Show(
			$Script:Form,
			$message,
			'Bekräfta hämtning',
			[System.Windows.Forms.MessageBoxButtons]::YesNo,
			[System.Windows.Forms.MessageBoxIcon]::Warning
		)
		if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
			return
		}
	}

	$parameters = @{
		Url        = [string]$item.FilePath
		FileName   = [string]$item.FileName
		OutputPath = $Script:DownloadPath.Text.Trim()
		NoProgress = $true
	}
	if ($Script:ForceOverwrite.Checked) {
		$parameters.Force = $true
	}

	Invoke-UiOperation -Operation 'Download' -Parameters $parameters -Description 'Hämtar vald ESD-fil'
}

function Invoke-EsdInspection {
	[CmdletBinding()]
	param()

	if (-not $Script:IsAdministrator) {
		throw 'Kör gränssnittet som administratör för att inspektera ESD-filer.'
	}
	$path = $Script:EsdPath.Text.Trim()
	if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path -PathType Leaf)) {
		throw "ESD-filen hittades inte: $path"
	}

	$Script:WimPath.Text = [System.IO.Path]::ChangeExtension($path, '.wim')
	Invoke-UiOperation -Operation 'Inspect' -Parameters @{ EsdPath = $path; NoProgress = $true } -Description 'Läser image-index från ESD-filen'
}

function Invoke-WimConversion {
	[CmdletBinding()]
	param(
		[switch]$AllImages
	)

	if (-not $Script:IsAdministrator) {
		throw 'Kör gränssnittet som administratör för att konvertera ESD-filer.'
	}
	$esdPath = $Script:EsdPath.Text.Trim()
	$wimPath = $Script:WimPath.Text.Trim()
	if ([string]::IsNullOrWhiteSpace($esdPath) -or -not (Test-Path -LiteralPath $esdPath -PathType Leaf)) {
		throw "ESD-filen hittades inte: $esdPath"
	}
	if ([string]::IsNullOrWhiteSpace($wimPath)) {
		throw 'Ange en målfil för WIM.'
	}

	$indexes = @()
	if (-not $AllImages) {
		$Script:ImageGrid.EndEdit()
		foreach ($row in $Script:ImageGrid.Rows) {
			if ($row.IsNewRow) {
				continue
			}
			if ([bool]$row.Cells['Include'].Value) {
				$indexes += [int]$row.Cells['ImageIndex'].Value
			}
		}
		if ($indexes.Count -eq 0) {
			throw 'Markera minst ett image-index, eller välj Konvertera alla.'
		}
	}

	if (Test-Path -LiteralPath $wimPath -PathType Leaf) {
		if (-not $Script:ForceOverwrite.Checked) {
			throw "WIM-filen finns redan. Markera Force för att skriva över den: $wimPath"
		}
		$answer = [System.Windows.Forms.MessageBox]::Show(
			$Script:Form,
			"Den befintliga WIM-filen kommer att ersättas:`r`n$wimPath`r`n`r`nFortsätta?",
			'Bekräfta överskrivning',
			[System.Windows.Forms.MessageBoxButtons]::YesNo,
			[System.Windows.Forms.MessageBoxIcon]::Warning
		)
		if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
			return
		}
	}

	$parameters = @{
		EsdPath    = $esdPath
		WimPath    = $wimPath
		NoProgress = $true
	}
	if (-not $AllImages) {
		$parameters.Index = [int[]]$indexes
	}
	if ($Script:ForceOverwrite.Checked) {
		$parameters.Force = $true
	}

	$description = if ($AllImages) { 'Konverterar alla image-index' } else { "Konverterar image-index: $($indexes -join ', ')" }
	Invoke-UiOperation -Operation 'Convert' -Parameters $parameters -Description $description
}

function Test-LocalCatalogsExist {
	[CmdletBinding()]
	param()

	$catalogPaths = @(
		(Join-Path $PSScriptRoot 'Catalogs'),
		(Join-Path (Join-Path $env:TEMP 'Get-TSxWIMfileFromInternet') 'Catalog')
	)
	foreach ($path in $catalogPaths) {
		if (Test-Path -LiteralPath $path -PathType Container) {
			$catalog = Get-ChildItem -LiteralPath $path -Filter '*.xml' -File | Select-Object -First 1
			if ($catalog) {
				return $true
			}
		}
	}
	return $false
}

$Script:Form = New-Object System.Windows.Forms.Form
$Script:Form.Text = 'Get-TSxWIMfileFromInternet - ESD och WIM'
$Script:Form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$Script:Form.Size = New-Object System.Drawing.Size(1280, 900)
$Script:Form.MinimumSize = New-Object System.Drawing.Size(1100, 760)
$Script:Form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

$layout = New-Object System.Windows.Forms.TableLayoutPanel
$layout.Dock = [System.Windows.Forms.DockStyle]::Fill
$layout.ColumnCount = 1
$layout.RowCount = 5
$layout.Padding = New-Object System.Windows.Forms.Padding(8)
foreach ($rowDefinition in @(
	@([System.Windows.Forms.SizeType]::Absolute, 88),
	@([System.Windows.Forms.SizeType]::Percent, 55),
	@([System.Windows.Forms.SizeType]::Percent, 45),
	@([System.Windows.Forms.SizeType]::Absolute, 112),
	@([System.Windows.Forms.SizeType]::Absolute, 28)
)) {
	$rowStyle = New-Object System.Windows.Forms.RowStyle
	$rowStyle.SizeType = $rowDefinition[0]
	$rowStyle.Height = $rowDefinition[1]
	[void]$layout.RowStyles.Add($rowStyle)
}

$filterPanel = New-Object System.Windows.Forms.Panel
$filterPanel.Dock = [System.Windows.Forms.DockStyle]::Fill

$labelVersion = New-Object System.Windows.Forms.Label
$labelVersion.Location = New-Object System.Drawing.Point(4, 12)
$labelVersion.Size = New-Object System.Drawing.Size(62, 22)
$labelVersion.Text = 'Version'
$labelVersion.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$filterPanel.Controls.Add($labelVersion)

$Script:VersionFilter = New-Object System.Windows.Forms.ComboBox
$Script:VersionFilter.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$Script:VersionFilter.Location = New-Object System.Drawing.Point(68, 10)
$Script:VersionFilter.Size = New-Object System.Drawing.Size(120, 24)
[void]$Script:VersionFilter.Items.AddRange([object[]]@('Alla', '21H2', '22H2', '23H2', '24H2', '25H2', '26H1', '26H2'))
$Script:VersionFilter.SelectedIndex = 0
$filterPanel.Controls.Add($Script:VersionFilter)

$labelArchitecture = New-Object System.Windows.Forms.Label
$labelArchitecture.Location = New-Object System.Drawing.Point(202, 12)
$labelArchitecture.Size = New-Object System.Drawing.Size(72, 22)
$labelArchitecture.Text = 'Arkitektur'
$labelArchitecture.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$filterPanel.Controls.Add($labelArchitecture)

$Script:ArchitectureFilter = New-Object System.Windows.Forms.ComboBox
$Script:ArchitectureFilter.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$Script:ArchitectureFilter.Location = New-Object System.Drawing.Point(276, 10)
$Script:ArchitectureFilter.Size = New-Object System.Drawing.Size(92, 24)
[void]$Script:ArchitectureFilter.Items.AddRange([object[]]@('Alla', 'amd64', 'arm64'))
$Script:ArchitectureFilter.SelectedIndex = 0
$filterPanel.Controls.Add($Script:ArchitectureFilter)

$labelLanguage = New-Object System.Windows.Forms.Label
$labelLanguage.Location = New-Object System.Drawing.Point(382, 12)
$labelLanguage.Size = New-Object System.Drawing.Size(54, 22)
$labelLanguage.Text = 'Språk'
$labelLanguage.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$filterPanel.Controls.Add($labelLanguage)

$Script:LanguageFilter = New-Object System.Windows.Forms.TextBox
$Script:LanguageFilter.Location = New-Object System.Drawing.Point(438, 10)
$Script:LanguageFilter.Size = New-Object System.Drawing.Size(96, 24)
$Script:LanguageFilter.Text = 'en-us'
$filterPanel.Controls.Add($Script:LanguageFilter)

$labelLicense = New-Object System.Windows.Forms.Label
$labelLicense.Location = New-Object System.Drawing.Point(550, 12)
$labelLicense.Size = New-Object System.Drawing.Size(52, 22)
$labelLicense.Text = 'Licens'
$labelLicense.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$filterPanel.Controls.Add($labelLicense)

$Script:LicenseFilter = New-Object System.Windows.Forms.ComboBox
$Script:LicenseFilter.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$Script:LicenseFilter.Location = New-Object System.Drawing.Point(604, 10)
$Script:LicenseFilter.Size = New-Object System.Drawing.Size(98, 24)
[void]$Script:LicenseFilter.Items.AddRange([object[]]@('Alla', 'Retail', 'Volume'))
$Script:LicenseFilter.SelectedIndex = 0
$filterPanel.Controls.Add($Script:LicenseFilter)

$Script:SearchButton = New-Object System.Windows.Forms.Button
$Script:SearchButton.Location = New-Object System.Drawing.Point(724, 8)
$Script:SearchButton.Size = New-Object System.Drawing.Size(132, 28)
$Script:SearchButton.Text = 'Sök katalog'
$filterPanel.Controls.Add($Script:SearchButton)

$Script:UpdateButton = New-Object System.Windows.Forms.Button
$Script:UpdateButton.Location = New-Object System.Drawing.Point(868, 8)
$Script:UpdateButton.Size = New-Object System.Drawing.Size(156, 28)
$Script:UpdateButton.Text = 'Uppdatera kataloger'
$filterPanel.Controls.Add($Script:UpdateButton)

$labelDownloadPath = New-Object System.Windows.Forms.Label
$labelDownloadPath.Location = New-Object System.Drawing.Point(4, 52)
$labelDownloadPath.Size = New-Object System.Drawing.Size(94, 22)
$labelDownloadPath.Text = 'Spara ESD i'
$labelDownloadPath.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$filterPanel.Controls.Add($labelDownloadPath)

$Script:DownloadPath = New-Object System.Windows.Forms.TextBox
$Script:DownloadPath.Location = New-Object System.Drawing.Point(100, 50)
$Script:DownloadPath.Size = New-Object System.Drawing.Size(490, 24)
$Script:DownloadPath.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left
$Script:DownloadPath.Text = Join-Path $PSScriptRoot 'Downloads'
$filterPanel.Controls.Add($Script:DownloadPath)

$Script:BrowseDownloadPathButton = New-Object System.Windows.Forms.Button
$Script:BrowseDownloadPathButton.Location = New-Object System.Drawing.Point(600, 48)
$Script:BrowseDownloadPathButton.Size = New-Object System.Drawing.Size(90, 28)
$Script:BrowseDownloadPathButton.Text = 'Bläddra...'
$filterPanel.Controls.Add($Script:BrowseDownloadPathButton)

$Script:DownloadButton = New-Object System.Windows.Forms.Button
$Script:DownloadButton.Location = New-Object System.Drawing.Point(724, 48)
$Script:DownloadButton.Size = New-Object System.Drawing.Size(192, 28)
$Script:DownloadButton.Text = 'Hämta markerad ESD'
$filterPanel.Controls.Add($Script:DownloadButton)

$Script:ForceOverwrite = New-Object System.Windows.Forms.CheckBox
$Script:ForceOverwrite.Location = New-Object System.Drawing.Point(932, 50)
$Script:ForceOverwrite.Size = New-Object System.Drawing.Size(190, 24)
$Script:ForceOverwrite.Text = 'Force (skriv över)'
$filterPanel.Controls.Add($Script:ForceOverwrite)

$resultsGroup = New-Object System.Windows.Forms.GroupBox
$resultsGroup.Text = 'Tillgängliga ESD-filer'
$resultsGroup.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:CatalogGrid = New-Object System.Windows.Forms.DataGridView
$Script:CatalogGrid.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:CatalogGrid.AllowUserToAddRows = $false
$Script:CatalogGrid.AllowUserToDeleteRows = $false
$Script:CatalogGrid.AllowUserToResizeRows = $false
$Script:CatalogGrid.ReadOnly = $true
$Script:CatalogGrid.MultiSelect = $false
$Script:CatalogGrid.SelectionMode = [System.Windows.Forms.DataGridViewSelectionMode]::FullRowSelect
$Script:CatalogGrid.AutoSizeColumnsMode = [System.Windows.Forms.DataGridViewAutoSizeColumnsMode]::Fill
$Script:CatalogGrid.RowHeadersVisible = $false
foreach ($columnDefinition in @(
	@('Version', 'Windows-version', 125),
	@('Architecture', 'Arkitektur', 70),
	@('License', 'Licens', 65),
	@('Language', 'Språk', 65),
	@('Build', 'Build', 75),
	@('Size', 'Storlek', 75),
	@('FileName', 'Filnamn', 250)
)) {
	$column = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
	$column.Name = $columnDefinition[0]
	$column.HeaderText = $columnDefinition[1]
	$column.FillWeight = $columnDefinition[2]
	$column.SortMode = [System.Windows.Forms.DataGridViewColumnSortMode]::NotSortable
	[void]$Script:CatalogGrid.Columns.Add($column)
}
$resultsGroup.Controls.Add($Script:CatalogGrid)

$imageGroup = New-Object System.Windows.Forms.GroupBox
$imageGroup.Text = 'ESD-fil och image-index'
$imageGroup.Dock = [System.Windows.Forms.DockStyle]::Fill
$imagePanel = New-Object System.Windows.Forms.Panel
$imagePanel.Dock = [System.Windows.Forms.DockStyle]::Fill

$labelEsd = New-Object System.Windows.Forms.Label
$labelEsd.Location = New-Object System.Drawing.Point(6, 8)
$labelEsd.Size = New-Object System.Drawing.Size(34, 22)
$labelEsd.Text = 'ESD'
$labelEsd.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$imagePanel.Controls.Add($labelEsd)

$Script:EsdPath = New-Object System.Windows.Forms.TextBox
$Script:EsdPath.Location = New-Object System.Drawing.Point(42, 6)
$Script:EsdPath.Size = New-Object System.Drawing.Size(370, 24)
$imagePanel.Controls.Add($Script:EsdPath)

$Script:BrowseEsdButton = New-Object System.Windows.Forms.Button
$Script:BrowseEsdButton.Location = New-Object System.Drawing.Point(418, 4)
$Script:BrowseEsdButton.Size = New-Object System.Drawing.Size(88, 28)
$Script:BrowseEsdButton.Text = 'Välj ESD...'
$imagePanel.Controls.Add($Script:BrowseEsdButton)

$Script:InspectButton = New-Object System.Windows.Forms.Button
$Script:InspectButton.Location = New-Object System.Drawing.Point(514, 4)
$Script:InspectButton.Size = New-Object System.Drawing.Size(108, 28)
$Script:InspectButton.Text = 'Läs index'
$imagePanel.Controls.Add($Script:InspectButton)

$labelWim = New-Object System.Windows.Forms.Label
$labelWim.Location = New-Object System.Drawing.Point(6, 42)
$labelWim.Size = New-Object System.Drawing.Size(34, 22)
$labelWim.Text = 'WIM'
$labelWim.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$imagePanel.Controls.Add($labelWim)

$Script:WimPath = New-Object System.Windows.Forms.TextBox
$Script:WimPath.Location = New-Object System.Drawing.Point(42, 40)
$Script:WimPath.Size = New-Object System.Drawing.Size(370, 24)
$imagePanel.Controls.Add($Script:WimPath)

$Script:BrowseWimButton = New-Object System.Windows.Forms.Button
$Script:BrowseWimButton.Location = New-Object System.Drawing.Point(418, 38)
$Script:BrowseWimButton.Size = New-Object System.Drawing.Size(88, 28)
$Script:BrowseWimButton.Text = 'Spara som...'
$imagePanel.Controls.Add($Script:BrowseWimButton)

$Script:ConvertSelectedButton = New-Object System.Windows.Forms.Button
$Script:ConvertSelectedButton.Location = New-Object System.Drawing.Point(514, 38)
$Script:ConvertSelectedButton.Size = New-Object System.Drawing.Size(150, 28)
$Script:ConvertSelectedButton.Text = 'Konvertera markerade'
$imagePanel.Controls.Add($Script:ConvertSelectedButton)

$Script:ConvertAllButton = New-Object System.Windows.Forms.Button
$Script:ConvertAllButton.Location = New-Object System.Drawing.Point(672, 38)
$Script:ConvertAllButton.Size = New-Object System.Drawing.Size(132, 28)
$Script:ConvertAllButton.Text = 'Konvertera alla'
$imagePanel.Controls.Add($Script:ConvertAllButton)

$Script:ImageGrid = New-Object System.Windows.Forms.DataGridView
$Script:ImageGrid.Location = New-Object System.Drawing.Point(4, 72)
$Script:ImageGrid.Size = New-Object System.Drawing.Size(1220, 175)
$Script:ImageGrid.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$Script:ImageGrid.AllowUserToAddRows = $false
$Script:ImageGrid.AllowUserToDeleteRows = $false
$Script:ImageGrid.AllowUserToResizeRows = $false
$Script:ImageGrid.MultiSelect = $false
$Script:ImageGrid.SelectionMode = [System.Windows.Forms.DataGridViewSelectionMode]::FullRowSelect
$Script:ImageGrid.AutoSizeColumnsMode = [System.Windows.Forms.DataGridViewAutoSizeColumnsMode]::Fill
$Script:ImageGrid.RowHeadersVisible = $false
$includeColumn = New-Object System.Windows.Forms.DataGridViewCheckBoxColumn
$includeColumn.Name = 'Include'
$includeColumn.HeaderText = 'Konvertera'
$includeColumn.FillWeight = 55
$includeColumn.ValueType = [bool]
[void]$Script:ImageGrid.Columns.Add($includeColumn)
foreach ($columnDefinition in @(
	@('ImageIndex', 'Index', 45),
	@('ImageName', 'Namn', 100),
	@('Description', 'Beskrivning', 220)
)) {
	$column = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
	$column.Name = $columnDefinition[0]
	$column.HeaderText = $columnDefinition[1]
	$column.FillWeight = $columnDefinition[2]
	$column.ReadOnly = $true
	$column.SortMode = [System.Windows.Forms.DataGridViewColumnSortMode]::NotSortable
	[void]$Script:ImageGrid.Columns.Add($column)
}
$imagePanel.Controls.Add($Script:ImageGrid)
$imageGroup.Controls.Add($imagePanel)

$Script:LogBox = New-Object System.Windows.Forms.TextBox
$Script:LogBox.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:LogBox.Multiline = $true
$Script:LogBox.ReadOnly = $true
$Script:LogBox.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$Script:LogBox.WordWrap = $false
$Script:LogBox.Font = New-Object System.Drawing.Font('Consolas', 9)

$statusStrip = New-Object System.Windows.Forms.StatusStrip
$statusStrip.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:StatusLabel = New-Object System.Windows.Forms.ToolStripStatusLabel
$Script:StatusLabel.Spring = $true
$Script:StatusLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$Script:StatusProgress = New-Object System.Windows.Forms.ToolStripProgressBar
$Script:StatusProgress.AutoSize = $false
$Script:StatusProgress.Width = 180
[void]$statusStrip.Items.Add($Script:StatusLabel)
[void]$statusStrip.Items.Add($Script:StatusProgress)

[void]$layout.Controls.Add($filterPanel, 0, 0)
[void]$layout.Controls.Add($resultsGroup, 0, 1)
[void]$layout.Controls.Add($imageGroup, 0, 2)
[void]$layout.Controls.Add($Script:LogBox, 0, 3)
[void]$layout.Controls.Add($statusStrip, 0, 4)
$Script:Form.Controls.Add($layout)

$Script:BusyControls = @(
	$Script:VersionFilter,
	$Script:ArchitectureFilter,
	$Script:LanguageFilter,
	$Script:LicenseFilter,
	$Script:SearchButton,
	$Script:UpdateButton,
	$Script:DownloadPath,
	$Script:BrowseDownloadPathButton,
	$Script:DownloadButton,
	$Script:ForceOverwrite,
	$Script:EsdPath,
	$Script:BrowseEsdButton,
	$Script:InspectButton,
	$Script:WimPath,
	$Script:BrowseWimButton,
	$Script:ConvertSelectedButton,
	$Script:ConvertAllButton
)
$Script:AdministratorControls = @(
	$Script:DownloadButton,
	$Script:BrowseEsdButton,
	$Script:InspectButton,
	$Script:BrowseWimButton,
	$Script:ConvertSelectedButton,
	$Script:ConvertAllButton
)

$Script:OutputTimer = New-Object System.Windows.Forms.Timer
$Script:OutputTimer.Interval = 200
$Script:OutputTimer.Add_Tick({
	if (-not $Script:IsRunning) {
		$Script:OutputTimer.Stop()
		return
	}

	while ($Script:OutputIndex -lt $Script:RunnerOutput.Count) {
		Add-OperationOutput -Item $Script:RunnerOutput[$Script:OutputIndex]
		$Script:OutputIndex++
	}

	while ($Script:ProgressIndex -lt $Script:Runner.Streams.Progress.Count) {
		Write-UiProgress -Record $Script:Runner.Streams.Progress[$Script:ProgressIndex]
		$Script:ProgressIndex++
	}

	if ($Script:RunnerHandle.IsCompleted) {
		$completedOperation = $Script:CurrentOperation
		try {
			$null = $Script:Runner.EndInvoke($Script:RunnerHandle)
		}
		catch {
			$Script:OperationFailed = $true
			Add-UiLine -Level ERROR -Text "FEL: $($_.Exception.Message)"
		}

		foreach ($errorRecord in $Script:Runner.Streams.Error) {
			$Script:OperationFailed = $true
			Add-UiLine -Level ERROR -Text "FEL: $($errorRecord.Exception.Message)"
		}

		if ($Script:Runner) {
			$Script:Runner.Dispose()
		}
		$Script:Runner = $null
		$Script:RunnerHandle = $null
		$Script:RunnerOutput = $null
		$Script:CurrentOperation = $null
		$Script:IsRunning = $false
		$Script:OutputTimer.Stop()
		Write-UiBusyState -Busy $false

		if ($Script:OperationFailed) {
			$Script:StatusLabel.Text = 'Åtgärden misslyckades - se loggen'
			Show-UiError -Message "Åtgärden misslyckades. Se loggen för detaljer:`r`n$Script:LogPath"
			return
		}

		switch ($completedOperation) {
			'List' {
				Add-CatalogGridEntry
				$Script:StatusLabel.Text = "Hittade $($Script:CatalogItems.Count) ESD-filer"
				Add-UiLine -Text "Katalogsökningen är klar. ESD-poster: $($Script:CatalogItems.Count)"
			}
			'Update' {
				Add-UiLine -Text 'Kataloguppdateringen är klar. Läser in katalogerna...'
				Find-CatalogEntry
			}
			'Download' {
				if ($Script:DownloadedPath) {
					$Script:EsdPath.Text = $Script:DownloadedPath
					$Script:WimPath.Text = [System.IO.Path]::ChangeExtension($Script:DownloadedPath, '.wim')
					Add-UiLine -Text "Hämtningen är klar: $Script:DownloadedPath"
					Invoke-EsdInspection
				}
				else {
					$Script:StatusLabel.Text = 'Hämtningen avslutades utan en sökväg'
					Add-UiLine -Text 'Hämtningsscriptet returnerade ingen ESD-sökväg.'
				}
			}
			'Inspect' {
				Add-ImageGridEntry
				$Script:StatusLabel.Text = "Hittade $($Script:ImageItems.Count) image-index"
				Add-UiLine -Text "ESD-inspektionen är klar. Image-index: $($Script:ImageItems.Count)"
			}
			'Convert' {
				$Script:StatusLabel.Text = 'WIM-konverteringen är klar'
				Add-UiLine -Text 'WIM-konverteringen är klar.'
			}
		}
	}
})

$Script:SearchButton.Add_Click({
	try {
		Find-CatalogEntry
	}
	catch {
		Show-UiError -Message $_.Exception.Message
	}
})

$Script:UpdateButton.Add_Click({
	$answer = [System.Windows.Forms.MessageBox]::Show(
		$Script:Form,
		'Katalogfilerna hämtas från Microsoft och befintliga filer ersätts. Fortsätta?',
		'Uppdatera ESD-kataloger',
		[System.Windows.Forms.MessageBoxButtons]::YesNo,
		[System.Windows.Forms.MessageBoxIcon]::Question
	)
	if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
		return
	}
	try {
		Invoke-CatalogUpdate
	}
	catch {
		Show-UiError -Message $_.Exception.Message
	}
})

$Script:BrowseDownloadPathButton.Add_Click({
	$dialog = New-Object System.Windows.Forms.FolderBrowserDialog
	$dialog.Description = 'Välj mapp där ESD-filer ska sparas'
	$dialog.ShowNewFolderButton = $true
	if (Test-Path -LiteralPath $Script:DownloadPath.Text -PathType Container) {
		$dialog.SelectedPath = $Script:DownloadPath.Text
	}
	if ($dialog.ShowDialog($Script:Form) -eq [System.Windows.Forms.DialogResult]::OK) {
		$Script:DownloadPath.Text = $dialog.SelectedPath
	}
	$dialog.Dispose()
})

$Script:DownloadButton.Add_Click({
	try {
		Invoke-SelectedDownload
	}
	catch {
		Show-UiError -Message $_.Exception.Message
	}
})

$Script:CatalogGrid.Add_CellDoubleClick({
	if ($_.RowIndex -ge 0) {
		try {
			Invoke-SelectedDownload
		}
		catch {
			Show-UiError -Message $_.Exception.Message
		}
	}
})

$Script:BrowseEsdButton.Add_Click({
	$dialog = New-Object System.Windows.Forms.OpenFileDialog
	$dialog.Title = 'Välj ESD-fil'
	$dialog.Filter = 'Windows ESD (*.esd)|*.esd|Alla filer (*.*)|*.*'
	if (Test-Path -LiteralPath $Script:EsdPath.Text -PathType Leaf) {
		$dialog.InitialDirectory = Split-Path -Path $Script:EsdPath.Text -Parent
	}
	if ($dialog.ShowDialog($Script:Form) -eq [System.Windows.Forms.DialogResult]::OK) {
		$Script:EsdPath.Text = $dialog.FileName
		$Script:WimPath.Text = [System.IO.Path]::ChangeExtension($dialog.FileName, '.wim')
	}
	$dialog.Dispose()
})

$Script:InspectButton.Add_Click({
	try {
		Invoke-EsdInspection
	}
	catch {
		Show-UiError -Message $_.Exception.Message
	}
})

$Script:BrowseWimButton.Add_Click({
	$dialog = New-Object System.Windows.Forms.SaveFileDialog
	$dialog.Title = 'Spara WIM-fil'
	$dialog.Filter = 'Windows Imaging (*.wim)|*.wim|Alla filer (*.*)|*.*'
	$dialog.DefaultExt = 'wim'
	$dialog.AddExtension = $true
	if ($Script:WimPath.Text) {
		$dialog.FileName = $Script:WimPath.Text
	}
	if ($dialog.ShowDialog($Script:Form) -eq [System.Windows.Forms.DialogResult]::OK) {
		$Script:WimPath.Text = $dialog.FileName
	}
	$dialog.Dispose()
})

$Script:ConvertSelectedButton.Add_Click({
	try {
		Invoke-WimConversion
	}
	catch {
		Show-UiError -Message $_.Exception.Message
	}
})

$Script:ConvertAllButton.Add_Click({
	try {
		Invoke-WimConversion -AllImages
	}
	catch {
		Show-UiError -Message $_.Exception.Message
	}
})

$Script:Form.Add_FormClosing({
	if ($Script:IsRunning) {
		$_.Cancel = $true
		[void][System.Windows.Forms.MessageBox]::Show(
			$Script:Form,
			'En åtgärd körs fortfarande. Vänta tills den är klar innan du stänger verktyget.',
			'Åtgärd pågår',
			[System.Windows.Forms.MessageBoxButtons]::OK,
			[System.Windows.Forms.MessageBoxIcon]::Information
		)
	}
})

$Script:Form.Add_Shown({
	if (Test-LocalCatalogsExist) {
		Find-CatalogEntry
	}
	else {
		Add-UiLine -Text 'Inga lokala katalogfiler hittades. Klicka på Uppdatera kataloger för att hämta dem från Microsoft.'
	}
	if (-not $Script:IsAdministrator) {
		Add-UiLine -Text 'Obs! Hämta, inspektera och konvertera kräver att verktyget körs som administratör.'
	}
})

Write-UiBusyState -Busy $false
[void][System.Windows.Forms.Application]::Run($Script:Form)
