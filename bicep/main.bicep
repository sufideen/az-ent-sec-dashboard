// ============================================================================
// azure-security-operations-platform / bicep/main.bicep
//
// Orchestrator that deploys the Enterprise Security Dashboard platform on
// TOP of already-deployed foundational security services:
//   - Microsoft Sentinel (enabled on the existing Log Analytics Workspace)
//   - Defender for Cloud
//   - Entra ID (integrated with Sentinel)
//   - Azure Policy
//   - Zero Trust architecture
//
// This template does NOT create Sentinel, the Log Analytics Workspace, or
// Defender for Cloud - it references them as existing resources and adds:
//   - 3 Azure Workbooks (Executive / SOC / Zero Trust dashboards)
//   - 5 Sentinel Scheduled Analytics Rules (detections)
//   - A dedicated Key Vault for alerting secrets (RBAC-authorized)
//   - A user-assigned managed identity + Logic App for Teams notifications
//   - An Action Group wiring Sentinel/Monitor alerts to email + Teams
//   - Diagnostic settings for the platform's own resources
//   - Least-privilege RBAC role assignments for SOC/Security/Exec/Audit teams
//
// Deploy at resource-group scope, into the resource group that hosts (or is
// peered with) the existing Log Analytics Workspace. See docs/deployment-guide.md.
// ============================================================================

targetScope = 'resourceGroup'

// -----------------------------------------------------------------------
// Core parameters
// -----------------------------------------------------------------------

@allowed([
  'dev'
  'test'
  'prod'
])
@description('Target environment. Drives naming, retention, and safety defaults (e.g. public network access).')
param environmentName string

@description('Azure region for new resources.')
param location string = resourceGroup().location

@minLength(2)
@maxLength(20)
@description('Short organization prefix used in CAF resource names, e.g. \'itsolutions\'.')
param orgPrefix string

@description('Workload name used in CAF resource names.')
param workloadName string = 'secops'

@description('Instance suffix for CAF resource names (e.g. \'001\') - increment to support multiple parallel deployments.')
param instance string = '001'

@description('Short region code used in CAF resource names, e.g. \'eus\' for East US.')
param regionCode string = 'eus'

@description('Standard tags applied to every resource created by this template.')
param tags object = {
  environment: environmentName
  workload: workloadName
  managedBy: 'bicep'
  repository: 'azure-security-operations-platform'
}

// -----------------------------------------------------------------------
// Existing platform dependencies
// -----------------------------------------------------------------------

@description('Name of the EXISTING Log Analytics Workspace with Microsoft Sentinel enabled.')
param existingLogAnalyticsWorkspaceName string

@description('Name of the resource group containing the existing Log Analytics Workspace. Defaults to this deployment\'s resource group.')
param existingLogAnalyticsWorkspaceResourceGroup string = resourceGroup().name

// -----------------------------------------------------------------------
// Alerting / notifications
// -----------------------------------------------------------------------

@description('Email addresses notified by the Action Group, e.g. [{ name: \'soc-team\', emailAddress: \'soc@itsolutions.com\' }]')
param actionGroupEmailReceivers array = []

@description('Teams incoming-webhook URL. Pass via a pipeline secret variable (never commit to source). Stored in Key Vault, not in the template.')
@secure()
param teamsWebhookUrl string = ''

@description('Whether the Logic App / Action Group Teams integration is enabled. Set false if teamsWebhookUrl is not yet provisioned.')
param enableTeamsAlerting bool = true

// -----------------------------------------------------------------------
// Security / networking
// -----------------------------------------------------------------------

@description('Allow public network access to the platform Key Vault. Must be false in test/prod; use a Private Endpoint instead.')
param keyVaultPublicNetworkAccessEnabled bool = (environmentName == 'dev')

// -----------------------------------------------------------------------
// RBAC assignments (Zero Trust least privilege)
// -----------------------------------------------------------------------

@description('Entra ID group object ID for SOC Analysts. Granted Sentinel Responder + Log Analytics/Workbook Reader.')
param socAnalystsGroupObjectId string = ''

@description('Entra ID group object ID for Security Administrators. Granted Sentinel Contributor + Security Admin.')
param securityAdminsGroupObjectId string = ''

@description('Entra ID group object ID for Executives/Leadership. Granted read-only Sentinel + Workbook + Security Reader (Executive dashboard viewers).')
param executivesGroupObjectId string = ''

@description('Entra ID group object ID for Auditors/Compliance. Granted Security Reader + Log Analytics Reader.')
param auditorsGroupObjectId string = ''

@description('Enable the Sentinel Scheduled Analytics Rules deployed by this template.')
param enableAnalyticsRules bool = true

// -----------------------------------------------------------------------
// Detection tuning (v2 rule pack)
// -----------------------------------------------------------------------

@description('Caller identities whose network changes are EXPECTED (the deployment pipeline service principal app IDs / UPNs). Changes by anyone else raise "Out-of-Band Network Change".')
param pipelineCallerIds array = []

@description('Start of the business day (UK local hour, 0-23). PIM activations outside business hours or at weekends raise an alert.')
@minValue(0)
@maxValue(23)
param businessHoursStart int = 7

@description('End of the business day (UK local hour, 0-23, exclusive).')
@minValue(1)
@maxValue(24)
param businessHoursEnd int = 19

@description('Distinct blobs read by one identity from one IP within 10 minutes before "Bulk Blob Download" fires. Requires StorageBlobLogs diagnostic settings on the storage accounts in scope.')
param bulkBlobReadThreshold int = 100

// -----------------------------------------------------------------------
// SOAR playbooks + automation rules
// -----------------------------------------------------------------------

@description('Deploy the incident-triggered playbooks (PB01 Notify-SOC, PB02 Enrich, PB03 Revoke-Sessions, PB04 Block-IP).')
param enablePlaybooks bool = true

@description('Object ID of the "Azure Security Insights" service principal in THIS tenant (az ad sp show --id 98785600-1bb7-4fb9-b9fa-19afe2c8a360 --query id -o tsv). Needed for automation rules to run playbooks; when empty, playbooks deploy but run manually only.')
param sentinelAutomationPrincipalId string = ''

@description('Resource ID of the NSG that PB04 maintains a deny rule on. When empty, PB04 is not deployed.')
param blockListNsgResourceId string = ''

@description('Lower-case UPNs PB03 must never revoke (break-glass / emergency access accounts).')
param protectedAccounts array = []

@description('Public IPs PB04 must never block (office egress, partners, monitoring probes).')
param neverBlockIps array = []

// -----------------------------------------------------------------------
// Naming (CAF: <resource-type>-<workload>-<env>-<region>-<instance>)
// -----------------------------------------------------------------------

var namePrefix = '${orgPrefix}-${workloadName}-${environmentName}-${regionCode}-${instance}'
var keyVaultName = take(replace('kv-${workloadName}-${environmentName}-${uniqueString(resourceGroup().id, instance)}', '-', ''), 24)
var managedIdentityName = 'id-${namePrefix}-logicapp'
var logicAppName = 'logic-${namePrefix}-alerting'
var actionGroupName = 'ag-${namePrefix}'
var actionGroupShortName = take('${workloadName}${environmentName}', 12)
var teamsWebhookSecretName = 'teams-webhook-url'
var logicAppTriggerName = 'Receive_Azure_Monitor_Alert'
var sentinelConnectionName = 'azuresentinel-${namePrefix}'
var playbookNames = {
  notify: 'pb-${namePrefix}-01-notify-soc'
  enrich: 'pb-${namePrefix}-02-enrich-signin'
  revoke: 'pb-${namePrefix}-03-revoke-sessions'
  blockIp: 'pb-${namePrefix}-04-block-ip'
}
var deployBlockIp = enablePlaybooks && !empty(blockListNsgResourceId)
var deployAutomationRules = enablePlaybooks && !empty(sentinelAutomationPrincipalId)

// -----------------------------------------------------------------------
// Existing resource references
// -----------------------------------------------------------------------

resource existingLogAnalyticsWorkspace 'Microsoft.OperationalInsights/workspaces@2022-10-01' existing = {
  name: existingLogAnalyticsWorkspaceName
  scope: resourceGroup(existingLogAnalyticsWorkspaceResourceGroup)
}

// =========================================================================
// 1. Managed Identity (used by the alerting Logic App to read Key Vault)
// =========================================================================
module managedIdentity '../modules/managed-identity.bicep' = {
  name: 'deploy-managed-identity'
  params: {
    identityName: managedIdentityName
    location: location
    tags: tags
  }
}

// =========================================================================
// 2. Key Vault (stores the Teams webhook URL; RBAC-authorized, no access policies)
// =========================================================================
module keyVault '../modules/key-vault.bicep' = {
  name: 'deploy-key-vault'
  params: {
    keyVaultName: keyVaultName
    location: location
    publicNetworkAccessEnabled: keyVaultPublicNetworkAccessEnabled
    softDeleteRetentionInDays: (environmentName == 'prod') ? 90 : 30
    tags: tags
  }
}

resource keyVaultRef 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: keyVaultName
}

// Least-privilege: only the alerting Logic App's identity may read secrets.
resource keyVaultSecretsUserAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVaultRef.id, managedIdentityName, 'KeyVaultSecretsUser')
  scope: keyVaultRef
  properties: {
    principalId: managedIdentity.outputs.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4633458b-17de-408a-b874-0445c86b69e6')
    description: 'Allows the SecOps alerting Logic App to read the Teams webhook secret.'
  }
  dependsOn: [
    keyVault
  ]
}

// Secret value is supplied via a secure pipeline parameter, never committed to source.
resource teamsWebhookSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = if (!empty(teamsWebhookUrl)) {
  parent: keyVaultRef
  name: teamsWebhookSecretName
  properties: {
    value: teamsWebhookUrl
    contentType: 'text/plain'
  }
  dependsOn: [
    keyVaultSecretsUserAssignment
  ]
}

// =========================================================================
// 3. Logic App (Teams alerting workflow, secretless - reads KV at runtime via MSI)
// =========================================================================
module logicAppAlerting '../modules/logic-app-alerting.bicep' = if (enableTeamsAlerting) {
  name: 'deploy-logic-app-alerting'
  params: {
    logicAppName: logicAppName
    location: location
    userAssignedIdentityId: managedIdentity.outputs.identityId
    keyVaultUri: keyVault.outputs.keyVaultUri
    teamsWebhookSecretName: teamsWebhookSecretName
    enabled: true
    tags: tags
  }
  dependsOn: [
    keyVaultSecretsUserAssignment
  ]
}

// =========================================================================
// 4. Action Group (fan-out: email + Teams Logic App)
// =========================================================================
module actionGroup '../modules/action-groups.bicep' = {
  name: 'deploy-action-group'
  params: {
    actionGroupName: actionGroupName
    actionGroupShortName: actionGroupShortName
    enabled: true
    emailReceivers: actionGroupEmailReceivers
    logicAppResourceId: enableTeamsAlerting ? resourceId('Microsoft.Logic/workflows', logicAppName) : ''
    logicAppCallbackUrl: enableTeamsAlerting ? listCallbackUrl(resourceId('Microsoft.Logic/workflows/triggers', logicAppName, logicAppTriggerName), '2019-05-01').value : ''
    tags: tags
  }
  dependsOn: [
    logicAppAlerting
  ]
}

// =========================================================================
// 5. Diagnostic settings for platform resources
// =========================================================================
module diagKeyVault '../modules/diagnostic-settings.bicep' = {
  name: 'deploy-diag-keyvault'
  params: {
    targetResourceType: 'KeyVault'
    targetResourceName: keyVault.outputs.keyVaultName
    logAnalyticsWorkspaceId: existingLogAnalyticsWorkspace.id
    diagnosticSettingName: 'diag-to-law'
  }
}

module diagLogicApp '../modules/diagnostic-settings.bicep' = if (enableTeamsAlerting) {
  name: 'deploy-diag-logicapp'
  params: {
    targetResourceType: 'LogicApp'
    targetResourceName: logicAppName
    logAnalyticsWorkspaceId: existingLogAnalyticsWorkspace.id
    diagnosticSettingName: 'diag-to-law'
  }
  dependsOn: [
    logicAppAlerting
  ]
}

// =========================================================================
// 6. Azure Workbooks (Executive / SOC / Zero Trust)
// =========================================================================
module executiveWorkbook '../modules/workbook.bicep' = {
  name: 'deploy-workbook-executive'
  params: {
    workbookId: guid(existingLogAnalyticsWorkspace.id, 'executive-security-dashboard')
    displayName: 'Executive Security Dashboard - ${toUpper(environmentName)}'
    workbookJson: loadTextContent('../workbooks/executive-security-dashboard.json')
    sourceId: existingLogAnalyticsWorkspace.id
    location: location
    tags: tags
  }
}

module socWorkbook '../modules/workbook.bicep' = {
  name: 'deploy-workbook-soc'
  params: {
    workbookId: guid(existingLogAnalyticsWorkspace.id, 'soc-dashboard')
    displayName: 'SOC Dashboard - ${toUpper(environmentName)}'
    workbookJson: loadTextContent('../workbooks/soc-dashboard.json')
    sourceId: existingLogAnalyticsWorkspace.id
    location: location
    tags: tags
  }
}

module zeroTrustWorkbook '../modules/workbook.bicep' = {
  name: 'deploy-workbook-zerotrust'
  params: {
    workbookId: guid(existingLogAnalyticsWorkspace.id, 'zero-trust-dashboard')
    displayName: 'Zero Trust Dashboard - ${toUpper(environmentName)}'
    workbookJson: loadTextContent('../workbooks/zero-trust-dashboard.json')
    sourceId: existingLogAnalyticsWorkspace.id
    location: location
    tags: tags
  }
}

// =========================================================================
// 7. Sentinel Scheduled Analytics Rules (detections)
//
// NOTE: Unlike the workbook KQL in /kql (which uses the {TimeRange} workbook
// macro), Sentinel scheduled rule queries are time-bounded by queryPeriod
// and must not contain workbook-only macro syntax, so these queries embed an
// explicit ago() filter matching queryPeriod instead.
// =========================================================================
var bruteForceQuery = '''
let FailureThreshold = 5;
let LookbackWindow = 30m;
let FailedSignins =
    SigninLogs
    | where TimeGenerated > ago(2h)
    | where ResultType !in ('0', '50125', '50140', '50072', '50074', '50076') // success, password-reset/interrupt and MFA interrupts are not attack failures
    | summarize FailedAttempts = count(), FailedIPs = make_set(IPAddress, 10), LastFailure = max(TimeGenerated)
        by UserPrincipalName, bin(TimeGenerated, LookbackWindow)
    | where FailedAttempts >= FailureThreshold;
let SuccessfulSignins =
    SigninLogs
    | where TimeGenerated > ago(2h)
    | where ResultType == '0'
    | project UserPrincipalName, SuccessTime = TimeGenerated, SuccessIP = IPAddress;
FailedSignins
| join kind=inner SuccessfulSignins on UserPrincipalName
| where SuccessTime between (LastFailure .. (LastFailure + LookbackWindow))
| project UserPrincipalName, FailedAttempts, FailedIPs, LastFailureTime = LastFailure, SuccessTime, SuccessIP
'''

// NOTE: This platform deliberately does NOT ship an "Impossible Travel"
// scheduled rule, even though kql/identity/impossible-travel.kql exists as a
// hunting query and workbook tile. sufideen/ztr-entra-lz - the Zero Trust
// identity-plane landing zone this dashboard is designed to sit on top of -
// already deploys that exact detection (bicep/modules/sentinel/analyticsRules.bicep,
// rule "Impossible travel sign-in (Zero Trust)"). Duplicating it here would
// create two independent Sentinel rules alerting on the same signal in the
// same workspace. See docs/architecture.md#8-relationship-to-sibling-repositories
// for the full rule/workbook ownership boundary between the two repos.
var oauthConsentGrantQuery = '''
let HighRiskScopes = dynamic([
    'Mail.Read', 'Mail.ReadWrite', 'Mail.Send',
    'Files.ReadWrite.All', 'Sites.ReadWrite.All',
    'Directory.ReadWrite.All', 'RoleManagement.ReadWrite.Directory',
    'MailboxSettings.ReadWrite', 'User.ReadWrite.All'
]);
AuditLogs
| where TimeGenerated > ago(1h)
| where OperationName == 'Consent to application'
| extend AppDisplayName = tostring(TargetResources[0].displayName)
| extend GrantedBy = tostring(InitiatedBy.user.userPrincipalName)
| extend ModifiedProps = TargetResources[0].modifiedProperties
| mv-expand ModifiedProps
| where tostring(ModifiedProps.displayName) in ('ConsentAction.Permissions', 'Scope', 'DelegatedPermissionGrant.Scope')
| extend Scopes = tostring(ModifiedProps.newValue)
| where Scopes has_any (HighRiskScopes)
| project TimeGenerated, AppDisplayName, GrantedBy, Scopes, CorrelationId
'''

var failedSigninSpikeQuery = '''
SigninLogs
| where TimeGenerated > ago(2h)
| where ResultType !in ('0', '50125', '50140', '50072', '50074', '50076') // success, password-reset/interrupt and MFA interrupts are not attack failures
| summarize FailureCount = count(), DistinctIPs = dcount(IPAddress) by UserPrincipalName
| where FailureCount >= 10
'''

var conditionalAccessFailureSpikeQuery = '''
SigninLogs
| where TimeGenerated > ago(1h)
| mv-expand CA = ConditionalAccessPolicies
| where tostring(CA.result) == 'failure'
| summarize FailureCount = count() by PolicyName = tostring(CA.displayName)
| where FailureCount >= 20
'''

var privilegedRoleChangeQuery = '''
let PrivilegedRoles = dynamic(['Global Administrator','Privileged Role Administrator','Security Administrator']);
AuditLogs
| where TimeGenerated > ago(1h)
| where Category == 'RoleManagement'
| where OperationName == 'Add member to role'
| extend RoleName = tostring(TargetResources[0].modifiedProperties[1].newValue)
| extend TargetUser = tostring(TargetResources[0].userPrincipalName)
| extend InitiatedBy = tostring(InitiatedBy.user.userPrincipalName)
| where RoleName has_any (PrivilegedRoles)
| project TimeGenerated, RoleName, TargetUser, InitiatedBy, Result
'''

// -------------------------------------------------------------------------
// v2 rule pack: change control, privileged access, data exfiltration.
// Placeholders (__X__) are substituted from parameters below, so tuning a
// threshold is a reviewed parameter change rather than an edit to the KQL.
// -------------------------------------------------------------------------

// Rule 6 - lesson from a real P1: production network changes should come
// through the pipeline. Anything else is either an emergency fix that needs
// a retrospective change record, or someone tampering with network controls
// (MITRE T1562.007 Impair Defenses: Disable or Modify Cloud Firewall).
var outOfBandNetworkChangeQueryTemplate = '''
let PipelineCallers = dynamic(__PIPELINE_CALLERS__);
AzureActivity
| where TimeGenerated > ago(1h)
| where OperationNameValue has_any (
    'MICROSOFT.NETWORK/APPLICATIONGATEWAYS/WRITE',
    'MICROSOFT.NETWORK/NETWORKSECURITYGROUPS/WRITE',
    'MICROSOFT.NETWORK/NETWORKSECURITYGROUPS/SECURITYRULES/WRITE',
    'MICROSOFT.NETWORK/AZUREFIREWALLS/WRITE',
    'MICROSOFT.NETWORK/FIREWALLPOLICIES/RULECOLLECTIONGROUPS/WRITE')
| where ActivityStatusValue in~ ('Success', 'Succeeded')
| where Caller !in~ (PipelineCallers)
| summarize Changes = count(),
            Operations = make_set(OperationNameValue, 10),
            Resources = make_set(_ResourceId, 10),
            FirstChange = min(TimeGenerated),
            LastChange = max(TimeGenerated)
    by Caller, CallerIpAddress
'''
var outOfBandNetworkChangeQuery = replace(outOfBandNetworkChangeQueryTemplate, '__PIPELINE_CALLERS__', string(pipelineCallerIds))

// Rule 7 - privileged role activated through PIM outside UK business hours or
// at the weekend. Legitimate on-call activations will fire too: that is the
// point - each should match an incident or change, and the analyst closes it
// with that reference (MITRE T1078.004 Valid Accounts: Cloud Accounts).
var pimOutOfHoursQueryTemplate = '''
let BusinessStart = __START__;
let BusinessEnd = __END__;
AuditLogs
| where TimeGenerated > ago(1h)
| where Category == 'RoleManagement'
| where OperationName == 'Add member to role completed (PIM activation)'
| where Result =~ 'success'
| extend LocalTime = datetime_utc_to_local(TimeGenerated, 'Europe/London')
| extend LocalHour = hourofday(LocalTime), LocalDay = dayofweek(LocalTime)
| where LocalHour < BusinessStart or LocalHour >= BusinessEnd or LocalDay in (0d, 6d)
| extend ActivatedBy = tostring(InitiatedBy.user.userPrincipalName)
| extend ActivatedFromIP = tostring(InitiatedBy.user.ipAddress)
| extend RoleName = tostring(TargetResources[0].displayName)
| project TimeGenerated, LocalTime, ActivatedBy, ActivatedFromIP, RoleName, ResultReason, CorrelationId
'''
var pimOutOfHoursQuery = replace(replace(pimOutOfHoursQueryTemplate, '__START__', string(businessHoursStart)), '__END__', string(businessHoursEnd))

// Rule 8 - one identity reading an unusual number of distinct blobs in 10
// minutes. On an assessment platform this is the "exam papers leaving before
// the exam" scenario (MITRE T1530 Data from Cloud Storage). Needs
// StorageBlobLogs, i.e. diagnostic settings on each storage account.
var bulkBlobDownloadQueryTemplate = '''
let ReadThreshold = __THRESHOLD__;
StorageBlobLogs
| where TimeGenerated > ago(1h)
| where OperationName == 'GetBlob'
| where StatusText =~ 'Success'
// CallerIpAddress is "ip:port" for IPv4; leave IPv6 untouched
| extend ClientIP = iff(CallerIpAddress has '.', tostring(split(CallerIpAddress, ':')[0]), CallerIpAddress)
| extend Identity = coalesce(RequesterUpn, RequesterObjectId, AuthenticationType)
| summarize BlobsRead = count(),
            DistinctBlobs = dcount(Uri),
            Containers = make_set(tostring(split(ObjectKey, '/')[2]), 10),
            StorageAccounts = make_set(AccountName, 5)
    by Identity, ClientIP, bin(TimeGenerated, 10m)
| where DistinctBlobs >= ReadThreshold
'''
var bulkBlobDownloadQuery = replace(bulkBlobDownloadQueryTemplate, '__THRESHOLD__', string(bulkBlobReadThreshold))

module sentinelRules '../modules/sentinel-rules.bicep' = if (enableAnalyticsRules) {
  name: 'deploy-sentinel-analytics-rules'
  // Scopes the entire module - including its internal `existing` LAW
  // reference and the alertRules deployed as extensions on it - to the
  // workspace's own resource group, which may differ from this deployment's
  // resource group (see existingLogAnalyticsWorkspaceResourceGroup).
  scope: resourceGroup(existingLogAnalyticsWorkspaceResourceGroup)
  params: {
    logAnalyticsWorkspaceName: existingLogAnalyticsWorkspaceName
    analyticsRules: [
      {
        ruleIdSeed: 'brute-force-detection-v1'
        displayName: '[SecOps Platform] Brute Force Sign-in Pattern Detected'
        description: 'Detects 5+ failed sign-ins for a user followed by a success within 30 minutes.'
        severity: 'High'
        enabled: true
        query: bruteForceQuery
        entityMappings: [
          {
            entityType: 'Account'
            fieldMappings: [
              {
                identifier: 'FullName'
                columnName: 'UserPrincipalName'
              }
            ]
          }
          {
            entityType: 'IP'
            fieldMappings: [
              {
                identifier: 'Address'
                columnName: 'SuccessIP'
              }
            ]
          }
        ]
        queryFrequency: 'PT1H'
        queryPeriod: 'PT2H' // overlapping windows: an attack spanning two runs is still seen whole
        triggerOperator: 'GreaterThan'
        triggerThreshold: 0
        tactics: [
          'CredentialAccess'
        ]
        techniques: [
          'T1110'
        ]
        suppressionEnabled: true // ...and suppression stops the overlap raising a second incident
        suppressionDuration: 'PT1H'
      }
      {
        ruleIdSeed: 'high-risk-oauth-consent-v1'
        displayName: '[SecOps Platform] High-Risk OAuth Consent Grant'
        description: 'Detects consent grants to app registrations requesting high-privilege Graph scopes (mail, files, directory) - a persistence technique that survives password resets and bypasses MFA.'
        severity: 'Medium'
        enabled: true
        query: oauthConsentGrantQuery
        entityMappings: [
          {
            entityType: 'Account'
            fieldMappings: [
              {
                identifier: 'FullName'
                columnName: 'GrantedBy'
              }
            ]
          }
        ]
        queryFrequency: 'PT1H'
        queryPeriod: 'PT1H'
        triggerOperator: 'GreaterThan'
        triggerThreshold: 0
        tactics: [
          'Persistence'
        ]
        techniques: [
          'T1098'
        ]
        suppressionEnabled: false
        suppressionDuration: 'PT1H'
      }
      {
        ruleIdSeed: 'failed-signin-spike-v1'
        displayName: '[SecOps Platform] Failed Sign-in Spike'
        description: 'Detects a user with 10 or more failed sign-ins in a 2-hour window (password spray / brute force precursor). MFA interrupts are not counted as failures.'
        severity: 'Medium'
        enabled: true
        query: failedSigninSpikeQuery
        entityMappings: [
          {
            entityType: 'Account'
            fieldMappings: [
              {
                identifier: 'FullName'
                columnName: 'UserPrincipalName'
              }
            ]
          }
        ]
        queryFrequency: 'PT1H'
        queryPeriod: 'PT2H' // overlapping windows: an attack spanning two runs is still seen whole
        triggerOperator: 'GreaterThan'
        triggerThreshold: 0
        tactics: [
          'CredentialAccess'
        ]
        techniques: [
          'T1110'
        ]
        suppressionEnabled: true // ...and suppression stops the overlap raising a second incident
        suppressionDuration: 'PT1H'
      }
      {
        ruleIdSeed: 'ca-failure-spike-v1'
        displayName: '[SecOps Platform] Conditional Access Failure Spike'
        description: 'Detects a Conditional Access policy failing 20+ times in a 1-hour window, indicating possible probing or misconfiguration.'
        severity: 'Low'
        enabled: true
        query: conditionalAccessFailureSpikeQuery
        queryFrequency: 'PT1H'
        queryPeriod: 'PT1H'
        triggerOperator: 'GreaterThan'
        triggerThreshold: 0
        tactics: [
          'DefenseEvasion'
        ]
        techniques: [
          'T1556'
        ]
        suppressionEnabled: false
        suppressionDuration: 'PT1H'
      }
      {
        ruleIdSeed: 'privileged-role-change-v1'
        displayName: '[SecOps Platform] Privileged Role Assignment'
        description: 'Fires on any addition of a user to a highly privileged Entra ID role (Global Admin, Privileged Role Admin, Security Admin).'
        severity: 'High'
        enabled: true
        query: privilegedRoleChangeQuery
        entityMappings: [
          {
            entityType: 'Account'
            fieldMappings: [
              {
                identifier: 'FullName'
                columnName: 'TargetUser'
              }
            ]
          }
          {
            entityType: 'Account'
            fieldMappings: [
              {
                identifier: 'FullName'
                columnName: 'InitiatedBy'
              }
            ]
          }
        ]
        queryFrequency: 'PT1H'
        queryPeriod: 'PT1H'
        triggerOperator: 'GreaterThan'
        triggerThreshold: 0
        tactics: [
          'PrivilegeEscalation'
          'Persistence'
        ]
        techniques: [
          'T1098'
        ]
        suppressionEnabled: false
        suppressionDuration: 'PT1H'
      }
      {
        ruleIdSeed: 'out-of-band-network-change-v1'
        displayName: '[SecOps Platform] Out-of-Band Network Change'
        description: 'A network control (NSG, Application Gateway, Azure Firewall) was changed by an identity other than the deployment pipeline. Either an emergency change that needs a retrospective change record, or tampering with network defences (T1562.007).'
        severity: 'Medium'
        enabled: true
        query: outOfBandNetworkChangeQuery
        entityMappings: [
          {
            entityType: 'Account'
            fieldMappings: [
              {
                identifier: 'FullName'
                columnName: 'Caller'
              }
            ]
          }
          {
            entityType: 'IP'
            fieldMappings: [
              {
                identifier: 'Address'
                columnName: 'CallerIpAddress'
              }
            ]
          }
        ]
        queryFrequency: 'PT1H'
        queryPeriod: 'PT1H'
        triggerOperator: 'GreaterThan'
        triggerThreshold: 0
        tactics: [
          'DefenseEvasion'
        ]
        techniques: [
          'T1562'
        ]
        suppressionEnabled: false
        suppressionDuration: 'PT1H'
      }
      {
        ruleIdSeed: 'pim-activation-out-of-hours-v1'
        displayName: '[SecOps Platform] Privileged Role Activated Out of Hours'
        description: 'A privileged Entra ID role was activated through PIM outside UK business hours or at the weekend. Close with the matching incident or change reference, or investigate as possible account compromise (T1078.004).'
        severity: 'Medium'
        enabled: true
        query: pimOutOfHoursQuery
        entityMappings: [
          {
            entityType: 'Account'
            fieldMappings: [
              {
                identifier: 'FullName'
                columnName: 'ActivatedBy'
              }
            ]
          }
          {
            entityType: 'IP'
            fieldMappings: [
              {
                identifier: 'Address'
                columnName: 'ActivatedFromIP'
              }
            ]
          }
        ]
        queryFrequency: 'PT1H'
        queryPeriod: 'PT1H'
        triggerOperator: 'GreaterThan'
        triggerThreshold: 0
        tactics: [
          'PrivilegeEscalation'
          'DefenseEvasion'
        ]
        techniques: [
          'T1078'
        ]
        suppressionEnabled: false
        suppressionDuration: 'PT1H'
      }
      {
        ruleIdSeed: 'bulk-blob-download-v1'
        displayName: '[SecOps Platform] Bulk Blob Download by Single Identity'
        description: 'One identity read an unusually high number of distinct blobs from storage within 10 minutes - possible collection or exfiltration of sensitive content such as unreleased exam material (T1530).'
        severity: 'High'
        enabled: true
        query: bulkBlobDownloadQuery
        entityMappings: [
          {
            entityType: 'Account'
            fieldMappings: [
              {
                identifier: 'FullName'
                columnName: 'Identity'
              }
            ]
          }
          {
            entityType: 'IP'
            fieldMappings: [
              {
                identifier: 'Address'
                columnName: 'ClientIP'
              }
            ]
          }
        ]
        queryFrequency: 'PT1H'
        queryPeriod: 'PT1H'
        triggerOperator: 'GreaterThan'
        triggerThreshold: 0
        tactics: [
          'Collection'
          'Exfiltration'
        ]
        techniques: [
          'T1530'
        ]
        suppressionEnabled: false
        suppressionDuration: 'PT1H'
      }
    ]
  }
}

// =========================================================================
// 8. RBAC (least privilege, scoped to the Log Analytics Workspace)
// =========================================================================
module rbac '../modules/rbac.bicep' = {
  name: 'deploy-rbac'
  // Same reasoning as the sentinelRules module above: scope the whole
  // module to the workspace's own resource group, not this deployment's.
  scope: resourceGroup(existingLogAnalyticsWorkspaceResourceGroup)
  params: {
    logAnalyticsWorkspaceName: existingLogAnalyticsWorkspaceName
    roleAssignments: concat(
      !empty(socAnalystsGroupObjectId) ? [
        {
          principalId: socAnalystsGroupObjectId
          principalType: 'Group'
          roleDefinitionId: '3e150937-b8fe-4cfb-8069-0eaf05ecd056' // Microsoft Sentinel Responder
          assignmentNameSeed: 'soc-analysts-sentinel-responder'
        }
        {
          principalId: socAnalystsGroupObjectId
          principalType: 'Group'
          roleDefinitionId: '73c42c96-874c-492b-b04d-ab87d138a893' // Log Analytics Reader
          assignmentNameSeed: 'soc-analysts-log-analytics-reader'
        }
        {
          principalId: socAnalystsGroupObjectId
          principalType: 'Group'
          roleDefinitionId: 'b279062a-9be3-42a0-92ae-8b3cf002ec4d' // Workbook Reader
          assignmentNameSeed: 'soc-analysts-workbook-reader'
        }
      ] : [],
      !empty(securityAdminsGroupObjectId) ? [
        {
          principalId: securityAdminsGroupObjectId
          principalType: 'Group'
          roleDefinitionId: 'ab8e14d6-4a74-4a29-9ba8-549422addade' // Microsoft Sentinel Contributor
          assignmentNameSeed: 'security-admins-sentinel-contributor'
        }
        {
          principalId: securityAdminsGroupObjectId
          principalType: 'Group'
          roleDefinitionId: 'fb1c8493-542b-48eb-b624-b4c8fea62acd' // Security Admin
          assignmentNameSeed: 'security-admins-security-admin'
        }
      ] : [],
      !empty(executivesGroupObjectId) ? [
        {
          principalId: executivesGroupObjectId
          principalType: 'Group'
          roleDefinitionId: '8d289c81-5878-46d4-8554-54e1e3d8b5cb' // Microsoft Sentinel Reader
          assignmentNameSeed: 'executives-sentinel-reader'
        }
        {
          principalId: executivesGroupObjectId
          principalType: 'Group'
          roleDefinitionId: 'b279062a-9be3-42a0-92ae-8b3cf002ec4d' // Workbook Reader
          assignmentNameSeed: 'executives-workbook-reader'
        }
      ] : [],
      !empty(auditorsGroupObjectId) ? [
        {
          principalId: auditorsGroupObjectId
          principalType: 'Group'
          roleDefinitionId: '39bc4728-0917-49c7-9d2c-d95423bc2eb4' // Security Reader
          assignmentNameSeed: 'auditors-security-reader'
        }
        {
          principalId: auditorsGroupObjectId
          principalType: 'Group'
          roleDefinitionId: '73c42c96-874c-492b-b04d-ab87d138a893' // Log Analytics Reader
          assignmentNameSeed: 'auditors-log-analytics-reader'
        }
      ] : []
    )
  }
}

// =========================================================================
// 9. SOAR playbooks (incident-triggered Logic Apps, managed identity only)
// =========================================================================
module sentinelConnection '../modules/playbooks/sentinel-connection.bicep' = if (enablePlaybooks) {
  name: 'deploy-sentinel-connection'
  params: {
    connectionName: sentinelConnectionName
    location: location
    tags: tags
  }
}

module pb01Notify '../modules/playbooks/pb01-notify-soc.bicep' = if (enablePlaybooks) {
  name: 'deploy-pb01-notify-soc'
  params: {
    playbookName: playbookNames.notify
    location: location
    tags: tags
    sentinelConnectionId: sentinelConnection!.outputs.connectionId
    sentinelManagedApiId: sentinelConnection!.outputs.managedApiId
    keyVaultUri: keyVault.outputs.keyVaultUri
    teamsWebhookSecretName: teamsWebhookSecretName
  }
}

module pb02Enrich '../modules/playbooks/pb02-enrich-signin-context.bicep' = if (enablePlaybooks) {
  name: 'deploy-pb02-enrich'
  params: {
    playbookName: playbookNames.enrich
    location: location
    tags: tags
    sentinelConnectionId: sentinelConnection!.outputs.connectionId
    sentinelManagedApiId: sentinelConnection!.outputs.managedApiId
    workspaceCustomerId: existingLogAnalyticsWorkspace.properties.customerId
  }
}

module pb03Revoke '../modules/playbooks/pb03-revoke-user-sessions.bicep' = if (enablePlaybooks) {
  name: 'deploy-pb03-revoke'
  params: {
    playbookName: playbookNames.revoke
    location: location
    tags: tags
    sentinelConnectionId: sentinelConnection!.outputs.connectionId
    sentinelManagedApiId: sentinelConnection!.outputs.managedApiId
    protectedAccounts: [for upn in protectedAccounts: toLower(upn)]
  }
}

module pb04BlockIp '../modules/playbooks/pb04-block-ip-nsg.bicep' = if (deployBlockIp) {
  name: 'deploy-pb04-block-ip'
  params: {
    playbookName: playbookNames.blockIp
    location: location
    tags: tags
    sentinelConnectionId: sentinelConnection!.outputs.connectionId
    sentinelManagedApiId: sentinelConnection!.outputs.managedApiId
    blockListNsgResourceId: blockListNsgResourceId
    neverBlockIps: neverBlockIps
  }
}

// PB01 reads the Teams webhook secret - Key Vault Secrets User on this vault only
resource pb01KeyVaultSecretsUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (enablePlaybooks) {
  name: guid(keyVaultRef.id, playbookNames.notify, 'KeyVaultSecretsUser')
  scope: keyVaultRef
  properties: {
    principalId: pb01Notify!.outputs.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4633458b-17de-408a-b874-0445c86b69e6')
    description: 'PB01 Notify-SOC playbook: read the Teams webhook secret.'
  }
}

// Workspace-scoped RBAC for the playbook identities:
//   all four   -> Microsoft Sentinel Responder (comment on incidents)
//   PB02 only  -> Log Analytics Reader (run enrichment queries)
module playbookRbac '../modules/rbac.bicep' = if (enablePlaybooks) {
  name: 'deploy-playbook-rbac'
  scope: resourceGroup(existingLogAnalyticsWorkspaceResourceGroup)
  params: {
    logAnalyticsWorkspaceName: existingLogAnalyticsWorkspaceName
    roleAssignments: concat(
      [
        {
          principalId: pb01Notify!.outputs.principalId
          principalType: 'ServicePrincipal'
          roleDefinitionId: '3e150937-b8fe-4cfb-8069-0eaf05ecd056' // Microsoft Sentinel Responder
          assignmentNameSeed: 'pb01-sentinel-responder'
        }
        {
          principalId: pb02Enrich!.outputs.principalId
          principalType: 'ServicePrincipal'
          roleDefinitionId: '3e150937-b8fe-4cfb-8069-0eaf05ecd056' // Microsoft Sentinel Responder
          assignmentNameSeed: 'pb02-sentinel-responder'
        }
        {
          principalId: pb02Enrich!.outputs.principalId
          principalType: 'ServicePrincipal'
          roleDefinitionId: '73c42c96-874c-492b-b04d-ab87d138a893' // Log Analytics Reader
          assignmentNameSeed: 'pb02-log-analytics-reader'
        }
        {
          principalId: pb03Revoke!.outputs.principalId
          principalType: 'ServicePrincipal'
          roleDefinitionId: '3e150937-b8fe-4cfb-8069-0eaf05ecd056' // Microsoft Sentinel Responder
          assignmentNameSeed: 'pb03-sentinel-responder'
        }
      ],
      deployBlockIp ? [
        {
          principalId: pb04BlockIp!.outputs.principalId
          principalType: 'ServicePrincipal'
          roleDefinitionId: '3e150937-b8fe-4cfb-8069-0eaf05ecd056' // Microsoft Sentinel Responder
          assignmentNameSeed: 'pb04-sentinel-responder'
        }
      ] : []
    )
  }
}

// PB04 -> Network Contributor on the block-list NSG only
module pb04NsgRole '../modules/playbooks/nsg-role.bicep' = if (deployBlockIp) {
  name: 'deploy-pb04-nsg-role'
  scope: resourceGroup(split(blockListNsgResourceId, '/')[2], split(blockListNsgResourceId, '/')[4])
  params: {
    nsgName: last(split(blockListNsgResourceId, '/'))
    principalId: pb04BlockIp!.outputs.principalId
  }
}

// Sentinel itself must be allowed to start playbooks in this resource group
resource sentinelAutomationContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (deployAutomationRules) {
  name: guid(resourceGroup().id, sentinelAutomationPrincipalId, 'SentinelAutomationContributor')
  properties: {
    principalId: sentinelAutomationPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'f4c81013-99ee-4d62-a7ee-b3f1f648599a')
    description: 'Lets Microsoft Sentinel automation rules run the SecOps playbooks in this resource group.'
  }
}

// =========================================================================
// 10. Automation rules - notify + enrich run automatically; containment
//     (PB03/PB04) stays analyst-run until a detection earns automation.
// =========================================================================
module automationRules '../modules/automation-rules.bicep' = if (deployAutomationRules) {
  name: 'deploy-automation-rules'
  scope: resourceGroup(existingLogAnalyticsWorkspaceResourceGroup)
  params: {
    logAnalyticsWorkspaceName: existingLogAnalyticsWorkspaceName
    // Match incidents by the analytics rules that raised them. Rule IDs are
    // stable; incident titles are not once the workspace is onboarded to the
    // Defender portal (XDR correlation can merge and rename incidents).
    analyticsRuleIds: enableAnalyticsRules ? sentinelRules!.outputs.ruleResourceIds : []
    // PB01 only auto-runs when a Teams webhook is configured; otherwise it
    // would fail on every incident. PB02 always runs.
    autoRunPlaybookIds: concat(
      enableTeamsAlerting ? [pb01Notify!.outputs.playbookId] : [],
      [pb02Enrich!.outputs.playbookId]
    )
  }
  dependsOn: [
    sentinelAutomationContributor
  ]
}

// -----------------------------------------------------------------------
// Outputs
// -----------------------------------------------------------------------
output keyVaultName string = keyVault.outputs.keyVaultName
output keyVaultUri string = keyVault.outputs.keyVaultUri
output managedIdentityPrincipalId string = managedIdentity.outputs.principalId
output actionGroupId string = actionGroup.outputs.actionGroupId
output workbookIds object = {
  executive: executiveWorkbook.outputs.workbookResourceId
  soc: socWorkbook.outputs.workbookResourceId
  zeroTrust: zeroTrustWorkbook.outputs.workbookResourceId
}
output analyticsRuleIds array = enableAnalyticsRules ? sentinelRules.outputs.ruleResourceIds : []
output playbookPrincipalIds object = enablePlaybooks ? {
  notify: pb01Notify!.outputs.principalId
  enrich: pb02Enrich!.outputs.principalId
  revoke: pb03Revoke!.outputs.principalId
  blockIp: deployBlockIp ? pb04BlockIp!.outputs.principalId : ''
} : {}
