// ============================================================================
// Module: automation-rules.bicep
// Purpose: Sentinel automation rules - the SOC's "standard operating
// procedure as code". Deployed as extension resources on the workspace, so
// invoke with scope: resourceGroup(<workspace resource group>).
//
// Design (human in the loop):
//   AUTOMATIC on every new platform incident -> PB01 Notify-SOC, PB02 Enrich
//     Safe, read-only (plus a Teams post): no reason for an analyst to wait.
//   ANALYST-RUN from the incident             -> PB03 Revoke, PB04 Block-IP
//     Containment changes production. A person confirms the incident is a
//     true positive first. Once a detection has a proven low false-positive
//     rate, its containment playbook can be promoted into an automation rule
//     here - a reviewed pull request, not a portal click.
//
// Prerequisite: the Microsoft Sentinel service principal ("Azure Security
// Insights") must hold Microsoft Sentinel Automation Contributor on the
// playbooks' resource group - main.bicep assigns it when
// sentinelAutomationPrincipalId is supplied.
// ============================================================================

@description('Name of the existing Sentinel-enabled Log Analytics workspace.')
param logAnalyticsWorkspaceName string

@description('Resource IDs of the platform analytics rules. Incidents raised by any of them trigger auto-triage. Matching on rule IDs (not incident title) keeps working after Defender portal onboarding, where XDR correlation can merge and rename incidents.')
param analyticsRuleIds array

@description('Resource IDs of playbooks to run automatically on incident creation, in order.')
param autoRunPlaybookIds array

resource workspace 'Microsoft.OperationalInsights/workspaces@2022-10-01' existing = {
  name: logAnalyticsWorkspaceName
}

resource autoTriage 'Microsoft.SecurityInsights/automationRules@2023-11-01' = {
  name: guid(workspace.id, 'secops-platform-auto-triage')
  scope: workspace
  properties: {
    displayName: 'SecOps Platform - auto-triage (notify + enrich)'
    order: 10
    triggeringLogic: {
      isEnabled: true
      triggersOn: 'Incidents'
      triggersWhen: 'Created'
      conditions: [
        {
          conditionType: 'Property'
          conditionProperties: {
            propertyName: 'IncidentRelatedAnalyticRuleIds'
            operator: 'Contains'
            propertyValues: analyticsRuleIds
          }
        }
      ]
    }
    actions: [
      for (playbookId, i) in autoRunPlaybookIds: {
        order: i + 1
        actionType: 'RunPlaybook'
        actionConfiguration: {
          logicAppResourceId: playbookId
          tenantId: tenant().tenantId
        }
      }
    ]
  }
}

output automationRuleId string = autoTriage.id
