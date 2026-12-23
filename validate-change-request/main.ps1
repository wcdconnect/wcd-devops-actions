# validate-change-request gate script. Inputs arrive via GATE_* environment
# variables wired by action.yml. Fail closed: every refusal exits 1 so the
# promotion cannot proceed.

$ErrorActionPreference = 'Stop'

function Fail([string]$Message) {
  Write-Output "::error::$Message"
  Write-Host "[FATAL] $Message" -ForegroundColor Red
  exit 1
}

function Set-StepOutput([string]$Name, [string]$Value) {
  Add-Content -Path $env:GITHUB_OUTPUT -Value "$Name=$Value"
}

# 1. Format validation: [CR-<number>] (case-insensitive), normalized to
#    uppercase without brackets, e.g. CR-00041.
$raw = "$env:GATE_CHANGE_REQUEST".Trim()
if ($raw -notmatch '^\[CR-\d+\]$') {
  Fail "change_request must match the format [CR-<number>], e.g. [CR-00041]. Got: '$raw'"
}
$crId = $raw.Trim('[]').ToUpperInvariant()

# 2. Empty or whitespace token fails closed. This is exactly what a missing
#    MONDAY_API_TOKEN secret looks like in a consumer repository.
$token = "$env:GATE_TOKEN".Trim()
if (-not $token) {
  Fail "Monday API token is empty. Set the MONDAY_API_TOKEN secret (org level) in the consumer repository."
}

$boardId = "$env:GATE_BOARD_ID".Trim()
$crColumnId = "$env:GATE_CR_COLUMN_ID".Trim()
$statusColumnId = "$env:GATE_STATUS_COLUMN_ID".Trim()
$typeColumnId = "$env:GATE_TYPE_COLUMN_ID".Trim()
$approvalLabels = "$env:GATE_APPROVAL_LABELS".Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }

# Approver and approval date are record-only columns on the change board
# (Phase 0 schema). They are read into outputs, never enforced.
$approverColumnId = 'people9jzx0r8f'
$approvalDateColumnId = 'date_mm9vdb0s'

$graphQlTemplate = @'
query($boardId: [ID!], $cursor: String) {
  boards(ids: $boardId) {
    items_page(limit: 100, cursor: $cursor) {
      cursor
      items {
        id
        column_values(ids: ["__CR_COLUMN__", "__STATUS_COLUMN__", "__TYPE_COLUMN__", "__APPROVER_COLUMN__", "__APPROVAL_DATE_COLUMN__"]) {
          id
          text
        }
      }
    }
  }
}
'@

$graphQl = $graphQlTemplate
$graphQl = $graphQl.Replace('__CR_COLUMN__', $crColumnId)
$graphQl = $graphQl.Replace('__STATUS_COLUMN__', $statusColumnId)
$graphQl = $graphQl.Replace('__TYPE_COLUMN__', $typeColumnId)
$graphQl = $graphQl.Replace('__APPROVER_COLUMN__', $approverColumnId)
$graphQl = $graphQl.Replace('__APPROVAL_DATE_COLUMN__', $approvalDateColumnId)

function Invoke-Monday([string]$GraphQl, $Variables) {
  $body = @{ query = $GraphQl; variables = $Variables } | ConvertTo-Json -Depth 10
  try {
    return Invoke-RestMethod -Uri 'https://api.monday.com/v2' -Method Post -ContentType 'application/json' -Headers @{ Authorization = $token } -Body $body -TimeoutSec 30
  } catch {
    # approved: fail-closed conversion specified by the gated-promotion plan.
    # The failure is not swallowed: it becomes the gate refusal (exit 1).
    $reason = $_.Exception.Message
    if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $reason = $_.ErrorDetails.Message }
    $reason = ($reason -replace '\s+', ' ').Trim()
    Fail "Monday API call failed: $reason"
  }
}

# 3. Page through board items (items_page cursor loop) and match the CR ID
#    column text exactly, case-insensitive. Counter text reads CR-00041.
$matchedItem = $null
$cursor = $null
$pageCount = 0
while ($true) {
  $pageCount++
  if ($pageCount -gt 100) {
    Fail "Change board $boardId paging exceeded 100 pages without finding [$raw]."
  }
  $variables = @{ boardId = @($boardId); cursor = $cursor }
  $response = Invoke-Monday $graphQl $variables
  if ($response.errors -and @($response.errors).Count -gt 0) {
    Fail "Monday GraphQL error: $(@($response.errors)[0].message)"
  }
  $boards = $response.data.boards
  if (-not $boards -or @($boards).Count -eq 0) {
    Fail "Change board $boardId not found or the token has no access to it."
  }
  $page = $boards[0].items_page
  if (-not $page) {
    Fail "Monday returned no items_page for board $boardId."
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

# 4. Not found: refuse.
if (-not $matchedItem) {
  Fail "[$raw] not found on change board $boardId."
}

$values = @{}
foreach ($cv in @($matchedItem.column_values)) {
  $values[[string]$cv.id] = "$($cv.text)".Trim()
}

# 5. Deployable status check.
$statusLabel = ''
if ($values.ContainsKey($statusColumnId)) { $statusLabel = $values[$statusColumnId] }
if ($approvalLabels -notcontains $statusLabel) {
  Fail "[$raw] is not deployable (status: $statusLabel). Deployable statuses: $($approvalLabels -join ', ')"
}

# Record-only fields. Change Type is never enforced.
$changeType = ''
if ($values.ContainsKey($typeColumnId)) { $changeType = $values[$typeColumnId] }
$approver = ''
if ($values.ContainsKey($approverColumnId)) { $approver = $values[$approverColumnId] }
$approvalDate = ''
if ($values.ContainsKey($approvalDateColumnId)) { $approvalDate = $values[$approvalDateColumnId] }

$itemUrl = "https://wcd-connect.monday.com/boards/$boardId/pulses/$($matchedItem.id)"

Set-StepOutput 'item_id' "$($matchedItem.id)"
Set-StepOutput 'cr' $crId
Set-StepOutput 'status_label' $statusLabel
Set-StepOutput 'change_type' $changeType
Set-StepOutput 'approver' $approver
Set-StepOutput 'approval_date' $approvalDate
Set-StepOutput 'item_url' $itemUrl

Write-Host "Change request $crId verified on board $boardId." -ForegroundColor Green
Write-Host "  Status: $statusLabel" -ForegroundColor Gray
Write-Host "  Change Type: $changeType" -ForegroundColor Gray
Write-Host "  Approver: $approver (approval date: $approvalDate)" -ForegroundColor Gray
Write-Host "  Item: $itemUrl" -ForegroundColor Gray
