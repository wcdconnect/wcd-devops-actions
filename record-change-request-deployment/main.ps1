# record-change-request-deployment script. Inputs arrive via REC_* environment
# variables wired by action.yml. This step runs after a successful deployment,
# so write-back failures are reported as warnings and exit 0: the deployment
# itself already succeeded and must not be marked failed by evidence recording.
# The failure is never silent: warning annotation plus a step summary line.

$ErrorActionPreference = 'Stop'

function Warn([string]$Message) {
  Write-Output "::warning title=Monday write-back::$Message"
  Write-Host "[WARN] $Message" -ForegroundColor Yellow
  "# Monday write-back (warning)`n`n$Message" | Add-Content -Path $env:GITHUB_STEP_SUMMARY
}

function Set-StepOutput([string]$Name, [string]$Value) {
  Add-Content -Path $env:GITHUB_OUTPUT -Value "$Name=$Value"
}

# Format check, same shape as validate-change-request.
$raw = "$env:REC_CHANGE_REQUEST".Trim()
if ($raw -notmatch '^\[CR-\d+\]$') {
  Warn "change_request must match the format [CR-<number>], e.g. [CR-00043]. Got: '$raw'. No Monday update posted."
  exit 0
}
$crId = $raw.Trim('[]').ToUpperInvariant()

$token = "$env:REC_TOKEN".Trim()
if (-not $token) {
  Warn "Monday API token is empty. CR $crId was not updated with the deployment record."
  exit 0
}

$boardId = "$env:REC_BOARD_ID".Trim()
$crColumnId = "$env:REC_CR_COLUMN_ID".Trim()
$statusColumnId = "$env:REC_STATUS_COLUMN_ID".Trim()
$completedLabel = "$env:REC_COMPLETED_LABEL".Trim()
$installerPath = "$env:REC_INSTALLER_PATH".Trim()
$installerVersion = "$env:REC_INSTALLER_VERSION".Trim()
$server = "$env:REC_SERVER".Trim()
if (-not $server) {
  # Windows runners expose COMPUTERNAME; Linux runners do not, so fall back to hostname.
  if ($env:COMPUTERNAME) { $server = $env:COMPUTERNAME } else { $server = (hostname) }
}
$runUrl = "$env:REC_RUN_URL".Trim()
$nameLabel = "$env:REC_NAME_LABEL".Trim()
if (-not $nameLabel) { $nameLabel = 'Installer' }
$pathLabel = "$env:REC_PATH_LABEL".Trim()
if (-not $pathLabel) { $pathLabel = 'UNC path' }

$lookupGraphQl = @'
query($boardId: [ID!], $cursor: String) {
  boards(ids: $boardId) {
    items_page(limit: 100, cursor: $cursor) {
      cursor
      items {
        id
        column_values(ids: ["__CR_COLUMN__"]) {
          id
          text
        }
      }
    }
  }
}
'@
$lookupGraphQl = $lookupGraphQl.Replace('__CR_COLUMN__', $crColumnId)

function Invoke-Monday([string]$GraphQl, $Variables) {
  $body = @{ query = $GraphQl; variables = $Variables } | ConvertTo-Json -Depth 10
  try {
    return Invoke-RestMethod -Uri 'https://api.monday.com/v2' -Method Post -ContentType 'application/json' -Headers @{ Authorization = $token } -Body $body -TimeoutSec 30
  } catch {
    $reason = $_.Exception.Message
    if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $reason = $_.ErrorDetails.Message }
    $reason = ($reason -replace '\s+', ' ').Trim()
    throw "Monday API call failed: $reason"
  }
}

function Assert-NoGraphQlErrors($Response) {
  if ($Response.errors -and @($Response.errors).Count -gt 0) {
    throw "Monday GraphQL error: $((@($Response.errors)[0].message) -replace '\s+', ' ')"
  }
}

try {
  # Locate the CR item (same lookup shape as validate-change-request).
  $matchedItem = $null
  $cursor = $null
  $pageCount = 0
  while ($true) {
    $pageCount++
    if ($pageCount -gt 100) {
      throw "Change board $boardId paging exceeded 100 pages without finding [$raw]."
    }
    $variables = @{ boardId = @($boardId); cursor = $cursor }
    $response = Invoke-Monday $lookupGraphQl $variables
    Assert-NoGraphQlErrors $response
    $boards = $response.data.boards
    if (-not $boards -or @($boards).Count -eq 0) {
      throw "Change board $boardId not found or the token has no access to it."
    }
    $page = $boards[0].items_page
    if (-not $page) {
      throw "Monday returned no items_page for board $boardId."
    }
    foreach ($item in @($page.items)) {
      $crValue = @($item.column_values) | Where-Object { $_.id -eq $crColumnId } | Select-Object -First 1
      $itemCr = if ($crValue) { "$($crValue.text)".Trim() } else { '' }
      if ($itemCr -and $itemCr -ieq $crId) {
        $matchedItem = $item
        break
      }
    }
    $cursor = $page.cursor
    if ($matchedItem -or -not $cursor) { break }
  }
  if (-not $matchedItem) {
    throw "[$raw] not found on change board $boardId."
  }
  $itemId = "$($matchedItem.id)"
  $itemUrl = "https://wcd-connect.monday.com/boards/$boardId/pulses/$itemId"

  # Set CR Status to the completed label. The status column value is a
  # JSON-encoded label string (Monday change_column_value convention).
  $setStatusGraphQl = @'
mutation($boardId: ID!, $itemId: ID!, $columnId: String!, $value: JSON!) {
  change_column_value(board_id: $boardId, item_id: $itemId, column_id: $columnId, value: $value) {
    id
  }
}
'@
  $statusValue = '{"label":"' + $completedLabel + '"}'
  $response = Invoke-Monday $setStatusGraphQl @{ boardId = $boardId; itemId = $itemId; columnId = $statusColumnId; value = $statusValue }
  Assert-NoGraphQlErrors $response

  # Post the deployment update (comment) on the item.
  $createUpdateGraphQl = @'
mutation($itemId: ID!, $body: String!) {
  create_update(item_id: $itemId, body: $body) {
    id
  }
}
'@
  $deployedAt = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm') + ' UTC'
  $installerName = Split-Path -Leaf $installerPath
  $newline = [char]10
  $bodyLines = @(
    "Deployed to production: $crId",
    '',
    "When: $deployedAt",
    "Server: $server",
    "${nameLabel}: $installerName",
    "${pathLabel}: $installerPath",
    "Version: $installerVersion"
  )
  if ($runUrl) {
    $bodyLines += "GitHub run: $runUrl"
  }
  $updateBody = $bodyLines -join $newline
  $response = Invoke-Monday $createUpdateGraphQl @{ itemId = $itemId; body = $updateBody }
  Assert-NoGraphQlErrors $response
  $updateId = ''
  if ($response.data.create_update.id) { $updateId = "$($response.data.create_update.id)" }

  Set-StepOutput 'item_id' $itemId
  Set-StepOutput 'update_id' $updateId
  Set-StepOutput 'status_set' 'true'

  Write-Host "Monday write-back complete for $crId." -ForegroundColor Green
  Write-Host "  Status set to: $completedLabel" -ForegroundColor Gray
  Write-Host "  Update posted: $itemUrl" -ForegroundColor Gray
  "Monday write-back: deployment recorded on [$crId]($itemUrl); status set to $completedLabel." | Add-Content -Path $env:GITHUB_STEP_SUMMARY
} catch {
  # approved: the deployment already succeeded; a write-back failure must not
  # mark the run failed. The warning keeps the failure visible (owner request,
  # 2026-12-23: record deployments on Monday; read-only or failing tokens warn).
  Warn $_.Exception.Message
  exit 0
}
