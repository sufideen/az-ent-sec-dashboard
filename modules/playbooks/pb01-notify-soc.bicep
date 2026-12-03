// ============================================================================
// Playbook 01 - Notify SOC  (triage)
//
// Trigger : Microsoft Sentinel incident created (run by automation rule)
// Does    : 1. Reads the Teams webhook URL from Key Vault with its own managed
//              identity (secret never stored in the workflow or in Git)
//           2. Posts an Adaptive Card to the SOC channel: title, severity,
//              incident number, tactics, alert count, "Open incident" button
//           3. Writes a comment back on the incident so the audit trail shows
//              the SOC was notified and when
// RBAC    : Key Vault Secrets User (vault)  +  Microsoft Sentinel Responder (workspace)
//
// The card uses the Adaptive Card "message" envelope, which works with both a
// Teams Workflows webhook ("Post to a channel when a webhook request is
// received") and legacy incoming webhooks.
// ============================================================================

@description('Playbook (Logic App) name.')
param playbookName string

@description('Azure region.')
param location string

@description('Tags applied to the resource.')
param tags object = {}

@description('Resource ID of the shared Microsoft Sentinel API connection.')
param sentinelConnectionId string

@description('Managed API ID of the azuresentinel connector.')
param sentinelManagedApiId string

@description('Vault URI holding the Teams webhook secret, e.g. https://kv-x.vault.azure.net/')
param keyVaultUri string

@description('Name of the Key Vault secret containing the Teams webhook URL.')
param teamsWebhookSecretName string

var incidentProps = 'triggerBody()?[\'object\']?[\'properties\']'
var connectionRef = '@parameters(\'$connections\')[\'azuresentinel\'][\'connectionId\']'

resource playbook 'Microsoft.Logic/workflows@2019-05-01' = {
  name: playbookName
  location: location
  tags: union(tags, {
    'hidden-SentinelTemplateName': 'SecOpsPlatform-Notify-SOC'
    playbookPurpose: 'triage-notification'
  })
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    state: 'Enabled'
    parameters: {
      '$connections': {
        value: {
          azuresentinel: {
            connectionId: sentinelConnectionId
            connectionName: last(split(sentinelConnectionId, '/'))
            id: sentinelManagedApiId
            connectionProperties: {
              authentication: {
                type: 'ManagedServiceIdentity'
              }
            }
          }
        }
      }
    }
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      parameters: {
        '$connections': {
          defaultValue: {}
          type: 'Object'
        }
      }
      triggers: {
        Microsoft_Sentinel_incident: {
          type: 'ApiConnectionWebhook'
          inputs: {
            body: {
              callback_url: '@{listCallbackUrl()}'
            }
            host: {
              connection: {
                name: connectionRef
              }
            }
            path: '/incident-creation'
          }
        }
      }
      actions: {
        Get_Teams_Webhook_Secret: {
          type: 'Http'
          inputs: {
            method: 'GET'
            uri: '${keyVaultUri}secrets/${teamsWebhookSecretName}?api-version=7.4'
            authentication: {
              type: 'ManagedServiceIdentity'
              // Key Vault's token audience is a fixed constant, not an endpoint.
              #disable-next-line no-hardcoded-env-urls
              audience: 'https://vault.azure.net'
            }
          }
          runAfter: {}
        }
        Post_Adaptive_Card_To_Teams: {
          type: 'Http'
          inputs: {
            method: 'POST'
            uri: '@body(\'Get_Teams_Webhook_Secret\')?[\'value\']'
            headers: {
              'Content-Type': 'application/json'
            }
            body: {
              type: 'message'
              attachments: [
                {
                  contentType: 'application/vnd.microsoft.card.adaptive'
                  content: {
                    '$schema': 'http://adaptivecards.io/schemas/adaptive-card.json'
                    type: 'AdaptiveCard'
                    version: '1.4'
                    body: [
                      {
                        type: 'TextBlock'
                        size: 'Medium'
                        weight: 'Bolder'
                        wrap: true
                        text: 'Sentinel incident #@{${incidentProps}?[\'incidentNumber\']}: @{${incidentProps}?[\'title\']}'
                      }
                      {
                        type: 'FactSet'
                        facts: [
                          {
                            title: 'Severity'
                            value: '@{${incidentProps}?[\'severity\']}'
                          }
                          {
                            title: 'Status'
                            value: '@{${incidentProps}?[\'status\']}'
                          }
                          {
                            title: 'Alerts'
                            value: '@{${incidentProps}?[\'additionalData\']?[\'alertsCount\']}'
                          }
                          {
                            title: 'Tactics'
                            value: '@{join(coalesce(${incidentProps}?[\'additionalData\']?[\'tactics\'], createArray(\'none\')), \', \')}'
                          }
                          {
                            title: 'Created (UTC)'
                            value: '@{${incidentProps}?[\'createdTimeUtc\']}'
                          }
                        ]
                      }
                    ]
                    actions: [
                      {
                        type: 'Action.OpenUrl'
                        title: 'Open incident'
                        url: '@{${incidentProps}?[\'incidentUrl\']}'
                      }
                    ]
                  }
                }
              ]
            }
          }
          runAfter: {
            Get_Teams_Webhook_Secret: [
              'Succeeded'
            ]
          }
        }
        Add_comment_to_incident: {
          type: 'ApiConnection'
          inputs: {
            host: {
              connection: {
                name: connectionRef
              }
            }
            method: 'post'
            path: '/Incidents/Comment'
            body: {
              incidentArmId: '@triggerBody()?[\'object\']?[\'id\']'
              message: '<p><b>[PB01 Notify-SOC]</b> SOC channel notified in Teams at @{utcNow()} UTC.</p>'
            }
          }
          runAfter: {
            Post_Adaptive_Card_To_Teams: [
              'Succeeded'
            ]
          }
        }
      }
      outputs: {}
    }
  }
}

@description('Resource ID of the playbook.')
output playbookId string = playbook.id

@description('Object ID of the playbook managed identity (for RBAC).')
output principalId string = playbook.identity.principalId
