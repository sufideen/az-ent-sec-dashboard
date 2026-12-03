using '../main.bicep'

param environmentName = 'dev'
param location = 'uksouth'
param orgPrefix = 'itsolutions'
param workloadName = 'secops'
param instance = '001'
param regionCode = 'uks'

param existingLogAnalyticsWorkspaceName = 'law-central-sec-sandbox'
param existingLogAnalyticsWorkspaceResourceGroup = 'rg-security-sandbox'

param actionGroupEmailReceivers = [
  {
    name: 'soc-team'
    emailAddress: 'sufyan@ict-cloud.solutions'
  }
]

// Populate at deploy time from a pipeline secret variable, e.g.:
//   --parameters teamsWebhookUrl=$(TEAMS_WEBHOOK_URL_DEV)
// Never hard-code a real webhook URL in this file.
param teamsWebhookUrl = ''
param enableTeamsAlerting = false

param keyVaultPublicNetworkAccessEnabled = true
param enableAnalyticsRules = true

// Entra ID group object IDs - replace with real group IDs for the dev tenant.
param socAnalystsGroupObjectId = ''
param securityAdminsGroupObjectId = ''
param executivesGroupObjectId = ''
param auditorsGroupObjectId = ''

// ---- v2 detections -------------------------------------------------------
// App ID(s) of the GitHub Actions OIDC service principal that deploys network
// changes. Changes by any other caller raise "Out-of-Band Network Change".
param pipelineCallerIds = []
param businessHoursStart = 7
param businessHoursEnd = 19
param bulkBlobReadThreshold = 50 // low in dev so the test in docs/soc-playbooks.md fires

// ---- SOAR playbooks --------------------------------------------------------
param enablePlaybooks = true
// az ad sp show --id 98785600-1bb7-4fb9-b9fa-19afe2c8a360 --query id -o tsv
// Leave empty to deploy the playbooks without the automation rule.
param sentinelAutomationPrincipalId = '12d4e899-b53e-49b5-bd46-2f917fb41940'   
// Full resource ID of a lab NSG for PB04. Leave empty to skip PB04.
param blockListNsgResourceId = ''
param protectedAccounts = [
  // 'breakglass01@yourtenant.onmicrosoft.com'
]
param neverBlockIps = []

param tags = {
  environment: 'dev'
  workload: 'secops'
  managedBy: 'bicep'
  repository: 'azure-security-operations-platform'
  costCenter: 'it-security-dev'
}
