$text = Get-Content -Raw "/private/tmp/graph-beta-metadata.xml"
$needles = @(
  'NavigationProperty Name="deviceStatuses" Type="Collection(graph.mobileAppInstallStatus)"',
  'EntityType Name="mobileAppInstallSummary"',
  'EntitySet Name="mobileAppInstallStatuses"',
  'NavigationProperty Name="mobileAppInstallStatuses"',
  'NavigationProperty Name="userStatuses"',
  'NavigationProperty Name="userStatuses" Type="Collection(graph.userAppInstallStatus)"',
  'NavigationProperty Name="installSummary"',
  'EntityType Name="deviceHealthScript"',
  'EntityType Name="deviceHealthScriptAssignment"',
  'ComplexType Name="deviceHealthScriptRunSchedule"',
  'ComplexType Name="deviceHealthScriptDailySchedule"',
  'deviceHealthScripts',
  'Parameter Name="deviceHealthScriptAssignments"'
  ,'EnumType Name="deviceHealthScriptType"'
)

foreach ($needle in $needles) {
  $i = $text.IndexOf($needle)
  Write-Output "--- $needle @ $i ---"
  if ($i -ge 0) {
    $start = [Math]::Max(0, $i - 1200)
    $len = [Math]::Min(2500, $text.Length - $start)
    $text.Substring($start, $len) -replace '><', ">`n<"
  }
}
